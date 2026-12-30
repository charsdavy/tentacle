package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

type testClient struct {
	t      *testing.T
	conn   net.Conn
	nextID uint64
	mu     sync.Mutex

	respCh chan cmdResponse
	dataCh chan struct {
		ptyID  uint32
		fgPgid int
		data   []byte
	}
	evtCh  chan asyncEvent
	doneCh chan struct{}
}

func dialTestClient(t *testing.T, sock string) *testClient {
	t.Helper()
	conn, err := net.DialTimeout("unix", sock, 2*time.Second)
	if err != nil {
		t.Fatalf("dial %s: %v", sock, err)
	}
	c := &testClient{
		t:      t,
		conn:   conn,
		respCh: make(chan cmdResponse, 64),
		dataCh: make(chan struct {
			ptyID  uint32
			fgPgid int
			data   []byte
		}, 512),
		evtCh:  make(chan asyncEvent, 64),
		doneCh: make(chan struct{}),
	}
	go c.readLoop()
	return c
}

func (c *testClient) readLoop() {
	defer close(c.doneCh)
	for {
		kind, payload, err := readFrame(c.conn)
		if err != nil {
			return
		}
		switch kind {
		case kindEvtData:
			if len(payload) < 8 {
				continue
			}
			ptyID := binary.BigEndian.Uint32(payload[0:4])
			fgPgid := int(int32(binary.BigEndian.Uint32(payload[4:8])))
			chunk := append([]byte(nil), payload[8:]...)
			c.dataCh <- struct {
				ptyID  uint32
				fgPgid int
				data   []byte
			}{ptyID: ptyID, fgPgid: fgPgid, data: chunk}
		case kindEvtJSON:
			var probe struct {
				ID    uint64 `json:"id"`
				Event string `json:"event"`
			}
			_ = json.Unmarshal(payload, &probe)
			if probe.Event != "" {
				var ev asyncEvent
				_ = json.Unmarshal(payload, &ev)
				c.evtCh <- ev
			} else {
				var resp cmdResponse
				_ = json.Unmarshal(payload, &resp)
				c.respCh <- resp
			}
		}
	}
}

func (c *testClient) Call(req cmdRequest) cmdResponse {
	c.t.Helper()
	c.mu.Lock()
	c.nextID++
	req.ID = c.nextID
	raw, err := encodeJSONFrame(req)
	if err != nil {
		c.mu.Unlock()
		c.t.Fatalf("encode req: %v", err)
	}
	if err := writeFrame(c.conn, kindCmdJSON, raw); err != nil {
		c.mu.Unlock()
		c.t.Fatalf("write req: %v", err)
	}
	c.mu.Unlock()

	select {
	case resp := <-c.respCh:
		if resp.ID != req.ID {
			c.t.Fatalf("expected resp id %d, got %d", req.ID, resp.ID)
		}
		return resp
	case <-time.After(5 * time.Second):
		c.t.Fatalf("timeout waiting for response to op=%s", req.Op)
		return cmdResponse{}
	}
}

func (c *testClient) WritePty(ptyID uint32, data []byte) {
	c.t.Helper()
	payload := make([]byte, 4+len(data))
	binary.BigEndian.PutUint32(payload[0:4], ptyID)
	copy(payload[4:], data)
	c.mu.Lock()
	err := writeFrame(c.conn, kindCmdWrite, payload)
	c.mu.Unlock()
	if err != nil {
		c.t.Fatalf("write pty: %v", err)
	}
}

func (c *testClient) WaitOutputContains(ptyID uint32, substr string, timeout time.Duration) string {
	c.t.Helper()
	deadline := time.After(timeout)
	var buf bytes.Buffer
	for {
		if strings.Contains(buf.String(), substr) {
			return buf.String()
		}
		select {
		case item := <-c.dataCh:
			if item.ptyID == ptyID {
				buf.Write(item.data)
			}
		case <-deadline:
			c.t.Fatalf("timeout waiting for %q in pty %d; got %q", substr, ptyID, buf.String())
		}
	}
}

