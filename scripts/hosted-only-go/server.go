package main

import (
	"bytes"
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math"
	"net"
	"net/http"
	"net/url"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type app struct {
	cfg     *config
	client  *http.Client
	usage   *usageLog
	outages *outageTracker
	seq     atomic.Uint64

	// web-search shim (docs/notes/web-search-shim.md): verdict cache and the
	// Parallel Search client behind the auth ladder.
	verdicts *verdictStore
	parallel *parallelClient

	// quotaUntil is the reset of the last monthly-quota answer per model id.
	// Quota is account-wide (token quota AND USD budget gate the same EnMaaS
	// account), so a fallback to the other model would only buy the same 429
	// plus latency until the reset.
	quotaMu    sync.Mutex
	quotaUntil map[string]time.Time

	// mlx flavor: the lazy-load gate (warm.go) answers 429 + retry-after
	// while mlx_lm.server loads its weights.
	warmGateState warmGate

	// responsesOnly remembers chat-dialect models whose gateway answered "use
	// /v1/responses" (gpt-6-* reject function tools on chat completions, live
	// 2026-11-07): later Messages requests for them go straight to the Responses
	// translator instead of paying a failed chat call first.
	responsesOnly sync.Map // upstream model id -> true

	// vertex flavor: the cached ADC access token and its expiry (vertex.go).
	// Guarded by vxMu; empty token means "draw a fresh one".
	vxMu     sync.Mutex
	vxToken  string
	vxExpiry time.Time
}

func (a *app) noteQuota(model string, reset time.Time) {
	a.quotaMu.Lock()
	defer a.quotaMu.Unlock()
	if a.quotaUntil == nil {
		a.quotaUntil = map[string]time.Time{}
	}
	a.quotaUntil[model] = reset
}

func (a *app) quotaActive(model string) bool {
	a.quotaMu.Lock()
	defer a.quotaMu.Unlock()
	until, ok := a.quotaUntil[model]
	return ok && until.After(time.Now())
}

type outageStreak struct {
	count int
	last  time.Time
}

func newApp(cfg *config) *app {
	// One transport for the process: keep-alive (and HTTP/2 where the gateway
	// offers it) is shared across requests instead of re-dialing per call.
	// DNS failures for the allow-listed gateway name fall back to DoH
	// (doh.go), mirroring dns_fallback.py on the LiteLLM path.
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.ForceAttemptHTTP2 = true
	// The default pool keeps only 2 idle connections per host: with parallel
	// sessions (agent fanouts) every request past the second redials the
	// gateway — a full TCP+TLS handshake onto every request's first-byte
	// latency, and a connection storm the gateway's front door rates. Widen
	// the pool so bursts reuse warm connections.
	transport.MaxIdleConns = 256
	transport.MaxIdleConnsPerHost = 64
	transport.DialContext = dohDialContext(&net.Dialer{Timeout: 30 * time.Second}, sharedDoHResolver())
	// First-byte budget: request write to response headers.
	if cfg.RequestTimeout > 0 {
		transport.ResponseHeaderTimeout = cfg.RequestTimeout
	}
	verdictPath := cfg.SearchVerdicts
	if verdictPath == "" {
		verdictPath = filepath.Join(cfg.shimStateDir(), "search-verdicts.json")
	}
	return &app{
		cfg: cfg,
		// No total client deadline: it would cut actively-streaming answers
		// (see watchdog.go). The header budget and the idle watchdog bound the
		// two ways a request can actually stall.
		client:   &http.Client{Transport: transport},
		usage:    newUsageLog(cfg.UsageDir, cfg.Port),
		outages:  newOutageTracker(cfg.OutageState, cfg.OutageBase, cfg.OutageMax, time.Duration(cfg.OutageCoalesce*float64(time.Second))),
		verdicts: newVerdictStore(verdictPath),
		parallel: newParallelClient(cfg, log.Printf),
	}
}

func (a *app) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/health/liveliness" || r.URL.Path == "/health" {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"status":"ok"}`))
		return
	}
	if r.URL.Path == "/v1/models" && r.Method == http.MethodGet {
		if !a.authorized(r) {
			a.writeAuthError(w, r.URL.Path)
			return
		}
		a.writeModels(w)
		return
	}
	if !a.authorized(r) {
		a.writeAuthError(w, r.URL.Path)
		return
	}
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	// Register the handler BEFORE reading the body: idle detection keys on
	// the usage table, and a slow or large upload must count as in flight
	// or an automatic swap could retire this process mid-read. The model
	// names are refined once the body is decoded (same id, updated entry).
	// `started` (the metrics clock: ms, ttft) stays AFTER the body read, so
	// it keeps measuring processing time, not upload time.
	requestID := fmt.Sprintf("%d-%d", time.Now().UnixNano(), a.seq.Add(1))
	a.usage.start(requestID, "", "")
	defer a.usage.end(requestID)
	if strings.HasSuffix(r.URL.Path, "/count_tokens") {
		a.handleCountTokens(w, r)
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 256<<20))
	if err != nil {
		http.Error(w, "request body too large", http.StatusRequestEntityTooLarge)
		return
	}
	started := time.Now()
	data, err := decodeObject(body)
	if err != nil {
		a.writeJSON(w, http.StatusBadRequest, map[string]any{
			"error": map[string]any{"message": "invalid JSON body", "type": "invalid_request_error"},
		}, nil)
		return
	}

	requested := asString(data["model"])
	served := requested
	a.usage.start(requestID, served, requested) // refine the registered entry

	// Web-search shim: decide before the rewrites (the strip would remove the
	// hosted tool the shim needs). The canary piggybacks here — the first real
	// request carrying a hosted search tool for a verdict-less model is held
	// for one extra round trip while the forced-choice probe classifies the
	// upstream. The canary is built fresh, so it bypasses the proxy's own
	// strip/rewrite and measures the gateway, not our rewrite; it is not
	// written to the usage log.
	plan := a.engageShim(r, r.URL.Path, data)

	// Safeguards answering (safeguards.go, dotfiles#669): Claude Code in
	// auto mode pairs dangerous-tool-use-2026-09-03 with a `safeguards`
	// field on every Messages request; with a classifier model configured,
	// the proxy answers it server-side instead of letting the request go
	// unanswered (which flips the session to the temporary client
	// classifier). The field is stripped from EVERY forwarded body,
	// shim turns included (GHAS review, dotfiles#670): the shim loop owns
	// its turn end-to-end and cannot host the injection — those turns go
	// unanswered in safeguards terms — but the raw field, including
	// classifier_context, must never reach an upstream whose tolerance for
	// it is unverified (the beta header is proven tolerated by the live
	// pilot; the body field is not). On a degraded-to-strip plan the turn
	// returns to the normal path and sgctx answers as usual.
	var sgctx map[string]any
	var sgStripped bool
	if a.cfg.SafeguardsClassifierModel != "" && isAnthropicPath(r.URL.Path) {
		sgctx, sgStripped = extractSafeguards(data)
	}

	fallback, reqErr, changed := rewriteRequestMode(a.cfg, r.URL.Path, data, plan)
	if plan != nil {
		changed = true // the rewrite (or passthrough) always differs from verbatim
	}
	if sgStripped {
		changed = true // the strip above removed the safeguards field, whatever its shape:
		// extractSafeguards also returns present=true for degenerate fields
		// (empty list, unknown type, malformed entry) with a nil ctx — the raw
		// field must not forward verbatim just because nothing else rewrote
		// the body (hosted-only-review + CodeRabbit, dotfiles#670).
	}
	if reqErr != nil {
		a.writeRequestError(w, r.URL.Path, reqErr)
		a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, reqErr.Status, 0, reqErr.Message, false, 0, "", false, 0, false, "", true, "", 0))
		return
	}
	model := asString(data["model"])
	if fallback != "" && a.quotaActive(model) {
		fallback = ""
	}

	// Pin a detected auto-mode classifier call to a fast small model
	// (HOSTED_ONLY_CLASSIFIER_ROUTE_MODEL). The classifier is the one workload
	// where latency dominates quality: tool-free, a few hundred input tokens,
	// ~10 output tokens (2026-11 usage log: 3012 of 10692 events), which is
	// exactly what a block-diffusion "System-1" model serves best. The rewrite
	// happens before route resolution and only when the target is servable
	// here, so a typo'd or not-yet-deployed id cannot break auto mode: the
	// request stays on the model the client picked. Codex's reviewer is wired
	// by config instead (auto_review_model_override), so it needs no rewrite.
	if target := a.cfg.ClassifierRouteModel; target != "" {
		// An alias target (claude-sonnet-5-5) is served by GLM: rewriteRequest
		// already expanded the client's aliases, so the literal alias must not
		// reach the upstream either. Normalize before comparing and applying.
		if _, ok := a.cfg.Aliases[target]; ok {
			target = a.cfg.GLM
		}
		// Image-bearing requests keep the vision-capable model the picker
		// chose: classifier calls are text-only, and a text-only target would
		// answer a validation error the failover cannot rescue (the image
		// opt-out suppresses it).
		if model != target && classifierMarkerInSystem(data) &&
			!hasImage(data["messages"]) && !hasImage(data["input"]) &&
			a.classifierServable(target, r.URL.Path) {
			prev := model
			data["model"] = target
			changed = true
			model = target
			// A non-rits primary leaves rewriteRequest before the thinking-off
			// injection (the early return); a rits/ target needs the switch.
			if _, hasMessages := data["messages"]; hasMessages && data["input"] == nil && data["thinking"] == nil {
				data["thinking"] = map[string]any{"type": "disabled"}
				changed = true
			}
			// The fallback was picked for the PREVIOUS primary. After the
			// rewrite it is wrong in general — with a third model deployed it
			// names neither the target (whose failure would be retried on
			// itself) nor the previous primary — and the pair picker leaves no
			// fallback at all for a model outside GLM/DeepSeek, which would
			// send a retryable fast-model failure to the client even though
			// the previous primary was healthy. Clear it and install the
			// previous primary — the model this very request was about to run
			// on — under the same opt-outs the pair picker honors: an explicit
			// request-level `fallbacks` field, failover disabled, or an active
			// monthly quota on either side (retrying a quota'd model is the
			// same 429 plus latency). The image opt-out is moot: image requests
			// are not rewritten.
			fallback = ""
			if _, set := data["fallbacks"]; !set && a.cfg.FallbackOn &&
				!a.quotaActive(prev) && !a.quotaActive(model) {
				fallback = prev
			}
			// The output clamp ran for the PREVIOUS model, and the picker
			// skips models outside the hosted pair entirely; a target inside
			// the pair has its own window and must be clamped against it.
			if e, clamped := clampOutput(a.cfg, data); e != nil {
				a.writeRequestError(w, r.URL.Path, e)
				a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, e.Status, 0, e.Message, false, 0, "", false, 0, false, "", true, "", 0))
				return
			} else if clamped {
				changed = true
			}
		}
	}

	// EnMaaS flavor: the launcher's generated config.json decides the
	// deployment (dialect, api_base, #responses siblings). The hosted-only
	// flavors have no route table and are restricted to the two hosted models,
	// which is the cost guard.
	upstreamBase := a.cfg.BaseURL
	var tr translator // set when a Messages client is bridged to a chat/Responses deployment
	upstreamPath := r.URL.Path
	upstreamModel := model
	if a.cfg.Routes != nil {
		if strings.HasPrefix(model, "rits/") && flattenAdditionalTools(data) {
			changed = true
		}
		if !a.cfg.Routes.known(model, r.URL.Path) {
			a.rejectModel(w, r, data, requested, started, model)
			return
		}
		entry, upstream, path := a.cfg.Routes.resolve(model, r.URL.Path)
		if msg := dialectMismatch(r.URL.Path, entry.Dialect, model); msg != "" {
			if !translatable(r.URL.Path, entry.Dialect) {
				a.rejectDialect(w, r, data, requested, started, model, msg)
				return
			}
			// Claude Code speaks Messages; this deployment speaks chat or
			// Responses. Bridge it (translate.go) instead of the 400 the proxy
			// used to answer, which is what kept EnMaaS on LiteLLM.
			tr = newTranslator(entry.Dialect)
			if entry.Dialect == "openai" {
				if _, learned := a.responsesOnly.Load(upstream); learned {
					tr = newTranslator("responses")
				}
			}
		}
		if upstream != model {
			data["model"] = upstream
			changed = true
		}
		if entry.Base != "" {
			upstreamBase = entry.Base
		}
		upstreamPath = path
		upstreamModel = upstream
	} else if !a.cfg.allowedModel(model) {
		a.rejectModel(w, r, data, requested, started, model)
		return
	}
	// Vertex flavor: the partner endpoint's body constraints (no "model"
	// field, the Haiku effort gate) -- applied before outBody is marshaled.
	if a.cfg.Vertex && sanitizeVertexBody(data, upstreamModel) {
		changed = true
	}
	served = upstreamModel

	// The shim loop runs on the client's own dialect; a bridged deployment
	// (translator) cannot host it. Degrade to today's strip + note.
	if plan != nil && plan.Mode == "shim" && tr != nil {
		degradeShimToStrip(a.cfg, r.URL.Path, data)
		plan = nil
		changed = true
	}
	// Failover mid-loop is not supported: the verdict and the buffered rounds
	// belong to the primary model. The shim holds the turn.
	if plan != nil && plan.Mode == "shim" {
		fallback = ""
	}

	// Forward the original bytes when nothing changed: the enmaas path is
	// mostly pass-through, and re-marshaling a 1M-token prompt is pure CPU.
	outBody := body
	if changed {
		outBody = marshal(data)
	}
	if tr != nil {
		tpath, tbody, terr := tr.Request(data)
		if terr != nil {
			a.rejectDialect(w, r, data, requested, started, model, "cannot translate this Messages request for "+model+": "+terr.Error())
			return
		}
		upstreamPath = tpath
		outBody = marshal(tbody)
	}

	stream := asBool(data["stream"]) || strings.Contains(r.Header.Get("Accept"), "text/event-stream")

	// Vertex flavor: the model id is part of the upstream path and streaming
	// uses the :streamRawPredict sibling, so the deployment dialect's static
	// path (built for a gateway that ignores it) is replaced here, once the
	// stream flag is known. Tool search additionally needs the tool-search
	// beta header -- the client does not send it itself, LiteLLM's partner
	// route added it the same way.
	if a.cfg.Vertex {
		upstreamPath = vertexPath(upstreamModel, stream)
		if hasToolSearchTool(data) {
			addBetaHeader(r, "tool-search-tool-2025-10-19")
		}
	}

	// Shim path: buffered rounds against the upstream, executed searches
	// against Parallel, terminal round returned to the client (SSE-synthesized
	// when it asked to stream, with the native search trail prepended).
	if plan != nil && plan.Mode == "shim" && tr == nil {
		a.serveShim(w, r, plan, data, outBody, upstreamBase, upstreamPath, stream, requested, served, started)
		return
	}

	// mlx flavor: a cold model must not block this call for the whole load.
	// The gate 429s with retry-after until the weights are resident (warm.go);
	// it only ever fires for a real API request, never for a provider probe.
	if !a.warmReady(w, r, data, upstreamBase, served, requested, started) {
		return
	}

	resp, transportErr := a.upstream(r, outBody, upstreamBase, upstreamPath, stream)
	// Vertex: an ADC access token can die between requests; drop the cached
	// one and retry once with a fresh token instead of failing the turn.
	if transportErr == nil && a.cfg.Vertex && resp.StatusCode == http.StatusUnauthorized {
		resp.Body.Close()
		a.vertexInvalidate()
		resp, transportErr = a.upstream(r, outBody, upstreamBase, upstreamPath, stream)
	}
	usedFallback := false
	fallbackReason := ""
	if a.shouldAttemptFailover(r, fallback, resp, transportErr) {
		// The primary answer is about to be thrown away: read its (bounded)
		// error body once so the reason can tell a monthly quota from plain
		// throttling, and put it back in case fallback preparation fails and
		// the client still gets this answer.
		var primaryText string
		if resp != nil && resp.Body != nil {
			// Cap what is stored for classification, but keep the unread
			// remainder streamable: re-attaching only the read prefix would cut
			// a larger body short if fallback preparation fails and the client
			// still gets the original answer.
			body, _ := io.ReadAll(io.LimitReader(resp.Body, 64<<10))
			primaryText = string(body)
			resp.Body = readCloser{io.MultiReader(bytes.NewReader(body), resp.Body), resp.Body}
		}
		fallbackReason = failoverReason(resp, primaryText, transportErr)
		// Prepare the fallback request BEFORE giving up the primary answer: a
		// Messages body must never reach a chat/Responses deployment untranslated
		// (the original failure is returned instead when translation fails).
		clone := cloneObject(data)
		clone["model"] = fallback
		fbBase, fbPath, fbModel := upstreamBase, upstreamPath, fallback
		var fbTr translator
		if a.cfg.Routes != nil {
			entry, upstream, path := a.cfg.Routes.resolve(fallback, r.URL.Path)
			if upstream != fallback {
				clone["model"] = upstream
			}
			fbModel = upstream
			if entry.Base != "" {
				fbBase = entry.Base
			}
			fbPath = path
			if translatable(r.URL.Path, entry.Dialect) {
				fbTr = newTranslator(entry.Dialect)
				// a chat-dialect fallback may have been learned Responses-only
				// (the gateway answers chat with "use /v1/responses")
				if entry.Dialect == "openai" {
					if _, learned := a.responsesOnly.Load(upstream); learned {
						fbTr = newTranslator("responses")
					}
				}
			}
		}
		fbBody := marshal(clone)
		fbReady := true
		if fbTr != nil {
			if p2, b2, terr := fbTr.Request(clone); terr == nil {
				fbPath, fbBody = p2, marshal(b2)
			} else {
				fbReady = false
			}
		}
		if fbReady {
			if resp != nil {
				_, _ = io.Copy(io.Discard, resp.Body)
				resp.Body.Close()
			}
			tr = fbTr // the answer to translate back is the fallback's, not the primary's
			resp, transportErr = a.upstream(r, fbBody, fbBase, fbPath, stream)
			usedFallback = true
			served = fbModel
		}
	}
	// A chat deployment that refuses the request because the model only takes
	// it on /v1/responses (function tools on gpt-6-*): retry ONCE through the
	// Responses translator and remember the model. Only the primary deployment
	// (a fallback already changed base/model).
	if _, isChat := tr.(*chatTranslator); isChat && !usedFallback && transportErr == nil && resp != nil && resp.StatusCode == http.StatusBadRequest {
		errBody, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		resp.Body = io.NopCloser(bytes.NewReader(errBody))
		if bytes.Contains(bytes.ToLower(errBody), []byte("/v1/responses")) {
			rtr := newResponsesTranslator()
			if p2, b2, terr := rtr.Request(data); terr == nil {
				if r2, e2 := a.upstream(r, marshal(b2), upstreamBase, p2, stream); e2 == nil {
					if r2.StatusCode < http.StatusBadRequest {
						a.responsesOnly.Store(upstreamModel, true)
						resp, tr = r2, rtr
					} else {
						// the Responses route failed too: keep the ORIGINAL chat
						// answer for the client and do not learn the model
						_, _ = io.Copy(io.Discard, r2.Body)
						r2.Body.Close()
					}
				}
			}
		}
	}
	if transportErr != nil {
		if clientCanceled(transportErr, r.Context()) {
			// The client went away while the upstream request was still in
			// flight (no headers yet). Nothing to answer, but the 499 event
			// keeps the disconnect visible: this was the one cancel path
			// that logged nothing, leaving a hung header-less upstream
			// invisible in llm-usage. clientCanceled gates on the caller's
			// context being dead (and excludes idle stalls), so a shutdown
			// Close() cancel with the client still connected does not read
			// as a disconnect (dotfiles#672 review).
			a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, 499, 0,
				"client disconnected: "+transportErr.Error(), false, 0, "", false, 0, usedFallback, fallbackReason, stream, "", 0))
			return
		}
		if a.cfg.OutageRewrite {
			now := time.Now()
			info := limitInfo{
				Reset:  now.Add(time.Duration(a.outageWait(served, now)) * time.Second),
				Kind:   "outage",
				Source: "estimate:outage",
			}
			status, out, extra := renderLimit(a.cfg, r.URL.Path, served, info, http.StatusBadGateway, now)
			for k, v := range extra {
				w.Header().Set(k, v)
			}
			a.writeJSON(w, status, nil, out)
			retryAfter := maxInt(1, int(math.Ceil(info.Reset.Sub(now).Seconds())))
			a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, status, http.StatusBadGateway, transportErr.Error(), true, info.Reset.Unix(), info.Source, false, retryAfter, usedFallback, fallbackReason, stream, "", 0))
			return
		}
		status := http.StatusBadGateway
		msg := fmt.Sprintf("upstream request failed: %v", transportErr)
		a.writeDialectError(w, r.URL.Path, status, msg, "")
		a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, status, 0, msg, false, 0, "", false, 0, usedFallback, fallbackReason, stream, "", 0))
		return
	}
	defer resp.Body.Close()

	headers := normalizeHeaders(resp.Header)
	if resp.StatusCode >= 400 {
		errBody, errRead := io.ReadAll(resp.Body)
		if errRead != nil && clientCanceled(errRead, r.Context()) {
			// The caller left mid-error-body (failover was already skipped by
			// the dead-context gate): a 499, not an outage record for a
			// response nobody read (CodeRabbit review, dotfiles#672).
			a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, 499, 0,
				"client disconnected: "+errRead.Error(), false, 0, "", false, 0, usedFallback, fallbackReason, stream, "", 0))
			return
		}
		text := string(errBody)
		limit := isLimitError(resp.StatusCode, headers, text)
		outage := a.cfg.OutageRewrite && isOutageError(resp.StatusCode, text)
		// Either knob is enough: LIMIT_REWRITE=0 must not silence the outage
		// rewrite (502/504/connect failures would reach the client unwritten).
		if (a.cfg.LimitRewrite && limit) || outage {
			now := time.Now()
			var info limitInfo
			var outageStatus int
			if outage {
				outageStatus = resp.StatusCode
				info = limitInfo{
					Reset:   now.Add(time.Duration(a.outageWait(served, now)) * time.Second),
					Kind:    "outage",
					Source:  "estimate:outage",
					Monthly: false,
				}
			} else {
				info = analyzeLimit(a.cfg, resp.StatusCode, headers, text, now)
				if info.Monthly {
					// QuotaReset (uncapped) so quotaActive spans the real
					// window and the fallback suppression does not lapse
					// every cap interval.
					a.noteQuota(model, info.QuotaReset)
				}
			}
			status, out, extra := renderLimit(a.cfg, r.URL.Path, served, info, outageStatus, now)
			for k, v := range extra {
				w.Header().Set(k, v)
			}
			a.writeJSON(w, status, nil, out)
			retryAfter := int(math.Ceil(info.Reset.Sub(now).Seconds()))
			if retryAfter < 1 {
				retryAfter = 1
			}
			// reset_at records the TRUE window end (QuotaReset) so llm-usage's
			// quota span shows the real lift time, not the capped re-probe
			// bound; retry_after below stays the capped announced value.
			a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, status, resp.StatusCode, text, true, info.trueReset().Unix(), info.Source, info.Monthly, retryAfter, usedFallback, fallbackReason, stream, "", 0))
			return
		}
		if tr != nil {
			errBody = tr.Error(resp.StatusCode, errBody)
			headers["content-type"] = "application/json"
		}
		a.writeRaw(w, resp.StatusCode, headers, errBody)
		a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, resp.StatusCode, resp.StatusCode, text, false, 0, "", false, 0, usedFallback, fallbackReason, stream, "", 0))
		return
	}

	if stream {
		if tr != nil {
			a.streamTranslated(w, resp, tr, r.URL.Path, data, sgctx, r.Context(), requested, served, started, usedFallback, fallbackReason, r.Header.Get("User-Agent"))
			return
		}
		if sgctx != nil {
			a.streamSafeguarded(w, r, resp, r.URL.Path, data, sgctx, requested, served, started, usedFallback, fallbackReason, r.Header.Get("User-Agent"))
			return
		}
		a.streamResponse(w, resp, r.URL.Path, data, requested, served, started, usedFallback, fallbackReason, r.Header.Get("User-Agent"), r.Context())
		return
	}

	respBody, readErr := io.ReadAll(resp.Body)
	if readErr != nil && clientCanceled(readErr, r.Context()) {
		// The caller disconnected mid-body (a read timeout, a stopped task):
		// not an upstream stall, so no outage bump and no rewrite — the same
		// classification the stream paths apply. The 499 event still lands in
		// the usage log so a hung upstream behind fast-timeout clients stays
		// visible (dotfiles#672 review).
		a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, 499, 0,
			"client disconnected: "+readErr.Error(), false, 0, "", false, 0, usedFallback, fallbackReason, false, "", 0))
		return
	}
	if readErr != nil {
		// The body stalled or was cut before anything reached the client (this
		// path buffers): answer the retryable rewrite so the client retries
		// later instead of seeing a corrupt/partial answer. The outage streak
		// supplies the wait.
		now := time.Now()
		wait := a.outages.wait(served, now)
		if a.cfg.OutageRewrite {
			info := limitInfo{
				Reset:  now.Add(time.Duration(wait) * time.Second),
				Kind:   "outage",
				Source: "estimate:stall",
			}
			status, out, extra := renderLimit(a.cfg, r.URL.Path, served, info, http.StatusBadGateway, now)
			for k, v := range extra {
				w.Header().Set(k, v)
			}
			a.writeJSON(w, status, nil, out)
			a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, status, resp.StatusCode,
				"upstream body stalled (retry after "+strconv.Itoa(wait)+"s): "+readErr.Error(), true,
				info.Reset.Unix(), info.Source, false, wait, usedFallback, fallbackReason, false, "", 0))
			return
		}
		msg := "upstream body stalled: " + readErr.Error()
		a.writeDialectError(w, r.URL.Path, http.StatusBadGateway, msg, "")
		a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, http.StatusBadGateway, resp.StatusCode, msg, false, 0, "", false, 0, usedFallback, fallbackReason, false, "", 0))
		return
	}
	responseModel := ""
	if obj, err := decodeObject(respBody); err == nil {
		responseModel = asString(obj["model"])
	}
	if tr != nil && readErr == nil {
		translated, terr := tr.Response(respBody, requested)
		if terr != nil {
			msg := "cannot translate the upstream answer: " + terr.Error()
			a.writeDialectError(w, r.URL.Path, http.StatusBadGateway, msg, "")
			a.usage.write(a.event(r, data, requested, served, started, usageInfo{}, false, http.StatusBadGateway, resp.StatusCode, msg, false, 0, "", false, 0, usedFallback, fallbackReason, false, responseModel, 0))
			return
		}
		respBody = translated
		headers["content-type"] = "application/json"
	}
	if sgctx != nil && resp.StatusCode < 400 {
		respBody = a.sgInjectNonStream(r.Context(), respBody, data, sgctx)
	}
	info := usageFromJSON(respBody)
	if resp.StatusCode < 400 && readErr == nil {
		a.outages.success(served)
	}
	a.writeRaw(w, resp.StatusCode, headers, respBody)
	a.usage.write(a.event(r, data, requested, served, started, info, true, http.StatusOK, 0, "", false, 0, "", false, 0, usedFallback, fallbackReason, false, responseModel, 0))
}

