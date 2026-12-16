#!/bin/zsh
# llm-usage CLI against synthetic proxy events + proxy wiring checks.
emulate -LR zsh
setopt err_exit pipe_fail

local repo="${0:A:h:h}"
local tmp
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export LLM_USAGE_DIR="$tmp/state"
mkdir -p "$LLM_USAGE_DIR" "$tmp/no-claude" "$tmp/no-codex"
# hermetic: `--source auto` must not merge this machine's real Claude/Codex transcripts into the synthetic numbers
export LLM_USAGE_CLAUDE_DIRS="$tmp/no-claude" LLM_USAGE_CODEX_DIRS="$tmp/no-codex"
# hermetic: never see this machine's real fleet config (~/.config/llm-usage/fleet.json); the fleet
# scenarios below override this with a local: peer per subprocess
export LLM_USAGE_FLEET=off

fail() { print -ru2 -- "FAIL: $*"; exit 1; }

local now
now=$(python3 -c 'import datetime;print(datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"))')
local month=${now[1,7]}
cat > "$LLM_USAGE_DIR/events-$month.jsonl" <<JSON
{"ts":"$now","port":"4148","client":"claude-code","requested":"claude-sonnet-5-5","served":"rits/zai-org/glm-5-3","ok":true,"ms":900,"in":100,"out":50,"cache_read":300000,"cache_write":0,"role":"classifier"}
{"ts":"$now","port":"4148","client":"claude-code","requested":"claude-sonnet-5-5","served":"rits/zai-org/glm-5-3","ok":false,"error":"boom","ms":50,"in":0,"out":0}
{"ts":"$now","port":"4148","client":"claude-code","requested":"rits/zai-org/glm-5-3","served":"rits/zai-org/glm-5-3","ok":true,"ms":2000,"in":10,"out":500,"cache_read":1000}
{"ts":"$now","port":"4147","client":"codex","requested":"gpt-6-luna","served":"gpt-6-luna","ok":true,"ms":700,"in":10,"out":5,"cache_read":0}
JSON
local usage="$repo/scripts/llm-usage"

local out
out=$($usage routes --since 1h)
[[ "$out" == *"claude-sonnet-5-5"*"glm-5.3"*REROUTED* ]] || fail "sonnet->glm reroute not flagged: $out"
[[ "$out" == *"gpt-6-luna"*direct* ]] || fail "luna should be direct: $out"
[[ "$($usage routes --since 1h | grep -c direct)" == 2 ]] || fail "expected 2 direct routes"

out=$($usage summary --since 1h --by route --json)
[[ "$(print -r -- "$out" | python3 -c 'import json,sys;r={x["key"]["route"]:x for x in json.load(sys.stdin)};print(r["sonnet->glm-5.3"]["n"],r["sonnet->glm-5.3"]["err"],r["sonnet->glm-5.3"]["long"])')" == "2 1 1" ]] \
    || fail "route aggregation wrong: $out"

out=$($usage summary --since 1h --by role)
[[ "$out" == *classifier* ]] || fail "classifier role missing"
out=$($usage errors --since 1h)
[[ "$out" == *boom* ]] || fail "error not listed"
out=$($usage tail -n 2)
[[ "$out" == *"sonnet->glm-5.3"* || "$out" == *gpt-6-luna* ]] || fail "tail empty: $out"

# Short DeepSeek names, vision-reroute label, status/error classification, spikes.
local errdir="$tmp/state-errors"
mkdir -p "$errdir"
python3 - "$errdir/events-$month.jsonl" <<'PY'
import json, sys, datetime as dt
now = dt.datetime.now(dt.timezone.utc)
def ts(minutes, sec=0):
    t = (now - dt.timedelta(minutes=minutes)).replace(second=sec, microsecond=0)
    return t.strftime("%Y-%m-%dT%H:%M:%S.000Z")
DS = "rits/deepseek-ai/DeepSeek-V4.1-Flash-1017[1m]"
GLM = "rits/zai-org/glm-5-3"
base = {"port": "4148", "client": "claude-code", "ms": 40, "in": 0, "out": 0}
rows = [
    # alias resolution after the 2026-11-14 swap: the retired glm id requested,
    # the primary slot (deepseek) served
    {**base, "ts": ts(50), "requested": GLM, "served": DS, "ok": True, "status": 200, "ms": 2500, "in": 10, "out": 20},
    # EnMaaS rate limit, rewritten for Codex (stays 429), with reset hint
    {**base, "ts": ts(45), "requested": GLM, "served": GLM, "ok": False, "status": 429, "upstream_status": 429, "rewritten": True,
     "retry_after": 60, "error_type": "RateLimitError", "error": "RateLimitError: OpenAIException - slow down"},
    # EnMaaS quota 429 rewritten to 503 for Claude
    {**base, "ts": ts(40), "requested": GLM, "served": GLM, "ok": False, "status": 503, "upstream_status": 429, "rewritten": True,
     "retry_after": 3723, "quota": True, "error_type": "RateLimitError", "error": "token budget exhausted"},
    # legacy event (no status fields): class inferred from text
    {**base, "ts": ts(35), "requested": GLM, "served": GLM, "ok": False,
     "error": "litellm.RateLimitError: RateLimitError: OpenAIException - token budget exhausted"},
    # one stray 4xx
    {**base, "ts": ts(30), "requested": GLM, "served": GLM, "ok": False, "status": 400, "upstream_status": 400, "error": "bad request shape"},
] + [
    # 500 burst inside one minute
    {**base, "ts": ts(20, 5 + i), "requested": GLM, "served": GLM, "ok": False, "status": 500, "upstream_status": 500,
     "error_type": "InternalServerError", "error": "InternalServerError: upstream exploded"}
    for i in range(12)
] + [{**base, "ts": ts(m), "requested": GLM, "served": GLM, "ok": True, "status": 200, "ms": 900, "in": 5, "out": 5} for m in (55, 25, 15, 10, 5)]
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
out=$(LLM_USAGE_DIR=$errdir $usage routes --since 2h)
[[ "$out" == *"glm-5.3"*"deepseek-v4.1-flash"*REROUTED* ]] || fail "glm->deepseek alias reroute not flagged: $out"
[[ "$out" != *"1017"* && "$out" != *"[1m]"* ]] || fail "deepseek id not shortened: $out"
[[ "$out" == *429*5XX*OTH*ERR%* ]] || fail "routes lacks error columns: $out"
# reroute cause + originating session: tail names the kind (vision / fallback:<reason>)
# and the thread's session id; routes summarizes kinds so a burst reads as one cause.
local kinddir="$tmp/state-kinds"
mkdir -p "$kinddir"
python3 - "$kinddir/events-$month.jsonl" <<'PY'
import json, sys, datetime as dt
now = dt.datetime.now(dt.timezone.utc)
ts = now.strftime("%Y-%m-%dT%H:%M:%S.000Z")
base = {"ts": ts, "port": "4148", "client": "claude-code", "ok": True, "status": 200, "ms": 900, "in": 10, "out": 5}
rows = [
    {**base, "requested": "rits/zai-org/glm-5-3", "served": "rits/deepseek-ai/DeepSeek-V4.1-Flash-1017",
     "session": "049f12fa-582d-4fe2-b7bb-227321aab70f"},
    {**base, "requested": "rits/zai-org/glm-5-3", "served": "rits/deepseek-ai/DeepSeek-V4.1-Flash-1017",
     "fallback": True, "fallback_reason": "outage-502", "session": "049f12fa-582d-4fe2-b7bb-227321aab70f"},
    {**base, "requested": "rits/zai-org/glm-5-3", "served": "rits/zai-org/glm-5-3",
     "session": "11111111-2222-3333-4444-555555555555"},
]
open(sys.argv[1], "w").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
out=$(LLM_USAGE_DIR=$kinddir $usage tail -n 3)
[[ "$out" == *"vision"*"sess 049f12fa"* ]] || fail "tail must tag the vision reroute with its session: $out"
[[ "$out" == *"fallback:outage-502"* ]] || fail "tail must name the fallback reason: $out"
[[ "$(print -r -- "$out" | grep -c 'sess ')" == 2 ]] || fail "only rerouted lines carry the session tag: $out"
out=$(LLM_USAGE_DIR=$kinddir $usage routes --since 1h)
[[ "$out" == *"reroutes by kind: vision 1, fallback:outage-502 1"* ]] || fail "routes must summarize reroute kinds: $out"
out=$(LLM_USAGE_DIR=$errdir $usage summary --since 2h --by route --json)
print -r -- "$out" | python3 -c '
import json, sys
r = {x["key"]["route"]: x for x in json.load(sys.stdin)}
assert "glm->deepseek-v4.1-flash" in r, list(r)
g = r["glm-5.3"]
assert (g["e429"], g["e5xx"], g["eoth"], g["err"]) == (3, 12, 1, 16), g
assert round(g["err_rate"], 2) == round(16 / 21, 2), g
' || fail "error aggregation: $out"
out=$(LLM_USAGE_DIR=$errdir $usage summary --since 2h)
[[ "$out" == *"429"*"5XX"*"ERR%"* && "$out" == *"errors/min"*"spike window"* ]] || fail "summary lacks error columns/sparkline: $out"
out=$(LLM_USAGE_DIR=$errdir $usage errors --since 2h)
[[ "$out" == *"rate-limit"* && "$out" == *"quota (budget exhausted)"* && "$out" == *server* ]] || fail "error kinds missing: $out"
[[ "$out" == *"503<-429"* ]] || fail "rewritten 503<-429 not shown: $out"
[[ "$out" == *"429*"* && "$out" == *"inferred"* ]] || fail "legacy status not inferred/flagged: $out"
[[ "$out" == *"reset 1h 2m 3s"* ]] || fail "retry_after not shown: $out"
out=$(LLM_USAGE_DIR=$errdir $usage errors --since 2h --spikes)
[[ "$out" == *"per-minute"* && "$out" == *"█"* ]] || fail "spike sparkline missing: $out"
[[ "$(print -r -- "$out" | grep -cE '^[0-9]{2}-[0-9]{2} [0-9:]+ +[0-9]{2}-[0-9]{2}')" == 1 ]] || fail "expected exactly 1 spike window (the 500 burst): $out"
[[ "$out" == *" 12  "* ]] || fail "spike window should hold the 12 errors: $out"
# transcripts have no status codes: never fabricate errors
out=$(LLM_USAGE_DIR=$errdir LLM_USAGE_CLAUDE_DIRS="$tmp/claude" $usage errors --since 6h --source claude)
[[ "$out" == *"failed: 0"* && "$out" != *"429"* ]] || fail "transcript errors fabricated: $out"
# logger records status classes (stub litellm so it runs without the proxy venv)
python3 -I - "$repo/scripts" <<'PY' || fail "usage logger error fields"
import datetime as dt, sys, types
sys.path.insert(0, sys.argv[1])
for name in ("litellm", "litellm.integrations", "litellm.integrations.custom_logger"):
    sys.modules[name] = types.ModuleType(name)
sys.modules["litellm"].callbacks = []
class CustomLogger:
    def __init__(self, *a, **k): pass
sys.modules["litellm.integrations.custom_logger"].CustomLogger = CustomLogger
import litellm_usage_log as u
now = dt.datetime.now(dt.timezone.utc)
class Exc(Exception):
    status_code = 429
class Hooks:
    LIMIT_REWRITE = True
    @staticmethod
    def limit_reset(exc, model, t): return t + 90, False
hooks = types.ModuleType("fake_hooks"); hooks.LIMIT_REWRITE = True; hooks.limit_reset = Hooks.limit_reset
sys.modules["fake_hooks"] = hooks
cls = type("HostedOnlyHooks", (CustomLogger,), {"__module__": "fake_hooks"})
sys.modules["litellm"].callbacks = [cls()]
info = {"error_code": "429", "error_class": "RateLimitError", "error_message": "RateLimitError: slow down"}
kw = {"model": "glm", "exception": Exc(), "proxy_server_request": {"url": "http://x/v1/messages"}, "standard_logging_object": {"error_information": info}}
ev = u.build_event(kw, None, now, now, False)
assert (ev["upstream_status"], ev["status"], ev["rewritten"], ev["error_type"]) == (429, 503, True, "RateLimitError"), ev
assert 89 <= ev["retry_after"] <= 91, ev
# logger ran after the rewrite: exception already carries the 503 + reset text
late = {"model": "glm", "exception": Exc(), "standard_logging_object": {"error_information": {
    "error_code": "503", "error_message": '[glm] [429]: {"error":{"message":"x"}} (reset after 1h 2m 3s)'}}}
ev = u.build_event(late, None, now, now, False)
assert (ev["upstream_status"], ev["status"], ev["rewritten"], ev["retry_after"]) == (429, 503, True, 3723), ev
ev = u.build_event({"model": "glm"}, None, now, now, True)
assert ev["status"] == 200 and "upstream_status" not in ev, ev
PY

# auto = proxy log + transcripts for earlier history / unseen models (not proxy-only).
mkdir -p "$tmp/claude/proj"
python3 - "$tmp/claude/proj/s.jsonl" <<'PY'
import json, sys, datetime as dt
now = dt.datetime.now(dt.timezone.utc)
def line(minutes, model, mid):
    ts = (now - dt.timedelta(minutes=minutes)).strftime("%Y-%m-%dT%H:%M:%S.000Z")
    return json.dumps({"type": "assistant", "timestamp": ts, "uuid": mid, "sessionId": "s",
                       "message": {"id": mid, "model": model, "usage": {"input_tokens": 5, "output_tokens": 7}}})
rows = [line(120, "zai-org/GLM-5.3", "old-glm"),   # before logging started, kept
        line(0, "zai-org/GLM-5.3", "new-glm"),   # model the proxy log covers, dropped
        line(0, "claude-opus-5-5", "new-opus")]  # model the proxy log has not seen, kept
open(sys.argv[1], "w").write("\n".join(rows) + "\n")
PY
out=$(LLM_USAGE_CLAUDE_DIRS="$tmp/claude" $usage summary --since 6h --by source,model --json)
[[ "$(print -r -- "$out" | python3 -c 'import json,sys;print(sorted((r["key"]["source"],r["key"]["model"],r["n"]) for r in json.load(sys.stdin)))')" == *"('claude', 'claude-opus-5-5', 1)"* ]] || fail "unseen model missing in auto merge: $out"
[[ "$out" == *'"claude"'* && "$(print -r -- "$out" | python3 -c 'import json,sys;print(sum(r["n"] for r in json.load(sys.stdin) if r["key"]["source"]=="claude" and r["key"]["model"]=="glm-5.3"))')" == 1 ]] || fail "glm transcripts after proxy logging began should be dropped, earlier kept: $out"
# ranges must change the result, not return one fixed set
[[ "$(LLM_USAGE_CLAUDE_DIRS="$tmp/claude" $usage summary --since 15m --json | python3 -c 'import json,sys;print(sum(r["n"] for r in json.load(sys.stdin)))')" != "$(LLM_USAGE_CLAUDE_DIRS="$tmp/claude" $usage summary --since 6h --json | python3 -c 'import json,sys;print(sum(r["n"] for r in json.load(sys.stdin)))')" ]] || fail "15m and 6h returned the same events"

# Dashboard server: JSON API, reroute flag, model hiding, host-header guard.
local port=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
python3 "$usage" serve --port $port >/dev/null 2>&1 &
local server=$!
trap 'kill $server 2>/dev/null; rm -rf "$tmp"' EXIT
python3 -I - $port <<'PY' || fail "dashboard API"
import json, sys, time, urllib.request
port = sys.argv[1]
for _ in range(50):
    try:
        urllib.request.urlopen(f"http://127.0.0.1:{port}/", timeout=1); break
    except Exception:
        time.sleep(0.1)
get = lambda q: json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/api/data?{q}", timeout=10))
d = get("since=1h&source=proxy")
assert d["events"] == 4 and d["source"] == "proxy", d["events"]
assert any(r["rerouted"] and r["requested"] == "claude-sonnet-5-5" and r["served"] == "glm-5.3" for r in d["routes"]), d["routes"]
assert d["kpi"]["long"] == 1 and d["kpi"]["classifier"] == 1 and d["kpi"]["err"] == 1
assert "glm-5.3" in d["chips"] and d["brands"].get("glm-5.3") == "glm"
assert get("since=1h&source=proxy&hide=glm-5.3")["events"] == 1
# host filter: local only, an unknown host is empty, the payload lists the machines with pull state
assert get("since=1h&source=proxy&host=local")["events"] == 4 and get("since=1h&source=proxy&host=nosuchhost")["events"] == 0, d["events"]
assert get("since=1h&source=proxy")["hosts"] == [{"name": "local", "state": "up", "last_ok_s": 0}] and get("since=1h&source=proxy")["host"] == "all"
html = urllib.request.urlopen(f"http://127.0.0.1:{port}/").read()
assert b"llm-usage" in html and b"ch-errtime" in html and b"ch-errmodel" in html
assert sum(d["err_series"]["oth"]) == 1 and sum(d["err_series"]["5xx"]) == 0, d["err_series"]
assert set(d["err_series"]) == {"429", "5xx", "oth"} and all(len(v) == len(d["buckets"]) for v in d["err_series"].values())
assert d["errors"][0]["status"] and d["errors"][0]["kind"], d["errors"]
assert all("e429" in r and "err_rate" in r for r in d["model_table"])
# menubar view: same warm caches, compact document the menu-bar app polls
m = json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/api/menubar?share_window=15m&share_metric=requests", timeout=10))
assert m["share"]["total"] == 4 and m["series"]["requests"] and "proxies" in m and "inflight" in m, m.get("share")
m2 = json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/api/menubar?share_window=1h&share_metric=tokens", timeout=10))
assert m2["share"]["window"] == "1h" and m2["share"]["metric"] == "tokens", m2["share"]
# /api/menubar keeps its body for SERVE_MENUBAR_TTL (30 s) even though --cache
# defaults to 3 s: the helper polls every 30 s, so a shorter TTL only recomputes
# between its polls. generated_at (second precision) proves the second GET hit
# the cache rather than recomputing 3.5 s later.
m3 = json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/api/menubar?share_window=15m&share_metric=requests", timeout=10))
time.sleep(3.5)
m4 = json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/api/menubar?share_window=15m&share_metric=requests", timeout=10))
assert m3["generated_at"] == m4["generated_at"], (m3["generated_at"], m4["generated_at"])
req = urllib.request.Request(f"http://127.0.0.1:{port}/api/data", headers={"Host": "evil.example"})
try:
    urllib.request.urlopen(req); raise SystemExit("rebinding host accepted")
except urllib.error.HTTPError as err:
    assert err.code == 403
PY
kill $server 2>/dev/null

# Dashboard error panel data on the error fixture (separate state dir, own port).
local eport=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
LLM_USAGE_DIR=$errdir python3 "$usage" serve --port $eport >/dev/null 2>&1 &
server=$!
python3 -I - $eport <<'PY' || fail "dashboard error panel"
import json, sys, time, urllib.request
port = sys.argv[1]
for _ in range(50):
    try:
        urllib.request.urlopen(f"http://127.0.0.1:{port}/", timeout=1); break
    except Exception:
        time.sleep(0.1)
d = json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/api/data?since=2h&source=proxy", timeout=10))
assert {k: sum(v) for k, v in d["err_series"].items()} == {"429": 3, "5xx": 12, "oth": 1}, d["err_series"]
assert len(d["spikes"]) == 1 and d["spikes"][0]["e5xx"] == 12 and d["spikes"][0]["n"] == 12, d["spikes"]
kinds = {(e["status"], e["kind"]) for e in d["errors"]}
assert ("503<-429", "quota (budget exhausted)") in kinds and ("500", "server") in kinds and ("429", "rate-limit") in kinds, kinds
glm = next(r for r in d["model_table"] if r["model"] == "glm-5.3")
assert glm["e429"] == 3 and glm["e5xx"] == 12 and glm["eoth"] == 1, glm
assert any(r["rerouted"] and r["served"] == "deepseek-v4.1-flash" for r in d["routes"]), d["routes"]
PY
kill $server 2>/dev/null

# serve: one instance per state dir - a second start is a no-op, a stale-code one is
# replaced, and a running serve re-execs itself when its script changes under it
# (a day-old serve otherwise shadows the menubar helper with old /api/menubar data)
local sport2=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
LLM_USAGE_DIR=$errdir python3 "$usage" serve --port $sport2 >/dev/null 2>&1 &
local sserver=$!
python3 -I - "$usage" "$errdir" "$sport2" <<'PY' || fail "serve single-instance / stale replace"
import json, os, subprocess, sys, time, urllib.request
usage, state, port = sys.argv[1:4]
env = {**os.environ, "LLM_USAGE_DIR": state}
for _ in range(50):
    try:
        urllib.request.urlopen(f"http://127.0.0.1:{port}/", timeout=1); break
    except Exception:
        time.sleep(0.1)
# a second start on the same state dir is a no-op pointing at the running one
res = subprocess.run([sys.executable, usage, "serve", "--port", str(int(port) + 1)],
                     capture_output=True, text=True, timeout=30, env=env)
assert res.returncode == 0 and "already running" in res.stdout, (res.returncode, res.stdout, res.stderr)
doc = json.load(open(os.path.join(state, "serve.json")))
assert doc["pid"] > 0 and doc["port"] == int(port) and doc["code_mtime"] > 0, doc
# stale code on record: the next start kills the old instance and takes over
doc["code_mtime"] = 0
json.dump(doc, open(os.path.join(state, "serve.json"), "w"))
proc = subprocess.Popen([sys.executable, usage, "serve", "--port", str(int(port) + 1)],
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=env)
first = proc.stdout.readline()
assert "replacing stale-code" in first, first
for _ in range(50):
    try:
        d = json.load(urllib.request.urlopen(f"http://127.0.0.1:{int(port) + 1}/api/data?since=2h&source=proxy", timeout=2))
        break
    except Exception:
        time.sleep(0.1)
else:
    raise SystemExit("replacement serve never answered")
assert d["events"] > 0, d
with open(os.path.join(state, "replace.pid"), "w") as h:
    h.write(str(proc.pid))
PY
kill $sserver 2>/dev/null || true
kill $(cat "$errdir/replace.pid" 2>/dev/null) 2>/dev/null || true

local sport3=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
LLM_USAGE_DIR=$errdir python3 "$usage" serve --port $sport3 >/dev/null 2>&1 &
local wserver=$!
python3 -I - "$usage" "$errdir" "$sport3" <<'PY' || fail "serve code watchdog"
import json, os, sys, time, urllib.request
usage, state, port = sys.argv[1:4]
script = os.path.realpath(usage)
st = os.stat(script)
doc = json.load(open(os.path.join(state, "serve.json")))
assert doc["code_mtime"] == st.st_mtime, (doc, st.st_mtime)
os.utime(script, (st.st_atime, st.st_mtime + 5))  # simulate fleet-sync updating the code
try:
    for _ in range(30):  # the watchdog checks every 5s
        time.sleep(1)
        doc = json.load(open(os.path.join(state, "serve.json")))
        if doc["code_mtime"] == st.st_mtime + 5:
            break
    else:
        raise SystemExit("watchdog did not restart the serve")
    d = json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/api/menubar", timeout=10))
    assert "proxies" in d
finally:
    os.utime(script, (st.st_atime, st.st_mtime))  # restore: later code-mtime reads see the real file
PY
kill $wserver 2>/dev/null || true

