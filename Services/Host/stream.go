package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"net/url"
	"path/filepath"
	"runtime/debug"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"charm.land/cvt"
	uv "github.com/charmbracelet/ultraviolet"
	"github.com/charmbracelet/x/ansi"
	"github.com/klauspost/compress/s2"
)

const (
	// A viewer outside the replay window receives a complete snapshot.
	maxStreamJournalBytes = 24 << 20
	// Tiny writes can exhaust memory through frame headers before the byte limit.
	maxStreamJournalChunks    = 8192
	maxStreamOutputChunkBytes = 48 * 1024
	ackWindowBytes            = 512 * 1024
	ackResumeLowWater         = 128 * 1024
	backgroundCadenceInterval = 50 * time.Millisecond
	streamIdleSuspendRunning  = 60 * time.Second
	streamIdleSuspendExited   = 5 * time.Second
)

// Tracked DEC private modes that must be reset on snapshot baseline and
// rehydrated at the end of a snapshot so reconnecting clients inherit exact
// terminal input/mouse/paste semantics without replaying the entire history.
var trackedRehydrateDECModes = []int{
	1,    // DECCKM Application Cursor Keys
	45,   // Reverse Wraparound
	66,   // DECNKM Application Keypad
	1000, // Normal Mouse Tracking
	1002, // Button-Event Mouse Tracking
	1003, // Any-Event Mouse Tracking
	1004, // Focus Reporting
	1005, // UTF-8 Mouse Mode
	1006, // SGR Mouse Mode
	1015, // URXVT Mouse Mode
	1016, // SGR-Pixels Mouse Mode
	2004, // Bracketed Paste Mode
	2031, // Color Scheme Update Notifications
	2048, // In-Band Resize Notification
}

var trackedRehydrateDECModeSet = func() map[int]bool {
	m := make(map[int]bool, len(trackedRehydrateDECModes))
	for _, code := range trackedRehydrateDECModes {
		m[code] = true
	}
	return m
}()

const snapshotBaselineModeReset = "\x1b[?1l\x1b[?45l\x1b[?66l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1004l\x1b[?1005l\x1b[?1006l\x1b[?1015l\x1b[?1016l\x1b[?2004l\x1b[?2031l\x1b[?2048l\x1b[?7h"

type streamJournalChunk struct {
	seq     uint64
	data    []byte
	rawSize int // nonzero for an S2 block, eviction always counts original bytes
}

func makeJournalChunk(seq uint64, data []byte) streamJournalChunk {
	if len(data) >= 4096 {
		if encoded := s2.Encode(nil, data); len(encoded) < len(data)*3/4 {
			// Encode reserves space for worst-case expansion. Only keep the
			// compressed bytes, independent of the live viewer's frame.
			return streamJournalChunk{seq: seq, data: bytes.Clone(encoded), rawSize: len(data)}
		}
	}
	return streamJournalChunk{seq: seq, data: data}
}

func (c streamJournalChunk) originalSize() int {
	if c.rawSize != 0 {
		return c.rawSize
	}
	return len(c.data)
}

func (c streamJournalChunk) bytes() ([]byte, error) {
	if c.rawSize == 0 {
		return c.data, nil
	}
	return s2.Decode(nil, c.data)
}

func (c streamJournalChunk) replayTo(v *viewer) bool {
	data, err := c.bytes()
	if err != nil || len(data) != c.originalSize() {
		return false
	}
	v.sendStreamOutputAt(c.seq, data)
	v.streamSequence = c.seq
	return true
}

// terminalStream owns the single authoritative headless VT emulator for one
// session. Raw OS PTY bytes flow directly from tentacle-pty-host into this
// emulator and out to attached viewers without any intermediate multiplexer.
type terminalStream struct {
	h         *Host
	sessionID string

	mu                 sync.Mutex
	emu                *cvt.Emulator
	cols               int
	rows               int
	seq                uint64
	generation         uint64
	coverageEpoch      uint64
	journal            []streamJournalChunk
	journalAt          int64
	journalMinSeq      uint64
	token              string
	inCh               chan []byte
	ctx                context.Context
	cancel             context.CancelFunc
	alternate          atomic.Bool
	mouseTracking      atomic.Bool
	activeDECModes     map[int]bool
	autoWrapOff        bool
	normalScreen       []string
	history            scrollHistory
	title              string
	oscCwd             string
	suppressCallbacks  bool
	pendingAltChanged  bool
	pendingAltValue    bool
	pendingMouseChange bool
	pendingMouseValue  bool
	pendingCwd         string
	pendingTitle       string
	lastActivityAt     time.Time
	lastAlertAt        time.Time
	oscMu              sync.Mutex
	osc                oscScanner
	lastStatusReply    time.Time
	suspended          bool
	suspendedSnapshot  []byte
	suspendedPreview   *string
	suspendedHistory   scrollHistory
	suspendedTruncated bool
	checkpointGen      uint64
	checkpointModTime  time.Time
	coldRevivePrepared bool
	ended              atomic.Bool
	stopped            atomic.Bool
	done               chan struct{}

	resizeMu         sync.Mutex
	resizeExecMu     sync.Mutex
	resizeWantCols   int
	resizeWantRows   int
	resizeHasPending bool
	resizeRunning    bool
}

type streamAttachment struct {
	resumed       bool
	sequence      uint64
	generation    uint64
	coverageEpoch uint64
	truncated     bool
	alternate     bool
	cols          int
	rows          int
	snapshot      []byte
	replay        []streamJournalChunk
}

func newStreamToken() string {
	raw := make([]byte, 16)
	if _, err := rand.Read(raw); err != nil {
		return newID()
	}
	return hex.EncodeToString(raw)
}

