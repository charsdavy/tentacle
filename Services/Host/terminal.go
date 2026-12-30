package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"hash/fnv"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/coder/websocket"
)

const (
	layoutDriverDesktop            = "desktop"
	layoutDriverMobile             = "mobile"
	layoutDriverDesktopRestoreHold = "desktop-restore-hold"
	mobileSoftLeaveGrace           = 250 * time.Millisecond
)

type sessionLayoutState struct {
	driver         string
	driverViewerID string
	driverDevice   string
	desktopCols    int
	desktopRows    int
	softLeaveTimer *time.Timer
}

type lease struct {
	AttachmentID string    `json:"attachmentId"`
	Epoch        uint64    `json:"leaseEpoch"`
	ExpiresAt    time.Time `json:"expiresAt"`
}

type viewer struct {
	id, epoch, session string
	desktop            bool
	mobileFit          bool
	hasViewport        bool
	binaryMode         bool
	flowEnabled        bool
	deviceLabel        string
	cols, rows         int
	conn               *websocket.Conn
	cancel             context.CancelFunc
	queue              chan wsOutboundFrame
	queued             atomic.Int64
	once               sync.Once
	outputMu           sync.Mutex
	ended              atomic.Bool
	snapshotCols       int
	stream             *terminalStream
	streamViewer       atomic.Bool
	readySent          atomic.Bool
	streamSequence     uint64
	inflightBytes      int64
	overflowed         bool
	rescuedQueries     []byte
	backgroundCadence  atomic.Bool
	bgPending          []byte
	bgTimer            *time.Timer
}

func (v *viewer) stop() {
	v.ended.Store(true)
	v.outputMu.Lock()
	if v.bgTimer != nil {
		v.bgTimer.Stop()
		v.bgTimer = nil
	}
	v.bgPending = nil
	v.outputMu.Unlock()
	v.once.Do(func() { v.cancel(); _ = v.conn.CloseNow() })
}

func (v *viewer) enqueueFrame(frame wsOutboundFrame) {
	// Allow a full scrollback replay plus live output to queue briefly on a
	// slow mobile link before the viewer is considered unrecoverably behind.
	if v.queued.Add(int64(len(frame.data))) > 24*1024*1024 {
		v.queued.Add(-int64(len(frame.data)))
		if !v.flowEnabled {
			v.stop()
		}
		return
	}
	select {
	case v.queue <- frame:
	default:
		v.queued.Add(-int64(len(frame.data)))
		if !v.flowEnabled {
			v.stop()
		}
	}
}

func (v *viewer) send(value any) {
	b, e := json.Marshal(value)
	if e != nil {
		return
	}
	v.enqueueFrame(wsOutboundFrame{binary: false, data: b})
}

func (v *viewer) sendBinary(data []byte) {
	if len(data) == 0 {
		return
	}
	v.enqueueFrame(wsOutboundFrame{binary: true, data: data})
}

// Live scrollback replay keeps a mobile-friendly budget so a dense capture
// cannot flood a slow link. The complete retained buffer is available through
// /history and /transcript instead.
const (
	maxScrollbackLines = 50_000
	maxScrollbackBytes = 8 * 1024 * 1024
)

func (h *Host) broadcastLocked(id string, value any) {
	for _, v := range h.viewers[id] {
		if !v.readySent.Load() {
			continue
		}
		v.send(value)
	}
}

func (h *Host) writerLocked(id string) *lease {
	l := h.writers[id]
	if l != nil && !time.Now().Before(l.ExpiresAt) {
		delete(h.writers, id)
		h.broadcastLocked(id, map[string]any{"type": "writer", "writer": nil})
		return nil
	}
	return l
}

func (h *Host) hasDesktopViewerLocked(id, excludeID string) bool {
	for vid, attached := range h.viewers[id] {
		if vid != excludeID && attached.desktop {
			return true
		}
	}
	return false
}

func (h *Host) hasMobileFitViewerLocked(id, excludeID string) bool {
	for vid, attached := range h.viewers[id] {
		if vid != excludeID && !attached.desktop && attached.mobileFit {
			return true
		}
	}
	return false
}

// When the driving mobile pane leaves, prefer a still-visible fitted peer.
// A parked pane must never undo a newer desktop reclaim or another device's fit.
func (h *Host) yieldMobileLayoutLocked(id, leaving string) {
	ls := h.layoutLocked(id)
	if ls.driver != layoutDriverMobile || ls.driverViewerID != leaving {
		return
	}
	var next *viewer
	for vid, peer := range h.viewers[id] {
		if vid == leaving || peer.desktop || !peer.mobileFit || !peer.hasViewport || peer.backgroundCadence.Load() {
			continue
		}
		if writer := h.writers[id]; writer != nil && writer.AttachmentID == vid {
			next = peer
			break
		}
		if next == nil || peer.id < next.id {
			next = peer
		}
	}
	if next != nil {
		ls.driverViewerID, ls.driverDevice = next.id, next.deviceLabel
		if s := h.db.Sessions[id]; s != nil && (s.Cols != next.cols || s.Rows != next.rows) {
			if h.resizeSessionWindowLocked(id, next.id, next.cols, next.rows) == nil {
				return
			}
		}
	} else {
		ls.driver, ls.driverViewerID, ls.driverDevice = layoutDriverDesktop, "", ""
		if h.restoreDesktopSizeLocked(id) {
			return
		}
	}
	h.broadcastLayoutLocked(id)
}

func (h *Host) layoutLocked(id string) *sessionLayoutState {
	if h.layouts == nil {
		h.layouts = map[string]*sessionLayoutState{}
	}
	ls := h.layouts[id]
	if ls == nil {
		ls = &sessionLayoutState{driver: layoutDriverDesktop}
		h.layouts[id] = ls
	}
	return ls
}

func (h *Host) layoutFieldsLocked(id string) (driver string, device string) {
	ls := h.layoutLocked(id)
	if ls.driver == "" {
		return layoutDriverDesktop, ""
	}
	return ls.driver, ls.driverDevice
}