# errors: closing "Code needs updating" block when the proxy logger attached drift notes (absent field = no block)
local driftdir="$tmp/driftstate"
mkdir -p "$driftdir"
cat > "$driftdir/events-$month.jsonl" <<JSON
{"ts":"$now","port":"4148","served":"rits/zai-org/glm-5-3","ok":false,"status":429,"upstream_status":429,"error":"rate limited","retry_after":30,"reset_at":$(date +%s),"reset_source":"upstream-header:retry-after","drift":[{"kind":"unhandled_header","detail":"x-new-reset","hint":"parse x-new-reset in hosted_only_hooks.py"}]}
{"ts":"$now","port":"4148","served":"rits/zai-org/glm-5-3","ok":false,"status":500,"error":"boom","drift":[{"kind":"unhandled_header","detail":"x-new-reset","hint":"parse x-new-reset in hosted_only_hooks.py"}, "junk", {"kind":"x"}]}
JSON
out=$(LLM_USAGE_DIR=$driftdir $usage errors --since 1h --source proxy)
[[ "$out" == *"Code needs updating"*"unhandled_header  x-new-reset  x2"*"hint: parse x-new-reset in hosted_only_hooks.py"* ]] || fail "errors drift block: $out"
out=$($usage errors --since 1h)
[[ "$out" != *"Code needs updating"* ]] || fail "no drift field -> no block: $out"

# menubar-data: one JSON endpoint for the menubar helper (synthetic state dirs, no probing, no real transcripts).
local mbjson="$tmp/mbjson"
mkdir -p "$mbjson"
python3 - "$usage" "$tmp" "$mbjson" <<'PY' || fail "menubar-data scenarios"
import datetime as dt, glob, http.server, json, os, subprocess, sys, tempfile, threading
usage, tmp, outdir = sys.argv[1:4]
now = dt.datetime.now(dt.timezone.utc)
def ts(sec_ago): return (now - dt.timedelta(seconds=sec_ago)).strftime("%Y-%m-%dT%H:%M:%S.000Z")
GLM, DS, SON = "rits/zai-org/glm-5-3", "rits/deepseek-ai/DeepSeek-V4.1-Flash-1017", "claude-sonnet-5-5"
def ev(sec_ago, port="4148", **kw):
    base = {"ts": ts(sec_ago), "port": port, "client": "claude-code", "requested": GLM, "served": GLM, "ok": True, "status": 200, "ms": 500, "in": 5, "out": 5}
    return {**base, **kw}
def err(sec_ago, code=429, **kw):
    return ev(sec_ago, **{"ok": False, "status": code, "upstream_status": code, "error": "boom", **kw})
copilot_server = {}
def run(name, events=(), up="4141,4147,4148", extra_env=None, inflight=None, timings=None, transcripts=None, raw_lines=None, state=None, cli=(), transcript_lines=None):
    state = state or tempfile.mkdtemp(dir=tmp)
    os.makedirs(state, exist_ok=True)
    lines = [json.dumps(e) for e in events] + list(raw_lines or [])
    if lines:
        with open(f"{state}/events-{now:%Y-%m}.jsonl", "w") as h: h.write("\n".join(lines) + "\n")
    for fname, doc in (inflight or {}).items():
        with open(f"{state}/{fname}", "w") as h: json.dump(doc, h)
    if timings:
        with open(f"{state}/timings-{now:%Y-%m}.jsonl", "w") as h:
            for rec in timings:
                h.write(json.dumps(rec) + "\n")
    claude = tempfile.mkdtemp(dir=tmp)
    if transcripts or transcript_lines:
        os.makedirs(f"{claude}/proj")
        with open(f"{claude}/proj/s.jsonl", "w") as h:
            for i, (sec_ago, model, out) in enumerate(transcripts or []):
                h.write(json.dumps({"type": "assistant", "timestamp": ts(sec_ago), "uuid": f"u{i}", "sessionId": "s",
                    "message": {"id": f"m{i}", "model": model, "usage": {"input_tokens": 10, "output_tokens": out, "cache_read_input_tokens": 1000}}}) + "\n")
            for row in transcript_lines or []:
                h.write(json.dumps(row) + "\n")
    env = {**os.environ, "LLM_USAGE_DIR": state, "LLM_USAGE_CLAUDE_DIRS": claude, "LLM_USAGE_CODEX_DIRS": tempfile.mkdtemp(dir=tmp),
           "LLM_USAGE_COPILOT_URL": "http://127.0.0.1:9/usage", "LLM_USAGE_PROXY_SYNC": "off", **(extra_env or {})}
    res = subprocess.run([sys.executable, usage, "menubar-data", "--up-ports", up, *cli], capture_output=True, text=True, env=env, timeout=60)
    assert res.returncode == 0, (name, res.stderr)
    d = json.loads(res.stdout)
    json.dump(d, open(f"{outdir}/{name}.json", "w"))
    return d
def proxy(d, port): return next(p for p in d["proxies"] if p["port"] == port)

# normal
d = run("normal", [ev(30), ev(60), ev(120, port="4147"), err(200, 500)])
assert d["version"] == 2 and d["throttled"] is None and not d["spike"]["active"] and not d["any_down"], d
assert all(p.get("logging") is None or isinstance(p["logging"], bool) for p in d["proxies"]), d["proxies"]
assert proxy(d, 4148)["m15"]["requests"] == 3 and proxy(d, 4148)["m15"]["errors"]["5xx"] == 1, proxy(d, 4148)
assert proxy(d, 4148)["state"] == "up" and proxy(d, 4142)["state"] == "down" and not proxy(d, 4142)["expected"]
assert d["totals"]["m15"]["requests"] == 4 and d["top_models"][0] == {"model": "glm-5.3", "requests": 4}, d["top_models"]
assert d["last_error"]["status"] == "500" and d["last_error"]["proxy"] == "hosted-only", d["last_error"]
assert len(d["series"]["requests"]) == 60 and sum(d["series"]["requests"]) == 4 and sum(d["series"]["e5xx"]) == 1
assert d["reroutes"] == [] and d["reroutes_15m"] == 0 and d["reroutes_kinds_15m"] == {} and d["by_model"][0]["reroutes"] == 0

# throttled: 429 with retry_after still in the future (estimate = event time + retry_after)
# LiteLLM logs metadata endpoints with an empty model; they must not surface as
# a "?" model at 100% error rate in the dashboard/menubar
d = run("endpoint-probe", [ev(60), err(30, code=400, call_type="/v1/models", requested="", served="",
                                error="No connected db.", error_type="ProxyException"),
                            err(20, code=401, call_type="/mcp/", requested="", served="",
                                error="Malformed API Key passed in. Ensure Key has `Bearer ` prefix.")])
assert "?" not in [m["model"] for m in d["by_model"]], d["by_model"]
assert d["totals"]["h1"]["errors"]["other"] == 0, d["totals"]["h1"]
d = run("throttled", [ev(100), err(30, 429, retry_after=300, rewritten=True)])
t = d["throttled"]
assert t and t["kind"] == "rate-limit" and t["basis"] == "retry_after" and t["estimate"] and t["model"] == "glm-5.3", t
assert 265 <= t["seconds_left"] <= 271 and t["proxy"] == "hosted-only", t
# a later success on the same proxy+model proves it is not blocked; an expired reset is not throttled either
assert run("throttled-cleared", [err(30, 429, retry_after=300), ev(10)])["throttled"] is None
assert run("throttled-expired", [err(600, 429, retry_after=60)])["throttled"] is None
t = run("throttled-assumed", [err(20, 429)])["throttled"]
assert t["basis"] == "assumed-60s" and 36 <= t["seconds_left"] <= 41, t

# quota 429 without retry_after: next UTC month start; with retry_after: that wins
d = run("quota", [err(60, 429, quota=True, error="token budget exhausted")])
nxt = (now.replace(day=1, hour=0, minute=0, second=0, microsecond=0) + dt.timedelta(days=32)).replace(day=1)
t = d["throttled"]
assert t["kind"] == "quota" and t["basis"] == "next-month-utc" and t["reset_at"] == nxt.strftime("%Y-%m-%dT%H:%M:%SZ"), t
t = run("quota-retry", [err(60, 503, upstream_status=429, quota=True, retry_after=3723)])["throttled"]
assert t["kind"] == "quota" and t["basis"] == "retry_after" and 3600 < t["seconds_left"] < 3700, t

# spike: 12 failures inside one minute; an old burst is not active
sparse = lambda *secs: [err(x, 500) for x in secs]  # single failures set the baseline the burst stands out from
d = run("spike", [ev(300 + i) for i in range(5)] + sparse(1500, 1200, 900, 700) + [err(10 + i % 3, 500) for i in range(12)])
assert d["spike"]["active"] and d["spike"]["errors"] >= 12, d["spike"]
d = run("spike-old", sparse(3500, 3300, 3000, 2800) + [err(2400 + i % 3, 500) for i in range(12)] + [ev(10)])
assert d["spike"]["windows"] == 1 and not d["spike"]["active"], d["spike"]

# proxy down: expected (logged this week) vs never seen
d = run("down", [ev(60), ev(60, port="4147")], up="4141,4147")
assert proxy(d, 4148)["state"] == "down" and proxy(d, 4148)["expected"] and d["any_down"], proxy(d, 4148)
assert not proxy(d, 4146)["expected"], "never-seen proxy must not count as down"
assert not run("not-expected", [], up="4141")["any_down"]

# on-demand proxies (vertex :4142, mlx :4144, openai :4145) resting is by
# design: traffic this week must not turn their (intentional) down state into
# an alarm -- no DOWN glyph, no any_down -- while an always-on one still alarms.
d = run("on-demand-idle", [ev(60, port="4144"), ev(60, port="4145"), ev(60, port="4142")], up="4141")
for p in (4142, 4144, 4145):
    assert proxy(d, p)["state"] == "down" and not proxy(d, p)["expected"] and proxy(d, p)["on_demand"], proxy(d, p)
assert not d["any_down"], "an idle on-demand proxy is not an alarm"
d = run("on-demand-busy", [ev(60, port="4144")], up="4141,4144")
assert proxy(d, 4144)["state"] == "up" and not d["any_down"], proxy(d, 4144)

# throwaway test proxy on an ad-hoc port: its 429 / errors must not raise throttled, spike or down alarms
d = run("adhoc-port", [ev(100), err(30, 429, port="4157", retry_after=300), err(20, 500, port="4157"), err(10, 500, port="4157")], up="4141,4147,4148")
assert d["throttled"] is None and not d["any_down"] and all(p["port"] != 4157 for p in d["proxies"]), d["proxies"]

# empty log (state dir does not even exist) and all proxies down
d = run("empty", state=os.path.join(tmp, "does-not-exist"), up="")
assert d["totals"]["m15"]["requests"] == 0 and d["throttled"] is None and d["last_error"] is None and d["top_models"] == [] and not d["any_down"], d
assert d["inflight"]["available"] is False and d["inflight"]["count"] == 0 and d["copilot"]["quota"] is None, d["inflight"]

# old events: no status/upstream_status/retry_after/port/served fields, junk lines
old = [{"ts": ts(60), "port": "4148", "served": GLM, "ok": True},
       {"ts": ts(50), "port": "4148", "served": GLM, "ok": False, "error": "litellm.RateLimitError: OpenAIException - token budget exhausted"},
       {"ts": ts(40), "ok": True}, {"ts": ts(30), "port": "4147", "served": GLM, "ok": False}]
d = run("old", old, raw_lines=["not json", "{}", '{"ts": "garbage"}'])
assert d["throttled"] and d["throttled"]["kind"] == "quota" and d["throttled"]["basis"] == "next-month-utc", d["throttled"]
assert proxy(d, 4148)["h1"]["errors"]["429"] == 1 and proxy(d, 4147)["h1"]["errors"]["other"] == 1, (proxy(d, 4148), proxy(d, 4147))

# reroutes: alias (fake sonnet + classifier tier), vision, fallback, none
d = run("reroute-alias", [ev(60, requested=SON), ev(50, requested=SON), ev(40, requested="claude-sonnet-5-5", served=DS, role="classifier"), ev(30)])
kinds = {(r["from"], r["to"], r["kind"]): r["count"] for r in d["reroutes"]}
assert kinds == {("sonnet", "glm-5.3", "alias"): 2, ("sonnet", "deepseek-v4.1-flash", "alias"): 1}, kinds
assert d["reroutes_15m"] == 3 and next(m for m in d["by_model"] if m["model"] == "glm-5.3")["reroutes"] == 2, d["by_model"]
assert d["reroutes_kinds_15m"] == {"alias": 3}, d["reroutes_kinds_15m"]
# After the 2026-11-16 revert GLM is the primary again, so a current
# glm->deepseek move on any hosted-only port is the vision reroute (the swap
# window itself is covered by the module-level asserts below, which can place
# events inside it)
d = run("reroute-glm-vision", [ev(60, served=DS), ev(30)])
assert [(r["from"], r["to"], r["kind"], r["count"]) for r in d["reroutes"]] == [("glm-5.3", "deepseek-v4.1-flash", "vision", 1)], d["reroutes"]
assert d["reroutes_kinds_15m"] == {"vision": 1}, d["reroutes_kinds_15m"]
# EnMaaS never swapped, so the same move there is that router's own image
# reroute too
d = run("reroute-glm-enmaas", [ev(60, port="4146", served=DS), ev(30, port="4147", served=DS)])
assert {(r["from"], r["to"], r["proxy"], r["kind"], r["count"]) for r in d["reroutes"]} == {
    ("glm-5.3", "deepseek-v4.1-flash", "enmaas", "vision", 1),
    ("glm-5.3", "deepseek-v4.1-flash", "codex-hosted-only", "vision", 1)}, d["reroutes"]
# the pair is slot-based: after the 2026-11-14 swap the vision reroute is
# primary->fallback (deepseek -> muse) and the retired GLM id rides the alias
MUSE = "rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4"
d = run("reroute-vision-swapped", [ev(60, requested=DS, served=MUSE), ev(30, requested=GLM, served=MUSE)])
assert [(r["from"], r["to"], r["kind"]) for r in d["reroutes"]] == [
    ("deepseek-v4.1-flash", "muse-spark-open-816b-a42b-nvfp4", "vision"),
    ("glm-5.3", "muse-spark-open-816b-a42b-nvfp4", "vision")], d["reroutes"]
assert d["reroutes_kinds_15m"] == {"vision": 2}, d["reroutes_kinds_15m"]
d = run("reroute-fallback", [ev(60, fallback=True), ev(30, served=SON, requested=SON, fallback=True), ev(20)])
assert {r["kind"] for r in d["reroutes"]} == {"fallback"} and sum(r["count"] for r in d["reroutes"]) == 2, d["reroutes"]
# fallback_reason rides along as the redirect's reason (outage/500, rate-limit, ...)
d = run("reroute-fallback-reason", [ev(60, fallback=True, fallback_reason="outage-500"), ev(45, fallback=True, fallback_reason="outage-500"), ev(30, fallback=True, fallback_reason="rate-limit")])
# one row per route: the two reasons group with their counts
assert [(r["kind"], r["kinds"], r["count"]) for r in d["reroutes"]] == [
    ("fallback:outage-500", {"fallback:outage-500": 2, "fallback:rate-limit": 1}, 3)], d["reroutes"]
assert d["reroutes_kinds_15m"] == {"fallback:outage-500": 2, "fallback:rate-limit": 1}, d["reroutes_kinds_15m"]
# the kinds breakdown and the total are incremented independently; they must agree
assert sum(d["reroutes_kinds_15m"].values()) == d["reroutes_15m"], (d["reroutes_kinds_15m"], d["reroutes_15m"])
# a reroute older than the 15m window stays in the 1h row but not in the header's 15m fields
d = run("reroute-old", [ev(1200, requested=SON), ev(30)])
assert sum(r["count"] for r in d["reroutes"]) == 1 and d["reroutes"][0]["kind"] == "alias", d["reroutes"]
assert d["reroutes_15m"] == 0 and d["reroutes_kinds_15m"] == {}, (d["reroutes_15m"], d["reroutes_kinds_15m"])
d = run("reroute-none", [ev(60), ev(30, port="4147", requested="gpt-6-luna", served="gpt-6-luna")])
assert d["reroutes"] == [] and d["reroutes_15m"] == 0 and d["reroutes_kinds_15m"] == {}
assert d["by_proxy"][0]["models"], d["by_proxy"]
d = run("reroute-other", [ev(60, requested="gemini-3", served="gpt-6-luna")])
assert d["reroutes"][0]["kind"] == "other", d["reroutes"]

# in-flight: live entries counted, oldest reported; dead-pid files evicted, but a
# live pid's long-running entry is kept (a stream must not vanish at 15 minutes)
dead = subprocess.Popen(["true"]); dead.wait()
t0 = now.timestamp()
fl = {
    "inflight-4148-%d.json" % os.getppid(): {"pid": os.getppid(), "port": "4148", "updated": t0, "requests": {
        "a": {"t": t0 - 42, "model": GLM, "requested": SON}, "b": {"t": t0 - 5, "model": DS},
        "stale": {"t": t0 - 1200, "model": GLM}}},
    "inflight-4147-%d.json" % dead.pid: {"pid": dead.pid, "port": "4147", "updated": t0, "requests": {"x": {"t": t0 - 3, "model": GLM}}},
    "inflight-4141-%d.json" % os.getppid(): {"pid": os.getppid(), "port": "4141", "updated": t0, "requests": {"c": {"t": t0 - 2, "model": "gpt-6-luna"},
        # copilot-api monitor plugin shape: "unknown" until the body is parsed
        "d": {"t": t0 - 1, "model": "unknown", "actual_model": "claude-haiku-5-5", "user_agent": "x", "session_id": None, "ttft_ms": None}}},
}
d = run("inflight", [ev(30)], inflight=fl)
f = d["inflight"]
assert f["available"] and f["count"] == 5 and 1190 <= f["oldest_s"] <= 1260, f  # the poll adds lsof/ps latency; allow drift
assert f["oldest"]["model"] == "glm-5.3" and f["oldest"]["proxy"] == "hosted-only", f
assert f["by_model"] == {"glm-5.3": 2, "deepseek-v4.1-flash": 1, "gpt-6-luna": 1, "claude-haiku-5-5": 1}, f
assert proxy(d, 4148)["inflight"]["count"] == 3 and proxy(d, 4147)["inflight"] is None, (proxy(d, 4148)["inflight"], proxy(d, 4147)["inflight"])
assert proxy(d, 4141)["inflight"]["count"] == 2 and d["copilot"]["inflight"]["count"] == 2, (proxy(d, 4141)["inflight"], d["copilot"]["inflight"])
n = run("inflight-none", [ev(30)])
assert n["inflight"]["available"] is False and n["copilot"]["inflight"] is None, "no 4141 file must stay n/a, never invented"

# tokens/s: completion tokens per second per minute, same vendor/provider split as the request chart
t = run("tps", [ev(30, out=600)])
assert len(t["series"]["tps"]) == 60 and abs(max(t["series"]["tps"]) - 10.0) < 0.01, t["series"]["tps"]
assert abs(max(t["series"]["tps_by_vendor"]["glm"]) - 10.0) < 0.01, t["series"]["tps_by_vendor"]
assert abs(max(t["series_by_provider"]["providers"][0]["tps"]) - 10.0) < 0.01, t["series_by_provider"]
assert t["tokens"]["m15"] == {"in": 5, "out": 600}, t["tokens"]

# latency / ttft: per-minute median (ms) plus a one-hour p50/p95 summary
lt = run("latency", [ev(30, ms=800, ttft_ms=200)])
assert abs(max(lt["series"]["latency"]) - 800) < 0.01, lt["series"]["latency"]
assert abs(max(lt["series"]["ttft"]) - 200) < 0.01, lt["series"]["ttft"]
assert abs(max(lt["series"]["latency_by_vendor"]["glm"]) - 800) < 0.01, lt["series"]["latency_by_vendor"]
assert lt["latency"] == {"p50": 800, "p95": 800, "ttft_p50": 200, "ttft_p95": 200}, lt["latency"]
assert abs(max(lt["series"]["latency_by_provider"]["enmaas"]) - 800) < 0.01, lt["series"]["latency_by_provider"]
prov = lt["series_by_provider"]["providers"][0]
assert prov["key"] == "enmaas" and abs(max(prov["latency"]) - 800) < 0.01 and abs(max(prov["ttft"]) - 200) < 0.01, prov

# copilot-api timing rows: latency/TTFT only, never counted as extra requests
tw = run("timings", [ev(30)], timings=[{"t": now.timestamp() - 30, "port": "4141", "model": "gpt-6-luna", "ms": 900, "ttft_ms": 200}])
assert abs(max(tw["series"]["latency_by_provider"]["github-copilot"]) - 900) < 0.01, tw["series"]["latency_by_provider"]
assert tw["totals"]["m15"]["requests"] == 1, tw["totals"]

# copilot: transcript-derived usage (models absent from the proxy log), quota from /usage when reachable
tr = [(60, "claude-opus-5-5", 100), (120, "claude-opus-5-5", 50), (1800, "claude-opus-5-5", 25), (30, "zai-org/GLM-5.3", 999)]
d = run("copilot-noquota", [ev(30)], transcripts=tr)
c = d["copilot"]
assert c["source"] == "transcript" and c["m15"]["requests"] == 2 and c["h1"]["requests"] == 3, c
assert c["m15"]["tokens"]["out"] == 150 and c["models"] == [{"model": "claude-opus-5-5", "requests": 3}], c
assert c["quota"] is None and "unavailable" in c["quota_note"], c  # honest: no /usage endpoint, no quota invented
assert proxy(d, 4141)["source"] == "transcript" and proxy(d, 4141)["m15"]["requests"] == 2
assert any(p["proxy"] == "copilot-api" and p["source"] == "transcript" for p in d["by_proxy"]), d["by_proxy"]
assert any(m["model"] == "claude-opus-5-5" and m["sources"] == ["transcript"] for m in d["by_model"]), d["by_model"]
assert next(m for m in d["by_model"] if m["model"] == "glm-5.3")["requests"] == 1, "glm transcript call is already in the proxy log"
assert run("copilot-down", [ev(30)], transcripts=tr, up="4148")["copilot"]["quota_note"] == "copilot-api (:4141) is down"
usage_doc = {"copilot_plan": "enterprise", "quota_reset_date_utc": "2026-11-01T00:00:00.000Z", "token_based_billing": False,
             "quota_snapshots": {"premium_interactions": {"unlimited": False, "remaining": 120, "entitlement": 300, "percent_remaining": 40.0,
                                                          "credits_used": 0, "overage_count": 0}}}
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        body = json.dumps(copilot_server["doc"]).encode()
        self.send_response(200); self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)
srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
threading.Thread(target=srv.serve_forever, daemon=True).start()
url = f"http://127.0.0.1:{srv.server_address[1]}/usage"
copilot_server["doc"] = usage_doc
q = run("copilot-quota", [ev(30)], transcripts=tr, extra_env={"LLM_USAGE_COPILOT_URL": url})["copilot"]["quota"]
assert q and not q["unlimited"] and q["remaining"] == 120 and q["entitlement"] == 300 and q["reset_date"].startswith("2026-11-01") and q["source"] == "copilot-api /usage", q
copilot_server["doc"] = {"copilot_plan": "enterprise", "token_based_billing": True, "quota_reset_date": "2026-11-01",
                         "quota_snapshots": {"premium_interactions": {"unlimited": True, "credits_used": 301558, "percent_remaining": 100}}}
q = run("copilot-unlimited", [ev(30)], extra_env={"LLM_USAGE_COPILOT_URL": url})["copilot"]["quota"]
assert q["unlimited"] and q["credits_used"] == 301558 and q["token_based_billing"], q
copilot_server["doc"] = {"unexpected": "shape"}  # reachable but no premium_interactions: no quota, not a crash
c = run("copilot-badshape", [ev(30)], extra_env={"LLM_USAGE_COPILOT_URL": url})["copilot"]
assert c["quota"] is None and c["quota_note"], c

