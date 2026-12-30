package main

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"
)

// Scratch measurement: Claude-style clear + full rewrite while a viewer is attached.
func TestZZDebugClearRedrawCost(t *testing.T) {
	h, srv, token := fixture(t)
	dir := t.TempDir()
	script := dir + "/redraw.sh"
	_ = os.WriteFile(script, []byte(fmt.Sprintf(`i=0
while [ $i -lt 4 ]; do
  printf '\033[2J\033[3J\033[H'
  seq -f 'static transcript line %%g with some padding text to look real' 1 15000
  i=$((i+1))
  sleep 0.3
done
echo REDRAW_DONE
`)), 0o755)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(), Cwd: dir, Cols: 120, Rows: 40,
		Command: []string{"/bin/sh", "-c", "exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)
	conn, ctx := dialTerminalStream(t, srv, token, id, "device=macos&cols=120&rows=40")
	// Verify with the strict 1 MiB limit that large clear/redraw frames stay chunked.
	conn.SetReadLimit(1 << 20)
	receive(t, ctx, conn, "ready")
	_ = collectStreamScrollback(t, ctx, conn)

	start := time.Now()
	if err := h.testWriteSession(id, []byte("sh "+script+"\n")); err != nil {
		t.Fatal(err)
	}
	total, clearFrames, maxChunk := 0, 0, 0
	var tail string
	deadline := time.Now().Add(60 * time.Second)
	for time.Now().Before(deadline) {
		_, r, err := conn.Reader(ctx)
		if err != nil {
			t.Fatalf("read frame: %v", err)
		}
		var m map[string]any
		if err := json.NewDecoder(r).Decode(&m); err != nil {
			t.Fatalf("decode frame: %v", err)
		}
		kind, _ := m["type"].(string)
		if kind != "output" && kind != "scrollback" {
			continue
		}
		encoded, _ := m["data"].(string)
		part, _ := base64.StdEncoding.DecodeString(encoded)
		total += len(part)
		maxChunk = max(maxChunk, len(part))
		if strings.HasPrefix(string(part), "\x1b[3J") {
			clearFrames++
		}
		tail = (tail + string(part))
		if len(tail) > 64 {
			tail = tail[len(tail)-64:]
		}
		if strings.Contains(tail, "REDRAW_DONE") {
			break
		}
	}
	if maxChunk > maxStreamOutputChunkBytes {
		t.Fatalf("frame exceeded chunk limit: maxChunk=%d > %d", maxChunk, maxStreamOutputChunkBytes)
	}
	t.Logf("elapsed=%v output bytes=%d prepared 3J frames=%d max chunk=%d", time.Since(start), total, clearFrames, maxChunk)
}
