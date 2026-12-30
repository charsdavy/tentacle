package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestAccessGrantCLIAuthorizesAndRevokesClient(t *testing.T) {
	dir := t.TempDir()
	h := newTestHost(t, dir, "/bin/zsh")

	rawToken := "test-client-random-bearer-token-32bytes"
	sum := sha256.Sum256([]byte(rawToken))
	tokenHash := hex.EncodeToString(sum[:])

	input, _ := json.Marshal(map[string]string{
		"id":          "req-1",
		"clientId":    "iphone-client-1",
		"name":        "My iPhone",
		"tokenSHA256": tokenHash,
	})
	var out bytes.Buffer
	if err := accessGrantCLI(dir, bytes.NewReader(input), &out); err != nil {
		t.Fatalf("accessGrantCLI failed: %v", err)
	}

	var result struct {
		HostID            string `json:"hostId"`
		CertificateSHA256 string `json:"certificateSHA256"`
	}
	if err := json.Unmarshal(out.Bytes(), &result); err != nil {
		t.Fatalf("decode output failed: %v", err)
	}
	if result.HostID != h.db.HostID {
		t.Fatalf("unexpected hostId: got %q want %q", result.HostID, h.db.HostID)
	}
	if len(result.CertificateSHA256) != 64 {
		t.Fatalf("expected 64-hex pin, got %q", result.CertificateSHA256)
	}
	if !h.clientAuthorized(rawToken) {
		t.Fatalf("expected granted token to be authorized")
	}
	if h.clientAuthorized("wrong-token") {
		t.Fatalf("expected wrong token to be rejected")
	}

	// Revoke via existing access-revoke command
	if err := accessCLI(dir, "access-revoke", "", "iphone-client-1"); err != nil {
		t.Fatalf("access-revoke failed: %v", err)
	}
	if h.clientAuthorized(rawToken) {
		t.Fatalf("expected revoked token to be rejected")
	}
}

