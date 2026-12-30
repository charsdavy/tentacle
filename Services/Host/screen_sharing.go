package main

import (
	"context"
	"encoding/json"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/user"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
)

const (
	defaultScreenSharingTargetAddr = "127.0.0.1:5900"
	maxScreenSharingTunnels        = 2
	screenSharingDialTimeout       = 5 * time.Second
	screenSharingWSReadLimit       = 16 << 20 // 16 MiB binary RFB frames
)

type screenSharingSettings struct {
	Enabled          bool `json:"enabled"`
	LockOnDisconnect bool `json:"lockOnDisconnect"`
}

type screenSharingStatus struct {
	Enabled                 bool   `json:"enabled"`
	LockOnDisconnect        bool   `json:"lockOnDisconnect"`
	SystemListening         bool   `json:"systemListening"`
	RemoteManagementEnabled bool   `json:"remoteManagementEnabled"`
	SystemUsername          string `json:"systemUsername,omitempty"`
	ActiveConnections       int    `json:"activeConnections"`
}

type screenSharingTunnel struct {
	id     string
	cancel context.CancelFunc
	ws     *websocket.Conn
	tcp    net.Conn
	once   sync.Once
}

func (t *screenSharingTunnel) stop() {
	t.once.Do(func() {
		if t.cancel != nil {
			t.cancel()
		}
		if t.tcp != nil {
			_ = t.tcp.Close()
		}
		if t.ws != nil {
			_ = t.ws.CloseNow()
		}
	})
}

func screenSharingSettingsPath(dir string) string {
	return filepath.Join(dir, "screen-sharing-settings.json")
}

func readScreenSharingSettings(dir string) (screenSharingSettings, error) {
	s := screenSharingSettings{
		Enabled:          false,
		LockOnDisconnect: true,
	}
	b, err := os.ReadFile(screenSharingSettingsPath(dir))
	if os.IsNotExist(err) {
		return s, nil
	}
	if err != nil {
		return s, err
	}
	if err := json.Unmarshal(b, &s); err != nil {
		return s, err
	}
	return s, nil
}

func writeScreenSharingSettings(dir string, s screenSharingSettings) error {
	return atomicJSON(screenSharingSettingsPath(dir), s)
}

func (h *Host) screenSharingTargetAddr() string {
	if h.screenSharingDialAddr != "" {
		return h.screenSharingDialAddr
	}
	return defaultScreenSharingTargetAddr
}

func (h *Host) probeSystemScreenSharing() (listening bool, remoteManagement bool) {
	if h.screenSharingProbeFn != nil {
		return h.screenSharingProbeFn()
	}
	conn, err := net.DialTimeout("tcp", h.screenSharingTargetAddr(), 350*time.Millisecond)
	if err == nil {
		listening = true
		_ = conn.Close()
	}
	remoteManagement = detectRemoteManagementEnabled()
	return listening, remoteManagement
}