# throttle spans + series_by_provider + drift. Copilot throttles come from Claude Code transcripts only:
# type=system/api_error (one per retried attempt, error.status + retryInMs) and type=assistant/isApiErrorMessage.
def apierr(sec_ago, status, text="upstream rate limited", attempt=1, retry_ms=2000, **kw):
    return {"type": "system", "subtype": "api_error", "level": "error", "timestamp": ts(sec_ago), "uuid": f"e{sec_ago}-{status}-{attempt}", "sessionId": "s",
            "retryAttempt": attempt, "maxRetries": 10, "retryInMs": retry_ms,
            "error": {"status": str(status), "message": f"{status} {text}", "formatted": f"{status} {text}", "rateLimits": None}, **kw}
trc = [(1800, "claude-opus-5-5", 25), (120, "claude-opus-5-5", 50), (60, "claude-opus-5-5", 100)]  # last model: a Copilot (non-proxy-log) one
trq = [(1800, "claude-opus-5-5", 25), (300, "claude-opus-5-5", 50)]  # no success after the errors below, so spans are not cut short
def spans_of(d, provider=None): return [x for x in d["throttle_spans"] if provider in (None, x["provider"])]
def secs(iso): return dt.datetime.strptime(iso, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc).timestamp()
epoch = now.timestamp()

# Copilot retry chain (3 consecutive 429s) -> ONE span, ends at the last attempt + retryInMs (an estimate), transcript-derived
chain = [apierr(600, 429, attempt=1, retry_ms=2000), apierr(598, 429, attempt=2, retry_ms=4000), apierr(594, 429, attempt=3, retry_ms=8000)]
d = run("throttle-copilot", [ev(30)], transcripts=trc, transcript_lines=chain)
(cs,) = spans_of(d, "github-copilot")
assert cs["kind"] == "rate-limit" and cs["count"] == 3 and cs["source"] == "transcript" and cs["end_estimated"] and not cs["active"], cs
assert abs(secs(cs["start"]) - (epoch - 600)) < 3 and abs(secs(cs["end"]) - (epoch - 586)) < 3, cs
assert spans_of(d, "enmaas") == [] and "github-copilot" not in d["throttle_notes"] or "transcript-derived" in d["throttle_notes"]["github-copilot"], d["throttle_notes"]
# still going (retryInMs reaches past now) and no success since: active, end in the future
d = run("throttle-copilot-live", [ev(30)], transcripts=[(120, "claude-opus-5-5", 50)], transcript_lines=[apierr(20, 429, retry_ms=30000), apierr(18, 429, attempt=2, retry_ms=30000)])
(cs,) = spans_of(d, "github-copilot")
assert cs["active"] and cs["count"] == 2 and cs["end_estimated"] and 10 <= secs(cs["end"]) - epoch <= 14, cs
# a success after the last attempt ends the span at the success (observed, not estimated)
d = run("throttle-copilot-recovered", [ev(30)], transcripts=[(120, "claude-opus-5-5", 50), (10, "claude-opus-5-5", 50)],
        transcript_lines=[apierr(60, 429, retry_ms=600000)])
(cs,) = spans_of(d, "github-copilot")
assert not cs["end_estimated"] and not cs["active"] and abs(secs(cs["end"]) - (epoch - 10)) < 3, cs
# 402 = quota; 403 only when the body talks quota/limits; a plain 503 or 403 is not a throttle
d = run("throttle-copilot-quota", [ev(30)], transcripts=trq, transcript_lines=[apierr(100, 402, "You have exceeded your premium request allowance")])
(cs,) = spans_of(d, "github-copilot")
assert cs["kind"] == "quota" and cs["source"] == "transcript" and cs["end_estimated"] and cs["basis"] == "next-month-utc", cs
d = run("throttle-copilot-nonthrottle", [ev(30)], transcripts=trq, transcript_lines=[apierr(100, 503, "Service Unavailable"), apierr(90, 403, "forbidden"), apierr(80, 500, "boom"),
        apierr(70, 403, "quota exceeded for this model")])
assert [x["kind"] for x in spans_of(d, "github-copilot")] == ["quota"], spans_of(d)
# LiteLLM 429 ("No deployments available") is the hosted-only proxy's, never Copilot: not a Copilot span even when the session model is
# a Copilot one; the proxy log (4148, EnMaaS) owns it. Same for an untagged 429 whose session model is a proxy-log model (GLM).
litellm = apierr(100, 429, "No deployments available for selected model, Try again in 5 seconds. Passed model=rits/zai-org/glm-5-3", retry_ms=566)
d = run("throttle-litellm", [ev(300), err(100, 429, retry_after=60, error="No deployments available")], transcripts=trc, transcript_lines=[litellm])
assert spans_of(d, "github-copilot") == [] and [x["provider"] for x in spans_of(d)] == ["enmaas"], spans_of(d)
assert spans_of(d)[0]["source"] == "proxy-log" and spans_of(d)[0]["count"] == 1, spans_of(d)
assert d["throttle_notes"]["github-copilot"].startswith("no Copilot throttle data"), d["throttle_notes"]
d = run("throttle-glm-session", [ev(300)], transcripts=tr, transcript_lines=[apierr(100, 429, "Too Many Requests")])
assert spans_of(d, "github-copilot") == [], "429 in a session whose model the proxy log serves belongs to that proxy, not Copilot"
# a hard failure after retries are exhausted: assistant + isApiErrorMessage + apiErrorStatus
hard = {"type": "assistant", "timestamp": ts(40), "uuid": "hard1", "sessionId": "s", "isApiErrorMessage": True, "apiErrorStatus": 429, "error": "rate_limit",
        "message": {"model": "<synthetic>", "role": "assistant", "content": [{"type": "text", "text": "API Error: 429 Request rejected (429)"}]}}
d = run("throttle-copilot-hard", [ev(30)], transcripts=trc, transcript_lines=[hard])
assert [(x["kind"], x["count"]) for x in spans_of(d, "github-copilot")] == [("rate-limit", 1)], spans_of(d)
# no throttle anywhere: no spans, honest note (no invented Copilot throttle)
d = run("throttle-none", [ev(30)], transcripts=trc)
assert d["throttle_spans"] == [] and "no Copilot throttle data" in d["throttle_notes"]["github-copilot"], d["throttle_notes"]
# EnMaaS quota 429 (until next UTC month) overlapping a Copilot retry chain: two providers, two spans, overlapping in time
d = run("throttle-overlap", [ev(30, port="4147", requested="gpt-6-luna", served="gpt-6-luna"), err(400, 429, quota=True, error="Monthly token budget exhausted")], transcripts=trq,
        transcript_lines=[apierr(300, 429, retry_ms=240000), apierr(250, 429, attempt=2, retry_ms=270000)])
em, co = spans_of(d, "enmaas")[0], spans_of(d, "github-copilot")[0]
assert em["kind"] == "quota" and em["end_estimated"] and em["active"] and co["active"] and co["kind"] == "rate-limit", (em, co)
assert secs(em["start"]) < secs(co["start"]) < secs(em["end"]) and secs(co["end"]) < secs(em["end"]), (em, co)
# success ends a span (same provider + model); an unrelated model's success does not; repeated 429s inside one span merge
d = run("throttle-success", [err(300, 429, retry_after=3000), ev(200)])
(sp,) = spans_of(d)
assert not sp["end_estimated"] and abs(secs(sp["end"]) - (epoch - 200)) < 3 and not sp["active"] and sp["provider"] == "enmaas" and sp["count"] == 1, sp
d = run("throttle-other-model", [err(300, 429, retry_after=3000), ev(200, requested=DS, served=DS)])
(sp,) = spans_of(d)
assert sp["end_estimated"] and sp["active"], sp
d = run("throttle-merge", [err(300, 429, retry_after=3000), err(200, 429, retry_after=3000), err(100, 429, retry_after=3000)])
(sp,) = spans_of(d)
assert sp["count"] == 3 and sp["basis"] == "retry_after" and abs(secs(sp["end"]) - (epoch - 100 + 3000)) < 3, sp
# different proxies = different providers: two spans, one per provider
d = run("throttle-two-providers", [err(300, 429, retry_after=900, port="4142", requested=SON, served=SON), err(200, 429, retry_after=900)])
assert sorted(x["provider"] for x in spans_of(d)) == ["enmaas", "vertex"], spans_of(d)
# quota vs rate-limit stay separate kinds even on one provider
d = run("throttle-kinds", [err(300, 429, retry_after=900), err(250, 429, quota=True, error="token budget exhausted", requested=DS, served=DS)])
assert sorted(x["kind"] for x in spans_of(d)) == ["quota", "rate-limit"], spans_of(d)
# expired span (reset an hour+ ago, no success) is not reported; throwaway ports never appear
assert run("throttle-expired-spans", [err(7200, 429, retry_after=60), ev(30)])["throttle_spans"] == []
assert run("throttle-adhoc", [err(100, 429, port="4157", retry_after=300), ev(30)])["throttle_spans"] == []
# upstream-reported reset (logger fields reset_at + reset_source): not an estimate; the estimate sources stay estimates
d = run("throttle-upstream", [err(60, 429, retry_after=30, reset_at=epoch + 900, reset_source="upstream-header:retry-after")])
t = d["throttled"]
assert t["reset_source"] == "upstream-header:retry-after" and t["estimated"] is False and 880 <= t["seconds_left"] <= 905, t
(sp,) = spans_of(d)
assert sp["end_estimated"] is False and sp["reset_source"] == "upstream-header:retry-after" and sp["basis"] == "upstream-header:retry-after", sp
d = run("throttle-estimate-source", [err(60, 429, quota=True, reset_at=epoch + 5000, reset_source="estimate:next-month-utc")])
assert d["throttled"]["estimated"] is True and spans_of(d)[0]["end_estimated"] is True, d["throttled"]
# logger drift notes: deduplicated per (kind, detail, hint, proxy), counted, newest first; absent field = []
dr = {"kind": "unhandled_header", "detail": "x-new-reset", "hint": "parse x-new-reset in hosted_only_hooks.py"}
d = run("drift", [ev(100, drift=[dr]), ev(50, drift=[dr, {"kind": "shape_changed", "detail": "error.type", "hint": "update the 429 body shape check"}]),
                  ev(40, port="4147", drift=[dr]), ev(8 * 86400, drift=[{"kind": "estimate_mismatch", "detail": "old", "hint": "too old"}]),
                  ev(30, drift="not a list"), ev(20, drift=[{"kind": "x"}])])
assert d["drift"][0]["proxy"] == "codex-hosted-only", "newest first"
assert sorted((x["kind"], x["detail"], x["count"], x["proxy"]) for x in d["drift"]) == [
    ("shape_changed", "error.type", 1, "hosted-only"), ("unhandled_header", "x-new-reset", 1, "codex-hosted-only"),
    ("unhandled_header", "x-new-reset", 2, "hosted-only")], d["drift"]
assert all(x["hint"] and x["last_seen"].endswith("Z") for x in d["drift"]), d["drift"]
assert run("drift-none", [ev(30)])["drift"] == []
# series_by_provider: per-minute requests per provider (named proxies + Copilot transcripts), 60 buckets
d = run("series-providers", [ev(30), ev(40), ev(300, port="4142", requested=SON, served=SON), ev(1200, port="4147", requested="gpt-6-luna", served="gpt-6-luna")], transcripts=trc)
sbp = d["series_by_provider"]
rows = {r["key"]: r for r in sbp["providers"]}
assert sbp["bucket_s"] == 60 and set(rows) == {"enmaas", "vertex", "github-copilot"}, rows.keys()
assert all(len(r["requests"]) == 60 for r in rows.values()) and sum(rows["enmaas"]["requests"]) == 3 and sum(rows["github-copilot"]["requests"]) == 3, rows
assert rows["enmaas"]["label"] == "EnMaaS" and [r["key"] for r in sbp["providers"]][-1] == "vertex", sbp["providers"]
assert sum(sum(v) for v in d["series"]["by_vendor"].values()) == 7, d["series"]["by_vendor"]

# copilot quota used up (copilot-api /usage): premium + 5Hour/Weekly session limits become quota spans with GitHub's reset
copilot_server["doc"] = {"copilot_plan": "enterprise", "quota_reset_date": "2999-11-01",
    "quota_snapshots": {"premium_interactions": {"unlimited": False, "remaining": 0, "entitlement": 300, "percent_remaining": 0.0},
                        "5Hour-Session-RateLimits": {"percent_remaining": 0, "reset_date": "2999-10-30T05:00:00Z", "entitlement": 100},
                        "Weekly-Session-RateLimits": {"percent_remaining": 40, "reset_date": "2999-11-03T00:00:00Z"}}}
d = run("throttle-quota-usage", [ev(30)], transcripts=trq, extra_env={"LLM_USAGE_COPILOT_URL": url})
qs = spans_of(d, "github-copilot")
assert sorted(x["basis"] for x in qs) == ["copilot-api /usage: 5Hour-Session-RateLimits used up", "copilot-api /usage: premium interactions used up"], qs
assert all(x["kind"] == "quota" and x["source"] == "quota" and not x["end_estimated"] and x["start_estimated"] and x["active"] for x in qs), qs
assert {x["end"] for x in qs} == {"2999-11-02T00:00:00Z", "2999-10-30T05:00:00Z"}, qs  # bare date resets at the end of that UTC day
assert d["copilot"]["quota"]["limits"][1]["percent_remaining"] == 40, d["copilot"]["quota"]
# a 402 seen in a transcript lasts until GitHub's reset when /usage knows it
copilot_server["doc"] = {"quota_reset_date": "2999-11-01", "quota_snapshots": {"premium_interactions": {"unlimited": False, "remaining": 5, "entitlement": 300, "percent_remaining": 2}}}
d = run("throttle-402-reset", [ev(30)], transcripts=trq, transcript_lines=[apierr(100, 402, "premium requests exhausted")], extra_env={"LLM_USAGE_COPILOT_URL": url})
(cs,) = spans_of(d, "github-copilot")
assert cs["kind"] == "quota" and not cs["end_estimated"] and cs["end"] == "2999-11-02T00:00:00Z" and cs["reset_source"], cs
srv.shutdown()

# traffic share (status-item logos): vendors from the served model, providers from the proxy port
d = run("share-single", [ev(30), ev(60)])
sh = d["share"]
assert sh["window"] == "15m" and sh["metric"] == "requests" and sh["total"] == 2, sh
assert [(m["key"], m["vendor"], m["share"], m["requests"]) for m in sh["models"]] == [("glm", "glm", 1.0, 2)], sh["models"]
assert [(p["key"], p["label"], p["share"]) for p in sh["providers"]] == [("enmaas", "EnMaaS", 1.0)], sh["providers"]
assert sh["models"][0]["models"] == ["glm-5.3"] and sh["models"][0]["tokens"] == 20, sh["models"]
mix = [ev(30), ev(40), ev(50), ev(60, port="4142", requested=SON, served=SON), ev(70, port="4142", requested=SON, served=SON),
       ev(80, port="4147", requested="gpt-6-luna", served="gpt-6-luna")]
d = run("share-mix", mix)
sh = d["share"]
assert [m["key"] for m in sh["models"]] == ["glm", "claude", "openai"], sh["models"]
assert abs(sum(m["share"] for m in sh["models"]) - 1) < 1e-3 and abs(sum(p["share"] for p in sh["providers"]) - 1) < 1e-3, sh
assert [round(m["share"], 3) for m in sh["models"]] == [0.5, 0.333, 0.167], sh["models"]
assert [(p["key"], round(p["share"], 3)) for p in sh["providers"]] == [("enmaas", 0.667), ("vertex", 0.333)], sh["providers"]
# Muse is its own vendor key: reusing "other" (model_vendor's unmatched fallback)
# would merge it with unknown models and flip the row's label with event order
sh = run("share-muse", [ev(60, requested=DS, served="made-up-7b"), ev(30, requested=DS, served=MUSE)])["share"]
assert [(m["key"], m["label"], m["vendor"]) for m in sh["models"]] == [("muse", "Muse", "muse"), ("other", "Other", "other")], sh["models"]
# window / metric flags; events older than the window drop out, and an all-zero-token window falls back to requests
d = run("share-1h", [ev(30), ev(1800, port="4142", requested=SON, served=SON)], cli=["--share-window", "1h"])
assert d["share"]["window"] == "1h" and {m["key"] for m in d["share"]["models"]} == {"glm", "claude"}, d["share"]
assert [m["key"] for m in run("share-15m", [ev(30), ev(1800, port="4142", requested=SON, served=SON)])["share"]["models"]] == ["glm"]
tok = [ev(30, **{"in": 10, "out": 0}), ev(40, port="4142", requested=SON, served=SON, **{"in": 90, "out": 0})]
d = run("share-tokens", tok, cli=["--share-metric", "tokens"])
assert d["share"]["metric"] == "tokens" and [(m["key"], m["share"]) for m in d["share"]["models"]] == [("claude", 0.9), ("glm", 0.1)], d["share"]
assert run("share-requests", tok)["share"]["models"][0]["share"] == 0.5
d = run("share-tokens-none", [ev(30, **{"in": 0, "out": 0})], cli=["--share-metric", "tokens"])
assert d["share"]["metric"] == "requests" and d["share"]["metric_requested"] == "tokens", d["share"]
# copilot transcript calls (models absent from the proxy log) are attributed to github-copilot
d = run("share-copilot", [ev(30)], transcripts=tr)
sh = d["share"]
assert [(m["key"], m["requests"]) for m in sh["models"]] == [("claude", 2), ("glm", 1)], sh["models"]
assert [(p["key"], p["label"], p["requests"]) for p in sh["providers"]] == [("github-copilot", "GitHub Copilot", 2), ("enmaas", "EnMaaS", 1)], sh["providers"]
# idle: nothing in the window -> empty clusters, not an error
sh = run("share-idle", [])["share"]
assert sh["models"] == [] and sh["providers"] == [] and sh["total"] == 0, sh
# unknown model family -> other
sh = run("share-unknown", [ev(30, requested="mistral-large", served="mistral-large")])["share"]
assert [(m["key"], m["label"]) for m in sh["models"]] == [("other", "Other")], sh["models"]
# LLM_USAGE_PROVIDER_MAP: port or proxy name -> logo key[:label]; unmapped named ports keep the built-in table
d = run("share-provider-map", [ev(30), ev(40, port="4147"), ev(50, port="4142")],
        extra_env={"LLM_USAGE_PROVIDER_MAP": "4148=anthropic,codex-hosted-only=mine:My Proxy"})
assert {p["key"]: p["label"] for p in d["share"]["providers"]} == {"anthropic": "Anthropic", "mine": "My Proxy", "vertex": "Vertex AI"}, d["share"]["providers"]
# only the named proxies count: a throwaway test proxy on an ad-hoc port is not part of the share
assert run("share-adhoc", [ev(30, port="4999")])["share"]["total"] == 0

# fleet: a peer's usage pulled over the local: transport (a second state dir standing in for
# another machine's ssh export) merges into every view; per-proxy rows stay this-machine-only
import time as _time
peer = tempfile.mkdtemp(dir=tmp)
old_month = (now - dt.timedelta(days=45)).strftime("%Y-%m")
with open(f"{peer}/events-{now:%Y-%m}.jsonl", "w") as h:
    h.write(json.dumps(ev(45, requested=DS, served=DS)) + "\n")           # peer traffic, 45s ago (other model: must not clear the 429 below)
    h.write(json.dumps(err(120, 429, retry_after=300)) + "\n")           # peer 429, reset still in the future
with open(f"{peer}/events-{old_month}.jsonl", "w") as h:                 # history beyond the 7d first sync
    h.write(json.dumps(ev(45 * 86400)) + "\n")
with open(f"{peer}/inflight-4148-777.json", "w") as h:                   # a live in-flight request on the peer
    json.dump({"pid": os.getpid(), "port": "4148", "requests": {"r1": {"t": _time.time() - 7, "model": GLM, "requested": GLM}}}, h)
with open(f"{peer}/proxy-sync.json", "w") as h:                          # the peer's Go-proxy update state (llm-proxy-sync --status-json cache)
    json.dump({"checked_at": _time.time() - 30, "proxies": [
        {"name": "glm-codex", "port": 4148, "state": "current", "why": ""},
        {"name": "enmaas", "port": 4146, "state": "pending", "why": "knobs"}]}, h)
agg = tempfile.mkdtemp(dir=tmp)
# an empty config dir: LLM_USAGE_FLEET adds peerA, it must not also pull in the
# developer's own ~/.config/llm-usage/fleet.json ssh peers
fenv = {"LLM_USAGE_FLEET": f"peerA=local:{peer}", "LLM_USAGE_CONFIG_DIR": tempfile.mkdtemp(dir=tmp)}
def agg_run(*cli, **kw):
    res = subprocess.run([sys.executable, usage, *cli], capture_output=True, text=True, timeout=120,
                         env={**os.environ, "LLM_USAGE_DIR": agg, **fenv, **(kw.get("extra_env") or {})})
    assert res.returncode == 0, (cli, res.stderr)
    return res.stdout
# export: meta line, host+eid on every event, transcript fill pre-attributed to :4141, --inflight records
out = agg_run("export", "--since", "1h", "--inflight", extra_env={"LLM_USAGE_DIR": peer})
lines = [json.loads(l) for l in out.splitlines()]
meta, recs = lines[0], lines[1:]
assert meta["_export"] == 1 and meta["host"] and set(meta["months"]) == {old_month, f"{now:%Y-%m}"}, meta
assert meta["proxy_sync"] and [p["state"] for p in meta["proxy_sync"]["proxies"]] == ["current", "pending"], meta
flights = [r for r in recs if r.get("inflight")]
assert len(flights) == 1 and flights[0]["port"] == "4148" and flights[0]["model"] == "glm-5.3" and flights[0]["id"].endswith("r1"), flights
evs = [r for r in recs if not r.get("inflight")]
assert len(evs) == 2 and all(e["host"] == meta["host"] and e["eid"] for e in evs), evs
assert len({e["eid"] for e in evs}) == 2, evs
# transcript-derived export rows arrive pre-attributed to copilot-api (the aggregator must not re-derive them)
tpeer = tempfile.mkdtemp(dir=tmp)
tclaude = tempfile.mkdtemp(dir=tmp)
os.makedirs(f"{tclaude}/p")
with open(f"{tclaude}/p/s.jsonl", "w") as h:
    h.write(json.dumps({"type": "assistant", "timestamp": ts(30), "uuid": "u0", "sessionId": "s",
                        "message": {"id": "m0", "model": SON, "usage": {"input_tokens": 10, "output_tokens": 4, "cache_read_input_tokens": 100}}}) + "\n")
res = subprocess.run([sys.executable, usage, "export", "--since", "1h"], capture_output=True, text=True, timeout=60,
                     env={**os.environ, "LLM_USAGE_DIR": tpeer, "LLM_USAGE_CLAUDE_DIRS": tclaude, "LLM_USAGE_CODEX_DIRS": tempfile.mkdtemp(dir=tmp)})