func (h *Host) resizeSessionWindowLocked(id, driverID string, cols, rows int) error {
	s := h.db.Sessions[id]
	if s == nil || s.PtyID == 0 {
		return errors.New("session pty unavailable")
	}
	if h.ptyClient == nil {
		return errors.New("pty-host unavailable")
	}
	if err := h.ptyClient.Resize(s.PtyID, cols, rows); err != nil {
		return err
	}
	s.Cols = cols
	s.Rows = rows
	_ = h.saveLocked()

	h.resizeTerminalStream(id, cols, rows)

	driver, driverDevice := h.layoutFieldsLocked(id)
	payload := map[string]any{
		"type":            "resized",
		"cols":            cols,
		"rows":            rows,
		"desktopAttached": h.hasDesktopViewerLocked(id, ""),
		"layoutDriver":    driver,
	}
	if driverDevice != "" {
		payload["driverDevice"] = driverDevice
	}
	h.broadcastLocked(id, payload)
	return nil
}

func (h *Host) restoreDesktopSizeLocked(id string) bool {
	s := h.db.Sessions[id]
	if s == nil {
		return false
	}
	var target *viewer
	writer := h.writerLocked(id)
	for _, attached := range h.viewers[id] {
		if !attached.desktop || !attached.hasViewport {
			continue
		}
		if writer != nil && writer.AttachmentID == attached.id {
			target = attached
			break
		}
		if target == nil || attached.cols > target.cols || (attached.cols == target.cols && attached.rows > target.rows) {
			target = attached
		}
	}
	if target == nil || (s.Cols == target.cols && s.Rows == target.rows) {
		return false
	}
	return h.resizeSessionWindowLocked(id, target.id, target.cols, target.rows) == nil
}

func (h *Host) broadcastLayoutLocked(id string) {
	s := h.db.Sessions[id]
	if s == nil {
		return
	}
	driver, driverDevice := h.layoutFieldsLocked(id)
	payload := map[string]any{
		"type":            "session.layout",
		"cols":            s.Cols,
		"rows":            s.Rows,
		"desktopAttached": h.hasDesktopViewerLocked(id, ""),
		"layoutDriver":    driver,
	}
	if driverDevice != "" {
		payload["driverDevice"] = driverDevice
	}
	h.broadcastLocked(id, payload)
}

var ansiEscapePattern = regexp.MustCompile("\x1b(?:\\[[0-?]*[ -/]*[@-~]|\\][^\\x07\\x1b]*(?:\\x07|\x1b\\\\)|[@-Z\\\\-_])")

func normalizeDisplayLine(line string) string {
	return strings.TrimRight(ansiEscapePattern.ReplaceAllString(line, ""), " \t")
}

type scrollbackSeed struct {
	data       []byte
	historyKey string
}

func scrollbackHistoryKey(lines []string) string {
	digest := fnv.New64a()
	for _, line := range lines {
		_, _ = digest.Write([]byte(line))
		_, _ = digest.Write([]byte{'\n'})
	}
	return fmt.Sprintf("%d:%016x", len(lines), digest.Sum64())
}

func formatHistoryLinesForScrollback(lines []string, viewerRows, viewerCols int) []byte {
	if len(lines) == 0 {
		return nil
	}
	hasContent := false
	for _, line := range lines {
		if strings.TrimSpace(ansiEscapePattern.ReplaceAllString(line, "")) != "" {
			hasContent = true
			break
		}
	}
	if !hasContent {
		return nil
	}
	// Keep the newest complete history lines within maxScrollbackBytes.
	start := len(lines)
	totalBytes := 0
	for i := len(lines) - 1; i >= 0; i-- {
		lineBytes := len(lines[i]) + 2
		if totalBytes+lineBytes > maxScrollbackBytes {
			break
		}
		totalBytes += lineBytes
		start = i
	}
	kept := lines[start:]
	if len(kept) == 0 {
		return nil
	}
	var b bytes.Buffer
	b.Grow(totalBytes + 16)
	for _, line := range kept {
		b.WriteString(line)
		b.WriteString("\r\n")
	}
	rows := viewerRows
	if rows < 1 {
		rows = 24
	}
	// Count visual rows, not logical lines. A long line wraps into several rows
	// on a phone-width terminal; scrolling by the logical line count would leave
	// part of the history on screen for the following 2J to erase.
	pushUp := scrollbackVisualRows(kept, viewerCols)
	if pushUp >= rows {
		pushUp = rows - 1
	}
	if pushUp > 0 {
		fmt.Fprintf(&b, "\x1b[%dS", pushUp)
	}
	return b.Bytes()
}

// scrollbackVisualRows estimates how many terminal rows the lines occupy after
// wrapping at cols. It strips ANSI styling because only printable cells move
// the cursor.
func scrollbackVisualRows(lines []string, cols int) int {
	if cols < 1 {
		cols = 80
	}
	total := 0
	for _, line := range lines {
		plain := ansiEscapePattern.ReplaceAllString(line, "")
		cells := 0
		for _, r := range plain {
			switch r {
			case '\t':
				cells += 8 - (cells % 8)
			case '\r', '\n':
			default:
				cells += terminalCellWidth(r)
			}
		}
		rows := (cells + cols - 1) / cols
		if rows < 1 {
			rows = 1
		}
		total += rows
	}
	return total
}

func terminalCellWidth(r rune) int {
	if r < 0x20 || (r >= 0x7f && r < 0xa0) {
		return 0
	}
	if unicode.Is(unicode.Mn, r) || unicode.Is(unicode.Me, r) || r == 0x200d || (r >= 0xfe00 && r <= 0xfe0f) {
		return 0
	}
	if r >= 0x1100 && (r <= 0x115f ||
		r == 0x2329 || r == 0x232a ||
		(r >= 0x2e80 && r <= 0xa4cf && r != 0x303f) ||
		(r >= 0xac00 && r <= 0xd7a3) ||
		(r >= 0xf900 && r <= 0xfaff) ||
		(r >= 0xfe10 && r <= 0xfe19) ||
		(r >= 0xfe30 && r <= 0xfe6f) ||
		(r >= 0xff00 && r <= 0xff60) ||
		(r >= 0xffe0 && r <= 0xffe6) ||
		(r >= 0x1f300 && r <= 0x1faff) ||
		(r >= 0x20000 && r <= 0x3fffd)) {
		return 2
	}
	return 1
}

