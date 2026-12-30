package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"charm.land/cvt"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/coder/websocket"
)

func fixture(t *testing.T) (*Host, *httptest.Server, string) {
	t.Helper()
	return fixtureWithMonitor(t, true)
}

func fixtureWithMonitor(t *testing.T, monitor bool) (*Host, *httptest.Server, string) {
	t.Helper()
	dir := t.TempDir()
	h, e := NewHost(dir, testPtyHost(t), "/bin/sh")
	if e != nil {
		t.Fatal(e)
	}
	record, e := h.Pair("https://localhost", "")
	if e != nil {
		t.Fatal(e)
	}
	ctx, cancel := context.WithCancel(context.Background())
	if monitor {
		go h.Monitor(ctx)
	}
	srv := httptest.NewTLSServer(h)
	t.Cleanup(func() {
		cancel()
		h.Shutdown()
		srv.Close()
		_ = shutdownPrivatePtyHost(dir)
	})
	return h, srv, record["token"].(string)
}
func request(t *testing.T, srv *httptest.Server, token, method, path string, body any) (int, map[string]any) {
	t.Helper()
	b, _ := json.Marshal(body)
	r, e := http.NewRequest(method, srv.URL+path, bytes.NewReader(b))
	if e != nil {
		t.Fatal(e)
	}
	r.Header.Set("Authorization", "Bearer "+token)
	res, e := srv.Client().Do(r)
	if e != nil {
		t.Fatal(e)
	}
	defer res.Body.Close()
	var value map[string]any
	if e = json.NewDecoder(res.Body).Decode(&value); e != nil {
		t.Fatal(e)
	}
	return res.StatusCode, value
}
func newSession(t *testing.T, srv *httptest.Server, token string) string {
	t.Helper()
	status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{RequestID: newID(), Cwd: t.TempDir(), Cols: 80, Rows: 24, Command: []string{"/bin/sh", "-i"}})
	if status != 201 {
		t.Fatalf("create %d: %v", status, out)
	}
	return out["session"].(map[string]any)["id"].(string)
}

func TestSessionListIsStableAndCreationOrdered(t *testing.T) {
	h, srv, token := fixture(t)
	h.mu.Lock()
	for _, item := range []struct{ id, createdAt string }{
		// RFC3339Nano trims trailing zeros, so these values sort differently
		// as strings than as timestamps.
		{"bbbb", "2026-12-05T08:00:00.2Z"},
		{"aaaa", "2026-12-05T08:00:00.12Z"},
		{"cccc", "2026-12-05T08:00:00.1Z"},
	} {
		h.db.Sessions[item.id] = &Session{ID: item.id, Title: item.id, State: "running", CreatedAt: item.createdAt, Cols: 80, Rows: 24}
	}
	h.mu.Unlock()

	ids := func() []string {
		status, body := request(t, srv, token, "GET", "/v1/sessions", nil)
		if status != 200 {
			t.Fatalf("list status %d", status)
		}
		raw, ok := body["sessions"].([]any)
		if !ok {
			t.Fatalf("sessions: %#v", body["sessions"])
		}
		out := make([]string, 0, len(raw))
		for _, item := range raw {
			out = append(out, item.(map[string]any)["id"].(string))
		}
		return out
	}
	want := []string{"cccc", "aaaa", "bbbb"}
	for attempt := 0; attempt < 3; attempt++ {
		got := ids()
		if len(got) != len(want) {
			t.Fatalf("attempt %d: %v, want %v", attempt, got, want)
		}
		for i := range want {
			if got[i] != want[i] {
				t.Fatalf("attempt %d: %v, want %v", attempt, got, want)
			}
		}
	}
}

func TestSessionSnapshotUsesMonitorStateWithoutPaneOutput(t *testing.T) {
	h, srv, token := fixtureWithMonitor(t, false)
	const path = "/v1/sessions?view=snapshot"
	if status, _ := request(t, srv, "wrong", "GET", path, nil); status != http.StatusUnauthorized {
		t.Fatalf("unauthenticated snapshot: %d", status)
	}
	h.mu.Lock()
	for _, id := range []string{"b", "a"} {
		h.db.Sessions[id] = &Session{ID: id, Title: id, Agent: "codex", State: "running", CreatedAt: "2026-12-05T08:00:00Z"}
	}
	h.mu.Unlock()
	h.noteSessionOutputByID("a", nil, []byte("pane contents"))
	status, body := request(t, srv, token, "GET", path, nil)
	list, ok := body["sessions"].([]any)
	if status != http.StatusOK || !ok || len(list) != 2 {
		t.Fatalf("snapshot: %d %#v", status, body)
	}
	for index, id := range []string{"a", "b"} {
		s := list[index].(map[string]any)
		if s["id"] != id || s["agent"] != "codex" || s["state"] != "running" || s["preview"] != nil || s["lastOutputAt"] != nil {
			t.Fatalf("unexpected snapshot: %#v", s)
		}
	}
}

func TestNativeMouseTrackingAndModeRehydration(t *testing.T) {
	h, srv, token := fixture(t)
	id := newSession(t, srv, token)

	conn, ctx := dialTerminalStream(t, srv, token, id, "device=macos&cols=80&rows=24")
	receive(t, ctx, conn, "ready")
	_ = collectStreamScrollback(t, ctx, conn)

	// Enable alternate screen, SGR mouse tracking, and bracketed paste directly from PTY.
	if err := h.testWriteSession(id, []byte("printf '\\033[?1049h\\033[?1000h\\033[?1006h\\033[?2004hMOUSE_TUI_ON'\n")); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		ev := receive(t, ctx, conn, "session.alternate")
		if ev["alternate"] == true && ev["mouseTracking"] == true {
			break
		}
	}

	// Reconnecting client must receive mode rehydration sequences at snapshot end.
	conn2, ctx2 := dialTerminalStream(t, srv, token, id, "device=macos&cols=80&rows=24")
	ready2 := receive(t, ctx2, conn2, "ready")
	if ready2["alternate"] != true || ready2["mouseTracking"] != true {
		t.Fatalf("expected alternate=true mouseTracking=true in ready, got %v", ready2)
	}
	snap := collectStreamScrollback(t, ctx2, conn2)
	for _, seq := range []string{"\x1b[?1049h", "\x1b[?1000h", "\x1b[?1006h", "\x1b[?2004h"} {
		if !strings.Contains(snap, seq) {
			t.Fatalf("snapshot missing mode rehydration %q: %q", seq, snap)
		}
	}
}

