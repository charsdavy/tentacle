package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/creack/pty"
	"golang.org/x/sys/unix"
)

const (
	readBufferSize      = 64 * 1024
	maxWriteQueueBytes  = 16 << 20 // 16 MiB bounded write queue
	crashRingCapacity   = 256 * 1024
	defaultDisposeGrace = 300 * time.Millisecond
	exitDrainTimeout    = 500 * time.Millisecond
)

type crashRing struct {
	mu    sync.Mutex
	limit int
	buf   []byte
	pos   int // Oldest byte once full, zero while growing.
}

func newCrashRing(capacity int) *crashRing {
	return &crashRing{limit: capacity}
}

func (r *crashRing) Append(p []byte) {
	if len(p) == 0 || r.limit == 0 {
		return
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(p) >= r.limit {
		if len(r.buf) != r.limit {
			r.buf = make([]byte, r.limit)
		}
		copy(r.buf, p[len(p)-r.limit:])
		r.pos = 0
		return
	}
	if len(r.buf) < r.limit {
		n := min(len(p), r.limit-len(r.buf))
		if need := len(r.buf) + n; need > cap(r.buf) {
			buf := make([]byte, len(r.buf), min(r.limit, max(need, 2*cap(r.buf))))
			copy(buf, r.buf)
			r.buf = buf
		}
		r.buf = append(r.buf, p[:n]...)
		p = p[n:]
		if len(p) == 0 {
			return
		}
	}
	n := copy(r.buf[r.pos:], p)
	copy(r.buf, p[n:])
	r.pos = (r.pos + len(p)) % r.limit
}

func (r *crashRing) Snapshot() []byte {
	r.mu.Lock()
	defer r.mu.Unlock()
	if len(r.buf) == 0 {
		return nil
	}
	out := make([]byte, len(r.buf))
	n := copy(out, r.buf[r.pos:])
	copy(out[n:], r.buf[:r.pos])
	return out
}

type sessionCallbacks struct {
	// onData borrows the read buffer and must copy any bytes it retains.
	onData        func(ptyID uint32, fgPgid int, data []byte)
	onExit        func(ptyID uint32, sessionKey string, exitCode int, signal string)
	onInputClosed func(ptyID uint32, sessionKey string, reason string)
}

type ptySession struct {
	id         uint32
	sessionKey string
	pid        int
	ttyName    string

	cmd    *exec.Cmd
	master *os.File
	fd     int

	fdMu     sync.RWMutex
	fdClosed bool

	stateMu    sync.Mutex
	cols       int
	rows       int
	fgPgid     int
	alive      bool
	exitCode   int
	exitSignal string

	pauseMu   sync.Mutex
	pauseCond *sync.Cond
	paused    bool
	readStop  bool

	writeMu     sync.Mutex
	writeCond   *sync.Cond
	writeBuf    []byte
	inputClosed bool
	writeStop   bool

	readWake  [2]int
	writeWake [2]int

	ring      *crashRing
	callbacks sessionCallbacks

	readDone    chan struct{}
	writeDone   chan struct{}
	waitDone    chan struct{}
	stopIOOnce  sync.Once
	exitEmitted atomic.Bool
}

func spawnPtySession(id uint32, req cmdRequest, cb sessionCallbacks) (*ptySession, error) {
	if len(req.Argv) == 0 || strings.TrimSpace(req.Argv[0]) == "" {
		return nil, errors.New("argv must contain at least one executable")
	}
	cols := req.Cols
	rows := req.Rows
	if cols <= 0 {
		cols = 80
	}
	if rows <= 0 {
		rows = 24
	}

	cmd := exec.Command(req.Argv[0], req.Argv[1:]...)
	if req.Cwd != "" {
		cmd.Dir = req.Cwd
	}
	cmd.Env = buildChildEnv(req.Cwd, req.Env)

	master, err := pty.StartWithSize(cmd, &pty.Winsize{
		Cols: uint16(cols),
		Rows: uint16(rows),
	})
	if err != nil {
		return nil, fmt.Errorf("start pty: %w", err)
	}

	// Obtain raw fd; we drive both reads and writes with non-blocking unix.Poll + wake pipes.
	fd := int(master.Fd())
	enableIUTF8(fd)
	if err := unix.SetNonblock(fd, true); err != nil {
		_ = master.Close()
		_ = unix.Kill(-cmd.Process.Pid, unix.SIGKILL)
		_ = cmd.Wait()
		return nil, fmt.Errorf("set nonblock: %w", err)
	}

	readWake, err := newWakePipe()
	if err != nil {
		_ = master.Close()
		_ = unix.Kill(-cmd.Process.Pid, unix.SIGKILL)
		_ = cmd.Wait()
		return nil, fmt.Errorf("read wake pipe: %w", err)
	}
	writeWake, err := newWakePipe()
	if err != nil {
		closeWakePipe(readWake)
		_ = master.Close()
		_ = unix.Kill(-cmd.Process.Pid, unix.SIGKILL)
		_ = cmd.Wait()
		return nil, fmt.Errorf("write wake pipe: %w", err)
	}

	fg := foregroundPgid(fd)
	if fg <= 0 {
		fg = cmd.Process.Pid
	}

	s := &ptySession{
		id:         id,
		sessionKey: req.SessionKey,
		pid:        cmd.Process.Pid,
		ttyName:    ptsName(fd),
		cmd:        cmd,
		master:     master,
		fd:         fd,
		cols:       cols,
		rows:       rows,
		fgPgid:     fg,
		alive:      true,
		readWake:   readWake,
		writeWake:  writeWake,
		ring:       newCrashRing(crashRingCapacity),
		callbacks:  cb,
		readDone:   make(chan struct{}),
		writeDone:  make(chan struct{}),
		waitDone:   make(chan struct{}),
	}
	s.pauseCond = sync.NewCond(&s.pauseMu)
	s.writeCond = sync.NewCond(&s.writeMu)

	return s, nil
}

// StartIO begins pumping PTY output, queued input, and child exit events.
// Called by the server after writing the spawn response so the controller
// always observes the assigned ptyId before the first EVT_DATA or exit frame.
func (s *ptySession) StartIO() {
	go s.readLoop()
	go s.writeLoop()
	go s.waitLoop()
}

func buildChildEnv(cwd string, overrides map[string]string) []string {
	merged := make(map[string]string)
	for _, entry := range os.Environ() {
		k, v, ok := strings.Cut(entry, "=")
		if !ok {
			continue
		}
		// Never leak parent tmux variables into direct PTY sessions.
		if k == "TMUX" || k == "TMUX_PANE" {
			continue
		}
		merged[k] = v
	}
	if _, ok := merged["TERM"]; !ok {
		merged["TERM"] = "xterm-256color"
	}
	if _, ok := merged["COLORTERM"]; !ok {
		merged["COLORTERM"] = "truecolor"
	}
	if _, ok := merged["TERM_PROGRAM"]; !ok {
		merged["TERM_PROGRAM"] = "Tentacle"
	}
	if cwd != "" {
		merged["PWD"] = cwd
	}
	for k, v := range overrides {
		if k == "TMUX" || k == "TMUX_PANE" {
			continue
		}
		merged[k] = v
	}
	out := make([]string, 0, len(merged))
	for k, v := range merged {
		out = append(out, k+"="+v)
	}
	return out
}

func newWakePipe() ([2]int, error) {
	var fds [2]int
	if err := unix.Pipe(fds[:]); err != nil {
		return fds, err
	}
	unix.CloseOnExec(fds[0])
	unix.CloseOnExec(fds[1])
	_ = unix.SetNonblock(fds[0], true)
	_ = unix.SetNonblock(fds[1], true)
	return fds, nil
}

func wakePipeSignal(fds [2]int) {
	var b [1]byte
	_, _ = unix.Write(fds[1], b[:])
}

func drainWakePipe(fds [2]int) {
	var buf [64]byte
	for {
		n, err := unix.Read(fds[0], buf[:])
		if n <= 0 || err != nil {
			return
		}
	}
}

func closeWakePipe(fds [2]int) {
	if fds[0] > 0 {
		_ = unix.Close(fds[0])
	}
	if fds[1] > 0 {
		_ = unix.Close(fds[1])
	}
}

func (s *ptySession) readLoop() {
	defer close(s.readDone)
	buf := make([]byte, readBufferSize)
	pfds := []unix.PollFd{
		{Fd: int32(s.fd), Events: unix.POLLIN},
		{Fd: int32(s.readWake[0]), Events: unix.POLLIN},
	}

	for {
		s.pauseMu.Lock()
		for s.paused && !s.readStop {
			s.pauseCond.Wait()
		}
		stopping := s.readStop
		s.pauseMu.Unlock()
		if stopping {
			return
		}

		pfds[0].Revents = 0
		pfds[1].Revents = 0
		_, err := unix.Poll(pfds, -1)
		if err != nil {
			if errors.Is(err, unix.EINTR) {
				continue
			}
			return
		}

		if pfds[1].Revents != 0 {
			drainWakePipe(s.readWake)
			s.pauseMu.Lock()
			stopping = s.readStop
			paused := s.paused
			s.pauseMu.Unlock()
			if stopping {
				return
			}
			if paused {
				continue
			}
		}

		if pfds[0].Revents&(unix.POLLIN|unix.POLLHUP|unix.POLLERR|unix.POLLNVAL) != 0 {
			brokeForPause := false
			for {
				s.pauseMu.Lock()
				if s.readStop || s.paused {
					stopping = s.readStop
					brokeForPause = s.paused && !s.readStop
					s.pauseMu.Unlock()
					if stopping {
						return
					}
					break
				}
				s.pauseMu.Unlock()

				n, readErr := unix.Read(s.fd, buf)
				if n > 0 {
					chunk := buf[:n:n]
					fg := foregroundPgid(s.fd)
					if fg > 0 {
						s.stateMu.Lock()
						s.fgPgid = fg
						s.stateMu.Unlock()
					}
					s.ring.Append(chunk)
					if s.callbacks.onData != nil {
						s.callbacks.onData(s.id, fg, chunk)
					}
				}
				if readErr != nil {
					if errors.Is(readErr, unix.EAGAIN) || errors.Is(readErr, unix.EWOULDBLOCK) {
						break
					}
					if errors.Is(readErr, unix.EINTR) {
						continue
					}
					// EIO / EBADF / EOF on PTY master signals slave closed.
					return
				}
				if n == 0 {
					return
				}
			}
			if !brokeForPause && pfds[0].Revents&(unix.POLLHUP|unix.POLLNVAL) != 0 {
				return
			}
		}
	}
}

func (s *ptySession) writeLoop() {
	defer close(s.writeDone)
	pfds := []unix.PollFd{
		{Fd: int32(s.fd), Events: unix.POLLOUT},
		{Fd: int32(s.writeWake[0]), Events: unix.POLLIN},
	}

	for {
		s.writeMu.Lock()
		for len(s.writeBuf) == 0 && !s.writeStop && !s.inputClosed {
			s.writeCond.Wait()
		}
		if s.writeStop || (s.inputClosed && len(s.writeBuf) == 0) {
			s.writeMu.Unlock()
			return
		}
		// Hand the prefix to this writer. Enqueue only appends after the suffix.
		chunkLen := min(len(s.writeBuf), readBufferSize)
		pending := s.writeBuf[:chunkLen:chunkLen]
		s.writeBuf = s.writeBuf[chunkLen:]
		if len(s.writeBuf) == 0 {
			s.writeBuf = nil
		}
		s.writeMu.Unlock()

		offset := 0
		for offset < len(pending) {
			n, err := unix.Write(s.fd, pending[offset:])
			if n > 0 {
				offset += n
				continue
			}
			if err != nil {
				if errors.Is(err, unix.EINTR) {
					continue
				}
				if errors.Is(err, unix.EAGAIN) || errors.Is(err, unix.EWOULDBLOCK) {
					pfds[0].Revents = 0
					pfds[1].Revents = 0
					_, pollErr := unix.Poll(pfds, -1)
					if pollErr != nil && !errors.Is(pollErr, unix.EINTR) {
						s.markInputClosed("write_poll_error")
						return
					}
					if pfds[1].Revents != 0 {
						drainWakePipe(s.writeWake)
						s.writeMu.Lock()
						stop := s.writeStop
						s.writeMu.Unlock()
						if stop {
							return
						}
					}
					if pfds[0].Revents&(unix.POLLERR|unix.POLLHUP|unix.POLLNVAL) != 0 {
						s.markInputClosed("pty_closed")
						return
					}
					continue
				}
				s.markInputClosed("write_error")
				return
			}
		}
	}
}

func (s *ptySession) markInputClosed(reason string) {
	s.writeMu.Lock()
	already := s.inputClosed
	s.inputClosed = true
	s.writeBuf = nil
	s.writeCond.Broadcast()
	s.writeMu.Unlock()
	if !already && s.callbacks.onInputClosed != nil {
		s.callbacks.onInputClosed(s.id, s.sessionKey, reason)
	}
}

func (s *ptySession) Write(data []byte) error {
	if len(data) == 0 {
		return nil
	}
	s.writeMu.Lock()
	if s.writeStop || s.inputClosed {
		s.writeMu.Unlock()
		return errors.New("pty input closed")
	}
	if len(s.writeBuf)+len(data) > maxWriteQueueBytes {
		s.inputClosed = true
		s.writeBuf = nil
		s.writeCond.Broadcast()
		s.writeMu.Unlock()
		wakePipeSignal(s.writeWake)
		if s.callbacks.onInputClosed != nil {
			s.callbacks.onInputClosed(s.id, s.sessionKey, "write_queue_overflow")
		}
		return errors.New("pty write queue overflow (16 MiB limit)")
	}
	s.writeBuf = append(s.writeBuf, data...)
	s.writeCond.Signal()
	s.writeMu.Unlock()
	return nil
}

func (s *ptySession) Resize(cols, rows int) error {
	if cols <= 0 || rows <= 0 {
		return fmt.Errorf("invalid resize dimensions %dx%d", cols, rows)
	}
	s.fdMu.RLock()
	if s.fdClosed {
		s.fdMu.RUnlock()
		return errors.New("pty already closed")
	}
	ws := &unix.Winsize{
		Col: uint16(cols),
		Row: uint16(rows),
	}
	err := unix.IoctlSetWinsize(s.fd, unix.TIOCSWINSZ, ws)
	s.fdMu.RUnlock()
	if err != nil {
		return fmt.Errorf("TIOCSWINSZ: %w", err)
	}
	s.stateMu.Lock()
	s.cols = cols
	s.rows = rows
	s.stateMu.Unlock()
	return nil
}

func (s *ptySession) Pause() {
	s.pauseMu.Lock()
	s.paused = true
	s.pauseMu.Unlock()
	wakePipeSignal(s.readWake)
}

func (s *ptySession) Resume() {
	s.pauseMu.Lock()
	s.paused = false
	s.pauseCond.Broadcast()
	s.pauseMu.Unlock()
	wakePipeSignal(s.readWake)
}

func (s *ptySession) Signal(sigName string) error {
	sig, err := parseSignal(sigName)
	if err != nil {
		return err
	}
	if err := unix.Kill(-s.pid, sig); err != nil && !errors.Is(err, unix.ESRCH) {
		return unix.Kill(s.pid, sig)
	}
	return nil
}

func (s *ptySession) Summary() sessionSummary {
	var fg int
	s.fdMu.RLock()
	if !s.fdClosed {
		fg = foregroundPgid(s.fd)
	}
	s.fdMu.RUnlock()

	s.stateMu.Lock()
	defer s.stateMu.Unlock()
	if fg > 0 {
		s.fgPgid = fg
	}
	return sessionSummary{
		PtyID:      s.id,
		SessionKey: s.sessionKey,
		Pid:        s.pid,
		FgPgid:     s.fgPgid,
		TTYName:    s.ttyName,
		Cols:       s.cols,
		Rows:       s.rows,
		Alive:      s.alive,
		ExitCode:   s.exitCode,
		ExitSignal: s.exitSignal,
	}
}

func (s *ptySession) CrashReplay() []byte {
	return s.ring.Snapshot()
}

func (s *ptySession) waitLoop() {
	defer close(s.waitDone)

	waitErr := s.cmd.Wait()
	exitCode := 0
	exitSignal := ""
	if s.cmd.ProcessState != nil {
		if ws, ok := s.cmd.ProcessState.Sys().(syscall.WaitStatus); ok {
			if ws.Signaled() {
				exitSignal = ws.Signal().String()
				exitCode = 128 + int(ws.Signal())
			} else {
				exitCode = ws.ExitStatus()
			}
		} else {
			exitCode = s.cmd.ProcessState.ExitCode()
		}
	} else if waitErr != nil {
		exitCode = 1
	}

	// Allow readLoop to drain trailing output from the kernel PTY buffer before exit event.
	select {
	case <-s.readDone:
	case <-time.After(exitDrainTimeout):
	}

	s.stopIO()

	s.stateMu.Lock()
	s.alive = false
	s.exitCode = exitCode
	s.exitSignal = exitSignal
	s.stateMu.Unlock()

	if s.exitEmitted.CompareAndSwap(false, true) && s.callbacks.onExit != nil {
		s.callbacks.onExit(s.id, s.sessionKey, exitCode, exitSignal)
	}
}

func (s *ptySession) stopIO() {
	s.stopIOOnce.Do(func() {
		s.pauseMu.Lock()
		s.readStop = true
		s.paused = false
		s.pauseCond.Broadcast()
		s.pauseMu.Unlock()
		wakePipeSignal(s.readWake)

		s.writeMu.Lock()
		s.writeStop = true
		s.writeBuf = nil
		s.writeCond.Broadcast()
		s.writeMu.Unlock()
		wakePipeSignal(s.writeWake)

		<-s.readDone
		<-s.writeDone

		s.fdMu.Lock()
		if !s.fdClosed {
			s.fdClosed = true
			_ = s.master.Close()
			closeWakePipe(s.readWake)
			closeWakePipe(s.writeWake)
		}
		s.fdMu.Unlock()
	})
}

func (s *ptySession) Dispose(grace time.Duration) {
	if grace <= 0 {
		grace = defaultDisposeGrace
	}
	// If already exited, just ensure waitLoop completed.
	select {
	case <-s.waitDone:
		return
	default:
	}

	_ = unix.Kill(-s.pid, unix.SIGHUP)
	_ = unix.Kill(s.pid, unix.SIGHUP)

	select {
	case <-s.waitDone:
		return
	case <-time.After(grace):
	}

	_ = unix.Kill(-s.pid, unix.SIGKILL)
	_ = unix.Kill(s.pid, unix.SIGKILL)

	select {
	case <-s.waitDone:
	case <-time.After(time.Second):
		// Last-resort unblock of master FD if child is unkillable.
		s.stopIO()
	}
}

func parseSignal(name string) (syscall.Signal, error) {
	n := strings.ToUpper(strings.TrimSpace(name))
	n = strings.TrimPrefix(n, "SIG")
	switch n {
	case "HUP":
		return unix.SIGHUP, nil
	case "INT":
		return unix.SIGINT, nil
	case "QUIT":
		return unix.SIGQUIT, nil
	case "KILL":
		return unix.SIGKILL, nil
	case "TERM":
		return unix.SIGTERM, nil
	case "CONT":
		return unix.SIGCONT, nil
	case "STOP":
		return unix.SIGSTOP, nil
	case "TSTP":
		return unix.SIGTSTP, nil
	case "USR1":
		return unix.SIGUSR1, nil
	case "USR2":
		return unix.SIGUSR2, nil
	case "WINCH":
		return unix.SIGWINCH, nil
	default:
		return 0, fmt.Errorf("unsupported signal %q", name)
	}
}
