# Takes effect: see docs/notes/change-take-effect.md. Launcher/settings logic applies on the NEXT claude launch
# (next T3 turn); the proxy config/hook parts change the controller digest and
# restart the IDLE proxy on the next launch or fleet-sync run.
# ---------------------------------------------------------------------------
# claude-enmaas: raw claude binary routed through the EnMaaS gateway via one
# shared loopback LiteLLM proxy (default :4146, CLAUDE_ENMAAS_PROXY_PORT).
# Requires ENMAAS_API_BASE_URL (gateway root, or its /v1) and ENMAAS_API_KEY
# exported in the shell. Caller env, saved claude-mode and persistent Claude
# settings stay intact; a caller's final --settings object/file is merged
# under the wrapper's transport/picker fields.
#
# Models: Anthropic (x-api-key) and gateway Bearer catalogs, plus the OpenAI
# upstream catalog reached through the same gateway/key (see
# _claude_enmaas_discover), newest Claude per tier, Sonnet default. Overrides:
#   CLAUDE_ENMAAS_MODEL                         default model
#   CLAUDE_ENMAAS_{OPUS,SONNET,HAIKU,FABLE}_MODEL  per-tier
#   CLAUDE_ENMAAS_MODEL_DIALECTS='id=responses other=chat'  exact ids needing
#     a dialect (anthropic -> /v1/messages, chat -> /v1/chat/completions,
#     responses -> /v1/responses); confirm gateway support first.
# A catalog entry is a selectable candidate, not proof of entitlement.
#
# Lifecycle: first launch starts the proxy, later launches reuse it; session
# exit leaves it running. Private runtime dir
# ~/.local/state/claude-enmaas-proxy-<uid>-<port> (0700/0600); config references
# os.environ/ENMAAS_API_KEY and Claude children only get the local token.
# Gateway/key/dependency/route/hook changes restart the proxy when no request
# is in flight; while it is serving one, the running proxy is reused with a
# notice (a route change it cannot serve fails with a restart instruction).
# Hook changes are compared by AST, so comment/docstring edits don't count.
# claude-enmaas-kill stops only the recorded, birth-time-verified proxy process
# group, or an earlier proxy of ours whose state files are gone (disconnects
# every session using it).
#
# The same proxy also serves Codex (codex-t3-enmaas, scripts/codex-provider.zsh:
# /v1/responses and /v1/chat/completions) so GLM and DeepSeek work there too.
# The Go binary (scripts/hosted-only-go) does everything the old LiteLLM
# hooks did (a boot failure is logged to <runtime>/proxy.log): grammar-tool
# strip and thinking-off for rits/ models, GLM->DeepSeek image reroute, Codex
# additional_tools flattening, the 429 reset rewrite T3 auto-resumes on, image
# budget prune before the gateway's 10 MiB body cap 413s, #responses sibling
# routing, and the usage JSONL for llm-usage. The rewrite answers /v1/messages
# with a 429 + retry-after; the launcher sets CLAUDE_CODE_RETRY_WATCHDOG=1 so
# Claude Code sleeps through any reset up to 6 h in-process instead of failing
# the turn (month-end quotas still fail fast for T3 to snooze on). Verified
# against claude 2.1.322 (docs/notes/claude-code-429-503-handling.md).
#   CLAUDE_ENMAAS_VISION_FALLBACK_MODEL=<id> additionally routes that model
#   through this proxy (off by default; image requests already move to
#   DeepSeek). The LiteLLM-era automatic retry of a failed GLM request on it
#   went with the LiteLLM impl; say the word and the Go proxy grows a generic
#   fallback table.
source "${${(%):-%N}:A:h}/enmaas-proxy.zsh"
typeset -g _CLAUDE_ENMAAS_SCRIPTS="${${(%):-%N}:A:h:h:h:h:h}/scripts"
# Same Go binary as the hosted-only flavors (scripts/hosted-only-go): source
# its launcher library for the SHARED knob list (_hosted_only_go_shared_env),
# so any improvement forwarded on the hosted-only route reaches this flavor
# too (tests/go-proxy-knob-parity.zsh enforces it in both directions).
source "${_CLAUDE_ENMAAS_SCRIPTS}/hosted-only-proxy.zsh"

# Hosted vLLM models routed with the Anthropic dialect on /v1/messages. Same
# knobs and defaults as the hooks read.
_claude_enmaas_glm_id() { print -r -- "${HOSTED_ONLY_GLM_MODEL:-${GLM_HYBRID_MODEL:-rits/zai-org/glm-5-3}}"; }
_claude_enmaas_deepseek_id() {
    # Must stay the same chain as _hosted_only_safeguards_judge's ds (judge
    # default and routes move together; dotfiles#670 review). Inkling since
    # 2026-12-15: DeepSeek V4.1 Flash left the gateway's hosted catalog.
    print -r -- "${HOSTED_ONLY_DEEPSEEK_MODEL:-${GLM_HYBRID_DEEPSEEK_MODEL:-rits/thinkingmachines/Inkling-2-Small}}"
}

