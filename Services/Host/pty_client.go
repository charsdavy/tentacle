package main

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	ptyProtocolVersion = "pty-bridge-v1"
	ptyMaxFramePayload = 16 << 20

	ptyKindCmdJSON  byte = 0x01
	ptyKindCmdWrite byte = 0x02
	ptyKindEvtJSON  byte = 0x81
	ptyKindEvtData  byte = 0x82
)

type ptyCmdRequest struct {
	ID              uint64            `json:"id"`
	Op              string            `json:"op"`
	Token           string            `json:"token,omitempty"`
	ClaimController bool              `json:"claimController,omitempty"`
	StartBuffered   bool              `json:"startBuffered,omitempty"`
	PtyID           uint32            `json:"ptyId,omitempty"`
	SessionKey      string            `json:"sessionKey,omitempty"`
	Argv            []string          `json:"argv,omitempty"`
	Cwd             string            `json:"cwd,omitempty"`
	Env             map[string]string `json:"env,omitempty"`
	Cols            int               `json:"cols,omitempty"`
	Rows            int               `json:"rows,omitempty"`
	Signal          string            `json:"signal,omitempty"`
	GraceMs         int               `json:"graceMs,omitempty"`
}

type ptySessionSummary struct {
	PtyID      uint32 `json:"ptyId"`
	SessionKey string `json:"sessionKey,omitempty"`
	Pid        int    `json:"pid"`
	FgPgid     int    `json:"fgPgid"`
	TTYName    string `json:"ttyName,omitempty"`
	Cols       int    `json:"cols"`
	Rows       int    `json:"rows"`
	Alive      bool   `json:"alive"`
	ExitCode   int    `json:"exitCode,omitempty"`
	ExitSignal string `json:"exitSignal,omitempty"`
}

type ptyCmdResponse struct {
	ID          uint64              `json:"id"`
	OK          bool                `json:"ok"`
	Error       string              `json:"error,omitempty"`
	Protocol    string              `json:"protocol,omitempty"`
	Pid         int                 `json:"pid,omitempty"`
	PtyID       uint32              `json:"ptyId,omitempty"`
	ChildPid    int                 `json:"childPid,omitempty"`
	FgPgid      int                 `json:"fgPgid,omitempty"`
	TTYName     string              `json:"ttyName,omitempty"`
	Sessions    []ptySessionSummary `json:"sessions,omitempty"`
	Session     *ptySessionSummary  `json:"session,omitempty"`
	CrashReplay     []byte              `json:"crashReplay,omitempty"`
	Truncated       bool                `json:"truncated,omitempty"`
	TruncatedPtyIDs []uint32            `json:"truncatedPtyIds,omitempty"`
}

type ptyAsyncEvent struct {
	Event      string `json:"event"`
	PtyID      uint32 `json:"ptyId"`
	SessionKey string `json:"sessionKey,omitempty"`
	ExitCode   int    `json:"exitCode,omitempty"`
	Signal     string `json:"signal,omitempty"`
	Reason     string `json:"reason,omitempty"`
}

type ptyClientCallbacks struct {
	onSpawned     func(ptyID uint32, sessionKey string, pid int, fgPgid int)
	onData        func(ptyID uint32, fgPgid int, data []byte)
	onExit        func(ptyID uint32, sessionKey string, exitCode int, signal string)
	onInputClosed func(ptyID uint32, sessionKey string, reason string)
}

type ptyHostClient struct {
	binaryPath string
	socketPath string
	tokenPath  string
	pidPath    string
	callbacks  ptyClientCallbacks

	connMu   sync.Mutex
	conn     net.Conn
	writeMu  sync.Mutex
	readDone chan struct{}
	closed   atomic.Bool

	rpcMu            sync.Mutex
	nextID           uint64
	pending          map[uint64]chan ptyCmdResponse
	pendingSpawnKeys map[uint64]string
}

func ptyHostSocketPath(stateDir string) string {
	return filepath.Join(privateSocketDirectory(stateDir), "pty-host.sock")
}

func ptyHostTokenPath(stateDir string) string {
	return filepath.Join(stateDir, "pty-host.token")
}