func TestRealPtyHostIdempotencyPersistenceAndAuthorization(t *testing.T) {
	h, srv, token := fixture(t)
	status, _ := request(t, srv, "wrong", "GET", "/v1/info", nil)
	if status != 401 {
		t.Fatal(status)
	}
	req := createRequest{RequestID: newID(), Title: "Literal ; title", Cwd: t.TempDir(), Command: []string{"/bin/sh", "-i"}}
	status, first := request(t, srv, token, "POST", "/v1/sessions", req)
	if status != 201 {
		t.Fatal(first)
	}
	_, again := request(t, srv, token, "POST", "/v1/sessions", req)
	id := first["session"].(map[string]any)["id"].(string)
	if again["session"].(map[string]any)["id"] != id {
		t.Fatal("duplicate launched a second session")
	}
	req.Title = "changed"
	status, _ = request(t, srv, token, "POST", "/v1/sessions", req)
	if status != 409 {
		t.Fatal("changed idempotency body accepted")
	}
	// Stop host #1 gracefully (preserving tentacle-pty-host), then reconstruct.
	h.Shutdown()
	restored, e := NewHost(h.dir, testPtyHost(t), "/bin/sh")
	if e != nil {
		t.Fatal(e)
	}
	defer restored.Shutdown()
	if restored.db.Sessions[id].State != "running" {
		t.Fatal("pty-host session did not survive host reconstruction")
	}
	if len(restored.db.Receipts) != 1 {
		t.Fatal("receipt not restored")
	}
	srv2 := httptest.NewTLSServer(restored)
	defer srv2.Close()

	closeReq := map[string]string{"requestId": newID()}
	status, _ = request(t, srv2, token, "DELETE", "/v1/sessions/"+id, closeReq)
	if status != 200 {
		t.Fatal(status)
	}
	status, _ = request(t, srv2, token, "DELETE", "/v1/sessions/"+id, closeReq)
	if status != 200 {
		t.Fatal(status)
	}
	restored.Shutdown()
	restored2, e := NewHost(h.dir, testPtyHost(t), "/bin/sh")
	if e != nil {
		t.Fatal(e)
	}
	defer restored2.Shutdown()
	if len(restored2.db.Sessions) != 0 || len(restored2.db.Receipts) != 2 {
		t.Fatal("close tombstone not durable")
	}
	if _, e = os.Stat(filepath.Join(h.dir, "pairing.json")); !os.IsNotExist(e) {
		t.Fatal("raw token persisted")
	}
}
func dialTerminal(t *testing.T, srv *httptest.Server, token, id string) (*websocket.Conn, context.Context) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	t.Cleanup(cancel)
	conn, _, e := websocket.Dial(ctx, "wss"+strings.TrimPrefix(srv.URL, "https")+"/v1/sessions/"+id+"/terminal", &websocket.DialOptions{HTTPClient: srv.Client(), HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}}})
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { _ = conn.CloseNow() })
	return conn, ctx
}

func dialTerminalStream(t *testing.T, srv *httptest.Server, token, id, query string) (*websocket.Conn, context.Context) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	t.Cleanup(cancel)
	url := "wss" + strings.TrimPrefix(srv.URL, "https") + "/v1/sessions/" + id + "/terminal?stream=1"
	if query != "" {
		url += "&" + query
	}
	conn, _, e := websocket.Dial(ctx, url, &websocket.DialOptions{HTTPClient: srv.Client(), HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}}})
	if e != nil {
		t.Fatal(e)
	}
	t.Cleanup(func() { _ = conn.CloseNow() })
	return conn, ctx
}
func send(t *testing.T, ctx context.Context, c *websocket.Conn, value any) {
	t.Helper()
	b, _ := json.Marshal(value)
	if e := c.Write(ctx, websocket.MessageText, b); e != nil {
		t.Fatal(e)
	}
}
func receive(t *testing.T, ctx context.Context, c *websocket.Conn, kind string) map[string]any {
	t.Helper()
	for {
		_, b, e := c.Read(ctx)
		if e != nil {
			t.Fatal(e)
		}
		var m map[string]any
		if e = json.Unmarshal(b, &m); e != nil {
			t.Fatal(e)
		}
		if m["type"] == "error" {
			t.Logf("server error: %v", m)
		}
		if m["type"] == kind {
			return m
		}
	}
}
func TestPTYWriterFencingResizeAndReconnect(t *testing.T) {
	h, srv, token := fixture(t)
	id := newSession(t, srv, token)
	a, ctx := dialTerminal(t, srv, token, id)
	ready := receive(t, ctx, a, "ready")
	if ready["writer"] != nil {
		t.Fatal("new attachment writable")
	}
	send(t, ctx, a, map[string]any{"type": "writer.acquire"})
	writer := receive(t, ctx, a, "writer")["writer"].(map[string]any)
	epoch := writer["leaseEpoch"]
	send(t, ctx, a, map[string]any{"type": "input", "leaseEpoch": epoch, "data": base64.StdEncoding.EncodeToString([]byte("printf '\\124\\105\\116\\124\\101\\103\\114\\105_OK\\n'\n"))})
	var output strings.Builder
	for !strings.Contains(output.String(), "TENTACLE_OK") {
		m := receive(t, ctx, a, "output")
		b, e := base64.StdEncoding.DecodeString(m["data"].(string))
		if e != nil {
			t.Fatal(e)
		}
		output.Write(b)
	}
	b, bctx := dialTerminal(t, srv, token, id)
	second := receive(t, bctx, b, "ready")
	send(t, bctx, b, map[string]any{"type": "writer.acquire"})
	if receive(t, bctx, b, "error")["code"] != "WRITER_CONFLICT" {
		t.Fatal("writer conflict missing")
	}
	send(t, bctx, b, map[string]any{"type": "writer.acquire", "takeover": true})
	next := receive(t, bctx, b, "writer")["writer"].(map[string]any)["leaseEpoch"]
	send(t, ctx, a, map[string]any{"type": "input", "leaseEpoch": epoch, "data": base64.StdEncoding.EncodeToString([]byte("echo OLD_WRITER\n"))})
	if receive(t, ctx, a, "error")["code"] != "WRITER_CONFLICT" {
		t.Fatal("old writer not fenced")
	}
	send(t, bctx, b, map[string]any{"type": "resize", "leaseEpoch": next, "cols": 100, "rows": 30})
	receive(t, bctx, b, "resized")
	cols, rows, e := h.testSessionSize(id)
	if e != nil || cols != 100 || rows != 30 {
		t.Fatalf("size %dx%d %v", cols, rows, e)
	}
	_ = b.Close(websocket.StatusNormalClosure, "")
	c, cctx := dialTerminal(t, srv, token, id)
	third := receive(t, cctx, c, "ready")
	if third["attachmentId"] == second["attachmentId"] {
		t.Fatal("reconnect attachmentId reused")
	}
	snap := collectStreamScrollback(t, cctx, c)
	if !strings.Contains(snap, "TENTACLE_OK") {
		t.Fatalf("reconnect snapshot missing TENTACLE_OK: %q", snap)
	}
	status, history := request(t, srv, token, "GET", "/v1/sessions/"+id+"/history", nil)
	if status != 200 || !strings.Contains(history["text"].(string), "TENTACLE_OK") || strings.Contains(history["text"].(string), "OLD_WRITER") {
		t.Fatal(history)
	}
}
func TestCertificateAndOriginAndInputValidation(t *testing.T) {
	dir := t.TempDir()
	cert, pin, e := ensureTLS(dir)
	if e != nil {
		t.Fatal(e)
	}
	_, pin2, e := ensureTLS(dir)
	if e != nil || pin2 != pin {
		t.Fatal("certificate was not stable")
	}
	leaf, e := x509.ParseCertificate(cert.Certificate[0])
	if e != nil {
		t.Fatal(e)
	}
	sum := sha256.Sum256(leaf.Raw)
	if hex.EncodeToString(sum[:]) != pin {
		t.Fatal("pin mismatch")
	}
	for _, name := range []string{"certificate.pem", "private-key.pem"} {
		fi, e := os.Stat(filepath.Join(dir, name))
		if e != nil || fi.Mode().Perm() != 0600 {
			t.Fatal("certificate permissions")
		}
	}
	h, srv, token := fixture(t)
	_ = h
	r, _ := http.NewRequest("GET", srv.URL+"/v1/info", nil)
	r.Header.Set("Authorization", "Bearer "+token)
	r.Header.Set("Origin", "https://evil.example")
	response, e := srv.Client().Do(r)
	if e != nil {
		t.Fatal(e)
	}
	io.Copy(io.Discard, response.Body)
	response.Body.Close()
	if response.StatusCode != 403 {
		t.Fatal("origin accepted")
	}
	for _, req := range []createRequest{{RequestID: newID(), Cwd: "relative"}, {RequestID: newID(), Cols: 999}, {RequestID: newID(), Command: []string{"/missing/executable"}}} {
		status, _ := request(t, srv, token, "POST", "/v1/sessions", req)
		if status != 400 {
			t.Fatal(status)
		}
	}
}