func TestAuthorizedClientMetadataAndLastConnectedTracking(t *testing.T) {
	dir := t.TempDir()
	h := newTestHost(t, dir, "/bin/sh")
	h.touchInterval = 10 * time.Millisecond

	// 1. Pairing via headers captures deviceModel & platform on pending request and carries through approval.
	invite, err := h.PairInvite("https://127.0.0.1:8443", strings.Repeat("a", 64))
	if err != nil {
		t.Fatalf("PairInvite failed: %v", err)
	}
	inviteToken := invite["token"].(string)

	iosToken := "ios-device-token-secret-123456"
	iosHash := sha256.Sum256([]byte(iosToken))
	pairBody, _ := json.Marshal(map[string]string{
		"id":          "pair-req-ios",
		"clientId":    "ios-client-1",
		"name":        "张三的 iPhone",
		"tokenSHA256": hex.EncodeToString(iosHash[:]),
	})
	pairReq := httptest.NewRequest(http.MethodPost, "/v1/pairing", bytes.NewReader(pairBody))
	pairReq.Header.Set("Authorization", "Bearer "+inviteToken)
	pairReq.Header.Set("X-Tentacle-Client-Name", "%E5%BC%A0%E4%B8%89%E7%9A%84%20iPhone")
	pairReq.Header.Set("X-Tentacle-Client-Model", "iPhone%2016%20Pro")
	pairReq.Header.Set("X-Tentacle-Client-Platform", "iOS")
	pairRec := httptest.NewRecorder()
	h.ServeHTTP(pairRec, pairReq)
	if pairRec.Code != http.StatusCreated {
		t.Fatalf("pairing failed: %d %s", pairRec.Code, pairRec.Body.String())
	}

	pending := pendingAccess(dir)
	if len(pending) != 1 || pending[0].DeviceModel != "iPhone 16 Pro" || pending[0].Platform != "iOS" || pending[0].Name != "张三的 iPhone" {
		t.Fatalf("unexpected pending request metadata: %+v", pending)
	}

	if err := accessCLI(dir, "access-approve", "pair-req-ios", ""); err != nil {
		t.Fatalf("access-approve failed: %v", err)
	}
	approved, err := accessRead(dir, "access-clients", "ios-client-1")
	if err != nil {
		t.Fatalf("accessRead failed: %v", err)
	}
	if approved.DeviceModel != "iPhone 16 Pro" || approved.Platform != "iOS" || approved.LastConnectedAt != nil {
		t.Fatalf("unexpected newly approved grant before first connect: %+v", approved)
	}

	// Authenticated request records lastConnectedAt.
	infoReq := httptest.NewRequest(http.MethodGet, "/v1/info", nil)
	infoReq.Header.Set("Authorization", "Bearer "+iosToken)
	infoReq.Header.Set("X-Tentacle-Client-Name", "%E5%BC%A0%E4%B8%89%E7%9A%84%20iPhone")
	infoReq.Header.Set("X-Tentacle-Client-Model", "iPhone%2016%20Pro")
	infoReq.Header.Set("X-Tentacle-Client-Platform", "iOS")
	infoRec := httptest.NewRecorder()
	h.ServeHTTP(infoRec, infoReq)
	if infoRec.Code != http.StatusOK {
		t.Fatalf("GET /v1/info failed: %d %s", infoRec.Code, infoRec.Body.String())
	}
	connected, err := accessRead(dir, "access-clients", "ios-client-1")
	if err != nil {
		t.Fatalf("accessRead after connect failed: %v", err)
	}
	if connected.LastConnectedAt == nil {
		t.Fatalf("expected lastConnectedAt to be recorded after authenticated request")
	}

	// 2. Legacy client without model/platform/timestamp gets backfilled on next authenticated request.
	legacyToken := "legacy-mac-token-secret-789012"
	legacyHash := sha256.Sum256([]byte(legacyToken))
	legacyGrant := accessGrant{
		ID:          "legacy-mac",
		ClientID:    "legacy-mac",
		Name:        "本机终端",
		TokenSHA256: hex.EncodeToString(legacyHash[:]),
		HostID:      h.db.HostID,
		Status:      "approved",
	}
	if err := atomicJSON(dir+"/access-clients/legacy-mac.json", legacyGrant); err != nil {
		t.Fatalf("write legacy grant failed: %v", err)
	}

	time.Sleep(1100 * time.Millisecond)
	macReq := httptest.NewRequest(http.MethodGet, "/v1/info", nil)
	macReq.Header.Set("Authorization", "Bearer "+legacyToken)
	macReq.Header.Set("X-Tentacle-Client-Name", "Chars%E2%80%99s%20MacBook%20Pro")
	macReq.Header.Set("X-Tentacle-Client-Model", "MacBook%20Pro%20%2814-inch%2C%20Nov%202024%29")
	macReq.Header.Set("X-Tentacle-Client-Platform", "macOS")
	macRec := httptest.NewRecorder()
	h.ServeHTTP(macRec, macReq)
	if macRec.Code != http.StatusOK {
		t.Fatalf("legacy GET /v1/info failed: %d %s", macRec.Code, macRec.Body.String())
	}
	backfilled, err := accessRead(dir, "access-clients", "legacy-mac")
	if err != nil {
		t.Fatalf("accessRead backfilled failed: %v", err)
	}
	if backfilled.Name != "Chars’s MacBook Pro" || backfilled.DeviceModel != "MacBook Pro (14-inch, Nov 2024)" || backfilled.Platform != "macOS" || backfilled.LastConnectedAt == nil {
		t.Fatalf("unexpected backfilled grant: %+v", backfilled)
	}

	// 3. approvedClients sorts most recently connected first.
	clients := approvedClients(dir)
	if len(clients) != 2 || clients[0].ClientID != "legacy-mac" || clients[1].ClientID != "ios-client-1" {
		t.Fatalf("expected legacy-mac (most recent) before ios-client-1, got %+v", clients)
	}
}

func TestLocalAuthorizeStoresDeviceMetadata(t *testing.T) {
	h, _, _ := fixture(t)
	runtime := runtimeInfo{PID: os.Getpid(), Start: processStart(os.Getpid()), BaseURL: "https://127.0.0.1:8443", HostID: h.db.HostID}
	if err := atomicJSON(h.dir+"/runtime.json", runtime); err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256([]byte("local-mac-with-meta"))
	payload, _ := json.Marshal(map[string]string{
		"tokenSHA256": hex.EncodeToString(sum[:]),
		"name":        "Studio Mac",
		"deviceModel": "Mac Studio (2025)",
		"platform":    "macOS",
	})
	var out bytes.Buffer
	if err := authorizeLocal(h.dir, bytes.NewReader(payload), &out); err != nil {
		t.Fatalf("authorizeLocal failed: %v", err)
	}
	clients := approvedClients(h.dir)
	if len(clients) != 1 {
		t.Fatalf("expected 1 client, got %+v", clients)
	}
	if clients[0].Name != "Studio Mac" || clients[0].DeviceModel != "Mac Studio (2025)" || clients[0].Platform != "macOS" || clients[0].LastConnectedAt == nil {
		t.Fatalf("unexpected local grant metadata: %+v", clients[0])
	}
}

