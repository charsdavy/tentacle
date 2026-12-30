package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestBinaryFrameZlibRoundTripAndQueryRescue(t *testing.T) {
	// Small payload stays uncompressed.
	small := []byte("hello world")
	encodedSmall := encodeBinaryFrame(binOpOutput, 42, small, true)
	if encodedSmall[2]&binFlagZlib != 0 {
		t.Fatalf("small payload should not be compressed")
	}
	op, seq, decoded, err := decodeBinaryFrame(encodedSmall)
	if err != nil || op != binOpOutput || seq != 42 || !bytes.Equal(decoded, small) {
		t.Fatalf("small roundtrip failed: op=%d seq=%d err=%v", op, seq, err)
	}

	// Repetitive >= 1 KiB payload gets zlib-compressed and shrinks drastically.
	large := bytes.Repeat([]byte("ANSI terminal output line 1234567890\r\n"), 200)
	encodedLarge := encodeBinaryFrame(binOpOutput, 99, large, true)
	if encodedLarge[2]&binFlagZlib == 0 {
		t.Fatalf("expected large repetitive payload to be zlib compressed")
	}
	if len(encodedLarge) >= len(large)/2 {
		t.Fatalf("expected strong compression: raw=%d encoded=%d", len(large), len(encodedLarge))
	}
	op, seq, decoded, err = decodeBinaryFrame(encodedLarge)
	if err != nil || op != binOpOutput || seq != 99 || !bytes.Equal(decoded, large) {
		t.Fatalf("large roundtrip failed: op=%d seq=%d len=%d err=%v", op, seq, len(decoded), err)
	}

	// Query rescue extracts OSC 11, DA1, CPR from dropped flood output.
	flood := []byte("noise\x1b]11;?\x07more noise\x1b[6nend\x1b[c")
	rescued := appendRescuedQueries(nil, flood)
	want := []byte("\x1b]11;?\x07\x1b[6n\x1b[c")
	if !bytes.Equal(rescued, want) {
		t.Fatalf("rescued=%q want=%q", rescued, want)
	}
}

func TestLayoutDriverDesktopRestoreHoldAndSoftLeave(t *testing.T) {
	_, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      120,
		Rows:      36,
		Command:   []string{"/bin/sh", "-c", "exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)

	// Desktop connects at 120x36.
	mac, macCtx := dialTerminalStream(t, srv, token, id, "device=macos&cols=120&rows=36")
	macReady := receive(t, macCtx, mac, "ready")
	if macReady["layoutDriver"] != layoutDriverDesktop {
		t.Fatalf("expected desktop driver, got %v", macReady["layoutDriver"])
	}
	_ = collectStreamScrollback(t, macCtx, mac)

	// iPhone connects with fit=1 at 48x30 -> takes mobile layout driver.
	ios1, iosCtx1 := dialTerminalStream(t, srv, token, id, "device=ios&deviceName=iPhone&cols=48&rows=30&fit=1&intent=user")
	iosReady := receive(t, iosCtx1, ios1, "ready")
	if iosReady["layoutDriver"] != layoutDriverMobile || iosReady["driverDevice"] != "iPhone" {
		t.Fatalf("expected mobile driver iPhone, got %v", iosReady)
	}
	if int(iosReady["cols"].(float64)) != 48 {
		t.Fatalf("expected cols=48, got %v", iosReady["cols"])
	}

	// Desktop receives the mobile-driven resized notification (48x30, mobile).
	mobileResized := receive(t, macCtx, mac, "resized")
	if mobileResized["layoutDriver"] != layoutDriverMobile || int(mobileResized["cols"].(float64)) != 48 {
		t.Fatalf("expected mac to see mobile resized at 48, got %v", mobileResized)
	}

	// Passive desktop viewport/baseline update must NOT hijack tmux back while parked.
	send(t, macCtx, mac, map[string]any{"type": "desktop.baseline", "cols": 140, "rows": 40})
	time.Sleep(50 * time.Millisecond)

	// Desktop explicitly reclaims (force: true) -> enters desktop-restore-hold.
	send(t, macCtx, mac, map[string]any{"type": "viewport", "force": true, "cols": 140, "rows": 40})
	reclaimed := receive(t, macCtx, mac, "resized")
	if reclaimed["layoutDriver"] != layoutDriverDesktopRestoreHold || int(reclaimed["cols"].(float64)) != 140 {
		t.Fatalf("expected desktop-restore-hold at 140, got %v", reclaimed)
	}

	// Passive mobile reconnect (intent=reconnect) MUST NOT shrink desktop back to 48!
	ios2, iosCtx2 := dialTerminalStream(t, srv, token, id, "device=ios&cols=48&rows=30&fit=1&intent=reconnect")
	iosReady2 := receive(t, iosCtx2, ios2, "ready")
	if int(iosReady2["cols"].(float64)) != 140 || iosReady2["layoutDriver"] != layoutDriverDesktopRestoreHold {
		t.Fatalf("passive mobile reconnect hijacked desktop-restore-hold: %v", iosReady2)
	}

	// Close both iOS viewers -> after soft-leave grace (250ms), driver returns to desktop.
	_ = ios1.Close(websocket.StatusNormalClosure, "")
	_ = ios2.Close(websocket.StatusNormalClosure, "")
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		msg := receive(t, macCtx, mac, "session.layout")
		if msg["layoutDriver"] == layoutDriverDesktop {
			return
		}
	}
	t.Fatal("expected layoutDriver to return to desktop after mobile soft-leave")
}

