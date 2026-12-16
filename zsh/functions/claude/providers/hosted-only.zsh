# Takes effect: see docs/notes/change-take-effect.md. Launcher/settings logic applies on the NEXT claude launch
# (next T3 turn); the bridge exports the settings env into the client, so
# startup-read knobs (CLAUDE_CODE_MAX_OUTPUT_TOKENS) win there too.
# ---------------------------------------------------------------------------
# claude-hosted-only: EnMaaS-hosted free models only (GLM 5.3 main -- the
# stronger agentic coder per Artificial Analysis' Coding Agent Index; Inkling 2
# Small is the outage fallback, the auto-mode classifier / small-fast tier
# and the vision target, selectable with --model
# rits/thinkingmachines/Inkling-2-Small[1m]: the proxy's vision reroute sends
# image-carrying requests there because GLM answers 400 to images). Muse Spark
# Open and DeepSeek V4.1 Flash are only retired aliases now (served from the
# primary; DeepSeek left the gateway's hosted catalog 2026-12-15).
# Retired names stay as aliases: claude-glm-hybrid, claude-glm-only (the old
# "hybrid" mode put the auto-mode classifier on an OpenAI model; the fallback
# slot now covers classifier and helpers, so no OpenAI key or route is used).
#
# Claude Code picks the auto-mode classifier from ANTHROPIC_DEFAULT_SONNET_MODEL
# (claude-sonnet-5-5 / claude-opus-5-5 ids are refused there) and sends it to
# the same ANTHROPIC_BASE_URL as the main model. Hosted-only access (e.g. over
# the monthly EnMaaS budget) cannot reach Claude/GPT through EnMaaS, so all
# models go through the local "claude" hosted-only Go proxy
# (scripts/hosted-only-proxy.zsh, port 4148): both slots -> anthropic/
# Messages on the EnMaaS root (same as claude-enmaas). The slots keep the
# names they held before the 2026-11-14 swap and the 11-16 revert: "glm" =
# PRIMARY (GLM 5.3), "deepseek" = FALLBACK + vision target (Inkling 2 Small
# since 2026-12-15, multimodal — GLM answers 400 to images, so the reroute
# lands here). Short-name knob values follow the SLOTS, not the names — pin a
# full id when the model must not move, but keep the two slots distinct: a
# pair with one id in both slots has no outage fallback and no vision target
# (the launcher warns).
# The proxy's hook cuts reasoning on requests without a thinking field (GLM
# only reduces it, so the classifier/small-fast tiers are pinned to the fallback
# slot; Inkling honours thinking:disabled with a sub-second first token at the
# gateway's default effort — measured 0.85 s on a short prompt 2026-12-15).
# It also sends primary-slot requests that contain an image to the fallback
# slot (Inkling, multimodal). Main model and the subagent stay on the primary
# slot.
# Knobs: HOSTED_ONLY_CLASSIFIER_MODEL (sonnet tier = auto-mode classifier) and
# HOSTED_ONLY_SMALL_FAST_MODEL default the FALLBACK slot (Inkling 2 Small, the
# fast model: 0.85 s TTFT with thinking:disabled — the right latency profile
# for per-tool-call classification; Muse was rejected for the role because it
# always reasons before answering and the gateway emits malformed JSON for its
# thinking blocks). HOSTED_ONLY_SUBAGENT_MODEL (subagents, forced; workflow
# subagents too) defaults the PRIMARY slot (GLM 5.3, the stronger agentic
# coder). Values: glm, deepseek, inkling, or an id.
# HOSTED_ONLY_CLIENT_MAX_RETRIES (default 3) sets CLAUDE_CODE_MAX_RETRIES (Claude
# Code default 10) — bounds retries of real 5xx errors. Rate-limit and outage
# answers arrive as 429 + retry-after: with CLAUDE_CODE_RETRY_WATCHDOG=1 (set
# below) Claude Code sleeps through any reset up to 6 h in-process instead of
# failing the turn, so per-minute limits and short outages no longer stall into
# an error at all; a month-end quota still fails fast (x-should-retry:false)
# for T3 to snooze on. Verified against claude 2.1.322
# (docs/notes/claude-code-429-503-handling.md).
# Auto-mode review: the proxy ANSWERS the safeguards protocol server-side
# (HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL, default the fallback slot;
# the client-side classifier it replaces retires ~2027-01). Sessions ask for
# server review via CLAUDE_PROVIDER_AUTO_MODE_SERVER set to the flavor's base URL
# the settings pin both honor it, dotfiles#669). Set
# HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL=none to fall back to today's
# client-side classification while it still exists.
#
# Key: ENMAAS_API_KEY, passed only to the proxy. Stop it with
# claude-hosted-only-kill (identity-checked; only after sessions finish).
source "${${(%):-%x}:A:h:h:h:h:h}/scripts/hosted-only-proxy.zsh"