func ptyHostPidPath(stateDir string) string {
	return filepath.Join(privateSocketDirectory(stateDir), "pty-host.pid")
}

func newPtyHostClient(stateDir, binaryPath string, cb ptyClientCallbacks) *ptyHostClient {
	return &ptyHostClient{
		binaryPath:       binaryPath,
		socketPath:       ptyHostSocketPath(stateDir),
		tokenPath:        ptyHostTokenPath(stateDir),
		pidPath:          ptyHostPidPath(stateDir),
		callbacks:        cb,
		pending:          make(map[uint64]chan ptyCmdResponse),
		pendingSpawnKeys: make(map[uint64]string),
	}
}

func resolvePtyHostBinary(explicit string) (string, error) {
	if explicit != "" {
		return exec.LookPath(explicit)
	}
	if executable, err := os.Executable(); err == nil {
		candidate := filepath.Join(filepath.Dir(executable), "tentacle-pty-host")
		if info, err := os.Stat(candidate); err == nil && !info.IsDir() {
			return candidate, nil
		}
	}
	return exec.LookPath("tentacle-pty-host")
}

func (c *ptyHostClient) Connect(startBuffered bool) ([]ptySessionSummary, []uint32, error) {
	socketDir := filepath.Dir(c.socketPath)
	if err := os.MkdirAll(socketDir, 0o700); err != nil {
		return nil, nil, fmt.Errorf("create pty-host socket dir: %w", err)
	}
	if err := os.Chmod(socketDir, 0o700); err != nil {
		return nil, nil, fmt.Errorf("chmod pty-host socket dir: %w", err)
	}

	conn, err := net.DialTimeout("unix", c.socketPath, 500*time.Millisecond)
	if err != nil {
		if err := c.launchDaemon(); err != nil {
			return nil, nil, err
		}
		deadline := time.Now().Add(4 * time.Second)
		for time.Now().Before(deadline) {
			conn, err = net.DialTimeout("unix", c.socketPath, 250*time.Millisecond)
			if err == nil {
				break
			}
			time.Sleep(25 * time.Millisecond)
		}
		if err != nil {
			return nil, nil, fmt.Errorf("dial tentacle-pty-host after launch: %w", err)
		}
	}

	// Wait briefly for token file to appear if daemon just initialized.
	var token string
	tokDeadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(tokDeadline) {
		if raw, rerr := os.ReadFile(c.tokenPath); rerr == nil {
			if t := strings.TrimSpace(string(raw)); len(t) >= 32 {
				token = t
				break
			}
		}
		time.Sleep(15 * time.Millisecond)
	}
	if token == "" {
		_ = conn.Close()
		return nil, nil, fmt.Errorf("pty-host token unavailable at %s", c.tokenPath)
	}

	c.connMu.Lock()
	c.conn = conn
	c.readDone = make(chan struct{})
	c.closed.Store(false)
	c.connMu.Unlock()

	go c.readLoop(conn, c.readDone)

	resp, err := c.call(ptyCmdRequest{
		Op:              "hello",
		Token:           token,
		ClaimController: true,
		StartBuffered:   startBuffered,
	}, 5*time.Second)
	if err != nil {
		c.Close()
		return nil, nil, fmt.Errorf("pty-host hello: %w", err)
	}
	if !resp.OK {
		c.Close()
		return nil, nil, fmt.Errorf("pty-host hello rejected: %s", resp.Error)
	}
	if resp.Protocol != ptyProtocolVersion {
		c.Close()
		return nil, nil, fmt.Errorf("unexpected pty-host protocol %q", resp.Protocol)
	}
	return resp.Sessions, resp.TruncatedPtyIDs, nil
}

func (c *ptyHostClient) launchDaemon() error {
	if c.binaryPath == "" {
		return errors.New("tentacle-pty-host executable not configured")
	}
	cmd := exec.Command(
		c.binaryPath,
		"--listen", c.socketPath,
		"--token-file", c.tokenPath,
		"--pid-file", c.pidPath,
	)
	cmd.Env = cleanChildProcessEnv(os.Environ())
	cmd.Stdin = nil
	cmd.Stdout = nil
	cmd.Stderr = nil
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return fmt.Errorf("launch tentacle-pty-host: %w", err)
	}
	// Release child process so it survives tentacle-host restart/upgrade.
	_ = cmd.Process.Release()
	return nil
}

