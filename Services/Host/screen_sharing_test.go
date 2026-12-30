package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestRemoteManagementMarkerReadsState(t *testing.T) {
	dir := t.TempDir()
	for _, tc := range []struct {
		content string
		want    bool
	}{
		{"enabled\n", true},
		{"ENABLED", true},
		{"disabled\n", false},
		{"DISABLED", false},
	} {
		path := filepath.Join(dir, "RemoteManagement.launchd")
		if err := os.WriteFile(path, []byte(tc.content), 0o600); err != nil {
			t.Fatal(err)
		}
		if got := remoteManagementMarkerEnabled(path); got != tc.want {
			t.Fatalf("content %q: got %v, want %v", tc.content, got, tc.want)
		}
	}
	if remoteManagementMarkerEnabled(filepath.Join(dir, "missing")) {
		t.Fatal("missing marker reported enabled")
	}
}

func TestUsableConsoleUsername(t *testing.T) {
	for _, tc := range []struct {
		raw  string
		want string
	}{
		{"fh\n", "fh"},
		{" alice ", "alice"},
		{"root\n", ""},
		{"loginwindow\n", ""},
		{"_mbsetupuser\n", ""},
		{"", ""},
	} {
		if got := usableConsoleUsername(tc.raw); got != tc.want {
			t.Fatalf("%q: got %q, want %q", tc.raw, got, tc.want)
		}
	}
}

func newTestScreenSharingHost(t *testing.T) (*Host, string) {
	t.Helper()
	dir := t.TempDir()
	h := newTestHost(t, dir, "/bin/zsh")
	token := "screen-sharing-test-token"
	h.tokenHash = sha256.Sum256([]byte(token))
	h.tokenEnabled = true
	return h, token
}