# _claude_hosted_launch [Claude arguments]
_claude_hosted_launch() (
    emulate -L zsh
    # The safeguards judge knob must be exported BEFORE the proxy ensure: the
    # daemon takes its environment — and the knob digest, which restarts an
    # idle proxy on change — at ensure time. Resolution lives in the shared
    # lib (_hosted_only_safeguards_judge) so the codex flavor exports the
    # SAME value and the shared :4148 fingerprint stays flavor-independent.
    _hosted_only_proxy_vars claude
    # NOT in $(...): command substitution would run the resolver in a
    # subshell and the export would never reach this shell — the ensure
    # would then hash the raw ambient value and re-derive an empty judge.
    _hosted_only_safeguards_judge >/dev/null
    local safeguards="${HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL-}"
    _hosted_only_proxy_ensure claude || {
        _hosted_only_proxy_has_state && print -ru2 -- "claude-hosted-only: to restart it: claude-hosted-only-kill"
        return 1
    }
    # Gate the client flip on what the RUNNING proxy actually serves — not on
    # what this shell resolved (CodeRabbit review). Two divergences:
    #   1) a busy proxy reused across a knob/code change (or kept after a key
    #      rejection) records an OLD fingerprint while ensure still exits 0;
    #   2) a judge id the route table cannot serve makes the daemon feature-off
    #      by design. Either way this session would ask a proxy that never
    #      answers; both fall back to the client-side pin for THIS launch,
    #      the documented degrade while the built-in classifier still exists.
    if [[ -n "${HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL-}" ]]; then
        local fp_line rec_fp rec_token
        if fp_line=$(_hosted_only_proxy_fp "$(_hosted_only_proxy_config)") \
            && _hosted_only_proxy_fp_load "$fp_line"; then
            read -r rec_fp rec_token < "$_hop_runtime/fingerprint" 2>/dev/null
            if [[ -z "$rec_fp" || "$rec_fp" != "$_hop_fp" ]]; then
                print -ru2 -- "claude-hosted-only: the running proxy predates the current safeguards config (busy or kept); auto-mode stays client-side this launch (claude-hosted-only-restart applies it once sessions finish)."
                export HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL=""
            else
                # Fresh daemon with an unservable judge id: the route table
                # serves only the pair and the alias ids — anything else
                # parses in the config but sgServable treats it as feature-off
                # forever, with the client armed to ask in vain. Same class
                # as the degenerate-pair warning.
                local judge="$HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL" ok=0 served
                for served in "$_hop_glm" "$_hop_deepseek" ${(s:,:)${_hop_aliases:-}}; do
                    [[ "$judge" == "$served" ]] && ok=1 && break
                done
                if (( ! ok )); then
                    print -ru2 -- "claude-hosted-only: HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL=$judge is not a served model (primary, fallback or alias); safeguards review stays client-side until the id is a route entry."
                    export HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL=""
                elif [[ "$judge" != "$_hop_glm" && "$judge" != "$_hop_deepseek" && "$judge" == rits/* ]]; then
                    # A retired rits/ alias the route table still serves
                    # (CodeRabbit review, dotfiles#671): the gate accepts it,
                    # but the proxy resolves aliases to the PRIMARY — a judge
                    # pinned as the full DeepSeek id before the retirement
                    # silently reviews as GLM now, and the fail-closed matrix
                    # never sees it (it answers, just as the wrong model).
                    # claude-* aliases always meant the primary and stay quiet.
                    # Say so: the pin is honored for compatibility, not as a
                    # reviewer choice.
                    print -ru2 -- "claude-hosted-only: HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL=$judge is a retired alias served from the primary ($_hop_glm) — the judge answers as $_hop_glm, not as the model the pin names; pin the fallback id ($_hop_deepseek) to choose that judge."
                fi
            fi
        fi
    fi
    local glm="$_hop_glm" ds="$_hop_deepseek"
    # "[1m]" opts the unknown hosted ids into a 1M window (EnMaaS: 1,000,000-token
    # context) and silences Claude Code's "isn't recognized · context assumed to
    # be 200k" warning; Claude Code strips it before the request, so the proxy
    # still sees the bare id. modelSettings keys use the bare id.
    local glm1m="${glm}[1m]" ds1m="${ds}[1m]"
    # Picker labels follow the CONFIGURED ids (hosted-only-review, dotfiles#671):
    # a pinned slot must not wear the default's name; non-default ids label with
    # their bare tail, same rule as the Codex catalogs.
    local glm_label="GLM 5.3" ds_label="Inkling 2 Small"
    [[ "$glm" != rits/zai-org/glm-5-3 ]] && glm_label="${glm##*/}"
    [[ "$ds" != rits/thinkingmachines/Inkling-2-Small ]] && ds_label="${ds##*/}"
    local -a picks=("fable=${glm1m}|${glm_label} (1M)" "opus=${glm1m}|${glm_label} (1M)" "haiku=${glm1m}|${glm_label} (1M)" "=${ds1m}|${ds_label} (1M, vision)")
    local classifier small subagent
    # Auto-mode classification and the small/fast tier default to the FALLBACK
    # slot (Inkling, 0.85 s TTFT with thinking:disabled on a short prompt, and
    # it honours thinking:disabled). A fallback outage is covered in-request by
    # the proxy's pair picker (classifier calls are image-free and can run on
    # either). Knobs override.
    classifier="$(_claude_hosted_ref "${HOSTED_ONLY_CLASSIFIER_MODEL:-$ds}" "$glm" "$ds")"
    # Safeguards judge for server-side auto-mode review (kaovilai/dotfiles
    # issue 669): resolved before the proxy ensure so the daemon sees it, and
    # RE-derived here AFTER the serving-proxy gate: a busy proxy reused across
    # a config change, or an unservable judge id, zeroed the export above, and
    # this launch pins client-side (the documented degrade). Default the
    # fallback slot — a cross-vendor judge decorrelates GLM's own failure
    # modes. "none"/"off" opts out the same way.
    local safeguards="${HOSTED_ONLY_SAFEGUARDS_CLASSIFIER_MODEL-}"
    small="$(_claude_hosted_ref "${HOSTED_ONLY_SMALL_FAST_MODEL:-$ds}" "$glm" "$ds")"
    # Subagents do the coding: the primary slot (GLM 5.3 tops Artificial
    # Analysis' Coding Agent Index, 48.9).
    subagent="$(_claude_hosted_ref "${HOSTED_ONLY_SUBAGENT_MODEL:-$glm}" "$glm" "$ds")"
    local -a reply
    _claude_picker_args "${picks[@]}"
    local settings='{}'
    (( ${#reply} )) && settings="$reply[2]"
    local max_retries="${HOSTED_ONLY_CLIENT_MAX_RETRIES:-${GLM_HYBRID_CLIENT_MAX_RETRIES:-3}}"
    # Claude Code caps one response at 32k output tokens by default and errors
    # ("exceeded the 32000 output token maximum") on a long tool call. The
    # hosted models take far more; the proxy clamps max_tokens at the window
    # edge, so a bigger budget is safe.
    # COUPLED to the Go proxy's clamp (scripts/hosted-only-go, MIN_OUTPUT, MAX_MODEL_LEN):
    # near the window edge the hook trims max_tokens, then refuses with a
    # compaction-hint 400. Changing this default means re-reading that block.
    local max_output="${HOSTED_ONLY_MAX_OUTPUT_TOKENS:-${GLM_HYBRID_MAX_OUTPUT_TOKENS:-128000}}"
    # Compaction window derived from the output cap: the client does not reserve
    # it, so without this the proxy trims max_tokens at the edge (see
    # _claude_auto_compact_window in common.zsh for the arithmetic and the
    # coupled settings). HOSTED_ONLY_AUTO_COMPACT_WINDOW=<n|off> overrides.
    local compact_window
    compact_window="$(_claude_auto_compact_window "$max_output" "${HOSTED_ONLY_AUTO_COMPACT_WINDOW-}")"
    # The hosted upstream (vLLM) has no server-side web search, so the session
    # gets one from the Parallel MCP instead (free, no auth; verified 2026-11-06:
    # web_search/web_fetch answer live queries). The proxy's strip-note and the
    # nudge hook route lookups there via T3_WEB_SEARCH_MCP; the paid delegate
    # stays as the fallback. Empty URL disables.
    local search_mcp_url="${HOSTED_ONLY_SEARCH_MCP_URL-https://mcp.parallel.ai/mcp}"
    local auto_mode_server="0"
    [[ -n "$safeguards" ]] && auto_mode_server="1"
    settings=$(jq -c --arg glm "$glm" --arg ds "$ds" --arg small "$small" --arg sub "$subagent" --arg retries "$max_retries" --arg maxout "$max_output" --arg mcpurl "$search_mcp_url" --arg ams "$auto_mode_server" '. + {
        apiKeyHelper: "",
        mcpServers: (if $mcpurl == "" then {} else {parallel: {type: "http", url: $mcpurl}} end),
        env: {ANTHROPIC_CUSTOM_HEADERS: "", CLAUDE_CODE_USE_VERTEX: "0", CLAUDE_CODE_USE_BEDROCK: "0",
          CLAUDE_CODE_USE_FOUNDRY: "0", CLAUDE_CODE_AUTO_MODE_SERVER: $ams,
          CLAUDE_CODE_MAX_RETRIES: $retries, CLAUDE_CODE_RETRY_WATCHDOG: "1",
          CLAUDE_CODE_MAX_OUTPUT_TOKENS: $maxout,
          ANTHROPIC_SMALL_FAST_MODEL: $small, CLAUDE_CODE_SUBAGENT_MODEL: $sub,
          CLAUDE_CODE_SUBAGENT_MODEL_FORCE: "1", CLAUDE_CODE_WORKFLOW_SUBAGENT_MODEL: $sub},
        modelSettings: {($glm): {effortLevel: "high"}, ($ds): {effortLevel: "medium"}}
      }' <<< "$settings") || return 1
    # window derived above; absent when the knob says off
    [[ -n "$compact_window" ]] && settings=$(jq -c --arg cw "$compact_window" '.env.CLAUDE_CODE_AUTO_COMPACT_WINDOW = $cw' <<< "$settings")
    _claude_copilot_unset_env
    unset ENMAAS_API_KEY OPENAI_API_KEY ANTHROPIC_FOUNDRY_API_KEY \
        ANTHROPIC_FOUNDRY_RESOURCE ANTHROPIC_FOUNDRY_BASE_URL CLAUDE_CODE_API_KEY_HELPER
    if [[ -n "$safeguards" ]]; then
        export CLAUDE_PROVIDER_AUTO_MODE_SERVER="$_hop_base"
    else
        unset CLAUDE_PROVIDER_AUTO_MODE_SERVER
    fi
    export ANTHROPIC_BASE_URL="$_hop_base" ANTHROPIC_API_KEY='' ANTHROPIC_AUTH_TOKEN="$_hop_token" \
        ANTHROPIC_MODEL="$glm1m" ANTHROPIC_DEFAULT_OPUS_MODEL="$glm1m" \
        ANTHROPIC_DEFAULT_SONNET_MODEL="$classifier" ANTHROPIC_DEFAULT_HAIKU_MODEL="$glm1m" \
        ANTHROPIC_DEFAULT_FABLE_MODEL="$glm1m" CLAUDE_CODE_USE_VERTEX=0 \
        CLAUDE_CODE_USE_BEDROCK=0 CLAUDE_CODE_USE_FOUNDRY=0 ANTHROPIC_CUSTOM_HEADERS=''
    # Hosted rits/* models have no server-side web search (vLLM ignores it).
    # Hook ~/.claude/hooks/nudge-web-search-via-luna.sh reads this route.
    export T3_WEB_SEARCH_DELEGATE="codex_rh_codex_api:gpt-5.6-luna"
    # Preferred search route: the Parallel MCP registered above. The hook and
    # the proxy's in-band note read this.
    [[ -n "$search_mcp_url" ]] && export T3_WEB_SEARCH_MCP="parallel"
    # Hook ~/.claude/hooks/shrink-view-image.sh shrinks images to this many px
    # (EnMaaS 413s on large request bodies).
    export T3_IMAGE_MAX_PX=1000
    _claude_invoke --settings "$settings" "$@"
)

# _claude_hosted_ref <glm|deepseek|inkling|id> <glm-id> <deepseek-id>: knob value ->
# "[1m]" model ref (short names glm / deepseek / inkling accepted; deepseek and
# inkling both name the fallback slot).
_claude_hosted_ref() {
    case "$1" in
        glm) print -r -- "${2}[1m]" ;;
        (deepseek|inkling)) print -r -- "${3}[1m]" ;;
        *\[1m\]) print -r -- "$1" ;;
        *) print -r -- "${1}[1m]" ;;
    esac
}


# Retired names (hybrid / glm-only) and the stop helper.
claude-hosted-only() { _claude_hosted_launch "$@"; }
claude-glm-hybrid() { claude-hosted-only "$@"; }
claude-glm-only() { claude-hosted-only "$@"; }

claude-hosted-only-kill() { _hosted_only_proxy_stop claude; }
claude-glm-hybrid-kill() { claude-hosted-only-kill; }
claude-glm-only-kill() { claude-hosted-only-kill; }
