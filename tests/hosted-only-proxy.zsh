#!/bin/zsh
# Offline tests for scripts/hosted-only-proxy.zsh (the Go impl is the only
# impl): generated config, hosted-only/legacy knob names, runtime dirs, the
# impl-retirement errors, retired-name aliases, and the launcher contracts.
# The Go proxy itself is exercised by tests/hosted-only-go-proxy.zsh. No
# network, no real key. Skipped when `go` is not installed.
emulate -LR zsh
setopt err_exit pipe_fail
local repo="${0:A:h:h}"
local tmp
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { print -ru2 -- "FAIL: $*"; exit 1; }

if ! command -v go >/dev/null; then
    print -ru2 -- "skip: go not installed"
    exit 0
fi

export XDG_STATE_HOME="$tmp/state"
unset HOSTED_ONLY_CLAUDE_PROXY_PORT HOSTED_ONLY_CODEX_PROXY_PORT HOSTED_ONLY_GLM_MODEL HOSTED_ONLY_PROXY_TOKEN \
    GLM_HYBRID_CLAUDE_PROXY_PORT GLM_HYBRID_CODEX_PROXY_PORT GLM_HYBRID_MODEL GLM_HYBRID_PROXY_TOKEN \
    HOSTED_ONLY_PROXY_IMPL GLM_HYBRID_PROXY_IMPL LLM_PROXY_IMPL
source "$repo/scripts/hosted-only-proxy.zsh"
source "$repo/zsh/functions/claude/common.zsh"   # _claude_auto_compact_window for the launcher block

# Defaults
_hosted_only_proxy_vars codex
[[ "$_hop_port" == 4148 && "$_hop_runtime" == "$tmp/state/hosted-only-4148" ]] || fail "codex defaults (shared port, #599): $_hop_port $_hop_runtime"
[[ "${_hop_legacy_runtimes[2]}" == "$tmp/state/hosted-only-codex-4148" ]] || fail "legacy flavor dir: ${_hop_legacy_runtimes[*]}"
[[ "$_hop_token" == hosted-only-local ]] || fail "token default: $_hop_token"
_hosted_only_proxy_vars claude
[[ "$_hop_port" == 4148 ]] || fail "claude port: $_hop_port"
HOSTED_ONLY_CODEX_PROXY_PORT=4147 _hosted_only_proxy_vars codex
[[ "$_hop_port" == 4147 && "$_hop_runtime" == "$tmp/state/hosted-only-4147" ]] || fail "split-mode codex port: $_hop_port $_hop_runtime"
unset HOSTED_ONLY_CODEX_PROXY_PORT
_hosted_only_proxy_vars bogus 2>/dev/null && fail "bogus flavor accepted"

# The Go proxy is the only impl: the default is go, and the retired
# HOSTED_ONLY_PROXY_IMPL / LLM_PROXY_IMPL=litellm knobs fail loudly.
[[ "$_hop_impl" == go ]] || fail "default impl should be go: $_hop_impl"
HOSTED_ONLY_PROXY_IMPL=go _hosted_only_proxy_vars claude
[[ "$_hop_impl" == go ]] || fail "HOSTED_ONLY_PROXY_IMPL=go not read: $_hop_impl"
GLM_HYBRID_PROXY_IMPL=go _hosted_only_proxy_vars claude
[[ "$_hop_impl" == go ]] || fail "retired GLM_HYBRID_PROXY_IMPL=go ignored: $_hop_impl"
HOSTED_ONLY_PROXY_IMPL=LITELLM _hosted_only_proxy_vars claude 2>/dev/null && fail "HOSTED_ONLY_PROXY_IMPL=litellm must fail"
LLM_PROXY_IMPL=litellm _hosted_only_proxy_vars claude 2>/dev/null && fail "LLM_PROXY_IMPL=litellm must fail"
HOSTED_ONLY_PROXY_IMPL=bogus _hosted_only_proxy_vars claude 2>/dev/null && fail "an unknown impl value must fail"
_hosted_only_proxy_vars claude

