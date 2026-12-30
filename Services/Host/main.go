package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime/debug"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type runtimeInfo struct {
	PID            int              `json:"pid"`
	ParentPID      int              `json:"parentPid,omitempty"`
	Start          string           `json:"processStart"`
	ExecutableHash string           `json:"executableHash,omitempty"`
	BaseURL        string           `json:"baseURL"`
	HostID         string           `json:"hostId"`
	Pin            string           `json:"certificateSHA256"`
	Running        bool             `json:"running"`
	Power          *powerStatus           `json:"power,omitempty"`
	Tailscale      *tailscaleStatus       `json:"tailscale,omitempty"`
	ScreenSharing  *screenSharingSettings `json:"screenSharing,omitempty"`
}

func main() {
	if filepath.Base(os.Args[0]) == "tentacle" || (len(os.Args) > 1 && os.Args[1] == "workbench" && filepath.Base(os.Args[0]) != "tt") {
		args := os.Args[1:]
		if filepath.Base(os.Args[0]) != "tentacle" {
			args = args[1:]
		}
		code, err := runWorkbench(args)
		if err != nil {
			fmt.Fprintln(os.Stderr, "tentacle:", err)
			os.Exit(1)
		}
		os.Exit(code)
	}
	// BusyBox-style dispatch: `<state-dir>/bin/tt` symlinks directly to `tentacle-host`
	// so every terminal tab gets `tt` without an extra signed helper binary.
	if len(os.Args) > 0 && filepath.Base(os.Args[0]) == "tt" {
		if err := runCtlCLI(os.Args[1:]); err != nil {
			fmt.Fprintln(os.Stderr, "tt:", err)
			os.Exit(1)
		}
		return
	}
	if err := runCLI(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, "tentacle-host:", err)
		os.Exit(1)
	}
}
func runCLI(args []string) error {
	if len(args) > 0 {
		switch args[0] {
		case "ctl":
			return runCtlCLI(args[1:])
		case "hook-event":
			return runHookEventCLI(args[1:])
		case "hooks":
			return runHooksCLI(args[1:])
		case "mcp-stdio":
			return runMCPStdio(args[1:])
		}
	}
	if len(args) == 0 || args[0] == "--help" || args[0] == "help" {
		fmt.Println("tentacle-host serve|status|stop|quit|pair|pair-invite|power-settings|tailscale-settings|tailscale-logout|ctl|hook-event|hooks|mcp-stdio [--state-dir PATH]\nserve: --listen 127.0.0.1:8443 --pty-host PATH --shell /bin/zsh [--dev-http]\npair: --base-url https://HOST:8443 (rotates token; local JSON stdout only)\npair-invite: --base-url https://HOST:8443 (ten-minute invitation; requires local approval)\npower-settings: [--mode off|ac|always] (live update, no Host restart)\ntailscale-settings: [--enabled true|false] [--hostname NAME] (live update, no Host restart)\ntailscale-logout: log out embedded Tailscale node and clear its local state\nctl|hook-event|hooks|mcp-stdio: cross-tab relay CLI, agent hooks, and MCP stdio server\nstatus/stop: target only this state directory's recorded process\nquit: stop the host and end its private terminal sessions")
		return nil
	}
	home, _ := os.UserHomeDir()
	fs := flag.NewFlagSet(args[0], flag.ContinueOnError)
	dir := fs.String("state-dir", filepath.Join(home, "Library", "Application Support", "Tentacle", "Host"), "Private state directory")
	listen := fs.String("listen", "127.0.0.1:8443", "Listen address; remote is opt-in")
	parentPID := fs.Int("parent-pid", 0, "Owning app PID for an ephemeral host")
	ephemeral := fs.Bool("ephemeral", false, "Destroy private PTY sessions when parent-pid exits (for isolated tests)")
	defaultPtyHost := ""
	if executable, e := os.Executable(); e == nil {
		candidate := filepath.Join(filepath.Dir(executable), "tentacle-pty-host")
		if info, e := os.Stat(candidate); e == nil && !info.IsDir() {
			defaultPtyHost = candidate
		}
	}
	ptyHost := fs.String("pty-host", defaultPtyHost, "tentacle-pty-host executable")
	shell := fs.String("shell", "/bin/zsh", "Login shell")
	base := fs.String("base-url", "", "Public HTTPS endpoint for pairing")
	requestID := fs.String("request-id", "", "Access request ID")
	clientID := fs.String("client-id", "", "Access client ID")
	devHTTP := fs.Bool("dev-http", false, "Explicit loopback-only development HTTP")
	powerMode := fs.String("mode", "", "Mode: off|ac|always (power-settings) or detach|preserve|kill (quit)")
	closedDisplay := fs.String("closed-display", "", "Optional privileged closed-display mode: true or false")
	tailscaleEnabled := fs.String("enabled", "", "Embedded Tailscale / screen sharing enabled: true or false")
	tailscaleAcceptIncoming := fs.String("accept-incoming", "", "Allow incoming Tailscale connections to this Mac: true or false (tailscale-settings only)")
	tailscaleHostname := fs.String("hostname", "", "Embedded Tailscale node hostname (tailscale-settings only)")
	screenSharingLockOnDisconnect := fs.String("lock-on-disconnect", "", "Lock display when remote screen sharing disconnects: true or false (screen-sharing-settings only)")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	if args[0] == "serve" {
		explicitListen := false
		fs.Visit(func(f *flag.Flag) {
			if f.Name == "listen" {
				explicitListen = true
			}
		})
		if !explicitListen {
			b, e := os.ReadFile(filepath.Join(*dir, "service-settings.json"))
			if e == nil {
				var settings struct {
					Listen string `json:"listen"`
				}
				if json.Unmarshal(b, &settings) != nil || (settings.Listen != "127.0.0.1:8443" && settings.Listen != "0.0.0.0:8443") {
					return errors.New("invalid service listen setting")
				}
				*listen = settings.Listen
			} else if !os.IsNotExist(e) {
				return e
			}
		}
	}
	if !filepath.IsAbs(*dir) {
		return errors.New("state directory must be absolute")
	}
	if args[0] == "quit" {
		return quitHostWithMode(*dir, *parentPID, *powerMode)
	}
	if e := os.MkdirAll(*dir, 0700); e != nil {
		return e
	}
	if e := os.Chmod(*dir, 0700); e != nil {
		return e
	}
	switch args[0] {
	case "screen-sharing-settings":
		s, err := readScreenSharingSettings(*dir)
		if err != nil {
			return err
		}
		if *tailscaleEnabled != "" || *screenSharingLockOnDisconnect != "" {
			if *tailscaleEnabled != "" {
				if *tailscaleEnabled != "true" && *tailscaleEnabled != "false" {
					return errors.New("enabled must be true or false")
				}
				s.Enabled = *tailscaleEnabled == "true"
			}
			if *screenSharingLockOnDisconnect != "" {
				if *screenSharingLockOnDisconnect != "true" && *screenSharingLockOnDisconnect != "false" {
					return errors.New("lock-on-disconnect must be true or false")
				}
				s.LockOnDisconnect = *screenSharingLockOnDisconnect == "true"
			}
			if err := writeScreenSharingSettings(*dir, s); err != nil {
				return err
			}
		}
		listening, remoteManagement := func() (bool, bool) {
			conn, err := net.DialTimeout("tcp", defaultScreenSharingTargetAddr, 350*time.Millisecond)
			if err == nil {
				_ = conn.Close()
				return true, detectRemoteManagementEnabled()
			}
			return false, detectRemoteManagementEnabled()
		}()
		return json.NewEncoder(os.Stdout).Encode(screenSharingStatus{
			Enabled:                 s.Enabled,
			LockOnDisconnect:        s.LockOnDisconnect,
			SystemListening:         listening,
			RemoteManagementEnabled: remoteManagement,
			SystemUsername:          currentSystemUsername(),
		})
	case "power-settings":
		s, err := readPowerSettings(*dir)
		if err != nil {
			return err
		}
		if *powerMode != "" || *closedDisplay != "" {
			if *powerMode != "" {
				if err := validatePowerMode(*powerMode); err != nil {
					return err
				}
				s.Mode = *powerMode
			}
			if *closedDisplay != "" {
				if *closedDisplay != "true" && *closedDisplay != "false" {
					return errors.New("closed-display must be true or false")
				}
				s.ClosedDisplay = *closedDisplay == "true"
			}
			if err := atomicJSON(filepath.Join(*dir, "power-settings.json"), s); err != nil {
				return err
			}
		}
		return json.NewEncoder(os.Stdout).Encode(s)
	case "tailscale-settings":
		s, err := readTailscaleSettings(*dir)
		if err != nil {
			return err
		}
		if *tailscaleEnabled != "" || *tailscaleAcceptIncoming != "" || *tailscaleHostname != "" {
			if *tailscaleEnabled != "" {
				if *tailscaleEnabled != "true" && *tailscaleEnabled != "false" {
					return errors.New("enabled must be true or false")
				}
				s.Enabled = *tailscaleEnabled == "true"
			}
			if *tailscaleAcceptIncoming != "" {
				if *tailscaleAcceptIncoming != "true" && *tailscaleAcceptIncoming != "false" {
					return errors.New("accept-incoming must be true or false")
				}
				s.AcceptIncoming = boolPtr(*tailscaleAcceptIncoming == "true")
			}
			if !s.Enabled {
				// Turning the client back on must never silently re-enable sharing.
				s.AcceptIncoming = boolPtr(false)
			}
			if *tailscaleHostname != "" {
				s.Hostname = sanitizeTailscaleHostname(*tailscaleHostname)
			}
			if err := writeTailscaleSettings(*dir, s); err != nil {
				return err
			}
		}
		return json.NewEncoder(os.Stdout).Encode(s)
	case "tailscale-logout":
		return runTailscaleLogoutCLI(*dir)
	case "local-authorize":
		return authorizeLocal(*dir, os.Stdin, os.Stdout)
	case "access-grant":
		return accessGrantCLI(*dir, os.Stdin, os.Stdout)
	case "access-list", "access-approve", "access-reject", "access-revoke":
		return accessCLI(*dir, args[0], *requestID, *clientID)
	case "status", "stop":
		r, e := readRuntime(*dir)
		if e != nil {
			if args[0] == "status" {
				return json.NewEncoder(os.Stdout).Encode(runtimeInfo{Running: false})
			}
			return errors.New("host is not running")
		}
		r.Running = processStart(r.PID) == r.Start && r.Start != ""
		if args[0] == "status" {
			return json.NewEncoder(os.Stdout).Encode(r)
		}
		if !r.Running {
			return errors.New("recorded host process is no longer running")
		}
		return syscall.Kill(r.PID, syscall.SIGTERM)
	case "pair", "pair-invite":
		b, e := os.ReadFile(filepath.Join(*dir, "state.json"))
		if e != nil {
			return errors.New("start host before pairing")
		}
		var db database
		if e = json.Unmarshal(b, &db); e != nil {
			return e
		}
		_, pin, e := ensureTLS(*dir)
		if e != nil {
			return e
		}
		if *base == "" {
			r, e := readRuntime(*dir)
			if e != nil {
				return errors.New("--base-url required when host is stopped")
			}
			*base = r.BaseURL
		}
		if e = validEndpoint(*base); e != nil {
			return e
		}
		h := &Host{dir: *dir, db: db}
		if args[0] == "pair-invite" {
			record, err := h.PairInvite(*base, pin)
			if err != nil {
				return err
			}
			return json.NewEncoder(os.Stdout).Encode(record)
		}
		record, e := h.Pair(*base, pin)
		if e != nil {
			return e
		}
		if r, e := readRuntime(*dir); e == nil && r.Start != "" && processStart(r.PID) == r.Start {
			if e = syscall.Kill(r.PID, syscall.SIGHUP); e != nil {
				return e
			}
		}
		return json.NewEncoder(os.Stdout).Encode(record)
	case "serve":
		return serve(*dir, *listen, *ptyHost, *shell, *devHTTP, *parentPID, *ephemeral)
	default:
		return errors.New("unknown command; use --help")
	}
}
func processStart(pid int) string {
	if pid <= 0 {
		return ""
	}
	out, e := exec.Command("/bin/ps", "-p", strconv.Itoa(pid), "-o", "lstart=").Output()
	if e != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}