func newTerminalStream(h *Host, id string, cols, rows int, initialBytes []byte) *terminalStream {
	if cols < 1 {
		cols = 80
	}
	if rows < 1 {
		rows = 24
	}
	ctx, cancel := context.WithCancel(context.Background())
	s := &terminalStream{
		h:              h,
		sessionID:      id,
		cols:           cols,
		rows:           rows,
		coverageEpoch:  1,
		token:          newStreamToken(),
		journalMinSeq:  1,
		inCh:           make(chan []byte, 256),
		ctx:            ctx,
		cancel:         cancel,
		activeDECModes: make(map[int]bool),
		lastActivityAt: time.Now(),
		done:           make(chan struct{}),
	}
	s.mu.Lock()
	s.emu = s.buildEmulatorLocked(cols, rows)
	if len(initialBytes) > 0 {
		s.suppressCallbacks = true
		s.writeEmulatorLocked(initialBytes)
		s.suppressCallbacks = false
		s.alternate.Store(s.emu.IsAltScreen())
		s.mouseTracking.Store(s.isMouseTrackingLocked())
		s.generation = 1
	}
	s.mu.Unlock()

	go s.coalesceLoop()
	return s
}

func newSuspendedTerminalStream(h *Host, id string, cols, rows int, compressedS2 []byte, modTime time.Time) *terminalStream {
	if cols < 1 {
		cols = 80
	}
	if rows < 1 {
		rows = 24
	}
	ctx, cancel := context.WithCancel(context.Background())
	var snap []byte
	var gen uint64
	if len(compressedS2) > 0 {
		snap = append([]byte(nil), compressedS2...)
		gen = 1
	}
	s := &terminalStream{
		h:                 h,
		sessionID:         id,
		cols:              cols,
		rows:              rows,
		generation:        gen,
		checkpointGen:     gen,
		coverageEpoch:     1,
		token:             newStreamToken(),
		journalMinSeq:     1,
		inCh:              make(chan []byte, 256),
		ctx:               ctx,
		cancel:            cancel,
		activeDECModes:    make(map[int]bool),
		lastActivityAt:    time.Now(),
		suspended:         true,
		suspendedSnapshot: snap,
		checkpointModTime: modTime,
		done:              make(chan struct{}),
	}
	go s.coalesceLoop()
	return s
}

func (s *terminalStream) buildEmulatorLocked(cols, rows int) *cvt.Emulator {
	emu := cvt.NewEmulator(cols, rows)
	emu.SetScrollbackSize(maxScrollbackLines)
	// Observe ED 3 in the parser so split sequences work and a clear in
	// the alternate screen does not erase the primary history. Returning
	// false lets cvt run its normal erase handler afterwards.
	emu.RegisterCsiHandler('J', func(params ansi.Params) bool {
		if mode, _, _ := params.Param(0, 0); mode == 3 && !emu.IsAltScreen() {
			s.history = scrollHistory{}
		}
		return false
	})
	emu.SetCallbacks(cvt.Callbacks{
		AltScreen: func(on bool) {
			prev := s.alternate.Swap(on)
			if !on {
				s.normalScreen = nil
			}
			if !s.suppressCallbacks && prev != on {
				s.pendingAltChanged = true
				s.pendingAltValue = on
			}
		},
		EnableMode: func(mode ansi.Mode) {
			dm, ok := mode.(ansi.DECMode)
			if !ok {
				return
			}
			code := int(dm)
			if code == 7 {
				s.autoWrapOff = false
				return
			}
			if trackedRehydrateDECModeSet[code] {
				s.activeDECModes[code] = true
				s.updateMouseTrackingLocked()
			}
		},
		DisableMode: func(mode ansi.Mode) {
			dm, ok := mode.(ansi.DECMode)
			if !ok {
				return
			}
			code := int(dm)
			if code == 7 {
				s.autoWrapOff = true
				return
			}
			if trackedRehydrateDECModeSet[code] {
				delete(s.activeDECModes, code)
				s.updateMouseTrackingLocked()
			}
		},
		WorkingDirectory: func(raw string) {
			if dir := parseOSC7WorkingDirectory(raw); dir != "" {
				s.oscCwd = dir
				if !s.suppressCallbacks {
					s.pendingCwd = dir
				}
			}
		},
		Title: func(title string) {
			s.title = title
			if !s.suppressCallbacks {
				s.pendingTitle = title
			}
		},
	})
	// Real clients answer terminal queries via terminal.reply; drain the
	// emulator's response pipe so Write never blocks on its internal io.Pipe.
	go func() {
		_, _ = io.Copy(io.Discard, emu)
	}()
	return emu
}

func (s *terminalStream) drainHistoryLocked() {
	sb := s.emu.Scrollback()
	if sb.Len() == 0 {
		return
	}
	for _, line := range sb.Lines() {
		s.history.push(line.Render())
	}
	sb.Clear()
}

func (s *terminalStream) compactHistoryLocked() []string {
	s.drainHistoryLocked()
	return s.history.suffix(maxScrollbackLines)
}

// Checkpoint replays may contain megabytes of output. Drain between
// complete lines so even a cold restore has a small temporary cell buffer.
// Don't split a grapheme cluster across emulator writes.
func (s *terminalStream) writeEmulatorLocked(data []byte) {
	const batch = 8192
	for len(data) > 0 {
		n := len(data)
		if n > batch {
			if i := bytes.IndexByte(data[batch:], '\n'); i >= 0 {
				n = batch + i + 1
			}
		}
		_, _ = s.emu.Write(data[:n])
		s.drainHistoryLocked()
		data = data[n:]
	}
}

func (s *terminalStream) isMouseTrackingLocked() bool {
	return s.activeDECModes[1000] || s.activeDECModes[1002] || s.activeDECModes[1003]
}

func (s *terminalStream) updateMouseTrackingLocked() {
	next := s.isMouseTrackingLocked()
	prev := s.mouseTracking.Swap(next)
	if !s.suppressCallbacks && prev != next {
		s.pendingMouseChange = true
		s.pendingMouseValue = next
	}
}

func (s *terminalStream) pushRawData(data []byte) {
	if len(data) == 0 || s.stopped.Load() || s.ended.Load() {
		return
	}
	chunk := make([]byte, len(data))
	copy(chunk, data)
	select {
	case s.inCh <- chunk:
	case <-s.ctx.Done():
	}
}

func (s *terminalStream) coalesceLoop() {
	defer close(s.done)
	coalesceTerminalOutput(s.ctx, s.inCh, func(batch []byte) {
		s.ingest(batch)
	})
}