func (c *testClient) Close() {
	_ = c.conn.Close()
	<-c.doneCh
}

func startTestServer(t *testing.T) (*ptyHostServer, string, string) {
	t.Helper()
	// Keep temp dir short so macOS Unix sun_path stays well under 104 bytes.
	dir, err := os.MkdirTemp("/tmp", "tph-*")
	if err != nil {
		t.Fatalf("mkdirtemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })

	sock := filepath.Join(dir, "pty.sock")
	tokFile := filepath.Join(dir, "pty.token")
	pidFile := filepath.Join(dir, "pty.pid")

	srv, err := newPtyHostServer(serverConfig{
		ListenPath:  sock,
		TokenFile:   tokFile,
		PidFile:     pidFile,
		IdleTimeout: 30 * time.Second,
	})
	if err != nil {
		t.Fatalf("newPtyHostServer: %v", err)
	}

	errCh := make(chan error, 1)
	go func() { errCh <- srv.RunUnix() }()

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if probeLiveSocket(sock) {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if !probeLiveSocket(sock) {
		t.Fatalf("pty-host socket %s did not become ready", sock)
	}

	rawTok, err := os.ReadFile(tokFile)
	if err != nil {
		t.Fatalf("read token file: %v", err)
	}
	t.Cleanup(func() {
		srv.triggerShutdown()
		select {
		case <-errCh:
		case <-time.After(3 * time.Second):
		}
	})
	return srv, sock, strings.TrimSpace(string(rawTok))
}

func TestWireFrameRoundTrip(t *testing.T) {
	var buf bytes.Buffer
	payload := encodeEvtData(42, 999, []byte("hello-pty"))
	if err := writeFrame(&buf, kindEvtData, payload); err != nil {
		t.Fatalf("writeFrame: %v", err)
	}
	kind, got, err := readFrame(&buf)
	if err != nil {
		t.Fatalf("readFrame: %v", err)
	}
	if kind != kindEvtData {
		t.Fatalf("kind mismatch: %d", kind)
	}
	if !bytes.Equal(got, payload) {
		t.Fatalf("payload mismatch")
	}

	// Oversized frame header must be rejected cleanly.
	var bad [5]byte
	binary.BigEndian.PutUint32(bad[0:4], maxFramePayload+1)
	bad[4] = kindCmdWrite
	if _, _, err := readFrame(bytes.NewReader(bad[:])); err == nil {
		t.Fatalf("expected oversized frame error")
	}
}

func TestUnixServerAuthAndLifecycle(t *testing.T) {
	_, sock, token := startTestServer(t)

	// Invalid token must be rejected.
	bad := dialTestClient(t, sock)
	resp := bad.Call(cmdRequest{Op: "hello", Token: "wrong-token"})
	if resp.OK {
		t.Fatalf("expected invalid token rejection")
	}
	bad.Close()

	// Valid token connects and spawns a shell.
	c := dialTestClient(t, sock)
	defer c.Close()

	hello := c.Call(cmdRequest{Op: "hello", Token: token})
	if !hello.OK || hello.Protocol != protocolVersion {
		t.Fatalf("hello failed: %+v", hello)
	}

	// Ensure TMUX env vars are stripped even if present in parent.
	t.Setenv("TMUX", "/tmp/fake,123,0")
	t.Setenv("TMUX_PANE", "%9")

	spawn := c.Call(cmdRequest{
		Op:         "spawn",
		SessionKey: "sess-1",
		Argv:       []string{"/bin/sh"},
		Cwd:        "/tmp",
		Cols:       90,
		Rows:       30,
	})
	if !spawn.OK || spawn.PtyID == 0 || spawn.ChildPid <= 0 {
		t.Fatalf("spawn failed: %+v", spawn)
	}

	// Wait for the shell to regain the foreground after stty before resizing.
	// Split the prompt so the echoed command cannot satisfy the barrier.
	c.WritePty(spawn.PtyID, []byte("PS1='PTY-''READY> '; printf 'TMUX=[%s] SIZE=' \"$TMUX\"; stty size\n"))
	out := c.WaitOutputContains(spawn.PtyID, "PTY-READY> ", 3*time.Second)
	if !strings.Contains(out, "TMUX=[]") || !strings.Contains(out, "30 90") {
		t.Fatalf("expected TMUX stripped and initial tty size, got: %q", out)
	}

	// Resize and verify SIGWINCH / TIOCGWINSZ updates child tty size.
	res := c.Call(cmdRequest{Op: "resize", PtyID: spawn.PtyID, Cols: 112, Rows: 41})
	if !res.OK {
		t.Fatalf("resize failed: %+v", res)
	}
	c.WritePty(spawn.PtyID, []byte("stty size\n"))
	c.WaitOutputContains(spawn.PtyID, "41 112", 3*time.Second)

	// Inspect & List should reflect updated dimensions and alive=true.
	insp := c.Call(cmdRequest{Op: "inspect", PtyID: spawn.PtyID})
	if !insp.OK || insp.Session == nil || !insp.Session.Alive || insp.Session.Cols != 112 || insp.Session.Rows != 41 {
		t.Fatalf("unexpected inspect: %+v", insp)
	}
	lst := c.Call(cmdRequest{Op: "list"})
	if !lst.OK || len(lst.Sessions) != 1 || lst.Sessions[0].SessionKey != "sess-1" {
		t.Fatalf("unexpected list: %+v", lst)
	}

	// Dispose cleanly terminates child.
	disp := c.Call(cmdRequest{Op: "dispose", PtyID: spawn.PtyID, GraceMs: 200})
	if !disp.OK {
		t.Fatalf("dispose failed: %+v", disp)
	}
	lst2 := c.Call(cmdRequest{Op: "list"})
	if len(lst2.Sessions) != 0 {
		t.Fatalf("expected 0 sessions after dispose, got %d", len(lst2.Sessions))
	}
}

func TestLiveHandoverZeroLoss(t *testing.T) {
	_, sock, token := startTestServer(t)

	c1 := dialTestClient(t, sock)
	if resp := c1.Call(cmdRequest{Op: "hello", Token: token}); !resp.OK {
		t.Fatalf("c1 hello: %+v", resp)
	}
	spawn := c1.Call(cmdRequest{
		Op:         "spawn",
		SessionKey: "handover-sess",
		Argv:       []string{"/bin/sh"},
		Cols:       80,
		Rows:       24,
	})
	if !spawn.OK {
		t.Fatalf("spawn: %+v", spawn)
	}

	c1.WritePty(spawn.PtyID, []byte("echo BEFORE_HANDOVER\n"))
	c1.WaitOutputContains(spawn.PtyID, "BEFORE_HANDOVER", 3*time.Second)

	// Trigger handover freeze on c1, then emit output while buffered.
	if resp := c1.Call(cmdRequest{Op: "prepareHandover"}); !resp.OK {
		t.Fatalf("prepareHandover: %+v", resp)
	}
	c1.WritePty(spawn.PtyID, []byte("for i in 1 2 3 4 5; do echo DURING_HANDOVER_$i; done; exit 7\n"))
	time.Sleep(150 * time.Millisecond)

	// New controller claims ownership with startBuffered=true.
	c2 := dialTestClient(t, sock)
	defer c2.Close()

	h2 := c2.Call(cmdRequest{
		Op:              "hello",
		Token:           token,
		ClaimController: true,
		StartBuffered:   true,
	})
	if !h2.OK || len(h2.Sessions) != 1 || h2.Sessions[0].PtyID != spawn.PtyID {
		t.Fatalf("c2 hello: %+v", h2)
	}

	// Old controller should be evicted automatically.
	select {
	case <-c1.doneCh:
	case <-time.After(2 * time.Second):
		t.Fatalf("expected c1 to be disconnected after claimController")
	}

	// Resume stream on c2 and assert every single buffered line + exit code 7 arrive!
	res := c2.Call(cmdRequest{Op: "resumeStream"})
	if !res.OK || res.Truncated {
		t.Fatalf("resumeStream: %+v", res)
	}

	out := c2.WaitOutputContains(spawn.PtyID, "DURING_HANDOVER_5", 3*time.Second)
	for i := 1; i <= 5; i++ {
		want := fmt.Sprintf("DURING_HANDOVER_%d", i)
		if !strings.Contains(out, want) {
			t.Fatalf("missing %s in handover replay: %q", want, out)
		}
	}

	select {
	case ev := <-c2.evtCh:
		if ev.Event != "exit" || ev.PtyID != spawn.PtyID || ev.ExitCode != 7 {
			t.Fatalf("unexpected exit event: %+v", ev)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("timeout waiting for handover exit event")
	}
}

func TestCrashReplayAndDisconnectSurvival(t *testing.T) {
	_, sock, token := startTestServer(t)

	c1 := dialTestClient(t, sock)
	if resp := c1.Call(cmdRequest{Op: "hello", Token: token}); !resp.OK {
		t.Fatalf("c1 hello: %+v", resp)
	}
	spawn := c1.Call(cmdRequest{
		Op:         "spawn",
		SessionKey: "crash-sess",
		Argv:       []string{"/bin/sh"},
		Cols:       80,
		Rows:       24,
	})
	c1.WritePty(spawn.PtyID, []byte("echo CRASH_MARKER_ALPHA\n"))
	c1.WaitOutputContains(spawn.PtyID, "CRASH_MARKER_ALPHA", 3*time.Second)

	// Simulate abrupt host crash (close socket without prepareHandover).
	c1.Close()

	// Reconnect with a fresh controller and inspect crashReplay.
	c2 := dialTestClient(t, sock)
	defer c2.Close()
	h2 := c2.Call(cmdRequest{Op: "hello", Token: token, ClaimController: true})
	if !h2.OK || len(h2.Sessions) != 1 || !h2.Sessions[0].Alive {
		t.Fatalf("expected surviving session after abrupt disconnect: %+v", h2)
	}
	replay := c2.Call(cmdRequest{Op: "crashReplay", PtyID: spawn.PtyID})
	if !replay.OK || !strings.Contains(string(replay.CrashReplay), "CRASH_MARKER_ALPHA") {
		t.Fatalf("expected crashReplay to include marker, got %q", string(replay.CrashReplay))
	}
}

func TestPauseResumeBackpressure(t *testing.T) {
	_, sock, token := startTestServer(t)
	c := dialTestClient(t, sock)
	defer c.Close()

	if resp := c.Call(cmdRequest{Op: "hello", Token: token}); !resp.OK {
		t.Fatalf("hello: %+v", resp)
	}
	spawn := c.Call(cmdRequest{Op: "spawn", Argv: []string{"/bin/sh"}, Cols: 80, Rows: 24})
	c.WritePty(spawn.PtyID, []byte("echo READY\n"))
	c.WaitOutputContains(spawn.PtyID, "READY", 3*time.Second)

	// Pause reads and drain any leftover prompt bytes.
	if resp := c.Call(cmdRequest{Op: "pause", PtyID: spawn.PtyID}); !resp.OK {
		t.Fatalf("pause: %+v", resp)
	}
	time.Sleep(50 * time.Millisecond)
drain:
	for {
		select {
		case <-c.dataCh:
		default:
			break drain
		}
	}

	c.WritePty(spawn.PtyID, []byte("echo WHILE_PAUSED_TOKEN\n"))
	select {
	case got := <-c.dataCh:
		if strings.Contains(string(got.data), "WHILE_PAUSED_TOKEN") {
			t.Fatalf("received output while paused: %q", string(got.data))
		}
	case <-time.After(150 * time.Millisecond):
		// Expected: nothing read while paused.
	}

	if resp := c.Call(cmdRequest{Op: "resume", PtyID: spawn.PtyID}); !resp.OK {
		t.Fatalf("resume: %+v", resp)
	}
	c.WaitOutputContains(spawn.PtyID, "WHILE_PAUSED_TOKEN", 3*time.Second)
}

func TestStdioBridgeMode(t *testing.T) {
	srv, err := newPtyHostServer(serverConfig{StdioMode: true})
	if err != nil {
		t.Fatalf("newPtyHostServer stdio: %v", err)
	}
	clientR, serverW := io.Pipe()
	serverR, clientW := io.Pipe()

	done := make(chan error, 1)
	go func() {
		done <- srv.RunStdio(serverR, serverW)
	}()

	reqRaw, _ := encodeJSONFrame(cmdRequest{ID: 1, Op: "spawn", Argv: []string{"/bin/sh", "-c", "echo STDIO_OK"}, Cols: 80, Rows: 24})
	if err := writeFrame(clientW, kindCmdJSON, reqRaw); err != nil {
		t.Fatalf("write spawn: %v", err)
	}

	var gotOutput strings.Builder
	gotExit := false
	deadline := time.After(4 * time.Second)
	for !gotExit {
		readDone := make(chan struct{})
		var kind byte
		var payload []byte
		var rerr error
		go func() {
			kind, payload, rerr = readFrame(clientR)
			close(readDone)
		}()
		select {
		case <-readDone:
			if rerr != nil {
				t.Fatalf("readFrame stdio: %v", rerr)
			}
			if kind == kindEvtData && len(payload) >= 8 {
				gotOutput.Write(payload[8:])
			} else if kind == kindEvtJSON {
				var ev asyncEvent
				if json.Unmarshal(payload, &ev) == nil && ev.Event == "exit" {
					gotExit = true
				}
			}
		case <-deadline:
			t.Fatalf("stdio timeout; output=%q", gotOutput.String())
		}
	}
	if !strings.Contains(gotOutput.String(), "STDIO_OK") {
		t.Fatalf("missing STDIO_OK in %q", gotOutput.String())
	}

	_ = clientW.Close()
	_ = clientR.Close()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("RunStdio error: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatalf("RunStdio did not exit after stdin close")
	}
}

func TestPerPtyBufferEvictionPreservesExitAndReportsTruncatedPtyIDs(t *testing.T) {
	srv, err := newPtyHostServer(serverConfig{StdioMode: true})
	if err != nil {
		t.Fatalf("newPtyHostServer: %v", err)
	}

	srv.streamMu.Lock()
	srv.buffered = true
	// PTY 1 emits >5 MiB of data chunks plus an exit event.
	chunk := bytes.Repeat([]byte("A"), 64*1024)
	for i := 0; i < 85; i++ {
		srv.appendBufferedDataLocked(1, encodeEvtData(1, 100, chunk))
	}
	exitRaw, _ := encodeJSONFrame(asyncEvent{Event: "exit", PtyID: 1, SessionKey: "s1", ExitCode: 0})
	srv.appendBufferedEventLocked(1, kindEvtJSON, exitRaw)

	// PTY 2 stays well within budget and must not be marked truncated.
	srv.appendBufferedDataLocked(2, encodeEvtData(2, 200, []byte("SMALL_OK")))

	truncatedIDs := srv.truncatedPtyIDsLocked()
	buf1 := srv.ptyBuffers[1]
	buf2 := srv.ptyBuffers[2]
	srv.streamMu.Unlock()

	if len(truncatedIDs) != 1 || truncatedIDs[0] != 1 {
		t.Fatalf("expected truncatedPtyIDs=[1], got %v", truncatedIDs)
	}
	if buf1.dataBytes > maxHandoverBytesPerPty {
		t.Fatalf("pty 1 exceeded buffer budget: %d > %d", buf1.dataBytes, maxHandoverBytesPerPty)
	}
	if buf2.truncated || len(buf2.activeFrames()) != 1 {
		t.Fatalf("pty 2 should remain intact and untruncated: truncated=%v frames=%d", buf2.truncated, len(buf2.activeFrames()))
	}
	foundExit := false
	for _, f := range buf1.activeFrames() {
		if f.kind == kindEvtJSON {
			var ev asyncEvent
			if json.Unmarshal(f.payload, &ev) == nil && ev.Event == "exit" && ev.PtyID == 1 {
				foundExit = true
			}
		}
	}
	if !foundExit {
		t.Fatalf("expected exit event to survive data eviction on pty 1")
	}
}