func detectRemoteManagementEnabled() bool {
	if runtime.GOOS != "darwin" {
		return false
	}
	for _, marker := range []string{
		"/etc/RemoteManagement.launchd",
		"/Library/Application Support/Apple/Remote Desktop/RemoteManagement.launchd",
	} {
		if remoteManagementMarkerEnabled(marker) {
			return true
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	if err := exec.CommandContext(ctx, "/usr/bin/pgrep", "-x", "ARDAgent").Run(); err == nil {
		return true
	}
	return false
}

func remoteManagementMarkerEnabled(path string) bool {
	b, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	// The marker can remain after Remote Management is switched off.
	// Its contents, unlike its existence, track the current state.
	return !strings.EqualFold(strings.TrimSpace(string(b)), "disabled")
}

func currentSystemUsername() string {
	if runtime.GOOS == "darwin" {
		// The Host may run as a login item or helper for an account that is not
		// the one owning the GUI session. Screen Sharing authenticates the
		// console user, so resolve /dev/console instead of user.Current().
		if out, err := exec.Command("/usr/bin/stat", "-f", "%Su", "/dev/console").Output(); err == nil {
			if name := usableConsoleUsername(string(out)); name != "" {
				return name
			}
		}
	}
	if u, err := user.Current(); err == nil && u.Username != "" {
		return u.Username
	}
	return os.Getenv("USER")
}

func usableConsoleUsername(raw string) string {
	name := strings.TrimSpace(raw)
	switch strings.ToLower(name) {
	case "", "root", "loginwindow", "_mbsetupuser":
		return ""
	default:
		return name
	}
}

func lockSystemScreen() error {
	if runtime.GOOS != "darwin" {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	return exec.CommandContext(ctx, "/usr/bin/pmset", "displaysleepnow").Run()
}

func (h *Host) triggerScreenLock() error {
	if h.screenSharingLockFn != nil {
		return h.screenSharingLockFn()
	}
	return lockSystemScreen()
}

func (h *Host) closeAllScreenSharingTunnels() {
	h.screenSharingMu.Lock()
	tunnels := make([]*screenSharingTunnel, 0, len(h.screenSharingTunnels))
	for id, t := range h.screenSharingTunnels {
		// A pending dial has no resources yet. Removing its reservation causes
		// the handler to close both sockets as soon as the dial finishes.
		if t.cancel != nil {
			tunnels = append(tunnels, t)
		}
		delete(h.screenSharingTunnels, id)
	}
	h.screenSharingMu.Unlock()
	for _, t := range tunnels {
		t.stop()
	}
}

func (h *Host) screenSharingStatusSnapshot() screenSharingStatus {
	settings, err := readScreenSharingSettings(h.dir)
	if err != nil {
		settings = screenSharingSettings{Enabled: false, LockOnDisconnect: true}
	}
	listening, remoteManagement := h.probeSystemScreenSharing()
	h.screenSharingMu.Lock()
	active := len(h.screenSharingTunnels)
	h.screenSharingMu.Unlock()
	return screenSharingStatus{
		Enabled:                 settings.Enabled,
		LockOnDisconnect:        settings.LockOnDisconnect,
		SystemListening:         listening,
		RemoteManagementEnabled: remoteManagement,
		SystemUsername:          currentSystemUsername(),
		ActiveConnections:       active,
	}
}

func (h *Host) screenSharingStatusHandler(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, 200, h.screenSharingStatusSnapshot())
}

func (h *Host) screenSharingLockHandler(w http.ResponseWriter, _ *http.Request) {
	settings, err := readScreenSharingSettings(h.dir)
	if err != nil || !settings.Enabled {
		fail(w, 403, "SCREEN_SHARING_DISABLED", "Screen sharing is disabled on this Mac")
		return
	}
	if err := h.triggerScreenLock(); err != nil {
		fail(w, 500, "LOCK_FAILED", "Could not request remote display sleep")
		return
	}
	writeJSON(w, 200, map[string]any{"locked": false, "displaySleepRequested": true})
}

func (h *Host) screenSharingTunnel(w http.ResponseWriter, r *http.Request) {
	settings, err := readScreenSharingSettings(h.dir)
	if err != nil || !settings.Enabled {
		fail(w, 403, "SCREEN_SHARING_DISABLED", "Screen sharing is disabled on this Mac")
		return
	}

	h.screenSharingMu.Lock()
	if len(h.screenSharingTunnels) >= maxScreenSharingTunnels {
		h.screenSharingMu.Unlock()
		fail(w, 429, "TOO_MANY_TUNNELS", "Too many active screen sharing sessions")
		return
	}
	tunnelID := newID()
	t := &screenSharingTunnel{id: tunnelID}
	h.screenSharingTunnels[tunnelID] = t
	h.screenSharingMu.Unlock()

	cleanupRegistration := func() {
		h.screenSharingMu.Lock()
		delete(h.screenSharingTunnels, tunnelID)
		h.screenSharingMu.Unlock()
	}

	// Only dial the hardcoded local RFB/Screen Sharing server (127.0.0.1:5900).
	// Client input never influences the target host or port.
	dialer := &net.Dialer{Timeout: screenSharingDialTimeout}
	tcpConn, err := dialer.DialContext(r.Context(), "tcp", h.screenSharingTargetAddr())
	if err != nil {
		cleanupRegistration()
		fail(w, 503, "SCREEN_SHARING_UNAVAILABLE", "macOS Remote Management or Screen Sharing is not enabled on this Mac")
		return
	}
	if tc, ok := tcpConn.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
	}

	wsConn, err := websocket.Accept(w, r, &websocket.AcceptOptions{
		CompressionMode: websocket.CompressionDisabled,
	})
	if err != nil {
		_ = tcpConn.Close()
		cleanupRegistration()
		return
	}
	wsConn.SetReadLimit(screenSharingWSReadLimit)

	ctx, cancel := context.WithCancel(r.Context())
	h.screenSharingMu.Lock()
	t.cancel = cancel
	t.ws = wsConn
	t.tcp = tcpConn
	stillRegistered := h.screenSharingTunnels[tunnelID] == t
	h.screenSharingMu.Unlock()
	if !stillRegistered {
		t.stop()
		return
	}

	defer t.stop()

	// Enforce live device-token revocation and host toggle changes every second.
	go func() {
		ticker := time.NewTicker(1 * time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				if !h.authenticated(r) {
					t.stop()
					return
				}
				if current, err := readScreenSharingSettings(h.dir); err != nil || !current.Enabled {
					t.stop()
					return
				}
			}
		}
	}()

	wsNetConn := websocket.NetConn(ctx, wsConn, websocket.MessageBinary)

	var exchanged atomic.Bool
	var wg sync.WaitGroup
	wg.Add(2)

	// TCP (screensharingd) -> WebSocket (client)
	go func() {
		defer wg.Done()
		buf := make([]byte, 64*1024)
		for {
			n, rerr := tcpConn.Read(buf)
			if n > 0 {
				exchanged.Store(true)
				if _, werr := wsNetConn.Write(buf[:n]); werr != nil {
					t.stop()
					return
				}
			}
			if rerr != nil {
				t.stop()
				return
			}
		}
	}()

	// WebSocket (client) -> TCP (screensharingd)
	go func() {
		defer wg.Done()
		buf := make([]byte, 64*1024)
		for {
			n, rerr := wsNetConn.Read(buf)
			if n > 0 {
				exchanged.Store(true)
				if _, werr := tcpConn.Write(buf[:n]); werr != nil {
					t.stop()
					return
				}
			}
			if rerr != nil {
				t.stop()
				return
			}
		}
	}()

	wg.Wait()
	t.stop()

	// Remove and count atomically: simultaneous exits must not both see a peer.
	h.screenSharingMu.Lock()
	delete(h.screenSharingTunnels, tunnelID)
	last := len(h.screenSharingTunnels) == 0
	h.screenSharingMu.Unlock()
	if last && exchanged.Load() {
		if current, err := readScreenSharingSettings(h.dir); err == nil && current.LockOnDisconnect {
			_ = h.triggerScreenLock()
		}
	}
}