assert res.returncode == 0, res.stderr
(trow,) = [json.loads(l) for l in res.stdout.splitlines() if not l.startswith('{"_export"')]
assert trow["port"] == "4141" and trow["via"] == "transcript" and trow["host"] and trow["eid"] and trow["served"] == SON, trow
# pull: first sync = last 7d, then 30d backfill chunks until the peer's oldest month; re-pull dedups by eid
agg_run("fleet", "refresh", "--force")
pulled = sorted(glob.glob(f"{agg}/fleet/peerA/events-*.jsonl"))
assert [os.path.basename(p) for p in pulled] == [f"events-{now:%Y-%m}.jsonl"], pulled  # 45d-old event not yet pulled
first = [json.loads(l) for l in open(pulled[0])]
assert len(first) == 2 and all(e["host"] == "peerA" and e["eid"] for e in first), first
st = json.load(open(f"{agg}/fleet/peerA/status.json"))
assert st["last_ok"] and st["last_error"] is None and st["months"] == [old_month, f"{now:%Y-%m}"] and not st["backfilled"], st
psnap = json.load(open(f"{agg}/fleet/peerA/proxy-sync.json"))  # the pull persisted the peer's proxy-update state
assert psnap["pulled_at"] and psnap["peer_t"] and [p["state"] for p in psnap["doc"]["proxies"]] == ["current", "pending"], psnap
agg_run("fleet", "refresh", "--force")  # backfill chunk reaches the 45d-old event; incremental re-pull dedups
agg_run("fleet", "refresh", "--force")
pulled = sorted(glob.glob(f"{agg}/fleet/peerA/events-*.jsonl"))
assert [os.path.basename(p) for p in pulled] == [f"events-{old_month}.jsonl", f"events-{now:%Y-%m}.jsonl"], pulled
st = json.load(open(f"{agg}/fleet/peerA/status.json"))
assert st["backfilled"], st
total = sum(len([l for l in open(p) if l.strip()]) for p in pulled)
assert total == 3, total  # 2 fresh + 1 backfilled, no duplicates from the three refreshes
# CLI: --by host / --host filter over local + fleet
rows = {r["key"]["host"]: r["n"] for r in json.loads(agg_run("summary", "--since", "1h", "--by", "host", "--json"))}
assert rows == {"peerA": 2}, rows  # the agg dir has no local events yet
assert {r["key"]["host"] for r in json.loads(agg_run("summary", "--since", "all", "--by", "host", "--json"))} == {"peerA"}, "all: backfilled event is there too"
out = agg_run("summary", "--since", "1h", "--host", "peerA", "--json")
assert sum(r["n"] for r in json.loads(out)) == 2, out
out = agg_run("summary", "--since", "1h", "--host", "all", "--json")
assert sum(r["n"] for r in json.loads(out)) == 2, out  # --host all = no filter, like the dashboard dropdown
assert "peerA" in agg_run("status") and "fleet" in agg_run("status")
assert "peerA" in agg_run("fleet", "hosts")
# pre-deployment history: usage that predates this feature shipping on the peer still
# backfills — the proxy log's months drive the walk, and copilot-era transcript usage
# rides the same chunks (a local_dir entry naming its own claude_dirs stands in for the
# peer's transcript root)
oldpeer = tempfile.mkdtemp(dir=tmp)
oldclaude = tempfile.mkdtemp(dir=tmp)
os.makedirs(f"{oldclaude}/proj")
d100, d80 = now - dt.timedelta(days=100), now - dt.timedelta(days=80)
with open(f"{oldpeer}/events-{d100:%Y-%m}.jsonl", "w") as h:
    h.write(json.dumps(ev(100 * 86400)) + "\n")      # proxy log predating everything
with open(f"{oldpeer}/events-{now:%Y-%m}.jsonl", "w") as h:
    h.write(json.dumps(ev(300)) + "\n")               # this week's traffic
tpath = f"{oldclaude}/proj/old.jsonl"
with open(tpath, "w") as h:                           # copilot-era transcript usage, 80d ago
    h.write(json.dumps({"type": "assistant", "timestamp": ts(80 * 86400), "uuid": "ou0", "sessionId": "os",
                        "message": {"id": "om0", "model": SON, "usage": {"input_tokens": 7, "output_tokens": 6, "cache_read_input_tokens": 70}}}) + "\n")
os.utime(tpath, (d80.timestamp(), d80.timestamp()))   # an old session file: mtime matches its age
cfg2 = tempfile.mkdtemp(dir=tmp)
with open(f"{cfg2}/fleet.json", "w") as h:
    json.dump({"hosts": [{"name": "oldpeer", "local_dir": oldpeer, "claude_dirs": oldclaude}]}, h)
agg2 = tempfile.mkdtemp(dir=tmp)
fenv2 = {"LLM_USAGE_CONFIG_DIR": cfg2, "LLM_USAGE_FLEET": ""}  # empty: not off, hosts come from the config file
for _ in range(12):  # first sync + one 30d chunk per refresh until the oldest month is covered
    res = subprocess.run([sys.executable, usage, "fleet", "refresh", "--force"], capture_output=True, text=True, timeout=120,
                         env={**os.environ, "LLM_USAGE_DIR": agg2, **fenv2})
    assert res.returncode == 0, res.stderr
    st = json.load(open(f"{agg2}/fleet/oldpeer/status.json"))
    if st.get("backfilled"):
        break
assert st["backfilled"], st
rows = [json.loads(r) for p in sorted(glob.glob(f"{agg2}/fleet/oldpeer/events-*.jsonl")) for r in open(p)]
assert len(rows) == 3, rows  # 100d proxy + 80d transcript + this week
old_ts = next(r for r in rows if r.get("id") == "om0")
assert old_ts["port"] == "4141" and old_ts["via"] == "transcript" and old_ts["host"] == "oldpeer", old_ts
assert any(r["t"] < now.timestamp() - 99 * 86400 for r in rows), "the 100d-old proxy event must be pulled"
out = subprocess.run([sys.executable, usage, "summary", "--since", "all", "--by", "host", "--json"], capture_output=True, text=True,
                     timeout=60, env={**os.environ, "LLM_USAGE_DIR": agg2, **fenv2})
assert {r["key"]["host"]: r["n"] for r in json.loads(out.stdout)} == {"oldpeer": 3}, out.stdout
# peer transcript rows are labelled by their client like local ones (menubar keeps the :4141 attribution)
out = subprocess.run([sys.executable, usage, "summary", "--since", "all", "--by", "proxy", "--json"], capture_output=True, text=True,
                     timeout=60, env={**os.environ, "LLM_USAGE_DIR": agg2, **fenv2})
labels = {r["key"]["proxy"] for r in json.loads(out.stdout)}
assert "claude" in labels and "copilot-api" not in labels and "hosted-only" in labels, labels

# menubar-data: fleet-wide totals, per-host block, peer throttle + in-flight, host-tagged last_error
aggsync = {"checked_at": _time.time() - 10, "proxies": [
    {"name": "copilot", "port": 4141, "state": "current", "why": ""},
    {"name": "glm-codex", "port": 4148, "state": "current", "why": ""}]}
json.dump(aggsync, open(f"{agg}/proxy-sync.json", "w"))
d = run("fleet", [ev(30), err(50, 500)], state=agg, extra_env=fenv)
fb = d["fleet"]
assert fb["enabled"] and [(h["name"], h["state"]) for h in fb["hosts"]] == [("peerA", "up")], fb
h = fb["hosts"][0]
assert h["m15"]["requests"] == 2 and h["m15"]["errors"]["429"] == 1 and h["inflight"]["count"] == 1 and h["backfilled"], h
assert len(h["series"]) == 60 and sum(h["series"]) == 2 and sum(h["errors"]) == 1, (h["series"], h["errors"])  # per-host 60-min series for the window hover
assert len(h["tps"]) == 60 and round(sum(h["tps"]), 2) in (0.16, 0.17), h["tps"]  # per-host tok/s for the tokens chart's hover filter (2 events x out=5, one or two minute buckets)
assert d["totals"]["m15"]["requests"] == 4, d["totals"]  # 2 local + 2 peer
assert d["throttled"] and d["throttled"]["proxy"] == "hosted-only@peerA" and d["throttled"]["host"] == "peerA", d["throttled"]
# spans are per host: the local success must not end the peer's 429 span; the local error (50s) is newer than the peer's (120s)
sp = [s for s in d["throttle_spans"] if s["provider"] == "enmaas"]
assert sp and all(s["active"] for s in sp), sp
assert d["last_error"] and d["last_error"]["proxy"] == "hosted-only" and d["last_error"]["status"] == "500", d["last_error"]
assert d["inflight"]["count"] == 1 and d["inflight"]["requests"][0]["host"] == "peerA", d["inflight"]
assert next(p for p in d["proxies"] if p["port"] == 4148)["m15"]["requests"] == 2, "per-proxy rows must stay this-machine-only"
# the counts the float's header reads are fleet-wide too: the peer's 429 lands
# in totals (the local 5xx likewise), and the proxy-update state is fleet-wide —
# the peer's pending proxy is named, with full coverage reported
assert d["totals"]["m15"]["errors"] == {"429": 1, "5xx": 1, "other": 0}, d["totals"]
ps = d["proxy_sync"]
assert ps["state"] == "pending" and ps["pending"] == ["peerA: enmaas (:4146)"] and ps["unknown"] == [], ps
assert ps["fleet"] == {"machines": 2, "reporting": 2} and [hh["host"] for hh in ps["hosts"]] == ["local", "peerA"], ps
# --source filters fleet events by their origin too (peer proxy rows are not claude transcripts)
assert sum(r["n"] for r in json.loads(agg_run("summary", "--since", "1h", "--source", "proxy", "--json"))) == 4  # 2 local + 2 peer
assert sum(r["n"] for r in json.loads(agg_run("summary", "--since", "1h", "--source", "claude", "--json"))) == 0
# a peer with no config: fleet disabled, nothing changes
d = run("no-fleet", [ev(30)])
assert d["fleet"] == {"enabled": False} and d["totals"]["m15"]["requests"] == 1, d.get("fleet")

# Go-proxy update state (the float's checkmark): read from llm-proxy-sync's
# status-json cache, refreshed by the kick (off in tests) — current, pending
# with shared-port merge, watcher (busy), unknown when there is no cache, stale.
def sync_state(name, doc, events=(ev(30),)):
    st = tempfile.mkdtemp(dir=tmp)
    if doc is not None:
        json.dump(doc, open(f"{st}/proxy-sync.json", "w"))
    return run(name, list(events), state=st)
d = sync_state("proxy-cur", {"checked_at": _time.time(), "proxies": [
    {"name": "copilot", "port": 4141, "state": "current", "why": ""},
    {"name": "glm-codex", "port": 4148, "state": "current", "why": ""},
    {"name": "glm-claude", "port": 4148, "state": "current", "why": ""}]})
ps = d["proxy_sync"]
assert ps["state"] == "current" and ps["pending"] == [] and ps["watcher"] == [] and ps["unknown"] == [], ps
assert ps["fleet"] == {"machines": 1, "reporting": 1} and ps["hosts"][0]["host"] == "local", ps
d = sync_state("proxy-pend", {"checked_at": _time.time(), "proxies": [
    {"name": "copilot", "port": 4141, "state": "current", "why": ""},
    {"name": "glm-codex", "port": 4148, "state": "pending", "why": "hooks"},
    {"name": "glm-claude", "port": 4148, "state": "current", "why": ""}]})
assert d["proxy_sync"]["state"] == "pending" and d["proxy_sync"]["pending"] == ["glm-codex/glm-claude (:4148)"], d["proxy_sync"]
d = sync_state("proxy-watcher", {"checked_at": _time.time(), "proxies": [
    {"name": "copilot", "port": 4141, "state": "watcher", "why": "busy"}]})
assert d["proxy_sync"]["state"] == "pending" and d["proxy_sync"]["watcher"] == ["copilot (:4141)"], d["proxy_sync"]
d = sync_state("proxy-unknown", None)
assert d["proxy_sync"]["state"] == "unknown" and d["proxy_sync"]["unknown"] == ["local"] and d["proxy_sync"]["age_s"] is None, d["proxy_sync"]
d = sync_state("proxy-stale", {"checked_at": _time.time() - 4000, "proxies": [
    {"name": "copilot", "port": 4141, "state": "current", "why": ""}]})
assert d["proxy_sync"]["state"] == "unknown" and "old" in d["proxy_sync"]["hosts"][0]["why"], d["proxy_sync"]

# fleet-wide proxy state, degraded: a reachable peer that published no proxy
# state and an unreachable peer both read as unknown — never an all-clear
d = run("proxy-degraded", [ev(30)], extra_env={"LLM_USAGE_FLEET": f"peerB=local:{peer},dead=127.0.0.1",
                                               "LLM_USAGE_CONFIG_DIR": tempfile.mkdtemp(dir=tmp)})
ps = d["proxy_sync"]
assert ps["state"] == "unknown", ps
assert "local" in ps["unknown"] and "peerB" in ps["unknown"] and "dead" in ps["unknown"], ps
assert ps["fleet"] == {"machines": 3, "reporting": 0}, ps

# usage aggregation is fleet-wide: a peer's vision reroute and 5xx land in this
# machine's reroute counts / error totals (the float's header), not just in the
# peer's own rows
peer2 = tempfile.mkdtemp(dir=tmp)
with open(f"{peer2}/events-{now:%Y-%m}.jsonl", "w") as h:
    h.write(json.dumps(ev(40, requested=GLM, served=DS)) + "\n")          # vision reroute on the peer
    h.write(json.dumps(err(35, 500, requested=GLM, served=GLM)) + "\n")   # peer 5xx
agg3 = tempfile.mkdtemp(dir=tmp)
fenv3 = {"LLM_USAGE_FLEET": f"peerC=local:{peer2}", "LLM_USAGE_CONFIG_DIR": tempfile.mkdtemp(dir=tmp)}
subprocess.run([sys.executable, usage, "fleet", "refresh", "--force"], capture_output=True, text=True, timeout=60,
               env={**os.environ, "LLM_USAGE_DIR": agg3, **fenv3})
d = run("fleet-reroutes", [ev(30)], state=agg3, extra_env=fenv3)
assert d["reroutes_15m"] == 1 and d["reroutes_kinds_15m"].get("vision") == 1, d.get("reroutes_kinds_15m")
assert d["totals"]["m15"]["errors"]["5xx"] == 1 and d["totals"]["m15"]["requests"] == 3, d["totals"]

# fleet in-flight streaming: `watch-inflight` on the peer (hello, snapshot on change,
# heartbeat while unchanged) + `fleet stream` on the aggregator (local: transport) pushing
# into the same fleet/<host>/inflight.json the pull fills, singleton via flock
import queue
wenv = {**os.environ, "LLM_USAGE_DIR": peer, "LLM_USAGE_WATCH_HEARTBEAT": "1"}
wp = subprocess.Popen([sys.executable, usage, "watch-inflight", "--interval", "0.05"],
                      stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=wenv)
wq = queue.Queue()
def _wp_reader():
    for line in wp.stdout:
        wq.put(line)
threading.Thread(target=_wp_reader, daemon=True).start()
def wline(timeout=15):
    line = wq.get(timeout=timeout)  # a hung watcher fails the test instead of hanging it
    return json.loads(line)
hello = wline()
assert hello["_watch"] == 1 and hello["host"], hello
snap = wline()
assert len(snap["requests"]) == 1 and snap["requests"][0]["id"].endswith("r1") and snap["requests"][0]["port"] == "4148", snap
assert snap["requests"][0]["model"] == "glm-5.3" and snap["t"] > 0, snap
hb = wline()  # unchanged set: heartbeat re-emits, so a long request never looks gone quiet
assert hb["requests"] == snap["requests"], (hb, snap)
with open(f"{peer}/inflight-4148-777.json", "w") as h:  # a second request starts on the peer
    json.dump({"pid": os.getpid(), "port": "4148",
               "requests": {"r1": {"t": _time.time() - 7, "model": GLM, "requested": GLM},
                            "r2": {"t": _time.time() - 2, "model": DS, "requested": DS}}}, h)