# Config: both models in BOTH dialects (#599 merge), no OpenAI/luna route,
# claude sonnet alias served regardless of flavor. The YAML is documentation
# and a fingerprint input now (the Go binary serves from routes.json).
local cfg
_hosted_only_proxy_vars claude
cfg=$(_hosted_only_proxy_config)
[[ "$cfg" == *'"anthropic/rits/thinkingmachines/Inkling-2-Small"'* && "$cfg" == *'Muse-Spark-Open-816B-A42B-NVFP4'* && "$cfg" == *'rits/deepseek-ai/DeepSeek-V4.1-Flash-1017'* ]] || fail "claude config lacks hosted models (fallback slot + retired aliases): $cfg"
[[ "$cfg" == *'os.environ/HOSTED_ONLY_PROXY_TOKEN'* && "$cfg" == *'claude-sonnet-5-5'* ]] || fail "claude config shape"
[[ "$cfg" != *luna* && "$cfg" != *api.openai.com* ]] || fail "OpenAI route leaked into config"
[[ "$cfg" != *callbacks* && "$cfg" != *router_settings* && "$cfg" != *litellm_settings* ]] || fail "LiteLLM-only config blocks survived the retirement: $cfg"
_hosted_only_proxy_vars codex
cfg=$(_hosted_only_proxy_config)
[[ "$cfg" == *'"openai/rits/thinkingmachines/Inkling-2-Small"'* && "$cfg" == *'/v1"'* ]] || fail "codex dialect missing from merged config: $cfg"
[[ "$cfg" == *'Inkling-2-Small#openai'* && "$cfg" == *'Muse-Spark-Open-816B-A42B-NVFP4#openai'* && "$cfg" == *'DeepSeek-V4.1-Flash-1017#openai'* ]] || fail "suffixed groups missing: $cfg"
[[ "$cfg" == *'claude-sonnet-5-5'* ]] || fail "merged config must serve the claude alias for both flavors: $cfg"
[[ "$cfg" == *'model_name: "rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4"'* ]] || fail "merged config must carry the legacy Muse alias row the proxy serves: $cfg"
[[ "${cfg##*model_name: \"rits/thinkingmachines/Inkling-2-Small\"}" == *'#openai'* ]] || fail "bare primary group and suffixed group must be distinct entries: $cfg"
# the anthropic and openai deployments of the same model must not share a group
# (4 slot deployments + one anthropic/#openai pair per alias)
[[ "$(grep -c 'model_name:' <<< "$cfg")" == 14 ]] || fail "merged config must have 14 deployments (2 slots x 2 wires + 5 aliases x 2 wires): $cfg"