func readRuntime(dir string) (runtimeInfo, error) {
	var r runtimeInfo
	b, e := os.ReadFile(filepath.Join(dir, "runtime.json"))
	if e == nil {
		e = json.Unmarshal(b, &r)
	}
	return r, e
}
func ensureTLS(dir string) (tls.Certificate, string, error) {
	certPath, keyPath := filepath.Join(dir, "certificate.pem"), filepath.Join(dir, "private-key.pem")
	_, ce := os.Stat(certPath)
	_, ke := os.Stat(keyPath)
	if os.IsNotExist(ce) && os.IsNotExist(ke) {
		key, e := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		if e != nil {
			return tls.Certificate{}, "", e
		}
		serial, e := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
		if e != nil {
			return tls.Certificate{}, "", e
		}
		name, _ := os.Hostname()
		template := x509.Certificate{SerialNumber: serial, Subject: pkix.Name{CommonName: "Tentacle " + name}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().AddDate(5, 0, 0), KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, DNSNames: []string{"localhost", name}, IPAddresses: []net.IP{net.ParseIP("127.0.0.1"), net.ParseIP("::1")}}
		der, e := x509.CreateCertificate(rand.Reader, &template, &template, &key.PublicKey, key)
		if e != nil {
			return tls.Certificate{}, "", e
		}
		kb, e := x509.MarshalPKCS8PrivateKey(key)
		if e != nil {
			return tls.Certificate{}, "", e
		}
		if e = os.WriteFile(keyPath, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: kb}), 0600); e != nil {
			return tls.Certificate{}, "", e
		}
		if e = os.WriteFile(certPath, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0600); e != nil {
			return tls.Certificate{}, "", e
		}
	}
	pair, e := tls.LoadX509KeyPair(certPath, keyPath)
	if e != nil {
		return tls.Certificate{}, "", e
	}
	_ = os.Chmod(certPath, 0600)
	_ = os.Chmod(keyPath, 0600)
	sum := sha256.Sum256(pair.Certificate[0])
	return pair, hex.EncodeToString(sum[:]), nil
}
func serve(dir, address, ptyHost, shell string, devHTTP bool, parentPID int, ephemeral bool) error {
	// Scale collection headroom with the live heap. A fixed cap below the
	// combined parser allocations makes busy terminals collect continuously.
	if _, configured := os.LookupEnv("GOGC"); !configured {
		debug.SetGCPercent(25)
	}
	lock, e := os.OpenFile(filepath.Join(dir, "service.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if e != nil {
		return e
	}
	defer lock.Close()
	if e = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); e != nil {
		return errors.New("host already running for this state directory")
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	if ephemeral && parentPID != 0 && os.Getppid() != parentPID {
		return errors.New("owning app already exited")
	}
	host, _, e := net.SplitHostPort(address)
	if e != nil {
		return e
	}
	ip := net.ParseIP(host)
	loopback := host == "localhost" || (ip != nil && ip.IsLoopback())
	if devHTTP && !loopback {
		return errors.New("development HTTP requires literal loopback listen address")
	}
	h, e := NewHost(dir, ptyHost, shell)
	if e != nil {
		return e
	}
	cert, pin, e := ensureTLS(dir)
	if e != nil {
		return e
	}
	ln, e := net.Listen("tcp", address)
	if e != nil {
		return e
	}
	defer ln.Close()
	scheme := "https"
	if devHTTP {
		scheme = "http"
	}
	endpoint := scheme + "://" + ln.Addr().String()
	_, listenPort, _ := net.SplitHostPort(ln.Addr().String())
	if listenPort == "" {
		listenPort = "8443"
	}
	var tlsConfig *tls.Config
	if !devHTTP {
		tlsConfig = &tls.Config{MinVersion: tls.VersionTLS12, Certificates: []tls.Certificate{cert}}
	}
	tsNotify := make(chan struct{}, 1)
	var ts *tailscaleController
	if !devHTTP {
		ts = newTailscaleController(dir, listenPort, tlsConfig, h, func() {
			select {
			case tsNotify <- struct{}{}:
			default:
			}
		})
		defer ts.close()
	}
	signals := make(chan os.Signal, 4)
	signal.Notify(signals, syscall.SIGINT, syscall.SIGTERM, syscall.SIGHUP)
	defer signal.Stop(signals)
	r := runtimeInfo{PID: os.Getpid(), ParentPID: parentPID, Start: processStart(os.Getpid()), ExecutableHash: currentExecutableSHA256(), BaseURL: endpoint, HostID: h.db.HostID, Pin: pin, Running: true}
	initialTS := tailscaleStatus{Enabled: false, State: "off"}
	if ts != nil {
		initialTS = ts.update()
	}
	r.Tailscale = &initialTS
	power := newPowerController(dir, !loopback || initialTS.AcceptIncoming)
	defer power.close()
	initialPower := power.update()
	r.Power = &initialPower
	if initialSS, err := readScreenSharingSettings(dir); err == nil {
		r.ScreenSharing = &initialSS
	}
	if e = atomicJSON(filepath.Join(dir, "runtime.json"), r); e != nil {
		return e
	}
	defer os.Remove(filepath.Join(dir, "runtime.json"))
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	monitorDone := make(chan struct{})
	go func() {
		defer close(monitorDone)
		h.Monitor(ctx)
	}()
	server := &http.Server{Handler: h, ReadTimeout: 30 * time.Second, ReadHeaderTimeout: 15 * time.Second, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 16 * 1024}
	defer h.Shutdown()
	failures := make(chan error, 1)
	go func() {
		if devHTTP {
			failures <- server.Serve(ln)
		} else {
			failures <- server.Serve(tls.NewListener(ln, tlsConfig.Clone()))
		}
	}()
	syncRuntime := func() error {
		tsStatus := tailscaleStatus{Enabled: false, State: "off"}
		if ts != nil {
			tsStatus = ts.update()
		}
		power.remote = !loopback || tsStatus.AcceptIncoming
		pStatus := power.update()
		ssSettings, ssErr := readScreenSharingSettings(dir)
		if ssErr == nil && !ssSettings.Enabled {
			h.closeAllScreenSharingTunnels()
		}
		ssChanged := ssErr == nil && (r.ScreenSharing == nil || *r.ScreenSharing != ssSettings)
		if *r.Power != pStatus || *r.Tailscale != tsStatus || ssChanged {
			r.Power = &pStatus
			r.Tailscale = &tsStatus
			if ssErr == nil {
				r.ScreenSharing = &ssSettings
			}
			return atomicJSON(filepath.Join(dir, "runtime.json"), r)
		}
		return nil
	}
	stateTick := time.NewTicker(1 * time.Second)
	defer stateTick.Stop()
	for {
		select {
		case <-stateTick.C:
			if ephemeral && parentPID != 0 && os.Getppid() != parentPID {
				cancel()
				h.Shutdown()
				_ = server.Close()
				<-monitorDone
				if err := shutdownPrivatePtyHost(dir); err != nil {
					return err
				}
				h.mu.Lock()
				var saveErr error
				if clearSessionsInDatabase(&h.db) {
					saveErr = h.saveLocked()
				}
				h.mu.Unlock()
				return saveErr
			}
			if err := syncRuntime(); err != nil {
				return err
			}
		case <-tsNotify:
			if err := syncRuntime(); err != nil {
				return err
			}
		case e := <-failures:
			if e == http.ErrServerClosed {
				return nil
			}
			return e
		case sig := <-signals:
			if sig == syscall.SIGHUP {
				if e := h.reloadToken(); e != nil {
					return e
				}
				h.disconnectAllViewers()
				continue
			}
			cancel()
			h.Shutdown()
			if ts != nil {
				ts.close()
			}
			shutdownCtx, stop := context.WithTimeout(context.Background(), 5*time.Second)
			e := server.Shutdown(shutdownCtx)
			stop()
			if errors.Is(e, context.DeadlineExceeded) {
				return server.Close()
			}
			return e
		}
	}
}
func (h *Host) reloadToken() error {
	b, e := os.ReadFile(filepath.Join(h.dir, "token.sha256"))
	if e != nil {
		return e
	}
	raw, e := hex.DecodeString(strings.TrimSpace(string(b)))
	if e != nil || len(raw) != 32 {
		return errors.New("invalid token digest")
	}
	h.authMu.Lock()
	copy(h.tokenHash[:], raw)
	h.tokenEnabled = true
	h.authMu.Unlock()
	return nil
}

func currentExecutableSHA256() string {
	execPath, err := os.Executable()
	if err != nil || execPath == "" {
		return ""
	}
	f, err := os.Open(execPath)
	if err != nil {
		return ""
	}
	defer f.Close()
	hasher := sha256.New()
	if _, err := io.Copy(hasher, f); err != nil {
		return ""
	}
	return hex.EncodeToString(hasher.Sum(nil))
}