snap = wline()
assert {r["id"].rsplit(":", 1)[-1] for r in snap["requests"]} == {"r1", "r2"}, snap
wp.terminate()
wp.wait(10)
# aggregator side: fleet stream (local peer) fills the cache, tracks changes, exits on SIGTERM
sp = subprocess.Popen([sys.executable, usage, "fleet", "stream"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                      env={**os.environ, "LLM_USAGE_DIR": agg, "LLM_USAGE_STREAM_RESCAN": "1", **fenv})
snap_path = f"{agg}/fleet/peerA/inflight.json"
def streamed_at(path, expect, timeout=15):
    deadline = _time.time() + timeout
    doc = None
    while _time.time() < deadline:
        try:
            doc = json.load(open(path))
        except (OSError, ValueError):
            doc = None
        if doc is not None and {r["id"].rsplit(":", 1)[-1] for r in doc["requests"]} == expect:
            return doc
        _time.sleep(0.1)
    raise AssertionError(f"stream never produced {expect} at {path}: {doc}")
def streamed(expect, timeout=15):
    return streamed_at(snap_path, expect, timeout)
doc = streamed({"r1", "r2"})
assert doc["t"] > _time.time() - 10 and all(r["model"] for r in doc["requests"]), doc
# a running stream is a singleton: a second fleet stream exits immediately, exit 0
res = subprocess.run([sys.executable, usage, "fleet", "stream"], capture_output=True, text=True, timeout=30,
                     env={**os.environ, "LLM_USAGE_DIR": agg, **fenv})
assert res.returncode == 0, (res.stdout, res.stderr)
# config reconciliation: a peer added to fleet.json while the singleton runs gets its
# thread on the next rescan (later `fleet stream` kicks exit on the held flock, so
# nothing else would ever start it)
peer2 = tempfile.mkdtemp(dir=tmp)
with open(f"{peer2}/inflight-4148-888.json", "w") as h:
    json.dump({"pid": os.getpid(), "port": "4148", "requests": {"rB": {"t": _time.time() - 3, "model": GLM, "requested": GLM}}}, h)
with open(f"{fenv['LLM_USAGE_CONFIG_DIR']}/fleet.json", "w") as h:
    json.dump({"hosts": [{"name": "peerB", "local_dir": peer2}]}, h)
docB = streamed_at(f"{agg}/fleet/peerB/inflight.json", {"rB"})
assert docB["t"] > _time.time() - 10, docB
with open(f"{peer}/inflight-4148-777.json", "w") as h:  # r2 finishes: the next snapshot drops it
    json.dump({"pid": os.getpid(), "port": "4148", "requests": {"r1": {"t": _time.time() - 7, "model": GLM, "requested": GLM}}}, h)
doc = streamed({"r1"})
sp.terminate()
assert sp.wait(10) == 0, "fleet stream must exit cleanly on SIGTERM"
os.unlink(f"{fenv['LLM_USAGE_CONFIG_DIR']}/fleet.json")  # config back to env-only peerA for the views below
# the streamed snapshot feeds the same views the pull does (menubar-data reads the same file)
d = run("fleet-stream", [], state=agg, extra_env=fenv)
assert d["inflight"]["count"] == 1 and d["inflight"]["requests"][0]["host"] == "peerA", d["inflight"]
assert d["fleet"]["hosts"][0]["inflight"]["count"] == 1, d["fleet"]["hosts"][0]

# in-flight tracking in the proxy logger (stub litellm so it runs without the proxy venv)
state = tempfile.mkdtemp(dir=tmp)
os.environ["LLM_USAGE_DIR"] = state
sys.path.insert(0, os.path.join(os.path.dirname(usage)))
import types, time
for name in ("litellm", "litellm.integrations", "litellm.integrations.custom_logger"):
    sys.modules[name] = types.ModuleType(name)
sys.modules["litellm"].callbacks = []
class CustomLogger:
    def __init__(self, *a, **k): pass
sys.modules["litellm.integrations.custom_logger"].CustomLogger = CustomLogger
sys.argv = ["litellm", "--port", "4999"]
import litellm_usage_log as u
dead_file = f"{state}/inflight-4999-{dead.pid}.json"
open(dead_file, "w").write("{}")
log = u.UsageLog()
assert not os.path.exists(dead_file), "dead-pid in-flight file of this port must be cleaned at startup"
path = f"{state}/inflight-4999-{os.getpid()}.json"
kw = {"litellm_call_id": "call-1", "litellm_params": {"metadata": {"model_group": "claude-sonnet-5-5"}}}
log.log_pre_api_call("glm", [], kw)
log.log_pre_api_call("glm", [], {"litellm_call_id": "call-2"})
doc = json.load(open(path))
assert set(doc["requests"]) == {"call-1", "call-2"} and doc["requests"]["call-1"]["requested"] == "claude-sonnet-5-5" and doc["pid"] == os.getpid(), doc
assert oct(os.stat(path).st_mode & 0o777) == "0o600"
log.log_success_event({"litellm_call_id": "call-1", "model": "glm"}, None, now, now)
assert set(json.load(open(path))["requests"]) == {"call-2"}, "success must clear the id"
log.log_failure_event({"standard_logging_object": {"id": "call-2"}, "model": "glm"}, None, now, now)
assert json.load(open(path))["requests"] == {}, "failure (id from standard_logging_object) must clear the id"
log._inflight["old"] = {"t": time.time() - u.INFLIGHT_STALE_S - 5, "model": "glm", "requested": "glm"}
log.log_pre_api_call("glm", [], {"litellm_call_id": "call-3"})
assert set(json.load(open(path))["requests"]) == {"call-3"}, "entries older than the stale limit are pruned on write"
log.log_pre_api_call("glm", [], None)  # malformed hook args never raise

# serve-side probe caching (MENUBAR_PROBE_TTL): menubar_data must not re-spawn
# the probe/lsof/ps checks on every poll — the helper polls every 30 s and the
# subprocesses were ~1/3 of a poll's compute. CLI runs are one-shot processes
# (cold cache), so exercise it in-process: a second menubar_data within the TTL
# must not re-invoke probe/proxy_logging_on, and TTL expiry must.
import importlib.machinery, importlib.util
os.environ["LLM_USAGE_COPILOT_URL"] = "http://127.0.0.1:9/usage"
loader = importlib.machinery.SourceFileLoader("llu_probe_cache", usage)
spec = importlib.util.spec_from_loader("llu_probe_cache", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)
counts = {"probe": 0, "logging": 0}
mod.probe = lambda port: counts.__setitem__("probe", counts["probe"] + 1) or True
mod.proxy_logging_on = lambda port, config: counts.__setitem__("logging", counts["logging"] + 1) or False
n = len(mod.PROXIES)
d = mod.menubar_data()
d = mod.menubar_data()
assert counts == {"probe": n, "logging": n}, (counts, n)  # within the TTL: nothing re-spawned
assert d["proxies"] and all(p["state"] == "up" and p["logging"] is False for p in d["proxies"]), d["proxies"]
mod.MENUBAR_PROBE_TTL = 0.05
time.sleep(0.06)
mod.menubar_data()
assert counts == {"probe": 2 * n, "logging": 2 * n}, (counts, n)  # expiry: everything re-spawned
PY

# menubar reload: rebuild-when-stale + restart decisions, fully offline.
# swiftc and launchctl are stubs; a "running helper" is a background process
# holding the real flock protocol on STATE/menubar.lock; a "rebuilt binary"
# is a script the swiftc stub writes that grabs the lock the same way.
python3 - "$usage" "$tmp" <<'PY' || fail "menubar reload scenarios"
import fcntl, os, subprocess, sys, tempfile, time
usage, tmp = sys.argv[1:3]
bindir = tempfile.mkdtemp(dir=tmp)
state = tempfile.mkdtemp(dir=tmp)
stub = tempfile.mkdtemp(dir=tmp)
lock = os.path.join(state, "menubar.lock")
bin_ = os.path.join(bindir, "llm-usage-menubar")
env = {**os.environ, "LLM_USAGE_MENUBAR_DIR": bindir, "LLM_USAGE_DIR": state, "MB_TEST_LOCK": lock}
MB_SRC = os.path.join(os.path.dirname(os.path.realpath(usage)), "llm-usage-menubar", "main.swift")
swift_log = os.path.join(stub, "swiftc.log")
kick_log = os.path.join(stub, "kickstart.log")
# swiftc stub: install a pre-written "binary" that holds the lock like the helper
helper = os.path.join(stub, "helper.tmpl")
with open(helper, "w") as h:
    h.write('#!/usr/bin/env python3\n'
            'import fcntl, os, time\n'
            'fd = os.open(os.environ["MB_TEST_LOCK"], os.O_RDWR | os.O_CREAT)\n'
            'fcntl.flock(fd, fcntl.LOCK_EX)\n'
            'os.pwrite(fd, (str(os.getpid()) + "\\n").ljust(32).encode(), 0)\n'
            'while True: time.sleep(1)\n')
os.chmod(helper, 0o755)
with open(os.path.join(stub, "swiftc"), "w") as h:
    h.write('#!/bin/sh\necho "$*" >> "%s"\n'
            'out=""; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; *) shift ;; esac; done\n'
            'cp "%s" "$out" && chmod +x "$out"\n' % (swift_log, helper))
os.chmod(os.path.join(stub, "swiftc"), 0o755)
# launchctl stub: `print` exit code flips on a marker file and reports the pid
# launchd "runs" from another marker (ownership test); `kickstart` is logged
# and can be made to fail
with open(os.path.join(stub, "launchctl"), "w") as h:
    h.write('#!/bin/sh\ncase "$1" in\n'
            '  print) [ -f "%s/no-launchd" ] && exit 1\n'
            '        [ -f "%s/launchd-pid" ] && echo "pid = $(cat %s/launchd-pid)"\n'
            '        exit 0 ;;\n'
            '  kickstart) [ -f "%s/kickstart-fail" ] && exit 1\n'
            '        echo "$*" >> "%s"; exit 0 ;;\nesac\nexit 0\n' % (stub, stub, stub, stub, kick_log))
os.chmod(os.path.join(stub, "launchctl"), 0o755)
env["PATH"] = stub + os.pathsep + env["PATH"]
def reload(*cli):
    return subprocess.run([sys.executable, usage, "menubar", "reload", *cli], capture_output=True, text=True, env=env, timeout=120)
def swift_calls():
    try:
        return open(swift_log).read().count("\n")
    except OSError:
        return 0
def holder():
    p = subprocess.Popen([sys.executable, "-c",
        "import fcntl, os, time\n"
        "fd = os.open(os.environ['MB_TEST_LOCK'], os.O_RDWR | os.O_CREAT)\n"
        "fcntl.flock(fd, fcntl.LOCK_EX)\n"
        "os.pwrite(fd, (str(os.getpid()) + chr(10)).ljust(32).encode(), 0)\n"
        "while True: time.sleep(1)"], env=env, start_new_session=True)
    for _ in range(50):
        time.sleep(0.1)
        try:
            with open(lock, "rb") as fh:
                if int(fh.read(32).split()[0]) == p.pid:
                    return track(p)
        except (OSError, IndexError, ValueError):
            pass
    p.kill(); raise AssertionError("holder never took the lock")

# every detached process (holders, replacements) is reaped on any exit, so a
# failed assertion cannot leave holders running after $tmp is gone
import atexit
spawned = []
def track(p):
    spawned.append(p)
    return p
def _reap():
    for p in spawned:
        try:
            if isinstance(p, int):
                os.kill(p, 9)
            elif p.poll() is None:
                p.kill()
        except OSError:
            pass
atexit.register(_reap)

# 1. nothing built, nothing running: a no-op, never installs
r = reload()
assert r.returncode == 0 and "not built here" in r.stdout, (r.returncode, r.stdout, r.stderr)
# 2. stale binary, not running: rebuilt by the stub swiftc, still not started
with open(bin_, "w") as h:
    h.write("old")
os.utime(bin_, (0, 0))  # older than main.swift -> stale
r = reload()
assert r.returncode == 0 and "rebuilt" in r.stdout and "not running" in r.stdout, (r.stdout, r.stderr)
assert swift_calls() == 1 and os.path.getmtime(bin_) > 0, "stale binary was not rebuilt"
# 3. fresh binary: up to date, no compiler run
r = reload()
assert r.returncode == 0 and "up to date" in r.stdout, (r.stdout, r.stderr)
assert swift_calls() == 1
# 4. dry run with a stale binary and a running helper: reports, changes nothing
os.utime(bin_, (0, 0))
h1 = holder()
r = reload("--dry-run")
assert r.returncode == 0 and "would rebuild" in r.stdout and "would restart" in r.stdout, (r.stdout, r.stderr)
assert swift_calls() == 1 and h1.poll() is None, "dry run rebuilt or killed"
# 5. launchd-managed helper: kickstart -k, the process itself is not signalled
open(os.path.join(stub, "launchd-pid"), "w").write(str(h1.pid))  # launchd owns the holder
r = reload()
assert r.returncode == 0 and "restarted via launchd" in r.stdout, (r.stdout, r.stderr)
assert f"kickstart -k gui/{os.getuid()}/com.kaovilai.llm-usage-menubar" in open(kick_log).read(), open(kick_log).read()
assert h1.poll() is None, "launchd path must not signal the pid itself"
h1.kill(); h1.wait()
# 6. hand-run helper (no launchd): stopped, the new build started under a new pid
open(os.path.join(stub, "no-launchd"), "w").close()
os.utime(bin_, (0, 0))
h2 = holder()
r = reload()
assert r.returncode == 0 and "started (pid" in r.stdout, (r.stdout, r.stderr)
h2.wait(timeout=10)  # SIGTERM from the reload
time.sleep(0.2)
with open(lock, "rb") as fh:
    newpid = int(fh.read(32).split()[0])
track(newpid)
assert newpid != h2.pid and newpid != os.getpid(), (newpid, h2.pid)
os.kill(newpid, 15)
# 7. build failure surfaces as an error, not a silent skip
os.utime(bin_, (0, 0))
with open(os.path.join(stub, "swiftc"), "w") as h:
    h.write("#!/bin/sh\nexit 1\n")
os.chmod(os.path.join(stub, "swiftc"), 0o755)
r = reload()
assert r.returncode != 0 and "swiftc failed" in r.stdout + r.stderr, (r.returncode, r.stdout, r.stderr)
# 8. lock held but pid unreadable (mb_running() -> -1): rebuilt at most, the
#    holder is never signalled — os.kill(-1, ...) would hit every process
with open(os.path.join(stub, "swiftc"), "w") as h:
    h.write('#!/bin/sh\necho "$*" >> "%s"\n'
            'out=""; while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; *) shift ;; esac; done\n'
            'cp "%s" "$out" && chmod +x "$out"\n' % (swift_log, helper))
os.chmod(os.path.join(stub, "swiftc"), 0o755)
os.utime(bin_, (0, 0))
h3 = track(subprocess.Popen([sys.executable, "-c",
    "import fcntl, os, time\n"
    "fd = os.open(os.environ['MB_TEST_LOCK'], os.O_RDWR | os.O_CREAT)\n"
    "os.ftruncate(fd, 0)  # clear the previous holder's pid bytes\n"
    "fcntl.flock(fd, fcntl.LOCK_EX)\n"
    "while True: time.sleep(1)"], env=env, start_new_session=True))  # holds the lock, leaves no pid
probe = os.open(lock, os.O_RDWR)
for _ in range(50):
    try:
        fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(probe, fcntl.LOCK_UN)
        time.sleep(0.1)
    except OSError:
        break  # holder has the lock
os.close(probe)
r = reload()
assert r.returncode == 0 and "pid unreadable" in r.stdout and "not restarted" in r.stdout, (r.returncode, r.stdout, r.stderr)
assert h3.poll() is None, "unreadable-pid holder was signalled"
assert swift_calls() >= 1, "stale binary was not rebuilt for the unreadable-pid holder"
h3.kill(); h3.wait()
# 9. agent loaded but NOT owning the holder (quit + `menubar run`): the hand
#    path restarts the holder; kickstarting would spawn a copy that dies at
#    the single-instance lock while the old helper keeps running
os.remove(os.path.join(stub, "no-launchd"))
open(os.path.join(stub, "launchd-pid"), "w").write("999")  # launchd runs something else
kicks_before = open(kick_log).read().count("\n")
os.utime(bin_, (0, 0))
h4 = holder()
r = reload()
assert r.returncode == 0 and "started (pid" in r.stdout, (r.stdout, r.stderr)
h4.wait(timeout=10)
assert open(kick_log).read().count("\n") == kicks_before, "must not kickstart when launchd does not own the holder"
time.sleep(0.2)
with open(lock, "rb") as fh:
    newpid = int(fh.read(32).split()[0])
track(newpid)
assert newpid != h4.pid and newpid != os.getpid(), (newpid, h4.pid)
os.kill(newpid, 15)
# 10. kickstart failure: pending-restart marker set, holder untouched; the
#     next reload retries the restart even though the binary is now fresh
os.utime(bin_, (0, 0))
h5 = holder()
open(os.path.join(stub, "launchd-pid"), "w").write(str(h5.pid))
open(os.path.join(stub, "kickstart-fail"), "w").close()
r = reload()
assert r.returncode != 0 and "kickstart failed" in r.stdout + r.stderr and "pending" in r.stdout + r.stderr, (r.returncode, r.stdout, r.stderr)
assert h5.poll() is None, "failed kickstart must not touch the holder"
assert os.path.exists(os.path.join(state, "menubar-restart.pending")), "no pending-restart marker"
assert os.path.getmtime(bin_) > 0, "binary should be fresh after the failed attempt"
os.remove(os.path.join(stub, "kickstart-fail"))
r = reload()  # binary fresh, not stale: only the marker drives the retry
assert r.returncode == 0 and "restarted via launchd" in r.stdout, (r.stdout, r.stderr)
assert not os.path.exists(os.path.join(state, "menubar-restart.pending")), "pending marker survived a successful restart"
assert open(kick_log).read().count("\n") > kicks_before, "restart was not retried"
h5.kill(); h5.wait()
# 11. fresh binary but an old process (manual `menubar build` while it runs,
#     or a restart that failed after the build): the process start time, not
#     the binary mtime, decides — restart without a rebuild
open(os.path.join(stub, "no-launchd"), "w").close()
future = time.time() + 120
os.utime(bin_, (future, future))  # newer than the source and than any holder
h6 = holder()
swifts_before = swift_calls()
r = reload()
assert r.returncode == 0 and "started (pid" in r.stdout, (r.stdout, r.stderr)
assert swift_calls() == swifts_before, "fresh binary must not be rebuilt"
h6.wait(timeout=10)
time.sleep(0.2)
with open(lock, "rb") as fh:
    newpid = int(fh.read(32).split()[0])
track(newpid)
assert newpid != h6.pid and newpid != os.getpid(), (newpid, h6.pid)
os.kill(newpid, 15)
print("menubar reload ok")
PY

# fleet pull state machine: scripted exports against the module (watermark, eid identity,
# revision replace, backfill stop) — deterministic, no subprocess timing
python3 - "$usage" "$tmp" <<'PY' || fail "fleet state machine"
import datetime as dt, importlib.machinery, importlib.util, glob, json, os, sys, tempfile, time
usage, tmp = sys.argv[1:3]
os.environ["LLM_USAGE_DIR"] = os.path.join(tmp, "fsm")
os.environ["LLM_USAGE_FLEET"] = "p1=local:/nonexistent"  # transport unused: fleet_pull is scripted below
os.environ["LLM_USAGE_CONFIG_DIR"] = tempfile.mkdtemp(dir=tmp)  # never the developer's own fleet config
os.environ["LLM_USAGE_CLAUDE_DIRS"] = os.environ["LLM_USAGE_CODEX_DIRS"] = os.path.join(tmp, "no-claude")
sys.argv = ["llm-usage"]
spec = importlib.util.spec_from_loader("llu", importlib.machinery.SourceFileLoader("llu", usage))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
now = time.time()
month = mod.datetime.fromtimestamp(now, mod.timezone.utc).strftime("%Y-%m")

def ev(t, **kw):
    return {"t": t, "ts": mod.iso_utc(t), "start": mod.iso_utc(t - 0.5), "port": "4148", "served": "glm",
            "requested": "glm", "ok": True, "in": 1, "out": 2, "source": "proxy", **kw}
def host_lines(host):
    rows = []
    for p in sorted(glob.glob(mod.fleet_dir(host) + "/events-*.jsonl")):
        rows += [json.loads(l) for l in open(p)]
    return rows

# reroute_kind: the pair swap is what turned glm->deepseek into an alias on the
# hosted-only ports, so events logged before it stay the old pair's vision reroute
old_pair = {"requested": "rits/zai-org/glm-5-3", "served": "rits/deepseek-ai/DeepSeek-V4.1-Flash-1017"}
assert mod.reroute_kind(ev(mod.PAIR_SWAP_T - 60, **old_pair)) == "vision"   # before the swap: GLM primary
assert mod.reroute_kind(ev(mod.PAIR_SWAP_T + 60, **old_pair)) == "alias"    # swapped window
assert mod.reroute_kind(ev(mod.PAIR_REVERT_T - 60, **old_pair)) == "alias"  # window end
assert mod.reroute_kind(ev(mod.PAIR_REVERT_T + 60, **old_pair)) == "vision" # after the revert
# the retired Muse id is an alias of the GLM primary on hosted-only ports after
# the revert; before it Muse was a served slot, and EnMaaS never aliased it
muse_alias = {"requested": "rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4", "served": "rits/zai-org/glm-5-3"}
assert mod.reroute_kind(ev(mod.PAIR_REVERT_T + 60, **muse_alias)) == "alias"
assert mod.reroute_kind(ev(mod.PAIR_REVERT_T - 60, **muse_alias)) == "vision"
assert mod.reroute_kind(ev(mod.PAIR_REVERT_T + 60, port="4146", **muse_alias)) == "vision"
# the retired DeepSeek id is an alias of the GLM primary on hosted-only ports
# after the 2026-12-15 retirement; before it DeepSeek was a served slot (the
# fallback), so the same move was the vision reroute — same shape as Muse
ds_alias = {"requested": "rits/deepseek-ai/DeepSeek-V4.1-Flash-1017", "served": "rits/zai-org/glm-5-3"}
# FIXED timestamps around the retirement commit's exact committer instant
# (6324b73, 2026-12-14T23:45:00Z) — offsets from the constant would pass with
# any nearby cutoff; these pin the boundary (CodeRabbit review, dotfiles#671).
retire_t = dt.datetime(2026, 12, 14, 23, 45, 0, tzinfo=dt.timezone.utc).timestamp()
assert mod.reroute_kind(ev(retire_t, **ds_alias)) == "alias"
assert mod.reroute_kind(ev(retire_t - 1, **ds_alias)) == "vision"
assert mod.reroute_kind(ev(retire_t + 25, **ds_alias)) == "alias"
assert mod.reroute_kind(ev(retire_t, port="4146", **ds_alias)) == "vision"
# the new pair's own vision reroute: GLM -> Inkling on the hosted-only ports
glm_inkling = {"requested": "rits/zai-org/glm-5-3", "served": "rits/thinkingmachines/Inkling-2-Small"}
assert mod.reroute_kind(ev(retire_t, **glm_inkling)) == "vision"
# a stored DeepSeek session whose alias resolution carries an image moves on to
# the fallback slot and reports vision, not alias
ds_inkling = {"requested": "rits/deepseek-ai/DeepSeek-V4.1-Flash-1017", "served": "rits/thinkingmachines/Inkling-2-Small"}
assert mod.reroute_kind(ev(retire_t, **ds_inkling)) == "vision"
# the constant itself must equal the commit's committer timestamp
assert mod.PAIR_DEEPSEEK_RETIRE_T == retire_t, mod.PAIR_DEEPSEEK_RETIRE_T

# eid identity: `start` (ms precision, both writers emit it) separates same-second requests;
# a transcript message `id` is the identity and must not depend on token counts (usage grows while streaming)
a, b = ev(now), ev(now)
assert mod.event_eid(a) == mod.event_eid(ev(now)), "identical events share an eid"
assert mod.event_eid({**a, "start": a["start"].replace("Z", ".100Z")}) != mod.event_eid({**b, "start": b["start"].replace("Z", ".200Z")}), "distinct start times must differ"
assert mod.event_eid(a) != mod.event_eid({**b, "out": 3}), "distinct token counts must differ"
m4 = {"t": now - 50, "id": "m0", "source": "claude", "port": "4141", "via": "transcript", "served": "sonnet", "ok": True, "in": 10, "out": 4}
assert mod.event_eid(m4) == mod.event_eid({**m4, "out": 8}), "message id is the identity"
# a revision replaces the stored line instead of double-counting the request
mod.fleet_ingest("p2", [m4])
mod.fleet_ingest("p2", [{**m4, "out": 8}])
rows = host_lines("p2")
assert len(rows) == 1 and rows[0]["out"] == 8 and rows[0]["host"] == "p2", rows
# a revision whose timestamp crossed a UTC month boundary relocates the old row
month_start = mod.datetime.now(mod.timezone.utc).replace(day=1, hour=0, minute=0, second=0, microsecond=0).timestamp()
early = {"t": month_start + 5, "id": "m1", "source": "claude", "port": "4141", "served": "sonnet", "ok": True, "in": 1, "out": 1}
late = {**early, "t": month_start - 5, "out": 2}  # re-finalized just before the boundary
mod.fleet_ingest("p2", [early])
mod.fleet_ingest("p2", [late])
m1rows = [r for r in host_lines("p2") if r["id"] == "m1"]
assert len(m1rows) == 1 and m1rows[0]["out"] == 2, m1rows
# a same-batch relocation must not clobber rows appended to the neighbour month
# after its snapshot was taken (the flush re-reads the file)
mx = {"t": month_start + 5000, "id": "mx", "source": "claude", "port": "4141", "served": "sonnet", "ok": True, "in": 1, "out": 1}
mod.fleet_ingest("p2", [mx])                        # the message lives in the current month
moved = {**mx, "t": month_start - 100, "out": 2}    # re-finalized just before the boundary
new_here = ev(month_start + 9000)                   # a new event in the same month, same batch
mod.fleet_ingest("p2", [moved, new_here])           # one batch: relocation + append to the neighbour month
mxrows = [r for r in host_lines("p2") if r.get("id") == "mx"]
assert len(mxrows) == 1 and mxrows[0]["out"] == 2, mxrows
assert any(r["eid"] == mod.event_eid(new_here) for r in host_lines("p2")), "the row appended after the neighbour snapshot must survive"

# watermark + bounded backfill: the backfill chunk is bounded by --until (a peer with
# months of history never re-transfers it all), and the watermark only tracks
# events actually ingested
scripted = []
mod.fleet_pull = lambda name, entry, since, inflight=False, until=None, modified_since=None: scripted.pop(0)
meta = {"_export": 1, "host": "p1h", "months": [month]}
A, B = ev(now - 100), ev(now - 10)
scripted += [(meta, [A], []), (meta, [], [])]  # incremental pulls A; the backfill chunk (until=cursor) is empty and below the oldest month
mod.fleet_pull_one("p1", {"name": "p1", "local_dir": "/x"}, force=True)
st = mod.fleet_status("p1")
assert st["last_event_t"] == A["t"], (st, "watermark must track ingested events only")
assert st["backfilled"], st
assert len(host_lines("p1")) == 1
scripted.append((meta, [B, A], []))  # next incremental picks B up; the dedup keeps A single
mod.fleet_pull_one("p1", {"name": "p1", "local_dir": "/x"}, force=True)
rows = host_lines("p1")
assert len(rows) == 2 and {r["eid"] for r in rows} == {mod.event_eid(A), mod.event_eid(B)}, rows

# backfill stop: a peer with no proxy months (transcript-heavy) walks back until two empty
# chunks, instead of declaring itself done on the first refresh
meta_t = {"_export": 1, "host": "p3h", "months": []}
old40 = ev(now - 40 * 86400)
for backfills in ([old40], [old40], [], []):  # 4 refreshes: out-of-window, in-window, empty, empty
    scripted += [(meta_t, [], []), (meta_t, backfills, [])]
    mod.fleet_pull_one("p3", {"name": "p3", "local_dir": "/x"}, force=True)
st = mod.fleet_status("p3")
assert not scripted, "every scripted pull must have been consumed"
assert st["backfilled"] and st["backfill_empty"] == 2, st
rows = host_lines("p3")
assert len(rows) == 1 and rows[0]["eid"] == mod.event_eid(old40), rows

# the months hint beats the gap: a peer whose proxy months go back far walks through
# an empty stretch instead of stopping after two empty chunks (only a peer with no
# months at all stops on the empty-chunk bound)
aug = mod.datetime.fromtimestamp(now - 120 * 86400, mod.timezone.utc).strftime("%Y-%m")
meta_g = {"_export": 1, "host": "p4h", "months": sorted({aug, month})}
old120 = ev(now - 120 * 86400)
for i in range(10):
    scripted += [(meta_g, [], []), (meta_g, [old120] if i >= 2 else [], [])]
    mod.fleet_pull_one("p4", {"name": "p4", "local_dir": "/x"}, force=True)
    if mod.fleet_status("p4").get("backfilled"):
        break
st = mod.fleet_status("p4")
assert st["backfilled"], st
assert any(r["eid"] == mod.event_eid(old120) for r in host_lines("p4")), "the event behind the gap must be pulled"

# a persisted backfilled flag must not pin the walk shut when the peer advertises
# older history than the saved cursor walked (an older month appeared, or the
# state predates the months-aware stop rule)
mod.fleet_write_status("p5", backfilled=True, backfill_cursor=now - 7 * 86400,
                       last_ok=now - 60, last_event_t=now - 60)
scripted.clear()
old_aug = ev(now - 100 * 86400)
for i in range(10):
    scripted += [(meta_g, [], []), (meta_g, [old_aug] if i >= 1 else [], [])]
    mod.fleet_pull_one("p5", {"name": "p5", "local_dir": "/x"}, force=True)
    if mod.fleet_status("p5").get("backfilled"):
        break
st = mod.fleet_status("p5")
assert st["backfilled"], st
assert any(r["eid"] == mod.event_eid(old_aug) for r in host_lines("p5")), "resume must reach the newly advertised history"

# a v3 pickle with a truncated entry is discarded (cache version 4): the file
# re-parses whole, so the old event a backfill asks for is not hidden
import pickle
cdir = os.path.join(tmp, "claude-cache")
os.makedirs(cdir)
tfile = os.path.join(cdir, "s.jsonl")
with open(tfile, "w") as h:
    for i, (ago, out) in enumerate(((100 * 86400, 3), (60, 4))):
        h.write(json.dumps({"type": "assistant", "timestamp": mod.iso_utc(now - ago), "uuid": f"u{i}", "sessionId": "s",
                            "message": {"id": f"mc{i}", "model": "claude-sonnet-5.5",
                                        "usage": {"input_tokens": 1, "output_tokens": out}}}) + "\n")
stf = os.stat(tfile)
with open(os.path.join(mod.STATE, "transcript-cache-claude.pkl"), "wb") as h:
    pickle.dump({"version": 3, "files": {tfile: (stf.st_mtime, stf.st_size, stf.st_ino,
                                                 [{"id": "mc1", "t": now - 60, "source": "claude",
                                                   "served": "claude-sonnet-5.5", "ok": True, "in": 1, "out": 4}])}},
                 h, protocol=4)
os.environ["LLM_USAGE_CLAUDE_DIRS"] = cdir
loaded = mod.load_claude(0)
assert sorted(e["out"] for e in loaded) == [3, 4], loaded

# a revision with an old timestamp still lands after the watermark moved past it
# (the old `t >= since` filter on the incremental response dropped exactly what
# --modified-since had re-exported)
m_rev = {"t": now - 3600, "id": "mr", "source": "claude", "port": "4141", "served": "sonnet", "ok": True, "in": 5, "out": 5}
newer = ev(now - 10)
scripted.clear()
scripted += [(meta, [m_rev, newer], []), (meta, [], [])]
mod.fleet_pull_one("p6", {"name": "p6", "local_dir": "/x"}, force=True)
scripted.append((meta, [{**m_rev, "out": 9}, newer], []))  # the revised message re-exported (old t)
mod.fleet_pull_one("p6", {"name": "p6", "local_dir": "/x"}, force=True)
revs = [r for r in host_lines("p6") if r.get("id") == "mr"]
assert len(revs) == 1 and revs[0]["out"] == 9, revs

# automatic-kick backoff: a recently failed host is not due (one attempt per 5 min
# while unreachable, not one per poll); a fresh success is not due either, and a
# success NEWER than the failure restores the ordinary cadence
mod.fleet_write_status("p7", last_ok=now - 3600, last_fail=now - 10, last_error="ssh: no route to host")
assert not mod._fleet_due("p7", now), "recent failure must back off"
mod.fleet_write_status("p7", last_ok=now - 3600, last_fail=now - 400)
assert mod._fleet_due("p7", now), "backoff expired: due again"
mod.fleet_write_status("p7", last_ok=now - 10, last_fail=None)
assert not mod._fleet_due("p7", now), "a fresh success is not due"
mod.fleet_write_status("p7", last_ok=now - 3600, last_fail=now - 400)
mod.fleet_write_status("p7", last_ok=now - 60, last_fail=now - 400)  # manual refresh succeeded after the failure
assert mod._fleet_due("p7", now + 60), "an old last_fail must not block a peer whose newest result is a success"

# peer names that collide with reserved host-filter values are rejected, and so
# is a pair with an empty target (it would KeyError `fleet hosts` and fail ssh)
os.environ["LLM_USAGE_FLEET"] = "p1=local:/x,all=local:/x,local=local:/x,empty=,blank=local:"
assert [n for n, _ in mod.fleet_hosts()] == ["p1"], mod.fleet_hosts()
os.environ["LLM_USAGE_FLEET"] = "p1=local:/nonexistent"
# tail repeat-suppression: a pulled line's eid is the identity (a revision's out
# grows under the same eid), local events fall back to the content tuple
assert mod.tail_key({"eid": "x", "t": 1, "out": 2}) == mod.tail_key({"eid": "x", "t": 2, "out": 9})
assert mod.tail_key({"t": 1, "out": 2}) != mod.tail_key({"t": 1, "out": 3})

# the revision cutoff is the PEER's export time (peer clock), stored from the meta line
calls = []
def recording_pull(name, entry, since, inflight=False, until=None, modified_since=None):
    calls.append((since, until, modified_since))
    return scripted.pop(0)
mod.fleet_pull = recording_pull
meta_pt = {"_export": 1, "host": "p8h", "months": [month], "t": now - 1000}
scripted.clear()
scripted += [(meta_pt, [ev(now - 50)], []), (meta_pt, [], [])]
mod.fleet_pull_one("p8", {"name": "p8", "local_dir": "/x"}, force=True)
assert mod.fleet_status("p8").get("peer_t") == now - 1000, mod.fleet_status("p8")
scripted.append((meta_pt, [ev(now - 10)], []))
mod.fleet_pull_one("p8", {"name": "p8", "local_dir": "/x"}, force=True)
assert calls[-1][2] == now - 1000 - 60, calls[-1]  # peer-clock cutoff, 60s margin
# a kick-spawned (auto) refresh applies the backoff per host; a manual one does not
mod.fleet_write_status("p7", last_ok=now - 3600, last_fail=now - 10, last_error="down")
assert mod.fleet_refresh(only="p7", auto=True) == [] and not scripted, "auto refresh must skip a backing-off host"
scripted.append((meta_pt, [ev(now - 5)], []))
mod.fleet_refresh(only="p7")  # manual: tries regardless of the backoff
assert mod.fleet_status("p7").get("last_ok"), mod.fleet_status("p7")

# control socket dir: a predictable /tmp path is trusted only when provably ours
# (real dir, owned by us, no group/other bits); a planted or loosened dir falls back to STATE
import stat as stat_mod
cmroot = os.path.join(tmp, "cmtest")
os.makedirs(cmroot, exist_ok=True)
cmdir = os.path.join(cmroot, "llm-usage-fleet-%d" % os.getuid())
os.makedirs(cmdir, mode=0o700, exist_ok=True)
os.chmod(cmdir, 0o755)
assert mod._fleet_control_dir(cmroot) == os.path.join(mod.STATE, "fleet"), "loosened dir must not be trusted"
os.chmod(cmdir, 0o700)
assert mod._fleet_control_dir(cmroot) == cmdir
os.rmdir(cmdir)
os.symlink(os.path.join(tmp, "cmtest-elsewhere"), cmdir)
assert mod._fleet_control_dir(cmroot) == os.path.join(mod.STATE, "fleet"), "symlinked dir must not be trusted"

# the shared ControlMaster must carry ServerAlive no matter which side (pull or
# stream) creates it: a pull-created master without keepalives would leave a
# multiplexed stream reader blocked on a network blackhole
argv, _ = mod._fleet_export_argv({"ssh": "peer.example"}, 0)
assert "ServerAliveInterval=15" in argv and "ServerAliveCountMax=3" in argv, argv
assert "ServerAliveInterval=15" in mod._fleet_watch_argv({"ssh": "peer.example"}), "stream ssh needs keepalives"

# stream-vs-pull coordination: while the stream singleton holds its flock and its
# snapshot is heartbeat-fresh, a pull must NOT overwrite the membership it captured
# earlier (it would resurrect requests the stream already watched finish); a stale
# snapshot or a released lock hands ownership back to the pull
import fcntl
slock = os.path.join(mod.STATE, "fleet", "stream.lock")
os.makedirs(os.path.dirname(slock), exist_ok=True)
sfd = os.open(slock, os.O_RDWR | os.O_CREAT, 0o600)
newer = [{"port": "4148", "id": "4148:new", "t": now - 5, "model": "m"}]
older = [{"port": "4148", "id": "4148:old", "t": now - 30, "model": "m"}]
def ps_doc():
    return json.load(open(os.path.join(mod.fleet_dir("ps"), "inflight.json")))
try:
    fcntl.flock(sfd, fcntl.LOCK_EX)  # we stand in for the streamer
    mod._write_fleet_inflight("ps", newer)
    scripted.clear()
    scripted += [(meta_pt, [], older), (meta_pt, [], [])]
    mod.fleet_pull_one("ps", {"name": "ps", "local_dir": "/x"}, force=True)
    assert [r["id"] for r in ps_doc()["requests"]] == ["4148:new"], ps_doc()
    # the lock is held but the heartbeat went stale (wedged stream): pull is the fallback
    with open(os.path.join(mod.fleet_dir("ps"), "inflight.json"), "w") as h:
        json.dump({"t": time.time() - 999, "requests": newer}, h)
    scripted += [(meta_pt, [], older)]  # backfilled + cursor below oldest month: incremental only
    mod.fleet_pull_one("ps", {"name": "ps", "local_dir": "/x"}, force=True)
    assert [r["id"] for r in ps_doc()["requests"]] == ["4148:old"], ps_doc()
finally:
    fcntl.flock(sfd, fcntl.LOCK_UN)
    os.close(sfd)
# stream gone entirely: pulls keep writing, exactly as before the stream existed
scripted += [(meta_pt, [], older)]
mod.fleet_pull_one("ps", {"name": "ps", "local_dir": "/x"}, force=True)
assert [r["id"] for r in ps_doc()["requests"]] == ["4148:old"], ps_doc()
assert not scripted, "every scripted pull must have been consumed"
PY

# Swift helper: compiles, and --dump-menu renders every scenario without a GUI.
if [[ -x /usr/bin/swiftc ]] || command -v swiftc >/dev/null; then
    local mbdir="$tmp/mbbin"
    LLM_USAGE_MENUBAR_DIR="$mbdir" $usage menubar build >/dev/null || fail "swiftc build of llm-usage-menubar"
    local mb="$mbdir/llm-usage-menubar" dump
    [[ -x "$mb" ]] || fail "menubar binary missing"
    LLM_USAGE_MENUBAR_DIR="$mbdir" $usage menubar build | grep -q "up to date" || fail "menubar rebuilt although source is unchanged"
    # inflight scan: the pid comes from the FILENAME (a dead writer costs one
    # kill(2), not a read + JSON parse) and dead-pid files are unlinked on
    # sight — 39 of the 42 on disk were dead on 2026-11-11 and nothing else
    # ever cleaned them; a live writer's file must survive, and a name whose
    # pid does not parse must be left alone
    local ifdir="$tmp/ifstate" deadpid livepid out
    mkdir -p "$ifdir"
    /usr/bin/true & deadpid=$!; wait $deadpid
    /bin/sleep 30 & livepid=$!
    python3 - "$ifdir" "$deadpid" "$livepid" <<'PY' || fail "inflight-scan fixtures"
import json, sys, time
d, dead, live = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
now = time.time()
open(f"{d}/inflight-4148-{dead}.json", "w").write(json.dumps({"pid": dead, "port": "4148", "requests": {"r1": {"t": now - 5, "model": "glm-5.3"}}}))
open(f"{d}/inflight-4148-{live}.json", "w").write(json.dumps({"pid": live, "port": "4148", "requests": {"r2": {"t": now - 3, "model": "ds"}, "r3": {"t": now - 2, "model": "glm"}}}))
open(f"{d}/inflight-4141-notapid.json", "w").write("{}")
PY
    out=$("$mb" --inflight-scan "$ifdir")
    [[ "$out" == *"removed $ifdir/inflight-4148-$deadpid.json"* ]] || fail "dead-pid inflight file not collected: $out"
    [[ "$out" == *"2 live flights"* ]] || fail "live inflight flights: $out"
    [[ -e "$ifdir/inflight-4148-$livepid.json" ]] || fail "a live writer's file must survive the scan"
    [[ -e "$ifdir/inflight-4141-notapid.json" ]] || fail "an unparseable pid must be left alone"
    kill $livepid 2>/dev/null
    dump_of() { "$mb" --dump-menu --data-file "$mbjson/$1.json" "${@:2}"; }
    dump=$(dump_of normal)
    [[ "$dump" == "title: ● 4"$'\n'* ]] || fail "normal title: ${dump%%$'\n'*}"
    [[ "$dump" == *"PROXIES (15m / 1h)"* && "$dump" == *"hosted-only :4148  up"* && "$dump" == *"Copy restart command: claude-hosted-only-restart"* ]] || fail "proxy rows/submenu missing: $dump"
    # the Go-proxy update indicator: the menu spells out every state, and the
    # float draws it in every layout (current vs pending must render
    # differently; a payload without the block must lose the checkmark)
    [[ "$(dump_of proxy-cur)" == *"PROXY UPDATE (fleet)"*"✓ every running proxy is up to date (fleet 1/1)"* ]] || fail "proxy current menu"
    [[ "$(dump_of proxy-pend)" == *"⟳ update pending · glm-codex/glm-claude (:4148)"* ]] || fail "proxy pending menu"
    [[ "$(dump_of proxy-watcher)" == *"⟳ busy, restart queued · copilot (:4141)"* ]] || fail "proxy watcher menu"
    [[ "$(dump_of proxy-unknown)" == *"? state unknown · local"* ]] || fail "proxy unknown menu"
    for lay in horizontal vertical history; do
      "$mb" --window-png "$tmp/w-px-cur-$lay.png" --layout "$lay" --data-file "$mbjson/proxy-cur.json" >/dev/null || fail "window-png proxy current $lay"
      "$mb" --window-png "$tmp/w-px-pend-$lay.png" --layout "$lay" --data-file "$mbjson/proxy-pend.json" >/dev/null || fail "window-png proxy pending $lay"
      cmp -s "$tmp/w-px-cur-$lay.png" "$tmp/w-px-pend-$lay.png" && fail "proxy update state must change the $lay render"
    done
    python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); d.pop("proxy_sync", None); json.dump(d, open(sys.argv[2], "w"))' "$mbjson/proxy-cur.json" "$tmp/no-proxy-sync.json"
    "$mb" --window-png "$tmp/w-px-none.png" --layout horizontal --data-file "$tmp/no-proxy-sync.json" >/dev/null || fail "window-png without proxy_sync"
    cmp -s "$tmp/w-px-none.png" "$tmp/w-px-cur-horizontal.png" && fail "the current-state checkmark must change the render"
    # Fleet: one row per pulled peer, submenu detail, absent without fleet config
    dump=$(dump_of fleet)
    [[ "$dump" == *"FLEET (15m / 1h)"* && "$dump" == *"● peerA  up  2/15m 2/1h 429:1"* ]] || fail "fleet section: $dump"
    [[ "$dump" == *"last pulled"* && "$dump" == *"Copy host name (peerA)"* ]] || fail "fleet submenu: $dump"
    [[ "$(dump_of normal)" != *"FLEET ("* ]] || fail "no fleet config must not render a fleet section"
    # the vertical floating window actually draws the fleet rows (not just tolerates the data):
    # identical payload with only the fleet block stripped must render differently
    python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); d["fleet"] = {"enabled": False}; json.dump(d, open(sys.argv[2], "w"))' "$mbjson/fleet.json" "$tmp/fleet-stripped.json"
    "$mb" --window-png "$tmp/w-fleet-on.png" --layout vertical --data-file "$mbjson/fleet.json" >/dev/null || fail "window-png fleet vertical"
    "$mb" --window-png "$tmp/w-fleet-off.png" --layout vertical --data-file "$tmp/fleet-stripped.json" >/dev/null || fail "window-png fleet-stripped vertical"
    cmp -s "$tmp/w-fleet-on.png" "$tmp/w-fleet-off.png" && fail "fleet rows must change the vertical window render"
    # the horizontal window draws them too (full section or the compact line)
    "$mb" --window-png "$tmp/w-fleet-on-h.png" --layout horizontal --data-file "$mbjson/fleet.json" >/dev/null || fail "window-png fleet horizontal"
    "$mb" --window-png "$tmp/w-fleet-off-h.png" --layout horizontal --data-file "$tmp/fleet-stripped.json" >/dev/null || fail "window-png fleet-stripped horizontal"
    cmp -s "$tmp/w-fleet-on-h.png" "$tmp/w-fleet-off-h.png" && fail "fleet rows must change the horizontal window render"
    # hovering a host row filters the graph to that host's series (host: hover plumbing)
    "$mb" --window-png "$tmp/w-fleet-hover.png" --layout vertical --hover host:peerA --data-file "$mbjson/fleet.json" >/dev/null || fail "window-png fleet host-hover"
    cmp -s "$tmp/w-fleet-hover.png" "$tmp/w-fleet-on.png" && fail "host hover must change the render"
    "$mb" --window-png "$tmp/w-fleet-hover2.png" --layout vertical --graph lines --hover host:peerA --data-file "$mbjson/fleet.json" >/dev/null || fail "window-png fleet host-hover lines"
    cmp -s "$tmp/w-fleet-hover2.png" "$tmp/w-fleet-hover.png" && fail "host hover line must render in lines mode too"
    # the host-series overlay itself: hover alone recolors the row and dims the
    # share rows, so pin hover+mode and zero only peerA.series — identical renders
    # would mean the overlay never drew
    python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); [h.update(series=[0]*60) for h in d["fleet"]["hosts"] if h["name"] == "peerA"]; json.dump(d, open(sys.argv[2], "w"))' "$mbjson/fleet.json" "$tmp/fleet-hostzero.json"
    "$mb" --window-png "$tmp/w-fleet-hz-bars.png" --layout vertical --hover host:peerA --data-file "$tmp/fleet-hostzero.json" >/dev/null || fail "window-png fleet host-zero bars"
    cmp -s "$tmp/w-fleet-hz-bars.png" "$tmp/w-fleet-hover.png" && fail "host overlay must draw in bars mode (zeroed series must differ)"
    "$mb" --window-png "$tmp/w-fleet-hz-lines.png" --layout vertical --graph lines --hover host:peerA --data-file "$tmp/fleet-hostzero.json" >/dev/null || fail "window-png fleet host-zero lines"
    cmp -s "$tmp/w-fleet-hz-lines.png" "$tmp/w-fleet-hover2.png" && fail "host overlay must draw in lines mode (zeroed series must differ)"
    # bars mode pinned explicitly (the default "both" already draws bars alongside
    # the lines, but a bars-only render makes the mode coverage unambiguous)
    "$mb" --window-png "$tmp/w-fleet-hover-bars.png" --layout vertical --graph bars --hover host:peerA --data-file "$mbjson/fleet.json" >/dev/null || fail "window-png fleet host-hover bars"
    "$mb" --window-png "$tmp/w-fleet-hz-only.png" --layout vertical --graph bars --hover host:peerA --data-file "$tmp/fleet-hostzero.json" >/dev/null || fail "window-png fleet host-zero bars-only"
    cmp -s "$tmp/w-fleet-hz-only.png" "$tmp/w-fleet-hover-bars.png" && fail "host overlay must draw in bars-only mode (zeroed series must differ)"
    # the tokens chart gets the same filter: per-host tok/s overlay (a tokens or
    # stacked window is where a requests-only hover filtered nothing)
    "$mb" --window-png "$tmp/w-fleet-tokp.png" --layout vertical --window-metric tokens --data-file "$mbjson/fleet.json" >/dev/null || fail "window-png fleet tokens plain"
    "$mb" --window-png "$tmp/w-fleet-tokh.png" --layout vertical --window-metric tokens --hover host:peerA --data-file "$mbjson/fleet.json" >/dev/null || fail "window-png fleet host-hover tokens"
    cmp -s "$tmp/w-fleet-tokh.png" "$tmp/w-fleet-tokp.png" && fail "host hover must filter the tokens chart"
    python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); [h.update(tps=[0.0]*60) for h in d["fleet"]["hosts"] if h["name"] == "peerA"]; json.dump(d, open(sys.argv[2], "w"))' "$mbjson/fleet.json" "$tmp/fleet-tpszero.json"
    "$mb" --window-png "$tmp/w-fleet-tzh.png" --layout vertical --window-metric tokens --hover host:peerA --data-file "$tmp/fleet-tpszero.json" >/dev/null || fail "window-png fleet tps-zero"
    cmp -s "$tmp/w-fleet-tzh.png" "$tmp/w-fleet-tokh.png" && fail "host overlay must draw on the tokens chart (zeroed tps must differ)"
    # the stacked "all" view: its tokens panel carries the filter too
    "$mb" --window-png "$tmp/w-fleet-allp.png" --layout vertical --window-metric all --data-file "$mbjson/fleet.json" >/dev/null || fail "window-png fleet all plain"
    "$mb" --window-png "$tmp/w-fleet-allh.png" --layout vertical --window-metric all --hover host:peerA --data-file "$mbjson/fleet.json" >/dev/null || fail "window-png fleet host-hover all"
    cmp -s "$tmp/w-fleet-allh.png" "$tmp/w-fleet-allp.png" && fail "host hover must filter the stacked view's tokens panel"
    # a host hover that can filter nothing (fleet data stripped: no host series for
    # any metric) must not change the render at all — not the data, not the share
    # rows, not the error/throttle chart chrome
    "$mb" --window-png "$tmp/w-fleet-tok-plain.png" --layout vertical --window-metric tokens --data-file "$tmp/fleet-stripped.json" >/dev/null || fail "window-png fleet tokens plain"
    "$mb" --window-png "$tmp/w-fleet-tok-hover.png" --layout vertical --window-metric tokens --hover host:peerA --data-file "$tmp/fleet-stripped.json" >/dev/null || fail "window-png fleet tokens host-hover"
    cmp -s "$tmp/w-fleet-tok-hover.png" "$tmp/w-fleet-tok-plain.png" || fail "host hover without a host series must not change the render"
    # an older payload with hosts but no tps key (mixed helper versions) must not
    # dim the tokens chart. The hovered host is the third of three, past the
    # window's two-row cap, so its row highlight cannot draw either — a
    # full-image compare stays clean
    python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); hs = d["fleet"]["hosts"]; extra = [dict(hs[0], name=n) for n in ("peerB", "peerC")]; extra[1].pop("tps", None); hs += extra; json.dump(d, open(sys.argv[2], "w"))' "$mbjson/fleet.json" "$tmp/fleet-notps.json"
    "$mb" --window-png "$tmp/w-fleet-nt-plain.png" --layout vertical --window-metric tokens --data-file "$tmp/fleet-notps.json" >/dev/null || fail "window-png fleet no-tps plain"
    "$mb" --window-png "$tmp/w-fleet-nt-hover.png" --layout vertical --window-metric tokens --hover host:peerC --data-file "$tmp/fleet-notps.json" >/dev/null || fail "window-png fleet no-tps host-hover"
    cmp -s "$tmp/w-fleet-nt-hover.png" "$tmp/w-fleet-nt-plain.png" || fail "host hover on a payload without tps must not touch the graph"
    # the compact fleet line (horizontal window's short stats column) carries the
    # first host's hover target: same zeroed-series payload, hovering the row's own
    # host vs a name that matches nothing — the only difference is the row highlight
    "$mb" --window-png "$tmp/w-fleet-cz-on.png" --layout horizontal --hover host:peerA --data-file "$tmp/fleet-hostzero.json" >/dev/null || fail "window-png compact host-hover"
    "$mb" --window-png "$tmp/w-fleet-cz-off.png" --layout horizontal --hover host:zzz --data-file "$tmp/fleet-hostzero.json" >/dev/null || fail "window-png compact host-hover control"
    cmp -s "$tmp/w-fleet-cz-on.png" "$tmp/w-fleet-cz-off.png" && fail "compact fleet row must highlight under its host hover"
    # the header draws the 15m reroute kinds and error counts, not just tolerates
    # the fields: the same payload with only the header's sources zeroed must
    # render differently in both layouts — including the narrow vertical window,
    # where the bare ↪ count is the only thing that fits
    python3 -c 'import json,sys; d = json.load(open(sys.argv[1])); d.update(reroutes_15m=0, reroutes_kinds_15m={}); d["totals"]["m15"]["errors"] = {"429": 0, "5xx": 0, "other": 0}; json.dump(d, open(sys.argv[2], "w"))' "$mbjson/reroute-vision.json" "$tmp/header-stripped.json"
    "$mb" --window-png "$tmp/w-header-on-v.png" --layout vertical --data-file "$mbjson/reroute-vision.json" >/dev/null || fail "window-png header vertical"
    "$mb" --window-png "$tmp/w-header-off-v.png" --layout vertical --data-file "$tmp/header-stripped.json" >/dev/null || fail "window-png header-stripped vertical"
    cmp -s "$tmp/w-header-on-v.png" "$tmp/w-header-off-v.png" && fail "the ↪ header count must change the vertical window render"
    "$mb" --window-png "$tmp/w-header-on-h.png" --layout horizontal --data-file "$mbjson/reroute-vision.json" >/dev/null || fail "window-png header horizontal"
    "$mb" --window-png "$tmp/w-header-off-h.png" --layout horizontal --data-file "$tmp/header-stripped.json" >/dev/null || fail "window-png header-stripped horizontal"
    cmp -s "$tmp/w-header-on-h.png" "$tmp/w-header-off-h.png" && fail "the ↪ header count must change the horizontal window render"
    # the error half needs its own fixtures: reroute-vision has no errors, so
    # zeroing its error counters proves nothing. mixed = reroutes + errors (the
    # horizontal header draws both, so zeroing only the errors must still change
    # the render); errors-only = no reroutes, so both layouts draw the error
    # counts (horizontal per class, vertical folded) and zeroing must change each
    python3 -c 'import json,sys
