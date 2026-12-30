package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"tailscale.com/client/tailscale/apitype"
	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
)

type tailscalePeerIdentity struct {
	NodeID    string
	HostName  string
	UserID    tailcfg.UserID
	LoginName string
}

type tailscalePeerContextKeyType struct{}

var tailscalePeerContextKey = tailscalePeerContextKeyType{}

func withTailscalePeer(ctx context.Context, peer tailscalePeerIdentity) context.Context {
	return context.WithValue(ctx, tailscalePeerContextKey, peer)
}

func tailscalePeerFromContext(ctx context.Context) (tailscalePeerIdentity, bool) {
	peer, ok := ctx.Value(tailscalePeerContextKey).(tailscalePeerIdentity)
	return peer, ok
}

func verifySameAccountTailscalePeer(selfUserID tailcfg.UserID, who *apitype.WhoIsResponse) (tailscalePeerIdentity, bool) {
	if selfUserID == 0 || who == nil || who.Node == nil {
		return tailscalePeerIdentity{}, false
	}
	if who.Node.IsTagged() || who.Node.Expired || who.Node.User == 0 || who.Node.User != selfUserID {
		return tailscalePeerIdentity{}, false
	}
	login := ""
	if who.UserProfile != nil {
		login = who.UserProfile.LoginName
	}
	name := who.Node.ComputedName
	if name == "" {
		name = strings.TrimSuffix(who.Node.Name, ".")
	}
	return tailscalePeerIdentity{
		NodeID:    string(who.Node.StableID),
		HostName:  name,
		UserID:    who.Node.User,
		LoginName: login,
	}, true
}

type tailscaleSettings struct {
	Enabled        bool   `json:"enabled"`
	AcceptIncoming *bool  `json:"acceptIncoming,omitempty"`
	Hostname       string `json:"hostname,omitempty"`
}

func boolPtr(v bool) *bool { return &v }

func (s tailscaleSettings) acceptsIncoming() bool {
	return s.Enabled && s.AcceptIncoming != nil && *s.AcceptIncoming
}

type tailscaleStatus struct {
	Enabled          bool   `json:"enabled"`
	AcceptIncoming   bool   `json:"acceptIncoming"`
	Listening        bool   `json:"listening"`
	State            string `json:"state"`
	NodeID           string `json:"nodeId,omitempty"`
	Hostname         string `json:"hostname,omitempty"`
	AccountLoginName string `json:"accountLoginName,omitempty"`
	AuthURL          string `json:"authURL,omitempty"`
	IPv4             string `json:"ipv4,omitempty"`
	DNSName          string `json:"dnsName,omitempty"`
	Tailnet          string `json:"tailnet,omitempty"`
	Error            string `json:"error,omitempty"`
}

type tailscaleClientBridge struct {
	PID          int    `json:"pid"`
	ProcessStart string `json:"processStart"`
	Generation   uint64 `json:"generation"`
	ProxyHost    string `json:"proxyHost"`
	ProxyPort    int    `json:"proxyPort"`
	ProxyUser    string `json:"proxyUser"`
	ProxyPass    string `json:"proxyPass"`
	LocalAPIPass string `json:"localAPIPass"`
}

func defaultTailscaleHostname() string {
	raw, err := os.Hostname()
	if err != nil {
		return "tentacle-host"
	}
	return sanitizeTailscaleHostname("tentacle-host-" + raw)
}

func effectiveTailscaleHostname(base string, acceptIncoming bool) string {
	clean := sanitizeTailscaleHostname(base)
	if acceptIncoming {
		if clean == "tentacle-host" || strings.HasPrefix(clean, "tentacle-host-") {
			return clean
		}
		if clean == "tentacle-client" {
			return "tentacle-host"
		}
		if strings.HasPrefix(clean, "tentacle-client-") {
			return sanitizeTailscaleHostname("tentacle-host-" + strings.TrimPrefix(clean, "tentacle-client-"))
		}
		return clean
	}
	if clean == "tentacle-host" {
		return "tentacle-client"
	}
	if strings.HasPrefix(clean, "tentacle-host-") {
		return sanitizeTailscaleHostname("tentacle-client-" + strings.TrimPrefix(clean, "tentacle-host-"))
	}
	if clean == "tentacle-client" || strings.HasPrefix(clean, "tentacle-client-") {
		return clean
	}
	return sanitizeTailscaleHostname("tentacle-client-" + clean)
}