func TestAccessGrantCLIRejectsInvalidInput(t *testing.T) {
	dir := t.TempDir()
	_ = newTestHost(t, dir, "/bin/zsh")
	cases := []string{
		`{}`,
		`{"clientId":"../bad","name":"iPhone","tokenSHA256":"` + strings.Repeat("a", 64) + `"}`,
		`{"clientId":"ok","name":"iPhone","tokenSHA256":"not-a-sha256"}`,
		`{"clientId":"ok","name":"","tokenSHA256":"` + strings.Repeat("a", 64) + `"}`,
	}
	for _, tc := range cases {
		var out bytes.Buffer
		if err := accessGrantCLI(dir, strings.NewReader(tc), &out); err == nil {
			t.Fatalf("expected error for input %s", tc)
		}
	}
}

func TestLostSessionRejectsTerminalUpgradeWith410(t *testing.T) {
	dir := t.TempDir()
	h := newTestHost(t, dir, "/bin/zsh")
	pair, err := h.Pair("https://127.0.0.1:8443", strings.Repeat("a", 64))
	if err != nil {
		t.Fatalf("Pair failed: %v", err)
	}
	token := pair["token"].(string)
	h.mu.Lock()
	h.db.Sessions["lost-session-1"] = &Session{ID: "lost-session-1", Title: "Old Shell", Cwd: dir, State: "lost", Cols: 80, Rows: 24}
	h.mu.Unlock()

	req := httptest.NewRequest(http.MethodGet, "/v1/sessions/lost-session-1/terminal", nil)
	req.Header.Set("Authorization", "Bearer "+token)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusGone {
		t.Fatalf("expected HTTP 410 for lost session, got %d: %s", rec.Code, rec.Body.String())
	}
}

