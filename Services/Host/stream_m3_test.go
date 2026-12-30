package main

import (
	"strings"
	"testing"
	"time"
)

func TestStreamIdleSuspensionAndZeroWakeSnapshot(t *testing.T) {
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
	stream := h.ensureTerminalStream(id, 80, 24)
	if stream == nil {
		t.Fatal("expected stream")
	}

	stream.ingest([]byte("hello suspended checkpoint\r\n"))

	// Should NOT suspend while viewers are attached.
	future := time.Now().Add(2 * time.Minute)
	if stream.suspendIfIdle(future, true, false) {
		t.Fatal("should not suspend while viewers are attached")
	}

	// Should suspend once idle >= 60s with zero viewers.
	if !stream.suspendIfIdle(future, false, false) {
		t.Fatal("expected stream to suspend when idle")
	}
	stream.mu.Lock()
	if !stream.suspended || stream.emu != nil || len(stream.suspendedSnapshot) == 0 {
		stream.mu.Unlock()
		t.Fatalf("expected compressed checkpoint with nil emu: suspended=%v emu=%v snapLen=%d",
			stream.suspended, stream.emu != nil, len(stream.suspendedSnapshot))
	}
	// Serving snapshot while suspended must NOT wake emu.
	snap, _ := stream.snapshotLocked()
	stillSuspended := stream.suspended && stream.emu == nil
	stream.mu.Unlock()
	if !stillSuspended {
		t.Fatal("expected zero-wake snapshot serving while suspended")
	}
	if !strings.Contains(string(snap), "hello suspended checkpoint") {
		t.Fatalf("expected checkpoint content in snapshot, got %q", string(snap))
	}

	// New output wakes the emulator transparently and preserves state.
	stream.ingest([]byte("after wake\r\n"))
	stream.mu.Lock()
	woke := !stream.suspended && stream.emu != nil
	snap2, _ := stream.snapshotLocked()
	stream.mu.Unlock()
	if !woke {
		t.Fatal("expected emulator to wake on new output")
	}
	if !strings.Contains(string(snap2), "after wake") {
		t.Fatalf("expected post-wake output in snapshot, got %q", string(snap2))
	}
}

func TestScanTerminalAlerts(t *testing.T) {
	// OSC 9 notification.
	a := scanTerminalAlerts([]byte("done\x1b]9;Build succeeded\x07"))
	if a == nil || a.kind != "notification" || a.body != "Build succeeded" {
		t.Fatalf("unexpected OSC 9 alert: %+v", a)
	}
	// ConEmu progress OSC 9;4;... must be ignored and its BEL terminator must NOT trigger bell.
	if p := scanTerminalAlerts([]byte("\x1b]9;4;1;50\x07")); p != nil {
		t.Fatalf("expected OSC 9;4 progress to be ignored, got %+v", p)
	}
	// OSC 777 notification with title and body.
	a777 := scanTerminalAlerts([]byte("\x1b]777;notify;Claude;Waiting for approval\x1b\\"))
	if a777 == nil || a777.kind != "notification" || a777.title != "Claude" || a777.body != "Waiting for approval" {
		t.Fatalf("unexpected OSC 777 alert: %+v", a777)
	}
	// Non-alert OSC terminated by BEL must NOT trigger standalone bell.
	if title := scanTerminalAlerts([]byte("\x1b]0;Window Title\x07")); title != nil {
		t.Fatalf("OSC 0 title BEL should not trigger bell alert, got %+v", title)
	}
	// Standalone BEL triggers bell.
	bell := scanTerminalAlerts([]byte("ping\x07"))
	if bell == nil || bell.kind != "bell" {
		t.Fatalf("expected standalone bell alert, got %+v", bell)
	}
}
