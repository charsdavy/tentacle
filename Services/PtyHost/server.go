package main

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	maxHandoverBytesPerPty = 4 << 20 // 4 MiB buffered per PTY during live handover
	defaultIdleTimeout     = 15 * time.Second
)

type bufferedFrame struct {
	kind    byte
	ptyID   uint32
	payload []byte
}

type ptyPendingBuffer struct {
	frames    []bufferedFrame
	head      int
	dataBytes int
	truncated bool
}

func (b *ptyPendingBuffer) activeFrames() []bufferedFrame {
	if b == nil || b.head >= len(b.frames) {
		return nil
	}
	return b.frames[b.head:]
}

func (b *ptyPendingBuffer) compactIfNeeded() {
	if b.head == 0 {
		return
	}
	if b.head >= len(b.frames) {
		b.frames = nil
		b.head = 0
		return
	}
	if b.head >= 256 && b.head*2 >= len(b.frames) {
		remaining := make([]bufferedFrame, len(b.frames)-b.head)
		copy(remaining, b.frames[b.head:])
		b.frames = remaining
		b.head = 0
	}
}

type connController struct {
	conn    io.ReadWriteCloser
	writeMu sync.Mutex
	closed  bool
}

func (c *connController) Send(kind byte, payload []byte) error {
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	if c.closed {
		return net.ErrClosed
	}
	return writeFrame(c.conn, kind, payload)
}

func (c *connController) Close() {
	c.writeMu.Lock()
	if !c.closed {
		c.closed = true
		_ = c.conn.Close()
	}
	c.writeMu.Unlock()
}

type serverConfig struct {
	ListenPath  string
	TokenFile   string
	PidFile     string
	IdleTimeout time.Duration
	StdioMode   bool
}

type ptyHostServer struct {
	cfg      serverConfig
	token    string
	listener net.Listener
	sockIno  uint64
	sockDev  uint64

	mu        sync.Mutex
	nextPtyID uint32
	sessions  map[uint32]*ptySession

	streamMu   sync.Mutex
	controller *connController
	buffered   bool
	ptyBuffers map[uint32]*ptyPendingBuffer

	idleMu     sync.Mutex
	idleTimer  *time.Timer
	shutdownCh chan struct{}
	stopOnce   sync.Once
}

func newPtyHostServer(cfg serverConfig) (*ptyHostServer, error) {
	var token string
	if !cfg.StdioMode {
		if cfg.ListenPath == "" || cfg.TokenFile == "" {
			return nil, errors.New("listen path and token file are required in server mode")
		}
		t, err := loadOrCreateToken(cfg.TokenFile)
		if err != nil {
			return nil, err
		}
		token = t
	}
	if cfg.IdleTimeout <= 0 {
		cfg.IdleTimeout = defaultIdleTimeout
	}
	return &ptyHostServer{
		cfg:        cfg,
		token:      token,
		nextPtyID:  1,
		sessions:   make(map[uint32]*ptySession),
		ptyBuffers: make(map[uint32]*ptyPendingBuffer),
		shutdownCh: make(chan struct{}),
	}, nil
}

func loadOrCreateToken(path string) (string, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return "", fmt.Errorf("mkdir token dir: %w", err)
	}
	if data, err := os.ReadFile(path); err == nil {
		t := strings.TrimSpace(string(data))
		if len(t) >= 32 {
			_ = os.Chmod(path, 0o600)
			return t, nil
		}
	}
	var raw [32]byte
	if _, err := rand.Read(raw[:]); err != nil {
		return "", fmt.Errorf("generate token: %w", err)
	}
	token := hex.EncodeToString(raw[:])
	tmp := path + ".tmp." + strconv.Itoa(os.Getpid())
	if err := os.WriteFile(tmp, []byte(token+"\n"), 0o600); err != nil {
		return "", fmt.Errorf("write token file: %w", err)
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return "", fmt.Errorf("rename token file: %w", err)
	}
	return token, nil
}