func (a *app) authorized(r *http.Request) bool {
	token := a.cfg.Token
	check := func(got string) bool {
		return subtle.ConstantTimeCompare([]byte(got), []byte(token)) == 1
	}
	if auth := r.Header.Get("Authorization"); strings.HasPrefix(auth, "Bearer ") {
		if check(strings.TrimPrefix(auth, "Bearer ")) {
			return true
		}
	}
	return check(r.Header.Get("x-api-key"))
}

func (a *app) writeAuthError(w http.ResponseWriter, path string) {
	if strings.Contains(path, "/v1/messages") {
		a.writeJSON(w, http.StatusUnauthorized, map[string]any{
			"type":  "error",
			"error": map[string]any{"type": "authentication_error", "message": "invalid x-api-key"},
		}, nil)
		return
	}
	a.writeJSON(w, http.StatusUnauthorized, map[string]any{
		"error": map[string]any{"message": "invalid proxy token", "type": "authentication_error"},
	}, nil)
}

func (a *app) writeModels(w http.ResponseWriter) {
	var ids []string
	if a.cfg.Routes != nil {
		ids = append(ids, a.cfg.Routes.modelNames()...)
	} else {
		ids = append(ids, a.cfg.GLM, a.cfg.DeepSeek)
		for alias := range a.cfg.Aliases {
			ids = append(ids, alias)
		}
	}
	data := make([]any, 0, len(ids))
	for _, id := range ids {
		data = append(data, map[string]any{"id": id, "object": "model", "owned_by": "enmaas"})
	}
	a.writeJSON(w, http.StatusOK, map[string]any{"object": "list", "data": data}, nil)
}