# Exports what the proxy controller needs: the Go source dir (its hash is the
# code fingerprint) and the knob values both launchers must agree on or the
# running proxy refuses the second one. Call in a subshell before
# _claude_enmaas_proxy_program ensure. The Go binary resolves the gateway name
# over DoH itself (ENMAAS_DNS_FALLBACK_HOSTS names the only host it may).
_claude_enmaas_hook_env() {
    [[ -d "$_CLAUDE_ENMAAS_SCRIPTS/hosted-only-go" ]] || {
        print -ru2 -- "claude-enmaas: missing $_CLAUDE_ENMAAS_SCRIPTS/hosted-only-go."
        return 1
    }
    export CLAUDE_ENMAAS_GO_SRC="$_CLAUDE_ENMAAS_SCRIPTS/hosted-only-go"
    # A non-exported .zshrc assignment reaches _hosted_only_knob (hosted-only
    # launcher forwards it) but not this controller, which reads os.environ:
    # export the classifier knob so the EnMaaS Go child and its knob digest
    # see it too.
    [[ -n "${HOSTED_ONLY_CLASSIFIER_ROUTE_MODEL:-}" ]] && export HOSTED_ONLY_CLASSIFIER_ROUTE_MODEL
    export ENMAAS_RESPONSES_ROUTES="$(_claude_enmaas_glm_id),$(_claude_enmaas_deepseek_id)"
    export ENMAAS_DNS_FALLBACK_HOSTS="$(_claude_enmaas_gateway_host)"
    # Timeout knobs (aliases first; the shared list below resolves them):
    # the request deadline bounds only the upstream's response HEADERS and
    # STREAM_IDLE_TIMEOUT cuts a body with no bytes for that long.
    # ENMAAS_REQUEST_TIMEOUT also stays in config.json's per-route
    # request_timeout for documentation.
    [[ -n "${ENMAAS_REQUEST_TIMEOUT:-}" ]] && export HOSTED_ONLY_REQUEST_TIMEOUT="$ENMAAS_REQUEST_TIMEOUT"
    [[ -n "${ENMAAS_STREAM_IDLE_TIMEOUT:-}" ]] && export HOSTED_ONLY_STREAM_IDLE_TIMEOUT="$ENMAAS_STREAM_IDLE_TIMEOUT"
    # The shared Go-knob list (hosted-only-proxy.zsh): everything an
    # improvement to the hosted-only route needs forwarded lands here too, and
    # tests/go-proxy-knob-parity.zsh keeps it honest in both directions. All
    # entries are CHILD_ENV_PREFIXES vars, so the python controller passes
    # them to the serve child and the knob digest carries them in the proxy
    # identity.
    local kv
    _hosted_only_go_shared_env
    for kv in "${_hog_shared[@]}"; do export "$kv"; done
}

# Host the gateway URL points at: the only name the DoH fallback may resolve.
_claude_enmaas_gateway_host() {
    local url="${1:-${ENMAAS_API_BASE_URL:-https://api.enmaas.devshift.net}}"
    url="${url#*://}"
    print -r -- "${url%%/*}"
}

