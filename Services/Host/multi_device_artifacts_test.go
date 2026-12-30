package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	uv "github.com/charmbracelet/ultraviolet"
	"github.com/coder/websocket"
)

// Stress test reproducing repeated Mac <-> iPhone resize + command operations
// on the same terminal session (with enough output to populate scrollback),
// checking for:
//   1. Mysterious vertical border lines (│ / DEC line-drawing \x1b(0)
//   2. Excessive blank lines in scrollback / screen
//   3. Duplicated output lines or stacked prompts
func TestRepeatedCrossDeviceOperationsNoBorderBlanksOrDuplicates(t *testing.T) {
	h, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      120,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)

	mac, macCtx := dialTerminalStream(t, srv, token, id, "device=macos&cols=120&rows=24")
	receive(t, macCtx, mac, "ready")
	_ = collectStreamScrollback(t, macCtx, mac)
	send(t, macCtx, mac, map[string]any{"type": "writer.acquire"})
	macEpoch := receive(t, macCtx, mac, "writer")["writer"].(map[string]any)["leaseEpoch"]

	var macAllBytes strings.Builder
	macReadDone := make(chan struct{})
	go func() {
		defer close(macReadDone)
		for {
			kind, b, err := mac.Read(macCtx)
			if err != nil {
				return
			}
			if kind != websocket.MessageText {
				continue
			}
			var m map[string]any
			if json.Unmarshal(b, &m) != nil {
				continue
			}
			if tpe, _ := m["type"].(string); tpe == "output" || tpe == "scrollback" {
				if enc, _ := m["data"].(string); enc != "" {
					raw, _ := base64.StdEncoding.DecodeString(enc)
					macAllBytes.Write(raw)
				}
			}
		}
	}()

	// Seed 20 lines so scrollback starts accumulating across resizes.
	send(t, macCtx, mac, map[string]any{
		"type":       "input",
		"leaseEpoch": macEpoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("seq -f 'SEED_%02g' 1 20\n")),
	})
	time.Sleep(200 * time.Millisecond)

	// Run 4 alternating rounds: Mac wide (120x24) -> iPhone narrow (48x30) -> Mac reclaim (120x24).
	for round := 1; round <= 4; round++ {
		markerMac := fmt.Sprintf("ROUND_%d_MAC_UNIQUE", round)
		cmdMac := fmt.Sprintf("printf '%s\\n'; seq -f 'R%dM_%%02g' 1 6\n", markerMac, round)
		send(t, macCtx, mac, map[string]any{
			"type":       "input",
			"leaseEpoch": macEpoch,
			"data":       base64.StdEncoding.EncodeToString([]byte(cmdMac)),
		})
		time.Sleep(180 * time.Millisecond)

		// iPhone connects with fit=1 (48x30) and runs a command (including a long line that wraps at 48 cols!).
		ios, iosCtx := dialTerminalStream(t, srv, token, id, "device=ios&cols=48&rows=30&fit=1&intent=user")
		receive(t, iosCtx, ios, "ready")
		_ = collectStreamScrollback(t, iosCtx, ios)
		send(t, iosCtx, ios, map[string]any{"type": "writer.acquire", "takeover": true})
		iosEpoch := receive(t, iosCtx, ios, "writer")["writer"].(map[string]any)["leaseEpoch"]

		markerIOS := fmt.Sprintf("ROUND_%d_IOS_UNIQUE", round)
		cmdIOS := fmt.Sprintf("printf '%s\\n'; seq -f 'R%dI_%%02g' 1 6\n", markerIOS, round)
		send(t, iosCtx, ios, map[string]any{
			"type":       "input",
			"leaseEpoch": iosEpoch,
			"data":       base64.StdEncoding.EncodeToString([]byte(cmdIOS)),
		})
		time.Sleep(180 * time.Millisecond)

		// iPhone disconnects -> soft-leave grace restores Mac.
		_ = ios.Close(websocket.StatusNormalClosure, "")
		time.Sleep(400 * time.Millisecond)

		send(t, macCtx, mac, map[string]any{"type": "writer.acquire", "takeover": true})
		send(t, macCtx, mac, map[string]any{"type": "viewport", "force": true, "cols": 120, "rows": 24})
		time.Sleep(350 * time.Millisecond)
		h.mu.Lock()
		if w := h.writers[id]; w != nil {
			macEpoch = float64(w.Epoch)
		}
		h.mu.Unlock()
	}

	time.Sleep(400 * time.Millisecond)

	stream := h.terminalStream(id)
	stream.mu.Lock()
	var allLines []string
	var sbLines []string
	for _, line := range stream.compactHistoryLocked() {
		text := normalizeDisplayLine(line)
		sbLines = append(sbLines, text)
		allLines = append(allLines, text)
	}
	for y := 0; y < stream.rows; y++ {
		line := uv.NewLine(stream.cols)
		for x := 0; x < stream.cols; x++ {
			if cell := stream.emu.CellAt(x, y); cell != nil {
				line[x] = *cell
			}
		}
		allLines = append(allLines, normalizeDisplayLine(line.Render()))
	}
	stream.mu.Unlock()

	_ = mac.Close(websocket.StatusNormalClosure, "")
	<-macReadDone

	liveRaw := macAllBytes.String()
	joined := strings.Join(allLines, "\n")

	// 1. Check for mysterious tmux vertical border lines (│ or DEC line drawing \x1b(0).
	hasUnicodeVLine := strings.Contains(liveRaw, "│") || strings.Contains(joined, "│")
	hasDecLineDraw := strings.Contains(liveRaw, "\x1b(0")

	// 2. Check for excessive consecutive blank lines in emulator scrollback.
	maxConsecBlanks, curBlanks, totalBlanks := 0, 0, 0
	for _, l := range sbLines {
		if l == "" {
			curBlanks++
			totalBlanks++
			if curBlanks > maxConsecBlanks {
				maxConsecBlanks = curBlanks
			}
		} else {
			curBlanks = 0
		}
	}

	// 3. Check for duplicated or missing markers across scrollback + screen.
	var markerIssues []string
	for round := 1; round <= 4; round++ {
		for _, tag := range []string{
			fmt.Sprintf("ROUND_%d_MAC_UNIQUE", round),
			fmt.Sprintf("ROUND_%d_IOS_UNIQUE", round),
		} {
			exactCount := 0
			for _, line := range allLines {
				if strings.TrimSpace(line) == tag {
					exactCount++
				}
			}
			if exactCount != 1 {
				markerIssues = append(markerIssues, fmt.Sprintf("%s=%d", tag, exactCount))
			}
		}
	}

	t.Logf("DIAGNOSTICS: hasUnicodeVLine=%v hasDecLineDraw=%v sbLines=%d totalBlanks=%d maxConsecBlanks=%d markerIssues=%v",
		hasUnicodeVLine, hasDecLineDraw, len(sbLines), totalBlanks, maxConsecBlanks, markerIssues)
	if hasUnicodeVLine || hasDecLineDraw {
		// Log snippet where border appeared!
		idx := strings.Index(liveRaw, "│")
		if idx < 0 {
			idx = strings.Index(liveRaw, "\x1b(0")
		}
		start := max(0, idx-40)
		end := min(len(liveRaw), idx+120)
		t.Errorf("mysterious tmux vertical border line detected: unicodeVLine=%v decLineDraw=%v snippet=%q",
			hasUnicodeVLine, hasDecLineDraw, liveRaw[start:end])
	}
	if maxConsecBlanks >= 3 {
		t.Errorf("excessive blank lines in scrollback: maxConsecBlanks=%d totalBlanks=%d sb=%q", maxConsecBlanks, totalBlanks, sbLines)
	}
	if len(markerIssues) > 0 {
		t.Errorf("duplicate or missing lines after repeated cross-device operations: %v\nallLines=%q", markerIssues, allLines)
	}
}