# knob defaults and overrides (fingerprint inputs)
[[ "$_hop_fallback" == "1 1 60 600 1048576 512 3 16000" ]] || fail "fallback knob defaults: $_hop_fallback"
HOSTED_ONLY_FALLBACK=0 HOSTED_ONLY_MAX_MODEL_LEN=999999 _hosted_only_proxy_vars codex
[[ "$_hop_fallback" == "0 1 60 600 999999 512 3 16000" ]] || fail "HOSTED_ONLY_FALLBACK / MAX_MODEL_LEN not read: $_hop_fallback"
_hosted_only_proxy_vars codex
# The merged config serves the claude alias for both flavors, so the alias knob
# (and the fingerprint it feeds) is flavor-independent
[[ "$_hop_aliases" == "claude-sonnet-5-5,claude-haiku-5-5,claude-opus-5-5,rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4,rits/deepseek-ai/DeepSeek-V4.1-Flash-1017" ]] || fail "codex flavor alias default (merged): $_hop_aliases"
[[ "$_hop_request_timeout" == 180 ]] || fail "request timeout default: $_hop_request_timeout"
_hosted_only_proxy_vars claude
[[ "$_hop_aliases" == "claude-sonnet-5-5,claude-haiku-5-5,claude-opus-5-5,rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4,rits/deepseek-ai/DeepSeek-V4.1-Flash-1017" ]] || fail "claude flavor alias default: $_hop_aliases"
HOSTED_ONLY_ALIAS_MODELS=x,y _hosted_only_proxy_vars claude
[[ "$_hop_aliases" == "x,y" ]] || fail "HOSTED_ONLY_ALIAS_MODELS not read: $_hop_aliases"
# The Go side TrimSpace's entries, so a spaced list must match ids here too
HOSTED_ONLY_ALIAS_MODELS="claude-sonnet-5-5, rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4" _hosted_only_proxy_vars claude
[[ "$_hop_aliases" == "claude-sonnet-5-5,rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4" ]] || fail "spaced alias list not normalized: $_hop_aliases"
[[ "$(_hop_slot_model rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4)" == "$_hop_glm" ]] || fail "spaced alias list breaks the slot mapping"
# a slot id is never an alias (the primary is a slot): listing it changes nothing
HOSTED_ONLY_ALIAS_MODELS="claude-sonnet-5-5, rits/zai-org/glm-5-3" _hosted_only_proxy_vars claude
[[ "$_hop_aliases" == "claude-sonnet-5-5" ]] || fail "the primary slot id must be dropped from the aliases: $_hop_aliases"
# A list filtered down to nothing is forwarded EMPTY, and the Go side reads set-but-
# empty as "no aliases" (not the default), so config.yaml, fingerprint and child agree
HOSTED_ONLY_ALIAS_MODELS="rits/zai-org/glm-5-3" _hosted_only_proxy_vars claude
[[ -z "$_hop_aliases" ]] || fail "an alias list of only the primary slot id must filter to nothing: [$_hop_aliases]"
_hosted_only_go_env
(( ${_hop_go_env[(I)HOSTED_ONLY_ALIAS_MODELS=]} )) || fail "the empty alias list must be forwarded as HOSTED_ONLY_ALIAS_MODELS= (set-but-empty = no aliases): ${_hop_go_env[(r)HOSTED_ONLY_ALIAS_MODELS=*]}"
_hosted_only_proxy_vars claude   # restore the default alias list
_hosted_only_proxy_vars claude   # restore the default alias list
# A pre-swap alias pin (claude-* only) wins over today's default and would drop
# the legacy GLM alias, so it warns instead of letting stored sessions 400
alias_pin=$(HOSTED_ONLY_ALIAS_MODELS=claude-sonnet-5-5 _hosted_only_proxy_vars claude 2>&1 >/dev/null)
[[ "$alias_pin" == *"without rits/meta-models/Muse-Spark-Open"* ]] || fail "alias pin warning missing: $alias_pin"
default_alias=$(_hosted_only_proxy_vars claude 2>&1 >/dev/null)
[[ "$default_alias" != *"without rits/meta-models/Muse-Spark-Open"* ]] || fail "the default alias list must not warn: $default_alias"
# a SLOT pinned to that id serves it without the alias row, so no warning there
slot_pinned=$(HOSTED_ONLY_GLM_MODEL=rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4 HOSTED_ONLY_ALIAS_MODELS=claude-sonnet-5-5 _hosted_only_proxy_vars codex 2>&1 >/dev/null)
[[ "$slot_pinned" != *"without rits/meta-models/Muse-Spark-Open"* ]] || fail "a slot pin of the retired id must not warn: $slot_pinned"
_hosted_only_proxy_vars claude   # the probes ran in subshells: restore the globals
# A carried-over DEEPSEEK_MODEL pin of the retired id (the slot default until
# the retirement) warns: the gateway dropped the id, so the pin keeps the
# fallback + vision slot on borrowed time (hosted-only-review, dotfiles#671)
retire_pin=$(HOSTED_ONLY_DEEPSEEK_MODEL=rits/deepseek-ai/DeepSeek-V4.1-Flash-1017 _hosted_only_proxy_vars claude 2>&1 >/dev/null)
[[ "$retire_pin" == *"hosted catalog has dropped"* ]] || fail "retired-id slot pin warning missing: $retire_pin"
[[ "$retire_pin" != *"without rits/deepseek-ai/DeepSeek-V4.1-Flash-1017"* ]] || fail "a slot pin of the retired id must not fire the alias-list warning: $retire_pin"
retire_default=$(_hosted_only_proxy_vars claude 2>&1 >/dev/null)
[[ "$retire_default" != *"hosted catalog has dropped"* ]] || fail "the default pair must not warn about the retired id: $retire_default"
# A carried-over pre-PR alias pin drops the NEW claude-tier aliases and warns:
# apps picking those ids otherwise hit the cost guard with no diagnostic
# (hosted-only-review, dotfiles#672)
new_alias_pin=$(HOSTED_ONLY_ALIAS_MODELS=claude-sonnet-5-5 _hosted_only_proxy_vars claude 2>&1 >/dev/null)
[[ "$new_alias_pin" == *"without claude-haiku-5-5"* ]] || fail "stale alias pin warning missing for claude-haiku-5-5: $new_alias_pin"
[[ "$new_alias_pin" == *"without claude-opus-5-5"* ]] || fail "stale alias pin warning missing for claude-opus-5-5: $new_alias_pin"
[[ "$retire_default" != *"without claude-haiku-5-5"* ]] || fail "the default alias list must not warn about the new ids: $retire_default"
# The swap-window GLM_MODEL pin of the retired id resolves to a non-degenerate
# pair (primary = dropped id) and must warn too — the degenerate-pair message
# no longer catches it now the fallback default is a different id
retire_glm_pin=$(HOSTED_ONLY_GLM_MODEL=rits/deepseek-ai/DeepSeek-V4.1-Flash-1017 _hosted_only_proxy_vars claude 2>&1 >/dev/null)
[[ "$retire_glm_pin" == *"primary slot is pinned to rits/deepseek-ai/DeepSeek-V4.1-Flash-1017"* ]] || fail "retired-id primary-slot pin warning missing: $retire_glm_pin"
# An id that IS a slot is served as itself, never as an alias of the primary: the
# Go side drops it from the alias set, and so must the launcher (config.yaml,
# fingerprint and the slot mapping all read this list)
slot_alias=$(HOSTED_ONLY_DEEPSEEK_MODEL=rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4 zsh -c "source '$repo/scripts/hosted-only-proxy.zsh'; _hosted_only_proxy_vars claude 2>/dev/null; print -r -- \"\$_hop_aliases\"")
[[ "$slot_alias" == "claude-sonnet-5-5,claude-haiku-5-5,claude-opus-5-5,rits/deepseek-ai/DeepSeek-V4.1-Flash-1017" ]] || fail "a slot pinned to the retired Muse id must drop it (and only it) from the aliases: $slot_alias"
# A pre-swap DEEPSEEK_MODEL pin of the old fallback default now equals the
# primary; a degenerate pair kills the outage fallback and vision reroute, so
# the launcher says so instead of silently serving one model in both slots
degenerate=$(HOSTED_ONLY_GLM_MODEL=rits/same HOSTED_ONLY_DEEPSEEK_MODEL=rits/same _hosted_only_proxy_vars codex 2>&1 >/dev/null)
[[ "$degenerate" == *"both resolve to rits/same"* ]] || fail "degenerate pair warning missing: $degenerate"
normal=$(_hosted_only_proxy_vars codex 2>&1 >/dev/null)
[[ "$normal" != *"both resolve"* ]] || fail "distinct pair must not warn: $normal"
_hosted_only_proxy_vars codex   # the probe ran in subshells: restore the parent's globals
# A pre-swap pin (retired GLM id / claude-* alias) is routed by the primary slot,
# so launchers map it onto the primary id the catalogs actually list
[[ "$(_hop_slot_model rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4)" == "$_hop_glm" ]] || fail "legacy pin not mapped to the primary slot: $(_hop_slot_model rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4)"
[[ "$(_hop_slot_model claude-sonnet-5-5)" == "$_hop_glm" ]] || fail "claude alias pin not mapped to the primary slot"
[[ "$(_hop_slot_model "$_hop_deepseek")" == "$_hop_deepseek" ]] || fail "a slot id must pass through unchanged: $(_hop_slot_model "$_hop_deepseek")"
# Short names resolve to their slots through every selector (same mapping as
# the safeguards judge resolver), not just there (Copilot review, dotfiles#671)
[[ "$(_hop_slot_model glm)" == "$_hop_glm" ]] || fail "glm short name must resolve to the primary slot"
[[ "$(_hop_slot_model deepseek)" == "$_hop_deepseek" ]] || fail "deepseek short name must resolve to the fallback slot"
[[ "$(_hop_slot_model inkling)" == "$_hop_deepseek" ]] || fail "inkling short name must resolve to the fallback slot"
HOSTED_ONLY_REQUEST_TIMEOUT=99 _hosted_only_proxy_vars claude
[[ "$_hop_request_timeout" == 99 ]] || fail "HOSTED_ONLY_REQUEST_TIMEOUT not read: $_hop_request_timeout"
_hosted_only_proxy_vars codex
HOSTED_ONLY_IMAGE_BUDGET_BYTES=123 HOSTED_ONLY_IMAGE_CACHE_DAYS=2 _hosted_only_proxy_vars codex
[[ "$_hop_image_budget" == 123 && "$_hop_image_cache_days" == 2 ]] || fail "image knobs: $_hop_image_budget $_hop_image_cache_days"
_hosted_only_proxy_vars codex
[[ "$_hop_image_budget" == 2500000 && "$_hop_image_cache_days" == 1 ]] || fail "image knob defaults: $_hop_image_budget $_hop_image_cache_days"
# The fingerprint hashes the shared knob list itself: a forwarded knob missing
# from a hand-maintained copy (SEARCH_VERDICTS, PARALLEL_*, QUOTA_MONTH_TZ were)
# left a running proxy "fresh" on the old value. Two knobs, one from each side of
# that drift, must move the fingerprint.
[[ "$(<"$repo/scripts/hosted-only-proxy.zsh")" == *'knobs="${_hog_shared[*]}'* ]] || fail "fingerprint no longer derives from the shared knob list"
(
    export ENMAAS_API_KEY=test-key
    _hosted_only_proxy_vars claude
    base=$(_hosted_only_proxy_fp) || exit 1
    legacy=$(export HOSTED_ONLY_IMAGE_TOKENS=999; _hosted_only_proxy_vars claude; _hosted_only_proxy_fp) || exit 2
    missed=$(export HOSTED_ONLY_PARALLEL_ACCOUNT=https://example.test/account; _hosted_only_proxy_vars claude; _hosted_only_proxy_fp) || exit 3
    [[ "$base" != "$legacy" ]] || exit 4
    [[ "$base" != "$missed" ]] || exit 5
) || fail "fingerprint must move for every forwarded knob (exit $?)"

# The fp helper runs inside a command substitution, so every field the spawn
# path needs travels on its stdout line; the globals cannot cross back.
(
    export ENMAAS_API_KEY=test-key
    _hosted_only_proxy_vars claude
    fp_line=$(_hosted_only_proxy_fp) || exit 1
    _hosted_only_proxy_fp_load "$fp_line"
    [[ -n "$_hop_fp" && -n "$_hop_token_fp" ]] || exit 2
    [[ "$_hop_dns_host" == api.enmaas.devshift.net ]] || exit 3
) || fail "fp helper contract broken: fields do not reach the caller"

# Dry run (HOSTED_ONLY_CHECK_OUT): "down|fresh|stale <fp> <token hash>", return 1, nothing started or written.
(
    chk_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
    export HOSTED_ONLY_CODEX_PROXY_PORT=$chk_port ENMAAS_API_KEY=check-key HOSTED_ONLY_CHECK_OUT="$tmp/check-out"
    _hosted_only_proxy_vars codex
    _hosted_only_proxy_ensure codex 2>/dev/null && fail "dry run must return 1"
    read -r verdict fp tokfp < "$tmp/check-out"
    [[ "$verdict" == down && ${#fp} == 64 && ${#tokfp} == 64 ]] || fail "down verdict: $(<"$tmp/check-out")"
    [[ ! -e "$_hop_runtime/routes.json" ]] || fail "dry run wrote a routes file"
    python3 -c 'import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(self): self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()' "$chk_port" &
    srv=$!
    for i in {1..50}; do curl -sf --max-time 1 "http://127.0.0.1:$chk_port/health/liveliness" -o /dev/null && break; sleep 0.1; done
    _hosted_only_proxy_ensure codex 2>/dev/null
    [[ "$(cut -d' ' -f1 "$tmp/check-out")" == stale ]] || { kill $srv; fail "no fingerprint should read stale: $(<"$tmp/check-out")"; }
    mkdir -p "$_hop_runtime"; print -r -- "$fp $tokfp" > "$_hop_runtime/fingerprint"
    _hosted_only_proxy_ensure codex 2>/dev/null
    [[ "$(cut -d' ' -f1 "$tmp/check-out")" == fresh ]] || { kill $srv; fail "matching fingerprint should read fresh: $(<"$tmp/check-out")"; }
    print -r -- "$fp" > "$_hop_runtime/fingerprint"     # pre-split file: one field, token unknown -> unchanged
    _hosted_only_proxy_ensure codex 2>/dev/null
    [[ "$(cut -d' ' -f1 "$tmp/check-out")" == fresh ]] || { kill $srv; fail "one-field fingerprint should read fresh: $(<"$tmp/check-out")"; }
    print -r -- "$fp otherhash" > "$_hop_runtime/fingerprint"
    _hosted_only_proxy_ensure codex 2>/dev/null
    [[ "$(cut -d' ' -f1 "$tmp/check-out")" == stale ]] || { kill $srv; fail "token change should read stale: $(<"$tmp/check-out")"; }
    HOSTED_ONLY_IMAGE_BUDGET_BYTES=1 _hosted_only_proxy_ensure codex 2>/dev/null
    [[ "$(cut -d' ' -f1 "$tmp/check-out")" == stale ]] || { kill $srv; fail "knob change should read stale: $(<"$tmp/check-out")"; }
    kill $srv 2>/dev/null
    [[ "$(print -r -- "$fp $tokfp" >| "$_hop_runtime/fingerprint"; ls "$_hop_runtime")" == fingerprint ]] || fail "dry run left files: $(ls "$_hop_runtime")"
    exit 0
) || exit 1

# New knob names win; retired GLM_HYBRID_* names still work
HOSTED_ONLY_CODEX_PROXY_PORT=4157 _hosted_only_proxy_vars codex
[[ "$_hop_port" == 4157 && "$_hop_runtime" == *hosted-only-4157 ]] || fail "HOSTED_ONLY port: $_hop_port $_hop_runtime"
GLM_HYBRID_CODEX_PROXY_PORT=4167 GLM_HYBRID_MODEL=rits/x/old GLM_HYBRID_PROXY_TOKEN=oldtok _hosted_only_proxy_vars codex
[[ "$_hop_port" == 4167 && "$_hop_glm" == rits/x/old && "$_hop_token" == oldtok ]] || fail "legacy knobs ignored: $_hop_port $_hop_glm $_hop_token"
GLM_HYBRID_CODEX_PROXY_PORT=4167 HOSTED_ONLY_CODEX_PROXY_PORT=4177 HOSTED_ONLY_GLM_MODEL=rits/x/new GLM_HYBRID_MODEL=rits/x/old _hosted_only_proxy_vars codex
[[ "$_hop_port" == 4177 && "$_hop_glm" == rits/x/new ]] || fail "new knob should beat legacy: $_hop_port $_hop_glm"

# Retired names stay defined
local fn
source "$repo/zsh/functions/claude/providers/hosted-only.zsh"
for fn in claude-hosted-only claude-glm-hybrid claude-glm-only claude-hosted-only-kill claude-glm-hybrid-kill claude-glm-only-kill; do
    (( $+functions[$fn] )) || fail "missing function $fn"
done
[[ "$(whence -f claude-glm-hybrid)" == *claude-hosted-only* ]] || fail "claude-glm-hybrid is not an alias of claude-hosted-only"
# Short names resolve through the launcher's ref builder too (Copilot review, dotfiles#671)
[[ "$(_claude_hosted_ref inkling "$_hop_glm" "$_hop_deepseek")" == "${_hop_deepseek}[1m]" ]] || fail "inkling short name must resolve in _claude_hosted_ref"
[[ "$(_claude_hosted_ref deepseek "$_hop_glm" "$_hop_deepseek")" == "${_hop_deepseek}[1m]" ]] || fail "deepseek short name must resolve in _claude_hosted_ref"
[[ "$(_claude_hosted_ref glm "$_hop_glm" "$_hop_deepseek")" == "${_hop_glm}[1m]" ]] || fail "glm short name must resolve in _claude_hosted_ref"

# Claude launcher: CLAUDE_CODE_MAX_RETRIES in settings env (default 3, knob override)
_hosted_only_proxy_ensure() { _hosted_only_proxy_vars "$1"; }
_claude_picker_args() { reply=(); }
_claude_copilot_unset_env() { :; }
_claude_invoke() { print -r -- "$2"; }
local launched
launched=$(_claude_hosted_launch) || fail "launcher stub run"
[[ "$(jq -r .env.CLAUDE_CODE_MAX_RETRIES <<< "$launched")" == 3 ]] || fail "CLAUDE_CODE_MAX_RETRIES default: $launched"
[[ "$(jq -r .env.CLAUDE_CODE_RETRY_WATCHDOG <<< "$launched")" == 1 ]] || fail "CLAUDE_CODE_RETRY_WATCHDOG default: $launched"
launched=$(HOSTED_ONLY_CLIENT_MAX_RETRIES=7 _claude_hosted_launch) || fail "launcher stub run (knob)"
[[ "$(jq -r .env.CLAUDE_CODE_MAX_RETRIES <<< "$launched")" == 7 ]] || fail "HOSTED_ONLY_CLIENT_MAX_RETRIES ignored: $launched"
# Claude Code's own 32k output ceiling, raised for the hosted models
local launched_out
launched_out=$(_claude_hosted_launch) || fail "launcher stub run (max output)"
[[ "$(jq -r .env.CLAUDE_CODE_MAX_OUTPUT_TOKENS <<< "$launched_out")" == 128000 ]] || fail "CLAUDE_CODE_MAX_OUTPUT_TOKENS default: $launched_out"
launched_out=$(HOSTED_ONLY_MAX_OUTPUT_TOKENS=96000 _claude_hosted_launch) || fail "launcher stub run (max output knob)"
[[ "$(jq -r .env.CLAUDE_CODE_MAX_OUTPUT_TOKENS <<< "$launched_out")" == 96000 ]] || fail "HOSTED_ONLY_MAX_OUTPUT_TOKENS ignored: $launched_out"
# Claude Code compacts 33000 under CLAUDE_CODE_AUTO_COMPACT_WINDOW and reserves
# none of our 128000 output cap, so the launcher derives the window from it:
# 1048576 - 512 - 128000 - 45000 drift + 33000 = 908000 (see
# _claude_auto_compact_window in common.zsh for the arithmetic and coupling)
launched_out=$(_claude_hosted_launch) || fail "launcher stub run (compact window)"
[[ "$(jq -r .env.CLAUDE_CODE_AUTO_COMPACT_WINDOW <<< "$launched_out")" == 908000 ]] || fail "CLAUDE_CODE_AUTO_COMPACT_WINDOW default: $launched_out"
launched_out=$(HOSTED_ONLY_MAX_OUTPUT_TOKENS=96000 _claude_hosted_launch) || fail "launcher stub run (compact window follows the output cap)"
[[ "$(jq -r .env.CLAUDE_CODE_AUTO_COMPACT_WINDOW <<< "$launched_out")" == 940000 ]] || fail "window must follow HOSTED_ONLY_MAX_OUTPUT_TOKENS: $launched_out"
launched_out=$(HOSTED_ONLY_AUTO_COMPACT_WINDOW=650000 _claude_hosted_launch) || fail "launcher stub run (compact window override)"
[[ "$(jq -r .env.CLAUDE_CODE_AUTO_COMPACT_WINDOW <<< "$launched_out")" == 650000 ]] || fail "HOSTED_ONLY_AUTO_COMPACT_WINDOW ignored: $launched_out"
launched_out=$(HOSTED_ONLY_AUTO_COMPACT_WINDOW=off _claude_hosted_launch) || fail "launcher stub run (compact window off)"
[[ "$(jq -r '.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW // "absent"' <<< "$launched_out")" == absent ]] || fail "off must leave the window unset: $launched_out"
launched_out=$(HOSTED_ONLY_COMPACT_DRIFT_MARGIN=90000 _claude_hosted_launch) || fail "launcher stub run (drift margin)"
[[ "$(jq -r .env.CLAUDE_CODE_AUTO_COMPACT_WINDOW <<< "$launched_out")" == 863000 ]] || fail "HOSTED_ONLY_COMPACT_DRIFT_MARGIN ignored: $launched_out"
# the helper's guard rails: floor on a mistyped knob, nothing on a non-number
[[ "$(_claude_auto_compact_window 9999999)" == 200000 && -z "$(_claude_auto_compact_window abc)" ]] || fail "compact window floor / bad input"

# the search-less upstream gets web search from the Parallel MCP (issue 602)
launched_out=$(_claude_hosted_launch) || fail "launcher stub run (search mcp)"
[[ "$(jq -r '.mcpServers.parallel.type' <<< "$launched_out")" == http && "$(jq -r '.mcpServers.parallel.url' <<< "$launched_out")" == https://mcp.parallel.ai/mcp ]] || fail "parallel MCP not registered by default: $launched_out"
launched_out=$(HOSTED_ONLY_SEARCH_MCP_URL=https://example.invalid/mcp _claude_hosted_launch) || fail "launcher stub run (search mcp knob)"
[[ "$(jq -r '.mcpServers.parallel.url' <<< "$launched_out")" == https://example.invalid/mcp ]] || fail "HOSTED_ONLY_SEARCH_MCP_URL ignored: $launched_out"
launched_out=$(HOSTED_ONLY_SEARCH_MCP_URL= _claude_hosted_launch) || fail "launcher stub run (search mcp off)"
[[ "$(jq -r '.mcpServers.parallel // "absent"' <<< "$launched_out")" == absent ]] || fail "empty HOSTED_ONLY_SEARCH_MCP_URL must disable the MCP: $launched_out"

# --- safeguards judge resolution: knob-and-default chain, immune to stale
# _hop_* residue. claude-hosted-only-kill runs _hosted_only_proxy_vars in the
# INTERACTIVE shell, and an EnMaaS launch SUBSHELL inherits those globals while
# resolving the judge WITHOUT proxy_vars (_hosted_only_go_shared_env). A slot
# fallback in the resolver — first or last — let a pre-knob-change or
# pre-knob-CLEAR _hop_deepseek diverge from _claude_enmaas_deepseek_id's
# identical chain, which the fresh route table serves: unservable judge,
# silent feature-off (CodeRabbit review, PR 670 discussions r4874453543/r4874626409).
unset HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL GLM_HYBRID_SAFEGUARDS_CLASSIFIER_MODEL \
    HOSTED_ONLY_GLM_MODEL GLM_HYBRID_MODEL HOSTED_ONLY_DEEPSEEK_MODEL GLM_HYBRID_DEEPSEEK_MODEL
typeset -g _hop_deepseek=OLD/INTERACTIVE/RESIDUE _hop_glm=OLD/INTERACTIVE/GLM
got=$(HOSTED_ONLY_DEEPSEEK_MODEL=NEW/DEEPSEEK _hosted_only_safeguards_judge)
[[ "$got" == NEW/DEEPSEEK ]] || fail "judge must follow a changed slot knob over stale _hop_deepseek: $got"
got=$(_hosted_only_safeguards_judge)
[[ "$got" == rits/thinkingmachines/Inkling-2-Small ]] || fail "cleared slot knob must fall to the built-in default, not stale _hop_deepseek: $got"
[[ "$got" == "${HOSTED_ONLY_DEEPSEEK_MODEL:-${GLM_HYBRID_DEEPSEEK_MODEL:-rits/thinkingmachines/Inkling-2-Small}}" ]] || fail "judge default must equal _claude_enmaas_deepseek_id's chain (routes and judge move together): $got"
got=$(HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL=glm _hosted_only_safeguards_judge)
[[ "$got" == rits/zai-org/glm-5-3 ]] || fail "short-name glm must resolve the built-in default slot, not stale _hop_glm: $got"
# the shared-env entry the EnMaaS controller exports: same immunity inside
# the command-substitution subshell where the residue lives in production
got=$(_hosted_only_go_shared_env > /dev/null; print -r -- "${${_hog_shared[(r)HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL=*]}#*=}")
[[ "$got" == rits/thinkingmachines/Inkling-2-Small ]] || fail "shared-env judge entry must ignore stale _hop_ residue: $got"
unset _hop_deepseek _hop_glm

print -r -- "ok hosted-only-proxy"