func (h *Host) ensureTerminalStream(id string, cols, rows int) *terminalStream {
	h.streamMu.Lock()
	if existing := h.streams[id]; existing != nil && !existing.ended.Load() {
		h.streamMu.Unlock()
		return existing
	}
	h.streamMu.Unlock()

	stream := newTerminalStream(h, id, cols, rows, nil)
	h.streamMu.Lock()
	if existing := h.streams[id]; existing != nil && !existing.ended.Load() {
		h.streamMu.Unlock()
		stream.stop()
		stream.wait()
		return existing
	}
	h.streams[id] = stream
	h.streamMu.Unlock()
	return stream
}

func (h *Host) registerTerminalStream(id string, stream *terminalStream) {
	h.streamMu.Lock()
	old := h.streams[id]
	h.streams[id] = stream
	h.streamMu.Unlock()
	if old != nil && old != stream {
		old.stop()
		old.wait()
	}
}

func (h *Host) terminalStream(id string) *terminalStream {
	h.streamMu.Lock()
	defer h.streamMu.Unlock()
	stream := h.streams[id]
	if stream == nil || stream.ended.Load() {
		return nil
	}
	return stream
}

func (h *Host) takeTerminalStream(id string) *terminalStream {
	h.streamMu.Lock()
	stream := h.streams[id]
	delete(h.streams, id)
	h.streamMu.Unlock()
	return stream
}

func (h *Host) resizeTerminalStream(id string, cols, rows int) {
	if stream := h.terminalStream(id); stream != nil {
		stream.enqueueResize(cols, rows)
	}
}

func (s *terminalStream) stop() {
	s.ended.Store(true)
	if s.stopped.Swap(true) {
		return
	}
	if s.cancel != nil {
		s.cancel()
	}
	s.mu.Lock()
	emu := s.emu
	s.emu = nil
	s.history = scrollHistory{}
	s.suspendedHistory = scrollHistory{}
	s.mu.Unlock()
	if emu != nil {
		_ = emu.Close()
	}
}

func (s *terminalStream) wait() {
	if s.done != nil {
		<-s.done
	}
}

func (h *Host) sweepIdleStreams() {
	now := time.Now()
	h.streamMu.Lock()
	streams := make([]*terminalStream, 0, len(h.streams))
	for _, s := range h.streams {
		streams = append(streams, s)
	}
	h.streamMu.Unlock()

	slept := 0
	for _, s := range streams {
		h.mu.Lock()
		hasViewers := len(h.viewers[s.sessionID]) > 0
		sess := h.db.Sessions[s.sessionID]
		exited := sess != nil && sess.State == "exited"
		h.mu.Unlock()
		if s.suspendIfIdle(now, hasViewers, exited) {
			slept++
		}
	}
	// Coalesce large attachments and idle suspensions. Once traffic stops
	// there may be no further allocations to trigger another collection.
	h.streamMu.Lock()
	if slept > 0 {
		h.idleReclaimAt = now.Add(2 * time.Second)
	} else if !h.idleReclaimAt.IsZero() && !now.Before(h.idleReclaimAt) {
		h.idleReclaimAt = time.Time{}
		go debug.FreeOSMemory()
	}
	h.streamMu.Unlock()
}

func (s *terminalStream) suspendIfIdle(now time.Time, hasViewers bool, exited bool) bool {
	if hasViewers || s.ended.Load() {
		return false
	}
	threshold := streamIdleSuspendRunning
	if exited {
		threshold = streamIdleSuspendExited
	}
	s.mu.Lock()
	if s.suspended || s.emu == nil || now.Sub(s.lastActivityAt) < threshold {
		s.mu.Unlock()
		return false
	}
	// The wire byte budget never limits local history. Retain the immutable
	// blocks during suspension, independently of the bounded wire snapshot.
	s.drainHistoryLocked()
	// Session-list polling must not reconstruct every sleeping emulator.
	lines, _, _ := s.plainTextLinesLocked(previewLookbackLines)
	preview := strings.ToValidUTF8(strings.Join(lines, "\n"), "")
	s.suspendedPreview = &preview
	snap, truncated := s.snapshotLocked()
	compressed := bytes.Clone(s2.Encode(nil, snap))
	s.history.pack(len(s.history.tail))
	s.suspendedHistory = s.history
	oldEmu := s.emu
	s.emu = nil
	s.history = scrollHistory{}
	s.suspended = true
	s.suspendedSnapshot = compressed
	s.suspendedTruncated = truncated
	s.journal = nil
	s.journalAt = 0
	s.journalMinSeq = s.seq + 1
	s.mu.Unlock()
	if oldEmu != nil {
		_ = oldEmu.Close()
	}
	return true
}

func (s *terminalStream) wakeLocked() {
	if !s.suspended && s.emu != nil {
		return
	}
	cols, rows := s.cols, s.rows
	if cols < 1 {
		cols = 80
	}
	if rows < 1 {
		rows = 24
	}
	emu := s.buildEmulatorLocked(cols, rows)
	s.emu = emu
	if len(s.suspendedSnapshot) > 0 {
		if raw, err := s2.Decode(nil, s.suspendedSnapshot); err == nil && len(raw) > 0 {
			s.suppressCallbacks = true
			s.writeEmulatorLocked(raw)
			s.suppressCallbacks = false
			s.alternate.Store(emu.IsAltScreen())
			s.mouseTracking.Store(s.isMouseTrackingLocked())
		}
	}
	if s.suspendedHistory.count > 0 {
		// Replace the snapshot's partial scrollback, including any extra
		// wrapping from replay. Cold disk checkpoints have no local blocks.
		s.history = s.suspendedHistory
		s.suspendedHistory = scrollHistory{}
	}
	s.suspended = false
	s.suspendedSnapshot = nil
	s.suspendedPreview = nil
	s.suspendedTruncated = false
}

func (s *terminalStream) exportCheckpoint() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.suspended && len(s.suspendedSnapshot) > 0 {
		return append([]byte(nil), s.suspendedSnapshot...)
	}
	if s.emu == nil {
		return nil
	}
	snap, _ := s.snapshotLocked()
	if len(snap) == 0 {
		return nil
	}
	return s2.Encode(nil, snap)
}