d = json.load(open(sys.argv[1]))
d["totals"]["m15"]["errors"] = {"429": 1, "5xx": 1, "other": 1}
json.dump(d, open(sys.argv[2], "w"))
d["totals"]["m15"]["errors"] = {"429": 0, "5xx": 0, "other": 0}
json.dump(d, open(sys.argv[3], "w"))' "$mbjson/reroute-vision.json" "$tmp/header-mixed.json" "$tmp/header-mixed-zero.json"
    "$mb" --window-png "$tmp/w-hm-on.png" --layout horizontal --data-file "$tmp/header-mixed.json" >/dev/null || fail "window-png header mixed"
    "$mb" --window-png "$tmp/w-hm-off.png" --layout horizontal --data-file "$tmp/header-mixed-zero.json" >/dev/null || fail "window-png header mixed-zero"
    cmp -s "$tmp/w-hm-on.png" "$tmp/w-hm-off.png" && fail "error counts must change the horizontal header render"
    python3 -c 'import json,sys
d = json.load(open(sys.argv[1]))
d.update(reroutes_15m=0, reroutes_kinds_15m={}, reroutes=[])
d["totals"]["m15"]["errors"] = {"429": 1, "5xx": 1, "other": 1}
json.dump(d, open(sys.argv[2], "w"))
d["totals"]["m15"]["errors"] = {"429": 0, "5xx": 0, "other": 0}
json.dump(d, open(sys.argv[3], "w"))' "$mbjson/reroute-vision.json" "$tmp/header-errs.json" "$tmp/header-errs-zero.json"
    for lay in horizontal vertical; do
      "$mb" --window-png "$tmp/w-he-on-$lay.png" --layout "$lay" --data-file "$tmp/header-errs.json" >/dev/null || fail "window-png header errors $lay"
      "$mb" --window-png "$tmp/w-he-off-$lay.png" --layout "$lay" --data-file "$tmp/header-errs-zero.json" >/dev/null || fail "window-png header errors-zero $lay"
      cmp -s "$tmp/w-he-on-$lay.png" "$tmp/w-he-off-$lay.png" && fail "error counts must change the $lay header render"
    done
    # in-flight bars stack by age: the oldest request sits at the bottom of the
    # strip, a new one enters from the top. The strip fits four rows, so with six
    # in flight the two NEWEST drop off the top — a payload whose two youngest are
    # a different vendor must render identically to one where they match (not
    # drawn either way); and swapping which vendor is older must change the render
    python3 -c 'import json,sys