func (s *ptyHostServer) RunUnix() error {
	dir := filepath.Dir(s.cfg.ListenPath)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("mkdir listen dir: %w", err)
	}
	_ = os.Chmod(dir, 0o700)

	// Refuse to clobber an already live pty-host on the same socket.
	if probeLiveSocket(s.cfg.ListenPath) {
		return fmt.Errorf("pty-host socket %s is already active", s.cfg.ListenPath)
	}

	var rnd [4]byte
	_, _ = rand.Read(rnd[:])
	tmpPath := filepath.Join(dir, fmt.Sprintf(".p%s", hex.EncodeToString(rnd[:])))
	_ = os.Remove(tmpPath)

	ln, err := net.Listen("unix", tmpPath)
	if err != nil {
		return fmt.Errorf("listen %s: %w", tmpPath, err)
	}
	if ul, ok := ln.(*net.UnixListener); ok {
		// Prevent Go's UnixListener.Close from blindly unlinking the socket path
		// if a newer daemon has already replaced it atomically.
		ul.SetUnlinkOnClose(false)
	}
	if err := os.Chmod(tmpPath, 0o600); err != nil {
		_ = ln.Close()
		_ = os.Remove(tmpPath)
		return fmt.Errorf("chmod socket: %w", err)
	}
	if err := os.Rename(tmpPath, s.cfg.ListenPath); err != nil {
		_ = ln.Close()
		_ = os.Remove(tmpPath)
		return fmt.Errorf("publish socket: %w", err)
	}
	if st, err := os.Stat(s.cfg.ListenPath); err == nil {
		if sys, ok := st.Sys().(*syscall.Stat_t); ok {
			s.sockIno = sys.Ino
			s.sockDev = uint64(sys.Dev)
		}
	}
	if s.cfg.PidFile != "" {
		_ = os.WriteFile(s.cfg.PidFile, []byte(strconv.Itoa(os.Getpid())+"\n"), 0o600)
	}

	s.listener = ln
	defer s.cleanupUnixFiles()

	s.rearmIdleTimer()

	acceptErr := make(chan error, 1)
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				acceptErr <- err
				return
			}
			go s.handleUnixConn(conn)
		}
	}()

	select {
	case <-s.shutdownCh:
		_ = ln.Close()
		s.disposeAllSessions()
		return nil
	case err := <-acceptErr:
		select {
		case <-s.shutdownCh:
			s.disposeAllSessions()
			return nil
		default:
			s.disposeAllSessions()
			return err
		}
	}
}

func probeLiveSocket(path string) bool {
	c, err := net.DialTimeout("unix", path, 250*time.Millisecond)
	if err != nil {
		return false
	}
	_ = c.Close()
	return true
}

func (s *ptyHostServer) cleanupUnixFiles() {
	if s.sockIno != 0 {
		if st, err := os.Stat(s.cfg.ListenPath); err == nil {
			if sys, ok := st.Sys().(*syscall.Stat_t); ok {
				if sys.Ino == s.sockIno && uint64(sys.Dev) == s.sockDev {
					_ = os.Remove(s.cfg.ListenPath)
				}
			}
		}
	}
	if s.cfg.PidFile != "" {
		if data, err := os.ReadFile(s.cfg.PidFile); err == nil {
			if strings.TrimSpace(string(data)) == strconv.Itoa(os.Getpid()) {
				_ = os.Remove(s.cfg.PidFile)
			}
		}
	}
}

type stdioReadWriteCloser struct {
	r io.Reader
	w io.Writer
}

func (s stdioReadWriteCloser) Read(p []byte) (int, error)  { return s.r.Read(p) }
func (s stdioReadWriteCloser) Write(p []byte) (int, error) { return s.w.Write(p) }
func (s stdioReadWriteCloser) Close() error                { return nil }

func (s *ptyHostServer) RunStdio(r io.Reader, w io.Writer) error {
	ctrl := &connController{conn: stdioReadWriteCloser{r: r, w: w}}
	s.streamMu.Lock()
	s.controller = ctrl
	s.streamMu.Unlock()

	defer func() {
		s.streamMu.Lock()
		if s.controller == ctrl {
			s.controller = nil
		}
		s.streamMu.Unlock()
		s.disposeAllSessions()
	}()

	s.serveControllerLoop(ctrl, true)
	return nil
}