func (s *terminalStream) exportCheckpointIfDirty() ([]byte, uint64, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	// A resize changes the checkpoint contents even when no PTY bytes arrive.
	if s.ended.Load() || s.generation == s.checkpointGen {
		return nil, 0, false
	}
	var data []byte
	if s.suspended && len(s.suspendedSnapshot) > 0 {
		data = append([]byte(nil), s.suspendedSnapshot...)
	} else if s.emu != nil {
		snap, _ := s.snapshotLocked()
		if len(snap) > 0 {
			data = s2.Encode(nil, snap)
		}
	}
	if len(data) == 0 {
		return nil, 0, false
	}
	return data, s.generation, true
}

func (s *terminalStream) markCheckpointed(generation uint64, at time.Time) {
	s.mu.Lock()
	if generation > s.checkpointGen {
		s.checkpointGen = generation
	}
	if !at.IsZero() {
		s.checkpointModTime = at
	}
	s.mu.Unlock()
}

func (s *terminalStream) injectNotice(notice string) {
	if notice == "" || s.ended.Load() {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.wakeLocked()
	s.suppressCallbacks = true
	_, _ = fmt.Fprintf(s.emu, "\r\n\x1b[0m\x1b[2m─── %s ───\x1b[0m\r\n", notice)
	s.suppressCallbacks = false
	s.generation++
	s.coverageEpoch++
	s.journal = nil
	s.journalAt = 0
	s.journalMinSeq = s.seq + 1
	s.lastActivityAt = time.Now()
}

// prepareForColdRevive wakes a checkpointed stream for a brand-new OS shell
// after a reboot or host/pty-host stop. It exits alternate screen, clears
// stale DEC input/mouse/scroll modes, resizes to the target viewport, and
// inserts a subtle divider line below preserved history.
func (s *terminalStream) prepareForColdRevive(cols, rows int, savedAt time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ended.Load() {
		return
	}
	hadHistory := len(s.suspendedSnapshot) > 0 || s.generation > 0 || s.seq > 0
	s.wakeLocked()
	s.suppressCallbacks = true
	if s.emu.IsAltScreen() {
		_, _ = s.emu.Write([]byte("\x1b[?1049l"))
	}
	_, _ = s.emu.Write([]byte(snapshotBaselineModeReset + "\x1b[r\x1b[0m\x1b[?25h"))
	s.suppressCallbacks = false

	s.activeDECModes = make(map[int]bool)
	s.autoWrapOff = false
	s.normalScreen = nil
	s.alternate.Store(false)
	s.mouseTracking.Store(false)

	if cols >= 1 && rows >= 1 && (cols != s.cols || rows != s.rows) {
		// The old shell is gone. Every visible row, including its partial
		// prompt and anything below its cursor, is now completed history.
		if (cols < s.cols || rows < s.rows) && cols >= 2 && s.emu.Scrollback() != nil {
			last := s.rows - 1
			for last > 0 && s.usedColumnsLocked(last) == 0 {
				last--
			}
			s.reflowRowsLocked(cols, rows, last, 0)
		} else {
			s.emu.Resize(cols, rows)
		}
		s.cols, s.rows = cols, rows
	}

	if hadHistory && !s.coldRevivePrepared {
		screen := s.captureVisibleScreenLocked()
		lastNonEmpty := -1
		for i := len(screen) - 1; i >= 0; i-- {
			if strings.TrimSpace(stripANSIPlain(screen[i])) != "" {
				lastNonEmpty = i
				break
			}
		}
		s.drainHistoryLocked()
		hasScrollback := s.history.count > 0
		if lastNonEmpty >= 0 || hasScrollback {
			ts := savedAt
			if ts.IsZero() {
				ts = s.checkpointModTime
			}
			label := restoreDivider(s.cols, ts)
			s.suppressCallbacks = true
			if lastNonEmpty >= 0 {
				_, _ = fmt.Fprintf(s.emu, "\x1b[%d;1H\r\n", lastNonEmpty+1)
			} else {
				_, _ = s.emu.WriteString("\x1b[1;1H")
			}
			_, _ = fmt.Fprintf(s.emu, "\x1b[0m\x1b[2m%s\x1b[0m\r\n", label)
			s.suppressCallbacks = false
		}
		s.coldRevivePrepared = true
	}

	s.generation++
	s.coverageEpoch++
	s.journal = nil
	s.journalAt = 0
	s.journalMinSeq = s.seq + 1
	s.lastActivityAt = time.Now()
}

// Keep the divider on a single row, even on a narrow phone.
func restoreDivider(cols int, savedAt time.Time) string {
	label := "Session restored"
	if !savedAt.IsZero() {
		timestamped := label + savedAt.Local().Format(" (2006-01-02 15:04)")
		if len(timestamped) <= cols {
			label = timestamped
		}
	}
	if cols < len(label) {
		label = "Restored"
		if cols < len(label) {
			return strings.Repeat("─", max(0, cols))
		}
	}
	if dashes := min(3, (cols-len(label))/2-1); dashes > 0 {
		line := strings.Repeat("─", dashes)
		return line + " " + label + " " + line
	}
	return label
}

func altScreenEnterIndex(chunk []byte) int {
	best := -1
	for _, seq := range [][]byte{
		[]byte("\x1b[?1049h"),
		[]byte("\x1b[?1047h"),
		[]byte("\x1b[?47h"),
	} {
		if idx := bytes.Index(chunk, seq); idx >= 0 && (best < 0 || idx < best) {
			best = idx
		}
	}
	return best
}

func (s *terminalStream) captureVisibleScreenLocked() []string {
	if s.emu == nil || s.rows < 1 || s.cols < 1 {
		return nil
	}
	screen := make([]string, s.rows)
	for y := 0; y < s.rows; y++ {
		line := uv.NewLine(s.cols)
		for x := 0; x < s.cols; x++ {
			if cell := s.emu.CellAt(x, y); cell != nil {
				line[x] = *cell
			}
		}
		if rendered := renderScreenLine(line); rendered != "" {
			screen[y] = rendered
		}
	}
	return screen
}

// ingest borrows chunk until return. Only journal frames outlive this call.
func (s *terminalStream) ingest(chunk []byte) {
	if len(chunk) == 0 || s.ended.Load() {
		return
	}

	s.mu.Lock()
	if s.ended.Load() {
		s.mu.Unlock()
		return
	}
	s.wakeLocked()
	s.coldRevivePrepared = false
	s.lastActivityAt = time.Now()
	s.pendingAltChanged = false
	s.pendingMouseChange = false
	s.pendingCwd = ""
	s.pendingTitle = ""

	if !s.alternate.Load() {
		if idx := altScreenEnterIndex(chunk); idx >= 0 {
			if idx > 0 {
				s.writeEmulatorLocked(chunk[:idx])
			}
			s.normalScreen = s.captureVisibleScreenLocked()
			s.writeEmulatorLocked(chunk[idx:])
		} else {
			s.writeEmulatorLocked(chunk)
		}
	} else {
		s.writeEmulatorLocked(chunk)
	}
	s.generation++

	altChanged := s.pendingAltChanged
	mouseChanged := s.pendingMouseChange
	nextAlt := s.alternate.Load()
	nextMouse := s.mouseTracking.Load()
	newCwd := s.pendingCwd

	for offset := 0; offset < len(chunk); offset += maxStreamOutputChunkBytes {
		end := min(len(chunk), offset+maxStreamOutputChunkBytes)
		part := append([]byte(nil), chunk[offset:end]...)
		s.seq++
		seq := s.seq
		s.journal = append(s.journal, makeJournalChunk(seq, part))
		s.journalAt += int64(len(part))
		for len(s.journal) > 1 && (s.journalAt > maxStreamJournalBytes || len(s.journal) > maxStreamJournalChunks) {
			s.journalAt -= int64(s.journal[0].originalSize())
			s.journalMinSeq = s.journal[0].seq + 1
			// Reslicing alone keeps the evicted payload live until reallocation.
			s.journal[0] = streamJournalChunk{}
			s.journal = s.journal[1:]
		}
		s.h.broadcastStreamOutputLocked(s.sessionID, part)
	}
	s.mu.Unlock()

	if altChanged || mouseChanged {
		s.h.handleStreamModeChange(s.sessionID, nextAlt, nextMouse)
	}
	if newCwd != "" {
		s.h.handleStreamCwdChange(s.sessionID, newCwd)
	}
	s.observeOutput(chunk)
	s.h.noteSessionOutputByID(s.sessionID, nil, chunk)
}

func (s *terminalStream) plainTextLines(maxLines int) ([]string, bool, bool) {
	if maxLines < 1 {
		maxLines = maxScrollbackLines
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ended.Load() && s.emu == nil && len(s.suspendedSnapshot) == 0 {
		return nil, false, false
	}
	s.wakeLocked()
	return s.plainTextLinesLocked(maxLines)
}

func (s *terminalStream) plainTextLinesLocked(maxLines int) ([]string, bool, bool) {
	inAlt := s.alternate.Load()
	// Compute the visible suffix first. Rendering all 50k rows just to
	// keep the last few holds the same mutex as input and output.
	var screen []string
	if inAlt && len(s.normalScreen) > 0 {
		screen = trimTrailingEmptyPlain(plainStringsFromANSI(s.normalScreen))
	}
	visible := plainStringsFromANSI(s.captureVisibleScreenLocked())
	screen = append(screen, trimTrailingEmptyPlain(visible)...)
	s.drainHistoryLocked()
	history := s.history.count
	truncated := history >= maxScrollbackLines || history+len(screen) > maxLines
	if len(screen) >= maxLines {
		return screen[len(screen)-maxLines:], truncated, inAlt
	}
	count := min(history, maxLines-len(screen))
	if count == 0 {
		return screen, truncated, inAlt
	}
	lines := make([]string, 0, count+len(screen))
	for _, line := range s.history.suffix(count) {
		lines = append(lines, stripANSIPlain(line))
	}
	return append(lines, screen...), truncated, inAlt
}

func (s *terminalStream) currentOscCwd() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.oscCwd
}

func (s *terminalStream) hasBracketedPaste() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.activeDECModes[2004]
}

