package main

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// A client that disconnects mid-stream (a step-runner closing the stream once
// it parsed the action it needed, or Claude Code aborting a turn) must be
// classified as 499 with NO outage bump: the upstream request rides the
// caller's context, so its read ends context.Canceled exactly when the client
// went away. Before the fix every early close counted as an upstream 502,
// doubled the outage streak, and the escalating retry-after answers stalled
// the very client that caused them (freefall brain runs, dotfiles#672).
//
// The same classification lives in all three stream paths; each gets its own
// cancel case (native, safeguards-enabled, translated), plus a control where
// the UPSTREAM dies mid-frame while the client stays connected — that one must
// keep the 502 + streak treatment.
func TestClientDisconnectIs499AndDoesNotBumpOutage(t *testing.T) {
	const (
		glmFrames = "event: message_start\n" +
			`data: {"type":"message_start","message":{"id":"m","model":"glm"}}` + "\n\n"
		chatFrames = `data: {"id":"c","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"x"}}]}` + "\n\n"
	)
	for _, tc := range []struct {
		name       string
		holdUp     bool   // upstream holds the stream open (client cancels mid-read)
		clientDrop bool   // the CLIENT cancels; false = it reads to EOF instead
		dialect    string // glm's route dialect: anthropic (native/safeguards) or openai (translated)
		safeguards bool   // request carries the safeguards field (streamSafeguarded)
		frames     string
		wantSt     int
		wantMsg    string
		wantAltMsg string // alternate 499 text when a failed write sets writeErr first
		wantCnt    int
	}{
		{name: "client cancels", holdUp: true, clientDrop: true, dialect: "anthropic", frames: glmFrames,
			wantSt: 499, wantMsg: "client disconnected", wantCnt: 0},
		{name: "upstream cut", holdUp: false, clientDrop: false, dialect: "anthropic", frames: glmFrames,
			wantSt: 502, wantMsg: "upstream stream interrupted", wantCnt: 1},
		{name: "client cancels, safeguards enabled", holdUp: true, clientDrop: true, dialect: "anthropic", safeguards: true, frames: glmFrames,
			wantSt: 499, wantMsg: "client disconnected", wantCnt: 0},
		{name: "client cancels, translated stream", holdUp: true, clientDrop: true, dialect: "openai", frames: chatFrames,
			// closeAll's block-close events can fail the write to the gone client
			// first; both texts are the same 499 classification.
			wantSt: 499, wantMsg: "client disconnected", wantAltMsg: "client write failed", wantCnt: 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h := classifierHarness(t, "")
			h.app.cfg.Routes = nil // hosted-only flavor: same dialect, no translator
			glm := h.app.cfg.GLM
			if tc.safeguards {
				// The judge rides the fallback slot; the upstream stub answers
				// every path, so the servability probe succeeds. The turn has
				// no tool call, so no verdict is ever injected — the cancel
				// lands while the pump is still reading frames.
				h.app.cfg.SafeguardsClassifierModel = h.app.cfg.DeepSeek
			}

			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.Header().Set("content-type", "text/event-stream")
				_, _ = w.Write([]byte(tc.frames))
				if f, ok := w.(http.Flusher); ok {
					f.Flush()
				}
				if tc.holdUp {
					<-r.Context().Done() // hold the stream open until the client aborts
				} else {
					// A real cut, not a clean end-of-stream: die mid-frame so
					// the proxy's read ends with an unexpected EOF while its
					// own client is still connected.
					panic(http.ErrAbortHandler)
				}
			}))
			t.Cleanup(upstream.Close)
			route := func(name, dialect string) map[string]any {
				return map[string]any{"model_name": name, "litellm_params": map[string]any{"model": dialect + "/" + name, "api_base": upstream.URL}}
			}
			doc := map[string]any{"model_list": []any{route(glm, tc.dialect)},
				"general_settings": map[string]any{"master_key": "x"}}
			path := filepath.Join(t.TempDir(), "routes.json")
			if err := os.WriteFile(path, marshal(doc), 0o600); err != nil {
				t.Fatal(err)
			}
			routes, err := loadRouteTable(path, "")
			if err != nil {
				t.Fatal(err)
			}
			h.app.cfg.Routes = routes

			srv := httptest.NewServer(h.app)
			t.Cleanup(srv.Close)

			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			req, err := http.NewRequestWithContext(ctx, http.MethodPost, srv.URL+"/v1/messages",
				strings.NewReader(`{"model":"`+glm+`","max_tokens":16,"stream":true,"messages":[{"role":"user","content":"hi"}]`+
					map[bool]string{true: `,"safeguards":[{"type":"dangerous_tool_use","classifier_context":{"v":1}}]}`, false: ""}[tc.safeguards]+`}`))
			if err != nil {
				t.Fatal(err)
			}
			req.Header.Set("x-api-key", h.app.cfg.Token)
			req.Header.Set("content-type", "application/json")
			req.Header.Set("accept", "text/event-stream")
			resp, err := srv.Client().Do(req)
			if err != nil {
				t.Fatalf("request failed before any bytes: %v", err)
			}
			if tc.clientDrop {
				buf := make([]byte, 512)
				_, _ = resp.Body.Read(buf)
				cancel() // the caller goes away mid-stream
				_ = resp.Body.Close()
			} else {
				// Control: the client stays connected; the upstream cut ends
				// the stream on its own. Cancelling here would race the
				// classification (a client cancel observed before the cut
				// reads as 499), so read to EOF instead.
				_, _ = io.Copy(io.Discard, resp.Body)
				_ = resp.Body.Close()
			}

			// The usage event is written after the handler returns; the
			// harness's lastUsageEvent fatals on an empty log, so poll
			// tolerantly here.
			deadline := time.Now().Add(5 * time.Second)
			var ev map[string]any
			for time.Now().Before(deadline) {
				if e := pollUsageEvent(t); e != nil {
					ev = e
					break
				}
				time.Sleep(50 * time.Millisecond)
			}
			if ev == nil {
				t.Fatal("no usage event was logged for the aborted stream")
			}
			got, _ := asInt(ev["status"])
			if got != tc.wantSt {
				t.Fatalf("status = %d, want %d; event: %v", got, tc.wantSt, ev)
			}
			msg, _ := ev["error"].(string)
			switch {
			case strings.Contains(msg, tc.wantMsg):
			case tc.wantAltMsg != "" && strings.Contains(msg, tc.wantAltMsg):
			default:
				t.Fatalf("error = %q, want it to contain %q (or %q); event: %v", msg, tc.wantMsg, tc.wantAltMsg, ev)
			}
			h.app.outages.mu.Lock()
			streak := h.app.outages.streaks[glm].count
			h.app.outages.mu.Unlock()
			if streak != tc.wantCnt {
				t.Fatalf("outage streak = %d, want %d", streak, tc.wantCnt)
			}
			retry, _ := asInt(ev["retry_after"])
			if tc.wantCnt == 0 && retry != 0 {
				t.Fatalf("a client disconnect must not carry retry_after: %v", ev)
			}
		})
	}
}