GLM, DS = "rits/zai-org/glm-5-3", "rits/deepseek-ai/DeepSeek-V4.1-Flash-1017"
def payload(v):
    d = json.load(open(sys.argv[1]))
    d["inflight"].update(available=True, count=6, oldest_s=60,
                         requests=[{"id": "r%d" % i, "proxy": ":4148", "model": m, "seconds": s}
                                   for i, (m, s) in enumerate(zip([GLM] * 4 + [v] * 2, (60, 50, 40, 30, 20, 10)))])
    return d
json.dump(payload(DS), open(sys.argv[2], "w")); json.dump(payload(GLM), open(sys.argv[3], "w"))' "$mbjson/fleet.json" "$tmp/if-of.json" "$tmp/if-of-same.json"
    "$mb" --window-png "$tmp/w-if-of.png" --layout vertical --data-file "$tmp/if-of.json" >/dev/null || fail "window-png inflight overflow"
    "$mb" --window-png "$tmp/w-if-of-same.png" --layout vertical --data-file "$tmp/if-of-same.json" >/dev/null || fail "window-png inflight overflow same"
    cmp -s "$tmp/w-if-of.png" "$tmp/w-if-of-same.png" || fail "inflight overflow must drop the newest bars from the top (oldest stay at the bottom)"
    python3 -c 'import json,sys
GLM, DS = "rits/zai-org/glm-5-3", "rits/deepseek-ai/DeepSeek-V4.1-Flash-1017"
def payload(old, new, swap_ids=False):
    d = json.load(open(sys.argv[1]))
    oid, nid = ("new", "old") if swap_ids else ("old", "new")
    d["inflight"].update(available=True, count=2, oldest_s=9,
                         requests=[{"id": oid, "proxy": ":4148", "model": old, "seconds": 9},
                                   {"id": nid, "proxy": ":4148", "model": new, "seconds": 4}])
    return d
json.dump(payload(GLM, DS), open(sys.argv[2], "w")); json.dump(payload(DS, GLM), open(sys.argv[3], "w"))
json.dump(payload(GLM, DS, swap_ids=True), open(sys.argv[4], "w"))' "$mbjson/fleet.json" "$tmp/if-2a.json" "$tmp/if-2b.json" "$tmp/if-2c.json"
    "$mb" --window-png "$tmp/w-if-2a.png" --layout vertical --data-file "$tmp/if-2a.json" >/dev/null || fail "window-png inflight order a"
    "$mb" --window-png "$tmp/w-if-2b.png" --layout vertical --data-file "$tmp/if-2b.json" >/dev/null || fail "window-png inflight order b"
    "$mb" --window-png "$tmp/w-if-2c.png" --layout vertical --data-file "$tmp/if-2c.json" >/dev/null || fail "window-png inflight order control"
    cmp -s "$tmp/w-if-2a.png" "$tmp/w-if-2b.png" && fail "swapping which vendor is older must change the bar render"
    cmp -s "$tmp/w-if-2a.png" "$tmp/w-if-2c.png" || fail "inflight bar order must follow age, not id (id-swap control)"
    # a refined second sample (a host's stream snapshot arriving after the payload
    # fallback first showed its requests) can reorder the live ids: the ladder must
    # re-deal the live rungs to the new oldest-first order. The reconciled render
    # must match one that had the right order from the start, and must NOT keep
    # the stale first-sample order
    python3 -c 'import json,sys
GLM, DS = "rits/zai-org/glm-5-3", "rits/deepseek-ai/DeepSeek-V4.1-Flash-1017"
d = json.load(open(sys.argv[1]))
d["inflight"].update(available=True, count=2, oldest_s=9)
def reqs(b_first):  # ids keep model+age; only the sampled ORDER flips
    a = {"id": "a", "proxy": ":4148", "model": GLM, "seconds": 9}
    b = {"id": "b", "proxy": ":4148", "model": DS, "seconds": 4}
    return [b, a] if b_first else [a, b]
d["inflight"]["requests"] = reqs(False); json.dump(d, open(sys.argv[2], "w"))  # first sample: a older
d["inflight"]["requests"] = reqs(True); json.dump(d, open(sys.argv[3], "w"))  # refined: b older' "$mbjson/fleet.json" "$tmp/if-r1.json" "$tmp/if-r2.json"
    "$mb" --window-png "$tmp/w-if-r.png" --layout vertical --data-file "$tmp/if-r1.json" --inflight-sample "$tmp/if-r2.json" >/dev/null || fail "window-png inflight reconcile"
    "$mb" --window-png "$tmp/w-if-r-ctrl.png" --layout vertical --data-file "$tmp/if-r2.json" >/dev/null || fail "window-png inflight reconcile control"
    "$mb" --window-png "$tmp/w-if-r-stale.png" --layout vertical --data-file "$tmp/if-r1.json" >/dev/null || fail "window-png inflight reconcile stale"
    cmp -s "$tmp/w-if-r.png" "$tmp/w-if-r-ctrl.png" || fail "a refined sample must re-deal the live rungs to the new age order"
    cmp -s "$tmp/w-if-r.png" "$tmp/w-if-r-stale.png" && fail "reconciled render must not keep the stale first-sample order"
    [[ "$dump" == *"[chart] requests/min"* && "$dump" == *"[chart] by model"* && "$dump" == *"[chart] by proxy"* ]] || fail "charts missing: $dump"
    [[ "$(dump_of normal --no-charts)" != *"[chart]"* && "$(dump_of normal --no-charts)" == *"Top models (1h): glm-5.3"* ]] || fail "--no-charts"
    [[ "$dump" == *"Open dashboard"* && "$dump" == *"Open logs folder"* && "$dump" == *"Refresh now"* && "$dump" == *"Copy status"* && "$dump" == *"Copy last error"* && "$dump" == *Quit* ]] || fail "actions missing"
    [[ "$dump" == *"Notifications"* && "$dump" == *"Launch at login"* ]] || fail "toggles/login row missing"
    [[ "$dump" == *"REROUTES (1h)"*"none"* ]] || fail "no-reroute row: $dump"
    dump=$(dump_of throttled)
    [[ "${dump%%$'\n'*}" == "title: ⚠ 429 5m" ]] || fail "throttled title: ${dump%%$'\n'*}"
    [[ "$dump" == *THROTTLED* && "$dump" == *"resets in 4m"* && "$dump" == *"ESTIMATE"* ]] || fail "throttled section: $dump"
    [[ "$(dump_of quota | head -1)" == "title: ⚠ 429 "[0-9]*d ]] || fail "quota title: $(dump_of quota | head -1)"
    [[ "$(dump_of quota)" == *"assumed next UTC month start"* ]] || fail "quota estimate label"
    [[ "$(dump_of spike | head -1)" == "title: ⚠ spike" ]] || fail "spike title: $(dump_of spike | head -1)"
    [[ "$(dump_of spike)" == *"Error spike"* ]] || fail "spike warning row"
    [[ "$(dump_of down | head -1)" == "title: ✖" ]] || fail "down title: $(dump_of down | head -1)"
    [[ "$(dump_of down)" == *"DOWN"* ]] || fail "down row"
    [[ "$(dump_of empty | head -1)" == "title: ● 0" && "$(dump_of empty)" == *"Last error: none logged"* ]] || fail "empty title/menu: $(dump_of empty | head -3)"
    [[ "$(dump_of old | head -1)" == "title: ⚠ 429 "* ]] || fail "old-events title: $(dump_of old | head -1)"
    dump=$(dump_of inflight)
    [[ "${dump%%$'\n'*}" == "title: ● 1 ⏳5" ]] || fail "in-flight title: ${dump%%$'\n'*}"
    [[ "$dump" == *"5 in flight · oldest glm-5.3 waiting"* ]] || fail "in-flight row: $dump"
    [[ "$(dump_of normal)" == *"n/a · no proxy reports in-flight"* ]] || fail "in-flight n/a row"
    dump=$(dump_of reroute-alias)
    [[ "${dump%%$'\n'*}" == "title: ● 4 ↪3" ]] || fail "reroute title: ${dump%%$'\n'*}"
    [[ "$dump" == *"sonnet→glm-5.3 ×2 alias"* && "$dump" == *"sonnet→deepseek-v4.1-flash ×1 alias"* ]] || fail "alias rows: $dump"
    [[ "$(dump_of reroute-vision)" == *"glm-5.3→deepseek-v4.1-flash ×1 vision"* ]] || fail "vision row"
    [[ "$(dump_of reroute-fallback)" == *"fallback 2"* ]] || fail "fallback row"
    dump=$(dump_of reroute-fallback-reason)
    [[ "$dump" == *"fallback:outage-500 2 · fallback:rate-limit 1"* ]] || fail "reason kinds summary: $dump"
    [[ "$dump" == *"×3 fallback:outage-500 2+fallback:rate-limit 1"* ]] || fail "reason route row: $dump"
    dump=$(dump_of copilot-quota)
    [[ "$dump" == *"COPILOT-API (:4141) · TRANSCRIPT-DERIVED"* && "$dump" == *"premium: 120/300 left (40%)"* && "$dump" == *"resets 2026-11-01"* && "$dump" == *"in flight: n/a"* ]] || fail "copilot section: $dump"
    [[ "$(dump_of copilot-unlimited)" == *"premium: unlimited · 301.6k credits used"* ]] || fail "copilot unlimited row"
    [[ "$(dump_of copilot-noquota)" == *"quota: unavailable"* ]] || fail "copilot no-endpoint row"
    # traffic share: section, toggles, status-item image (light/dark PNGs at @2x), logo resolution
    dump=$(dump_of share-mix)
    [[ "$dump" == *"TRAFFIC SHARE (15m · requests)"* && "$dump" == *"Models"* && "$dump" == *"Providers"* ]] || fail "share section: $dump"
    [[ "$dump" == *"GLM "*"50%  3 req"* && "$dump" == *"Claude "*"33%  2 req"* && "$dump" == *"GPT "*"17%  1 req"* ]] || fail "share model rows: $dump"
    [[ "$dump" == *"EnMaaS "*"67%  4 req"* && "$dump" == *"Vertex AI "*"33%  2 req"* ]] || fail "share provider rows: $dump"
    [[ "$dump" == *"[x] Show logo image in menubar"* && "$dump" == *"[x] Show text next to the image"* \
        && "$dump" == *"[ ] Show 1h traffic window"* && "$dump" == *"[ ] Show tokens as traffic metric"* ]] || fail "share toggles: $dump"
    [[ "$(dump_of share-1h)" == *"TRAFFIC SHARE (1h · requests)"* && "$(dump_of share-1h)" == *"[x] Show 1h traffic window"* ]] || fail "1h toggle state"
    [[ "$(dump_of share-tokens)" == *"TRAFFIC SHARE (15m · tokens)"* && "$(dump_of share-tokens)" == *"[x] Show tokens as traffic metric"* ]] || fail "tokens toggle state"
    [[ "$(dump_of share-idle)" == *"idle: no traffic in the window"* ]] || fail "idle share row"
    [[ "$(dump_of share-tokens-none)" == *"no token counts in this window: showing requests"* ]] || fail "tokens fallback note"
    [[ "$(dump_of share-mix --no-image)" == *"[ ] Show logo image in menubar"* && "$(dump_of share-mix --no-text)" == *"[ ] Show text next to the image"* ]] || fail "image/text toggle flags"
    local png w h
    for png in share-mix share-single share-idle share-copilot throttled spike; do
        "$mb" --status-png "$tmp/$png-light.png" --data-file "$mbjson/$png.json" >/dev/null || fail "status-png light $png"
        "$mb" --status-png "$tmp/$png-dark.png" --dark --data-file "$mbjson/$png.json" >/dev/null || fail "status-png dark $png"
        read w h <<<"$(python3 -I -c 'import struct,sys;d=open(sys.argv[1],"rb").read(24);assert d[:8]==b"\x89PNG\r\n\x1a\n";print(*struct.unpack(">II",d[16:24]))' "$tmp/$png-light.png")" || fail "status-png $png not a PNG"
        (( w >= 100 && h == 48 )) || fail "status-png $png size ${w}x${h} (want @2x: height 48)"
        cmp -s "$tmp/$png-light.png" "$tmp/$png-dark.png" && fail "status-png $png: light and dark renders are identical"
    done
    [[ "$("$mb" --status-png "$tmp/x.png" --data-file "$mbjson/share-mix.json" | tail -1)" == *"Models: GLM 50%, Claude 33%, GPT 17% · Providers: EnMaaS 67%, Vertex AI 33%"* ]] || fail "status-png description"
    "$mb" --status-png "$tmp/notext.png" --no-text --data-file "$mbjson/share-single.json" >/dev/null
    [[ "$(stat -f %z "$tmp/notext.png")" != "$(stat -f %z "$tmp/share-single-light.png")" ]] || fail "--no-text should change the render"
    [[ "$("$mb" --status-png "$tmp/x.png" --data-file "$mbjson/throttled.json" | head -1)" == *'state=throttled text="429 '* ]] || fail "throttled status-png state/text"
    "$mb" --status-png "$tmp/bad.png" --data-file "$tmp/bad.json" 2>/dev/null && fail "status-png on invalid JSON should exit non-zero"
    # floating window: menu items (state flags for the persisted choices), throttle spans/drift rows, headless PNGs per layout
    dump=$(dump_of normal)
    [[ "$dump" == *"[ ] Floating Window"* && "$dump" == *"Window Layout"*"[x] Horizontal"*"[ ] Vertical"*"[ ] History"* \
        && "$dump" == *"Window Graph"*"[ ] Bars = models"*"[ ] Lines = providers"*"[x] Both"* \
        && "$dump" == *"Window Opacity"*"[x] 100%"*"[ ] 80%"*"[ ] 60%"*"[ ] 40%"* && "$dump" == *"[ ] Window Click-through"* ]] || fail "window menu items: $dump"
    dump=$(dump_of normal --window-visible --window-layout vertical --window-graph lines --window-opacity 0.6 --window-click-through)
    [[ "$dump" == *"[x] Floating Window"* && "$dump" == *"[x] Vertical"* && "$dump" == *"[ ] Horizontal"* && "$dump" == *"[x] Lines = providers"* \
        && "$dump" == *"[x] 60%"* && "$dump" == *"[ ] 100%"* && "$dump" == *"[x] Window Click-through"* ]] || fail "window menu state flags: $dump"
    dump=$(dump_of throttle-overlap)
    [[ "$dump" == *"THROTTLE SPANS (last 1h)"* && "$dump" == *"EnMaaS · quota · since"*"(est.)"* && "$dump" == *"GitHub Copilot · rate-limit · ×2"*"[transcript-derived]"* ]] || fail "throttle span rows: $dump"
    dump=$(dump_of throttle-copilot-quota)
    [[ "$dump" == *"GitHub Copilot · quota"*"[transcript-derived]"* ]] || fail "copilot quota span row: $dump"
    dump=$(dump_of throttle-quota-usage)
    [[ "$dump" == *"GitHub Copilot · quota"*"[copilot-api /usage]"* && "$dump" != *"[transcript-derived]"* ]] || fail "copilot /usage quota rows: $dump"
    [[ "$(dump_of throttle-none)" == *"THROTTLE SPANS"*"no Copilot throttle data"* ]] || fail "honest no-data note"
    [[ "$(dump_of throttle-none)" != *"THROTTLED"* ]] || fail "no throttle: no THROTTLED section"
    dump=$(dump_of drift)
    [[ "$dump" == *"⚠ code needs updating: parse x-new-reset in hosted_only_hooks.py  (×2)"* && "$dump" == *"update the 429 body shape check"* && "$dump" == *"click to copy the hint"* ]] || fail "drift rows: $dump"
    [[ "$(dump_of normal)" != *"code needs updating"* ]] || fail "no drift field -> no drift row"
    dump=$(dump_of throttle-upstream)
    [[ "$dump" == *THROTTLED* && "$dump" == *"reset reported by upstream (upstream-header:retry-after)"* && "$dump" != *ESTIMATE* ]] || fail "upstream reset: no ESTIMATE label: $dump"
    [[ "$(dump_of throttle-estimate-source)" == *"ESTIMATE ·"* ]] || fail "estimate:* reset_source keeps the ESTIMATE label"
    [[ "$(dump_of throttled)" == *"ESTIMATE ·"* ]] || fail "legacy events (no reset_source) stay estimates"
    local layout
    local -A sizes=(horizontal 220x120 vertical 120x260 history 220x84)
    for png in throttle-overlap throttle-copilot throttle-copilot-quota throttle-none throttle-upstream empty spike fleet; do
        for layout in horizontal vertical history; do
            "$mb" --window-png "$tmp/win-$png-$layout-light.png" --layout $layout --size ${sizes[$layout]} --data-file "$mbjson/$png.json" >/dev/null || fail "window-png light $png $layout"
            "$mb" --window-png "$tmp/win-$png-$layout-dark.png" --dark --layout $layout --size ${sizes[$layout]} --data-file "$mbjson/$png.json" >/dev/null || fail "window-png dark $png $layout"
            read w h <<<"$(python3 -I -c 'import struct,sys;d=open(sys.argv[1],"rb").read(24);assert d[:8]==b"\x89PNG\r\n\x1a\n";print(*struct.unpack(">II",d[16:24]))' "$tmp/win-$png-$layout-light.png")" || fail "window-png $png $layout not a PNG"
            [[ "${w}x${h}" == "$(python3 -c 'import sys;a,b=sys.argv[1].split("x");print(f"{int(a)*2}x{int(b)*2}")' ${sizes[$layout]})" ]] || fail "window-png $png $layout size ${w}x${h}"
            cmp -s "$tmp/win-$png-$layout-light.png" "$tmp/win-$png-$layout-dark.png" && fail "window-png $png $layout: light and dark renders are identical"
        done
    done
    # throttle ribbons change the picture; graph modes differ; stale dims; default size/layout come out right
    cmp -s "$tmp/win-throttle-none-horizontal-light.png" "$tmp/win-throttle-overlap-horizontal-light.png" && fail "throttle spans did not change the render"
    "$mb" --window-png "$tmp/g-bars.png" --graph bars --data-file "$mbjson/throttle-overlap.json" >/dev/null
    "$mb" --window-png "$tmp/g-lines.png" --graph lines --data-file "$mbjson/throttle-overlap.json" >/dev/null
    "$mb" --window-png "$tmp/g-both.png" --graph both --data-file "$mbjson/throttle-overlap.json" >/dev/null
    cmp -s "$tmp/g-bars.png" "$tmp/g-lines.png" && fail "graph modes bars/lines render identically"
    cmp -s "$tmp/g-both.png" "$tmp/g-bars.png" && fail "graph modes both/bars render identically"
    "$mb" --window-png "$tmp/stale.png" --stale --data-file "$mbjson/throttle-overlap.json" >/dev/null
    cmp -s "$tmp/stale.png" "$tmp/g-both.png" && fail "--stale should dim the window"
    print -r -- 'not json' > "$tmp/bad.json"
    "$mb" --window-png "$tmp/bad-win.png" --data-file "$tmp/bad.json" 2>/dev/null && fail "window-png on invalid JSON should exit non-zero"
    # bad / missing data: error row, non-zero exit, no crash
    print -r -- 'not json' > "$tmp/bad.json"
    dump=$("$mb" --dump-menu --data-file "$tmp/bad.json") && fail "invalid JSON should exit non-zero"
    [[ "$dump" == "title: ?"* && "$dump" == *"poll failed"* && "$dump" == *Quit* ]] || fail "error menu: $dump"
    # single instance: a second helper exits at once while the first holds the lock (perl alarm = hang guard)
    local lockdir="$tmp/lock"; mkdir -p "$lockdir"
    python3 -c 'import fcntl,os,sys,time
fd=os.open(sys.argv[1]+"/menubar.lock",os.O_RDWR|os.O_CREAT,0o600);fcntl.flock(fd,fcntl.LOCK_EX);open(sys.argv[1]+"/ready","w").close();time.sleep(4)' "$lockdir" &
    local holder=$!
    local i; for i in {1..40}; do [[ -e "$lockdir/ready" ]] && break; sleep 0.1; done
    [[ "$(LLM_USAGE_DIR=$lockdir perl -e 'alarm 8; exec @ARGV' $mb 2>&1)" == *"already running"* ]] || { kill $holder 2>/dev/null; fail "second instance not refused"; }
    LLM_USAGE_DIR=$lockdir $usage menubar window show | grep -q "window show sent" && [[ "$(<$lockdir/menubar-window.cmd)" == show ]] || { kill $holder 2>/dev/null; fail "menubar window show did not write the command file"; }
    LLM_USAGE_DIR=$lockdir $usage menubar window | grep -q "window toggle sent" && [[ "$(<$lockdir/menubar-window.cmd)" == toggle ]] || { kill $holder 2>/dev/null; fail "menubar window default toggle"; }
    LLM_USAGE_DIR=$lockdir $usage menubar window bogus 2>/dev/null && { kill $holder 2>/dev/null; fail "bad window action must fail"; }
    kill $holder 2>/dev/null
else
    print -r -- "swiftc not found: skipping llm-usage-menubar compile/dump checks"
fi