func sanitizeTailscaleHostname(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	s = strings.TrimSuffix(s, ".local")
	var b strings.Builder
	lastDash := false
	for _, r := range s {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'):
			b.WriteRune(r)
			lastDash = false
		case r == '-' || r == '_' || r == ' ' || r == '.':
			if b.Len() > 0 && !lastDash {
				b.WriteByte('-')
				lastDash = true
			}
		}
		if b.Len() >= 63 {
			break
		}
	}
	out := strings.Trim(b.String(), "-")
	if out == "" {
		return "tentacle-host"
	}
	return out
}

func readTailscaleSettings(dir string) (tailscaleSettings, error) {
	s := tailscaleSettings{
		Enabled:        false,
		AcceptIncoming: boolPtr(false),
		Hostname:       defaultTailscaleHostname(),
	}
	b, err := os.ReadFile(filepath.Join(dir, "tailscale-settings.json"))
	if os.IsNotExist(err) {
		return s, nil
	}
	if err != nil {
		return s, err
	}
	s.AcceptIncoming = nil
	if err = json.Unmarshal(b, &s); err != nil {
		return s, err
	}
	// Backwards compatibility: older settings files only had {"enabled": true}
	// and always meant accepting incoming Tailscale connections.
	if s.AcceptIncoming == nil {
		s.AcceptIncoming = boolPtr(s.Enabled)
	}
	if strings.TrimSpace(s.Hostname) == "" {
		s.Hostname = defaultTailscaleHostname()
	} else {
		s.Hostname = sanitizeTailscaleHostname(s.Hostname)
	}
	return s, nil
}

func writeTailscaleSettings(dir string, s tailscaleSettings) error {
	if s.AcceptIncoming == nil {
		s.AcceptIncoming = boolPtr(false)
	}
	if strings.TrimSpace(s.Hostname) == "" {
		s.Hostname = defaultTailscaleHostname()
	} else {
		s.Hostname = sanitizeTailscaleHostname(s.Hostname)
	}
	return atomicJSON(filepath.Join(dir, "tailscale-settings.json"), s)
}

func tailscaleLogoutRequestPath(dir string) string {
	return filepath.Join(dir, "tailscale-logout.req")
}

func tailscaleClientBridgePath(dir string) string {
	return filepath.Join(dir, "tailscale-client.json")
}

func tailscaleStateDir(dir string) string {
	return filepath.Join(dir, "tsnet")
}

func runTailscaleLogoutCLI(dir string) error {
	s, err := readTailscaleSettings(dir)
	if err != nil {
		return err
	}
	s.Enabled = false
	s.AcceptIncoming = boolPtr(false)
	if err := writeTailscaleSettings(dir, s); err != nil {
		return err
	}
	if r, err := readRuntime(dir); err == nil && r.Start != "" && processStart(r.PID) == r.Start {
		reqPath := tailscaleLogoutRequestPath(dir)
		if err := os.WriteFile(reqPath, []byte("logout\n"), 0600); err != nil {
			return err
		}
		for range 40 {
			if _, statErr := os.Stat(reqPath); os.IsNotExist(statErr) {
				break
			}
			time.Sleep(100 * time.Millisecond)
		}
		if _, err := os.Stat(reqPath); !os.IsNotExist(err) {
			return errors.New("Tailscale logout is still pending")
		}
		return nil
	}
	_ = os.Remove(tailscaleLogoutRequestPath(dir))
	_ = os.Remove(tailscaleClientBridgePath(dir))
	if err := invalidateTailscaleGrants(dir); err != nil {
		return err
	}
	return os.RemoveAll(tailscaleStateDir(dir))
}

type tailscaleController struct {
	dir       string
	port      string
	tlsConfig *tls.Config
	handler   http.Handler

	mu             sync.Mutex
	srv            *tsnet.Server
	httpServer     *http.Server
	ln             net.Listener
	activeHostname string
	selfUserID     tailcfg.UserID
	loginRequested bool
	starting       bool
	listening      bool
	generation     uint64
	status         tailscaleStatus
	onChange       func()
}

func newTailscaleController(dir, port string, tlsConfig *tls.Config, handler http.Handler, onChange func()) *tailscaleController {
	return &tailscaleController{
		dir:       dir,
		port:      port,
		tlsConfig: tlsConfig,
		handler:   handler,
		status:    tailscaleStatus{Enabled: false, AcceptIncoming: false, Listening: false, State: "off"},
		onChange:  onChange,
	}
}

