package main

import (
	"os"
	"strconv"
	"strings"
	"time"
)

// config mirrors the HOSTED_ONLY_* knobs read by hosted_only_hooks.py and
// hosted-only-proxy.zsh, so the Go path behaves like the LiteLLM path.
type config struct {
	Flavor     string // claude | codex
	Port       string
	RuntimeDir string
	Token      string

	GLM      string
	DeepSeek string
	Aliases  map[string]struct{}

	BaseURL string // gateway root, no trailing slash and no /v1 suffix
	APIKey  string
	// Vertex is set for the "vertex" flavor: upstream auth is an ADC access
	// token (vertex.go) and the request path is built per model
	// (vertexPath), not from the deployment dialect.
	Vertex bool

	VisionFallback bool
	FallbackOn     bool
	LimitRewrite   bool
	OutageRewrite  bool
	SearchNudge    bool
	// ClassifierRouteModel pins detected auto-mode classifier calls to this
	// model id ("" = off). See server.go.
	ClassifierRouteModel string

	// Safeguards answering (dotfiles#669): Claude Code auto mode pairs
	// dangerous-tool-use-2026-09-03 with a `safeguards` body field and
	// expects safeguard_results back. SafeguardsClassifierModel names the
	// model that judges the response's tool calls ("" = feature off, the
	// field is forwarded untouched); SafeguardsTimeoutSec bounds the nested
	// classification call. See safeguards.go.
	SafeguardsClassifierModel string
	SafeguardsTimeoutSec      int

	MaxModelLen   int
	OutputReserve int
	MinOutput     int
	BytesPerToken float64

	// Inline image handling (hosted_only_hooks.py item 6): the gateway caps a
	// request body and answers 413, so old inline images are replaced
	// oldest-first once the content exceeds ImageBudget. ImageTokens prices
	// each image in the clamp (base64 bytes are not tokens).
	ImageBudget    int
	ImageTokens    int
	ImageCacheDays int
	ImageCacheDir  string
	AttachmentsDir string
	// ImageWindowTurns keeps inline images only within the trailing N human
	// turns of the history, budget aside: a thread that has moved on from its
	// screenshots must return to the non-vision model (GLM) instead of
	// carrying every image it ever viewed — and the DeepSeek reroute any
	// surviving image forces — for the rest of the session. A turn starts at
	// a user message that is not a tool-result carrier, so an active agentic
	// task keeps its images for its whole turn no matter how many tool rounds
	// it runs. 0 disables.
	ImageWindowTurns int

	DefaultRetry   int
	ClientRetryMax int
	// LimitResetMax caps how far out a rewritten limit reset may be announced
	// (seconds; 0 disables). EnMaaS's monthly token quota answers 429 with a
	// retry-after of up to a month (observed 2026-11-20: 875,852 s ≈ 243 h to
	// the UTC month boundary), which T3 turns into a usage_limit hold for the
	// whole window. Capping is self-correcting: the client retries at the cap,
	// gets a fresh (smaller) reset, and the true end is only ever overshot by
	// one cap interval per retry.
	LimitResetMax  int
	OutageBase     int
	OutageMax      int
	OutageState    string // HOSTED_ONLY_OUTAGE_STATE: streaks survive a restart
	OutageCoalesce float64
	// RequestTimeout bounds the time to the upstream's RESPONSE HEADERS (first
	// byte of the answer), not the whole body: a long-but-active stream must
	// never be cut by a total deadline (2026-11-11: a >180 s GLM stream was cut
	// at exactly REQUEST_TIMEOUT and surfaced as "Claude API unknown").
	RequestTimeout time.Duration
	// StreamIdleTimeout cuts a stream that produced NO bytes for this long
	// (stalled upstream); 0 disables. Active streams are unaffected.
	StreamIdleTimeout time.Duration
	QuotaTZ           *time.Location
	UsageDir          string
	SearchDelegate    string

	// mlx warm gate (warm.go): the lazy load of mlx_lm.server must not block
	// a turn past its timeout. WarmRSSKB is the resident-RSS threshold that
	// counts as loaded (0 disables the gate); WarmRetryAfter is the 429
	// retry-after the client waits per attempt; WarmMax bounds how long the
	// gate holds requests before it lets them block upstream.
	WarmRSSKB      int
	WarmRetryAfter int
	WarmMax        int
	WarmServerCmd  string // CLAUDE_MLX_SERVER_CMD: the detached mlx_lm.server start
	WarmServerLog  string // CLAUDE_MLX_SERVER_LOG: where that start logs
	// SearchMCP names the web-search MCP server the launchers register for
	// sessions on this search-less upstream (T3_WEB_SEARCH_MCP, e.g. "parallel").
	SearchMCP string

	// Web-search shim (docs/notes/web-search-shim.md): HOSTED_ONLY_SEARCH_SHIM
	// emulates the hosted web_search server tool proxy-side against the
	// Parallel Search API for verdict-*ignored* models. Off by default until
	// soaked; participating in the knob/fingerprint restart machinery.
	SearchShim       bool
	SearchVerdicts   string // verdict cache file (model+gateway -> verdict, TTL'd)
	SearchDailyCap   int    // proxy-side daily ceiling on executed searches
	ParallelBase     string
	ParallelKey      string // env PARALLEL_API_KEY (auth ladder tier 1)
	ParallelState    string // OAuth-minted key + budget counter state dir
	ParallelPlatform string // OAuth device-flow base (platform.parallel.ai)
	ParallelMCP      string // anonymous free tier: the keyless MCP endpoint
	ParallelAccount  string // Account API base (key minting)

	// Routes is set for the enmaas flavor: the launcher's generated LiteLLM
	// config.json, read as a model -> deployment table.
	Routes *routeTable
}