func (h *Host) sendScrollbackSnapshot(v *viewer) {
	if v.stream == nil {
		return
	}
	v.stream.refreshViewer(h, v)
}

func (v *viewer) sendScrollbackBytesLocked(data []byte, generation uint64, truncated bool, alternate bool, snapshotCols, snapshotRows int) {
	const chunkBytes = 48 * 1024
	for len(data) > 0 {
		n := min(len(data), chunkBytes)
		chunk := data[:n]
		data = data[n:]
		if v.binaryMode {
			meta := binarySnapshotMeta{
				More:         len(data) != 0,
				Generation:   generation,
				Truncated:    truncated,
				Alternate:    alternate,
				SnapshotCols: snapshotCols,
				SnapshotRows: snapshotRows,
			}
			if frame, err := encodeBinarySnapshotChunkFrame(meta, chunk); err == nil {
				v.sendBinary(frame)
			}
			continue
		}
		event := map[string]any{
			"type":       "scrollback",
			"data":       base64.StdEncoding.EncodeToString(chunk),
			"more":       len(data) != 0,
			"generation": generation,
			"truncated":  truncated,
		}
		if alternate {
			event["alternate"] = true
		}
		if snapshotCols > 0 && snapshotRows > 0 {
			event["snapshotCols"] = snapshotCols
			event["snapshotRows"] = snapshotRows
		}
		v.send(event)
	}
}