func (c *ptyHostClient) readLoop(conn net.Conn, done chan struct{}) {
	defer func() {
		c.failAllPending("pty-host connection closed")
		close(done)
	}()
	for {
		kind, payload, err := ptyReadFrame(conn)
		if err != nil {
			return
		}
		switch kind {
		case ptyKindEvtData:
			if len(payload) < 8 {
				continue
			}
			ptyID := binary.BigEndian.Uint32(payload[0:4])
			fgPgid := int(int32(binary.BigEndian.Uint32(payload[4:8])))
			data := payload[8:]
			if c.callbacks.onData != nil {
				c.callbacks.onData(ptyID, fgPgid, data)
			}
		case ptyKindEvtJSON:
			var probe struct {
				ID    uint64 `json:"id"`
				Event string `json:"event"`
			}
			if err := json.Unmarshal(payload, &probe); err != nil {
				continue
			}
			if probe.Event != "" {
				var ev ptyAsyncEvent
				if err := json.Unmarshal(payload, &ev); err != nil {
					continue
				}
				switch ev.Event {
				case "exit":
					if c.callbacks.onExit != nil {
						go c.callbacks.onExit(ev.PtyID, ev.SessionKey, ev.ExitCode, ev.Signal)
					}
				case "inputClosed":
					if c.callbacks.onInputClosed != nil {
						go c.callbacks.onInputClosed(ev.PtyID, ev.SessionKey, ev.Reason)
					}
				}
				continue
			}
			var resp ptyCmdResponse
			if err := json.Unmarshal(payload, &resp); err != nil {
				continue
			}
			c.rpcMu.Lock()
			ch := c.pending[resp.ID]
			spawnKey := c.pendingSpawnKeys[resp.ID]
			delete(c.pending, resp.ID)
			delete(c.pendingSpawnKeys, resp.ID)
			c.rpcMu.Unlock()
			if spawnKey != "" && resp.OK && resp.PtyID != 0 && c.callbacks.onSpawned != nil {
				c.callbacks.onSpawned(resp.PtyID, spawnKey, resp.ChildPid, resp.FgPgid)
			}
			if ch != nil {
				ch <- resp
			}
		}
	}
}

func (c *ptyHostClient) failAllPending(reason string) {
	c.rpcMu.Lock()
	pending := c.pending
	c.pending = make(map[uint64]chan ptyCmdResponse)
	c.pendingSpawnKeys = make(map[uint64]string)
	c.rpcMu.Unlock()
	for id, ch := range pending {
		ch <- ptyCmdResponse{ID: id, OK: false, Error: reason}
	}
}

func (c *ptyHostClient) call(req ptyCmdRequest, timeout time.Duration) (ptyCmdResponse, error) {
	c.connMu.Lock()
	conn := c.conn
	c.connMu.Unlock()
	if conn == nil || c.closed.Load() {
		return ptyCmdResponse{}, errors.New("pty-host not connected")
	}

	c.rpcMu.Lock()
	c.nextID++
	req.ID = c.nextID
	ch := make(chan ptyCmdResponse, 1)
	c.pending[req.ID] = ch
	if req.Op == "spawn" && req.SessionKey != "" {
		c.pendingSpawnKeys[req.ID] = req.SessionKey
	}
	c.rpcMu.Unlock()

	raw, err := json.Marshal(req)
	if err != nil {
		c.rpcMu.Lock()
		delete(c.pending, req.ID)
		delete(c.pendingSpawnKeys, req.ID)
		c.rpcMu.Unlock()
		return ptyCmdResponse{}, err
	}

	c.writeMu.Lock()
	werr := ptyWriteFrame(conn, ptyKindCmdJSON, raw)
	c.writeMu.Unlock()
	if werr != nil {
		c.rpcMu.Lock()
		delete(c.pending, req.ID)
		delete(c.pendingSpawnKeys, req.ID)
		c.rpcMu.Unlock()
		return ptyCmdResponse{}, werr
	}

	timer := time.NewTimer(timeout)
	defer timer.Stop()
	select {
	case resp := <-ch:
		return resp, nil
	case <-timer.C:
		c.rpcMu.Lock()
		delete(c.pending, req.ID)
		delete(c.pendingSpawnKeys, req.ID)
		c.rpcMu.Unlock()
		return ptyCmdResponse{}, fmt.Errorf("pty-host %s timed out", req.Op)
	}
}