// pollUsageEvent returns the newest usage event, or nil when none is written
// yet (the harness's lastUsageEvent fatals instead of returning nil).
func pollUsageEvent(t *testing.T) map[string]any {
	t.Helper()
	matches, err := filepath.Glob(filepath.Join(os.Getenv("LLM_USAGE_DIR"), "events-*.jsonl"))
	if err != nil || len(matches) == 0 {
		return nil
	}
	data, err := os.ReadFile(matches[0])
	if err != nil {
		return nil
	}
	var ev map[string]any
	for _, line := range strings.Split(string(data), "\n") {
		if line == "" {
			continue
		}
		if decoded, err := decodeObject([]byte(line)); err == nil {
			ev = decoded
		}
	}
	return ev
}

// The buffered non-stream path classifies a client cancel the same way
// (dotfiles#672 review: freefall's safety decider and speech-to-text calls
// are non-streaming, and a stopped task aborts them mid-body).
func TestClientDisconnectNonStreamIs499AndDoesNotBumpOutage(t *testing.T) {
	h := classifierHarness(t, "")
	h.app.cfg.Routes = nil
	glm := h.app.cfg.GLM
	// Headers + a partial body, then hold: the proxy is INSIDE io.ReadAll
	// (the buffered non-stream path this test targets) when the client aborts.
	release := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("content-type", "application/json")
		_, _ = w.Write([]byte(`{"id":"m","type":"message","content":[{"type":"text","text":"par`))
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
		<-release
	}))
	// One cleanup, release BEFORE Close, or Close deadlocks against the
	// handler parked on release (LIFO would otherwise run Close first).
	t.Cleanup(func() { close(release); upstream.Close() })
	route := func(name, dialect string) map[string]any {
		return map[string]any{"model_name": name, "litellm_params": map[string]any{"model": dialect + "/" + name, "api_base": upstream.URL}}
	}
	doc := map[string]any{"model_list": []any{route(glm, "anthropic")},
		"general_settings": map[string]any{"master_key": "x"}}
	path := filepath.Join(t.TempDir(), "routes.json")
	if err := os.WriteFile(path, marshal(doc), 0o600); err != nil {
		t.Fatal(err)
	}
	routes, err := loadRouteTable(path, "")
	if err != nil {
		t.Fatal(err)
	}
	h.app.cfg.Routes = routes

	srv := httptest.NewServer(h.app)
	t.Cleanup(srv.Close)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, srv.URL+"/v1/messages",
		strings.NewReader(`{"model":"`+glm+`","max_tokens":16,"messages":[{"role":"user","content":"hi"}]}`))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("x-api-key", h.app.cfg.Token)
	req.Header.Set("content-type", "application/json")
	// The proxy buffers the whole upstream body, so headers never arrive
	// before the body does; cancel from a timer so Do() does not deadlock
	// the test against its own cancel.
	time.AfterFunc(200*time.Millisecond, cancel)
	resp, derr := srv.Client().Do(req)
	if derr != nil {
		t.Logf("Do error (expected on cancel): %v", derr)
	} else {
		rb, _ := io.ReadAll(io.LimitReader(resp.Body, 400))
		t.Logf("status=%d body=%s", resp.StatusCode, rb)
		_ = resp.Body.Close()
	}

	deadline := time.Now().Add(5 * time.Second)
	var ev map[string]any
	for time.Now().Before(deadline) {
		if e := pollUsageEvent(t); e != nil {
			ev = e
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if ev == nil {
		t.Fatal("no usage event was logged for the aborted non-stream call")
	}
	if got, _ := asInt(ev["status"]); got != 499 {
		t.Fatalf("status = %d, want 499; event: %v", got, ev)
	}
	if msg, _ := ev["error"].(string); !strings.Contains(msg, "client disconnected") {
		t.Fatalf("error = %q, want it to contain \"client disconnected\"", msg)
	}
	h.app.outages.mu.Lock()
	streak := h.app.outages.streaks[glm].count
	h.app.outages.mu.Unlock()
	if streak != 0 {
		t.Fatalf("outage streak = %d, want 0", streak)
	}
}

// A client that is already gone must not burn a fallback attempt: the
// fallback upstream request rides the same dead context and fails
// identically. The gate is exercised directly — in the pre-response scenario
// (primary parked, client cancels) the skip has no external observable: the
// fallback Do on a dead context returns without sending, so a stub-side
// counter or usage event cannot distinguish guard from no-guard
// (dotfiles#672 review).
func TestDeadClientSkipsFailover(t *testing.T) {
	cfg := testConfig()
	// The gate's fallbackServable leg needs the fallback model in the table.
	route := func(name, dialect string) map[string]any {
		return map[string]any{"model_name": name, "litellm_params": map[string]any{"model": dialect + "/" + name, "api_base": "http://127.0.0.1:1"}}
	}
	doc := map[string]any{"model_list": []any{route(cfg.GLM, "anthropic"), route(cfg.DeepSeek, "anthropic")},
		"general_settings": map[string]any{"master_key": "x"}}
	path := filepath.Join(t.TempDir(), "routes.json")
	if err := os.WriteFile(path, marshal(doc), 0o600); err != nil {
		t.Fatal(err)
	}
	routes, err := loadRouteTable(path, "")
	if err != nil {
		t.Fatal(err)
	}
	cfg.Routes = routes
	a := newApp(cfg)
	req, err := http.NewRequestWithContext(context.Background(), http.MethodPost, "/v1/messages", nil)
	if err != nil {
		t.Fatal(err)
	}
	fallback := cfg.DeepSeek

	faiworthy := func() (*http.Response, error) {
		// A failover-worthy primary: an error (no response at all).
		return nil, context.Canceled
	}

	resp, terr := faiworthy()
	if !a.shouldFailover(resp, terr) {
		t.Fatal("precondition: the primary error is failover-worthy")
	}
	if !a.shouldAttemptFailover(req, fallback, resp, terr) {
		t.Fatal("a failover-worthy primary with a LIVE client must attempt the fallback")
	}

	dead, cancel := context.WithCancel(context.Background())
	cancel()
	deadReq := req.Clone(dead)
	if a.shouldAttemptFailover(deadReq, fallback, resp, terr) {
		t.Fatal("a dead client context must skip the fallback attempt even when the primary is failover-worthy")
	}
	if a.shouldAttemptFailover(req, "", resp, terr) {
		t.Fatal("no fallback model means no attempt")
	}
	if a.shouldAttemptFailover(req, fallback, &http.Response{StatusCode: http.StatusOK}, nil) {
		t.Fatal("a healthy primary response means no attempt")
	}
}

// The web-search shim's buffered rounds (serveShim -> runShimLoop) ride the
// caller's context too: a client abort mid-round must be 499 without an
// outage bump, same as every other path (dotfiles#672 review).
func TestClientDisconnectShimRoundIs499AndDoesNotBumpOutage(t *testing.T) {
	cfg := testConfig()
	cfg.SearchShim = true
	release := make(chan struct{})
	var roundBody []byte
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		roundBody, _ = io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"partial`))
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
		<-release
	}))
	t.Cleanup(func() { close(release); upstream.Close() })
	cfg.BaseURL = upstream.URL
	cfg.SearchVerdicts = filepath.Join(t.TempDir(), "verdicts.json")
	usageDir := t.TempDir()
	t.Setenv("LLM_USAGE_DIR", usageDir)
	cfg.UsageDir = usageDir // newUsageLog reads the CONFIG field, not the env
	t.Setenv("ENMAAS_API_KEY", "test-key")
	// Parallel wiring like shimApp: the round never completes (the upstream
	// parks), but the app must be shaped like a real shim deployment.
	cfg.ParallelBase = "http://127.0.0.1:1"
	cfg.ParallelKey = "pk-test"
	cfg.ParallelState = t.TempDir()
	cfg.ParallelPlatform = "http://127.0.0.1:1"
	a := newApp(cfg)
	a.verdicts = newVerdictStore(cfg.SearchVerdicts)
	a.parallel = newParallelClient(cfg, nil)
	// "ignored" is the verdict that runs the response-side shim loop
	// ("native" would pass the hosted tool through untouched).
	seedVerdict(a, cfg.GLM, "ignored")
	srv := httptest.NewServer(a)
	t.Cleanup(srv.Close)

	body := marshal(shimTestData())
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, srv.URL+"/v1/messages", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("content-type", "application/json")
	// testConfig leaves Token empty: no key presented matches it (the shim
	// tests call ServeHTTP directly with no auth header at all).
	time.AfterFunc(200*time.Millisecond, cancel)
	resp, derr := srv.Client().Do(req)
	if derr != nil {
		t.Logf("Do error (expected on cancel): %v", derr)
	} else {
		rb, _ := io.ReadAll(io.LimitReader(resp.Body, 400))
		t.Logf("status=%d body=%s", resp.StatusCode, rb)
		_ = resp.Body.Close()
	}

	deadline := time.Now().Add(5 * time.Second)
	var ev map[string]any
	for time.Now().Before(deadline) {
		if e := pollUsageEvent(t); e != nil {
			ev = e
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if ev == nil {
		t.Fatal("no usage event was logged for the aborted shim round")
	}
	// PROOF the shim engaged: the round body carries the REWRITTEN function
	// tool (name "web_search" with an input_schema), not the hosted
	// web_search_20250305 server tool — with the shim off that tool is
	// stripped, and the same 499 would come from the normal buffered path.
	if rb := string(roundBody); !strings.Contains(rb, `"name":"web_search"`) || strings.Contains(rb, "web_search_20250305") {
		t.Fatalf("the shim round body does not carry the rewritten function tool: %s", truncate(rb, 300))
	}
	if got, _ := asInt(ev["status"]); got != 499 {
		t.Fatalf("status = %d, want 499; event: %v", got, ev)
	}
	if msg, _ := ev["error"].(string); !strings.Contains(msg, "client disconnected") {
		t.Fatalf("error = %q, want it to contain \"client disconnected\"", msg)
	}
	a.outages.mu.Lock()
	streak := a.outages.streaks[cfg.GLM].count
	a.outages.mu.Unlock()
	if streak != 0 {
		t.Fatalf("outage streak = %d, want 0", streak)
	}
}

// A client abort while the primary upstream request is still in flight (no
// headers yet) is the one cancel path that used to log nothing; it now writes
// the same 499 event, so a hung header-less upstream stays visible in
// llm-usage (dotfiles#672 review).
func TestClientDisconnectPreResponseIs499(t *testing.T) {
	h := classifierHarness(t, "")
	h.app.cfg.Routes = nil
	glm := h.app.cfg.GLM
	release := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		<-release // no headers, no body: the request parks before the upstream answers
	}))
	t.Cleanup(func() { close(release); upstream.Close() })
	route := func(name, dialect string) map[string]any {
		return map[string]any{"model_name": name, "litellm_params": map[string]any{"model": dialect + "/" + name, "api_base": upstream.URL}}
	}
	doc := map[string]any{"model_list": []any{route(glm, "anthropic")},
		"general_settings": map[string]any{"master_key": "x"}}
	path := filepath.Join(t.TempDir(), "routes.json")
	if err := os.WriteFile(path, marshal(doc), 0o600); err != nil {
		t.Fatal(err)
	}
	routes, err := loadRouteTable(path, "")
	if err != nil {
		t.Fatal(err)
	}
	h.app.cfg.Routes = routes
	srv := httptest.NewServer(h.app)
	t.Cleanup(srv.Close)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, srv.URL+"/v1/messages",
		strings.NewReader(`{"model":"`+glm+`","max_tokens":16,"messages":[{"role":"user","content":"hi"}]}`))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("x-api-key", h.app.cfg.Token)
	req.Header.Set("content-type", "application/json")
	time.AfterFunc(200*time.Millisecond, cancel)
	_, _ = srv.Client().Do(req)

	deadline := time.Now().Add(5 * time.Second)
	var ev map[string]any
	for time.Now().Before(deadline) {
		if e := pollUsageEvent(t); e != nil {
			ev = e
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if ev == nil {
		t.Fatal("no usage event was logged for the pre-response abort")
	}
	if got, _ := asInt(ev["status"]); got != 499 {
		t.Fatalf("status = %d, want 499; event: %v", got, ev)
	}
	if msg, _ := ev["error"].(string); !strings.Contains(msg, "client disconnected") {
		t.Fatalf("error = %q, want it to contain \"client disconnected\"", msg)
	}
}

// The watchdog's stall must survive the disconnect classifier: idleStallError
// wraps context.Canceled (the watchdog cancels its own request) but stays a
// stall — 502 + streak bump — even when the caller has left by classification
// time (CodeRabbit review, dotfiles#672).
func TestIdleStallOutranksClientCancel(t *testing.T) {
	// Direct: clientCanceled must refuse a watchdog error even with a dead client.
	dead, cancel := context.WithCancel(context.Background())
	cancel()
	stall := &idleStallError{idle: time.Second, cause: context.Canceled}
	if clientCanceled(stall, dead) {
		t.Fatal("an idleStallError must not classify as a client disconnect")
	}
	if !clientCanceled(context.Canceled, dead) {
		t.Fatal("a plain cancel with a dead client must still classify")
	}

	// End-to-end: a stalled upstream bumps the streak even though the client
	// aborts before the turn ends.
	cfg := testConfig()
	cfg.StreamIdleTimeout = 150 * time.Millisecond
	usageDir := t.TempDir()
	t.Setenv("LLM_USAGE_DIR", usageDir)
	cfg.UsageDir = usageDir
	t.Setenv("ENMAAS_API_KEY", "test-key")
	release := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK) // headers, then silence: the watchdog fires
		if f, ok := w.(http.Flusher); ok {
			f.Flush() // without this the headers buffer and the cancel lands pre-response
		}
		<-release
	}))
	t.Cleanup(func() { close(release); upstream.Close() })
	cfg.BaseURL = upstream.URL
	a := newApp(cfg)
	glm := cfg.GLM
	srv := httptest.NewServer(a)
	t.Cleanup(srv.Close)

	ctx, cancel2 := context.WithCancel(context.Background())
	defer cancel2()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, srv.URL+"/v1/messages",
		strings.NewReader(`{"model":"`+glm+`","max_tokens":16,"stream":true,"messages":[{"role":"user","content":"hi"}]}`))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("content-type", "application/json")
	req.Header.Set("accept", "text/event-stream")
	// Watchdog fires ~150ms in; the caller gives up shortly after.
	time.AfterFunc(400*time.Millisecond, cancel2)
	_, _ = srv.Client().Do(req)

	deadline := time.Now().Add(5 * time.Second)
	var ev map[string]any
	for time.Now().Before(deadline) {
		if e := pollUsageEvent(t); e != nil {
			ev = e
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if ev == nil {
		t.Fatal("no usage event was logged for the stalled stream")
	}
	if got, _ := asInt(ev["status"]); got != 502 {
		t.Fatalf("status = %d, want 502 (stall, not disconnect); event: %v", got, ev)
	}
	if msg, _ := ev["error"].(string); !strings.Contains(msg, "upstream stream idle") {
		t.Fatalf("error = %q, want it to contain %q", msg, "upstream stream idle")
	}
	a.outages.mu.Lock()
	streak := a.outages.streaks[glm].count
	a.outages.mu.Unlock()
	if streak != 1 {
		t.Fatalf("outage streak = %d, want 1: the watchdog's stall signal must survive", streak)
	}
}

// A client cancel while the buffered error-body of a 502 is still being read
// is a 499, not an outage record for a response nobody read (CodeRabbit
// review, dotfiles#672).
func TestClientDisconnectDuringErrorBodyIs499(t *testing.T) {
	h := classifierHarness(t, "")
	h.app.cfg.Routes = nil
	h.app.cfg.FallbackOn = false // no failover: the 502 proceeds to the error path
	glm := h.app.cfg.GLM
	release := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusBadGateway) // failover-worthy headers, then hold the body
		_, _ = w.Write([]byte(`{"partial`))
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
		<-release
	}))
	t.Cleanup(func() { close(release); upstream.Close() })
	route := func(name, dialect string) map[string]any {
		return map[string]any{"model_name": name, "litellm_params": map[string]any{"model": dialect + "/" + name, "api_base": upstream.URL}}
	}
	doc := map[string]any{"model_list": []any{route(glm, "anthropic")},
		"general_settings": map[string]any{"master_key": "x"}}
	path := filepath.Join(t.TempDir(), "routes.json")
	if err := os.WriteFile(path, marshal(doc), 0o600); err != nil {
		t.Fatal(err)
	}
	routes, err := loadRouteTable(path, "")
	if err != nil {
		t.Fatal(err)
	}
	h.app.cfg.Routes = routes
	srv := httptest.NewServer(h.app)
	t.Cleanup(srv.Close)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, srv.URL+"/v1/messages",
		strings.NewReader(`{"model":"`+glm+`","max_tokens":16,"messages":[{"role":"user","content":"hi"}]}`))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("x-api-key", h.app.cfg.Token)
	req.Header.Set("content-type", "application/json")
	time.AfterFunc(200*time.Millisecond, cancel)
	_, _ = srv.Client().Do(req)

	deadline := time.Now().Add(5 * time.Second)
	var ev map[string]any
	for time.Now().Before(deadline) {
		if e := pollUsageEvent(t); e != nil {
			ev = e
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if ev == nil {
		t.Fatal("no usage event was logged for the aborted error-body read")
	}
	if got, _ := asInt(ev["status"]); got != 499 {
		t.Fatalf("status = %d, want 499; event: %v", got, ev)
	}
	if msg, _ := ev["error"].(string); !strings.Contains(msg, "client disconnected") {
		t.Fatalf("error = %q, want it to contain \"client disconnected\"", msg)
	}
	h.app.outages.mu.Lock()
	streak := h.app.outages.streaks[glm].count
	h.app.outages.mu.Unlock()
	if streak != 0 {
		t.Fatalf("outage streak = %d, want 0: no outage record for an unread response", streak)
	}
}