func (h *Host) terminal(w http.ResponseWriter, r *http.Request, id string) {
	h.mu.Lock()
	s, ok := h.db.Sessions[id]
	if !ok {
		h.mu.Unlock()
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
		return
	}
	if s.State == "lost" {
		h.mu.Unlock()
		fail(w, 410, "SESSION_LOST", "Session is no longer running")
		return
	}
	if len(h.viewers[id]) >= 16 {
		h.mu.Unlock()
		fail(w, 429, "RESOURCE_EXHAUSTED", "Attachment limit")
		return
	}
	isDormant := s.State == "dormant"
	cols, rows := s.Cols, s.Rows
	h.mu.Unlock()

	q := r.URL.Query()
	device := strings.ToLower(strings.TrimSpace(q.Get("device")))
	isDesktop := device == "macos" || device == "desktop"
	mobileFit := !isDesktop && strings.TrimSpace(q.Get("fit")) == "1"
	binaryMode := strings.TrimSpace(q.Get("binary")) == "1"
	flowEnabled := strings.TrimSpace(q.Get("flow")) == "1"
	intent := strings.ToLower(strings.TrimSpace(q.Get("intent")))
	deviceLabel := strings.TrimSpace(q.Get("deviceName"))
	if deviceLabel == "" {
		if isDesktop {
			deviceLabel = "Mac"
		} else if device == "ipad" {
			deviceLabel = "iPad"
		} else {
			deviceLabel = "iPhone"
		}
	}
	resumeToken := strings.TrimSpace(q.Get("resume"))
	resumeSequence := parseUintQuery(q.Get("sequence"))
	resumeEpoch := parseUintQuery(q.Get("resumeEpoch"))
	resumeCols, _ := strconv.Atoi(strings.TrimSpace(q.Get("resumeCols")))
	resumeRows, _ := strconv.Atoi(strings.TrimSpace(q.Get("resumeRows")))
	hasResume := resumeToken != "" && resumeSequence > 0

	viewCols, viewRows := cols, rows
	hasViewport := false
	if qc, e1 := strconv.Atoi(q.Get("cols")); e1 == nil {
		if qr, e2 := strconv.Atoi(q.Get("rows")); e2 == nil && validSize(qc, qr) {
			viewCols, viewRows = qc, qr
			hasViewport = true
		}
	}

	// A fitted mobile client needs its own grid before the login shell prints
	// a prompt. A passive phone keeps the saved desktop dimensions.
	if isDormant {
		if err := h.reviveDormantSession(id, viewCols, viewRows, hasViewport && (isDesktop || mobileFit)); err != nil {
			if errors.Is(err, errSessionNotFound) {
				fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
			} else {
				fail(w, 503, "HOST_OFFLINE", "Could not restore terminal session")
			}
			return
		}
		h.mu.Lock()
		if revived := h.db.Sessions[id]; revived != nil {
			cols, rows = revived.Cols, revived.Rows
		}
		h.mu.Unlock()
	}

	h.mu.Lock()
	lsCheck := h.layoutLocked(id)
	allowMobileResizeOnAttach := mobileFit && hasViewport &&
		!(lsCheck.driver == layoutDriverDesktopRestoreHold && intent == "reconnect")
	h.mu.Unlock()

	stream := h.ensureTerminalStream(id, cols, rows)
	if stream == nil {
		fail(w, 503, "HOST_OFFLINE", "Terminal stream unavailable")
		return
	}
	conn, e := websocket.Accept(w, r, &websocket.AcceptOptions{CompressionMode: websocket.CompressionDisabled})
	if e != nil {
		return
	}
	conn.SetReadLimit(256 * 1024)
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()

	go func() {
		ticker := time.NewTicker(time.Second)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				ok := h.authenticated(r)
				if !ok {
					cancel()
					conn.CloseNow()
					return
				}
			}
		}
	}()

	v := &viewer{
		id:          newID(),
		epoch:       stream.token,
		session:     id,
		desktop:     isDesktop,
		mobileFit:   mobileFit,
		hasViewport: hasViewport,
		binaryMode:  binaryMode,
		flowEnabled: flowEnabled,
		deviceLabel: deviceLabel,
		cols:        viewCols,
		rows:        viewRows,
		conn:        conn,
		cancel:      cancel,
		queue:       make(chan wsOutboundFrame, 512),
		stream:      stream,
	}

	authed := h.authenticated(r)
	if !authed {
		v.stop()
		return
	}

	// Replay the first Mac attachment at its actual pane size. Never let an
	// additional viewer or a parked desktop displace an active device.
	if isDesktop && hasViewport {
		h.mu.Lock()
		current := h.db.Sessions[id]
		if current != nil && current.State == "running" && len(h.viewers[id]) == 0 &&
			h.layoutLocked(id).driver == layoutDriverDesktop && h.writerLocked(id) == nil &&
			(current.Cols != viewCols || current.Rows != viewRows) {
			_ = h.resizeSessionWindowLocked(id, v.id, viewCols, viewRows)
		}
		h.mu.Unlock()
	}
	if allowMobileResizeOnAttach {
		stream.enqueueResize(viewCols, viewRows)
	}
	if allowMobileResizeOnAttach || isDesktop {
		stream.flushPendingResize()
	}
	attachment := stream.prepare(v, resumeToken, resumeSequence, resumeEpoch, resumeCols, resumeRows, hasResume)

	h.mu.Lock()
	currentSession, ok := h.db.Sessions[id]
	if !ok || len(h.viewers[id]) >= 16 {
		h.mu.Unlock()
		v.stop()
		return
	}
	if h.viewers[id] == nil {
		h.viewers[id] = map[string]*viewer{}
	}
	h.viewers[id][v.id] = v
	ls := h.layoutLocked(id)
	if isDesktop && hasViewport {
		ls.desktopCols = viewCols
		ls.desktopRows = viewRows
	}
	if mobileFit {
		if ls.softLeaveTimer != nil {
			ls.softLeaveTimer.Stop()
			ls.softLeaveTimer = nil
		}
		if !(ls.driver == layoutDriverDesktopRestoreHold && intent == "reconnect") {
			if ls.driver != layoutDriverMobile && h.hasDesktopViewerLocked(id, v.id) {
				ls.desktopCols = currentSession.Cols
				ls.desktopRows = currentSession.Rows
			}
			ls.driver = layoutDriverMobile
			ls.driverViewerID = v.id
			ls.driverDevice = v.deviceLabel
			if hasViewport && (currentSession.Cols != viewCols || currentSession.Rows != viewRows) {
				_ = h.resizeSessionWindowLocked(id, v.id, viewCols, viewRows)
			} else {
				h.broadcastLayoutLocked(id)
			}
		}
	}
	cols, rows = currentSession.Cols, currentSession.Rows
	desktopAttached := h.hasDesktopViewerLocked(id, "")
	driver, driverDevice := h.layoutFieldsLocked(id)
	ready := map[string]any{
		"type":            "ready",
		"sessionId":       id,
		"attachmentId":    v.id,
		"epoch":           v.epoch,
		"state":           currentSession.State,
		"cols":            cols,
		"rows":            rows,
		"cwd":             currentSession.Cwd,
		"gitBranch":       currentSession.GitBranch,
		"agent":           currentSession.Agent,
		"tokenUsage":      currentSession.TokenUsage,
		"desktopAttached": desktopAttached,
		"layoutDriver":    driver,
		"alternate":       stream.alternate.Load(),
		"mouseTracking":   stream.mouseTracking.Load(),
		"writer":          h.writerLocked(id),
	}
	if currentSession.resumeNonce != "" {
		ready["resumeAgent"] = currentSession.ResumeAgent
		ready["resumeNonce"] = currentSession.resumeNonce
	}
	if driverDevice != "" {
		ready["driverDevice"] = driverDevice
	}
	if attachment != nil {
		ready["sequence"] = attachment.sequence
		ready["streamToken"] = stream.token
		ready["resumed"] = attachment.resumed
		ready["generation"] = attachment.generation
		ready["coverageEpoch"] = attachment.coverageEpoch
		if binaryMode {
			ready["binary"] = true
		}
		if flowEnabled {
			ready["flow"] = true
		}
	}
	v.readySent.Store(true)
	v.send(ready)
	if currentSession.State == "exited" {
		v.send(map[string]any{"type": "exit", "exitCode": currentSession.ExitCode})
	}
	if isDesktop {
		h.broadcastLayoutLocked(id)
	}
	h.mu.Unlock()

	defer func() {
		v.stop()
		h.mu.Lock()
		wasMobileFit := v.mobileFit
		delete(h.viewers[id], v.id)
		if len(h.viewers[id]) == 0 {
			delete(h.viewers, id)
		}
		if l := h.writers[id]; l != nil && l.AttachmentID == v.id {
			delete(h.writers, id)
			h.broadcastLocked(id, map[string]any{"type": "writer", "writer": nil})
		}
		if isDesktop {
			h.broadcastLayoutLocked(id)
		} else if wasMobileFit && h.hasMobileFitViewerLocked(id, "") {
			h.yieldMobileLayoutLocked(id, v.id)
		} else if wasMobileFit {
			ls := h.layoutLocked(id)
			if ls.softLeaveTimer != nil {
				ls.softLeaveTimer.Stop()
			}
			var timer *time.Timer
			timer = time.AfterFunc(mobileSoftLeaveGrace, func() {
				h.mu.Lock()
				defer h.mu.Unlock()
				if h.closed.Load() {
					return
				}
				cur := h.layoutLocked(id)
				if cur.softLeaveTimer == timer {
					cur.softLeaveTimer = nil
				}
				if h.hasMobileFitViewerLocked(id, "") {
					return
				}
				cur.driver = layoutDriverDesktop
				cur.driverViewerID = ""
				cur.driverDevice = ""
				if !h.restoreDesktopSizeLocked(id) {
					h.broadcastLayoutLocked(id)
				}
			})
			ls.softLeaveTimer = timer
		}
		h.mu.Unlock()
		h.outputMu.Lock()
		if h.previewOwner[id] == v {
			delete(h.previewOwner, id)
		}
		h.outputMu.Unlock()
	}()

	go func() {
		defer v.stop()
		for {
			select {
			case <-ctx.Done():
				return
			case frame := <-v.queue:
				v.queued.Add(-int64(len(frame.data)))
				wc, stop := context.WithTimeout(ctx, 20*time.Second)
				msgType := websocket.MessageText
				if frame.binary {
					msgType = websocket.MessageBinary
				}
				err := conn.Write(wc, msgType, frame.data)
				stop()
				if err != nil {
					return
				}
			}
		}
	}()

	// Server-side WebSocket keepalive reaps half-open mobile/cellular drops promptly
	// while tolerating host sleep clock jumps (stalledTick) and single missed pings.
	go func() {
		const interval = 25 * time.Second
		ticker := time.NewTicker(interval)
		defer ticker.Stop()
		lastTick := time.Now()
		missed := 0
		for {
			select {
			case <-ctx.Done():
				return
			case now := <-ticker.C:
				elapsed := now.Sub(lastTick)
				lastTick = now
				stalledTick := elapsed > (interval*3)/2
				pingCtx, stop := context.WithTimeout(ctx, 15*time.Second)
				err := conn.Ping(pingCtx)
				stop()
				if err == nil {
					missed = 0
					continue
				}
				if stalledTick {
					continue
				}
				missed++
				if missed >= 2 {
					v.stop()
					return
				}
			}
		}
	}()

	go func() {
		stream.finishAttach(h, v, attachment)
	}()

	for {
		kind, b, err := conn.Read(ctx)
		if err != nil {
			return
		}
		if kind == websocket.MessageBinary {
			if !v.binaryMode {
				v.send(map[string]any{"type": "error", "code": "INVALID_REQUEST", "message": "Unexpected binary frame", "retryable": false})
				continue
			}
			h.handleBinaryFrame(v, b)
			continue
		}
		if kind != websocket.MessageText {
			v.send(map[string]any{"type": "error", "code": "INVALID_REQUEST", "message": "Expected JSON text", "retryable": false})
			continue
		}
		var m clientMessage
		if json.Unmarshal(b, &m) != nil {
			v.send(map[string]any{"type": "error", "code": "INVALID_REQUEST", "message": "Invalid JSON", "retryable": false})
			continue
		}
		h.handleMessage(v, m)
	}
}