func (c *ptyHostClient) Spawn(sessionKey string, argv []string, cwd string, env map[string]string, cols, rows int) (ptySessionSummary, error) {
	resp, err := c.call(ptyCmdRequest{
		Op:         "spawn",
		SessionKey: sessionKey,
		Argv:       argv,
		Cwd:        cwd,
		Env:        env,
		Cols:       cols,
		Rows:       rows,
	}, 10*time.Second)
	if err != nil {
		return ptySessionSummary{}, err
	}
	if !resp.OK {
		return ptySessionSummary{}, errors.New(resp.Error)
	}
	if resp.Session != nil {
		return *resp.Session, nil
	}
	return ptySessionSummary{
		PtyID:      resp.PtyID,
		SessionKey: sessionKey,
		Pid:        resp.ChildPid,
		FgPgid:     resp.FgPgid,
		TTYName:    resp.TTYName,
		Cols:       cols,
		Rows:       rows,
		Alive:      true,
	}, nil
}

func (c *ptyHostClient) Write(ptyID uint32, data []byte) error {
	if len(data) == 0 {
		return nil
	}
	c.connMu.Lock()
	conn := c.conn
	c.connMu.Unlock()
	if conn == nil || c.closed.Load() {
		return errors.New("pty-host not connected")
	}
	payload := make([]byte, 4+len(data))
	binary.BigEndian.PutUint32(payload[0:4], ptyID)
	copy(payload[4:], data)

	c.writeMu.Lock()
	err := ptyWriteFrame(conn, ptyKindCmdWrite, payload)
	c.writeMu.Unlock()
	return err
}

func (c *ptyHostClient) Resize(ptyID uint32, cols, rows int) error {
	resp, err := c.call(ptyCmdRequest{
		Op:    "resize",
		PtyID: ptyID,
		Cols:  cols,
		Rows:  rows,
	}, 3*time.Second)
	if err != nil {
		return err
	}
	if !resp.OK {
		return errors.New(resp.Error)
	}
	return nil
}

func (c *ptyHostClient) Signal(ptyID uint32, sig string) error {
	resp, err := c.call(ptyCmdRequest{
		Op:     "signal",
		PtyID:  ptyID,
		Signal: sig,
	}, 3*time.Second)
	if err != nil {
		return err
	}
	if !resp.OK {
		return errors.New(resp.Error)
	}
	return nil
}

func (c *ptyHostClient) Dispose(ptyID uint32, graceMs int) error {
	resp, err := c.call(ptyCmdRequest{
		Op:      "dispose",
		PtyID:   ptyID,
		GraceMs: graceMs,
	}, 5*time.Second)
	if err != nil {
		return err
	}
	if !resp.OK {
		return errors.New(resp.Error)
	}
	return nil
}

func (c *ptyHostClient) List() ([]ptySessionSummary, error) {
	resp, err := c.call(ptyCmdRequest{Op: "list"}, 3*time.Second)
	if err != nil {
		return nil, err
	}
	if !resp.OK {
		return nil, errors.New(resp.Error)
	}
	return resp.Sessions, nil
}

func (c *ptyHostClient) Inspect(ptyID uint32) (ptySessionSummary, error) {
	resp, err := c.call(ptyCmdRequest{Op: "inspect", PtyID: ptyID}, 3*time.Second)
	if err != nil {
		return ptySessionSummary{}, err
	}
	if !resp.OK {
		return ptySessionSummary{}, errors.New(resp.Error)
	}
	if resp.Session == nil {
		return ptySessionSummary{}, errors.New("missing session in inspect response")
	}
	return *resp.Session, nil
}