func stripANSIPlain(raw string) string {
	return strings.TrimRight(ansiEscapePattern.ReplaceAllString(raw, ""), " \t\r")
}

func plainStringsFromANSI(lines []string) []string {
	out := make([]string, len(lines))
	for i, line := range lines {
		out[i] = stripANSIPlain(line)
	}
	return out
}

func trimTrailingEmptyPlain(lines []string) []string {
	end := len(lines)
	for end > 0 && lines[end-1] == "" {
		end--
	}
	return lines[:end]
}

func parseOSC7WorkingDirectory(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	if filepath.IsAbs(raw) {
		return filepath.Clean(raw)
	}
	u, err := url.Parse(raw)
	if err != nil || !strings.EqualFold(u.Scheme, "file") {
		return ""
	}
	p := u.Path
	if p == "" {
		return ""
	}
	if unescaped, err := url.PathUnescape(p); err == nil {
		p = unescaped
	}
	if !filepath.IsAbs(p) {
		return ""
	}
	return filepath.Clean(p)
}

func (h *Host) broadcastStreamOutputLocked(id string, data []byte) {
	h.mu.Lock()
	viewers := make([]*viewer, 0, len(h.viewers[id]))
	for _, v := range h.viewers[id] {
		if v.streamViewer.Load() {
			viewers = append(viewers, v)
		}
	}
	h.mu.Unlock()
	for _, v := range viewers {
		v.outputMu.Lock()
		if !v.streamViewer.Load() {
			v.outputMu.Unlock()
			continue
		}
		v.deliverStreamOutputLocked(h, data)
		v.outputMu.Unlock()
	}
}