func (h *Host) handleBinaryFrame(v *viewer, raw []byte) {
	opcode, _, payload, err := decodeBinaryFrame(raw)
	if err != nil {
		v.send(map[string]any{"type": "error", "code": "INVALID_REQUEST", "message": "Invalid binary frame", "retryable": false})
		return
	}
	switch opcode {
	case binOpInput:
		if len(payload) < 8 {
			v.send(map[string]any{"type": "error", "code": "INVALID_REQUEST", "message": "Invalid binary input", "retryable": false})
			return
		}
		leaseEpoch := binary.BigEndian.Uint64(payload[0:8])
		data := payload[8:]
		h.handleInputBytes(v, leaseEpoch, data)
	case binOpProtocolReply:
		h.handleProtocolReplyBytes(v, payload)
	case binOpAck:
		if len(payload) < 4 {
			return
		}
		ackBytes := int64(binary.BigEndian.Uint32(payload[0:4]))
		v.handleAck(h, ackBytes)
	default:
		v.send(map[string]any{"type": "error", "code": "INVALID_REQUEST", "message": "Unknown binary opcode", "retryable": false})
	}
}

type clientMessage struct {
	Type       string `json:"type"`
	Takeover   bool   `json:"takeover"`
	Force      bool   `json:"force"`
	LeaseEpoch uint64 `json:"leaseEpoch"`
	Data       string `json:"data"`
	Cols       int    `json:"cols"`
	Rows       int    `json:"rows"`
	Nonce      string `json:"nonce"`
	Intent     string `json:"intent"`
	Mode       string `json:"mode"`
	Bytes      int64  `json:"bytes"`
}

func (h *Host) handleProtocolReplyBytes(v *viewer, data []byte) {
	reject := func(code, msg string) {
		v.send(map[string]any{"type": "error", "code": code, "message": msg, "retryable": false})
	}
	if !validTerminalReply(data) {
		reject("INVALID_REQUEST", "Invalid terminal reply")
		return
	}
	h.mu.Lock()
	s := h.db.Sessions[v.session]
	var ptyID uint32
	if s != nil {
		ptyID = s.PtyID
	}
	h.mu.Unlock()
	if ptyID == 0 || h.ptyClient == nil {
		reject("HOST_OFFLINE", "Attachment unavailable")
		return
	}
	if err := h.ptyClient.Write(ptyID, data); err != nil {
		reject("HOST_OFFLINE", "Terminal reply failed")
		return
	}
	v.send(map[string]any{"type": "terminal.replied"})
}

func (h *Host) handleInputBytes(v *viewer, leaseEpoch uint64, data []byte) {
	h.writeTerminalInput(v, leaseEpoch, data, "", false)
}

