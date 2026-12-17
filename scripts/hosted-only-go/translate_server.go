package main

import (
	"context"
	"fmt"
	"net/http"
	"time"
)

// streamTranslated relays an upstream chat/Responses SSE stream to a Messages
// client as Anthropic SSE (the translator does the conversion; this frames and
// flushes each event and records the same usage/latency event streamResponse
// does). Status 200 was already decided by the caller (errors are answered
// before streaming starts).
// sgTranslatorCut reports the translator's cut-stream provenance: a clean
// EOF that never confirmed upstream completion (chat: no [DONE] and no
// finish_reason; Responses: no response.completed). Either bridge marks the
// whole observed call set truncated.
func sgTranslatorCut(tr translator) bool {
	switch t := tr.(type) {
	case *chatTranslator:
		return t.cut
	case *responsesTranslator:
		return t.cut
	}
	return false
}

func (a *app) streamTranslated(w http.ResponseWriter, resp *http.Response, tr translator, path string, data map[string]any, sgctx map[string]any, parent context.Context, requested, served string, started time.Time, usedFallback bool, fallbackReason string, userAgent string) {
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	flusher, _ := w.(http.Flusher)

	var firstChunk int
	var writeErr error
	// Safeguards answering (safeguards.go): observe every emitted event for
	// tool_use blocks; the terminal message_delta (the only one the
	// translators emit, at the end of the stream) is held while the
	// classifier runs, then carries safeguard_results in its delta. A
	// blocking emit IS the hold: the upstream pump stalls on Flush until the
	// verdict is written.
	sgState := newSGStreamState()
	emit := func(event string, payload []byte) error {
		if firstChunk == 0 {
			firstChunk = int(time.Since(started).Milliseconds())
		}
		if sgctx != nil {
			if obj, derr := decodeObject(payload); derr == nil {
				sgState.observe(obj)
			}
			if event == "message_delta" {
				// The truncation invariant needs the terminal stop_reason here
				// too: chat/Responses translators close every block before
				// this event, so `open` alone never marks a max_tokens cut.
				// A CUT chat stream (EOF with no [DONE] and no finish_reason)
				// never confirmed completion for ANY block — with parallel
				// tool calls the last-block heuristic would let earlier
				// parseable partials reach the judge — so the whole set is
				// marked truncated from the translator's provenance flag.
				if obj, derr := decodeObject(payload); derr == nil {
					if sgTranslatorCut(tr) {
						sgState.markAllTruncated()
					} else {
						sgState.markMaxTokens(asString(asMap(obj["delta"])["stop_reason"]))
					}
				}
				if results := a.sgJudgeAndMap(parent, data, sgctx, sgState.collected()); results != nil {
					payload = sgPatchMessageDeltaPayload(payload, results)
				}
			}
		}
		if _, err := fmt.Fprintf(w, "event: %s\ndata: %s\n\n", event, payload); err != nil {
			writeErr = err
			return err
		}
		if flusher != nil {
			flusher.Flush()
		}
		return nil
	}
	info, readErr := tr.Stream(resp.Body, emit, requested)

	ok := readErr == nil && writeErr == nil
	status := http.StatusOK
	errText := ""
	resetAt, resetSource, retryAfter := int64(0), "", 0
	if !ok {
		status = http.StatusBadGateway
		if writeErr != nil {
			status = 499 // client closed the stream; same convention as streamResponse
			errText = "client write failed: " + writeErr.Error()
		} else if clientCanceled(readErr, parent) {
			// NOTE: on this path a cancel frequently surfaces in the writeErr
			// branch above instead — chatTranslator.closeAll emits the
			// block-close events to the already-gone client, and any of those
			// writes failing sets writeErr first. Both branches are 499 with
			// no outage bump, so the classification split is cosmetic here
			// (dotfiles#672 review).
			status = 499 // the caller disconnected mid-stream; not an upstream failure
			errText = "client disconnected: " + readErr.Error()
		} else {
			// Headers are already out: the SSE error event is the retry channel.
			// rate_limit_error + the outage wait makes Claude Code retry the
			// turn instead of classifying a mid-stream cut as an unknown API
			// error (2026-11-11, GLM "Claude API unknown").
			now := time.Now()
			retryAfter = a.outages.wait(served, now)
			resetAt, resetSource = now.Add(time.Duration(retryAfter)*time.Second).Unix(), "estimate:stall"
			errText = fmt.Sprintf("upstream stream interrupted (retry after %ds): %v", retryAfter, readErr)
			message := readErr.Error()
			if retryAfter > 0 {
				message = fmt.Sprintf("%s (retry after %ds)", message, retryAfter)
			}
			_ = emit("error", marshal(map[string]any{
				"type":  "error",
				"error": map[string]any{"type": "rate_limit_error", "message": message},
			}))
		}
	}
	if ok {
		a.outages.success(served)
	}
	a.usage.write(a.buildEvent(path, data, requested, served, started, info, ok, status, 0, errText, !ok && readErr != nil, resetAt, resetSource, false, retryAfter, usedFallback, fallbackReason, true, served, firstChunk, userAgent))
}