func TestLargeBinaryInputAndProcessExit(t *testing.T) {
	_, srv, token := fixture(t)
	python, err := exec.LookPath("python3")
	if err != nil {
		t.Fatal(err)
	}
	script := "import sys,os,tty,hashlib; tty.setraw(0); print('BINARY_READY',flush=True); data=b''\nwhile len(data)<65536: data+=os.read(0,65536-len(data))\nprint('HASH_'+hashlib.sha256(data).hexdigest(),flush=True)"
	status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{RequestID: newID(), Cwd: t.TempDir(), Cols: 120, Rows: 24, Command: []string{python, "-u", "-c", script}})
	if status != 201 {
		t.Fatal(out)
	}
	id := out["session"].(map[string]any)["id"].(string)
	c, ctx := dialTerminalStream(t, srv, token, id, "")
	receive(t, ctx, c, "ready")
	// Python may already have printed the sentinel before the viewer attached.
	text := collectStreamScrollback(t, ctx, c)
	for !strings.Contains(text, "BINARY_READY") {
		m := receive(t, ctx, c, "output")
		b, _ := base64.StdEncoding.DecodeString(m["data"].(string))
		text += string(b)
	}
	send(t, ctx, c, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, ctx, c, "writer")["writer"].(map[string]any)["leaseEpoch"]
	data := make([]byte, 65536)
	for i := range data {
		data[i] = byte(i % 256)
	}
	sum := sha256.Sum256(data)
	send(t, ctx, c, map[string]any{"type": "input", "leaseEpoch": epoch, "data": base64.StdEncoding.EncodeToString(data)})
	text = ""
	for !strings.Contains(text, "HASH_"+hex.EncodeToString(sum[:])) {
		m := receive(t, ctx, c, "output")
		b, _ := base64.StdEncoding.DecodeString(m["data"].(string))
		text += string(b)
	}
	event := receive(t, ctx, c, "exit")
	if event["exitCode"] != float64(0) {
		t.Fatal(event)
	}
}