func (h *Host) writeTerminalInput(v *viewer, leaseEpoch uint64, data []byte, nonce string, dismiss bool) {
	reject := func(code, msg string) {
		v.send(map[string]any{"type": "error", "code": code, "message": msg, "retryable": false})
	}
	h.mu.Lock()
	l := h.writerLocked(v.session)
	if l == nil || l.AttachmentID != v.id || l.Epoch != leaseEpoch {
		h.mu.Unlock()
		reject("WRITER_CONFLICT", "Writer lease is not current")
		return
	}
	if len(data) > 64*1024 {
		h.mu.Unlock()
		reject("INVALID_REQUEST", "Invalid input bytes")
		return
	}
	s := h.db.Sessions[v.session]
	if nonce != "" {
		if s == nil || s.resumeNonce != nonce || s.State != "running" || s.resumeCommand() == "" {
			h.mu.Unlock()
			v.send(map[string]any{"type": "agent.cleared"})
			return
		}
		if !dismiss {
			data = []byte(s.resumeCommand() + "\r")
		}
	}
	if nonce != "" && !dismiss {
		// Consume this offer, but retain the conversation for a second cold restart.
		s.resumeNonce = ""
		h.broadcastLocked(s.ID, map[string]any{"type": "agent.cleared"})
	} else if s != nil && (len(data) > 0 || dismiss) {
		h.clearResumeLocked(s)
	}
	if len(data) == 0 {
		h.mu.Unlock()
		return
	}
	var ptyID uint32
	if s != nil {
		ptyID = s.PtyID
	}
	inputLock := h.sessionInputLockLocked(v.session)
	if ptyID == 0 || h.ptyClient == nil {
		h.mu.Unlock()
		reject("HOST_OFFLINE", "Terminal input failed")
		return
	}
	// Serialize the accepted resume with subsequent input from another writer.
	inputLock.Lock()
	h.mu.Unlock()
	err := h.ptyClient.Write(ptyID, data)
	inputLock.Unlock()
	if err != nil {
		reject("HOST_OFFLINE", "Terminal input failed")
	} else {
		h.noteHumanInput(v.session)
		if bytes.IndexAny(data, "\r\n") >= 0 {
			h.updateProgram(v.session, "", ProgramActivity{State: "submit"})
			h.notifyMetadataCheck()
		}
	}
}