func TestBinaryStreamDirectInputAndAckFlowControl(t *testing.T) {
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

	conn, ctx := dialTerminalStream(t, srv, token, id, "device=macos&cols=80&rows=24&binary=1&flow=1")
	// Verify ready advertises binary & flow, and viewer has NO redundant per-viewer PTY.
	var ready map[string]any
	for {
		kind, b, err := conn.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if kind != websocket.MessageText {
			continue
		}
		if json.Unmarshal(b, &ready) == nil && ready["type"] == "ready" {
			break
		}
	}
	if ready["binary"] != true || ready["flow"] != true {
		t.Fatalf("expected binary=true and flow=true in ready: %v", ready)
	}

	// Confirm viewer is attached directly to the session's single terminalStream.
	h.mu.Lock()
	for _, v := range h.viewers[id] {
		if v.stream == nil {
			h.mu.Unlock()
			t.Fatal("expected viewer to attach to single-source terminalStream")
		}
	}
	h.mu.Unlock()

	// Drain initial binary snapshot chunk(s).
	for {
		kind, b, err := conn.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if kind != websocket.MessageBinary {
			continue
		}
		op, _, payload, err := decodeBinaryFrame(b)
		if err != nil {
			t.Fatalf("decode binary snapshot: %v", err)
		}
		if op == binOpSnapshotChunk {
			metaLen := binary.BigEndian.Uint32(payload[0:4])
			var meta binarySnapshotMeta
			if err := json.Unmarshal(payload[4:4+metaLen], &meta); err != nil {
				t.Fatalf("decode snapshot meta: %v", err)
			}
			if !meta.More {
				break
			}
		}
	}

	// Acquire writer and send binary input directly to shared stream PTY.
	send(t, ctx, conn, map[string]any{"type": "writer.acquire"})
	var writerEpoch uint64
	for {
		kind, b, err := conn.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if kind != websocket.MessageText {
			continue
		}
		var m map[string]any
		if json.Unmarshal(b, &m) == nil && m["type"] == "writer" {
			writerEpoch = uint64(m["writer"].(map[string]any)["leaseEpoch"].(float64))
			break
		}
	}

	cmdBytes := []byte("echo BINARY_DIRECT_OK\n")
	inPayload := make([]byte, 8+len(cmdBytes))
	binary.BigEndian.PutUint64(inPayload[0:8], writerEpoch)
	copy(inPayload[8:], cmdBytes)
	if err := conn.Write(ctx, websocket.MessageBinary, encodeBinaryFrame(binOpInput, 0, inPayload, false)); err != nil {
		t.Fatal(err)
	}

	var out strings.Builder
	deadline := time.Now().Add(6 * time.Second)
	for time.Now().Before(deadline) {
		kind, b, err := conn.Read(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if kind != websocket.MessageBinary {
			continue
		}
		op, seq, payload, err := decodeBinaryFrame(b)
		if err != nil {
			t.Fatalf("decode output frame: %v", err)
		}
		if op == binOpOutput {
			out.Write(payload)
			// Send binary Ack back to host.
			ackPayload := make([]byte, 4)
			binary.BigEndian.PutUint32(ackPayload, uint32(len(payload)))
			_ = conn.Write(ctx, websocket.MessageBinary, encodeBinaryFrame(binOpAck, seq, ackPayload, false))
			if strings.Contains(out.String(), "BINARY_DIRECT_OK") {
				return
			}
		}
	}
	t.Fatalf("timed out waiting for BINARY_DIRECT_OK, got %q", out.String())
}

func TestMobilePooledPanesYieldToActiveDeviceThenDesktop(t *testing.T) {
	h, srv, token := fixtureWithMonitor(t, false)
	id := newSession(t, srv, token)
	mac, mc := dialTerminalStream(t, srv, token, id, "device=macos&cols=124&rows=38")
	receive(t, mc, mac, "ready")
	send(t, mc, mac, map[string]any{"type": "viewport", "force": true, "cols": 124, "rows": 38})
	send(t, mc, mac, map[string]any{"type": "ping", "nonce": "fence"})
	receive(t, mc, mac, "pong")
	pad, pc := dialTerminalStream(t, srv, token, id, "device=ios&deviceName=iPad&cols=74&rows=26&fit=1")
	receive(t, pc, pad, "ready")
	phone, fc := dialTerminalStream(t, srv, token, id, "device=ios&deviceName=iPhone&cols=47&rows=23&fit=1")
	receive(t, fc, phone, "ready")
	check := func(want string, cols, rows int) {
		t.Helper()
		h.mu.Lock()
		defer h.mu.Unlock()
		s, ls := h.db.Sessions[id], h.layoutLocked(id)
		if ls.driverDevice != want || s.Cols != cols || s.Rows != rows {
			t.Fatalf("driver %q grid %dx%d, want %q %dx%d", ls.driverDevice, s.Cols, s.Rows, want, cols, rows)
		}
	}
	check("iPhone", 47, 23)
	send(t, fc, phone, map[string]any{"type": "viewport", "cols": 47, "rows": 23})
	send(t, fc, phone, map[string]any{"type": "ping", "nonce": "fence"})
	receive(t, fc, phone, "pong")
	check("iPad", 74, 26)
	send(t, pc, pad, map[string]any{"type": "viewport", "cols": 74, "rows": 26})
	send(t, pc, pad, map[string]any{"type": "ping", "nonce": "fence"})
	receive(t, pc, pad, "pong")
	check("", 124, 38)
}