func TestQuitAfterStopCleansOnlyPrivateServer(t *testing.T) {
	target, targetSrv, targetToken := fixture(t)
	other, otherSrv, otherToken := fixture(t)
	_ = newSession(t, targetSrv, targetToken)
	otherID := newSession(t, otherSrv, otherToken)

	// A normal stop removes runtime.json but retains service.lock and tentacle-pty-host.
	if err := os.WriteFile(filepath.Join(target.dir, "service.lock"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 2; i++ {
		if err := quitHost(target.dir, 0); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := os.Stat(privateSocketDirectory(target.dir)); !os.IsNotExist(err) {
		t.Fatalf("private socket directory still present: %v", err)
	}
	if _, err := os.Stat(filepath.Join(target.dir, "state.json")); err != nil {
		t.Fatal(err)
	}
	list, err := other.ptyClient.List()
	if err != nil || len(list) != 1 || list[0].SessionKey != otherID || !list[0].Alive {
		t.Fatalf("other server affected: %+v (%v)", list, err)
	}
}

func TestQuitClearsTerminatedSessionsWhilePreservingWorkspaces(t *testing.T) {
	h, srv, token := fixture(t)
	cwd := t.TempDir()
	status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Title:     "终端",
		Cwd:       cwd,
		Command:   []string{"/bin/sh", "-c", "sleep 30"},
	})
	if status != 201 {
		t.Fatalf("create session: %d %v", status, out)
	}
	sessionID := out["session"].(map[string]any)["id"].(string)

	doc := WorkspaceDocument{
		Revision: 0,
		Workspaces: []Workspace{{
			ID:   "ws-1",
			Name: "tentacle",
			Cwd:  cwd,
			Tabs: []WorkspaceTab{{
				ID:         "tab-1",
				Name:       "终端",
				SessionIDs: []string{sessionID},
			}},
		}},
	}
	status, wsOut := request(t, srv, token, "PUT", "/v1/workspace", doc)
	if status != 200 {
		t.Fatalf("save workspace: %d %v", status, wsOut)
	}
	savedRevision := int(wsOut["revision"].(float64))
	originalHostID := h.db.HostID

	if err := os.WriteFile(filepath.Join(h.dir, "service.lock"), nil, 0600); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 2; i++ {
		if err := quitHost(h.dir, 0); err != nil {
			t.Fatalf("quitHost #%d: %v", i+1, err)
		}
	}

	reopened, err := NewHost(h.dir, testPtyHost(t), "/bin/zsh")
	if err != nil {
		t.Fatalf("NewHost after quit: %v", err)
	}
	defer func() {
		reopened.Shutdown()
		_ = shutdownPrivatePtyHost(h.dir)
	}()

	if reopened.db.HostID != originalHostID {
		t.Fatalf("hostId changed across quit: got %q, want %q", reopened.db.HostID, originalHostID)
	}
	if len(reopened.db.Sessions) != 0 {
		t.Fatalf("expected 0 sessions after quit, got %d", len(reopened.db.Sessions))
	}
	if len(reopened.db.Receipts) != 0 {
		t.Fatalf("expected 0 receipts after quit, got %d", len(reopened.db.Receipts))
	}
	if len(reopened.db.Workspace.Workspaces) != 1 {
		t.Fatalf("expected 1 preserved workspace, got %d", len(reopened.db.Workspace.Workspaces))
	}
	ws := reopened.db.Workspace.Workspaces[0]
	if ws.ID != "ws-1" || ws.Name != "tentacle" || ws.Cwd != cwd {
		t.Fatalf("workspace metadata altered: %+v", ws)
	}
	if len(ws.Tabs) != 1 || ws.Tabs[0].ID != "tab-1" || ws.Tabs[0].Name != "终端" {
		t.Fatalf("workspace tabs altered: %+v", ws.Tabs)
	}
	if len(ws.Tabs[0].SessionIDs) != 0 {
		t.Fatalf("expected empty tab sessionIds after quit, got %v", ws.Tabs[0].SessionIDs)
	}
	if reopened.db.Workspace.Revision != savedRevision+1 {
		t.Fatalf("expected revision %d (bumped once across idempotent quit), got %d", savedRevision+1, reopened.db.Workspace.Revision)
	}
}

func TestSingleExecutablePathIsNeverShellSource(t *testing.T) {
	_, srv, token := fixture(t)
	dir := t.TempDir()
	path := filepath.Join(dir, "task ; touch SHELL_INJECTION")
	if e := os.WriteFile(path, []byte("#!/bin/sh\nprintf ARGUMENT_SAFE\n"), 0700); e != nil {
		t.Fatal(e)
	}
	status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{RequestID: newID(), Cwd: dir, Command: []string{path}})
	if status != 201 {
		t.Fatal(out)
	}
	id := out["session"].(map[string]any)["id"].(string)
	c, ctx := dialTerminal(t, srv, token, id)
	receive(t, ctx, c, "ready")
	snap := collectStreamScrollback(t, ctx, c)
	text := snap
	for !strings.Contains(text, "ARGUMENT_SAFE") {
		m := receive(t, ctx, c, "output")
		b, _ := base64.StdEncoding.DecodeString(m["data"].(string))
		text += string(b)
	}
	if _, e := os.Stat(filepath.Join(dir, "SHELL_INJECTION")); !os.IsNotExist(e) {
		t.Fatal("executable path interpreted as shell")
	}
}
func TestTerminalRepliesNeverBecomeShellInput(t *testing.T) {
	_, srv, token := fixture(t)
	id := newSession(t, srv, token)
	conn, ctx := dialTerminal(t, srv, token, id)
	ready := receive(t, ctx, conn, "ready")
	if ready["writer"] != nil {
		t.Fatal("unexpected writer")
	}
	_ = collectStreamScrollback(t, ctx, conn)
	reply := []byte("\x1b]10;rgb:1234/5678/9abc\x1b\\\x1b]11;rgb:0000/0000/0000\x1b\\\x1b[?1;2c")
	send(t, ctx, conn, map[string]any{"type": "input", "data": base64.StdEncoding.EncodeToString([]byte("echo BYPASS\n"))})
	if receive(t, ctx, conn, "error")["code"] != "WRITER_CONFLICT" {
		t.Fatal("input without writer lease succeeded")
	}
	send(t, ctx, conn, map[string]any{"type": "terminal.reply", "data": base64.StdEncoding.EncodeToString(append(append([]byte(nil), reply...), []byte("echo BYPASS\n")...))})
	if receive(t, ctx, conn, "error")["code"] != "INVALID_REQUEST" {
		t.Fatal("reply accepted shell input")
	}
	send(t, ctx, conn, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]
	send(t, ctx, conn, map[string]any{"type": "input", "leaseEpoch": epoch, "data": base64.StdEncoding.EncodeToString([]byte("printf 'REPLY_%s\\n' SAFE\n"))})
	var output strings.Builder
	for !strings.Contains(output.String(), "REPLY_SAFE\r\n") {
		v := receive(t, ctx, conn, "output")
		b, _ := base64.StdEncoding.DecodeString(v["data"].(string))
		output.Write(b)
	}
	status, history := request(t, srv, token, "GET", "/v1/sessions/"+id+"/history", nil)
	text := history["text"].(string)
	if status != 200 || strings.Contains(text, "BYPASS") {
		t.Fatalf("terminal response contaminated shell: %v", history)
	}
}

func TestTerminalReplyValidation(t *testing.T) {
	for _, value := range []string{"\x1b[?1;2c", "\x1b[24;80R", "\x1b[?997;2n", "\x1b[?2031;1$y", "\x1b]4;15;rgb:ff/00/a\a", "\x1b]12;rgb:ffff/ffff/ffff\x1b\\"} {
		if !validTerminalReply([]byte(value)) {
			t.Errorf("valid response rejected %q", value)
		}
	}
	for _, value := range []string{"", "ls\n", "\x02c", "\x1b]52;c;YQ==\a", "\x1b]10;?\a", "\x1b]11;rgb:ffff/ffff/ffff\a\n", "\x1b[2J", strings.Repeat("\x1b[0n", 1025)} {
		if validTerminalReply([]byte(value)) {
			t.Errorf("unsafe response accepted %q", value)
		}
	}
}

func TestTrueColorAndDirectOSC11QueryReplyPassthrough(t *testing.T) {
	_, srv, token := fixture(t)
	python, err := exec.LookPath("python3")
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       dir,
		Cols:      100,
		Rows:      24,
		Command:   []string{"/bin/sh", "-i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, out)
	}
	id := out["session"].(map[string]any)["id"].(string)
	conn, ctx := dialTerminal(t, srv, token, id)
	receive(t, ctx, conn, "ready")
	_ = collectStreamScrollback(t, ctx, conn)

	send(t, ctx, conn, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]

	// 1) Verify COLORTERM=truecolor and 24-bit TrueColor pass through unmodified.
	tcScript := `import os; print("CT=" + os.environ.get("COLORTERM", ""), chr(27) + "[38;2;12;34;56m" + "TC_" + "OK" + chr(27) + "[0m")`
	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte(python + " -c '" + tcScript + "'\n")),
	})
	var output strings.Builder
	for !strings.Contains(output.String(), "TC_OK") {
		v := receive(t, ctx, conn, "output")
		b, _ := base64.StdEncoding.DecodeString(v["data"].(string))
		output.Write(b)
	}
	if !strings.Contains(output.String(), "CT=truecolor") {
		t.Fatalf("expected COLORTERM=truecolor in shell, got %q", output.String())
	}
	if !strings.Contains(output.String(), "\x1b[38;2;12;34;56m") {
		t.Fatalf("expected 24-bit TrueColor SGR preserved directly, got %q", output.String())
	}

	// 2) Inner TUI queries OSC 11 directly; viewer answers via terminal.reply and TUI receives it unmodified!
	resFile := filepath.Join(dir, "osc11.txt")
	queryScript := `import os,select,termios,tty; fd=0; old=termios.tcgetattr(fd); tty.setraw(fd); os.write(1, b"\x1b]11;?\x07"); r,_,_=select.select([fd],[],[],2.0); data=os.read(fd,4096) if r else b"TIMEOUT"; termios.tcsetattr(fd,termios.TCSADRAIN,old); open("` + resFile + `","wb").write(data); print("OSC_" + "DONE")`
	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte(python + " -c '" + queryScript + "'\n")),
	})
	output.Reset()
	replied := false
	for !strings.Contains(output.String(), "OSC_DONE") {
		v := receive(t, ctx, conn, "output")
		b, _ := base64.StdEncoding.DecodeString(v["data"].(string))
		output.Write(b)
		if !replied && strings.Contains(output.String(), "\x1b]11;?") {
			replied = true
			lightReply := []byte("\x1b]11;rgb:f7f7/f7f7/fafa\x1b\\")
			send(t, ctx, conn, map[string]any{"type": "terminal.reply", "data": base64.StdEncoding.EncodeToString(lightReply)})
		}
	}
	got, err := os.ReadFile(resFile)
	if err != nil {
		t.Fatalf("read osc11 result: %v", err)
	}
	if !strings.Contains(string(got), "11;rgb:f7f7/f7f7/fafa") {
		t.Fatalf("expected direct OSC 11 reply, got %q", string(got))
	}
}