// Reproduces the exact real-world scenarios that trigger vertical borders,
// excess blanks, and duplicate content:
//   - In-place shrink (120x24 -> 48x24) on an already-connected session (no reconnect)
//   - Long wrapped lines (> 80 chars) + zsh + primary-screen TUI redraws across resizes
func TestInPlaceResizeAndWrappedTUIRedrawNoBorderBlanksOrDuplicates(t *testing.T) {
	h, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      120,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)

	mac, macCtx := dialTerminalStream(t, srv, token, id, "device=macos&cols=120&rows=24")
	receive(t, macCtx, mac, "ready")
	_ = collectStreamScrollback(t, macCtx, mac)
	send(t, macCtx, mac, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, macCtx, mac, "writer")["writer"].(map[string]any)["leaseEpoch"]

	var liveAll strings.Builder
	readDone := make(chan struct{})
	go func() {
		defer close(readDone)
		for {
			kind, b, err := mac.Read(macCtx)
			if err != nil {
				return
			}
			if kind != websocket.MessageText {
				continue
			}
			var m map[string]any
			if json.Unmarshal(b, &m) != nil {
				continue
			}
			if tpe, _ := m["type"].(string); tpe == "output" || tpe == "scrollback" {
				if enc, _ := m["data"].(string); enc != "" {
					raw, _ := base64.StdEncoding.DecodeString(enc)
					liveAll.Write(raw)
				}
			}
		}
	}()

	// Print wrapped lines (> 80 chars) and Claude-style clear+redraws while repeatedly
	// resizing IN-PLACE (120x24 -> 48x20 -> 120x24 -> 48x20) without reconnecting!
	for round := 1; round <= 3; round++ {
		cmd := fmt.Sprintf("printf 'WRAP_R%d_START_%s_END\\n'\n", round, strings.Repeat("A", 70))
		send(t, macCtx, mac, map[string]any{
			"type":       "input",
			"leaseEpoch": epoch,
			"data":       base64.StdEncoding.EncodeToString([]byte(cmd)),
		})
		time.Sleep(150 * time.Millisecond)

		// In-place shrink 120x24 -> 48x20 (without reconnecting!).
		send(t, macCtx, mac, map[string]any{
			"type": "resize", "force": true, "leaseEpoch": epoch, "cols": 48, "rows": 20,
		})
		time.Sleep(200 * time.Millisecond)

		// Primary-screen TUI-style redraw at 48x20.
		tui := fmt.Sprintf("printf '\\033[2J\\033[3J\\033[HTUI_FRAME_R%d\\n'\n", round)
		send(t, macCtx, mac, map[string]any{
			"type":       "input",
			"leaseEpoch": epoch,
			"data":       base64.StdEncoding.EncodeToString([]byte(tui)),
		})
		time.Sleep(200 * time.Millisecond)

		// In-place grow 48x20 -> 120x24.
		send(t, macCtx, mac, map[string]any{
			"type": "resize", "force": true, "leaseEpoch": epoch, "cols": 120, "rows": 24,
		})
		time.Sleep(350 * time.Millisecond)
	}
	time.Sleep(400 * time.Millisecond)

	stream := h.terminalStream(id)
	stream.mu.Lock()
	var sbLines []string
	for _, line := range stream.compactHistoryLocked() {
		sbLines = append(sbLines, normalizeDisplayLine(line))
	}
	snapBytes, _ := stream.snapshotLocked()
	stream.mu.Unlock()

	_ = mac.Close(websocket.StatusNormalClosure, "")
	<-readDone

	liveRaw := liveAll.String()
	snapRaw := string(snapBytes)
	hasUnicodeVLine := strings.Contains(liveRaw, "│") || strings.Contains(snapRaw, "│")
	hasDecLineDraw := strings.Contains(liveRaw, "\x1b(0") || strings.Contains(snapRaw, "\x1b(0")

	maxConsecBlanks, curBlanks, totalBlanks := 0, 0, 0
	for _, l := range sbLines {
		if l == "" {
			curBlanks++
			totalBlanks++
			if curBlanks > maxConsecBlanks {
				maxConsecBlanks = curBlanks
			}
		} else {
			curBlanks = 0
		}
	}

	t.Logf("INPLACE_DIAG: unicodeVLine=%v decLineDraw=%v sbLines=%d totalBlanks=%d maxConsecBlanks=%d",
		hasUnicodeVLine, hasDecLineDraw, len(sbLines), totalBlanks, maxConsecBlanks)
	if hasUnicodeVLine || hasDecLineDraw {
		idx := strings.Index(liveRaw, "│")
		if idx < 0 {
			idx = strings.Index(liveRaw, "\x1b(0")
		}
		start := max(0, idx-30)
		end := min(len(liveRaw), idx+100)
		t.Errorf("VERTICAL BORDER DETECTED during in-place shrink! unicodeVLine=%v decLineDraw=%v snippet=%q",
			hasUnicodeVLine, hasDecLineDraw, liveRaw[start:end])
	}
	if maxConsecBlanks >= 3 {
		t.Errorf("EXCESS BLANKS DETECTED! maxConsecBlanks=%d totalBlanks=%d sbLines=%q", maxConsecBlanks, totalBlanks, sbLines)
	}
}