func (c *tailscaleController) stopListening() {
	c.mu.Lock()
	httpSrv := c.httpServer
	ln := c.ln
	c.httpServer = nil
	c.ln = nil
	c.listening = false
	c.mu.Unlock()

	if httpSrv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		_ = httpSrv.Shutdown(ctx)
		cancel()
	}
	if ln != nil {
		_ = ln.Close()
	}
}

func (c *tailscaleController) close() {
	c.mu.Lock()
	srv := c.srv
	httpSrv := c.httpServer
	ln := c.ln
	c.srv = nil
	c.httpServer = nil
	c.ln = nil
	c.activeHostname = ""
	c.selfUserID = 0
	c.loginRequested = false
	c.starting = false
	c.listening = false
	c.mu.Unlock()

	_ = os.Remove(tailscaleClientBridgePath(c.dir))

	if httpSrv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		_ = httpSrv.Shutdown(ctx)
		cancel()
	}
	if ln != nil {
		_ = ln.Close()
	}
	if srv != nil {
		_ = srv.Close()
	}
}

func (c *tailscaleController) handleLogoutIfRequested() bool {
	reqPath := tailscaleLogoutRequestPath(c.dir)
	if _, err := os.Stat(reqPath); err != nil {
		return false
	}

	c.mu.Lock()
	srv := c.srv
	c.mu.Unlock()

	c.stopListening()
	if srv != nil {
		if lc, err := srv.LocalClient(); err == nil {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			_ = lc.Logout(ctx)
			cancel()
		}
	}
	c.close()
	if err := invalidateTailscaleGrants(c.dir); err != nil {
		c.setStartError("", false, err)
		return true // Leave the request pending and retry before starting a node.
	}
	if err := os.RemoveAll(tailscaleStateDir(c.dir)); err != nil {
		c.setStartError("", false, err)
		return true
	}
	_ = os.Remove(reqPath)

	s, err := readTailscaleSettings(c.dir)
	if err == nil && (s.Enabled || s.acceptsIncoming()) {
		s.Enabled = false
		s.AcceptIncoming = boolPtr(false)
		_ = writeTailscaleSettings(c.dir, s)
	}

	c.mu.Lock()
	c.status = tailscaleStatus{Enabled: false, AcceptIncoming: false, Listening: false, State: "off", Hostname: s.Hostname}
	c.mu.Unlock()
	return true
}

func (c *tailscaleController) update() tailscaleStatus {
	if c.handleLogoutIfRequested() {
		c.mu.Lock()
		st := c.status
		c.mu.Unlock()
		return st
	}

	settings, err := readTailscaleSettings(c.dir)
	if err != nil {
		c.close()
		st := tailscaleStatus{Enabled: false, AcceptIncoming: false, Listening: false, State: "error", Error: err.Error()}
		c.mu.Lock()
		c.status = st
		c.mu.Unlock()
		return st
	}

	if !settings.Enabled {
		c.close()
		st := tailscaleStatus{Enabled: false, AcceptIncoming: false, Listening: false, State: "off", Hostname: settings.Hostname}
		c.mu.Lock()
		c.status = st
		c.mu.Unlock()
		return st
	}

	acceptIncoming := settings.acceptsIncoming()
	// Do not wait for a successful LocalAPI status query to enforce opt-out.
	if !acceptIncoming {
		c.stopListening()
	}
	targetHostname := effectiveTailscaleHostname(settings.Hostname, acceptIncoming)

	c.mu.Lock()
	hasServer := c.srv != nil
	alreadyStarting := c.starting
	c.mu.Unlock()

	if !hasServer && !alreadyStarting {
		c.startAsync(targetHostname, acceptIncoming)
	}

	return c.refreshStatus(targetHostname, acceptIncoming)
}