func TestConcurrentSessionCreateListAndKeystrokeInput(t *testing.T) {
	_, srv, token := fixture(t)
	id := newSession(t, srv, token)
	conn, ctx := dialTerminal(t, srv, token, id)
	receive(t, ctx, conn, "ready")
	send(t, ctx, conn, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]

	done := make(chan error, 1)
	go func() {
		for range 3 {
			status, _ := request(t, srv, token, "GET", "/v1/sessions", nil)
			if status != 200 {
				done <- io.ErrUnexpectedEOF
				return
			}
		}
		_ = newSession(t, srv, token)
		done <- nil
	}()

	// Send single-byte and short UTF-8 keystrokes while a read-only tmux attachment is active.
	for _, chunk := range []string{"e", "c", "h", "o", " ", "FAST_KEYSTROKE_中文", "\n"} {
		send(t, ctx, conn, map[string]any{
			"type":       "input",
			"leaseEpoch": epoch,
			"data":       base64.StdEncoding.EncodeToString([]byte(chunk)),
		})
	}
	var output strings.Builder
	for !strings.Contains(output.String(), "FAST_KEYSTROKE_中文") {
		m := receive(t, ctx, conn, "output")
		b, err := base64.StdEncoding.DecodeString(m["data"].(string))
		if err != nil {
			t.Fatal(err)
		}
		output.Write(b)
	}
	if err := <-done; err != nil {
		t.Fatalf("concurrent session operations failed: %v", err)
	}
}

func TestWideHistoryReplayFitsWebSocketLimit(t *testing.T) {
	h, srv, token := fixture(t)
	dir := t.TempDir()
	lines := strings.Repeat(strings.Repeat("x", 220)+"\n", 560)
	if err := os.WriteFile(filepath.Join(dir, "report.txt"), []byte(lines), 0600); err != nil {
		t.Fatal(err)
	}
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{RequestID: newID(), Cwd: dir, Cols: 240, Rows: 24, Command: []string{"/bin/sh", "-c", "cat report.txt; echo WIDE_DONE; exec /bin/sh -i"}})
	if status != 201 {
		t.Fatal(result)
	}
	id := result["session"].(map[string]any)["id"].(string)
	stream := h.terminalStream(id)
	for deadline := time.Now().Add(4 * time.Second); time.Now().Before(deadline); {
		txt, _, _ := stream.plainTextLines(1000)
		if strings.Contains(strings.Join(txt, "\n"), "WIDE_DONE") {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	conn, ctx := dialTerminal(t, srv, token, id)
	conn.SetReadLimit(128 * 1024)
	receive(t, ctx, conn, "ready")
	snapshot := collectStreamScrollback(t, ctx, conn)
	if !strings.Contains(snapshot, "\x1b[3J") || strings.Count(snapshot, strings.Repeat("x", 220)) < 500 {
		t.Fatalf("incomplete chunked snapshot: len=%d count=%d", len(snapshot), strings.Count(snapshot, strings.Repeat("x", 220)))
	}
	send(t, ctx, conn, map[string]any{"type": "scrollback.sync"})
	synced := collectStreamScrollback(t, ctx, conn)
	if !strings.Contains(synced, "\x1b[3J") || strings.Count(synced, strings.Repeat("x", 220)) < 500 {
		t.Fatalf("incomplete synced snapshot: len=%d", len(synced))
	}
}

func TestDeepHistoryReachesAllLines(t *testing.T) {
	h, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "printf 'HISTORY_FIRST\\n'; seq -w 1 1200; echo HISTORY_LAST; exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatal(result)
	}
	id := result["session"].(map[string]any)["id"].(string)
	stream := h.terminalStream(id)
	for deadline := time.Now().Add(5 * time.Second); time.Now().Before(deadline); {
		lines, _, _ := stream.plainTextLines(2000)
		if strings.Contains(strings.Join(lines, "\n"), "HISTORY_LAST") {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	conn, ctx := dialTerminalStream(t, srv, token, id, "device=macos&cols=80&rows=24")
	receive(t, ctx, conn, "ready")
	snap := collectStreamScrollback(t, ctx, conn)
	if !strings.Contains(snap, "HISTORY_FIRST") || !strings.Contains(snap, "0600") || !strings.Contains(snap, "HISTORY_LAST") {
		t.Fatalf("deep history snapshot missed lines: len=%d", len(snap))
	}
}

func TestHistoryReportsLineLimitTruncation(t *testing.T) {
	_, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "seq -w 1 40; exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatal(result)
	}
	id := result["session"].(map[string]any)["id"].(string)

	var body map[string]any
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); {
		status, body = request(t, srv, token, "GET", "/v1/sessions/"+id+"/history?lines=5", nil)
		if status == 200 && body["truncated"] == true {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if status != 200 {
		t.Fatalf("history status %d: %v", status, body)
	}
	if body["truncated"] != true {
		t.Fatalf("expected line-limit truncation, got %v", body)
	}
}

func TestAlternateScreenPreservesPrimaryBufferInSnapshot(t *testing.T) {
	h, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "seq 1 100; printf '\\033[?1049hALT_ACTIVE'; sleep 30"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)

	stream := h.terminalStream(id)
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		if stream.alternate.Load() {
			break
		}
		time.Sleep(15 * time.Millisecond)
	}
	if !stream.alternate.Load() {
		t.Fatal("stream did not detect alternate screen")
	}

	conn, ctx := dialTerminalStream(t, srv, token, id, "device=macos&cols=80&rows=24")
	receive(t, ctx, conn, "ready")
	snap := collectStreamScrollback(t, ctx, conn)
	altIdx := strings.Index(snap, "\x1b[?1049h")
	if altIdx < 0 || !strings.Contains(snap[:altIdx], "78") || !strings.Contains(snap[:altIdx], "100") || !strings.Contains(snap[altIdx:], "ALT_ACTIVE") {
		t.Fatalf("alternate screen snapshot lost primary buffer or alt frame: %q", snap)
	}
}