// knob reads HOSTED_ONLY_<name>, then the retired GLM_HYBRID_<name>, then def.
func knob(name, def string) string {
	if v := os.Getenv("HOSTED_ONLY_" + name); v != "" {
		return v
	}
	if v := os.Getenv("GLM_HYBRID_" + name); v != "" {
		return v
	}
	return def
}

// knobSet is knob() for a list the launcher always forwards: it reports whether
// the knob is SET at all, so an explicitly empty value ("no entries") is not
// mistaken for "unset, use the default". The launcher filters the alias list
// (an active slot id is never an alias) and can legitimately forward an empty
// result; treating that as unset made the child serve aliases the generated
// config and fingerprint no longer listed.
func knobSet(name string) (string, bool) {
	if v, ok := os.LookupEnv("HOSTED_ONLY_" + name); ok {
		return v, true
	}
	if v, ok := os.LookupEnv("GLM_HYBRID_" + name); ok {
		return v, true
	}
	return "", false
}

// envInt reads a raw (unprefixed) env var: the mlx warm-gate knobs keep the
// provider's own CLAUDE_MLX_* names, matching CLAUDE_MLX_PORT and friends.
func envInt(name string, def, min int) int {
	v, err := strconv.Atoi(strings.TrimSpace(os.Getenv(name)))
	if err != nil {
		return def
	}
	if v < min {
		return min
	}
	return v
}

func intKnob(name string, def, min int) int {
	v, err := strconv.Atoi(strings.TrimSpace(knob(name, strconv.Itoa(def))))
	if err != nil {
		return def
	}
	if v < min {
		return min
	}
	return v
}

func boolKnob(name string, def bool) bool {
	d := "1"
	if !def {
		d = "0"
	}
	return knob(name, d) != "0"
}

func floatKnob(name string, def float64) float64 {
	v, err := strconv.ParseFloat(strings.TrimSpace(knob(name, strconv.FormatFloat(def, 'f', -1, 64))), 64)
	if err != nil || v < 1 {
		return def
	}
	return v
}

// imageCacheDir is HOSTED_ONLY_IMAGE_CACHE_DIR, else
// $XDG_STATE_HOME/hosted-only-image-cache (~/.local/state when unset). An
// override must be a directory dedicated to this proxy: the sweep deletes
// expired <sha1>.<ext> files in it.
func imageCacheDir() string {
	if dir := knob("IMAGE_CACHE_DIR", ""); dir != "" {
		return dir
	}
	state := os.Getenv("XDG_STATE_HOME")
	if state == "" {
		state = os.Getenv("HOME") + "/.local/state"
	}
	return state + "/hosted-only-image-cache"
}

