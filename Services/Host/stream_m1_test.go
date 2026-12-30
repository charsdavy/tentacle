package main

import (
	"fmt"
	"sync"
	"testing"
	"time"
)

func TestStreamResumeInvalidatesOnGridSizeAndCoverageEpochChange(t *testing.T) {
	_, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      100,
		Rows:      30,
		Command:   []string{"/bin/sh", "-c", "exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)

	// Initial desktop attach.
	conn1, ctx1 := dialTerminalStream(t, srv, token, id, "device=macos&cols=100&rows=30")
	ready1 := receive(t, ctx1, conn1, "ready")
	_ = collectStreamScrollback(t, ctx1, conn1)
	streamToken, _ := ready1["streamToken"].(string)
	coverageEpoch := uint64(ready1["coverageEpoch"].(float64))
	seq := uint64(ready1["sequence"].(float64))
	if streamToken == "" || coverageEpoch == 0 {
		t.Fatalf("expected streamToken and coverageEpoch in ready: %v", ready1)
	}
	if seq == 0 {
		seq = 1
	}

	// Resize session via desktop writer so grid dimensions and coverageEpoch advance.
	send(t, ctx1, conn1, map[string]any{"type": "writer.acquire"})
	writerEpoch := receive(t, ctx1, conn1, "writer")["writer"].(map[string]any)["leaseEpoch"]
	send(t, ctx1, conn1, map[string]any{
		"type":       "resize",
		"leaseEpoch": writerEpoch,
		"cols":       120,
		"rows":       36,
	})
	resized := receive(t, ctx1, conn1, "resized")
	if int(resized["cols"].(float64)) != 120 || int(resized["rows"].(float64)) != 36 {
		t.Fatalf("unexpected resized event: %v", resized)
	}
	// Give serialized resize worker a brief moment to apply.
	time.Sleep(50 * time.Millisecond)

	// Reconnect claiming old dimensions and old coverageEpoch must NOT delta-resume.
	query := fmt.Sprintf("device=macos&cols=120&rows=36&resume=%s&sequence=%d&resumeEpoch=%d&resumeCols=100&resumeRows=30",
		streamToken, seq, coverageEpoch)
	conn2, ctx2 := dialTerminalStream(t, srv, token, id, query)
	ready2 := receive(t, ctx2, conn2, "ready")
	if resumed, _ := ready2["resumed"].(bool); resumed {
		t.Fatalf("expected resumed=false after grid resize, got ready=%v", ready2)
	}
	newCoverage := uint64(ready2["coverageEpoch"].(float64))
	if newCoverage <= coverageEpoch {
		t.Fatalf("expected coverageEpoch to advance: before=%d after=%d", coverageEpoch, newCoverage)
	}
}

func TestStreamResizeSerializedFinalDimensions(t *testing.T) {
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

	var wg sync.WaitGroup
	for i := 0; i < 20; i++ {
		cols := 60 + i
		rows := 20 + (i % 10)
		wg.Add(1)
		go func(c, r int) {
			defer wg.Done()
			stream.enqueueResize(c, r)
		}(cols, rows)
	}
	wg.Wait()
	// Enqueue one authoritative final size after the burst.
	stream.enqueueResize(132, 42)

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		c, r := stream.snapshotDimensions()
		if c == 132 && r == 42 {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	c, r := stream.snapshotDimensions()
	t.Fatalf("expected final serialized dimensions 132x42, got %dx%d", c, r)
}

func TestFirstDesktopSnapshotMatchesPaneAndRespectsActiveDriver(t *testing.T) {
	_, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(), Cwd: t.TempDir(), Cols: 120, Rows: 36,
		Command: []string{"/bin/sh", "-i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)
	attach := func(query, driver string, cols, rows float64) {
		t.Helper()
		c, ctx := dialTerminalStream(t, srv, token, id, query)
		ready := receive(t, ctx, c, "ready")
		if ready["layoutDriver"] != driver || ready["cols"] != cols || ready["rows"] != rows {
			t.Fatalf("unexpected driver or PTY grid: %v", ready)
		}
		frame := receive(t, ctx, c, "scrollback")
		if frame["snapshotCols"] != cols || frame["snapshotRows"] != rows {
			t.Fatalf("snapshot %vx%v, want %vx%v", frame["snapshotCols"], frame["snapshotRows"], cols, rows)
		}
	}
	attach("device=macos&cols=58&rows=19", layoutDriverDesktop, 58, 19)
	attach("device=ios&cols=32&rows=13&fit=0", layoutDriverDesktop, 58, 19)
	attach("device=macos&cols=140&rows=40", layoutDriverDesktop, 58, 19)
	attach("device=ios&cols=43&rows=15&fit=1", layoutDriverMobile, 43, 15)
	attach("device=macos&cols=120&rows=36&intent=reconnect", layoutDriverMobile, 43, 15)
}