# Logos: never in the repo; `menubar logos fetch` pins a commit + per-file sha256 (tests use local fixture PNGs, no network).
local notices="$repo/THIRD_PARTY_NOTICES.md" logo_sha logo_repo
logo_sha=$(sed -n 's/^LOGO_SHA = "\([0-9a-f]\{40\}\)"$/\1/p' "$usage")
logo_repo=$(sed -n 's/^LOGO_REPO = "\(.*\)"$/\1/p' "$usage")
[[ ${#logo_sha} == 40 && -n "$logo_repo" ]] || fail "LOGO_SHA / LOGO_REPO not found in llm-usage"
[[ -f "$notices" ]] || fail "THIRD_PARTY_NOTICES.md missing"
[[ "$(<$notices)" == *"https://github.com/$logo_repo"* && "$(<$notices)" == *"$logo_sha"* ]] || fail "THIRD_PARTY_NOTICES.md lacks the repo URL / pinned commit of llm-usage ($logo_repo @ $logo_sha)"
[[ "$(<$notices)" == *"MIT License"* && "$(<$notices)" == *"Copyright (c) 2023 LobeHub"* && "$(<$notices)" == *"trademarks"* ]] || fail "THIRD_PARTY_NOTICES.md lacks the license text / trademark note"
[[ "$(<$repo/README.md)" == *"THIRD_PARTY_NOTICES.md"* ]] || fail "README must credit the logo source and link THIRD_PARTY_NOTICES.md"
[[ -z "$(find "$repo/scripts" \( -name "*.png" -o -name "*.svg" \) -print)" ]] || fail "logo image files must not be committed under scripts/"
local logofix="$tmp/logo-fixture" lbase="$tmp/logo-menubar"
mkdir -p "$logofix/packages/static-png/light" "$lbase"
python3 -I - "$usage" "$logofix" <<'PYFIX' || fail "logo fixture"
import re, struct, sys, zlib
src = open(sys.argv[1]).read()
def png(rgba, n=8):
    raw = b"".join(b"\x00" + bytes(rgba) * n for _ in range(n))
    chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", n, n, 8, 6, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
files = re.findall(r'^    "[a-z-]+": \("([a-z-]+)", (?:True|False), "[0-9a-f]{64}"\),$', src, re.M)
assert len(files) >= 8, files
for f in files:
    open(f"{sys.argv[2]}/packages/static-png/light/{f}.png", "wb").write(png((200, 100, 50, 255)))
open(f"{sys.argv[2]}/LICENSE", "w").write("MIT License\n\nCopyright (c) 2023 LobeHub\n")
PYFIX
out=$(LLM_USAGE_MENUBAR_DIR="$lbase" $usage menubar logos fetch --from-dir "$logofix" 2>&1) && fail "fetch of unpinned files must fail the sha256 check: $out"
[[ "$out" == *"sha256 mismatch"*"nothing written"* && ! -e "$lbase/logos" ]] || fail "sha mismatch handling: $out"
out=$(LLM_USAGE_MENUBAR_DIR="$lbase" $usage menubar logos fetch --from-dir "$logofix" --no-verify) || fail "logos fetch (fixture): $out"
[[ -f "$lbase/logos/claude.png" && -f "$lbase/logos/openai.mono.png" && -f "$lbase/logos/glm.mono.png" && -f "$lbase/logos/vertex.png" && ! -e "$lbase/logos/enmaas.png" ]] || fail "fetched files: $(ls $lbase/logos)"
[[ "$(<$lbase/logos/LICENSE)" == *"Copyright (c) 2023 LobeHub"* ]] || fail "LICENSE not copied next to the logos"
[[ "$(<$lbase/logos/SOURCES.md)" == *"https://github.com/$logo_repo"* && "$(<$lbase/logos/SOURCES.md)" == *"$logo_sha"* && "$(<$lbase/logos/SOURCES.md)" == *"MIT"* && "$(<$lbase/logos/SOURCES.md)" == *"trademarks"* ]] || fail "SOURCES.md incomplete"
if [[ -x /usr/bin/swiftc ]] || command -v swiftc >/dev/null; then
    local lcfg="$tmp/logo-cfg"; mkdir -p "$lcfg/logos" "$mbdir/logos"
    cp "$logofix/packages/static-png/light/claude-color.png" "$lcfg/logos/claude.png"
    cp "$logofix/packages/static-png/light/zai.png" "$lcfg/logos/deepseek.mono.png"
    cp "$lbase/logos/"*.png "$mbdir/logos/"  # the fetched dir lives next to the built binary
    out=$(LLM_USAGE_MENUBAR_DIR="$mbdir" LLM_USAGE_CONFIG_DIR="$lcfg" $usage menubar logos) || fail "menubar logos: $out"
    [[ "$out" == *"claude "*"color "*"user dir: $lcfg/logos/claude.png"* ]] || fail "user dir must win over fetched: $out"
    [[ "$out" == *"deepseek "*"mono "*"user dir (mono, tinted)"* ]] || fail "user mono logo: $out"
    [[ "$out" == *"openai "*"mono "*"fetched (mono, tinted): $mbdir/logos/openai.mono.png"* ]] || fail "fetched mono logo: $out"
    [[ "$out" == *"enmaas "*"monogram "*"generated monogram"* && "$out" == *"$lcfg/logos"* && "$out" == *"logos fetch"* ]] || fail "monogram / hints: $out"
    [[ "${out##*$'\n'}" == *"https://github.com/$logo_repo @ ${logo_sha[1,12]}"*"MIT"*"THIRD_PARTY_NOTICES.md"* ]] || fail "last line must credit the source: ${out##*$'\n'}"
    LLM_USAGE_MENUBAR_DIR="$mbdir" LLM_USAGE_CONFIG_DIR="$lcfg" "$mb" --status-png "$tmp/logo-render.png" --data-file "$mbjson/share-mix.json" >/dev/null || fail "status-png with logos"
    rm -rf "$mbdir/logos"
fi
# install/uninstall only describe themselves under --dry-run and never touch launchd
out=$($usage menubar install --dry-run)
[[ "$out" == *"RunAtLoad"*"<true/>"* && "$out" == *"com.kaovilai.llm-usage-menubar"* && "$out" == *"would run: launchctl bootstrap"* && "$out" == *"menubar.log"* ]] || fail "install --dry-run: $out"
[[ "$($usage menubar uninstall --dry-run)" == *"would run: launchctl bootout"* ]] || fail "uninstall --dry-run"
[[ "$(LLM_USAGE_MENUBAR_DIR=$tmp/none $usage menubar status)" == *"built:     no"* ]] || fail "menubar status"

# Wiring: every launcher now runs the Go proxy (which writes the JSONL
# itself); only claude-copilot still drives a LiteLLM-style callback config
# via _claude_proxy_start's PYTHONPATH.
[[ -r "$repo/scripts/litellm_usage_log.py" ]] || fail "usage log module missing"
for f in vertex openai mlx; do
    grep -q "_claude_go_proxy_ensure" "$repo/zsh/functions/claude/providers/$f.zsh" || fail "$f does not launch the Go proxy"
done
python3 -m py_compile "$repo/scripts/litellm_usage_log.py" "$usage" || fail "py_compile"

# Restart commands exist for every proxy and the dispatcher rejects unknown names.
(
    source "$repo/zsh/functions/claude/load.zsh" >/dev/null 2>&1
    local fn
    for fn in claude-copilot-restart claude-vertex-restart claude-openai-restart claude-enmaas-restart \
              claude-hosted-only-restart codex-hosted-only-restart llm-proxy-restart; do
        (( $+functions[$fn] )) || { print -ru2 -- "FAIL: $fn not defined"; exit 1; }
    done
    llm-proxy-restart --list >/dev/null || { print -ru2 -- "FAIL: llm-proxy-restart --list"; exit 1; }
    llm-proxy-restart nope 2>/dev/null && { print -ru2 -- "FAIL: unknown target accepted"; exit 1; }
    llm-proxy-restart required nope 2>/dev/null && { print -ru2 -- "FAIL: required: unknown target accepted"; exit 1; }

    # EnMaaS restarts resolve the gateway name before stopping anything: one
    # stale manual resolver breaks only that name, so it must not cost a
    # working proxy, and the failure has to name the service DNS setting.
    local dnsbin="$tmp/dnsbin" dnslog="$tmp/dns-calls"
    mkdir -p "$dnsbin"
    cat > "$dnsbin/python3" <<'SH'
#!/bin/zsh
[[ -z "$DNS_STUB_DOWN" ]] || exit 2   # getaddrinfo "no such host"
[[ -z "$DNS_STUB_BLIND" ]] || exit 3  # could not even try
print -r -- 203.0.113.9
SH
    cat > "$dnsbin/networksetup" <<'SH'
#!/bin/zsh
case "$1" in
  -listallnetworkservices) print -r -- 'An asterisk (*) denotes that a network service is disabled.'; print -r -- Wi-Fi; print -r -- 'USB LAN' ;;
  -getdnsservers) if [[ "$2" == Wi-Fi ]]; then print -r -- "There aren't any DNS Servers set on Wi-Fi."; else print -r -- 1.1.1.1; fi ;;
esac
SH
    cat > "$dnsbin/scutil" <<'SH'
#!/bin/zsh
print -r -- 'resolver #1'
print -r -- '  nameserver[0] : 192.168.1.1'
SH
    # DoH stub: the pre-flight falls back here, so a real network call would
    # make this block machine-dependent. DOH_OK=1 answers, otherwise refuses.
    cat > "$dnsbin/curl" <<'SH'
#!/bin/zsh
[[ -z "$DOH_OK" ]] || { print -r -- '{"Status":0,"Answer":[{"type":1,"TTL":60,"data":"198.51.100.7"}]}'; exit 0 }
exit 7
SH
    chmod +x "$dnsbin"/*
    (
        path=("$dnsbin" $path)
        rehash
        _claude_enmaas_port() { print -r -- 4146; }
        claude-enmaas() { print -r -- started >> "$dnslog"; return 0; }
        _llm_proxy_wait_up() { return 0; }
        : > "$dnslog"
        local out rc=0
        out=$(claude-enmaas-restart 2>&1) || rc=$?
        [[ $rc == 0 ]] || fail "enmaas restart with working DNS (rc=$rc): $out"
        [[ "$out" == *"dns api.enmaas.devshift.net -> 203.0.113.9"* ]] || fail "dns resolve line missing: $out"
        [[ "$(<"$dnslog")" == started ]] || fail "restart did not relaunch: $(<"$dnslog")"
        : > "$dnslog"
        export DNS_STUB_DOWN=1
        rc=0 out=$(claude-enmaas-restart 2>&1) || rc=$?
        [[ $rc == 1 ]] || fail "unresolvable gateway with no DoH must fail the restart (rc=$rc): $out"
        [[ "$out" == *"dns api.enmaas.devshift.net does not resolve"* && "$out" == *"forwarders in use: 192.168.1.1"* \
           && "$out" == *"Wi-Fi: (DHCP)"* && "$out" == *"USB LAN: 1.1.1.1"* && "$out" == *"setdnsservers"* ]] \
            || fail "dns report: $out"
        [[ ! -s "$dnslog" ]] || fail "restart stopped a proxy while DNS was broken"
        # A dead system resolver is not fatal when DoH answers: the proxy shim
        # covers inference, so the restart may proceed.
        export DOH_OK=1
        : > "$dnslog"
        rc=0 out=$(claude-enmaas-restart 2>&1) || rc=$?
        [[ $rc == 0 && "$out" == *"198.51.100.7"*"DoH"* ]] || fail "DoH fallback should allow the restart (rc=$rc): $out"
        [[ "$(<"$dnslog")" == started ]] || fail "DoH fallback path skipped the restart: $(<"$dnslog")"
        unset DOH_OK
        # A resolver that cannot be queried at all must not block a restart.
        unset DNS_STUB_DOWN
        export DNS_STUB_BLIND=1
        : > "$dnslog"
        rc=0 out=$(claude-enmaas-restart 2>&1) || rc=$?
        [[ $rc == 0 && "$out" == *"could not check dns"* ]] || fail "uncheckable DNS must not block (rc=$rc): $out"
        [[ "$(<"$dnslog")" == started ]] || fail "uncheckable DNS skipped the restart: $(<"$dnslog")"
        exit 0
    ) || exit 1

    # `required`: only listening proxies whose dry-run check says stale (or
    # whose listener fails its health check) restart; fresh ones stay; an
    # unanswerable check is reported and fails the command without restarting.
    _claude_listen_pids() { case "$1" in "${COPILOT_API_PORT:-4141}"|"${CLAUDE_OPENAI_PROXY_PORT:-4145}"|"$(_hosted_only_knob CODEX_PROXY_PORT 4147)"|"${CLAUDE_VERTEX_PROXY_PORT:-4142}") print 1 ;; esac; }
    _llm_proxy_check_copilot() { print fresh; }
    _llm_proxy_check_openai() { print "stale: hook code or knobs"; }
    _llm_proxy_check_glm_codex() { print down; }
    _llm_proxy_check_vertex() { print unknown; }
    _llm_proxy_check_enmaas() { print "FAIL: enmaas is not listening and must not be checked" >&2; print stale; }
    # the dispatcher runs inside $(...) below, so the stubs record to a file
    local log="$tmp/restarted"; : > "$log"
    restarted() { tr '\n' ' ' < "$log" | sed 's/ $//'; }
    claude-copilot-restart() { print -r -- copilot >> "$log"; }
    claude-openai-restart() { print -r -- openai >> "$log"; }
    codex-hosted-only-restart() { print -r -- glm-codex >> "$log"; }
    claude-vertex-restart() { print -r -- vertex >> "$log"; }
    claude-enmaas-restart() { print -r -- enmaas >> "$log"; }
    local out rc=0
    out=$(llm-proxy-restart required 2>&1) || rc=$?
    [[ "$rc" == 1 ]] || { print -ru2 -- "FAIL: required should fail when a check is unanswerable (rc=$rc): $out"; exit 1; }
    [[ "$(restarted)" == "openai glm-codex" ]] || { print -ru2 -- "FAIL: required restarted '$(restarted)', want 'openai glm-codex': $out"; exit 1; }
    [[ "$out" == *"copilot"*"up to date; left running"* && "$out" == *"openai"*"changed: hook code or knobs; restarting"* \
       && "$out" == *"glm-codex"*"health check; restarting"* && "$out" == *"vertex"*"could not be checked"* && "$out" != *FAIL* ]] || { print -ru2 -- "FAIL: required output: $out"; exit 1; }
    # explicit names: a non-listening one is skipped, not restarted
    : > "$log"
    out=$(llm-proxy-restart required enmaas openai 2>&1) || { print -ru2 -- "FAIL: required enmaas openai: $out"; exit 1; }
    [[ "$(restarted)" == openai && "$out" == *"enmaas"*"not running; skipped"* ]] || { print -ru2 -- "FAIL: required with names: '$(restarted)' $out"; exit 1; }
    # `required-on-idle`: stale proxies are cut only when no request is in
    # flight on their port; a proxy busy past the deadline is reported, not cut.
    : > "$log"
    typeset -gi serving_polls=0
    _claude_port_serving() { [[ "$1" == "${CLAUDE_OPENAI_PROXY_PORT:-4145}" ]] && (( ++serving_polls <= 3 )); }
    out=$(llm-proxy-restart required-on-idle openai glm-codex 2>&1) || { print -ru2 -- "FAIL: required-on-idle: $out"; exit 1; }
    [[ "$(restarted)" == "glm-codex openai" ]] || { print -ru2 -- "FAIL: on-idle restarted '$(restarted)', want 'glm-codex openai' (idle one first): $out"; exit 1; }
    [[ "$out" == *"openai"*"will restart at the next idle moment"* && "$out" == *"openai"*"waiting for an idle moment"* \
       && "$out" == *"openai"*"idle; restarting now"* && "$out" == *"glm-codex"*"idle; restarting now"* ]] || { print -ru2 -- "FAIL: on-idle output: $out"; exit 1; }
    : > "$log"
    _claude_port_serving() { [[ "$1" == "${CLAUDE_OPENAI_PROXY_PORT:-4145}" ]]; }   # never idle
    out=$(LLM_PROXY_RESTART_IDLE_TIMEOUT=1 llm-proxy-restart required-on-idle openai copilot 2>&1) && { print -ru2 -- "FAIL: busy past deadline must fail: $out"; exit 1; }
    [[ "$(restarted)" == "" && "$out" == *"openai"*"still serving requests at the deadline"*"not restarted"* && "$out" == *"copilot"*"up to date"* ]] || { print -ru2 -- "FAIL: deadline: '$(restarted)' $out"; exit 1; }
    _claude_port_serving() { return 1; }

    # `all` still restarts every listener without checking
    : > "$log"
    llm-proxy-restart all >/dev/null 2>&1
    [[ "$(restarted)" == "copilot vertex openai glm-codex" ]] || { print -ru2 -- "FAIL: all restarted '$(restarted)'"; exit 1; }
    exit 0
) || exit 1

# copilot records its fingerprint with the same inputs it compares against at
# launch; a narrower record formula made every launch see a stale gateway.
# Every start/restart path must reuse those inputs, so compare all call sites
# instead of pinning a count that a new record path would silently invalidate.
local copilot_fp_all copilot_fp_canonical
copilot_fp_all=$(grep -c '_claude_proxy_fp ' "$repo/zsh/functions/claude/providers/copilot.zsh" || true)
copilot_fp_canonical=$(grep -cF 'cfp=$(_claude_proxy_fp "$(_claude_file_hash "${capi_data}/github_token" "${capi_data}/config.json" "$monitor")" "$(_claude_copilot_code_hash "$repo_dir")" "$port" "$plugins" "$monitor_dir")' "$repo/zsh/functions/claude/providers/copilot.zsh" || true)
[[ "$copilot_fp_all" -ge 2 && "$copilot_fp_all" == "$copilot_fp_canonical" ]] \
    || fail "copilot launch-time and recorded fingerprints use different inputs ($copilot_fp_canonical/$copilot_fp_all call sites canonical)"

# _claude_proxy_sync dry run (_CLAUDE_PROXY_SYNC_CHECK): verdict file, return 1, no kill.
(
    source "$repo/zsh/functions/claude/common.zsh" >/dev/null 2>&1
    export XDG_STATE_HOME="$tmp/sync-state"
    local verdict="$tmp/verdict" killed="$tmp/killed" port
    port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
    fakekill() { : > "$killed"; }
    export _CLAUDE_PROXY_SYNC_CHECK="$verdict"
    # nothing listening -> down
    _claude_proxy_sync t sync-test "http://127.0.0.1:$port/health" fp1 fakekill 1 && { print -ru2 -- "FAIL: dry run must return 1"; exit 1; }
    [[ "$(<"$verdict")" == down ]] || { print -ru2 -- "FAIL: down verdict: $(<"$verdict")"; exit 1; }
    python3 -c 'import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(self): self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()' "$port" &
    local srv=$!
    for i in {1..50}; do curl -sf --max-time 1 "http://127.0.0.1:$port/health" -o /dev/null && break; sleep 0.1; done
    # running, no record: adopt=1 -> fresh, adopt=0 -> stale
    _claude_proxy_sync t sync-test "http://127.0.0.1:$port/health" fp1 fakekill 1; [[ "$(<"$verdict")" == fresh ]] || { kill $srv; print -ru2 -- "FAIL: adopt fresh: $(<"$verdict")"; exit 1; }
    _claude_proxy_sync t sync-test "http://127.0.0.1:$port/health" fp1 fakekill 0; [[ "$(<"$verdict")" == stale ]] || { kill $srv; print -ru2 -- "FAIL: no-record stale: $(<"$verdict")"; exit 1; }
    [[ ! -e "$XDG_STATE_HOME/claude-sync-test.fingerprint" ]] || { kill $srv; print -ru2 -- "FAIL: dry run recorded a fingerprint"; exit 1; }
    # recorded: same -> fresh, different -> stale; nothing killed either way
    _claude_proxy_record sync-test fp1
    _claude_proxy_sync t sync-test "http://127.0.0.1:$port/health" fp1 fakekill 1; [[ "$(<"$verdict")" == fresh ]] || { kill $srv; print -ru2 -- "FAIL: recorded fresh: $(<"$verdict")"; exit 1; }
    _claude_proxy_sync t sync-test "http://127.0.0.1:$port/health" fp2 fakekill 1; [[ "$(<"$verdict")" == stale ]] || { kill $srv; print -ru2 -- "FAIL: recorded stale: $(<"$verdict")"; exit 1; }
    [[ ! -e "$killed" ]] || { kill $srv; print -ru2 -- "FAIL: dry run killed the proxy"; exit 1; }
    # without the variable the live path still restarts a stale idle proxy.
    # Wait for the health probe's socket to close first: an ESTABLISHED
    # connection legitimately counts as busy and would be reused, not killed.
    unset _CLAUDE_PROXY_SYNC_CHECK
    for i in {1..30}; do _claude_port_serving "$port" || break; sleep 0.1; done
    _claude_proxy_sync t sync-test "http://127.0.0.1:$port/health" fp2 fakekill 1 2>/dev/null
    [[ -e "$killed" ]] || { kill $srv; print -ru2 -- "FAIL: live path did not restart the stale proxy"; exit 1; }
    kill $srv 2>/dev/null
    exit 0
) || exit 1

# incremental parse of the append-only proxy log (audit perf: the live month
# file was fully re-parsed on every poll; cost grew linearly to month end)
python3 -I - "$repo/scripts" "$tmp" <<'PY' || fail "incremental proxy parse"
import importlib.machinery, importlib.util, json, os, sys
path_mod = os.path.join(sys.argv[1], "llm-usage")   # no .py suffix: give importlib the loader
spec = importlib.util.spec_from_file_location("llm_usage", path_mod,
        loader=importlib.machinery.SourceFileLoader("llm_usage", path_mod))
u = importlib.util.module_from_spec(spec)
spec.loader.exec_module(u)
path = os.path.join(sys.argv[2], "events-2026-11.jsonl")
def line(i): return json.dumps({"ts": f"2026-11-06T10:{i:02d}:00.000Z", "model": "glm", "status": 200}) + "\n"
open(path, "w").write("".join(line(i) for i in range(3)))
first = u.parse_cached("proxy", path, u.parse_proxy_file)
assert len(first) == 3, len(first)
with open(path, "a") as h: h.write("".join(line(i) for i in range(3, 5)))
second = u.parse_cached("proxy", path, u.parse_proxy_file)
assert len(second) == 5 and second[:3] == first, (len(second), second[:3] == first)
with open(path, "a") as h: h.write('{"ts": "2026-11-06T10:0')   # a half-written line
third = u.parse_cached("proxy", path, u.parse_proxy_file)
assert len(third) == 5, len(third)
with open(path, "a") as h: h.write('5:00.000Z", "model": "glm", "status": 200}\n')
fourth = u.parse_cached("proxy", path, u.parse_proxy_file)
assert len(fourth) == 6, len(fourth)
open(path, "w").write(line(1))   # replaced/truncated: falls back to the full parse
fifth = u.parse_cached("proxy", path, u.parse_proxy_file)
assert len(fifth) == 1, len(fifth)
# replaced with the same size and a newer mtime: the inode differs, so this is
# still a full reparse, not an "append" of nothing
import os as _os
tmp2 = path + ".new"
open(tmp2, "w").write("".join(line(i) for i in (2, 3)))
_os.replace(tmp2, path)
sixth = u.parse_cached("proxy", path, u.parse_proxy_file)
assert [e["t"] for e in sixth] == [e["t"] for e in u.parse_proxy_file(open(path), path)], sixth
print("ok")
PY

print -r -- "llm-usage tests passed"