_claude_enmaas_root() {
    python3 - "$1" <<'PY'
import sys
from urllib.parse import urlsplit
try:
    value = sys.argv[1]
    if any(ord(c) <= 32 or ord(c) == 127 for c in value) or any(c in value for c in ('\\', '?', '#')):
        raise ValueError()
    u = urlsplit(value)
    host = u.hostname
    port = u.port
    if not host or u.username is not None or u.password is not None or u.query or u.fragment:
        raise ValueError()
    if u.scheme not in ('https', 'http'):
        raise ValueError()
    # Cleartext is only appropriate for a deliberately local test gateway.
    if u.scheme == 'http' and host.lower() not in ('localhost', '127.0.0.1', '::1'):
        raise ValueError()
    if any(c not in 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:' for c in host):
        raise ValueError()
    if port is not None and not 1 <= port <= 65535:
        raise ValueError()
    path = u.path.rstrip('/')
    if path not in ('', '/v1', '/v1/models', '/v1/messages', '/v1/chat/completions', '/v1/responses'):
        raise ValueError()
    print(f'{u.scheme}://{u.netloc}')
except (ValueError, UnicodeError):
    print('claude-enmaas: invalid ENMAAS_API_BASE_URL; use an HTTPS gateway root or /v1 endpoint (HTTP only on loopback), without credentials, query, or fragment.', file=sys.stderr)
    sys.exit(1)
PY
}

_claude_enmaas_port() {
    python3 - "${CLAUDE_ENMAAS_PROXY_PORT-}" <<'PY'
import socket, sys
explicit = sys.argv[1]
try:
    if explicit and (not explicit.isascii() or not explicit.isdecimal() or not 1 <= int(explicit) <= 65535):
        raise ValueError()
    # The shared service owns one fixed loopback port. Its authenticated
    # startup controller, not this validator, checks listener ownership.
    print(int(explicit) if explicit else 4146)
except ValueError:
    print('claude-enmaas: CLAUDE_ENMAAS_PROXY_PORT must be an integer from 1 to 65535.', file=sys.stderr)
    sys.exit(1)
PY
}

# Secrets go through curl's stdin config, not its argv or a saved config file.
# Do not follow redirects: discovery must not disclose the gateway key elsewhere.
_claude_enmaas_discover() {
    local dialect="$1" root="$2" key="$3" endpoint='/v1/models'
    # The beta gateway's /v1/models inventory omits OpenAI. Its Responses
    # passthrough reaches the same key's upstream catalog with this raw path;
    # curl must not normalize it back to the incomplete gateway inventory.
    [[ "$dialect" == responses ]] && endpoint='/v1/responses/../models'
    if [[ "$dialect" == anthropic ]]; then
        print -r -- "header = $(print -rn -- "x-api-key: $key" | jq -Rs .)"
        print -r -- 'header = "anthropic-version: 2023-06-01"'
    else
        print -r -- "header = $(print -rn -- "Authorization: Bearer $key" | jq -Rs .)"
    fi | command curl --silent --fail --connect-timeout 10 --max-time "${CLAUDE_ENMAAS_DISCOVERY_TIMEOUT:-15}" \
        --retry "${CLAUDE_ENMAAS_DISCOVERY_RETRIES:-2}" --retry-delay 1 --retry-max-time 40 --path-as-is \
        --proto '=http,https' --config - "${root}${endpoint}" 2>/dev/null
}

# Prints the merged model catalog JSON; an unavailable catalog degrades to empty.
_claude_enmaas_catalog() {
    local root="$1" a='{"data":[]}' b='{"data":[]}' r='{"data":[]}' payload
    payload=$(_claude_enmaas_discover anthropic "$root" "$ENMAAS_API_KEY")
    if jq -e '(.data | type == "array")' <<< "$payload" &>/dev/null; then a="$payload"; fi
    payload=$(_claude_enmaas_discover chat "$root" "$ENMAAS_API_KEY")
    if jq -e '(.data | type == "array")' <<< "$payload" &>/dev/null; then b="$payload"; fi
    payload=$(_claude_enmaas_discover responses "$root" "$ENMAAS_API_KEY")
    if jq -e '(.data | type == "array")' <<< "$payload" &>/dev/null; then
        r="$payload"
    else
        print -ru2 -- 'claude-enmaas: OpenAI catalog discovery unavailable; GPT models may be omitted. Exact supported IDs can still be pinned with CLAUDE_ENMAAS_MODEL_DIALECTS.'
    fi
    local merged cache="${XDG_CACHE_HOME:-$HOME/.cache}/claude-enmaas-catalog.json"
    merged=$(_claude_enmaas_models "$a" "$b" "$r") || return 1
    # Offline (e.g. flaky wifi) the last good catalog keeps a restart from
    # failing with "no usable models" after the old proxy was already stopped.
    if jq -e '.data | length > 0' <<< "$merged" &>/dev/null; then
        mkdir -p "${cache:h}" && print -r -- "$merged" >| "$cache"
    elif [[ -s "$cache" ]] && jq -e '.data | length > 0' "$cache" &>/dev/null; then
        print -ru2 -- 'claude-enmaas: catalog unreachable; using the last cached catalog.'
        merged=$(<"$cache")
    fi
    print -r -- "$merged"
}

_claude_enmaas_models() {
    local anthropic_json="$1" bearer_json="$2" responses_json="${3-}"
    [[ -n "$responses_json" ]] || responses_json='{"data":[]}'
    jq -nc --argjson a "$anthropic_json" --argjson b "$bearer_json" --argjson r "$responses_json" '
        def rows: (.data // [])[] | select(.id? | type == "string")
          | select(.id | test("^[A-Za-z0-9][A-Za-z0-9._:/@+\\[\\]-]*$"));
        ([($a | rows | . + {_enmaas_anthropic: true}),
          ($b | rows | . + {_enmaas_anthropic: false}),
          ($r | rows | select(.id | test("^(gpt-|chatgpt-|o[0-9])"))
            | select(.id | test("audio|realtime|transcribe|tts|image|embedding|moderation|search|instruct|diarize"; "i") | not)
            | select(.id | test("-[0-9]{4}(-[0-9]{2}-[0-9]{2})?$|-[0-9]{8}$") | not)
            | . + {_enmaas_anthropic: false, api_dialect: "responses"})]
         | group_by(.id)
         | map(.[0] + {
             _enmaas_anthropic: any(.[]; ._enmaas_anthropic),
             display_name: ([.[] | .display_name? | strings | select(length > 0)] | first // .[0].id),
             _enmaas_metadata_dialect: ([.[] | (.api_dialect // .dialect) | strings
               | select(. == "anthropic" or . == "chat" or . == "responses")] | first // null)
           })) as $models
        | {data: $models}'
}

# Build JSON (also valid YAML) so model ids/labels/URLs cannot inject config.
# Anthropic-compatible IDs are deliberately determined by discovery membership,
# explicit dialect metadata/overrides, or Claude-family naming; never owned_by.
_claude_enmaas_config() {
    local root="$1" token="$2" models="$3"; shift 3
    # request_timeout: cut a hung upstream (no answer, no gateway 504) so the
    # outage rewrite and model fallback can fire instead of stalling for
    # LiteLLM's 600 s default. 300 s covers a 1M-token prefill on a congested
    # gateway (measured 98 s for 900k).
    local rt="${ENMAAS_REQUEST_TIMEOUT:-300}"
    jq -nc --arg root "$root" --arg token "$token" \
        --arg routes "${ENMAAS_RESPONSES_ROUTES-}" \
        --argjson rt "$rt" \
        --argjson models "$models" --args '
        def claude: test("(^|/)claude([/_.-]|$)"; "i");
        def provider($d; $id):
          if $d == "anthropic" then "anthropic/" + $id
          elif $d == "responses" then "openai/responses/" + $id
          else "openai/" + $id end;
        def entry($id; $d): {model_name: $id, litellm_params: {
          model: provider($d; $id), api_key: "os.environ/ENMAAS_API_KEY",
          api_base: ($root + (if $d == "anthropic" then "" else "/v1" end)),
          request_timeout: $rt}};
        # "<id>#responses" siblings (Responses passthrough at /v1, upstream id
        # without any bridge prefix) serve Codex on /v1/responses; the Go proxy
        # picks them. Needed for the hosted vLLM models
        # (GLM, DeepSeek: Messages dialect at the root for Claude Code) and for
        # every responses-dialect id (whose "openai/responses/<id>" route would
        # send the bridge prefix upstream on a native Responses call).
        ($routes | split(",") | map(select(length > 0))) as $hosted
        | def passthrough($id): {model_name: ($id + "#responses"), litellm_params: {
            model: ("openai/" + $id), api_key: "os.environ/ENMAAS_API_KEY", api_base: ($root + "/v1"),
            request_timeout: $rt}};
        ($models.data | map({key: .id, value: .}) | from_entries) as $known
        | def dialect($id): ($known[$id] // {}) as $m
            | ($m._enmaas_dialect // $m._enmaas_metadata_dialect //
                (if $m._enmaas_anthropic or ($id | claude) or ($hosted | index($id))
                 then "anthropic" else "chat" end));
        ($ARGS.positional | unique) as $ids
        | ($ids | map(. as $id | entry($id; dialect($id)))) as $entries
        | ($hosted + ($ids | map(select(. as $id | dialect($id) == "responses"))) | unique
            | map(passthrough(.))) as $siblings
        | {model_list: ([entry("*"; "chat")] + $entries + $siblings),
           general_settings: {master_key: $token}}' "$@"
}

# Session cleanup only stops its Claude child; the shared proxy persists.
_claude_enmaas_cleanup() {
    if [[ "${_claude_enmaas_claude_pid-}" == <-> ]]; then
        # The backgrounded _claude_invoke is a subshell around the real claude;
        # TERM to the subshell alone would orphan it.
        local child
        for child in ${(f)"$(pgrep -P "$_claude_enmaas_claude_pid" 2>/dev/null)"}; do
            kill -TERM "$child" 2>/dev/null
        done
        kill -TERM "$_claude_enmaas_claude_pid" 2>/dev/null
        wait "$_claude_enmaas_claude_pid" 2>/dev/null
    fi
    [[ -n "${_claude_enmaas_tmp-}" ]] && command rm -rf -- "$_claude_enmaas_tmp"
    return 0
}

claude-enmaas() (
    emulate -L zsh
    setopt localtraps
    # Keep invocation-owned children in the foreground terminal process group;
    # an interactive parent's job control must not stop Claude with SIGTTIN.
    unsetopt monitor
    umask 077
    local dep
    for dep in python3 jq curl uv claude lsof; do
        command -v "$dep" &>/dev/null || {
            print -ru2 -- "claude-enmaas: missing dependency: ${dep}."
            return 1
        }
    done
    for dep in _claude_copilot_latest_model _claude_picker_args _claude_copilot_unset_env; do
        (( $+functions[$dep] )) || {
            print -ru2 -- 'claude-enmaas: source zsh/functions/claude/load.zsh, not this provider file alone.'
            return 1
        }
    done
    # The gateway has a documented default (same one every other path uses);
    # requiring ENMAAS_API_BASE_URL here made a key-only credentials file
    # (headless machines) unusable.
    [[ -n "${ENMAAS_API_KEY-}" ]] || {
        print -ru2 -- 'claude-enmaas: set ENMAAS_API_KEY in your environment.'
        return 1
    }
    # Reject control characters before handing the key to curl config parsing.
    [[ "$ENMAAS_API_KEY" != *[[:cntrl:]]* ]] || {
        print -ru2 -- 'claude-enmaas: ENMAAS_API_KEY contains an invalid control character.'
        return 1
    }
    local root port
    root=$(_claude_enmaas_root "${ENMAAS_API_BASE_URL:-https://api.enmaas.devshift.net}") || return 1
    port=$(_claude_enmaas_port) || return 1

    local _claude_enmaas_tmp="" _claude_enmaas_claude_pid=""
    _claude_enmaas_tmp=$(command mktemp -d "${TMPDIR:-/tmp}/claude-enmaas.XXXXXXXX") || return 1
    trap '_claude_enmaas_cleanup' EXIT
    command chmod 700 "$_claude_enmaas_tmp" || return 1
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP

    # Claude uses only the last --settings argument. Fold that caller layer
    # into our single generated layer instead of letting it replace isolation.
    local caller_settings='{}' settings_source='' settings_seen=0
    local -a forwarded
    while (( $# )); do
        case "$1" in
            --settings)
                (( $# >= 2 )) || {
                    print -ru2 -- 'claude-enmaas: --settings requires a file or JSON object.'
                    return 1
                }
                settings_source="$2"; settings_seen=1; shift 2 ;;
            --settings=*) settings_source="${1#--settings=}"; settings_seen=1; shift ;;
            --) forwarded+=("$@"); break ;;
            *) forwarded+=("$1"); shift ;;
        esac
    done
    set -- "${forwarded[@]}"
    if (( settings_seen )); then
        if [[ -f "$settings_source" ]]; then
            caller_settings=$(jq -ce 'select(type == "object")' "$settings_source" 2>/dev/null)
        else
            caller_settings=$(jq -ce 'select(type == "object")' <<< "$settings_source" 2>/dev/null)
        fi
        [[ -n "$caller_settings" ]] || {
            print -ru2 -- 'claude-enmaas: --settings must contain a valid JSON object or name a readable JSON file.'
            return 1
        }
    fi

    local models
    models=$(_claude_enmaas_catalog "$root") || return 1
    local selected="${CLAUDE_ENMAAS_MODEL-}" cli_model="" arg previous="" mapping id dialect
    local cli_seen=0
    for arg in "$@"; do
        if [[ "$previous" == --model ]]; then cli_model="$arg"; cli_seen=1; fi
        if [[ "$arg" == --model=* ]]; then cli_model="${arg#--model=}"; cli_seen=1; fi
        previous="$arg"
    done
    if [[ "$previous" == --model || ( "$cli_seen" == 1 && "$cli_model" == "" ) ]]; then
        print -ru2 -- 'claude-enmaas: --model requires a model id.'
        return 1
    fi
    local opus sonnet haiku fable fallback
    sonnet="${CLAUDE_ENMAAS_SONNET_MODEL:-$(_claude_copilot_latest_model sonnet "$models")}"
    opus="${CLAUDE_ENMAAS_OPUS_MODEL:-$(_claude_copilot_latest_model opus "$models")}"
    haiku="${CLAUDE_ENMAAS_HAIKU_MODEL:-$(_claude_copilot_latest_model haiku "$models")}"
    fable="${CLAUDE_ENMAAS_FABLE_MODEL:-$(_claude_copilot_latest_model fable "$models")}"
    fallback="${selected:-${sonnet:-${opus:-${haiku:-${fable:-$(jq -r '.data[0].id // empty' <<< "$models")}}}}}"
    # Catalogs are advisory: an exact CLI model works even if discovery is empty.
    case "$cli_model" in
        opus|sonnet|haiku|fable|'') ;;
        *) fallback="${fallback:-$cli_model}" ;;
    esac
    if [[ -z "$fallback" ]]; then
        print -ru2 -- 'claude-enmaas: no usable models discovered; set CLAUDE_ENMAAS_MODEL or --model to a confirmed gateway model id.'
        return 1
    fi
    if ! jq -e '.data | length > 0' <<< "$models" &>/dev/null; then
        print -ru2 -- 'claude-enmaas: model discovery is unavailable or empty; using explicit model configuration.'
    fi
    selected="${selected:-$fallback}"
    opus="${opus:-$fallback}" sonnet="${sonnet:-$fallback}"
    haiku="${haiku:-$fallback}" fable="${fable:-$fallback}"
    # CLI tier aliases still select their mapped tier without rewriting argv.
    case "$cli_model" in
        opus) selected="$opus" ;; sonnet) selected="$sonnet" ;;
        haiku) selected="$haiku" ;; fable) selected="$fable" ;;
        '') ;; *) selected="$cli_model" ;;
    esac

    # The hosted vLLM models have an explicit Anthropic mapping: GLM 5.3
    # (text-only; documented context 262144, output 65536) and the fallback
    # slot (Inkling 2 Small since 2026-12-15; 1M context, vision). These are
    # model metadata, not verified gateway transport limits or global Claude
    # settings.
    local glm ds
    glm=$(_claude_enmaas_glm_id) ds=$(_claude_enmaas_deepseek_id)
    # Labels follow the CONFIGURED ids (hosted-only-review, dotfiles#671): a
    # pinned slot must not wear the default's name; non-default ids label with
    # their bare tail, same rule as the Codex catalogs.
    local glm_label="GLM 5.3 (text-only recipe)" ds_label="Inkling 2 Small (1M, vision)"
    [[ "$glm" != rits/zai-org/glm-5-3 ]] && glm_label="${glm##*/}"
    [[ "$ds" != rits/thinkingmachines/Inkling-2-Small ]] && ds_label="${ds##*/} (1M, vision)"
    # GLM is text-only; the Go proxy moves requests carrying an image to
    # the fallback slot. The vision-fallback knob only adds the model's route now.
    local vision_fallback="${CLAUDE_ENMAAS_VISION_FALLBACK_MODEL-}"
    local -a ids pairs reply
    ids=("${(@f)$(jq -r '.data[].id' <<< "$models")}" "$selected" "$opus" "$sonnet" "$haiku" "$fable" "$glm" "$ds" "$vision_fallback")
    ids=("${(@)ids:#}")
    for mapping in ${=CLAUDE_ENMAAS_MODEL_DIALECTS}; do
        id="${mapping%=*}" dialect="${mapping##*=}"
        if [[ "$mapping" != *=* || "$id" == "" || "$dialect" != (anthropic|chat|responses) ]]; then
            print -ru2 -- 'claude-enmaas: CLAUDE_ENMAAS_MODEL_DIALECTS must contain space-separated id=anthropic, id=chat, or id=responses mappings.'
            return 1
        fi
        ids+=("$id")
        models=$(jq -c --arg id "$id" --arg dialect "$dialect" '
            if any(.data[]; .id == $id) then .data |= map(if .id == $id then ._enmaas_dialect = $dialect else . end)
            else .data += [{id: $id, _enmaas_dialect: $dialect}] end' <<< "$models") || return 1
    done
    ids=("${(@u)ids}")
    for id in "${ids[@]}"; do
        if ! jq -en --arg id "$id" '$id | test("^[A-Za-z0-9][A-Za-z0-9._:/@+\\[\\]-]*$")' &>/dev/null; then
            print -ru2 -- 'claude-enmaas: an override or CLI model id contains unsupported characters.'
            return 1
        fi
    done
    local label role
    pairs=()
    for role in fable opus sonnet haiku; do
        id="${(P)role}"
        label=$(jq -r --arg id "$id" '[.data[] | select(.id == $id) | .display_name // .id] | first // empty' <<< "$models")
        [[ "$id" == "$glm" ]] && label="$glm_label"
        [[ "$id" == "$ds" ]] && label="$ds_label"
        label="${label//|/ }"
        pairs+=("${role}=${id}|${label}")
    done
    for id in "${ids[@]}"; do
        label=$(jq -r --arg id "$id" '[.data[] | select(.id == $id) | .display_name // .id] | first // empty' <<< "$models")
        [[ "$id" == "$glm" ]] && label="$glm_label"
        [[ "$id" == "$ds" ]] && label="$ds_label"
        # The shared picker uses a pipe separator; never allow a label to inject it.
        label="${label//|/ }"
        pairs+=("=${id}|${label}")
    done
    _claude_picker_args "${pairs[@]}"
    local settings='{}'
    (( ${#reply} )) && settings="$reply[2]"
    # Claude Code caps one response at 32k output tokens by default; the hosted
    # and gateway models take more, and the proxy clamps at the window edge.
    # COUPLED to the Go proxy's clamp (scripts/hosted-only-go, MIN_OUTPUT /
    # MAX_MODEL_LEN): changing this default means re-reading that comment.
    local maxout="${ENMAAS_MAX_OUTPUT_TOKENS:-128000}"
    # Same compaction-window derivation as hosted-only (see
    # _claude_auto_compact_window in common.zsh). A gateway model with a smaller
    # window than this is unaffected: the client clamps to the model window.
    # ENMAAS_AUTO_COMPACT_WINDOW=<n|off> overrides.
    local compact_window
    compact_window="$(_claude_auto_compact_window "$maxout" "${ENMAAS_AUTO_COMPACT_WINDOW-}")"
    # The EnMaaS gateway models have no server-side web search (the proxy hooks
    # strip the tool), so the session gets one from the Parallel MCP (free, no
    # auth; verified 2026-11-06). The strip-note and nudge hook route lookups
    # there via T3_WEB_SEARCH_MCP. Empty URL disables.
    local search_mcp_url="${ENMAAS_SEARCH_MCP_URL-https://mcp.parallel.ai/mcp}"
    settings=$(jq -c --arg glm "$glm" --arg ds "$ds" --arg maxout "$maxout" --arg mcpurl "$search_mcp_url" '. + {
        apiKeyHelper: "",
        mcpServers: (if $mcpurl == "" then {} else {parallel: {type: "http", url: $mcpurl}} end),
        env: {ANTHROPIC_CUSTOM_HEADERS: "", CLAUDE_CODE_USE_VERTEX: "0", CLAUDE_CODE_USE_BEDROCK: "0", CLAUDE_CODE_USE_FOUNDRY: "0",
          CLAUDE_CODE_MAX_OUTPUT_TOKENS: $maxout, CLAUDE_CODE_RETRY_WATCHDOG: "1"},
        modelSettings: {($glm): {effortLevel: "high"}, ($ds): {effortLevel: "medium"}}
      }' <<< "$settings") || return 1

    # window derived above; absent when the knob says off
    [[ -n "$compact_window" ]] && settings=$(jq -c --arg cw "$compact_window" '.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW = $cw' <<< "$settings")
    local token base="http://127.0.0.1:${port}" config service
    # 60 s killed a booting proxy on small hosts, so every launch there failed
    # (audit); the Go binary boots in ms but the health wait keeps the budget.
    local timeout="${CLAUDE_ENMAAS_PROXY_START_TIMEOUT:-180}"
    [[ "$timeout" == <-> && "$timeout" -gt 0 && "$timeout" -le 900 ]] || {
        print -ru2 -- 'claude-enmaas: CLAUDE_ENMAAS_PROXY_START_TIMEOUT must be 1 through 900 seconds.'
        return 1
    }
    _claude_enmaas_hook_env || return 1
    config=$(_claude_enmaas_config "$root" '' "$models" "${ids[@]}") || return 1
    _claude_enmaas_proxy_program > "${_claude_enmaas_tmp}/proxy.py" || return 1
    export ENMAAS_API_KEY
    service=$(print -rn -- "$config" | python3 "${_claude_enmaas_tmp}/proxy.py" ensure \
        "$port" "$timeout" "$selected" "$opus" "$sonnet" "$haiku" "$fable" "$glm" "$ds" \
        "${glm}#responses" "${ds}#responses" ${${=CLAUDE_ENMAAS_MODEL_DIALECTS}%=*}) || return 1
    token=$(jq -er '.token' <<< "$service") || return 1
    # A running proxy's frozen routes win over newly discovered dialects.
    settings=$(jq -c --argjson supported "$(jq -c '.models' <<< "$service")" '
        .modelPicker.options |= map(select(.model as $m | $supported | index($m)))' <<< "$settings") || return 1
    # Saved settings can also contain env overrides. Pin the child transport in
    # the inline settings layer as well as process env; never save either layer.
    settings=$(jq -c --arg base "$base" --arg token "$token" --arg selected "$selected" \
        --arg opus "$opus" --arg sonnet "$sonnet" --arg haiku "$haiku" --arg fable "$fable" '
        .env += {ANTHROPIC_BASE_URL: $base, ANTHROPIC_API_KEY: "", ANTHROPIC_AUTH_TOKEN: $token,
          ANTHROPIC_MODEL: $selected, ANTHROPIC_DEFAULT_OPUS_MODEL: $opus,
          ANTHROPIC_DEFAULT_SONNET_MODEL: $sonnet, ANTHROPIC_DEFAULT_HAIKU_MODEL: $haiku,
          ANTHROPIC_DEFAULT_FABLE_MODEL: $fable, CLAUDE_CODE_API_KEY_HELPER: ""}' <<< "$settings") || return 1
    settings=$(jq -nc --argjson caller "$caller_settings" --argjson wrapper "$settings" \
        '$caller * $wrapper') || return 1
    # Clean only this subshell. Unrelated parent/wrapper state remains intact.
    _claude_copilot_unset_env
    unset ENMAAS_API_KEY ANTHROPIC_CUSTOM_HEADERS CLAUDE_CODE_USE_FOUNDRY ANTHROPIC_FOUNDRY_API_KEY \
        ANTHROPIC_FOUNDRY_RESOURCE ANTHROPIC_FOUNDRY_BASE_URL CLAUDE_CODE_API_KEY_HELPER
    export ANTHROPIC_BASE_URL="$base" ANTHROPIC_API_KEY='' ANTHROPIC_AUTH_TOKEN="$token" \
        ANTHROPIC_MODEL="$selected" ANTHROPIC_DEFAULT_OPUS_MODEL="$opus" \
        ANTHROPIC_DEFAULT_SONNET_MODEL="$sonnet" ANTHROPIC_DEFAULT_HAIKU_MODEL="$haiku" \
        ANTHROPIC_DEFAULT_FABLE_MODEL="$fable" CLAUDE_CODE_USE_VERTEX=0 \
        CLAUDE_CODE_USE_BEDROCK=0 CLAUDE_CODE_USE_FOUNDRY=0 ANTHROPIC_CUSTOM_HEADERS=''
    # Entitled EnMaaS models are rits/* only (no OpenAI/Claude entitlement),
    # so web search is unavailable; nudge hook routes searches to RH Luna.
    export T3_WEB_SEARCH_DELEGATE="codex_rh_codex_api:gpt-5.6-luna"
    # Preserve the terminal input while waiting on an owned child so TERM/HUP
    # traps run immediately even when Claude is still running interactively.
    _claude_invoke --settings "$settings" "$@" <&0 &
    _claude_enmaas_claude_pid=$!
    local result=0
    wait "$_claude_enmaas_claude_pid" || result=$?
    _claude_enmaas_claude_pid=''
    return "$result"
)

# Starts (or reuses) the shared proxy for Codex (scripts/codex-provider.zsh
# enmaas). Prints {"token","port","glm","deepseek"}. Same route freeze rules as
# claude-enmaas: a running proxy keeps its routes and hook code; a change fails
# with a restart instruction (claude-enmaas-kill). Needs ENMAAS_API_KEY; the
# gateway defaults to https://api.enmaas.devshift.net without ENMAAS_API_BASE_URL.
_claude_enmaas_codex_proxy() (
    emulate -L zsh
    unsetopt monitor
    umask 077
    local dep
    for dep in python3 jq curl uv lsof; do
        command -v "$dep" &>/dev/null || {
            print -ru2 -- "codex-enmaas: missing dependency: ${dep}."
            return 1
        }
    done
    [[ -n "${ENMAAS_API_KEY-}" && "$ENMAAS_API_KEY" != *[[:cntrl:]]* ]] || {
        print -ru2 -- 'codex-enmaas: ENMAAS_API_KEY is not set or contains a control character.'
        return 1
    }
    local root port glm ds models config service tmp
    root=$(_claude_enmaas_root "${ENMAAS_API_BASE_URL:-https://api.enmaas.devshift.net}") || return 1
    port=$(_claude_enmaas_port) || return 1
    glm=$(_claude_enmaas_glm_id) ds=$(_claude_enmaas_deepseek_id)
    models=$(_claude_enmaas_catalog "$root") || return 1
    local -a ids
    ids=("${(@f)$(jq -r '.data[].id' <<< "$models")}" "$glm" "$ds")
    ids=("${(@u)ids:#}")
    export ENMAAS_API_KEY
    _claude_enmaas_hook_env || return 1
    config=$(_claude_enmaas_config "$root" '' "$models" "${ids[@]}") || return 1
    tmp=$(command mktemp -d "${TMPDIR:-/tmp}/codex-enmaas.XXXXXXXX") || return 1
    trap 'command rm -rf -- "$tmp"' EXIT
    _claude_enmaas_proxy_program > "$tmp/proxy.py" || return 1
    service=$(print -rn -- "$config" | python3 "$tmp/proxy.py" ensure "$port" \
        "${CLAUDE_ENMAAS_PROXY_START_TIMEOUT:-180}" "$glm" "$ds" "${glm}#responses" "${ds}#responses") || return 1
    jq -nc --argjson s "$service" --arg port "$port" --arg glm "$glm" --arg ds "$ds" \
        '{token: $s.token, port: ($port | tonumber), glm: $glm, deepseek: $ds}'
)

# Dry run for `llm-proxy-restart required`: {"state": down|fresh|stale,
# "changed": [...], "busy": bool} for the shared proxy against the config this
# shell would launch with (same discovery and hook env as the Codex path, so
# the required routes are the hosted ids and their Responses siblings). Never
# starts, stops or rewrites anything.
_claude_enmaas_check() (
    emulate -L zsh
    unsetopt monitor
    umask 077
    local dep
    for dep in python3 jq curl lsof; do
        command -v "$dep" &>/dev/null || { print -ru2 -- "claude-enmaas: missing dependency: ${dep}."; return 1; }
    done
    [[ -n "${ENMAAS_API_KEY-}" && "$ENMAAS_API_KEY" != *[[:cntrl:]]* ]] || {
        print -ru2 -- 'claude-enmaas: ENMAAS_API_KEY is not set or contains a control character.'
        return 1
    }
    local root port glm ds models config tmp
    root=$(_claude_enmaas_root "${ENMAAS_API_BASE_URL:-https://api.enmaas.devshift.net}") || return 1
    port=$(_claude_enmaas_port) || return 1
    glm=$(_claude_enmaas_glm_id) ds=$(_claude_enmaas_deepseek_id)
    models=$(_claude_enmaas_catalog "$root") || return 1
    local -a ids
    ids=("${(@f)$(jq -r '.data[].id' <<< "$models")}" "$glm" "$ds")
    ids=("${(@u)ids:#}")
    export ENMAAS_API_KEY
    _claude_enmaas_hook_env || return 1
    config=$(_claude_enmaas_config "$root" '' "$models" "${ids[@]}") || return 1
    tmp=$(command mktemp -d "${TMPDIR:-/tmp}/enmaas-check.XXXXXXXX") || return 1
    trap 'command rm -rf -- "$tmp"' EXIT
    _claude_enmaas_proxy_program > "$tmp/proxy.py" || return 1
    print -rn -- "$config" | python3 "$tmp/proxy.py" check "$port" \
        0 "$glm" "$ds" "${glm}#responses" "${ds}#responses"
)

# Live shells may still carry the pre-rename claude-enmaas-kill alias, which
# would expand in the definition below and redefine kill-enmaas-api instead.
unalias claude-enmaas-kill 2>/dev/null || true
claude-enmaas-kill() (
    emulate -L zsh
    umask 077
    local port tmp result=0
    port=$(_claude_enmaas_port) || return 1
    tmp=$(command mktemp -d "${TMPDIR:-/tmp}/enmaas-kill.XXXXXXXX") || return 1
    trap 'command rm -rf -- "$tmp"' EXIT
    _claude_enmaas_proxy_program > "$tmp/proxy.py" || return 1
    python3 "$tmp/proxy.py" stop "$port" || result=$?
    return "$result"
)

# Pre-rename names -- claude-enmaas-kill is the current name (enmass -> enmaas).
alias kill-enmaas-api='claude-enmaas-kill'
alias kill-enmass-api='claude-enmaas-kill'
alias claude-enmass='claude-enmaas'
alias claude-enmass-kill='claude-enmaas-kill'