func (c *tailscaleController) startAsync(hostname string, acceptIncoming bool) {
	c.mu.Lock()
	if c.srv != nil || c.starting {
		c.mu.Unlock()
		return
	}
	c.starting = true
	c.status = tailscaleStatus{Enabled: true, AcceptIncoming: acceptIncoming, Listening: false, State: "starting", Hostname: hostname}
	c.mu.Unlock()

	go func() {
		tsDir := tailscaleStateDir(c.dir)
		if err := os.MkdirAll(tsDir, 0700); err != nil {
			c.setStartError(hostname, acceptIncoming, err)
			return
		}
		_ = os.Chmod(tsDir, 0700)

		srv := &tsnet.Server{
			Hostname: hostname,
			Dir:      tsDir,
			Logf:     func(string, ...any) {},
		}
		if err := srv.Start(); err != nil {
			_ = srv.Close()
			c.setStartError(hostname, acceptIncoming, err)
			return
		}

		loopAddr, proxyCred, localAPICred, loopErr := srv.Loopback()
		if loopErr != nil {
			_ = srv.Close()
			c.setStartError(hostname, acceptIncoming, loopErr)
			return
		}
		proxyHost, proxyPortStr, splitErr := net.SplitHostPort(loopAddr)
		proxyPort, portErr := strconv.Atoi(proxyPortStr)
		if splitErr != nil || portErr != nil || proxyPort <= 0 {
			_ = srv.Close()
			c.setStartError(hostname, acceptIncoming, errors.New("invalid embedded Tailscale loopback address"))
			return
		}

		c.mu.Lock()
		c.generation++
		gen := c.generation
		c.srv = srv
		c.activeHostname = hostname
		c.starting = false
		c.loginRequested = false
		c.listening = false
		c.mu.Unlock()

		bridge := tailscaleClientBridge{
			PID:          os.Getpid(),
			ProcessStart: processStart(os.Getpid()),
			Generation:   gen,
			ProxyHost:    proxyHost,
			ProxyPort:    proxyPort,
			ProxyUser:    "tsnet",
			ProxyPass:    proxyCred,
			LocalAPIPass: localAPICred,
		}
		if err := atomicJSON(tailscaleClientBridgePath(c.dir), bridge); err != nil {
			c.close()
			c.setStartError(hostname, acceptIncoming, err)
			return
		}

		// Re-check whether Tailscale was disabled while Start() was in flight.
		if s, err := readTailscaleSettings(c.dir); err != nil || !s.Enabled {
			c.close()
			return
		}
		c.notifyChanged()
	}()
}

func (c *tailscaleController) setStartError(hostname string, acceptIncoming bool, err error) {
	c.mu.Lock()
	c.starting = false
	c.status = tailscaleStatus{
		Enabled:        true,
		AcceptIncoming: acceptIncoming,
		Listening:      false,
		State:          "error",
		Hostname:       hostname,
		Error:          err.Error(),
	}
	c.mu.Unlock()
	c.notifyChanged()
}

func (c *tailscaleController) notifyChanged() {
	if c.onChange != nil {
		c.onChange()
	}
}

func (c *tailscaleController) refreshStatus(targetHostname string, acceptIncoming bool) tailscaleStatus {
	c.mu.Lock()
	srv := c.srv
	starting := c.starting
	listening := c.listening
	activeHostname := c.activeHostname
	loginRequested := c.loginRequested
	current := c.status
	c.mu.Unlock()

	if srv == nil {
		if starting {
			return tailscaleStatus{Enabled: true, AcceptIncoming: acceptIncoming, Listening: false, State: "starting", Hostname: targetHostname}
		}
		return current
	}

	lc, err := srv.LocalClient()
	if err != nil {
		st := tailscaleStatus{Enabled: true, AcceptIncoming: acceptIncoming, Listening: listening, State: "error", Hostname: targetHostname, Error: err.Error()}
		c.mu.Lock()
		c.status = st
		c.mu.Unlock()
		return st
	}

	// Dynamically update node hostname (tentacle-host-* <-> tentacle-client-*)
	// without restarting tsnet.Server or dropping outbound SOCKS5 connections.
	if activeHostname != targetHostname {
		editCtx, editCancel := context.WithTimeout(context.Background(), 2*time.Second)
		_, editErr := lc.EditPrefs(editCtx, &ipn.MaskedPrefs{
			Prefs:       ipn.Prefs{Hostname: targetHostname},
			HostnameSet: true,
		})
		editCancel()
		if editErr == nil {
			c.mu.Lock()
			if c.srv == srv {
				c.activeHostname = targetHostname
			}
			c.mu.Unlock()
		}
	}

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	ipnSt, err := lc.StatusWithoutPeers(ctx)
	cancel()
	if err != nil {
		st := tailscaleStatus{Enabled: true, AcceptIncoming: acceptIncoming, Listening: listening, State: "error", Hostname: targetHostname, Error: err.Error()}
		c.mu.Lock()
		c.status = st
		c.mu.Unlock()
		return st
	}

	if ipnSt.BackendState == "NeedsLogin" && ipnSt.AuthURL == "" && !loginRequested {
		c.mu.Lock()
		c.loginRequested = true
		c.mu.Unlock()
		go func() {
			loginCtx, loginCancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer loginCancel()
			_ = lc.StartLoginInteractive(loginCtx)
			c.notifyChanged()
		}()
	}

	st := mapIPNStatus(targetHostname, acceptIncoming, ipnSt)
	var currentUser tailcfg.UserID
	if ipnSt.Self != nil {
		currentUser = ipnSt.Self.UserID
	}
	c.mu.Lock()
	previousUser := c.selfUserID
	c.selfUserID = currentUser
	c.mu.Unlock()
	if previousUser != 0 && previousUser != currentUser {
		c.stopListening()
		listening = false
	}

	if st.State == "running" && acceptIncoming && currentUser != 0 {
		if !listening {
			if err := c.ensureListening(srv); err != nil {
				st.State = "error"
				st.Error = err.Error()
			} else {
				listening = true
			}
		}
	} else if listening {
		c.stopListening()
		listening = false
	}
	st.Listening = listening

	c.mu.Lock()
	c.status = st
	c.mu.Unlock()
	return st
}