// coalesceKnob reads HOSTED_ONLY_OUTAGE_COALESCE_SECONDS like the Python hook:
// any parseable float is accepted (0.5 and 0 are valid same-episode windows),
// unlike floatKnob which floors at 1 for the bytes-per-token ratio.
func coalesceKnob() float64 {
	v, err := strconv.ParseFloat(strings.TrimSpace(knob("OUTAGE_COALESCE_SECONDS", "5")), 64)
	if err != nil {
		return 5
	}
	return v
}

// routeTableFlavor reports whether the flavor serves from a launcher-generated
// route table passed via --config (LiteLLM-shaped model_list) instead of the
// knob-derived hosted-only table the binary writes itself.
func routeTableFlavor(flavor string) bool {
	switch flavor {
	case "enmaas", "mlx", "openai", "vertex":
		return true
	}
	return false
}

func dialectSuffixFor(flavor string) string {
	// Only the merged hosted-only config carries "#openai" siblings; the
	// single-dialect route-table flavors (enmaas, mlx, openai, vertex) have
	// bare model_name entries only.
	if flavor == "claude" || flavor == "codex" {
		return knob("DIALECT_SUFFIX", "#openai")
	}
	return knob("DIALECT_SUFFIX", "")
}

func loadConfig(flavor, port, runtimeDir string) *config {
	base := knob("ENMAAS_BASE_URL", strings.TrimSpace(os.Getenv("ENMAAS_API_BASE_URL")))
	if base == "" {
		base = "https://api.enmaas.devshift.net"
	}
	base = strings.TrimRight(base, "/")
	base = strings.TrimSuffix(base, "/v1")
	// The vertex flavor's deployment root is the publisher-models tree, not
	// the EnMaaS gateway; route entries leave api_base empty for it.
	if flavor == "vertex" {
		base = vertexBaseURL()
	}
	// Route-table flavors other than enmaas (mlx, openai) carry their own
	// upstream key via HOSTED_ONLY_UPSTREAM_KEY; enmaas keeps ENMAAS_API_KEY.
	// The vertex flavor never uses cfg.APIKey upstream (ADC instead) but the
	// serve startup check wants it non-empty.
	apiKey := os.Getenv("ENMAAS_API_KEY")
	if v := strings.TrimSpace(os.Getenv("HOSTED_ONLY_UPSTREAM_KEY")); v != "" {
		apiKey = v
	}

	// Baked-in defaults are per flavor, so a hand-run `ensure`/`watch` without
	// the launcher env regenerates the same pair that flavor actually serves.
	// The hosted-only slots keep their old names: GLM_MODEL is the primary,
	// DEEPSEEK_MODEL the fallback + vision target (slot names kept for knob
	// compatibility). The 2026-11-14 swap put DeepSeek primary with Muse as
	// fallback; the 2026-11-16 revert put GLM 5.3 back on the primary
	// (Artificial Analysis' Coding Agent Index has GLM ahead: 48.9) with
	// DeepSeek as the fallback, which is also the vision target because GLM
	// answers 400 to every image. 2026-12-15: the gateway's hosted catalog
	// dropped DeepSeek, and Inkling 2 Small takes the fallback (stronger coder
	// and perceiver than Muse, the only other image-capable hosted model, and
	// Muse's thinking blocks arrive as malformed JSON on the Messages wire).
	// Muse and DeepSeek stay aliases so their stored sessions keep working.
	// The enmaas controller sets no model knobs of its
	// own: the child receives exported HOSTED_ONLY_* values from the caller
	// (CHILD_ENV_PREFIXES in
	// zsh/functions/claude/providers/enmaas-proxy.zsh), while a non-exported
	// pin moves only the routes that launcher advertises.
	glmDefault, dsDefault, aliasDefault := "rits/zai-org/glm-5-3", "rits/thinkingmachines/Inkling-2-Small", ""
	if flavor == "claude" || flavor == "codex" {
		// claude-haiku-5-5 / claude-opus-5-5 joined 2026-12-17: external apps
		// pick other Claude-tier ids than the sonnet classifier alias
		// (dotfiles#672); they resolve to the primary like any claude-* alias.
		aliasDefault = "claude-sonnet-5-5,claude-haiku-5-5,claude-opus-5-5,rits/meta-models/Muse-Spark-Open-816B-A42B-NVFP4,rits/deepseek-ai/DeepSeek-V4.1-Flash-1017"
	}
	glmModel, dsModel := knob("GLM_MODEL", glmDefault), knob("DEEPSEEK_MODEL", dsDefault)
	aliases := map[string]struct{}{}
	aliasList := aliasDefault
	if v, ok := knobSet("ALIAS_MODELS"); ok {
		aliasList = v // set-but-empty means NO aliases, not the default
	}
	for _, a := range strings.Split(aliasList, ",") {
		// An id that IS a slot is served as itself: rewriteRequestMode expands
		// aliases to the primary BEFORE it looks at the slots, so a slot pinned to
		// an id that is also in the alias list (Muse as the fallback while it is
		// still a default alias) would silently answer from GLM instead.
		if a = strings.TrimSpace(a); a != "" && a != glmModel && a != dsModel {
			aliases[a] = struct{}{}
		}
	}

	tzName := strings.TrimSpace(os.Getenv("HOSTED_ONLY_QUOTA_MONTH_TZ"))
	if tzName == "" {
		tzName = "UTC"
	}
	tz, err := time.LoadLocation(tzName)
	if err != nil {
		tz = time.UTC
	}

	usageDir := os.Getenv("LLM_USAGE_DIR")
	if usageDir == "" {
		state := os.Getenv("XDG_STATE_HOME")
		if state == "" {
			state = os.Getenv("HOME") + "/.local/state"
		}
		usageDir = state + "/llm-usage"
	}

	return &config{
		Flavor:               flavor,
		Port:                 port,
		RuntimeDir:           runtimeDir,
		Token:                knob("PROXY_TOKEN", "hosted-only-local"),
		GLM:                  glmModel,
		DeepSeek:             dsModel,
		Aliases:              aliases,
		BaseURL:              base,
		APIKey:               apiKey,
		Vertex:               flavor == "vertex",
		VisionFallback:       boolKnob("VISION_FALLBACK", true),
		FallbackOn:           boolKnob("FALLBACK", true),
		LimitRewrite:         boolKnob("LIMIT_REWRITE", true),
		OutageRewrite:        boolKnob("OUTAGE_REWRITE", true),
		SearchNudge:          boolKnob("SEARCH_NUDGE", true),
		ClassifierRouteModel: knob("CLASSIFIER_ROUTE_MODEL", ""),
		// Set-aware: an exported-empty modern value (the zsh resolver's
		// answer for the off words, or an explicit disable) must WIN over a
		// stale legacy GLM_HYBRID_ id instead of falling through knob()'s
		// fallback chain (CodeRabbit, dotfiles#670).
		SafeguardsClassifierModel: func() string {
			if v, ok := knobSet("SAFEGUARDS_CLASSIFIER_MODEL"); ok {
				return sgNormOff(v)
			}
			return sgNormOff(knob("SAFEGUARDS_CLASSIFIER_MODEL", ""))
		}(),
		SafeguardsTimeoutSec: intKnob("SAFEGUARDS_CLASSIFIER_TIMEOUT_SECONDS", 30, 1),
		MaxModelLen:          intKnob("MAX_MODEL_LEN", 1048576, 1024),
		OutputReserve:        intKnob("OUTPUT_RESERVE", 512, 0),
		MinOutput:            intKnob("MIN_OUTPUT", 16000, 1),
		BytesPerToken:        floatKnob("BYTES_PER_TOKEN", 3),
		ImageBudget:          intKnob("IMAGE_BUDGET_BYTES", 2500000, 0),
		ImageWindowTurns:     intKnob("IMAGE_WINDOW_TURNS", 6, 0),
		ImageTokens:          intKnob("IMAGE_TOKENS", 2500, 1),
		ImageCacheDays:       intKnob("IMAGE_CACHE_DAYS", 1, 0),
		ImageCacheDir:        imageCacheDir(),
		AttachmentsDir:       os.Getenv("HOME") + "/.t3/userdata/attachments",
		DefaultRetry:         intKnob("RATE_LIMIT_DEFAULT_RETRY_SECONDS", 60, 1),
		// Default 21600 (6 h) matches Claude Code's watchdog persistent-wait
		// cap: the launchers run CLAUDE_CODE_RETRY_WATCHDOG=1, so a rewritten
		// 429 with a reset inside 6 h is waited out in-process instead of
		// failing the turn. Only longer resets (a month-end quota) get
		// x-should-retry:false and surface at once.
		ClientRetryMax: intKnob("CLIENT_RETRY_MAX_SECONDS", 21600, 0),
		// 1 h default: a held thread re-probes hourly instead of parking for
		// the rest of a monthly quota window.
		LimitResetMax:  intKnob("LIMIT_RESET_MAX_SECONDS", 3600, 0),
		WarmRSSKB:      envInt("CLAUDE_MLX_LOADED_RSS_KB", 10485760, 0),
		WarmRetryAfter: envInt("CLAUDE_MLX_WARM_RETRY_AFTER", 30, 1),
		WarmMax:        envInt("CLAUDE_MLX_WARM_MAX_SECONDS", 900, 0),
		WarmServerCmd:  strings.TrimSpace(os.Getenv("CLAUDE_MLX_SERVER_CMD")),
		WarmServerLog:  strings.TrimSpace(os.Getenv("CLAUDE_MLX_SERVER_LOG")), OutageBase: intKnob("OUTAGE_RETRY_SECONDS", 60, 1),
		OutageMax:         intKnob("OUTAGE_RETRY_MAX_SECONDS", 600, 1),
		OutageState:       strings.TrimSpace(knob("OUTAGE_STATE", "")),
		OutageCoalesce:    coalesceKnob(),
		RequestTimeout:    time.Duration(intKnob("REQUEST_TIMEOUT", 300, 1)) * time.Second,
		StreamIdleTimeout: time.Duration(intKnob("STREAM_IDLE_TIMEOUT", 300, 0)) * time.Second,
		QuotaTZ:           tz,
		UsageDir:          usageDir,
		SearchDelegate:    strings.TrimSpace(os.Getenv("T3_WEB_SEARCH_DELEGATE")),
		SearchMCP:         strings.TrimSpace(os.Getenv("T3_WEB_SEARCH_MCP")),
		SearchShim:        boolKnob("SEARCH_SHIM", false),
		SearchVerdicts:    strings.TrimSpace(knob("SEARCH_VERDICTS", "")),
		SearchDailyCap:    intKnob("SEARCH_DAILY_CAP", 500, 0),
		ParallelBase:      strings.TrimRight(knob("PARALLEL_BASE", "https://api.parallel.ai"), "/"),
		ParallelKey:       strings.TrimSpace(os.Getenv("PARALLEL_API_KEY")),
		ParallelState:     strings.TrimSpace(knob("PARALLEL_STATE", runtimeDir)),
		ParallelPlatform:  strings.TrimRight(knob("PARALLEL_PLATFORM", "https://platform.parallel.ai"), "/"),
		ParallelMCP:       strings.TrimRight(knob("PARALLEL_MCP", "https://mcp.parallel.ai/mcp"), "/"),
		ParallelAccount:   strings.TrimRight(knob("PARALLEL_ACCOUNT", "https://api.parallel.ai/account"), "/"),
	}
}

// stateDir is where the shim keeps its verdict cache, OAuth-minted Parallel
// key, and daily budget counter: the proxy runtime dir when the launcher gave
// one, else XDG state.
func (c *config) shimStateDir() string {
	if c.ParallelState != "" {
		return c.ParallelState
	}
	state := os.Getenv("XDG_STATE_HOME")
	if state == "" {
		state = os.Getenv("HOME") + "/.local/state"
	}
	return state + "/hosted-only-shim"
}

// isGLM reports whether the served model id is GLM or an alias served by GLM.
func (c *config) isGLM(model string) bool {
	if model == c.GLM {
		return true
	}
	_, ok := c.Aliases[model]
	return ok
}

// isRits reports whether the hooks' rits/ workarounds apply to this model.
func (c *config) isRits(model string) bool {
	return strings.HasPrefix(model, "rits/") || c.isGLM(model)
}

// allowedModel is the hosted-only cost guard: only the two hosted models and
// their aliases may be served. The enmaas flavor is governed by its route table
// instead.
func (c *config) allowedModel(model string) bool {
	if model == c.GLM || model == c.DeepSeek {
		return true
	}
	_, alias := c.Aliases[model]
	return alias
}
