package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestStreamUTF8TitleLeavesPromptAndSnapshotIntact(t *testing.T) {
	// The second byte of 在 (E5 9C A8) is also the C1 string terminator
	// when it occurs on its own. Codex frequently refreshes this title.
	const title = "macOS端，在terminal中使用Agent时，鼠标的滚轮滚动页面... | tentacle"
	for _, tc := range []struct {
		name, start, end string
		split            bool
	}{
		{"OSC0-BEL", "\x1b]0;", "\a", false},
		{"OSC2-ST-split", "\x1b]2;", "\x1b\\", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			const prompt = "\x1b[?1049h\x1b[10;1H> Ask Codex\x1b[10;3H"
			stream := newTerminalStream(&Host{}, "title", 80, 12, []byte(prompt))
			defer stream.stop()
			stream.mu.Lock()
			before, _ := stream.snapshotLocked()
			stream.mu.Unlock()

			update := []byte(tc.start + title + tc.end)
			for range 3 {
				if tc.split {
					for i := range update {
						stream.ingest(update[i : i+1])
					}
				} else {
					stream.ingest(update)
				}
			}

			stream.mu.Lock()
			defer stream.mu.Unlock()
			if stream.title != title {
				t.Errorf("title truncated to %q", stream.title)
			}
			after, _ := stream.snapshotLocked()
			if !bytes.Equal(before, after) {
				t.Errorf("title changed the screen or cursor: %q", stream.emu.String())
			}
		})
	}
}

func TestStreamRedrawDoesNotStackTheClearedFrame(t *testing.T) {
	h, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)
	conn, ctx := dialTerminalStream(t, srv, token, id, "device=macos&cols=80&rows=24")
	receive(t, ctx, conn, "ready")
	_ = collectStreamScrollback(t, ctx, conn)

	send(t, ctx, conn, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]
	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("seq 1 40; printf 'FRAME_%s\\n' READY\n")),
	})

	type msg struct {
		kind string
		data string
	}
	incoming := make(chan msg, 128)
	readCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		for {
			_, r, err := conn.Reader(readCtx)
			if err != nil {
				return
			}
			var m map[string]any
			if err := json.NewDecoder(r).Decode(&m); err != nil {
				continue
			}
			kind, _ := m["type"].(string)
			encoded, _ := m["data"].(string)
			raw, _ := base64.StdEncoding.DecodeString(encoded)
			incoming <- msg{kind: kind, data: string(raw)}
		}
	}()

	waitLive := func(needle string, timeout time.Duration) string {
		t.Helper()
		var buf strings.Builder
		deadline := time.After(timeout)
		for {
			select {
			case m := <-incoming:
				if m.kind == "output" || m.kind == "scrollback" {
					buf.WriteString(m.data)
				}
				if strings.Contains(buf.String(), needle) {
					return buf.String()
				}
			case <-deadline:
				t.Fatalf("timed out waiting for %q in %q", needle, buf.String())
			}
		}
	}
	waitLive("FRAME_READY", 6*time.Second)

	scrollbackLen := func() int {
		stream := h.terminalStream(id)
		stream.mu.Lock()
		defer stream.mu.Unlock()
		return len(stream.compactHistoryLocked())
	}
	before := scrollbackLen()
	if before < 10 {
		t.Fatalf("expected scrollback after seq, got %d", before)
	}

	// Primary-screen TUI redraw (CSI 2J + CSI 3J + CSI H) now flows directly into
	// cvt.Emulator and viewers with zero tmux consumption or frame stacking.
	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("printf '\\033[2J\\033[3J\\033[HFRESH_%s\\n' FRAME\n")),
	})
	live := waitLive("FRESH_FRAME", 6*time.Second)
	if !strings.Contains(live, "\x1b[3J") {
		t.Fatalf("expected native CSI 3J in live stream, got %q", live)
	}

	after := scrollbackLen()
	stream := h.terminalStream(id)
	stream.mu.Lock()
	snap, _ := stream.snapshotLocked()
	stream.mu.Unlock()
	text := string(snap)
	oldFrame := strings.Count(text, "FRAME_READY")
	fresh := strings.Count(text, "FRESH_FRAME")
	seqLine := strings.Count(text, "\n40")
	if after >= before {
		t.Fatalf("scrollback did not drop after CSI 3J: before=%d after=%d", before, after)
	}
	if oldFrame != 0 || seqLine != 0 || fresh == 0 {
		t.Fatalf("snapshot left a stacked frame: before=%d after=%d old=%d fresh=%d seq40=%d snap=%q", before, after, oldFrame, fresh, seqLine, text)
	}
}