func TestScreenSharingSettingsDefaultsAndPersistence(t *testing.T) {
	dir := t.TempDir()
	s, err := readScreenSharingSettings(dir)
	if err != nil {
		t.Fatalf("read default settings: %v", err)
	}
	if s.Enabled || !s.LockOnDisconnect {
		t.Fatalf("unexpected defaults: %+v", s)
	}
	want := screenSharingSettings{Enabled: true, LockOnDisconnect: false}
	if err := writeScreenSharingSettings(dir, want); err != nil {
		t.Fatalf("write settings: %v", err)
	}
	got, err := readScreenSharingSettings(dir)
	if err != nil {
		t.Fatalf("read written settings: %v", err)
	}
	if got != want {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestScreenSharingDisabledRejectsTunnelAndLock(t *testing.T) {
	h, token := newTestScreenSharingHost(t)
	h.screenSharingProbeFn = func() (bool, bool) { return true, true }
	srv := httptest.NewServer(h)
	defer srv.Close()

	req, _ := http.NewRequest("GET", srv.URL+"/v1/screen-sharing/status", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("status request: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		t.Fatalf("status code = %d, want 200", resp.StatusCode)
	}
	var st screenSharingStatus
	if err := json.NewDecoder(resp.Body).Decode(&st); err != nil {
		t.Fatalf("decode status: %v", err)
	}
	if st.Enabled || !st.LockOnDisconnect || !st.SystemListening || !st.RemoteManagementEnabled {
		t.Fatalf("unexpected status: %+v", st)
	}

	lockReq, _ := http.NewRequest("POST", srv.URL+"/v1/screen-sharing/lock", nil)
	lockReq.Header.Set("Authorization", "Bearer "+token)
	lockResp, err := http.DefaultClient.Do(lockReq)
	if err != nil {
		t.Fatalf("lock request: %v", err)
	}
	lockResp.Body.Close()
	if lockResp.StatusCode != 403 {
		t.Fatalf("lock status when disabled = %d, want 403", lockResp.StatusCode)
	}

	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/v1/screen-sharing/tunnel"
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_, wsResp, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{
		HTTPHeader: http.Header{"Authorization": {"Bearer " + token}},
	})
	if err == nil {
		t.Fatalf("expected disabled tunnel dial to fail")
	}
	if wsResp == nil || wsResp.StatusCode != 403 {
		t.Fatalf("expected 403 when screen sharing disabled, got resp=%v err=%v", wsResp, err)
	}
}

func TestScreenSharingBinaryTunnelEchoLockAndLimit(t *testing.T) {
	h, token := newTestScreenSharingHost(t)
	if err := writeScreenSharingSettings(h.dir, screenSharingSettings{
		Enabled:          true,
		LockOnDisconnect: true,
	}); err != nil {
		t.Fatalf("write settings: %v", err)
	}

	// Mock local RFB/VNC server that sends a greeting and echoes subsequent bytes.
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock rfb: %v", err)
	}
	defer ln.Close()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = conn.Write([]byte("RFB 003.889\n"))
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()

	var lockCalls atomic.Int32
	h.screenSharingDialAddr = ln.Addr().String()
	h.screenSharingLockFn = func() error {
		lockCalls.Add(1)
		return nil
	}

	srv := httptest.NewServer(h)
	defer srv.Close()

	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http") + "/v1/screen-sharing/tunnel"
	headers := http.Header{"Authorization": {"Bearer " + token}}

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	ws1, _, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: headers})
	if err != nil {
		t.Fatalf("dial ws1: %v", err)
	}

	// Verify RFB banner arrives as binary WebSocket frame.
	mt, banner, err := ws1.Read(ctx)
	if err != nil {
		t.Fatalf("read banner: %v", err)
	}
	if mt != websocket.MessageBinary || string(banner) != "RFB 003.889\n" {
		t.Fatalf("unexpected banner: type=%v data=%q", mt, banner)
	}

	// Verify round-trip binary payload.
	payload := []byte("RFB 003.889\n\x01\x02\x03\x04")
	if err := ws1.Write(ctx, websocket.MessageBinary, payload); err != nil {
		t.Fatalf("write payload: %v", err)
	}
	mt, echoed, err := ws1.Read(ctx)
	if err != nil {
		t.Fatalf("read echo: %v", err)
	}
	if mt != websocket.MessageBinary || !bytes.Equal(echoed, payload) {
		t.Fatalf("unexpected echo: type=%v data=%x", mt, echoed)
	}

	// Open second concurrent tunnel (allowed), then verify third fails with 429.
	ws2, _, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: headers})
	if err != nil {
		t.Fatalf("dial ws2: %v", err)
	}
	_, _, _ = ws2.Read(ctx)

	_, resp3, err := websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPHeader: headers})
	if err == nil {
		t.Fatalf("expected 3rd tunnel to be rejected")
	}
	if resp3 == nil || resp3.StatusCode != 429 {
		t.Fatalf("expected 429 on 3rd tunnel, got resp=%v err=%v", resp3, err)
	}

	// Close ws1 — ws2 is still active so lock should NOT trigger yet.
	_ = ws1.Close(websocket.StatusNormalClosure, "done")
	time.Sleep(100 * time.Millisecond)
	if lockCalls.Load() != 0 {
		t.Fatalf("lock triggered while second tunnel still active: %d", lockCalls.Load())
	}

	// Close ws2 — last tunnel closed, lockOnDisconnect should trigger once.
	_ = ws2.Close(websocket.StatusNormalClosure, "done")
	deadline := time.Now().Add(2 * time.Second)
	for lockCalls.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(25 * time.Millisecond)
	}
	if lockCalls.Load() != 1 {
		t.Fatalf("lock calls = %d, want 1", lockCalls.Load())
	}
}

func TestDisplaySleepIsNotConfirmedLock(t *testing.T) {
	dir := t.TempDir()
	if err := atomicJSON(screenSharingSettingsPath(dir), screenSharingSettings{Enabled: true}); err != nil {
		t.Fatal(err)
	}
	h := &Host{dir: dir, screenSharingLockFn: func() error { return nil }}
	rec := httptest.NewRecorder()
	h.screenSharingLockHandler(rec, httptest.NewRequest("POST", "/", nil))
	var result map[string]bool
	if err := json.Unmarshal(rec.Body.Bytes(), &result); err != nil || rec.Code != 200 || !result["displaySleepRequested"] || result["locked"] {
		t.Fatalf("display sleep was misreported: %s", rec.Body)
	}
}