func TestTerminalStreamSnapshotAndResumeJournal(t *testing.T) {
	h, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "printf 'STREAM_READY\\n'; exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)

	conn, ctx := dialTerminalStream(t, srv, token, id, "")
	ready := receive(t, ctx, conn, "ready")
	streamToken, _ := ready["streamToken"].(string)
	if streamToken == "" {
		t.Fatalf("stream ready missing token: %v", ready)
	}
	generation, _ := ready["generation"].(float64)
	snapshot := collectStreamScrollback(t, ctx, conn)
	if !strings.Contains(snapshot, "STREAM_READY") {
		t.Fatalf("stream snapshot missing seed output: %q", snapshot)
	}

	send(t, ctx, conn, map[string]any{"type": "writer.acquire"})
	lease := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]
	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": lease,
		"data":       base64.StdEncoding.EncodeToString([]byte("printf 'STREAM_ONE\\n'\n")),
	})
	var lastSequence uint64
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		m := receive(t, ctx, conn, "output")
		if seq, ok := m["sequence"].(float64); ok {
			lastSequence = uint64(seq)
		}
		part, _ := base64.StdEncoding.DecodeString(m["data"].(string))
		if strings.Contains(string(part), "STREAM_ONE") {
			break
		}
	}
	if lastSequence == 0 {
		t.Fatal("stream output did not advance the resume sequence")
	}
	_ = conn.CloseNow()

	if err := h.testWriteSession(id, []byte("printf 'STREAM_MISSED\\n'\n")); err != nil {
		t.Fatal(err)
	}
	deadline = time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		if stream := h.terminalStream(id); stream != nil {
			stream.mu.Lock()
			advanced := stream.seq > lastSequence
			stream.mu.Unlock()
			if advanced {
				break
			}
		}
		time.Sleep(20 * time.Millisecond)
	}

	resumedConn, resumedCtx := dialTerminalStream(
		t,
		srv,
		token,
		id,
		fmt.Sprintf("resume=%s&sequence=%d", streamToken, lastSequence),
	)
	resumedReady := receive(t, resumedCtx, resumedConn, "ready")
	if resumedReady["resumed"] != true {
		t.Fatalf("expected journal resume, got %v", resumedReady)
	}
	if resumedReady["generation"] == nil || generation == 0 {
		t.Fatalf("snapshot/resume generation missing: first=%v resumed=%v", ready, resumedReady)
	}
	var replay strings.Builder
	deadline = time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) && !strings.Contains(replay.String(), "STREAM_MISSED") {
		m := receive(t, resumedCtx, resumedConn, "output")
		part, err := base64.StdEncoding.DecodeString(m["data"].(string))
		if err != nil {
			t.Fatal(err)
		}
		replay.Write(part)
	}
	if !strings.Contains(replay.String(), "STREAM_MISSED") {
		t.Fatalf("resume journal omitted missed output: %q", replay.String())
	}
}

func collectStreamScrollback(t *testing.T, ctx context.Context, conn *websocket.Conn) string {
	t.Helper()
	var out bytes.Buffer
	for {
		m := receive(t, ctx, conn, "scrollback")
		part, err := base64.StdEncoding.DecodeString(m["data"].(string))
		if err != nil {
			t.Fatal(err)
		}
		out.Write(part)
		if more, _ := m["more"].(bool); !more {
			return out.String()
		}
	}
}

func TestTerminalStreamServesIndependentClientSnapshots(t *testing.T) {
	h, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "seq -w 1 40; exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, result)
	}
	id := result["session"].(map[string]any)["id"].(string)

	// A new session can be ready before the PTY has emitted its first
	// bytes. Both independent snapshots must be taken after the fixture
	// output exists, otherwise it correctly arrives as a later live frame.
	waitForTranscriptMarker(t, h, id, "40")

	mac, macCtx := dialTerminalStream(t, srv, token, id, "device=macos&cols=80&rows=24")
	receive(t, macCtx, mac, "ready")
	macSnapshot := collectStreamScrollback(t, macCtx, mac)
	if !strings.Contains(macSnapshot, "40") {
		t.Fatalf("mac stream snapshot missing latest output: %q", macSnapshot)
	}

	ios, iosCtx := dialTerminalStream(t, srv, token, id, "device=ios&cols=40&rows=12&fit=1")
	receive(t, iosCtx, ios, "ready")
	iosSnapshot := collectStreamScrollback(t, iosCtx, ios)
	if !strings.Contains(iosSnapshot, "40") {
		t.Fatalf("ios stream snapshot missing latest output: %q", iosSnapshot)
	}
}

func TestTerminalStreamRefreshViewerKeepsLiveOutput(t *testing.T) {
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

	conn, ctx := dialTerminalStream(t, srv, token, id, "")
	receive(t, ctx, conn, "ready")
	_ = collectStreamScrollback(t, ctx, conn)
	live := false
	for deadline := time.Now().Add(2 * time.Second); time.Now().Before(deadline); {
		h.mu.Lock()
		live = false
		for _, v := range h.viewers[id] {
			if v.streamViewer.Load() {
				live = true
			}
		}
		h.mu.Unlock()
		if live {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	if !live {
		t.Fatal("stream viewer never became live")
	}

	// The resync path already holds the viewer output lock. Re-entering it must
	// not freeze the stream, or every later chunk waits behind stream.mu.
	refreshed := make(chan struct{})
	go func() {
		stream := h.terminalStream(id)
		h.mu.Lock()
		var viewers []*viewer
		for _, v := range h.viewers[id] {
			viewers = append(viewers, v)
		}
		h.mu.Unlock()
		for _, v := range viewers {
			stream.refreshViewer(h, v)
		}
		close(refreshed)
	}()
	select {
	case <-refreshed:
	case <-time.After(2 * time.Second):
		t.Fatal("refreshTerminalStream deadlocked while resyncing a live viewer")
	}

	send(t, ctx, conn, map[string]any{"type": "writer.acquire"})
	lease := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]
	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": lease,
		"data":       base64.StdEncoding.EncodeToString([]byte("printf 'AFTER_REFRESH\\n'\n")),
	})
	var output strings.Builder
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) && !strings.Contains(output.String(), "AFTER_REFRESH") {
		m := receive(t, ctx, conn, "output")
		part, err := base64.StdEncoding.DecodeString(m["data"].(string))
		if err != nil {
			t.Fatal(err)
		}
		output.Write(part)
	}
	if !strings.Contains(output.String(), "AFTER_REFRESH") {
		t.Fatalf("live output stalled after refresh: %q", output.String())
	}
}

