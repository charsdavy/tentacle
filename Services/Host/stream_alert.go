package main

import (
	"bytes"
	"strings"
	"time"
)

const (
	sessionAlertRateLimit = 5 * time.Second
	maxAlertFieldBytes    = 256
)

type terminalAlert struct {
	kind  string // "notification" | "bell"
	title string
	body  string
}

// scanTerminalAlerts performs a single linear scan over raw PTY output to
// extract OSC 9 (`ESC ] 9 ; body BEL/ST`), OSC 777 (`ESC ] 777 ; notify ; title ; body BEL/ST`),
// and standalone BEL (`0x07`, ignoring BEL bytes that terminate an OSC sequence).
func scanTerminalAlerts(data []byte) *terminalAlert {
	return (&oscScanner{}).feed(data, func(string) {})
}

func parseOscAlert(osc []byte) *terminalAlert {
	if bytes.HasPrefix(osc, []byte("9;")) {
		body := clampAlertText(string(osc[2:]))
		// Ignore ConEmu progress OSC 9;4;... sequences.
		if strings.HasPrefix(body, "4;") {
			return nil
		}
		if body == "" {
			return nil
		}
		return &terminalAlert{kind: "notification", body: body}
	}
	if bytes.HasPrefix(osc, []byte("777;notify;")) {
		rest := string(osc[len("777;notify;"):])
		parts := strings.SplitN(rest, ";", 2)
		title := clampAlertText(parts[0])
		body := ""
		if len(parts) > 1 {
			body = clampAlertText(parts[1])
		}
		if title == "" && body == "" {
			return nil
		}
		return &terminalAlert{kind: "notification", title: title, body: body}
	}
	return nil
}

func clampAlertText(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if len(trimmed) > maxAlertFieldBytes {
		return trimmed[:maxAlertFieldBytes]
	}
	return trimmed
}

func (s *terminalStream) maybeEmitAlert(alert *terminalAlert) {
	if alert == nil {
		return
	}
	now := time.Now()
	s.mu.Lock()
	if !s.lastAlertAt.IsZero() && now.Sub(s.lastAlertAt) < sessionAlertRateLimit {
		s.mu.Unlock()
		return
	}
	s.lastAlertAt = now
	s.mu.Unlock()

	payload := map[string]any{
		"type":      "session.alert",
		"alertKind": alert.kind,
	}
	if alert.title != "" {
		payload["alertTitle"] = alert.title
	}
	if alert.body != "" {
		payload["alertBody"] = alert.body
	}
	s.h.mu.Lock()
	s.h.broadcastLocked(s.sessionID, payload)
	s.h.mu.Unlock()
	s.h.onSessionAlertForRelay(s.sessionID, alert.kind, alert.title, alert.body)
}