func (c *ptyHostClient) CrashReplay(ptyID uint32) ([]byte, error) {
	resp, err := c.call(ptyCmdRequest{Op: "crashReplay", PtyID: ptyID}, 3*time.Second)
	if err != nil {
		return nil, err
	}
	if !resp.OK {
		return nil, errors.New(resp.Error)
	}
	return resp.CrashReplay, nil
}

func (c *ptyHostClient) PrepareHandover() error {
	resp, err := c.call(ptyCmdRequest{Op: "prepareHandover"}, 2*time.Second)
	if err != nil {
		return err
	}
	if !resp.OK {
		return errors.New(resp.Error)
	}
	return nil
}

func (c *ptyHostClient) ResumeStream() (bool, []uint32, error) {
	resp, err := c.call(ptyCmdRequest{Op: "resumeStream"}, 5*time.Second)
	if err != nil {
		return false, nil, err
	}
	if !resp.OK {
		return false, nil, errors.New(resp.Error)
	}
	return resp.Truncated, resp.TruncatedPtyIDs, nil
}

func (c *ptyHostClient) ShutdownDaemon() error {
	resp, err := c.call(ptyCmdRequest{Op: "shutdown"}, 5*time.Second)
	if err != nil {
		return err
	}
	if !resp.OK {
		return errors.New(resp.Error)
	}
	return nil
}

func (c *ptyHostClient) Close() {
	c.closed.Store(true)
	c.connMu.Lock()
	conn := c.conn
	done := c.readDone
	c.conn = nil
	c.connMu.Unlock()
	if conn != nil {
		_ = conn.Close()
	}
	if done != nil {
		select {
		case <-done:
		case <-time.After(2 * time.Second):
		}
	}
}

func shutdownPrivatePtyHost(dir string) error {
	return shutdownPrivatePtyHostWithOptions(dir, true)
}

func shutdownPrivatePtyHostWithOptions(dir string, removeCheckpoints bool) error {
	socketDir := privateSocketDirectory(dir)
	sockPath := ptyHostSocketPath(dir)
	tokPath := ptyHostTokenPath(dir)
	pidPath := ptyHostPidPath(dir)

	info, err := os.Lstat(socketDir)
	if errors.Is(err, os.ErrNotExist) {
		if removeCheckpoints {
			_ = os.RemoveAll(filepath.Join(dir, "checkpoints"))
		}
		return nil
	}
	if err != nil {
		return err
	}
	if !info.IsDir() || info.Mode().Perm() != 0o700 || info.Sys().(*syscall.Stat_t).Uid != uint32(os.Getuid()) {
		return errors.New("unexpected private pty-host directory")
	}

	if st, err := os.Lstat(sockPath); err == nil {
		if st.Mode()&os.ModeSocket == 0 {
			return errors.New("unexpected private pty-host socket")
		}
		if err := stopPrivatePtyHostSocket(sockPath, tokPath, pidPath); err != nil {
			return err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}

	_ = os.Remove(pidPath)
	_ = os.Remove(filepath.Join(socketDir, "ipc.sock"))
	if removeCheckpoints {
		_ = os.RemoveAll(filepath.Join(dir, "checkpoints"))
	}
	err = os.Remove(socketDir)
	if errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ENOTEMPTY) {
		return nil
	}
	return err
}

// probePrivatePtyHostAliveSessions connects to tentacle-pty-host in buffered mode
// (so no queued handover bytes are ever flushed or lost) and returns the number of
// currently alive PTY sessions.
func probePrivatePtyHostAliveSessions(dir string) (alive int, running bool, err error) {
	// Closing a buffered probe returns before the server has necessarily
	// processed EOF. Give the old controller a bounded window to detach.
	// Never claim control or treat a busy live host as empty.
	for attempt := 0; ; attempt++ {
		alive, running, err = probePrivatePtyHostOnce(dir)
		if !errors.Is(err, errPtyControllerBusy) || attempt >= 4 {
			return alive, running, err
		}
		time.Sleep((2 << attempt) * time.Millisecond)
	}
}