func (s *ptyHostServer) handleUnixConn(conn net.Conn) {
	if err := verifyPeerUID(conn); err != nil {
		_ = conn.Close()
		return
	}
	ctrl := &connController{conn: conn}
	defer func() {
		ctrl.Close()
		s.streamMu.Lock()
		wasActive := s.controller == ctrl
		if wasActive {
			s.controller = nil
		}
		s.streamMu.Unlock()
		if wasActive {
			s.rearmIdleTimer()
		}
	}()

	s.serveControllerLoop(ctrl, false)
}

func (s *ptyHostServer) serveControllerLoop(ctrl *connController, preAuthenticated bool) {
	authed := preAuthenticated
	for {
		kind, payload, err := readFrame(ctrl.conn)
		if err != nil {
			return
		}
		switch kind {
		case kindCmdWrite:
			if !authed {
				return
			}
			ptyID, data, err := decodeCmdWrite(payload)
			if err != nil {
				continue
			}
			sess := s.getSession(ptyID)
			if sess != nil {
				_ = sess.Write(data)
			}
		case kindCmdJSON:
			var req cmdRequest
			if err := json.Unmarshal(payload, &req); err != nil {
				s.sendResponse(ctrl, cmdResponse{OK: false, Error: "invalid json: " + err.Error()})
				continue
			}
			if !authed {
				if req.Op != "hello" {
					s.sendResponse(ctrl, cmdResponse{ID: req.ID, OK: false, Error: "must authenticate with hello first"})
					return
				}
				if !s.cfg.StdioMode {
					if subtle.ConstantTimeCompare([]byte(req.Token), []byte(s.token)) != 1 {
						s.sendResponse(ctrl, cmdResponse{ID: req.ID, OK: false, Error: "invalid token"})
						return
					}
				}
				authed = true
				resp := s.handleHello(ctrl, req)
				s.sendResponse(ctrl, resp)
				if !resp.OK {
					return
				}
				continue
			}
			resp, postSend, shouldClose := s.handleCommand(ctrl, req)
			s.sendResponse(ctrl, resp)
			if postSend != nil {
				postSend()
			}
			if shouldClose {
				return
			}
		default:
			return
		}
	}
}

func (s *ptyHostServer) sendResponse(ctrl *connController, resp cmdResponse) {
	raw, err := encodeJSONFrame(resp)
	if err != nil {
		return
	}
	_ = ctrl.Send(kindEvtJSON, raw)
}

func (s *ptyHostServer) handleHello(ctrl *connController, req cmdRequest) cmdResponse {
	s.streamMu.Lock()
	var displaced *connController
	if s.controller != nil && s.controller != ctrl {
		if !req.ClaimController {
			s.streamMu.Unlock()
			return cmdResponse{ID: req.ID, OK: false, Error: "another controller is already attached (set claimController=true to take over)"}
		}
		displaced = s.controller
	}
	s.controller = ctrl
	if req.StartBuffered {
		s.buffered = true
	}
	truncatedIDs := s.truncatedPtyIDsLocked()
	s.streamMu.Unlock()

	if displaced != nil {
		displaced.Close()
	}
	s.cancelIdleTimer()

	return cmdResponse{
		ID:              req.ID,
		OK:              true,
		Protocol:        protocolVersion,
		Pid:             os.Getpid(),
		Sessions:        s.listSessions(),
		Truncated:       len(truncatedIDs) > 0,
		TruncatedPtyIDs: truncatedIDs,
	}
}