func TestStreamVisibleRedrawWithoutClearHistoryPreservesScrollback(t *testing.T) {
	h, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      80,
		Rows:      12,
		Command:   []string{"/bin/sh", "-c", "exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)
	conn, ctx := dialTerminalStream(t, srv, token, id, "device=macos&cols=80&rows=12")
	receive(t, ctx, conn, "ready")
	_ = collectStreamScrollback(t, ctx, conn)
	send(t, ctx, conn, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]

	type msg struct {
		kind string
		data string
	}
	incoming := make(chan msg, 128)
	readCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		for {
			_, r, err := conn.Reader(readCtx)
			if err != nil {
				return
			}
			var m map[string]any
			if err := json.NewDecoder(r).Decode(&m); err != nil {
				continue
			}
			kind, _ := m["type"].(string)
			encoded, _ := m["data"].(string)
			raw, _ := base64.StdEncoding.DecodeString(encoded)
			incoming <- msg{kind: kind, data: string(raw)}
		}
	}()
	waitLive := func(needle string) {
		t.Helper()
		var buf strings.Builder
		deadline := time.After(6 * time.Second)
		for {
			select {
			case m := <-incoming:
				if m.kind == "output" {
					buf.WriteString(m.data)
				}
				if strings.Contains(buf.String(), needle) {
					return
				}
			case <-deadline:
				t.Fatalf("timed out waiting for %q in %q", needle, buf.String())
			}
		}
	}
	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("seq 1 30; echo SEED_DONE\n")),
	})
	waitLive("SEED_DONE")

	// Three visible-screen redraws without CSI 3J: previous scrollback stays intact.
	for i := 1; i <= 3; i++ {
		payload := "printf '\\033[H\\033[2JREDRAW_" + string(rune('0'+i)) + "\\n'\n"
		send(t, ctx, conn, map[string]any{
			"type":       "input",
			"leaseEpoch": epoch,
			"data":       base64.StdEncoding.EncodeToString([]byte(payload)),
		})
		waitLive("REDRAW_" + string(rune('0'+i)))
	}
	time.Sleep(150 * time.Millisecond)

	stream := h.terminalStream(id)
	stream.mu.Lock()
	snap, _ := stream.snapshotLocked()
	stream.mu.Unlock()
	text := string(snap)
	exact := func(marker string) int {
		n := 0
		for _, line := range strings.Split(text, "\n") {
			plain := ansiEscapePattern.ReplaceAllString(line, "")
			if strings.TrimSpace(plain) == marker {
				n++
			}
		}
		return n
	}
	if exact("REDRAW_1") > 1 || exact("REDRAW_2") > 1 || exact("SEED_DONE") != 1 {
		t.Fatalf("visible redraws stacked or lost scrollback: %q", text)
	}
}

func TestStreamPartialClearKeepsNewHistoryWithoutOldFrame(t *testing.T) {
	h, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      80,
		Rows:      8,
		Command:   []string{"/bin/sh", "-c", "exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)
	conn, ctx := dialTerminalStream(t, srv, token, id, "device=macos&cols=80&rows=8")
	receive(t, ctx, conn, "ready")
	_ = collectStreamScrollback(t, ctx, conn)
	send(t, ctx, conn, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]

	type msg struct {
		kind string
		data string
	}
	incoming := make(chan msg, 256)
	readCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	go func() {
		for {
			_, r, err := conn.Reader(readCtx)
			if err != nil {
				return
			}
			var m map[string]any
			if err := json.NewDecoder(r).Decode(&m); err != nil {
				continue
			}
			kind, _ := m["type"].(string)
			encoded, _ := m["data"].(string)
			raw, _ := base64.StdEncoding.DecodeString(encoded)
			incoming <- msg{kind: kind, data: string(raw)}
		}
	}()

	var live strings.Builder
	waitLive := func(needle string) {
		t.Helper()
		deadline := time.After(6 * time.Second)
		for {
			if strings.Contains(live.String(), needle) {
				return
			}
			select {
			case m := <-incoming:
				if m.kind == "output" || m.kind == "scrollback" {
					live.WriteString(m.data)
				}
			case <-deadline:
				t.Fatalf("timed out waiting for %q in %q", needle, live.String())
			}
		}
	}

	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("printf 'OLD_%02d\\n' $(seq 1 30)\n")),
	})
	waitLive("OLD_30")
	live.Reset()

	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("printf '\\033[2J\\033[3J\\033[H'; printf 'NEW_%02d\\n' $(seq 1 28)\n")),
	})
	waitLive("NEW_28")

	shown := live.String()
	stream := h.terminalStream(id)
	stream.mu.Lock()
	rawSnap, _ := stream.snapshotLocked()
	joined := strings.Join(stream.compactHistoryLocked(), "\n")
	stream.mu.Unlock()
	snap := string(rawSnap)

	if !strings.Contains(shown, "\x1b[3J") || strings.Contains(shown, "OLD_02") || !strings.Contains(shown, "NEW_01") {
		t.Fatalf("live stream missed CSI 3J or kept stale frame: %q", shown)
	}
	if strings.Count(joined, "NEW_01") != 1 || strings.Contains(joined, "OLD_02") || !strings.Contains(snap, "NEW_28") {
		t.Fatalf("emulator scrollback = %q snap=%q", joined, snap)
	}
}