var errPtyControllerBusy = errors.New("another controller is already attached")

func probePrivatePtyHostOnce(dir string) (alive int, running bool, err error) {
	sockPath := ptyHostSocketPath(dir)
	tokPath := ptyHostTokenPath(dir)
	conn, err := net.DialTimeout("unix", sockPath, time.Second)
	if err != nil {
		if errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, os.ErrNotExist) {
			return 0, false, nil
		}
		return 0, false, err
	}
	defer conn.Close()

	rawTok, err := os.ReadFile(tokPath)
	if err != nil {
		return 0, true, err
	}
	token := strings.TrimSpace(string(rawTok))
	if len(token) < 32 {
		return 0, true, errors.New("invalid pty-host token")
	}
	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
	helloRaw, _ := json.Marshal(ptyCmdRequest{
		ID:              1,
		Op:              "hello",
		Token:           token,
		ClaimController: false,
		StartBuffered:   true,
	})
	if err := ptyWriteFrame(conn, ptyKindCmdJSON, helloRaw); err != nil {
		return 0, true, err
	}
	kind, payload, err := ptyReadFrame(conn)
	if err != nil {
		return 0, true, err
	}
	if kind != ptyKindEvtJSON {
		return 0, true, errors.New("unexpected pty-host hello reply")
	}
	var resp ptyCmdResponse
	if err := json.Unmarshal(payload, &resp); err != nil {
		return 0, true, err
	}
	if !resp.OK {
		if strings.HasPrefix(resp.Error, errPtyControllerBusy.Error()) {
			return 0, true, errPtyControllerBusy
		}
		return 0, true, errors.New(resp.Error)
	}
	for _, s := range resp.Sessions {
		if s.Alive {
			alive++
		}
	}
	return alive, true, nil
}

func stopPrivatePtyHostSocket(sockPath, tokPath, pidPath string) error {
	conn, err := net.DialTimeout("unix", sockPath, time.Second)
	if err != nil {
		if errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, os.ErrNotExist) {
			_ = os.Remove(sockPath)
			return nil
		}
		return err
	}

	sentShutdown := false
	if rawTok, rerr := os.ReadFile(tokPath); rerr == nil {
		token := strings.TrimSpace(string(rawTok))
		if len(token) >= 32 {
			_ = conn.SetDeadline(time.Now().Add(4 * time.Second))
			helloRaw, _ := json.Marshal(ptyCmdRequest{
				ID:              1,
				Op:              "hello",
				Token:           token,
				ClaimController: true,
			})
			if ptyWriteFrame(conn, ptyKindCmdJSON, helloRaw) == nil {
				if _, _, err := ptyReadFrame(conn); err == nil {
					shutRaw, _ := json.Marshal(ptyCmdRequest{ID: 2, Op: "shutdown"})
					if ptyWriteFrame(conn, ptyKindCmdJSON, shutRaw) == nil {
						_, _, _ = ptyReadFrame(conn)
						sentShutdown = true
					}
				}
			}
		}
	}
	_ = conn.Close()

	if !sentShutdown {
		if rawPid, rerr := os.ReadFile(pidPath); rerr == nil {
			if pid, perr := strconv.Atoi(strings.TrimSpace(string(rawPid))); perr == nil && pid > 0 {
				_ = syscall.Kill(pid, syscall.SIGTERM)
			}
		}
	}

	deadline := time.Now().Add(5 * time.Second)
	for {
		c, err := net.DialTimeout("unix", sockPath, 250*time.Millisecond)
		if err != nil {
			if errors.Is(err, syscall.ECONNREFUSED) {
				_ = os.Remove(sockPath)
				return nil
			}
			if errors.Is(err, os.ErrNotExist) {
				return nil
			}
			return err
		}
		_ = c.Close()
		if time.Now().After(deadline) {
			return errors.New("private pty-host is still listening")
		}
		time.Sleep(50 * time.Millisecond)
	}
}