func TestAlternateStreamSnapshotOmitsPrimaryScrollback(t *testing.T) {
	emu := cvt.NewEmulator(40, 6)
	emu.SetScrollbackSize(100)
	defer emu.Close()
	_, _ = emu.Write([]byte("OLD_PRIMARY_FRAME\r\n"))
	for i := 0; i < 12; i++ {
		_, _ = emu.Write([]byte(fmt.Sprintf("line-%d\r\n", i)))
	}
	stream := &terminalStream{emu: emu, cols: 40, rows: 6}

	primary, _ := stream.snapshotLocked()
	if !bytes.Contains(primary, []byte("OLD_PRIMARY_FRAME")) {
		t.Fatalf("primary snapshot missing scrollback: %q", primary)
	}

	// tmux reports alternate_on, but the headless emulator can still hold the
	// primary buffer because the repaint does not replay DECSET 1049.
	stream.alternate.Store(true)
	alternate, _ := stream.snapshotLocked()
	if got := bytes.Count(alternate, []byte("OLD_PRIMARY_FRAME")); got != 1 {
		t.Fatalf("alternate replay should preserve normal history exactly once, got %d: %q", got, alternate)
	}
	if !bytes.Contains(alternate, []byte("\x1b[?1049h")) {
		t.Fatalf("alternate replay missing alternate-screen entry: %q", alternate)
	}
}

func TestAlternateStreamSnapshotPutsNormalBufferBeforeFrame(t *testing.T) {
	emu := cvt.NewEmulator(20, 4)
	defer emu.Close()
	_, _ = emu.Write([]byte("\x1b[?1049hALT_FRAME"))
	stream := &terminalStream{emu: emu, cols: 20, rows: 4, normalScreen: []string{"NORMAL_HISTORY"}}
	stream.alternate.Store(true)
	snapshot, _ := stream.snapshotLocked()
	normal := bytes.Index(snapshot, []byte("NORMAL_HISTORY"))
	alt := bytes.Index(snapshot, []byte("\x1b[?1049h"))
	if normal < 0 || alt < 0 || normal >= alt || !bytes.Contains(snapshot[alt:], []byte("ALT_FRAME")) {
		t.Fatalf("unexpected alternate replay ordering: %q", snapshot)
	}
}

func TestRenderScreenLineTrimsUnstyledPadding(t *testing.T) {
	line := uv.NewLine(40)
	line[0] = uv.Cell{Content: "A", Width: 1}
	if got := renderScreenLine(line); got != "A" {
		t.Fatalf("rendered line kept empty padding: %q", got)
	}
}

func TestCodexRolloutInSessionWindowAllowsResumedThread(t *testing.T) {
	minCreated := time.Date(2026, 12, 10, 7, 30, 0, 0, time.UTC)
	oldStart := minCreated.Add(-24 * time.Hour)
	recentWrite := minCreated.Add(5 * time.Minute)
	if !codexRolloutInSessionWindow(oldStart, recentWrite, minCreated) {
		t.Fatal("resumed thread written during the terminal session was rejected")
	}
	if codexRolloutInSessionWindow(oldStart, oldStart, minCreated) {
		t.Fatal("old rollout with no write during the session should be rejected")
	}
	newStart := minCreated.Add(time.Minute)
	if !codexRolloutInSessionWindow(newStart, newStart, minCreated) {
		t.Fatal("new rollout should be accepted")
	}
}

func TestSessionExitBroadcastsImmediatelyWithoutPoll(t *testing.T) {
	dir := t.TempDir()
	h := newTestHost(t, dir, "/bin/sh")
	record, err := h.Pair("https://localhost", "")
	if err != nil {
		t.Fatal(err)
	}
	token := record["token"].(string)
	srv := httptest.NewTLSServer(h)
	defer srv.Close()
	id := newSession(t, srv, token)
	conn, ctx := dialTerminal(t, srv, token, id)
	defer conn.CloseNow()
	receive(t, ctx, conn, "ready")
	if err := h.testWriteSession(id, []byte("exit 7\n")); err != nil {
		t.Fatal(err)
	}
	if event := receive(t, ctx, conn, "exit"); event["exitCode"] != float64(7) {
		t.Fatal(event)
	}
	reconnected, ctx := dialTerminal(t, srv, token, id)
	defer reconnected.CloseNow()
	receive(t, ctx, reconnected, "ready")
	if event := receive(t, ctx, reconnected, "exit"); event["exitCode"] != float64(7) {
		t.Fatal(event)
	}
}

func TestCoalesceTerminalOutputKeepsSyncFramesAtomicAndEchoImmediate(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	chunks := make(chan []byte, 8)
	var batches [][]byte
	done := make(chan struct{})
	go func() {
		defer close(done)
		coalesceTerminalOutput(ctx, chunks, func(batch []byte) {
			cp := make([]byte, len(batch))
			copy(cp, batch)
			batches = append(batches, cp)
		})
	}()

	// Small non-sync echo flushes immediately without waiting for more input.
	chunks <- []byte("a")
	time.Sleep(25 * time.Millisecond)

	// Split DEC Mode 2026 synchronized update across chunks coalesces into one atomic batch.
	chunks <- []byte("\x1b[?2026h\x1b[HLine1\r\n")
	time.Sleep(2 * time.Millisecond)
	chunks <- []byte("Line2\x1b[?2026l")
	close(chunks)
	<-done

	if len(batches) != 2 {
		t.Fatalf("expected 2 batches (immediate echo + atomic sync frame), got %d: %q", len(batches), batches)
	}
	if string(batches[0]) != "a" {
		t.Fatalf("unexpected first batch: %q", batches[0])
	}
	wantSync := "\x1b[?2026h\x1b[HLine1\r\nLine2\x1b[?2026l"
	if string(batches[1]) != wantSync {
		t.Fatalf("unexpected sync batch: got %q want %q", batches[1], wantSync)
	}

	// Escape markers split across chunk boundaries still update sync state accurately.
	inSync, tail := updateSyncOutputState(false, nil, []byte("abc\x1b[?20"))
	if inSync {
		t.Fatalf("expected inSync=false for incomplete begin marker")
	}
	inSync, tail = updateSyncOutputState(inSync, tail, []byte("26hpayload\x1b[?20"))
	if !inSync {
		t.Fatalf("expected inSync=true after completing begin marker across boundary")
	}
	inSync, _ = updateSyncOutputState(inSync, tail, []byte("26l"))
	if inSync {
		t.Fatalf("expected inSync=false after completing end marker across boundary")
	}
}

func TestDirectPtyEmitsSynchronizedOutputMarkers(t *testing.T) {
	h, srv, token := fixture(t)
	id := newSession(t, srv, token)
	conn, ctx := dialTerminal(t, srv, token, id)
	defer conn.CloseNow()
	receive(t, ctx, conn, "ready")
	_ = collectStreamScrollback(t, ctx, conn)

	if err := h.testWriteSession(id, []byte("printf '\\033[?2026h\\033[H\\033[2JSYNC_%s_OK\\033[?2026l\\n' FRAME\n")); err != nil {
		t.Fatal(err)
	}
	var all []byte
	for !bytes.Contains(all, []byte("SYNC_FRAME_OK")) {
		m := receive(t, ctx, conn, "output")
		part, err := base64.StdEncoding.DecodeString(m["data"].(string))
		if err != nil {
			t.Fatal(err)
		}
		all = append(all, part...)
	}
	if !bytes.Contains(all, syncOutputBegin) || !bytes.Contains(all, syncOutputEnd) {
		t.Fatalf("expected direct PTY output to include DEC 2026 sync markers, got %q", all)
	}
}