func (s *ptyHostServer) handleCommand(ctrl *connController, req cmdRequest) (cmdResponse, func(), bool) {
	switch req.Op {
	case "hello":
		return s.handleHello(ctrl, req), nil, false

	case "spawn":
		s.mu.Lock()
		id := s.nextPtyID
		s.nextPtyID++
		s.mu.Unlock()

		sess, err := spawnPtySession(id, req, sessionCallbacks{
			onData:        s.onSessionData,
			onExit:        s.onSessionExit,
			onInputClosed: s.onSessionInputClosed,
		})
		if err != nil {
			return cmdResponse{ID: req.ID, OK: false, Error: err.Error()}, nil, false
		}
		s.mu.Lock()
		s.sessions[id] = sess
		s.mu.Unlock()
		s.cancelIdleTimer()

		sum := sess.Summary()
		return cmdResponse{
			ID:       req.ID,
			OK:       true,
			PtyID:    id,
			ChildPid: sum.Pid,
			FgPgid:   sum.FgPgid,
			TTYName:  sum.TTYName,
			Session:  &sum,
		}, sess.StartIO, false

	case "resize":
		sess := s.getSession(req.PtyID)
		if sess == nil {
			return cmdResponse{ID: req.ID, OK: false, Error: "pty not found"}, nil, false
		}
		if err := sess.Resize(req.Cols, req.Rows); err != nil {
			return cmdResponse{ID: req.ID, OK: false, Error: err.Error()}, nil, false
		}
		return cmdResponse{ID: req.ID, OK: true}, nil, false

	case "signal":
		sess := s.getSession(req.PtyID)
		if sess == nil {
			return cmdResponse{ID: req.ID, OK: false, Error: "pty not found"}, nil, false
		}
		if err := sess.Signal(req.Signal); err != nil {
			return cmdResponse{ID: req.ID, OK: false, Error: err.Error()}, nil, false
		}
		return cmdResponse{ID: req.ID, OK: true}, nil, false

	case "pause":
		sess := s.getSession(req.PtyID)
		if sess == nil {
			return cmdResponse{ID: req.ID, OK: false, Error: "pty not found"}, nil, false
		}
		sess.Pause()
		return cmdResponse{ID: req.ID, OK: true}, nil, false

	case "resume":
		sess := s.getSession(req.PtyID)
		if sess == nil {
			return cmdResponse{ID: req.ID, OK: false, Error: "pty not found"}, nil, false
		}
		sess.Resume()
		return cmdResponse{ID: req.ID, OK: true}, nil, false

	case "dispose":
		sess := s.removeSession(req.PtyID)
		if sess == nil {
			return cmdResponse{ID: req.ID, OK: true}, nil, false
		}
		grace := defaultDisposeGrace
		if req.GraceMs > 0 {
			grace = time.Duration(req.GraceMs) * time.Millisecond
		}
		sess.Dispose(grace)
		return cmdResponse{ID: req.ID, OK: true}, nil, false

	case "list":
		return cmdResponse{ID: req.ID, OK: true, Sessions: s.listSessions()}, nil, false

	case "inspect":
		sess := s.getSession(req.PtyID)
		if sess == nil {
			return cmdResponse{ID: req.ID, OK: false, Error: "pty not found"}, nil, false
		}
		sum := sess.Summary()
		return cmdResponse{ID: req.ID, OK: true, Session: &sum}, nil, false

	case "crashReplay":
		sess := s.getSession(req.PtyID)
		if sess == nil {
			return cmdResponse{ID: req.ID, OK: false, Error: "pty not found"}, nil, false
		}
		return cmdResponse{ID: req.ID, OK: true, PtyID: req.PtyID, CrashReplay: sess.CrashReplay()}, nil, false

	case "prepareHandover":
		s.streamMu.Lock()
		if s.controller == ctrl {
			s.buffered = true
		}
		s.streamMu.Unlock()
		return cmdResponse{ID: req.ID, OK: true}, nil, false

	case "resumeStream":
		truncated, truncatedIDs := s.flushAndResumeStream(ctrl)
		return cmdResponse{
			ID:              req.ID,
			OK:              true,
			Truncated:       truncated,
			TruncatedPtyIDs: truncatedIDs,
		}, nil, false

	case "shutdown":
		s.triggerShutdown()
		return cmdResponse{ID: req.ID, OK: true}, nil, true

	default:
		return cmdResponse{ID: req.ID, OK: false, Error: fmt.Sprintf("unknown op %q", req.Op)}, nil, false
	}
}

func (s *ptyHostServer) onSessionData(ptyID uint32, fgPgid int, data []byte) {
	payload := encodeEvtData(ptyID, fgPgid, data)
	s.emitFrame(kindEvtData, ptyID, payload, true)
}

func (s *ptyHostServer) onSessionExit(ptyID uint32, sessionKey string, exitCode int, signal string) {
	ev := asyncEvent{
		Event:      "exit",
		PtyID:      ptyID,
		SessionKey: sessionKey,
		ExitCode:   exitCode,
		Signal:     signal,
	}
	payload, err := encodeJSONFrame(ev)
	if err != nil {
		return
	}
	s.emitFrame(kindEvtJSON, ptyID, payload, false)
	s.rearmIdleTimer()
}