func (h *Host) handleMessage(v *viewer, m clientMessage) {
	if m.Type == "terminal.reply" {
		data, e := base64.StdEncoding.DecodeString(m.Data)
		if e != nil {
			v.send(map[string]any{"type": "error", "code": "INVALID_REQUEST", "message": "Invalid terminal reply", "retryable": false})
			return
		}
		h.handleProtocolReplyBytes(v, data)
		return
	}
	if m.Type == "ack" {
		v.handleAck(h, m.Bytes)
		return
	}
	if m.Type == "cadence" {
		bg := strings.EqualFold(strings.TrimSpace(m.Mode), "background")
		prev := v.backgroundCadence.Swap(bg)
		if prev && !bg {
			v.outputMu.Lock()
			v.flushBackgroundLocked()
			v.outputMu.Unlock()
		}
		return
	}
	if m.Type == "agent.resume" || m.Type == "agent.dismiss" {
		if m.Nonce != "" {
			h.writeTerminalInput(v, m.LeaseEpoch, nil, m.Nonce, m.Type == "agent.dismiss")
		}
		return
	}
	if m.Type == "input" {
		data, e := base64.StdEncoding.DecodeString(m.Data)
		if e != nil {
			v.send(map[string]any{"type": "error", "code": "INVALID_REQUEST", "message": "Invalid input bytes", "retryable": false})
			return
		}
		h.handleInputBytes(v, m.LeaseEpoch, data)
		return
	}
	h.mu.Lock()
	locked := true
	defer func() {
		if locked {
			h.mu.Unlock()
		}
	}()
	reject := func(code, msg string) {
		v.send(map[string]any{"type": "error", "code": code, "message": msg, "retryable": false})
	}
	l := h.writerLocked(v.session)
	switch m.Type {
	case "desktop.baseline":
		if !validSize(m.Cols, m.Rows) {
			reject("INVALID_REQUEST", "Invalid terminal dimensions")
			return
		}
		if v.desktop {
			v.cols = m.Cols
			v.rows = m.Rows
			v.hasViewport = true
			ls := h.layoutLocked(v.session)
			ls.desktopCols = m.Cols
			ls.desktopRows = m.Rows
		}
	case "ping":
		if len(m.Nonce) > 1024 {
			reject("INVALID_REQUEST", "Nonce too long")
			return
		}
		v.send(map[string]any{"type": "pong", "nonce": m.Nonce})
	case "viewport":
		if !validSize(m.Cols, m.Rows) {
			reject("INVALID_REQUEST", "Invalid terminal dimensions")
			return
		}
		v.cols = m.Cols
		v.rows = m.Rows
		v.hasViewport = true
		if !v.desktop {
			v.mobileFit = m.Force
		}
		ls := h.layoutLocked(v.session)
		if v.desktop {
			ls.desktopCols = m.Cols
			ls.desktopRows = m.Rows
			if m.Force {
				if h.hasMobileFitViewerLocked(v.session, v.id) {
					ls.driver = layoutDriverDesktopRestoreHold
				} else {
					ls.driver = layoutDriverDesktop
				}
				ls.driverViewerID = v.id
				ls.driverDevice = ""
				if s := h.db.Sessions[v.session]; s != nil && (s.Cols != m.Cols || s.Rows != m.Rows) {
					_ = h.resizeSessionWindowLocked(v.session, v.id, m.Cols, m.Rows)
				} else {
					h.broadcastLayoutLocked(v.session)
				}
				return
			}
			// While mobile is driving the shared grid, passive desktop viewport updates
			// only update the desktop baseline so the parked Mac pane never ping-pongs.
			if ls.driver == layoutDriverMobile && h.hasMobileFitViewerLocked(v.session, v.id) {
				return
			}
			if s := h.db.Sessions[v.session]; s != nil && (s.Cols != m.Cols || s.Rows != m.Rows) {
				if l == nil || l.AttachmentID == v.id || (!h.hasMobileFitViewerLocked(v.session, v.id) && s.Cols < m.Cols) {
					ls.driver = layoutDriverDesktop
					ls.driverViewerID = v.id
					ls.driverDevice = ""
					_ = h.resizeSessionWindowLocked(v.session, v.id, m.Cols, m.Rows)
				}
			}
		} else {
			if m.Force {
				if strings.EqualFold(m.Intent, "reconnect") && ls.driver == layoutDriverDesktopRestoreHold {
					h.broadcastLayoutLocked(v.session)
					return
				}
				ls.driver = layoutDriverMobile
				ls.driverViewerID = v.id
				ls.driverDevice = v.deviceLabel
				if s := h.db.Sessions[v.session]; s != nil && (s.Cols != m.Cols || s.Rows != m.Rows) {
					_ = h.resizeSessionWindowLocked(v.session, v.id, m.Cols, m.Rows)
				} else {
					h.broadcastLayoutLocked(v.session)
				}
			} else if ls.driver == layoutDriverMobile {
				h.yieldMobileLayoutLocked(v.session, v.id)
			} else if h.hasDesktopViewerLocked(v.session, v.id) && !h.hasMobileFitViewerLocked(v.session, v.id) {
				ls.driver = layoutDriverDesktop
				ls.driverViewerID = ""
				ls.driverDevice = ""
				if !h.restoreDesktopSizeLocked(v.session) {
					h.broadcastLayoutLocked(v.session)
				}
			}
		}
	case "scrollback.sync":
		locked = false
		h.mu.Unlock()
		h.sendScrollbackSnapshot(v)
	case "writer.acquire":
		if l != nil && l.AttachmentID != v.id && !m.Takeover {
			reject("WRITER_CONFLICT", "Another attachment controls input")
			return
		}
		h.leaseEpoch++
		h.writers[v.session] = &lease{v.id, h.leaseEpoch, time.Now().UTC().Add(30 * time.Second)}
		h.broadcastLocked(v.session, map[string]any{"type": "writer", "writer": h.writers[v.session]})
	case "writer.renew", "writer.release", "resize":
		if l == nil || l.AttachmentID != v.id || l.Epoch != m.LeaseEpoch {
			reject("WRITER_CONFLICT", "Writer lease is not current")
			return
		}
		switch m.Type {
		case "writer.renew":
			l.ExpiresAt = time.Now().UTC().Add(30 * time.Second)
			h.broadcastLocked(v.session, map[string]any{"type": "writer", "writer": l})
		case "writer.release":
			delete(h.writers, v.session)
			h.broadcastLocked(v.session, map[string]any{"type": "writer", "writer": nil})
		case "resize":
			if !validSize(m.Cols, m.Rows) {
				reject("INVALID_REQUEST", "Invalid terminal dimensions")
				return
			}
			v.cols = m.Cols
			v.rows = m.Rows
			v.hasViewport = true
			if !v.desktop {
				v.mobileFit = m.Force
			}
			ls := h.layoutLocked(v.session)
			if v.desktop {
				ls.desktopCols = m.Cols
				ls.desktopRows = m.Rows
				if !m.Force && ls.driver == layoutDriverMobile && h.hasMobileFitViewerLocked(v.session, v.id) {
					return
				}
				if m.Force && h.hasMobileFitViewerLocked(v.session, v.id) {
					ls.driver = layoutDriverDesktopRestoreHold
				} else {
					ls.driver = layoutDriverDesktop
				}
				ls.driverViewerID = v.id
				ls.driverDevice = ""
			} else {
				if !m.Force && ls.driver == layoutDriverMobile && h.hasMobileFitViewerLocked(v.session, v.id) {
					h.yieldMobileLayoutLocked(v.session, v.id)
					return
				}
				// Preserve desktop window size when a mobile client explicitly opts out of mobile fit
				// while a Mac is simultaneously displaying the session.
				if !m.Force && h.hasDesktopViewerLocked(v.session, v.id) {
					ls.driver = layoutDriverDesktop
					ls.driverViewerID = ""
					ls.driverDevice = ""
					if !h.hasMobileFitViewerLocked(v.session, v.id) && h.restoreDesktopSizeLocked(v.session) {
						return
					}
					if s := h.db.Sessions[v.session]; s != nil {
						v.send(map[string]any{
							"type":            "resized",
							"cols":            s.Cols,
							"rows":            s.Rows,
							"desktopAttached": true,
							"layoutDriver":    layoutDriverDesktop,
						})
					}
					return
				}
				if m.Force {
					if strings.EqualFold(m.Intent, "reconnect") && ls.driver == layoutDriverDesktopRestoreHold {
						h.broadcastLayoutLocked(v.session)
						return
					}
					ls.driver = layoutDriverMobile
					ls.driverViewerID = v.id
					ls.driverDevice = v.deviceLabel
				}
			}
			if s := h.db.Sessions[v.session]; s != nil && s.Cols == m.Cols && s.Rows == m.Rows {
				driver, driverDevice := h.layoutFieldsLocked(v.session)
				payload := map[string]any{
					"type":            "resized",
					"cols":            s.Cols,
					"rows":            s.Rows,
					"desktopAttached": h.hasDesktopViewerLocked(v.session, ""),
					"layoutDriver":    driver,
				}
				if driverDevice != "" {
					payload["driverDevice"] = driverDevice
				}
				v.send(payload)
				return
			}
			if e := h.resizeSessionWindowLocked(v.session, v.id, m.Cols, m.Rows); e != nil {
				reject("HOST_OFFLINE", "Terminal resize failed")
				return
			}
		}
	default:
		reject("INVALID_REQUEST", "Unknown message type")
	}
}

func (h *Host) disconnectAllViewers() {
	h.mu.Lock()
	var viewers []*viewer
	for _, views := range h.viewers {
		for _, v := range views {
			viewers = append(viewers, v)
		}
	}
	h.mu.Unlock()
	for _, v := range viewers {
		v.stop()
	}
}