func TestFormatHistoryLinesScrollsByWrappedRows(t *testing.T) {
	lines := []string{
		strings.Repeat("a", 30),
		strings.Repeat("b", 30),
		strings.Repeat("c", 30),
	}
	out := string(formatHistoryLinesForScrollback(lines, 10, 10))
	if !strings.Contains(out, "\x1b[9S") {
		t.Fatalf("expected wrapped-row scroll count, got %q", out)
	}
	tall := string(formatHistoryLinesForScrollback(lines, 6, 10))
	if !strings.Contains(tall, "\x1b[5S") {
		t.Fatalf("expected viewport-capped scroll count, got %q", tall)
	}
}

func TestRemoteZshCreateAndMultiDeviceResizeDoesNotDuplicatePrompt(t *testing.T) {
	if _, err := exec.LookPath("/bin/zsh"); err != nil {
		t.Skip("/bin/zsh unavailable")
	}
	dir := t.TempDir()
	h := newTestHost(t, dir, "/bin/zsh")
	record, e := h.Pair("https://localhost", "")
	if e != nil {
		t.Fatal(e)
	}
	token := record["token"].(string)
	ctx, cancel := context.WithCancel(context.Background())
	go h.Monitor(ctx)
	srv := httptest.NewTLSServer(h)
	t.Cleanup(func() {
		cancel()
		srv.Close()
	})

	status, created := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      120,
		Rows:      36,
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, created)
	}
	id := created["session"].(map[string]any)["id"].(string)

	// Wait for zsh to draw its initial prompt into the single-source emulator.
	deadline := time.Now().Add(4 * time.Second)
	var initialPrompt string
	stream := h.terminalStream(id)
	for time.Now().Before(deadline) {
		lines, _, _ := stream.plainTextLines(20)
		for _, line := range lines {
			if trimmed := strings.TrimSpace(line); trimmed != "" {
				initialPrompt = trimmed
				break
			}
		}
		if initialPrompt != "" {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if initialPrompt == "" {
		t.Fatal("zsh never rendered initial prompt")
	}

	iosURL := "wss" + strings.TrimPrefix(srv.URL, "https") + "/v1/sessions/" + id + "/terminal?stream=1&device=ios&cols=44&rows=32&fit=1"
	iosCtx, iosCancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer iosCancel()
	iosConn, _, err := websocket.Dial(iosCtx, iosURL, &websocket.DialOptions{
		HTTPClient: srv.Client(),
		HTTPHeader: http.Header{"Authorization": {"Bearer " + token}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer iosConn.CloseNow()
	receive(t, iosCtx, iosConn, "ready")
	_ = collectStreamScrollback(t, iosCtx, iosConn)

	send(t, iosCtx, iosConn, map[string]any{"type": "writer.acquire"})
	iosLease := receive(t, iosCtx, iosConn, "writer")["writer"].(map[string]any)["leaseEpoch"]
	send(t, iosCtx, iosConn, map[string]any{"type": "resize", "force": true, "leaseEpoch": iosLease, "cols": 44, "rows": 16})
	receive(t, iosCtx, iosConn, "resized")

	macURL := "wss" + strings.TrimPrefix(srv.URL, "https") + "/v1/sessions/" + id + "/terminal?stream=1&device=macos&cols=140&rows=40"
	macCtx, macCancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer macCancel()
	macConn, _, err := websocket.Dial(macCtx, macURL, &websocket.DialOptions{
		HTTPClient: srv.Client(),
		HTTPHeader: http.Header{"Authorization": {"Bearer " + token}},
	})
	if err != nil {
		t.Fatal(err)
	}
	defer macConn.CloseNow()
	receive(t, macCtx, macConn, "ready")
	_ = collectStreamScrollback(t, macCtx, macConn)
	send(t, macCtx, macConn, map[string]any{"type": "viewport", "force": true, "cols": 140, "rows": 40})
	receive(t, macCtx, macConn, "resized")
	time.Sleep(150 * time.Millisecond)

	// Request fresh snapshots on both clients and check history: zero duplicate prompts!
	send(t, iosCtx, iosConn, map[string]any{"type": "scrollback.sync", "force": true})
	iosSnap := ansiEscapePattern.ReplaceAllString(collectStreamScrollback(t, iosCtx, iosConn), "")
	send(t, macCtx, macConn, map[string]any{"type": "scrollback.sync", "force": true})
	macSnap := ansiEscapePattern.ReplaceAllString(collectStreamScrollback(t, macCtx, macConn), "")

	if count := strings.Count(iosSnap, initialPrompt); count != 1 {
		t.Fatalf("iOS scrollback snapshot repeated prompt %d times (want 1): %q", count, iosSnap)
	}
	if count := strings.Count(macSnap, initialPrompt); count != 1 {
		t.Fatalf("macOS scrollback snapshot repeated prompt %d times (want 1): %q", count, macSnap)
	}

	histStatus, histBody := request(t, srv, token, "GET", "/v1/sessions/"+id+"/history", nil)
	if histStatus != 200 {
		t.Fatalf("history status %d", histStatus)
	}
	histText := histBody["text"].(string)
	if count := strings.Count(histText, initialPrompt); count != 1 {
		t.Fatalf("history repeated prompt %d times (want 1): %q", count, histText)
	}

	// Once real user input runs, resizing must preserve all real output in history.
	send(t, macCtx, macConn, map[string]any{"type": "writer.acquire", "takeover": true})
	macLease := receive(t, macCtx, macConn, "writer")["writer"].(map[string]any)["leaseEpoch"]
	send(t, macCtx, macConn, map[string]any{
		"type":       "input",
		"leaseEpoch": macLease,
		"data":       base64.StdEncoding.EncodeToString([]byte("echo KEEP_REAL_OUTPUT_42\n")),
	})
	deadline = time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		_, hb := request(t, srv, token, "GET", "/v1/sessions/"+id+"/history", nil)
		if strings.Contains(hb["text"].(string), "KEEP_REAL_OUTPUT_42") {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	send(t, macCtx, macConn, map[string]any{"type": "resize", "leaseEpoch": macLease, "cols": 100, "rows": 30})
	receive(t, macCtx, macConn, "resized")
	send(t, macCtx, macConn, map[string]any{"type": "scrollback.sync", "force": true})
	postInputSnap := ansiEscapePattern.ReplaceAllString(collectStreamScrollback(t, macCtx, macConn), "")
	if !strings.Contains(postInputSnap, "KEEP_REAL_OUTPUT_42") {
		t.Fatalf("expected real command output preserved after resize, got %q", postInputSnap)
	}
}