func (s *ptyHostServer) onSessionInputClosed(ptyID uint32, sessionKey string, reason string) {
	ev := asyncEvent{
		Event:      "inputClosed",
		PtyID:      ptyID,
		SessionKey: sessionKey,
		Reason:     reason,
	}
	payload, err := encodeJSONFrame(ev)
	if err != nil {
		return
	}
	s.emitFrame(kindEvtJSON, ptyID, payload, false)
}

func (s *ptyHostServer) emitFrame(kind byte, ptyID uint32, payload []byte, isData bool) {
	s.streamMu.Lock()
	ctrl := s.controller
	shouldBuffer := s.buffered || ctrl == nil
	if shouldBuffer {
		if isData {
			// Buffer data when explicitly in handover-buffered mode or when detached.
			s.appendBufferedDataLocked(ptyID, payload)
		} else {
			// Never drop exit / inputClosed events.
			s.appendBufferedEventLocked(ptyID, kind, payload)
		}
		s.streamMu.Unlock()
		return
	}
	s.streamMu.Unlock()

	if err := ctrl.Send(kind, payload); err != nil {
		// Controller connection broke mid-write; preserve non-data events for next controller.
		if !isData {
			s.streamMu.Lock()
			s.appendBufferedEventLocked(ptyID, kind, payload)
			s.streamMu.Unlock()
		}
	}
}

func (s *ptyHostServer) ptyBufferLocked(ptyID uint32) *ptyPendingBuffer {
	buf := s.ptyBuffers[ptyID]
	if buf == nil {
		buf = &ptyPendingBuffer{}
		s.ptyBuffers[ptyID] = buf
	}
	return buf
}

func (s *ptyHostServer) appendBufferedEventLocked(ptyID uint32, kind byte, payload []byte) {
	buf := s.ptyBufferLocked(ptyID)
	buf.frames = append(buf.frames, bufferedFrame{
		kind:    kind,
		ptyID:   ptyID,
		payload: payload,
	})
}

func (s *ptyHostServer) appendBufferedDataLocked(ptyID uint32, payload []byte) {
	buf := s.ptyBufferLocked(ptyID)
	if len(payload) > maxHandoverBytesPerPty {
		// Keep the tail bytes (preserve 8-byte header + tail).
		if len(payload) > 8 {
			tail := make([]byte, maxHandoverBytesPerPty)
			copy(tail[:8], payload[:8])
			copy(tail[8:], payload[len(payload)-(maxHandoverBytesPerPty-8):])
			payload = tail
		}
		buf.truncated = true
	}

	buf.frames = append(buf.frames, bufferedFrame{
		kind:    kindEvtData,
		ptyID:   ptyID,
		payload: payload,
	})
	buf.dataBytes += len(payload)

	if buf.dataBytes <= maxHandoverBytesPerPty {
		return
	}
	// Drop oldest EVT_DATA frames for this ptyID until within budget; NEVER drop EVT_JSON events.
	buf.truncated = true
	// Fast O(1) path: pop data frames from the head of this PTY's queue.
	for buf.head < len(buf.frames) && buf.dataBytes > maxHandoverBytesPerPty && buf.frames[buf.head].kind == kindEvtData {
		buf.dataBytes -= len(buf.frames[buf.head].payload)
		buf.frames[buf.head] = bufferedFrame{}
		buf.head++
	}
	// Slow path only if an EVT_JSON sits ahead of older EVT_DATA frames.
	if buf.dataBytes > maxHandoverBytesPerPty {
		active := buf.frames[buf.head:]
		kept := make([]bufferedFrame, 0, len(active))
		for _, f := range active {
			if f.kind == kindEvtData && buf.dataBytes > maxHandoverBytesPerPty {
				buf.dataBytes -= len(f.payload)
				continue
			}
			kept = append(kept, f)
		}
		buf.frames = kept
		buf.head = 0
		return
	}
	buf.compactIfNeeded()
}

