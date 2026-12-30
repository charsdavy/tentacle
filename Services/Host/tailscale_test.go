package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"tailscale.com/client/tailscale/apitype"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
)

func TestSanitizeTailscaleHostname(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{"tentacle-host-MacBook-Pro.local", "tentacle-host-macbook-pro"},
		{"  My_Mac 01.local  ", "my-mac-01"},
		{"---...---", "tentacle-host"},
		{"", "tentacle-host"},
	}
	for _, tc := range cases {
		if got := sanitizeTailscaleHostname(tc.in); got != tc.want {
			t.Fatalf("sanitizeTailscaleHostname(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestEffectiveTailscaleHostname(t *testing.T) {
	cases := []struct {
		base           string
		acceptIncoming bool
		want           string
	}{
		{"tentacle-host-MacBook-Pro.local", true, "tentacle-host-macbook-pro"},
		{"tentacle-host-MacBook-Pro.local", false, "tentacle-client-macbook-pro"},
		{"tentacle-host", true, "tentacle-host"},
		{"tentacle-host", false, "tentacle-client"},
		{"tentacle-client-studio", true, "tentacle-host-studio"},
		{"tentacle-client-studio", false, "tentacle-client-studio"},
		{"custom-mac", true, "custom-mac"},
		{"custom-mac", false, "tentacle-client-custom-mac"},
	}
	for _, tc := range cases {
		if got := effectiveTailscaleHostname(tc.base, tc.acceptIncoming); got != tc.want {
			t.Fatalf("effectiveTailscaleHostname(%q, %v) = %q, want %q", tc.base, tc.acceptIncoming, got, tc.want)
		}
	}
}

func TestTailscaleSettingsPersistence(t *testing.T) {
	dir := t.TempDir()
	initial, err := readTailscaleSettings(dir)
	if err != nil {
		t.Fatalf("read default settings: %v", err)
	}
	if initial.Enabled || initial.acceptsIncoming() {
		t.Fatalf("expected disabled by default, got %+v", initial)
	}
	if initial.Hostname == "" {
		t.Fatalf("expected non-empty default hostname")
	}

	// Legacy JSON without acceptIncoming defaults acceptIncoming to enabled.
	if err := os.WriteFile(filepath.Join(dir, "tailscale-settings.json"), []byte(`{"enabled":true,"hostname":"tentacle-host-legacy"}`), 0600); err != nil {
		t.Fatal(err)
	}
	legacy, err := readTailscaleSettings(dir)
	if err != nil {
		t.Fatalf("read legacy settings: %v", err)
	}
	if !legacy.Enabled || !legacy.acceptsIncoming() || legacy.Hostname != "tentacle-host-legacy" {
		t.Fatalf("unexpected legacy settings: %+v", legacy)
	}

	// Explicit enabled=true, acceptIncoming=false (client-only mode).
	want := tailscaleSettings{Enabled: true, AcceptIncoming: boolPtr(false), Hostname: "Tentacle Host Studio.local"}
	if err := writeTailscaleSettings(dir, want); err != nil {
		t.Fatalf("write settings: %v", err)
	}
	got, err := readTailscaleSettings(dir)
	if err != nil {
		t.Fatalf("read written settings: %v", err)
	}
	if !got.Enabled || got.acceptsIncoming() || got.Hostname != "tentacle-host-studio" {
		t.Fatalf("unexpected settings: %+v", got)
	}

	// CLI flag updates accept-incoming independently.
	if err := runCLI([]string{"tailscale-settings", "--state-dir", dir, "--accept-incoming", "true"}); err != nil {
		t.Fatalf("runCLI accept-incoming=true: %v", err)
	}
	updated, err := readTailscaleSettings(dir)
	if err != nil {
		t.Fatal(err)
	}
	if !updated.Enabled || !updated.acceptsIncoming() {
		t.Fatalf("expected enabled and acceptIncoming after CLI update, got %+v", updated)
	}
	for _, enabled := range []string{"false", "true"} {
		if err := runCLI([]string{"tailscale-settings", "--state-dir", dir, "--enabled", enabled}); err != nil {
			t.Fatal(err)
		}
	}
	restarted, err := readTailscaleSettings(dir)
	if err != nil || !restarted.Enabled || restarted.acceptsIncoming() {
		t.Fatal("client restart should not restore inbound access")
	}
}

func TestTailscaleLogoutOfflineClearsState(t *testing.T) {
	dir := t.TempDir()
	if err := writeTailscaleSettings(dir, tailscaleSettings{Enabled: true, AcceptIncoming: boolPtr(true), Hostname: "tentacle-host-test"}); err != nil {
		t.Fatal(err)
	}
	tsDir := tailscaleStateDir(dir)
	if err := os.MkdirAll(tsDir, 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(tsDir, "tailscaled.state"), []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}
	bridgePath := tailscaleClientBridgePath(dir)
	if err := os.WriteFile(bridgePath, []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}

	if err := runTailscaleLogoutCLI(dir); err != nil {
		t.Fatalf("logout failed: %v", err)
	}
	got, err := readTailscaleSettings(dir)
	if err != nil {
		t.Fatal(err)
	}
	if got.Enabled || got.acceptsIncoming() {
		t.Fatalf("expected disabled after logout, got %+v", got)
	}
	if _, err := os.Stat(tsDir); !os.IsNotExist(err) {
		t.Fatalf("expected tsnet state directory removed, got err=%v", err)
	}
	if _, err := os.Stat(bridgePath); !os.IsNotExist(err) {
		t.Fatalf("expected tailscale-client.json removed, got err=%v", err)
	}
}

func TestMapIPNStatus(t *testing.T) {
	running := mapIPNStatus("tentacle-host-mac", true, &ipnstate.Status{
		BackendState:   "Running",
		AuthURL:        "https://login.tailscale.com/stale",
		TailscaleIPs:   []netip.Addr{netip.MustParseAddr("fd7a:115c:a1e0::1"), netip.MustParseAddr("100.80.1.2")},
		Self:           &ipnstate.PeerStatus{ID: "nSelf123", UserID: tailcfg.UserID(42), DNSName: "tentacle-host-mac.tail1234.ts.net."},
		User:           map[tailcfg.UserID]tailcfg.UserProfile{42: {LoginName: "alice@example.com"}},
		CurrentTailnet: &ipnstate.TailnetStatus{Name: "alice@example.com"},
	})
	if running.State != "running" || !running.AcceptIncoming || running.NodeID != "nSelf123" || running.IPv4 != "100.80.1.2" || running.DNSName != "tentacle-host-mac.tail1234.ts.net" || running.Tailnet != "alice@example.com" || running.AccountLoginName != "alice@example.com" || running.AuthURL != "" {
		t.Fatalf("unexpected running status: %+v", running)
	}

	needsLogin := mapIPNStatus("tentacle-client-mac", false, &ipnstate.Status{
		BackendState: "NeedsLogin",
		AuthURL:      "https://login.tailscale.com/a/abc123",
	})
	if needsLogin.State != "needsLogin" || needsLogin.AcceptIncoming || needsLogin.AuthURL != "https://login.tailscale.com/a/abc123" {
		t.Fatalf("unexpected needsLogin status: %+v", needsLogin)
	}
}

func TestVerifySameAccountTailscalePeer(t *testing.T) {
	selfUID := tailcfg.UserID(42)

	peer, ok := verifySameAccountTailscalePeer(selfUID, &apitype.WhoIsResponse{
		Node: &tailcfg.Node{
			StableID:     "nPeer123",
			User:         selfUID,
			ComputedName: "tentacle-ios-iphone",
		},
		UserProfile: &tailcfg.UserProfile{LoginName: "alice@example.com"},
	})
	if !ok || peer.NodeID != "nPeer123" || peer.HostName != "tentacle-ios-iphone" || peer.LoginName != "alice@example.com" {
		t.Fatalf("expected valid same-account peer, got ok=%v peer=%+v", ok, peer)
	}

	// Reject different user
	if _, ok := verifySameAccountTailscalePeer(selfUID, &apitype.WhoIsResponse{
		Node: &tailcfg.Node{StableID: "nOther", User: tailcfg.UserID(99)},
	}); ok {
		t.Fatalf("expected different user to be rejected")
	}

	// Reject tagged node
	if _, ok := verifySameAccountTailscalePeer(selfUID, &apitype.WhoIsResponse{
		Node: &tailcfg.Node{StableID: "nTag", User: selfUID, Tags: []string{"tag:server"}},
	}); ok {
		t.Fatalf("expected tagged node to be rejected")
	}

	// Reject expired node
	if _, ok := verifySameAccountTailscalePeer(selfUID, &apitype.WhoIsResponse{
		Node: &tailcfg.Node{StableID: "nExp", User: selfUID, Expired: true},
	}); ok {
		t.Fatalf("expected expired node to be rejected")
	}

	// Reject zero self user ID
	if _, ok := verifySameAccountTailscalePeer(0, &apitype.WhoIsResponse{
		Node: &tailcfg.Node{StableID: "nZero", User: selfUID},
	}); ok {
		t.Fatalf("expected zero self user ID to be rejected")
	}
}

func TestTailscaleAuthorizeEndpoint(t *testing.T) {
	dir := t.TempDir()
	h := newTestHost(t, dir, "/bin/zsh")
	if _, _, err := ensureTLS(dir); err != nil {
		t.Fatalf("ensureTLS: %v", err)
	}

	token := "ts-secret-device-token-1234567890"
	sum := sha256.Sum256([]byte(token))
	hashHex := hex.EncodeToString(sum[:])

	payload, _ := json.Marshal(map[string]string{
		"clientId":    "ts-ios-device-1",
		"name":        "Alice iPhone",
		"tokenSHA256": hashHex,
	})

	// Without Tailscale peer context (e.g. LAN/loopback), must be rejected with 401.
	reqNoPeer := httptest.NewRequest(http.MethodPost, "/v1/tailscale/authorize", bytes.NewReader(payload))
	reqNoPeer.RemoteAddr = "192.168.1.50:12345"
	recNoPeer := httptest.NewRecorder()
	h.ServeHTTP(recNoPeer, reqNoPeer)
	if recNoPeer.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 without Tailscale peer context, got %d: %s", recNoPeer.Code, recNoPeer.Body.String())
	}

	// With verified same-account Tailscale peer context, must authorize and return hostId + pin.
	reqPeer := httptest.NewRequest(http.MethodPost, "/v1/tailscale/authorize", bytes.NewReader(payload))
	reqPeer.RemoteAddr = "100.64.0.9:54321"
	reqPeer.Header.Set("X-Tentacle-Client-Model", "iPhone%2016%20Pro")
	reqPeer.Header.Set("X-Tentacle-Client-Platform", "iOS")
	reqPeer = reqPeer.WithContext(withTailscalePeer(reqPeer.Context(), tailscalePeerIdentity{
		NodeID:    "nPeer123",
		HostName:  "tentacle-ios-iphone",
		UserID:    tailcfg.UserID(42),
		LoginName: "alice@example.com",
	}))
	recPeer := httptest.NewRecorder()
	h.ServeHTTP(recPeer, reqPeer)
	if recPeer.Code != http.StatusOK {
		t.Fatalf("expected 200 with Tailscale peer context, got %d: %s", recPeer.Code, recPeer.Body.String())
	}

	clients := approvedClients(dir)
	if len(clients) != 1 || clients[0].Name != "Alice iPhone" || clients[0].DeviceModel != "iPhone 16 Pro" || clients[0].Platform != "iOS" || clients[0].LastConnectedAt == nil {
		t.Fatalf("expected Tailscale grant metadata and lastConnectedAt, got %+v", clients)
	}

	var resp struct {
		ProtocolVersion   int      `json:"protocolVersion"`
		HostID            string   `json:"hostId"`
		Name              string   `json:"name"`
		CertificateSHA256 string   `json:"certificateSHA256"`
		Capabilities      []string `json:"capabilities"`
	}
	if err := json.Unmarshal(recPeer.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode response: %v", err)
	}
	if resp.ProtocolVersion != 1 || resp.HostID != h.db.HostID || len(resp.CertificateSHA256) != 64 {
		t.Fatalf("unexpected authorize response: %+v", resp)
	}

	for _, test := range []struct {
		name   string
		peer   tailscalePeerIdentity
		status int
	}{
		{"LAN", tailscalePeerIdentity{}, 401},
		{"different node", tailscalePeerIdentity{NodeID: "other", UserID: 42}, 401},
		{"different account", tailscalePeerIdentity{NodeID: "nPeer123", UserID: 7}, 401},
		{"verified node", tailscalePeerIdentity{NodeID: "nPeer123", UserID: 42}, 200},
	} {
		t.Run(test.name, func(t *testing.T) {
			req := httptest.NewRequest("GET", "/v1/info", nil)
			if test.peer.NodeID != "" {
				req = req.WithContext(withTailscalePeer(req.Context(), test.peer))
			}
			req.Header.Set("Authorization", "Bearer "+token)
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			if rec.Code != test.status {
				t.Fatalf("status %d, want %d", rec.Code, test.status)
			}
		})
	}
}

func TestTailscaleRevocationRequiresHostApproval(t *testing.T) {
	dir := t.TempDir()
	h := newTestHost(t, dir, "/bin/sh")
	authorize := func(node, client, token string) int {
		t.Helper()
		digest := sha256.Sum256([]byte(token))
		body, err := json.Marshal(map[string]string{"clientId": client, "name": "Phone", "tokenSHA256": hex.EncodeToString(digest[:])})
		if err != nil {
			t.Fatal(err)
		}
		req := httptest.NewRequest(http.MethodPost, "/v1/tailscale/authorize", bytes.NewReader(body))
		req = req.WithContext(withTailscalePeer(req.Context(), tailscalePeerIdentity{NodeID: node, UserID: 42}))
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		return rec.Code
	}
	if authorize("node-A", "first-install", "old") != 200 {
		t.Fatal("initial authorization failed")
	}
	clients := approvedClients(dir)
	if len(clients) != 1 {
		t.Fatal(clients)
	}
	if err := accessCLI(dir, "access-revoke", "", clients[0].ClientID); err != nil {
		t.Fatal(err)
	}
	authorized := func(token string) bool {
		_, ok := h.findAuthorizedClient(token, tailscalePeerIdentity{NodeID: "node-A", UserID: 42})
		return ok
	}
	if authorize("node-A", "second-install", "new") != 403 || authorized("old") || authorized("new") {
		t.Fatal("revoked node was authorized before approval")
	}
	if authorize("node-B", "first-install", "other") != 200 {
		t.Fatal("independent node affected")
	}
	pending := pendingAccess(dir)
	if len(pending) != 1 || pending[0].NodeID != "node-A" {
		t.Fatal(pending)
	}
	if err := accessCLI(dir, "access-approve", pending[0].ID, ""); err != nil {
		t.Fatal(err)
	}
	if authorize("node-A", "second-install", "reconnected") != 200 || !authorized("reconnected") {
		t.Fatal("explicitly approved node could not reconnect")
	}
	// An upgraded Host has no verified node identity for old automatic grants.
	if err := writeApprovedAccessGrant(dir, "ts-legacy", "ts-legacy", "Legacy", strings.Repeat("a", 64), h.db.HostID, ""); err != nil {
		t.Fatal(err)
	}
	if err := accessCLI(dir, "access-revoke", "", "ts-legacy"); err != nil {
		t.Fatal(err)
	}
	if authorize("unbound", "ts-legacy", "legacy-retry") != 403 {
		t.Fatal("unbound legacy device silently reauthorized")
	}
	if authorize("node-B", "first-install", "known") != 200 {
		t.Fatal("known unaffected node blocked")
	}
}

func TestLogoutInvalidatesOnlyTailscaleGrants(t *testing.T) {
	dir := t.TempDir()
	for _, g := range []accessGrant{
		{ID: "tsnode-test", ClientID: "tsnode-test", NodeID: "device", Status: "approved"},
		{ID: "ts-legacy", ClientID: "ts-legacy", Status: "approved"},
		{ID: "tsnode-denied", ClientID: "tsnode-denied", NodeID: "denied", Status: "revoked"},
		{ID: "request", ClientID: "manual", Status: "approved"},
		{ID: "tsnode-pending", ClientID: "tsnode-pending", NodeID: "pending", Status: "pending"},
	} {
		kind := "access-clients"
		if g.Status == "pending" {
			kind = "access-requests"
		}
		if err := os.MkdirAll(filepath.Join(dir, kind), 0700); err != nil {
			t.Fatal(err)
		}
		if err := atomicJSON(filepath.Join(dir, kind, g.ClientID+".json"), g); err != nil {
			t.Fatal(err)
		}
	}
	if err := runTailscaleLogoutCLI(dir); err != nil {
		t.Fatal(err)
	}
	if len(accessList(dir, "access-requests")) != 0 || len(accessList(dir, "access-clients")) != 2 ||
		len(approvedClients(dir)) != 1 || approvedClients(dir)[0].ClientID != "manual" {
		t.Fatal("logout did not isolate automatic grants")
	}
	if g, err := accessRead(dir, "access-clients", "tsnode-denied"); err != nil || g.Status != "revoked" {
		t.Fatal("lost revocation")
	}
}

func TestStopListeningClosesUpgradedSockets(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	server := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ws, err := websocket.Accept(w, r, nil)
		if err != nil {
			return
		}
		defer ws.CloseNow()
		_, _, _ = ws.Read(ctx)
	}))
	ln := newInboundListener(server.Listener)
	server.Listener = ln
	server.Config.BaseContext = func(net.Listener) context.Context { return ln.ctx }
	server.StartTLS()
	defer server.Close()
	controller := tailscaleController{ln: ln, httpServer: server.Config, listening: true}
	ws, _, err := websocket.Dial(ctx, "wss"+strings.TrimPrefix(server.URL, "https"), &websocket.DialOptions{HTTPClient: server.Client()})
	if err != nil {
		t.Fatal(err)
	}
	defer ws.CloseNow()
	closed := ws.CloseRead(ctx)
	if err := ws.Ping(ctx); err != nil {
		t.Fatal(err)
	}
	controller.stopListening()
	controller.stopListening()
	select {
	case <-closed.Done():
		if ctx.Err() != nil || controller.listening {
			t.Fatal("listener failed to shut down")
		}
	case <-time.After(time.Second):
		t.Fatal("upgraded connection outlived the inbound toggle")
	}
}