func (v *viewer) deliverStreamOutputLocked(h *Host, data []byte) {
	if !v.flowEnabled {
		seq := v.streamSequence + 1
		v.sendStreamOutputLocked(data, seq)
		v.streamSequence = seq
		return
	}
	if v.overflowed {
		v.rescuedQueries = appendRescuedQueries(v.rescuedQueries, data)
		return
	}
	if v.inflightBytes+int64(len(data)) > ackWindowBytes || len(v.queue) >= cap(v.queue)-16 {
		v.overflowed = true
		v.rescuedQueries = appendRescuedQueries(v.rescuedQueries, data)
		return
	}
	if v.backgroundCadence.Load() {
		if len(v.bgPending)+len(data) > maxStreamOutputChunkBytes {
			v.flushBackgroundLocked()
			if v.overflowed {
				v.rescuedQueries = appendRescuedQueries(v.rescuedQueries, data)
				return
			}
		}
		v.bgPending = append(v.bgPending, data...)
		if v.bgTimer == nil {
			v.bgTimer = time.AfterFunc(backgroundCadenceInterval, func() {
				v.outputMu.Lock()
				defer v.outputMu.Unlock()
				v.bgTimer = nil
				if !v.ended.Load() && v.streamViewer.Load() {
					v.flushBackgroundLocked()
				}
			})
		}
		return
	}
	seq := v.streamSequence + 1
	v.inflightBytes += int64(len(data))
	v.sendStreamOutputLocked(data, seq)
	v.streamSequence = seq
}

func (v *viewer) flushBackgroundLocked() {
	if v.bgTimer != nil {
		v.bgTimer.Stop()
		v.bgTimer = nil
	}
	if len(v.bgPending) == 0 {
		return
	}
	pending := v.bgPending
	v.bgPending = nil
	for len(pending) > 0 {
		n := min(len(pending), maxStreamOutputChunkBytes)
		chunk := pending[:n]
		pending = pending[n:]
		if v.overflowed || v.inflightBytes+int64(len(chunk)) > ackWindowBytes || len(v.queue) >= cap(v.queue)-16 {
			v.overflowed = true
			v.rescuedQueries = appendRescuedQueries(v.rescuedQueries, chunk)
			continue
		}
		seq := v.streamSequence + 1
		v.inflightBytes += int64(len(chunk))
		v.sendStreamOutputLocked(chunk, seq)
		v.streamSequence = seq
	}
}

func (v *viewer) handleAck(h *Host, ackBytes int64) {
	if ackBytes <= 0 || v.ended.Load() {
		return
	}
	v.outputMu.Lock()
	v.inflightBytes -= ackBytes
	if v.inflightBytes < 0 {
		v.inflightBytes = 0
	}
	recoverOverflow := v.overflowed && v.inflightBytes <= ackResumeLowWater
	var rescued []byte
	if recoverOverflow {
		v.overflowed = false
		rescued = v.rescuedQueries
		v.rescuedQueries = nil
		if len(rescued) > 0 {
			seq := v.streamSequence + 1
			v.inflightBytes += int64(len(rescued))
			v.sendStreamOutputLocked(rescued, seq)
			v.streamSequence = seq
		}
	}
	stream := v.stream
	v.outputMu.Unlock()

	if recoverOverflow && stream != nil {
		go stream.refreshViewer(h, v)
	}
}

func (s *terminalStream) enqueueResize(cols, rows int) {
	if cols < 1 || rows < 1 || s.ended.Load() {
		return
	}
	s.resizeMu.Lock()
	s.resizeWantCols = cols
	s.resizeWantRows = rows
	s.resizeHasPending = true
	if s.resizeRunning {
		s.resizeMu.Unlock()
		return
	}
	s.resizeRunning = true
	s.resizeMu.Unlock()

	go func() {
		for {
			s.flushPendingResize()
			s.resizeMu.Lock()
			if !s.resizeHasPending || s.ended.Load() {
				s.resizeRunning = false
				s.resizeMu.Unlock()
				return
			}
			s.resizeMu.Unlock()
		}
	}()
}

// Take the target only after acquiring the execution lock. A snapshot can
// drain the same queue without an older worker later reverting its size.
// Call without the Host lock, since rendering may publish Host events.
func (s *terminalStream) flushPendingResize() {
	s.resizeExecMu.Lock()
	defer s.resizeExecMu.Unlock()
	s.resizeMu.Lock()
	if !s.resizeHasPending {
		s.resizeMu.Unlock()
		return
	}
	cols, rows := s.resizeWantCols, s.resizeWantRows
	s.resizeHasPending = false
	s.resizeMu.Unlock()
	s.applyResize(cols, rows)
}

// cvt clips the right edge on resize. Wrap completed shell rows by cell
// width before narrowing, preserving attributes and wide glyphs. Leave
// alternate screens and cursor-addressed content below the cursor to the app.
func (s *terminalStream) wrapCompletedRowsLocked(cols, rows int) bool {
	if cols >= s.cols || cols < 2 || rows < 1 || s.alternate.Load() || s.emu.CursorHidden() {
		return false
	}
	pos := s.emu.CursorPosition()
	if pos.Y <= 0 || pos.X >= cols || s.emu.Scrollback() == nil {
		return false
	}
	for y := pos.Y + 1; y < s.rows; y++ {
		if s.usedColumnsLocked(y) > 0 {
			return false
		}
	}
	if s.usedColumnsLocked(pos.Y) > cols {
		return false
	}
	needsWrap := false
	for y := 0; y < pos.Y; y++ {
		if s.usedColumnsLocked(y) > cols {
			needsWrap = true
			break
		}
	}
	if !needsWrap {
		return false
	}
	s.reflowRowsLocked(cols, rows, pos.Y, pos.X)
	return true
}

func (s *terminalStream) usedColumnsLocked(y int) int {
	for x := s.cols - 1; x >= 0; x-- {
		c := s.emu.CellAt(x, y)
		if c != nil && !c.IsZero() && !c.Equal(&uv.EmptyCell) {
			return x + max(1, c.Width)
		}
	}
	return 0
}

// Move overflow to scrollback before cvt clips the right and bottom edges.
func (s *terminalStream) reflowRowsLocked(cols, rows, lastRow, cursorX int) {
	var wrapped []uv.Line
	for y := 0; y <= lastRow; y++ {
		line := uv.NewLine(cols)
		column := 0
		for x, end := 0, min(s.usedColumnsLocked(y), s.cols); x < end; {
			c := s.emu.CellAt(x, y)
			if c == nil {
				c = &uv.EmptyCell
			}
			width := max(1, c.Width)
			if column+width > cols {
				wrapped = append(wrapped, line)
				line, column = uv.NewLine(cols), 0
			}
			line.Set(column, c)
			column += width
			x += width
		}
		wrapped = append(wrapped, line)
	}
	for len(wrapped) > rows {
		s.emu.Scrollback().Push(wrapped[0])
		wrapped = wrapped[1:]
	}
	s.emu.Resize(cols, rows)
	for y, line := range wrapped {
		for x := 0; x < cols; x += max(1, line[x].Width) {
			s.emu.SetCell(x, y, &line[x])
		}
	}
	_, _ = s.emu.WriteString(fmt.Sprintf("\x1b[%d;%dH", len(wrapped), cursorX+1))
}