func (s *ptyHostServer) truncatedPtyIDsLocked() []uint32 {
	var ids []uint32
	for ptyID, buf := range s.ptyBuffers {
		if buf != nil && buf.truncated {
			ids = append(ids, ptyID)
		}
	}
	sort.Slice(ids, func(i, j int) bool { return ids[i] < ids[j] })
	return ids
}

func (s *ptyHostServer) flushAndResumeStream(ctrl *connController) (bool, []uint32) {
	// Keep streamMu held across draining pending buffered frames so no live frame can overtake buffered frames.
	s.streamMu.Lock()
	defer s.streamMu.Unlock()
	if s.controller != ctrl {
		return false, nil
	}
	truncatedIDs := s.truncatedPtyIDsLocked()
	buffers := s.ptyBuffers
	s.ptyBuffers = make(map[uint32]*ptyPendingBuffer)
	s.buffered = false

	ptyIDs := make([]uint32, 0, len(buffers))
	for ptyID := range buffers {
		ptyIDs = append(ptyIDs, ptyID)
	}
	sort.Slice(ptyIDs, func(i, j int) bool { return ptyIDs[i] < ptyIDs[j] })

	for _, ptyID := range ptyIDs {
		buf := buffers[ptyID]
		for _, f := range buf.activeFrames() {
			if err := ctrl.Send(f.kind, f.payload); err != nil {
				return len(truncatedIDs) > 0, truncatedIDs
			}
		}
	}
	return len(truncatedIDs) > 0, truncatedIDs
}

func (s *ptyHostServer) getSession(id uint32) *ptySession {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.sessions[id]
}

func (s *ptyHostServer) removeSession(id uint32) *ptySession {
	s.mu.Lock()
	defer s.mu.Unlock()
	sess := s.sessions[id]
	delete(s.sessions, id)
	return sess
}

func (s *ptyHostServer) listSessions() []sessionSummary {
	s.mu.Lock()
	list := make([]*ptySession, 0, len(s.sessions))
	for _, sess := range s.sessions {
		list = append(list, sess)
	}
	s.mu.Unlock()

	out := make([]sessionSummary, 0, len(list))
	for _, sess := range list {
		out = append(out, sess.Summary())
	}
	sort.Slice(out, func(i, j int) bool { return out[i].PtyID < out[j].PtyID })
	return out
}

func (s *ptyHostServer) aliveSessionCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	n := 0
	for _, sess := range s.sessions {
		sess.stateMu.Lock()
		if sess.alive {
			n++
		}
		sess.stateMu.Unlock()
	}
	return n
}

func (s *ptyHostServer) disposeAllSessions() {
	s.mu.Lock()
	list := make([]*ptySession, 0, len(s.sessions))
	for id, sess := range s.sessions {
		list = append(list, sess)
		delete(s.sessions, id)
	}
	s.mu.Unlock()

	var wg sync.WaitGroup
	for _, sess := range list {
		wg.Add(1)
		go func(sess *ptySession) {
			defer wg.Done()
			sess.Dispose(defaultDisposeGrace)
		}(sess)
	}
	wg.Wait()
}

func (s *ptyHostServer) cancelIdleTimer() {
	s.idleMu.Lock()
	if s.idleTimer != nil {
		s.idleTimer.Stop()
		s.idleTimer = nil
	}
	s.idleMu.Unlock()
}

func (s *ptyHostServer) rearmIdleTimer() {
	if s.cfg.StdioMode {
		return
	}
	s.streamMu.Lock()
	hasController := s.controller != nil
	s.streamMu.Unlock()
	if hasController || s.aliveSessionCount() > 0 {
		s.cancelIdleTimer()
		return
	}
	s.idleMu.Lock()
	if s.idleTimer != nil {
		s.idleTimer.Stop()
	}
	s.idleTimer = time.AfterFunc(s.cfg.IdleTimeout, func() {
		s.streamMu.Lock()
		hasCtrl := s.controller != nil
		s.streamMu.Unlock()
		if !hasCtrl && s.aliveSessionCount() == 0 {
			s.triggerShutdown()
		}
	})
	s.idleMu.Unlock()
}

func (s *ptyHostServer) triggerShutdown() {
	s.stopOnce.Do(func() {
		s.cancelIdleTimer()
		close(s.shutdownCh)
	})
}