func TestReconcileAndLiveDirectoryUnderMinimalCLocale(t *testing.T) {
	t.Setenv("LANG", "")
	t.Setenv("LC_ALL", "")
	t.Setenv("LC_CTYPE", "")
	t.Setenv("TERM", "dumb")

	dir := t.TempDir()
	h := newTestHost(t, dir, "/bin/zsh")

	pair, err := h.Pair("https://127.0.0.1:8443", strings.Repeat("b", 64))
	if err != nil {
		t.Fatalf("Pair failed: %v", err)
	}
	token := pair["token"].(string)

	body := `{"requestId":"gui-locale-create-1","title":"Shell","cwd":"` + dir + `","cols":80,"rows":24,"command":["/bin/sleep","30"]}`
	req := httptest.NewRequest(http.MethodPost, "/v1/sessions", strings.NewReader(body))
	req.Header.Set("Authorization", "Bearer "+token)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusCreated {
		t.Fatalf("expected 201, got %d: %s", rec.Code, rec.Body.String())
	}
	var created struct {
		Session Session `json:"session"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &created); err != nil {
		t.Fatalf("decode created session failed: %v", err)
	}
	if created.Session.State != "running" {
		t.Fatalf("expected newly created session state to be running under C locale, got %q", created.Session.State)
	}
}

func TestNoAlternateScreenAndDesktopSizePreservedForMobileWriter(t *testing.T) {
	h, srv, token := fixture(t)
	status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      120,
		Rows:      36,
		Command:   []string{"/bin/sh", "-i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, out)
	}
	id := out["session"].(map[string]any)["id"].(string)

	dialWithQuery := func(query string) (*websocket.Conn, context.Context) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		t.Cleanup(cancel)
		u := "wss" + strings.TrimPrefix(srv.URL, "https") + "/v1/sessions/" + id + "/terminal?" + query
		conn, _, err := websocket.Dial(ctx, u, &websocket.DialOptions{
			HTTPClient: srv.Client(),
			HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}},
		})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = conn.CloseNow() })
		return conn, ctx
	}

	macConn, macCtx := dialWithQuery("device=macos&cols=120&rows=36")
	macReady := receive(t, macCtx, macConn, "ready")
	if macReady["desktopAttached"] != true {
		t.Fatalf("expected desktopAttached=true, got %v", macReady)
	}

	// Verify initial snapshot never traps client in alternate screen (CSI ?1049h).
	snap := collectStreamScrollback(t, macCtx, macConn)
	if strings.Contains(snap, "\x1b[?1049h") {
		t.Fatalf("unexpected alternate screen escape in initial snapshot: %q", snap)
	}

	// Mobile attaches and takes over input while Mac is still attached.
	iosConn, iosCtx := dialWithQuery("device=ios&cols=48&rows=16")
	iosReady := receive(t, iosCtx, iosConn, "ready")
	if iosReady["desktopAttached"] != true {
		t.Fatalf("expected iOS ready to report desktopAttached=true, got %v", iosReady)
	}
	send(t, iosCtx, iosConn, map[string]any{"type": "writer.acquire", "takeover": true})
	writerMsg := receive(t, iosCtx, iosConn, "writer")
	epoch := writerMsg["writer"].(map[string]any)["leaseEpoch"]

	// Default mobile resize MUST NOT shrink Mac's 120x36 PTY window.
	send(t, iosCtx, iosConn, map[string]any{"type": "resize", "leaseEpoch": epoch, "cols": 48, "rows": 16})
	resized := receive(t, iosCtx, iosConn, "resized")
	if resized["cols"] != float64(120) || resized["rows"] != float64(36) {
		t.Fatalf("expected desktop size 120x36 preserved, got %v", resized)
	}
	cols, rows, err := h.testSessionSize(id)
	if err != nil || cols != 120 || rows != 36 {
		t.Fatalf("expected PTY window 120x36, got %dx%d (%v)", cols, rows, err)
	}

	// Explicit force=true mobile resize DOES resize tmux when requested.
	send(t, iosCtx, iosConn, map[string]any{"type": "resize", "force": true, "leaseEpoch": epoch, "cols": 54, "rows": 24})
	forced := receive(t, iosCtx, iosConn, "resized")
	if forced["cols"] != float64(54) || forced["rows"] != float64(24) {
		t.Fatalf("expected forced resize 54x24, got %v", forced)
	}
}

func TestMobileFitAdaptsOnConnectAndRestoresDesktopOnDisconnectAndReclaim(t *testing.T) {
	h, srv, token := fixture(t)
	status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       t.TempDir(),
		Cols:      120,
		Rows:      36,
		Command:   []string{"/bin/sh", "-i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, out)
	}
	id := out["session"].(map[string]any)["id"].(string)

	dialWithQuery := func(query string) (*websocket.Conn, context.Context) {
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		t.Cleanup(cancel)
		u := "wss" + strings.TrimPrefix(srv.URL, "https") + "/v1/sessions/" + id + "/terminal?" + query
		conn, _, err := websocket.Dial(ctx, u, &websocket.DialOptions{
			HTTPClient: srv.Client(),
			HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}},
		})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = conn.CloseNow() })
		return conn, ctx
	}

	macConn, macCtx := dialWithQuery("device=macos&cols=120&rows=36")
	_ = receive(t, macCtx, macConn, "ready")

	// Mobile connects with fit=1 while desktop is attached in background: tmux immediately fits mobile width.
	iosConn, iosCtx := dialWithQuery("device=ios&cols=52&rows=28&fit=1")
	iosReady := receive(t, iosCtx, iosConn, "ready")
	if iosReady["cols"] != float64(52) || iosReady["rows"] != float64(28) {
		t.Fatalf("expected ready with fitted 52x28, got %v", iosReady)
	}
	macResized := receive(t, macCtx, macConn, "resized")
	if macResized["cols"] != float64(52) || macResized["rows"] != float64(28) {
		t.Fatalf("expected mac to observe resized 52x28, got %v", macResized)
	}
	cols, rows, err := h.testSessionSize(id)
	if err != nil || cols != 52 || rows != 28 {
		t.Fatalf("expected PTY window 52x28 on mobile fit connect, got %dx%d (%v)", cols, rows, err)
	}

	// Mobile viewport updates (e.g. font pinch / rotation) resize tmux even without writer takeover.
	send(t, iosCtx, iosConn, map[string]any{"type": "viewport", "force": true, "cols": 58, "rows": 30})
	iosResized := receive(t, iosCtx, iosConn, "resized")
	if iosResized["cols"] != float64(58) || iosResized["rows"] != float64(30) {
		t.Fatalf("expected mobile viewport resize 58x30, got %v", iosResized)
	}
	_ = receive(t, macCtx, macConn, "resized")

	// Desktop explicitly reclaiming viewport (returning to Mac) restores desktop width immediately.
	send(t, macCtx, macConn, map[string]any{"type": "viewport", "force": true, "cols": 120, "rows": 36})
	macRestored := receive(t, macCtx, macConn, "resized")
	if macRestored["cols"] != float64(120) || macRestored["rows"] != float64(36) {
		t.Fatalf("expected desktop reclaim 120x36, got %v", macRestored)
	}
	_ = receive(t, iosCtx, iosConn, "resized")

	// Mobile re-fits, then disconnects -> Host automatically restores desktop width 120x36.
	send(t, iosCtx, iosConn, map[string]any{"type": "viewport", "force": true, "cols": 54, "rows": 28})
	_ = receive(t, iosCtx, iosConn, "resized")
	_ = receive(t, macCtx, macConn, "resized")

	_ = iosConn.Close(websocket.StatusNormalClosure, "bye")
	autoRestored := receive(t, macCtx, macConn, "resized")
	if autoRestored["cols"] != float64(120) || autoRestored["rows"] != float64(36) {
		t.Fatalf("expected automatic desktop restore 120x36 on mobile disconnect, got %v", autoRestored)
	}
	cols, rows, err = h.testSessionSize(id)
	if err != nil || cols != 120 || rows != 36 {
		t.Fatalf("expected PTY window restored to 120x36, got %dx%d (%v)", cols, rows, err)
	}
}