func (s *terminalStream) applyResize(cols, rows int) {

	s.mu.Lock()
	if s.ended.Load() || (s.cols == cols && s.rows == rows) {
		s.mu.Unlock()
		return
	}
	s.wakeLocked()
	s.coldRevivePrepared = false
	s.lastActivityAt = time.Now()
	if s.emu != nil && !s.wrapCompletedRowsLocked(cols, rows) {
		// cvt.Emulator.Resize truncates bottom rows when shrinking height instead
		// of scrolling top rows into scrollback. Scroll the viewport up by just
		// enough lines to keep the cursor and latest non-empty row inside the new height.
		if !s.alternate.Load() && rows < s.rows {
			keepY := s.emu.CursorPosition().Y
			for y := s.rows - 1; y >= rows; y-- {
				line := uv.NewLine(s.cols)
				for x := 0; x < s.cols; x++ {
					if cell := s.emu.CellAt(x, y); cell != nil {
						line[x] = *cell
					}
				}
				if normalizeDisplayLine(line.Render()) != "" {
					if y > keepY {
						keepY = y
					}
					break
				}
			}
			if keepY >= rows {
				shift := keepY - rows + 1
				pos := s.emu.CursorPosition()
				newCursorY := max(0, pos.Y-shift)
				scrollSeq := fmt.Sprintf("\x1b[%d;1H%s\x1b[%d;%dH",
					s.rows,
					strings.Repeat("\n", shift),
					newCursorY+1,
					pos.X+1,
				)
				_, _ = s.emu.WriteString(scrollSeq)
			}
		}
		s.emu.Resize(cols, rows)
	}
	s.cols, s.rows = cols, rows
	s.generation++
	s.coverageEpoch++
	s.journal = nil
	s.journalAt = 0
	s.journalMinSeq = s.seq + 1
	s.mu.Unlock()
}

func (s *terminalStream) refreshViewer(h *Host, v *viewer) {
	if v.ended.Load() {
		return
	}
	s.mu.Lock()
	v.outputMu.Lock()
	h.mu.Lock()
	v.streamViewer.Store(false)
	h.mu.Unlock()

	snapshot, truncated := s.snapshotLocked()
	generation := s.generation
	v.streamSequence = s.seq
	v.snapshotCols = s.cols
	v.sendScrollbackBytesLocked(snapshot, generation, truncated, s.alternate.Load(), s.cols, s.rows)
	h.mu.Lock()
	v.streamViewer.Store(true)
	h.mu.Unlock()
	v.outputMu.Unlock()
	s.mu.Unlock()
}

func (s *terminalStream) prepare(
	v *viewer,
	resumeToken string,
	resumeSeq uint64,
	resumeEpoch uint64,
	resumeCols int,
	resumeRows int,
	hasResume bool,
) *streamAttachment {
	s.mu.Lock()
	defer s.mu.Unlock()

	canResume := hasResume &&
		resumeToken == s.token &&
		resumeSeq <= s.seq &&
		(resumeSeq+1 >= s.journalMinSeq) &&
		(resumeEpoch == 0 || resumeEpoch == s.coverageEpoch) &&
		(resumeCols <= 0 || resumeRows <= 0 || (resumeCols == s.cols && resumeRows == s.rows))
	if canResume {
		// Copy only the missing headers: eviction clears entries in place.
		replay := append([]streamJournalChunk(nil), s.journalAfterLocked(resumeSeq)...)
		v.streamSequence = resumeSeq
		return &streamAttachment{
			resumed:       true,
			sequence:      resumeSeq,
			generation:    s.generation,
			coverageEpoch: s.coverageEpoch,
			alternate:     s.alternate.Load(),
			cols:          s.cols,
			rows:          s.rows,
			replay:        replay,
		}
	}

	snapshot, truncated := s.snapshotLocked()
	v.streamSequence = s.seq
	return &streamAttachment{
		resumed:       false,
		sequence:      s.seq,
		generation:    s.generation,
		coverageEpoch: s.coverageEpoch,
		truncated:     truncated,
		alternate:     s.alternate.Load(),
		cols:          s.cols,
		rows:          s.rows,
		snapshot:      snapshot,
	}
}

func (s *terminalStream) journalAfterLocked(seq uint64) []streamJournalChunk {
	first := sort.Search(len(s.journal), func(i int) bool { return s.journal[i].seq > seq })
	return s.journal[first:]
}

func (s *terminalStream) finishAttach(h *Host, v *viewer, attachment *streamAttachment) {
	if attachment == nil || v.ended.Load() {
		return
	}
	if attachment.resumed {
		for _, chunk := range attachment.replay {
			if !chunk.replayTo(v) {
				v.stop()
				return
			}
		}
	} else {
		v.sendStreamScrollback(
			attachment.snapshot,
			attachment.generation,
			attachment.truncated,
			attachment.alternate,
			attachment.cols,
			attachment.rows,
		)
		if len(attachment.snapshot) >= 512<<10 {
			h.streamMu.Lock()
			h.idleReclaimAt = time.Now().Add(2 * time.Second)
			h.streamMu.Unlock()
		}
	}

	// Activate under the stream lock so every chunk after the snapshot either
	// reaches the journal before this catch-up pass or broadcasts after the
	// viewer is marked live.
	s.mu.Lock()
	if v.streamSequence+1 < s.journalMinSeq {
		// The initial replay fell behind eviction. Reconnect from a fresh
		// snapshot instead of silently skipping a range of output.
		s.mu.Unlock()
		v.stop()
		return
	}
	v.snapshotCols = s.cols
	for _, chunk := range s.journalAfterLocked(v.streamSequence) {
		if !chunk.replayTo(v) {
			s.mu.Unlock()
			v.stop()
			return
		}
	}
	h.mu.Lock()
	v.streamViewer.Store(true)
	h.mu.Unlock()
	s.mu.Unlock()
}