func ptyReadFrame(r io.Reader) (byte, []byte, error) {
	var header [5]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return 0, nil, err
	}
	length := binary.BigEndian.Uint32(header[0:4])
	kind := header[4]
	if length > ptyMaxFramePayload {
		return 0, nil, fmt.Errorf("pty-host frame exceeds limit: %d", length)
	}
	payload := make([]byte, length)
	if length > 0 {
		if _, err := io.ReadFull(r, payload); err != nil {
			return 0, nil, err
		}
	}
	return kind, payload, nil
}

func ptyWriteFrame(w io.Writer, kind byte, payload []byte) error {
	if len(payload) > ptyMaxFramePayload {
		return fmt.Errorf("pty-host frame exceeds limit: %d", len(payload))
	}
	var header [5]byte
	binary.BigEndian.PutUint32(header[0:4], uint32(len(payload)))
	header[4] = kind
	if err := ptyWriteAll(w, header[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		if err := ptyWriteAll(w, payload); err != nil {
			return err
		}
	}
	return nil
}

func ptyWriteAll(w io.Writer, data []byte) error {
	for len(data) > 0 {
		n, err := w.Write(data)
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
		data = data[n:]
	}
	return nil
}

// cleanChildProcessEnv prepares the environment passed to tentacle-pty-host and
// its spawned shells, stripping GUI/Metal/DYLD debugger variables and parent TMUX vars.
func cleanChildProcessEnv(base []string) []string {
	out := make([]string, 0, len(base)+4)
	hasLang := false
	hasCType := false
	for _, entry := range base {
		key, _, ok := strings.Cut(entry, "=")
		if !ok {
			continue
		}
		if key == "TERM" ||
			key == "COLORTERM" ||
			key == "TMUX" ||
			key == "TMUX_PANE" ||
			strings.HasPrefix(key, "DYLD_") ||
			strings.HasPrefix(key, "__XPC_DYLD_") ||
			strings.HasPrefix(key, "MTL_") ||
			strings.HasPrefix(key, "METAL_") ||
			strings.HasPrefix(key, "GPUTOOLS_") ||
			strings.HasPrefix(key, "DYMTL_") ||
			key == "SWIFTUI_VIEW_DEBUG" {
			continue
		}
		if key == "LANG" {
			hasLang = true
		}
		if key == "LC_CTYPE" {
			hasCType = true
		}
		out = append(out, entry)
	}
	out = append(out, "TERM=xterm-256color", "COLORTERM=truecolor", "TERM_PROGRAM=Tentacle")
	if !hasLang {
		out = append(out, "LANG=en_US.UTF-8")
	}
	if !hasCType {
		out = append(out, "LC_CTYPE=UTF-8")
	}
	return out
}

func runLsofCWD(pids []int) map[int]string {
	if len(pids) == 0 {
		return nil
	}
	seen := make(map[int]struct{}, len(pids))
	parts := make([]string, 0, len(pids))
	for _, pid := range pids {
		if pid <= 0 {
			continue
		}
		if _, ok := seen[pid]; ok {
			continue
		}
		seen[pid] = struct{}{}
		parts = append(parts, strconv.Itoa(pid))
	}
	if len(parts) == 0 {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	lsofPath := "/usr/sbin/lsof"
	if _, err := os.Stat(lsofPath); err != nil {
		if p, lerr := exec.LookPath("lsof"); lerr == nil {
			lsofPath = p
		} else {
			return nil
		}
	}
	out, err := exec.CommandContext(ctx, lsofPath, "-a", "-d", "cwd", "-F", "pn", "-p", strings.Join(parts, ",")).Output()
	if err != nil && len(out) == 0 {
		return nil
	}
	result := make(map[int]string, len(parts))
	curPID := 0
	for _, line := range strings.Split(string(out), "\n") {
		if len(line) < 2 {
			continue
		}
		switch line[0] {
		case 'p':
			if p, err := strconv.Atoi(strings.TrimSpace(line[1:])); err == nil {
				curPID = p
			} else {
				curPID = 0
			}
		case 'n':
			if curPID > 0 {
				path := strings.TrimSpace(line[1:])
				if filepath.IsAbs(path) {
					result[curPID] = path
				}
			}
		}
	}
	return result
}