func (a *app) handleCountTokens(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(http.MaxBytesReader(w, r.Body, 256<<20))
	data, err := decodeObject(body)
	if err != nil {
		a.writeJSON(w, http.StatusBadRequest, map[string]any{
			"type":  "error",
			"error": map[string]any{"type": "invalid_request_error", "message": "invalid JSON body"},
		}, nil)
		return
	}
	estimate := int(math.Ceil(float64(contentSize(data)) / a.cfg.BytesPerToken))
	a.writeJSON(w, http.StatusOK, map[string]any{"input_tokens": estimate}, nil)
}

// upstream sends the (already rewritten) body to the deployment the route table
// chose, using the dialect that deployment speaks.
func (a *app) upstream(r *http.Request, body []byte, base, path string, stream bool) (*http.Response, error) {
	req, err := http.NewRequestWithContext(r.Context(), http.MethodPost, joinURL(base, path), bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	if accept := r.Header.Get("Accept"); accept != "" {
		req.Header.Set("Accept", accept)
	} else if stream {
		req.Header.Set("Accept", "text/event-stream")
	}
	if a.cfg.Vertex {
		// Partner-model endpoint: ADC bearer + the Vertex version header;
		// anthropic-beta (prompt caching etc.) is forwarded like the raw
		// Anthropic path does.
		tok, terr := a.vertexToken(r.Context())
		if terr != nil {
			return nil, terr
		}
		req.Header.Set("Authorization", "Bearer "+tok)
		req.Header.Set("anthropic-version", "vertex-2023-10-16")
		if beta := r.Header.Get("anthropic-beta"); beta != "" {
			req.Header.Set("anthropic-beta", beta)
		}
	} else if isAnthropicPath(path) {
		req.Header.Set("x-api-key", a.cfg.APIKey)
		version := r.Header.Get("anthropic-version")
		if version == "" {
			version = "2023-06-01"
		}
		req.Header.Set("anthropic-version", version)
		if beta := r.Header.Get("anthropic-beta"); beta != "" {
			req.Header.Set("anthropic-beta", beta)
		}
	} else {
		req.Header.Set("Authorization", "Bearer "+a.cfg.APIKey)
	}
	ctx, cancel := context.WithCancel(r.Context())
	req = req.WithContext(ctx)
	resp, err := a.client.Do(req)
	if err != nil {
		cancel()
		return nil, err
	}
	resp.Body = newIdleBody(resp.Body, a.cfg.StreamIdleTimeout, cancel)
	return resp, nil
}

func isAnthropicPath(path string) bool {
	return strings.Contains(path, "/v1/messages")
}

// joinURL appends an API path to a deployment base. EnMaaS openai deployments
// carry "/v1" in api_base while the path starts with "/v1/", so that prefix is
// dropped rather than doubled.
func joinURL(base, path string) string {
	base = strings.TrimRight(base, "/")
	if strings.HasSuffix(base, "/v1") && strings.HasPrefix(path, "/v1/") {
		path = strings.TrimPrefix(path, "/v1")
	}
	return base + path
}

// readCloser joins a re-read prefix with the unread rest of a response body:
// the failover classifier peeks at the primary answer without consuming it.
type readCloser struct {
	io.Reader
	io.Closer
}

// shouldAttemptFailover is the failover gate. A client that already went
// away must not burn a fallback attempt: the fallback upstream request rides
// the same dead context and fails identically (dotfiles#672 review —
// freefall's non-stream calls abort on their own read timeouts).
func (a *app) shouldAttemptFailover(r *http.Request, fallback string, resp *http.Response, transportErr error) bool {
	return r.Context().Err() == nil && fallback != "" &&
		a.shouldFailover(resp, transportErr) && a.fallbackServable(fallback, r.URL.Path)
}

func (a *app) shouldFailover(resp *http.Response, err error) bool {
	if err != nil {
		return true
	}
	switch resp.StatusCode {
	case 408, 429, 500, 502, 503, 504, 524, 529:
		return true
	}
	return false
}

// failoverReason classifies the primary attempt's failure for the usage log:
// llm-usage surfaces it as the redirect's reason (rate-limit, outage-500, …)
// in the floating window. The body is not read here — it belongs to the
// answer being discarded, and the status alone names the class.
func failoverReason(resp *http.Response, text string, err error) string {
	if err != nil {
		return "outage-transport"
	}
	status := resp.StatusCode
	if status == 429 || status == 402 || isLimitError(status, normalizeHeaders(resp.Header), text) {
		// A 429 carrying monthly-budget wording is a quota, not throttling:
		// the floating window shows the two differently.
		if bodyKind(errorObject(errorBodyObject(text))) == "quota" || quotaMessage.MatchString(text) {
			return "quota"
		}
		return "rate-limit"
	}
	return fmt.Sprintf("outage-%d", status)
}

func (a *app) outageWait(model string, now time.Time) int {
	return a.outages.wait(model, now)
}

// classifierMarkerInSystem reports whether the request's SYSTEM field carries
// the auto-mode classifier marker. The usage log labels by the wider headText
// (system + first messages), but a routing decision must not key on user
// message content: pasted text there must not be able to opt a request into the
// classifier model. The real classifier puts the marker in its system prompt.
func classifierMarkerInSystem(data map[string]any) bool {
	system, ok := data["system"]
	if !ok || system == nil {
		return false
	}
	text, isString := system.(string)
	if !isString {
		text = string(marshal(system))
	}
	return strings.Contains(text, classifierMarker)
}

// classifierServable reports whether the classifier-route target can answer
// THIS client on THIS endpoint. Resolving it must land on its own deployment —
// not the wildcard route every EnMaaS table carries, which would let a typo'd
// or undeployed id through — and on a dialect the endpoint can serve without
// translation (a Responses-only target must not capture a chat classifier,
// nor a #responses sibling a chat request).
func (a *app) classifierServable(model, path string) bool {
	if a.cfg.Routes != nil {
		// known() is the same gate every request passes; a target the table
		// would reject must not be rewritten onto (a bare non-suffixed entry
		// in a suffixed table is not served on chat, so the request keeps the
		// model the client picked rather than being rewritten into a 400).
		if !a.cfg.Routes.known(model, path) {
			return false
		}
		entry, _, _ := a.cfg.Routes.resolve(model, path)
		if entry.Name == "*" {
			return false
		}
		// A #responses-only target is known() on chat but resolve() will not
		// pick the sibling there; with no bare entry it synthesizes an
		// unregistered chat route (Name = the id, no entry behind it).
		if _, ok := a.cfg.Routes.entries[entry.Name]; !ok {
			return false
		}
		// A Messages client can be bridged to a chat/Responses deployment
		// (that is the EnMaaS translation); anything else must match exactly.
		return dialectMismatch(path, entry.Dialect, model) == "" || translatable(path, entry.Dialect)
	}
	return a.cfg.allowedModel(model)
}

// fallbackServable reports whether the fallback model can answer THIS client
// on THIS endpoint: it must be a known route and speak a dialect the proxy can
// forward without translating. The generated hosted-only routes always do (both
// models are Anthropic-dialect natively), but an explicit dialect override
// (CLAUDE_ENMAAS_MODEL_DIALECTS) can give the two models different dialects;
// forwarding then would send a Messages body to a chat endpoint on a failure
// path. Not servable means no fallback: the original failure is returned.
func (a *app) fallbackServable(fallback, path string) bool {
	if a.cfg.Routes == nil {
		// The hosted-only flavors' cost guard: only the hosted models and
		// their aliases may be reached with the gateway credentials. The pair
		// picker only ever produces those, but the classifier rewrite's
		// previous primary is whatever the client asked for — a disallowed
		// model must not become reachable through the failover.
		return a.cfg.allowedModel(fallback)
	}
	if !a.cfg.Routes.known(fallback, path) {
		return false
	}
	entry, _, _ := a.cfg.Routes.resolve(fallback, path)
	return dialectMismatch(path, entry.Dialect, fallback) == "" || translatable(path, entry.Dialect)
}

// dialectMismatch is non-empty when the client speaks a different protocol
// family than the deployment, which this proxy cannot bridge: it forwards
// bodies, it does not translate them. LiteLLM converts Messages <-> Chat <->
// Responses (tools and streaming included); forwarding a Messages body to a
// chat endpoint, or handing a chat answer back to a Messages client, produces
// an answer the client cannot parse. Fail with an actionable 400 instead.
func dialectMismatch(clientPath, deployment, model string) string {
	messages := strings.Contains(clientPath, "/v1/messages")
	chat := strings.Contains(clientPath, "/v1/chat/completions")
	switch {
	case !messages && !strings.Contains(clientPath, "/v1/responses") && strings.HasSuffix(model, "#responses"):
		// An explicitly requested "<id>#responses" sibling is the openai-dialect
		// deployment of a Responses-only model; it only answers /v1/responses.
		return fmt.Sprintf("model %s is the Responses-only deployment and only answers /v1/responses; send the request there", model)
	case chat && deployment == "responses":
		return fmt.Sprintf("model %s is served over the Responses dialect and this proxy does not translate chat requests to it; "+
			"set CLAUDE_ENMAAS_PROXY_IMPL=litellm (or LLM_PROXY_IMPL=litellm) to use the LiteLLM proxy, which does", model)
	case messages && deployment != "anthropic":
		return fmt.Sprintf("model %s is served over the %s dialect and this proxy does not translate Messages requests to it; "+
			"set CLAUDE_ENMAAS_PROXY_IMPL=litellm (or LLM_PROXY_IMPL=litellm) to use the LiteLLM proxy, which does", model, deployment)
	case !messages && deployment == "anthropic":
		return fmt.Sprintf("model %s is served over the Anthropic dialect and this proxy does not translate chat/Responses requests to it; "+
			"set CLAUDE_ENMAAS_PROXY_IMPL=litellm (or LLM_PROXY_IMPL=litellm) to use the LiteLLM proxy, which does", model)
	}
	return ""
}

func (a *app) rejectDialect(w http.ResponseWriter, r *http.Request, data map[string]any, requested string, started time.Time, model, message string) {
	e := &requestError{Status: http.StatusBadRequest, Code: "invalid_request_error", Message: message}
	a.writeRequestError(w, r.URL.Path, e)
	a.usage.write(a.event(r, data, requested, model, started, usageInfo{}, false, e.Status, 0, e.Message, false, 0, "", false, 0, false, "", true, "", 0))
}

func (a *app) rejectModel(w http.ResponseWriter, r *http.Request, data map[string]any, requested string, started time.Time, model string) {
	e := &requestError{
		Status:  http.StatusBadRequest,
		Code:    "invalid_request_error",
		Message: "Invalid model name passed in model=" + model,
	}
	a.writeRequestError(w, r.URL.Path, e)
	a.usage.write(a.event(r, data, requested, model, started, usageInfo{}, false, e.Status, 0, e.Message, false, 0, "", false, 0, false, "", true, "", 0))
}

// clientCanceled reports whether an upstream stream read ended because the
// CLIENT went away. The upstream request rides the caller's context
// (NewRequestWithContext), so its read ends with context.Canceled exactly when
// the caller disconnected — a step-runner closing the stream once it parsed
// the action it needed, or Claude Code aborting a turn. That is not an
// upstream failure: it must be classified as 499 (same convention as the
// writeErr branch) and must never feed the outage tracker, or every early
// close poisons the streak and the escalating retry-after answers stall the
// very client that caused them (freefall brain runs, dotfiles#672).
func clientCanceled(readErr error, ctx context.Context) bool {
	if readErr == nil || ctx == nil || ctx.Err() == nil || !errors.Is(readErr, context.Canceled) {
		return false
	}
	// The watchdog's stall also surfaces as context.Canceled (it cancels its
	// own request); it stays a stall even when the caller has left in the
	// meantime — the outage signal must survive (CodeRabbit review, dotfiles#672).
	var stall *idleStallError
	return !errors.As(readErr, &stall)
}

// streamSafeguarded is streamResponse with the safeguards protocol answered
// (safeguards.go): the native SSE stream is split into complete frames that
// are written through untouched, except the terminal message_delta (the one
// carrying a stop_reason) and everything after it, which are held while the
// classifier runs; the held delta gains safeguard_results and the tail then
// flushes in order. The full in-order event sequence still reaches the
// client — Claude Code treats a body that ends before message_delta as a
// dropped connection and re-issues (dotfiles#669, dotfiles#670).
func (a *app) streamSafeguarded(w http.ResponseWriter, r *http.Request, resp *http.Response, path string, data map[string]any, sgctx map[string]any, requested, served string, started time.Time, usedFallback bool, fallbackReason string, userAgent string) {
	contentType := resp.Header.Get("Content-Type")
	if contentType == "" {
		contentType = "text/event-stream"
	}
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(resp.StatusCode)
	flusher, _ := w.(http.Flusher)

	parser := &sseUsage{}
	state := newSGStreamState()
	buf := make([]byte, 32*1024)
	pending := []byte{}
	// A pathological upstream that never sends a frame delimiter would grow
	// `pending` unbounded (and sgFrameEnd rescans it every read). Cap it: a
	// frame larger than this is not a message_delta we could patch anyway —
	// answer through the stream-error path (CodeRabbit, dotfiles#670).
	const sgMaxPending = 16 << 20
	var tail [][]byte // held frames, first = terminal message_delta
	holding := false
	var firstChunk int
	var readErr, writeErr error
	write := func(frame []byte) bool {
		if firstChunk == 0 {
			firstChunk = int(time.Since(started).Milliseconds())
		}
		if _, err := w.Write(frame); err != nil {
			writeErr = err
			return false
		}
		if flusher != nil {
			flusher.Flush()
		}
		return true
	}
pump:
	for {
		n, err := resp.Body.Read(buf)
		if n > 0 {
			pending = append(pending, buf[:n]...)
			if len(pending) > sgMaxPending && sgFrameEnd(pending) < 0 {
				readErr = errors.New("upstream SSE frame exceeded 16 MiB with no delimiter")
				break
			}
			for {
				end := sgFrameEnd(pending)
				if end < 0 {
					break
				}
				frame := append([]byte(nil), pending[:end]...)
				pending = append(pending[:0], pending[end:]...)
				parser.feed(frame)
				obj := frameDataObject(frame)
				state.observe(obj)
				if holding {
					// Protocol completion inside the hold: message_stop is the
					// client's complete-reply signal — run classification and
					// release the held tail NOW, not at transport EOF. An
					// upstream that keeps the body open (or pings forever)
					// must not stall an already-finished reply past any idle
					// timeout (CodeRabbit, dotfiles#670).
					if obj != nil && asString(obj["type"]) == "message_stop" {
						tail = append(tail, append([]byte(nil), frame...))
						break pump
					}
					tail = append(tail, append([]byte(nil), frame...))
					continue
				}
				if obj != nil && asString(obj["type"]) == "message_delta" {
					if delta := asMap(obj["delta"]); delta != nil && asString(delta["stop_reason"]) != "" {
						holding = true
						tail = append(tail, append([]byte(nil), frame...))
						continue
					}
				}
				if !write(frame) {
					break pump
				}
			}
		}
		if err != nil {
			if err != io.EOF {
				readErr = err
			}
			break
		}
		if writeErr != nil {
			break
		}
	}
	if writeErr == nil && holding && len(tail) > 0 {
		obj := frameDataObject(tail[0])
		state.markMaxTokens(asString(asMap(obj["delta"])["stop_reason"]))
		patched := tail[0]
		if readErr == nil {
			if results := a.sgJudgeAndMap(r.Context(), data, sgctx, state.collected()); results != nil {
				patched = sgPatchMessageDeltaFrame(tail[0], results)
			}
		}
		// An upstream read error mid-hold means the stream is already
		// broken: flush the held tail verbatim (no invented verdicts) and
		// let the error path below emit its retryable SSE error event.
		if !write(patched) {
			goto done
		}
		for _, frame := range tail[1:] {
			if !write(frame) {
				goto done
			}
		}
	}
	if writeErr == nil && readErr == nil && len(pending) > 0 {
		// Whatever remained un-terminated after a CLEAN EOF and a complete
		// held tail: flushing it verbatim keeps the byte stream honest —
		// dropping it would make Claude Code treat the response as a dropped
		// connection. On a read error the partial frame is DISCARDED
		// instead: it is an incomplete frame (possibly megabytes of
		// delimiter-less garbage ahead of the error event), and the retry
		// channel is the parseable `event: error` the path below emits — a
		// malformed partial smeared in front of it helps nobody
		// (CodeRabbit, dotfiles#670).
		write(pending)
	}
done:
	ok := readErr == nil && writeErr == nil
	status := http.StatusOK
	errText := ""
	resetAt, resetSource, retryAfter := int64(0), "", 0
	if !ok {
		status = http.StatusBadGateway
		if writeErr != nil {
			status = 499
			errText = "client write failed: " + writeErr.Error()
		} else if clientCanceled(readErr, r.Context()) {
			status = 499 // the caller disconnected mid-stream; not an upstream failure
			errText = "client disconnected: " + readErr.Error()
		} else {
			now := time.Now()
			retryAfter = a.outages.wait(served, now)
			resetAt, resetSource = now.Add(time.Duration(retryAfter)*time.Second).Unix(), "estimate:stall"
			errText = fmt.Sprintf("upstream stream interrupted (retry after %ds): %v", retryAfter, readErr)
			if isAnthropicPath(path) {
				payload := marshal(map[string]any{
					"type": "error",
					"error": map[string]any{
						"type":    "rate_limit_error",
						"message": fmt.Sprintf("upstream stream stalled or was cut; retry after %ds", retryAfter),
					},
				})
				if _, werr := fmt.Fprintf(w, "event: error\ndata: %s\n\n", payload); werr == nil {
					if flusher != nil {
						flusher.Flush()
					}
				}
			}
		}
	}
	if ok {
		a.outages.success(served)
	}
	a.usage.write(a.buildEvent(path, data, requested, served, started, parser.info, ok, status, 0, errText, !ok && readErr != nil, resetAt, resetSource, false, retryAfter, usedFallback, fallbackReason, true, parser.model, firstChunk, userAgent))
}

func (a *app) streamResponse(w http.ResponseWriter, resp *http.Response, path string, data map[string]any, requested, served string, started time.Time, usedFallback bool, fallbackReason string, userAgent string, ctx context.Context) {
	contentType := resp.Header.Get("Content-Type")
	if contentType == "" {
		contentType = "text/event-stream"
	}
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(resp.StatusCode)
	flusher, _ := w.(http.Flusher)

	parser := &sseUsage{}
	buf := make([]byte, 32*1024)
	var firstChunk int
	var readErr, writeErr error
	for {
		n, err := resp.Body.Read(buf)
		if n > 0 {
			if firstChunk == 0 {
				firstChunk = int(time.Since(started).Milliseconds())
			}
			parser.feed(buf[:n])
			if _, werr := w.Write(buf[:n]); werr != nil {
				writeErr = werr
				break
			}
			if flusher != nil {
				flusher.Flush()
			}
		}
		if err != nil {
			if err != io.EOF {
				readErr = err
			}
			break
		}
	}
	ok := readErr == nil && writeErr == nil
	status := http.StatusOK
	errText := ""
	resetAt, resetSource, retryAfter := int64(0), "", 0
	if !ok {
		status = http.StatusBadGateway
		if writeErr != nil {
			status = 499 // client closed the stream; same convention as nginx
			errText = "client write failed: " + writeErr.Error()
		} else if clientCanceled(readErr, ctx) {
			status = 499 // the caller disconnected mid-stream; not an upstream failure
			errText = "client disconnected: " + readErr.Error()
		} else {
			// Headers are already out, so the HTTP status cannot change; the
			// SSE error event is the retry channel. A rate_limit_error with the
			// outage wait makes Claude Code retry the turn instead of
			// classifying a mid-stream cut as an unknown API error.
			now := time.Now()
			retryAfter = a.outages.wait(served, now)
			resetAt, resetSource = now.Add(time.Duration(retryAfter)*time.Second).Unix(), "estimate:stall"
			errText = fmt.Sprintf("upstream stream interrupted (retry after %ds): %v", retryAfter, readErr)
			if isAnthropicPath(path) {
				payload := marshal(map[string]any{
					"type": "error",
					"error": map[string]any{
						"type":    "rate_limit_error",
						"message": fmt.Sprintf("upstream stream stalled or was cut; retry after %ds", retryAfter),
					},
				})
				if _, werr := fmt.Fprintf(w, "event: error\ndata: %s\n\n", payload); werr == nil {
					if flusher != nil {
						flusher.Flush()
					}
				}
			}
		}
	}
	if ok {
		a.outages.success(served)
	}
	a.usage.write(a.buildEvent(path, data, requested, served, started, parser.info, ok, status, 0, errText, !ok && readErr != nil, resetAt, resetSource, false, retryAfter, usedFallback, fallbackReason, true, parser.model, firstChunk, userAgent))
}

func (a *app) event(r *http.Request, data map[string]any, requested, served string, started time.Time, info usageInfo, ok bool, status, upstreamStatus int, errText string, rewritten bool, resetAt int64, resetSource string, quota bool, retryAfter int, fallback bool, fallbackReason string, stream bool, responseModel string, ttft int) map[string]any {
	return a.buildEvent(r.URL.Path, data, requested, served, started, info, ok, status, upstreamStatus, errText, rewritten, resetAt, resetSource, quota, retryAfter, fallback, fallbackReason, stream, responseModel, ttft, r.Header.Get("User-Agent"))
}

func (a *app) buildEvent(path string, data map[string]any, requested, served string, started time.Time, info usageInfo, ok bool, status, upstreamStatus int, errText string, rewritten bool, resetAt int64, resetSource string, quota bool, retryAfter int, fallback bool, fallbackReason string, stream bool, responseModel string, ttft int, userAgent string) map[string]any {
	if path == "" {
		path = "/v1/chat/completions"
	}
	callType := "acompletion"
	provider := "openai"
	if isAnthropicPath(path) {
		callType = "anthropic_messages"
		provider = "anthropic"
	} else if strings.Contains(path, "/v1/responses") {
		callType = "aresponses"
	}
	host := ""
	if parsed, err := url.Parse(a.cfg.BaseURL); err == nil {
		host = parsed.Host
	}
	head := headText(data)
	thinking := ""
	if t := asMap(data["thinking"]); t != nil {
		thinking = asString(t["type"])
	}
	tools := 0
	if list, ok := data["tools"].([]any); ok {
		tools = len(list)
	}
	maxTokens := 0
	for _, key := range []string{"max_tokens", "max_output_tokens"} {
		if v, ok := asInt(data[key]); ok {
			maxTokens = v
			break
		}
	}
	var role any
	if strings.Contains(head, classifierMarker) {
		role = "classifier"
	}
	// Claude Code tags every request with the conversation's session id
	// (metadata.user_id, "..._session_<uuid>"). Keeping it on the event lets a
	// reroute burst in the usage log be traced to the thread that caused it:
	// the transcript is <session>.jsonl under ~/.claude/projects on the
	// client host. Absent for clients that send no metadata.
	session := ""
	if uid := asString(asMap(data["metadata"])["user_id"]); uid != "" {
		if i := strings.LastIndex(uid, "session_"); i >= 0 {
			session = uid[i+len("session_"):]
		}
	}
	ev := map[string]any{
		"ts":             isoNow(time.Now()),
		"start":          isoNow(started),
		"call_type":      callType,
		"client":         clientFromUA(userAgent),
		"ua":             truncate(userAgent, 80),
		"requested":      requested,
		"served":         served,
		"response_model": nullIfEmpty(responseModel),
		"provider":       provider,
		"upstream":       host,
		"ok":             ok,
		"ms":             int(time.Since(started).Milliseconds()),
		"ttft_ms":        nullIfZero(ttft),
		"in":             info.In,
		"out":            info.Out,
		"cache_read":     info.CacheRead,
		"cache_write":    info.CacheWrite,
		"reasoning":      info.Reasoning,
		"stream":         stream,
		"tools":          tools,
		"max_tokens":     nullIfZero(maxTokens),
		"thinking":       nullIfEmpty(thinking),
		"role":           role,
		"session":        nullIfEmpty(session),
		"fallback":       fallback,
		"status":         status,
	}
	if fallback && fallbackReason != "" {
		// Why the primary attempt was abandoned (rate-limit, outage-500, …):
		// llm-usage shows it as the redirect's reason. Only the failover path
		// knows it, so it stays absent on direct and non-fallback events.
		ev["fallback_reason"] = fallbackReason
	}
	if !ok {
		ev["error"] = truncate(errText, 300)
		ev["upstream_status"] = nullIfZero(upstreamStatus)
		ev["rewritten"] = rewritten
		ev["retry_after"] = nullIfZero(retryAfter)
		ev["reset_at"] = nullIfZero64(resetAt)
		ev["reset_source"] = nullIfEmpty(resetSource)
		if quota {
			ev["quota"] = true
		}
	}
	return ev
}

func nullIfEmpty(s string) any {
	if s == "" {
		return nil
	}
	return s
}

func nullIfZero(v int) any {
	if v == 0 {
		return nil
	}
	return v
}

func nullIfZero64(v int64) any {
	if v == 0 {
		return nil
	}
	return v
}

func (a *app) writeRequestError(w http.ResponseWriter, path string, e *requestError) {
	msg := e.Message
	if isAnthropicPath(path) {
		a.writeJSON(w, e.Status, map[string]any{
			"type":  "error",
			"error": map[string]any{"type": "invalid_request_error", "message": msg},
		}, nil)
		return
	}
	a.writeJSON(w, e.Status, map[string]any{
		"error": map[string]any{"message": msg, "type": "invalid_request_error", "code": e.Code},
	}, nil)
}

func (a *app) writeDialectError(w http.ResponseWriter, path string, status int, message, code string) {
	if isAnthropicPath(path) {
		a.writeJSON(w, status, map[string]any{
			"type":  "error",
			"error": map[string]any{"type": "api_error", "message": message},
		}, nil)
		return
	}
	errObj := map[string]any{"message": message, "type": "api_error"}
	if code != "" {
		errObj["code"] = code
	}
	a.writeJSON(w, status, map[string]any{"error": errObj}, nil)
}

// writeJSON writes a JSON body, using raw when it is already encoded.
func (a *app) writeJSON(w http.ResponseWriter, status int, value any, raw []byte) {
	body := raw
	if body == nil {
		body = marshal(value)
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(body)
}

func (a *app) writeRaw(w http.ResponseWriter, status int, headers map[string]string, body []byte) {
	for _, name := range []string{"content-type", "anthropic-version", "request-id", "x-request-id"} {
		if v, ok := headers[name]; ok {
			w.Header().Set(name, v)
		}
	}
	if w.Header().Get("Content-Type") == "" {
		w.Header().Set("Content-Type", "application/json")
	}
	w.WriteHeader(status)
	_, _ = w.Write(body)
}

// sseUsage extracts token counts from a streaming response without buffering
// or altering it.
type sseUsage struct {
	buf   []byte
	info  usageInfo
	model string
}

func (p *sseUsage) feed(chunk []byte) {
	p.buf = append(p.buf, chunk...)
	for {
		idx := bytes.IndexByte(p.buf, '\n')
		if idx < 0 {
			break
		}
		line := strings.TrimSpace(string(p.buf[:idx]))
		p.buf = p.buf[idx+1:]
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		payload := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
		if payload == "" || payload == "[DONE]" {
			continue
		}
		var obj map[string]any
		if json.Unmarshal([]byte(payload), &obj) != nil {
			continue
		}
		p.consume(obj)
	}
	if len(p.buf) > 1<<20 {
		p.buf = p.buf[len(p.buf)-4096:]
	}
}

func (p *sseUsage) consume(obj map[string]any) {
	switch asString(obj["type"]) {
	case "message_start":
		if message := asMap(obj["message"]); message != nil {
			if model := asString(message["model"]); model != "" {
				p.model = model
			}
			p.merge(usageFromObject(message))
		}
	case "message_delta":
		if usage := asMap(obj["usage"]); usage != nil {
			if v, ok := asInt(usage["output_tokens"]); ok {
				p.info.Out = v
			}
		}
	case "response.completed":
		if response := asMap(obj["response"]); response != nil {
			if model := asString(response["model"]); model != "" {
				p.model = model
			}
			p.merge(usageFromObject(response))
		}
	default:
		if usage := asMap(obj["usage"]); usage != nil {
			if model := asString(obj["model"]); model != "" {
				p.model = model
			}
			p.merge(usageFromObject(obj))
		}
	}
}

func (p *sseUsage) merge(info usageInfo) {
	if info.In != 0 {
		p.info.In = info.In
	}
	if info.Out != 0 {
		p.info.Out = info.Out
	}
	if info.CacheRead != 0 {
		p.info.CacheRead = info.CacheRead
	}
	if info.CacheWrite != 0 {
		p.info.CacheWrite = info.CacheWrite
	}
	if info.Reasoning != 0 {
		p.info.Reasoning = info.Reasoning
	}
}