func (s *terminalStream) writeModeRehydrationLocked(b *bytes.Buffer) {
	if s.autoWrapOff {
		b.WriteString("\x1b[?7l")
	}
	if len(s.activeDECModes) == 0 {
		return
	}
	codes := make([]int, 0, len(s.activeDECModes))
	for code, on := range s.activeDECModes {
		if on {
			codes = append(codes, code)
		}
	}
	sort.Ints(codes)
	for _, code := range codes {
		fmt.Fprintf(b, "\x1b[?%dh", code)
	}
}

func (s *terminalStream) snapshotLocked() ([]byte, bool) {
	if s.suspended && len(s.suspendedSnapshot) > 0 {
		if raw, err := s2.Decode(nil, s.suspendedSnapshot); err == nil {
			return raw, s.suspendedTruncated
		}
		s.wakeLocked()
	}
	if s.emu == nil {
		s.wakeLocked()
	}
	if s.alternate.Load() {
		return s.alternateSnapshotLocked(), false
	}
	history := s.compactHistoryLocked()
	historyBytes := 0
	for _, line := range history {
		historyBytes += len(line)
	}
	truncated := len(history) >= maxScrollbackLines || historyBytes >= maxScrollbackBytes

	screen := s.captureVisibleScreenLocked()
	cursor := s.emu.CursorPosition()

	var b bytes.Buffer
	b.WriteString(snapshotBaselineModeReset)
	b.WriteString("\x1b[3J\x1b[r\x1b[0m\x1b[H\x1b[2J\x1b[?1049l")
	if len(history) > 0 {
		seed := formatHistoryLinesForScrollback(history, s.rows, s.cols)
		if len(seed) > 0 {
			b.Write(seed)
			b.WriteString("\x1b[0m\x1b[H\x1b[2J")
		}
	}
	for y, line := range screen {
		if line == "" {
			continue
		}
		fmt.Fprintf(&b, "\x1b[%d;1H%s\x1b[0m", y+1, line)
	}
	if cursor.Y >= 0 && cursor.Y < s.rows && cursor.X >= 0 && cursor.X < s.cols {
		fmt.Fprintf(&b, "\x1b[%d;%dH", cursor.Y+1, cursor.X+1)
	}
	if s.emu.CursorHidden() {
		b.WriteString("\x1b[?25l")
	} else {
		b.WriteString("\x1b[?25h")
	}
	s.writeModeRehydrationLocked(&b)
	return b.Bytes(), truncated
}

func (s *terminalStream) alternateSnapshotLocked() []byte {
	var b bytes.Buffer
	b.WriteString(snapshotBaselineModeReset)
	b.WriteString("\x1b[3J\x1b[r\x1b[0m\x1b[H\x1b[2J\x1b[?1049l")
	if history := s.compactHistoryLocked(); len(history) > 0 {
		if seed := formatHistoryLinesForScrollback(history, s.rows, s.cols); len(seed) > 0 {
			b.Write(seed)
			b.WriteString("\x1b[0m\x1b[H\x1b[2J")
		}
	}
	for y, line := range s.normalScreen {
		if line == "" {
			continue
		}
		fmt.Fprintf(&b, "\x1b[%d;1H%s\x1b[0m", y+1, line)
	}
	b.WriteString("\x1b[0m\x1b[?1049h\x1b[H\x1b[2J")
	for y := 0; y < s.rows; y++ {
		line := uv.NewLine(s.cols)
		for x := 0; x < s.cols; x++ {
			if cell := s.emu.CellAt(x, y); cell != nil {
				line[x] = *cell
			}
		}
		if rendered := renderScreenLine(line); rendered != "" {
			fmt.Fprintf(&b, "\x1b[%d;1H%s\x1b[0m", y+1, rendered)
		}
	}
	cursor := s.emu.CursorPosition()
	if cursor.Y >= 0 && cursor.Y < s.rows && cursor.X >= 0 && cursor.X < s.cols {
		fmt.Fprintf(&b, "\x1b[%d;%dH", cursor.Y+1, cursor.X+1)
	}
	if s.emu.CursorHidden() {
		b.WriteString("\x1b[?25l")
	} else {
		b.WriteString("\x1b[?25h")
	}
	s.writeModeRehydrationLocked(&b)
	return b.Bytes()
}

func (s *terminalStream) snapshotDimensions() (int, int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.cols, s.rows
}

// renderScreenLine drops unstyled trailing cells before rendering. The
// snapshot is replayed verbatim into every viewer; padding the line to the
// Host pane width makes a narrower client wrap it into extra rows, which
// breaks the layout even when the visible text is unchanged. Styled cells are
// kept because their background is part of the screen.
func renderScreenLine(line uv.Line) string {
	end := len(line)
	for end > 0 {
		cell := &line[end-1]
		if cell.IsZero() || cell.Equal(&uv.EmptyCell) {
			end--
			continue
		}
		break
	}
	return line[:end].Render()
}

func (v *viewer) sendStreamOutputLocked(data []byte, seq uint64) {
	if v.binaryMode {
		frame := encodeBinaryFrame(binOpOutput, seq, data, true)
		v.sendBinary(frame)
		return
	}
	event := map[string]any{
		"type":     "output",
		"epoch":    v.epoch,
		"sequence": seq,
		"data":     base64.StdEncoding.EncodeToString(data),
	}
	v.send(event)
}

func (v *viewer) sendStreamOutputAt(seq uint64, data []byte) {
	v.outputMu.Lock()
	defer v.outputMu.Unlock()
	if v.flowEnabled {
		v.inflightBytes += int64(len(data))
	}
	v.sendStreamOutputLocked(data, seq)
}

func (v *viewer) sendStreamScrollback(data []byte, generation uint64, truncated bool, alternate bool, snapshotCols, snapshotRows int) {
	v.outputMu.Lock()
	defer v.outputMu.Unlock()
	v.sendScrollbackBytesLocked(data, generation, truncated, alternate, snapshotCols, snapshotRows)
}

func parseUintQuery(raw string) uint64 {
	if raw == "" {
		return 0
	}
	value, err := strconv.ParseUint(raw, 10, 64)
	if err != nil {
		return 0
	}
	return value
}