func (c *tailscaleController) wrapTailscaleHandler(srv *tsnet.Server, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Only tsnet can supply this identity. An ordinary LAN request never
		// acquires it, even if it includes client-supplied identity headers.
		if lc, err := srv.LocalClient(); err == nil {
			ctx, cancel := context.WithTimeout(r.Context(), 5*time.Second)
			who, err := lc.WhoIs(ctx, r.RemoteAddr)
			if err == nil {
				if status, err := lc.StatusWithoutPeers(ctx); err == nil && status.Self != nil {
					if peer, ok := verifySameAccountTailscalePeer(status.Self.UserID, who); ok {
						r = r.WithContext(withTailscalePeer(r.Context(), peer))
					}
				}
			}
			cancel()
		}
		if r.Context().Err() != nil {
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (c *tailscaleController) ensureListening(srv *tsnet.Server) error {
	c.mu.Lock()
	if c.listening || c.srv != srv {
		c.mu.Unlock()
		return nil
	}
	c.mu.Unlock()

	if c.tlsConfig == nil {
		return errors.New("embedded Tailscale requires TLS configuration")
	}

	raw, err := srv.Listen("tcp", ":"+c.port)
	if err != nil {
		return err
	}
	ln := newInboundListener(raw)
	httpSrv := &http.Server{
		BaseContext:       func(net.Listener) context.Context { return ln.ctx },
		Handler:           c.wrapTailscaleHandler(srv, c.handler),
		ReadTimeout:       30 * time.Second,
		ReadHeaderTimeout: 15 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    16 * 1024,
	}

	c.mu.Lock()
	if c.srv != srv || c.listening {
		c.mu.Unlock()
		_ = ln.Close()
		return nil
	}
	c.ln = ln
	c.httpServer = httpSrv
	c.listening = true
	c.mu.Unlock()

	go func() {
		err := httpSrv.Serve(tls.NewListener(ln, c.tlsConfig.Clone()))
		if err != nil && !errors.Is(err, http.ErrServerClosed) && !errors.Is(err, net.ErrClosed) {
			c.mu.Lock()
			if c.srv == srv && c.httpServer == httpSrv {
				c.listening = false
				c.status.State = "error"
				c.status.Error = err.Error()
			}
			c.mu.Unlock()
			c.notifyChanged()
		}
	}()
	return nil
}

func mapIPNStatus(hostname string, acceptIncoming bool, st *ipnstate.Status) tailscaleStatus {
	out := tailscaleStatus{
		Enabled:        true,
		AcceptIncoming: acceptIncoming,
		Hostname:       hostname,
		AuthURL:        st.AuthURL,
	}
	for _, ip := range st.TailscaleIPs {
		if ip.Is4() {
			out.IPv4 = ip.String()
			break
		}
	}
	if st.Self != nil {
		out.NodeID = string(st.Self.ID)
		out.DNSName = strings.TrimSuffix(st.Self.DNSName, ".")
		if st.Self.UserID != 0 && st.User != nil {
			if profile, ok := st.User[st.Self.UserID]; ok {
				out.AccountLoginName = profile.LoginName
			}
		}
	}
	if st.CurrentTailnet != nil {
		out.Tailnet = st.CurrentTailnet.Name
	}

	switch st.BackendState {
	case "Running":
		out.State = "running"
		out.AuthURL = ""
	case "NeedsLogin", "NeedsMachineAuth":
		out.State = "needsLogin"
	case "Stopped":
		out.State = "starting"
	default:
		out.State = "starting"
	}
	return out
}