func (h *Host) Shutdown() {
	h.stopRelayIPC()
	h.closeAllScreenSharingTunnels()

	// Freeze live PTY output in tentacle-pty-host BEFORE exporting checkpoints so
	// no bytes are lost between checkpoint capture and process exit.
	if h.ptyClient != nil {
		_ = h.ptyClient.PrepareHandover()
	}

	h.mu.Lock()
	h.closed.Store(true)
	for id, ls := range h.layouts {
		if ls != nil && ls.softLeaveTimer != nil {
			ls.softLeaveTimer.Stop()
			ls.softLeaveTimer = nil
		}
		delete(h.layouts, id)
	}
	var viewers []*viewer
	for _, views := range h.viewers {
		for _, v := range views {
			viewers = append(viewers, v)
		}
	}
	h.streamMu.Lock()
	streams := make([]*terminalStream, 0, len(h.streams))
	for id, stream := range h.streams {
		streams = append(streams, stream)
		delete(h.streams, id)
	}
	h.streamMu.Unlock()
	h.mu.Unlock()

	for _, v := range viewers {
		v.stop()
	}

	// Persist compressed VT checkpoints for surviving sessions so the next
	// tentacle-host instance resumes seamlessly without losing history.
	if len(streams) > 0 && h.dir != "" {
		cpDir := filepath.Join(h.dir, "checkpoints")
		if os.MkdirAll(cpDir, 0o700) == nil {
			for _, stream := range streams {
				if data := stream.exportCheckpoint(); len(data) > 0 {
					_ = writeFileAtomic(filepath.Join(cpDir, stream.sessionID+".s2"), data, 0o600)
				}
			}
		}
	}

	for _, stream := range streams {
		stream.stop()
		stream.wait()
	}
	if h.ptyClient != nil {
		h.ptyClient.Close()
	}
}

func containsPrimaryFullScreenClear(batch []byte) bool {
	return bytes.Contains(batch, []byte("\x1b[2J")) ||
		bytes.Contains(batch, []byte("\x1b[H\x1b[J")) ||
		bytes.Contains(batch, []byte("\x1b[1;1H\x1b[J"))
}

// Restrict terminal.reply payloads to valid terminal capability/theme responses
// (DA1/DA2/CPR/DECRPM/OSC 4/10/11/12) so arbitrary text cannot be injected.
var terminalReplyPattern = regexp.MustCompile(`^(?:\x1b\[[?>=]?[0-9;:]*(?:[cnRtu]|\$?y)|\x1b\](?:4;[0-9]{1,3}|1[012]);rgb:[0-9a-fA-F]{1,4}/[0-9a-fA-F]{1,4}/[0-9a-fA-F]{1,4}(?:\x07|\x1b\\))+$`)

func validTerminalReply(data []byte) bool {
	return len(data) > 0 && len(data) <= 4096 && terminalReplyPattern.Match(data)
}

var (
	syncOutputBegin = []byte("\x1b[?2026h")
	syncOutputEnd   = []byte("\x1b[?2026l")
)

const (
	coalesceMaxBatchBytes = 48 * 1024
	coalesceBurstMinBytes = 1024
	coalesceBurstHold     = 6 * time.Millisecond
	coalesceSyncHold      = 16 * time.Millisecond
)

func updateSyncOutputState(inSync bool, tail []byte, chunk []byte) (bool, []byte) {
	const overlap = 7 // len(syncOutputBegin) - 1
	window := make([]byte, 0, len(tail)+len(chunk))
	window = append(window, tail...)
	window = append(window, chunk...)

	lastBegin := bytes.LastIndex(window, syncOutputBegin)
	lastEnd := bytes.LastIndex(window, syncOutputEnd)
	if lastBegin > lastEnd {
		inSync = true
	} else if lastEnd > lastBegin {
		inSync = false
	}

	if len(window) > overlap {
		window = window[len(window)-overlap:]
	}
	nextTail := make([]byte, len(window))
	copy(nextTail, window)
	return inSync, nextTail
}

// Coalesce bursty PTY reads and DEC Mode 2026 synchronized-update frames into
// atomic WebSocket output batches while keeping interactive typing latency at 0ms.
func coalesceTerminalOutput(ctx context.Context, chunks <-chan []byte, flush func([]byte)) {
	var pending []byte
	var tail []byte
	inSync := false

	for {
		var chunk []byte
		var ok bool
		select {
		case chunk, ok = <-chunks:
			if !ok {
				return
			}
		case <-ctx.Done():
			return
		}

		pending = append(pending, chunk...)
		inSync, tail = updateSyncOutputState(inSync, tail, chunk)
		closed := false

	drainImmediate:
		for len(pending) < coalesceMaxBatchBytes {
			select {
			case more, open := <-chunks:
				if !open {
					closed = true
					break drainImmediate
				}
				pending = append(pending, more...)
				inSync, tail = updateSyncOutputState(inSync, tail, more)
			default:
				break drainImmediate
			}
		}

		if !closed && len(pending) < coalesceMaxBatchBytes && (inSync || len(pending) >= coalesceBurstMinBytes || containsPrimaryFullScreenClear(pending)) {
			hold := coalesceBurstHold
			if inSync {
				hold = coalesceSyncHold
			}
			if containsPrimaryFullScreenClear(pending) && hold < 20*time.Millisecond {
				hold = 20 * time.Millisecond
			}
			timer := time.NewTimer(hold)
		waitLoop:
			for len(pending) < coalesceMaxBatchBytes {
				select {
				case more, open := <-chunks:
					if !open {
						closed = true
						break waitLoop
					}
					pending = append(pending, more...)
					inSync, tail = updateSyncOutputState(inSync, tail, more)
					if !inSync && !containsPrimaryFullScreenClear(pending) {
						for len(pending) < coalesceMaxBatchBytes {
							select {
							case extra, stillOpen := <-chunks:
								if !stillOpen {
									closed = true
									break waitLoop
								}
								pending = append(pending, extra...)
								inSync, tail = updateSyncOutputState(inSync, tail, extra)
							default:
								if !inSync && !containsPrimaryFullScreenClear(pending) {
									break waitLoop
								}
								continue waitLoop
							}
						}
					}
				case <-timer.C:
					break waitLoop
				case <-ctx.Done():
					if !timer.Stop() {
						select {
						case <-timer.C:
						default:
						}
					}
					return
				}
			}
			if !timer.Stop() {
				select {
				case <-timer.C:
				default:
				}
			}
		}

		if len(pending) > 0 {
			flush(pending)
			pending = pending[:0]
		}
		if closed {
			return
		}
	}
}