func TestMobileResizePreservesCompletedRows(t *testing.T) {
	const output = "X4151:ShellB user$ echo ReadyShellB\r\nReadyShellB\r\n12345678901234567890123456中文tail\r\n$ "
	for _, height := range []int{3, 16} {
		s := newTerminalStream(&Host{}, "reflow", 90, 16, []byte(output))
		defer s.stop()
		s.applyResize(27, height)
		s.applyResize(74, 16)
		s.ingest([]byte("ok"))
		history, _, _ := s.plainTextLines(40)
		if got := strings.Join(history, ""); got != strings.ReplaceAll(output, "\r\n", "")+"ok" {
			t.Fatalf("rows=%d: lost or duplicated output: %q", height, history)
		}
	}
}

func TestStreamJournalEvictionReleasesPayload(t *testing.T) {
	s := newTerminalStream(&Host{}, "evict", 80, 24, nil)
	defer s.stop()
	// Keep spare capacity so append doesn't replace the backing array.
	const chunks = maxStreamJournalBytes / maxStreamOutputChunkBytes
	backing := make([]streamJournalChunk, chunks, chunks+1)
	payload := make([]byte, maxStreamOutputChunkBytes)
	for i := range backing {
		backing[i] = streamJournalChunk{seq: uint64(i + 1), data: payload}
	}
	s.journal, s.journalAt, s.seq = backing, maxStreamJournalBytes, chunks

	s.ingest([]byte("new"))
	if backing[0].data != nil {
		t.Fatal("evicted payload retained by journal backing array")
	}
	if len(s.journal) != chunks || s.journalMinSeq != 2 || s.journalAt != maxStreamJournalBytes-maxStreamOutputChunkBytes+3 ||
		s.journal[0].seq != 2 || !bytes.Equal(s.journal[0].data, payload) || string(s.journal[chunks-1].data) != "new" {
		t.Fatal("eviction changed the retained replay sequence")
	}
}

func TestColdRevivePreservesCheckpointAcrossViewportChanges(t *testing.T) {
	const line = "12345678901234567890123456中文tail"
	for _, tc := range []struct {
		name       string
		cols, rows int
		suffix     string
	}{
		{"short", 80, 5, "last"},
		{"narrow", 27, 16, "last"},
		{"both", 27, 5, line},
		{"wide", 110, 30, "last"},
		{"one-line", 27, 8, line},
	} {
		t.Run(tc.name, func(t *testing.T) {
			input := strings.Repeat(line+"\r\n", 12) + tc.suffix
			if tc.name == "one-line" {
				input = tc.suffix
			}
			src := newTerminalStream(&Host{}, "source", 80, 16, []byte(input))
			defer src.stop()
			s := newSuspendedTerminalStream(&Host{}, "restored", 80, 16, src.exportCheckpoint(), time.Time{})
			defer s.stop()
			s.prepareForColdRevive(tc.cols, tc.rows, time.Time{})
			s.ingest([]byte("$ NEW"))
			check := func(stream *terminalStream) {
				t.Helper()
				history, _, _ := stream.plainTextLines(200)
				got := strings.Join(history, "")
				if !strings.HasPrefix(got, strings.ReplaceAll(input, "\r\n", "")) || strings.Count(got, "Session restored") != 1 || !strings.HasSuffix(got, "$ NEW") {
					t.Fatalf("lost history or misplaced prompt: %q", got)
				}
			}
			check(s)
			replay := newSuspendedTerminalStream(&Host{}, "next", tc.cols, tc.rows, s.exportCheckpoint(), time.Time{})
			defer replay.stop()
			check(replay)
		})
	}
}

func TestResizeAloneInvalidatesPeriodicCheckpoint(t *testing.T) {
	s := newTerminalStream(&Host{}, "grid", 100, 32, nil)
	defer s.stop()
	s.ingest([]byte("first\r\nlast"))
	_, before, dirty := s.exportCheckpointIfDirty()
	if !dirty {
		t.Fatal("expected initial content")
	}
	s.applyResize(58, 19)
	// The older write may finish after the resize.
	s.markCheckpointed(before, time.Now())
	data, after, dirty := s.exportCheckpointIfDirty()
	if !dirty || after <= before || len(data) == 0 {
		t.Fatal("resized snapshot was skipped")
	}
	s.markCheckpointed(after, time.Now())
	if _, _, dirty := s.exportCheckpointIfDirty(); dirty {
		t.Fatal("unchanged snapshot rewritten")
	}
	restored := newSuspendedTerminalStream(&Host{}, "grid", 58, 19, data, time.Now())
	defer restored.stop()
	if _, _, dirty := restored.exportCheckpointIfDirty(); dirty {
		t.Fatal("unopened snapshot rewritten")
	}
}

func TestRestoreDividerFitsPhoneAndDesktop(t *testing.T) {
	stamp := time.Date(2026, 12, 25, 10, 30, 0, 0, time.Local)
	for cols := 1; cols <= 120; cols++ {
		line := restoreDivider(cols, stamp)
		if len([]rune(line)) > cols || len(line) == 0 {
			t.Fatalf("%d columns: %q", cols, line)
		}
		if cols >= 16 && !strings.Contains(line, "Session restored") {
			t.Fatalf("missing label at %d: %q", cols, line)
		}
		if cols >= 35 && !strings.Contains(line, "2026-12-25 10:30") {
			t.Fatalf("missing timestamp at %d: %q", cols, line)
		}
	}
}
