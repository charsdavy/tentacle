package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/klauspost/compress/s2"
)

type Session struct {
	Preset            string `json:"preset,omitempty"`
	ResumeAgent       string `json:"resumeAgent,omitempty"`
	AgentSessionKey   string `json:"agentSessionKey,omitempty"`
	resumeNonce       string
	ID                string             `json:"id"`
	PtyID             uint32             `json:"ptyId,omitempty"`
	Title             string             `json:"title"`
	Cwd               string             `json:"cwd"`
	GitBranch         string             `json:"gitBranch,omitempty"`
	Agent             string             `json:"agent,omitempty"`
	LastAgent         string             `json:"lastAgent,omitempty"`
	TokenUsage        *SessionTokenUsage `json:"tokenUsage,omitempty"`
	State             string             `json:"state"`
	CreatedAt         string             `json:"createdAt"`
	ExitCode          *int               `json:"exitCode"`
	Cols              int                `json:"cols"`
	Rows              int                `json:"rows"`
	RunID             string             `json:"runId,omitempty"`
	NodeID            string             `json:"nodeId,omitempty"`
	Role              string             `json:"role,omitempty"`
	WorktreeID        string             `json:"worktreeId,omitempty"`
	WorktreePort      int                `json:"worktreePort,omitempty"`
	PermissionProfile string             `json:"permissionProfile,omitempty"`
}

// sessionSummary adds live display fields that are derived from the running
// pane. They stay out of persisted session state so state.json remains small.
type sessionSummary struct {
	Session
	LastOutputAt string `json:"lastOutputAt,omitempty"`
	Preview      string `json:"preview,omitempty"`
}

const maxOutputTailBytes = 16 * 1024

type receipt struct {
	Hash   string          `json:"hash"`
	Status int             `json:"status"`
	Body   json.RawMessage `json:"body"`
}
type database struct {
	Workspace WorkspaceDocument   `json:"workspace"`
	HostID    string              `json:"hostId"`
	Sessions  map[string]*Session `json:"sessions"`
	Receipts  map[string]receipt  `json:"receipts"`
}
type Host struct {
	uploads      attachmentStore
	creating     map[string]bool
	closed       atomic.Bool
	monitoring   atomic.Bool
	monitorProbe metadataProbe // Exclusive to the single Monitor loop.

	mu                        sync.Mutex
	dir, ptyHost, shell, name string
	ptyClient                 *ptyHostClient
	ptyMapMu                  sync.RWMutex
	ptyToSession              map[uint32]string
	sessionPIDs               map[string]int
	sessionFgPgids            map[string]int
	db                        database
	tokenHash                 [32]byte
	tokenEnabled              bool
	viewers                   map[string]map[string]*viewer
	writers                   map[string]*lease
	layouts                   map[string]*sessionLayoutState
	alternates                map[string]bool
	mouseTracking             map[string]bool
	streamMu                  sync.Mutex
	streams                   map[string]*terminalStream
	idleReclaimAt             time.Time
	homeDirOverride           string
	inputMu                   map[string]*sync.Mutex
	reviveMu                  map[string]*sync.Mutex
	leaseEpoch                uint64
	metaNotify                chan struct{}
	authMu                    sync.Mutex
	attempts                  map[string]attempt
	touchMu                   sync.Mutex
	clientTouch               map[string]clientTouchState
	touchInterval             time.Duration
	outputMu                  sync.Mutex
	outputTails               map[string]*outputTail
	lastOutputAt              map[string]time.Time
	previewOwner              map[string]*viewer
	thumbnailMu               sync.Mutex
	fetchSem                  chan struct{}
	diffMu                    sync.Mutex
	sessionTranscripts        map[string]string
	transcriptOwners          map[string]string
	transcriptBacked          map[string]bool
	sessionCatalogMu          sync.Mutex
	sessionCatalogAt          time.Time
	sessionCatalogItems       []agentSessionCatalogItem
	sessionCatalogGeneration  uint64
	sessionCatalogScanning    bool
	deepSearchMu              sync.Mutex
	deepSearchCache           map[string]deepSearchCacheEntry
	transcriptMu              sync.Mutex
	transcriptCache           map[string]transcriptCacheEntry
	transcriptInflight        map[string]*transcriptParseCall
	sessionGitBaselines       map[string]map[string]map[string]string
	sessionTouchedFiles       map[string]map[string]map[string]bool
	closedTouchedHashes       map[string]map[string]string
	tokenMu                   sync.Mutex
	tokenFileCache            map[string]parsedTokenFile
	tokenFileCacheBytes       int64
	lastTokenRefresh          time.Time
	tokenRefreshRunning       bool
	screenSharingMu           sync.Mutex
	screenSharingTunnels      map[string]*screenSharingTunnel
	screenSharingDialAddr     string
	screenSharingLockFn       func() error
	screenSharingProbeFn      func() (bool, bool)
	bus                       *sessionBus
}

// noteSessionOutput keeps a bounded tail for the session list. Full output is
// still read through /history and /transcript; this is only a one-line hint.
func (h *Host) noteSessionOutput(v *viewer, data []byte) {
	h.noteSessionOutputByID(v.session, v, data)
}

func (h *Host) noteSessionOutputByID(id string, owner *viewer, data []byte) {
	if len(data) == 0 {
		return
	}
	h.outputMu.Lock()
	defer h.outputMu.Unlock()
	if h.previewOwner == nil {
		h.previewOwner = map[string]*viewer{}
	}
	if current := h.previewOwner[id]; owner != nil && current != nil && current != owner && !current.ended.Load() {
		return
	}
	if owner != nil {
		h.previewOwner[id] = owner
	}
	if h.outputTails == nil {
		h.outputTails = map[string]*outputTail{}
	}
	if h.lastOutputAt == nil {
		h.lastOutputAt = map[string]time.Time{}
	}
	tail := h.outputTails[id]
	if tail == nil {
		tail = &outputTail{}
		h.outputTails[id] = tail
	}
	tail.append(data)
	h.lastOutputAt[id] = time.Now().UTC()
}

func (h *Host) noteSessionActivity(id string, at time.Time) {
	if at.IsZero() {
		return
	}
	h.outputMu.Lock()
	defer h.outputMu.Unlock()
	if h.lastOutputAt == nil {
		h.lastOutputAt = map[string]time.Time{}
	}
	if at.After(h.lastOutputAt[id]) {
		h.lastOutputAt[id] = at
	}
}

func (h *Host) sessionSummaries(list []Session) []sessionSummary {
	h.outputMu.Lock()
	tails := make(map[string][]byte, len(list))
	outputAt := make(map[string]time.Time, len(list))
	for _, session := range list {
		if tail := h.outputTails[session.ID]; tail != nil {
			tails[session.ID] = tail.snapshot()
		}
		outputAt[session.ID] = h.lastOutputAt[session.ID]
	}
	h.outputMu.Unlock()

	previews := make([]string, len(list))
	var wg sync.WaitGroup
	limit := make(chan struct{}, 4)
	for index, session := range list {
		raw := tails[session.ID]
		if len(raw) == 0 {
			continue
		}
		wg.Add(1)
		go func(index int, id string, raw []byte) {
			defer wg.Done()
			limit <- struct{}{}
			defer func() { <-limit }()
			if text := h.capturePanePreview(id); text != "" {
				previews[index] = formatSessionPreviewText(text)
			}
			if previews[index] == "" {
				previews[index] = formatSessionPreview(raw)
			}
		}(index, session.ID, raw)
	}
	wg.Wait()

	summaries := make([]sessionSummary, 0, len(list))
	for index, session := range list {
		summary := sessionSummary{Session: session}
		if at := outputAt[session.ID]; !at.IsZero() {
			summary.LastOutputAt = at.Format(time.RFC3339Nano)
		}
		summary.Preview = previews[index]
		summaries = append(summaries, summary)
	}
	return summaries
}

func (h *Host) clearSessionOutputState(id string) {
	h.outputMu.Lock()
	delete(h.outputTails, id)
	delete(h.lastOutputAt, id)
	delete(h.previewOwner, id)
	h.outputMu.Unlock()
}

type attempt struct {
	count int
	since time.Time
}
type apiError struct {
	Code      string `json:"code"`
	Message   string `json:"message"`
	Retryable bool   `json:"retryable"`
}

func newID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic(err)
	}
	b[6] = (b[6] & 15) | 64
	b[8] = (b[8] & 63) | 128
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[:4], b[4:6], b[6:8], b[8:10], b[10:])
}
func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	f, e := os.CreateTemp(filepath.Dir(path), ".write-")
	if e != nil {
		return e
	}
	defer os.Remove(f.Name())
	if e = f.Chmod(perm); e == nil {
		_, e = f.Write(data)
	}
	if e == nil {
		e = f.Sync()
	}
	ce := f.Close()
	if e != nil {
		return e
	}
	if ce != nil {
		return ce
	}
	return os.Rename(f.Name(), path)
}
func atomicJSON(path string, v any) error {
	b, e := json.Marshal(v)
	if e != nil {
		return e
	}
	return writeFileAtomic(path, b, 0600)
}
func privateSocketDirectory(dir string) string {
	// Unix socket paths are short even when Application Support paths are long.
	sum := sha256.Sum256([]byte(dir))
	return filepath.Join("/tmp", fmt.Sprintf("tentacle-%d-%x", os.Getuid(), sum[:8]))
}

func NewHost(dir, ptyHostBin, shell string) (*Host, error) {
	if !filepath.IsAbs(dir) {
		return nil, errors.New("state directory must be absolute")
	}
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	if err := os.Chmod(dir, 0700); err != nil {
		return nil, err
	}
	executable, err := resolvePtyHostBinary(ptyHostBin)
	if err != nil {
		return nil, fmt.Errorf("tentacle-pty-host unavailable: build host helpers or set --pty-host")
	}
	if shell == "" {
		shell = "/bin/zsh"
	}
	if !filepath.IsAbs(shell) {
		return nil, errors.New("shell must be absolute")
	}
	hostName, _ := os.Hostname()
	h := &Host{
		dir:                  dir,
		ptyHost:              executable,
		shell:                shell,
		name:                 hostName,
		ptyToSession:         map[uint32]string{},
		sessionPIDs:          map[string]int{},
		sessionFgPgids:       map[string]int{},
		viewers:              map[string]map[string]*viewer{},
		writers:              map[string]*lease{},
		layouts:              map[string]*sessionLayoutState{},
		alternates:           map[string]bool{},
		mouseTracking:        map[string]bool{},
		streams:              map[string]*terminalStream{},
		inputMu:              map[string]*sync.Mutex{},
		reviveMu:             map[string]*sync.Mutex{},
		metaNotify:           make(chan struct{}, 1),
		attempts:             map[string]attempt{},
		clientTouch:          map[string]clientTouchState{},
		touchInterval:        30 * time.Second,
		fetchSem:             make(chan struct{}, 4),
		sessionTranscripts:   map[string]string{},
		transcriptOwners:     map[string]string{},
		transcriptBacked:     map[string]bool{},
		transcriptCache:      map[string]transcriptCacheEntry{},
		transcriptInflight:   map[string]*transcriptParseCall{},
		sessionGitBaselines:  map[string]map[string]map[string]string{},
		sessionTouchedFiles:  map[string]map[string]map[string]bool{},
		closedTouchedHashes:  map[string]map[string]string{},
		tokenFileCache:       map[string]parsedTokenFile{},
		screenSharingTunnels: map[string]*screenSharingTunnel{},
	}

	b, err := os.ReadFile(filepath.Join(dir, "state.json"))
	if err == nil {
		err = json.Unmarshal(b, &h.db)
	} else if os.IsNotExist(err) {
		h.db = database{HostID: newID(), Sessions: map[string]*Session{}, Receipts: map[string]receipt{}}
		err = nil
	}
	if err != nil {
		return nil, err
	}
	if h.db.Sessions == nil {
		h.db.Sessions = map[string]*Session{}
	}
	if h.db.Receipts == nil {
		h.db.Receipts = map[string]receipt{}
	}
	if b, e := os.ReadFile(filepath.Join(dir, "token.sha256")); e == nil {
		decoded, e := hex.DecodeString(strings.TrimSpace(string(b)))
		if e != nil || len(decoded) != 32 {
			return nil, errors.New("invalid token digest")
		}
		copy(h.tokenHash[:], decoded)
		h.tokenEnabled = true
	} else if !os.IsNotExist(e) {
		return nil, e
	}

	h.ptyClient = newPtyHostClient(dir, executable, ptyClientCallbacks{
		onSpawned: h.onPtySpawned,
		onData:    h.onPtyData,
		onExit:    h.onPtyExit,
	})
	liveSessions, helloTruncatedPtyIDs, err := h.ptyClient.Connect(true)
	if err != nil {
		return nil, err
	}

	h.restoreSurvivingSessions(liveSessions, helloTruncatedPtyIDs)
	if _, resumeTruncatedPtyIDs, err := h.ptyClient.ResumeStream(); err != nil {
		h.ptyClient.Close()
		return nil, fmt.Errorf("resume pty-host stream: %w", err)
	} else if len(resumeTruncatedPtyIDs) > 0 {
		// Cover the narrow window where truncation occurred between hello and resumeStream.
		alreadyNoticed := make(map[uint32]bool, len(helloTruncatedPtyIDs))
		for _, pid := range helloTruncatedPtyIDs {
			alreadyNoticed[pid] = true
		}
		for _, pid := range resumeTruncatedPtyIDs {
			if alreadyNoticed[pid] {
				continue
			}
			h.ptyMapMu.RLock()
			sid := h.ptyToSession[pid]
			h.ptyMapMu.RUnlock()
			if sid != "" {
				if stream := h.terminalStream(sid); stream != nil {
					stream.injectNotice("Earlier background output exceeded buffer limit and was omitted")
				}
			}
		}
	}
	h.gcCheckpoints()
	h.bus = newSessionBus(dir)
	if err := h.startRelayIPC(); err != nil {
		h.ptyClient.Close()
		return nil, err
	}
	return h, h.saveLocked()
}

const (
	maxCheckpointsDiskBytes = 128 << 20
	periodicCheckpointEvery = 30 * time.Second
)

func (h *Host) restoreSurvivingSessions(liveSessions []ptySessionSummary, truncatedPtyIDs []uint32) {
	byKey := make(map[string]ptySessionSummary, len(liveSessions))
	byPtyID := make(map[uint32]ptySessionSummary, len(liveSessions))
	for _, sum := range liveSessions {
		if sum.SessionKey != "" {
			byKey[sum.SessionKey] = sum
		}
		byPtyID[sum.PtyID] = sum
	}
	truncatedSet := make(map[uint32]bool, len(truncatedPtyIDs))
	for _, pid := range truncatedPtyIDs {
		truncatedSet[pid] = true
	}
	cpDir := filepath.Join(h.dir, "checkpoints")

	for id, s := range h.db.Sessions {
		cpPath := filepath.Join(cpDir, id+".s2")
		rawCP, cpErr := os.ReadFile(cpPath)
		var cpModTime time.Time
		if cpErr == nil {
			if info, serr := os.Stat(cpPath); serr == nil {
				cpModTime = info.ModTime()
			}
		}

		sum, ok := byKey[id]
		if !ok && s.PtyID != 0 {
			sum, ok = byPtyID[s.PtyID]
		}
		if !ok {
			s.PtyID = 0
			s.Agent = ""
			switch s.State {
			case "exited":
				if cpErr == nil && len(rawCP) > 0 {
					stream := newSuspendedTerminalStream(h, id, s.Cols, s.Rows, rawCP, cpModTime)
					h.registerTerminalStream(id, stream)
				}
			case "lost":
				// Permanently lost sessions remain lost.
			default:
				// Cold restore (e.g. after reboot or quit --mode preserve):
				// keep the session restorable as dormant with its compressed
				// checkpoint loaded lazily (0 OS shell processes until attached).
				s.State = "dormant"
				s.ExitCode = nil
				stream := newSuspendedTerminalStream(h, id, s.Cols, s.Rows, rawCP, cpModTime)
				h.registerTerminalStream(id, stream)
			}
			continue
		}
		s.PtyID = sum.PtyID
		if sum.Cols > 0 {
			s.Cols = sum.Cols
		}
		if sum.Rows > 0 {
			s.Rows = sum.Rows
		}
		h.ptyMapMu.Lock()
		h.ptyToSession[sum.PtyID] = id
		h.sessionPIDs[id] = sum.Pid
		h.sessionFgPgids[id] = sum.FgPgid
		h.ptyMapMu.Unlock()

		var initialBytes []byte
		if cpErr == nil && len(rawCP) > 0 {
			if decoded, derr := s2.Decode(nil, rawCP); derr == nil && len(decoded) > 0 {
				initialBytes = decoded
			}
		} else if sum.Alive {
			if replay, rerr := h.ptyClient.CrashReplay(sum.PtyID); rerr == nil && len(replay) > 0 {
				initialBytes = replay
			}
		}

		stream := newTerminalStream(h, id, s.Cols, s.Rows, initialBytes)
		if !cpModTime.IsZero() {
			stream.markCheckpointed(stream.generation, cpModTime)
		}
		if truncatedSet[sum.PtyID] {
			stream.injectNotice("Earlier background output exceeded buffer limit and was omitted")
		}
		h.registerTerminalStream(id, stream)
		h.alternates[id] = stream.alternate.Load()
		h.mouseTracking[id] = stream.mouseTracking.Load()

		if sum.Alive {
			s.State = "running"
			s.ExitCode = nil
		} else {
			code := sum.ExitCode
			s.State = "exited"
			s.ExitCode = &code
			s.Agent = ""
		}
	}
}

func (h *Host) checkpointDirtyStreams() {
	if h.dir == "" || h.closed.Load() {
		return
	}
	h.streamMu.Lock()
	streams := make([]*terminalStream, 0, len(h.streams))
	for _, s := range h.streams {
		streams = append(streams, s)
	}
	h.streamMu.Unlock()
	if len(streams) == 0 {
		return
	}
	cpDir := filepath.Join(h.dir, "checkpoints")
	dirReady := false
	written := 0
	for _, stream := range streams {
		data, generation, dirty := stream.exportCheckpointIfDirty()
		if !dirty {
			continue
		}
		if !dirReady {
			if err := os.MkdirAll(cpDir, 0o700); err != nil {
				return
			}
			dirReady = true
		}
		cpPath := filepath.Join(cpDir, stream.sessionID+".s2")
		if err := writeFileAtomic(cpPath, data, 0o600); err == nil {
			stream.markCheckpointed(generation, time.Now())
			written += len(data)
		}
	}
	// Checkpointing a large batch rebuilds the ANSI snapshots. Release the
	// temporary buffers together once the batch is over.
	if written >= 512<<10 {
		h.streamMu.Lock()
		h.idleReclaimAt = time.Now()
		h.streamMu.Unlock()
	}
}

func (h *Host) gcCheckpoints() {
	if h.dir == "" {
		return
	}
	cpDir := filepath.Join(h.dir, "checkpoints")
	entries, err := os.ReadDir(cpDir)
	if err != nil {
		return
	}
	h.mu.Lock()
	known := make(map[string]string, len(h.db.Sessions))
	for id, s := range h.db.Sessions {
		if s != nil {
			known[id] = s.State
		}
	}
	h.mu.Unlock()

	type cpFile struct {
		path    string
		size    int64
		modTime time.Time
		exited  bool
	}
	var kept []cpFile
	var totalBytes int64
	for _, entry := range entries {
		if entry.IsDir() {
			continue
		}
		name := entry.Name()
		if !strings.HasSuffix(name, ".s2") {
			continue
		}
		id := strings.TrimSuffix(name, ".s2")
		path := filepath.Join(cpDir, name)
		state, exists := known[id]
		if !exists {
			_ = os.Remove(path)
			continue
		}
		if info, err := entry.Info(); err == nil {
			totalBytes += info.Size()
			kept = append(kept, cpFile{
				path:    path,
				size:    info.Size(),
				modTime: info.ModTime(),
				exited:  state == "exited" || state == "lost",
			})
		}
	}
	if totalBytes <= maxCheckpointsDiskBytes {
		return
	}
	sort.Slice(kept, func(i, j int) bool {
		if kept[i].exited != kept[j].exited {
			return kept[i].exited
		}
		return kept[i].modTime.Before(kept[j].modTime)
	})
	for _, item := range kept {
		if totalBytes <= maxCheckpointsDiskBytes {
			break
		}
		_ = os.Remove(item.path)
		totalBytes -= item.size
	}
}

func (h *Host) sessionReviveLock(id string) *sync.Mutex {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.reviveMu == nil {
		h.reviveMu = map[string]*sync.Mutex{}
	}
	m := h.reviveMu[id]
	if m == nil {
		m = &sync.Mutex{}
		h.reviveMu[id] = m
	}
	return m
}

func (h *Host) sessionWorkspaceCwdLocked(id string) string {
	for _, ws := range h.db.Workspace.Workspaces {
		for _, tab := range ws.Tabs {
			for _, sid := range tab.SessionIDs {
				if sid == id {
					return ws.Cwd
				}
			}
		}
	}
	return ""
}

func (h *Host) resolveReviveCwd(candidates ...string) string {
	for _, raw := range candidates {
		dir := strings.TrimSpace(raw)
		if dir == "" || !filepath.IsAbs(dir) {
			continue
		}
		if eval, err := filepath.EvalSymlinks(dir); err == nil {
			if fi, err := os.Stat(eval); err == nil && fi.IsDir() {
				return eval
			}
		}
	}
	home := h.homeDirOverride
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	if home != "" {
		if eval, err := filepath.EvalSymlinks(home); err == nil {
			if fi, err := os.Stat(eval); err == nil && fi.IsDir() {
				return eval
			}
		}
	}
	return "/"
}

var errSessionNotFound = errors.New("session not found")

func (h *Host) reviveDormantSession(id string, viewCols, viewRows int, useViewport bool) error {
	rl := h.sessionReviveLock(id)
	rl.Lock()
	defer rl.Unlock()

	h.mu.Lock()
	s := h.db.Sessions[id]
	if s == nil {
		h.mu.Unlock()
		return errSessionNotFound
	}
	if s.State != "dormant" {
		h.mu.Unlock()
		return nil
	}
	origCwd := s.Cwd
	resumeAgent, resumeKey := s.ResumeAgent, s.AgentSessionKey
	wsCwd := h.sessionWorkspaceCwdLocked(id)
	cols, rows := s.Cols, s.Rows
	if useViewport && validSize(viewCols, viewRows) {
		cols, rows = viewCols, viewRows
	}
	if !validSize(cols, rows) {
		cols, rows = 120, 36
	}
	h.mu.Unlock()

	if h.ptyClient == nil {
		return errors.New("pty-host unavailable")
	}

	cwd := h.resolveReviveCwd(origCwd, wsCwd)
	canResume := cwd == canonicalDirPath(origCwd) && (resumeAgent != "codex" || h.verifiedCodexThread(id, resumeKey, cwd))
	stream := h.ensureTerminalStream(id, cols, rows)

	var savedAt time.Time
	if h.dir != "" {
		if info, err := os.Stat(filepath.Join(h.dir, "checkpoints", id+".s2")); err == nil {
			savedAt = info.ModTime()
		}
	}
	stream.prepareForColdRevive(cols, rows, savedAt)

	relayEnv := h.buildPTYRelayEnv(id, "")
	sum, err := h.ptyClient.Spawn(id, []string{h.shell, "-l"}, cwd, relayEnv, cols, rows)
	if err != nil {
		return err
	}
	h.ensureSessionGitBaseline(id, cwd)

	h.mu.Lock()
	s = h.db.Sessions[id]
	if s == nil {
		h.mu.Unlock()
		_ = h.ptyClient.Dispose(sum.PtyID, 200)
		return errSessionNotFound
	}
	s.PtyID = sum.PtyID
	s.State = "running"
	s.ExitCode = nil
	if canResume && s.resumeCommand() != "" {
		s.resumeNonce = newID()
	} else {
		s.forgetResume()
	}
	s.Cwd = cwd
	s.GitBranch = resolveGitBranch(cwd)
	s.Cols = cols
	s.Rows = rows
	h.alternates[id] = false
	h.mouseTracking[id] = false
	h.ptyMapMu.Lock()
	h.ptyToSession[sum.PtyID] = id
	h.sessionPIDs[id] = sum.Pid
	h.sessionFgPgids[id] = sum.FgPgid
	h.ptyMapMu.Unlock()
	_ = h.saveLocked()
	h.mu.Unlock()
	return nil
}

func (h *Host) onPtySpawned(ptyID uint32, sessionKey string, pid int, fgPgid int) {
	h.ptyMapMu.Lock()
	h.ptyToSession[ptyID] = sessionKey
	if pid > 0 {
		h.sessionPIDs[sessionKey] = pid
	}
	if fgPgid > 0 {
		h.sessionFgPgids[sessionKey] = fgPgid
	}
	h.ptyMapMu.Unlock()
}

func (h *Host) onPtyData(ptyID uint32, fgPgid int, data []byte) {
	if len(data) == 0 || h.closed.Load() {
		return
	}
	h.ptyMapMu.RLock()
	sessionID := h.ptyToSession[ptyID]
	h.ptyMapMu.RUnlock()
	if sessionID == "" {
		return
	}
	if fgPgid > 0 {
		h.ptyMapMu.Lock()
		h.sessionFgPgids[sessionID] = fgPgid
		h.ptyMapMu.Unlock()
	}
	if stream := h.terminalStream(sessionID); stream != nil {
		stream.pushRawData(data)
	}
}

func (h *Host) onPtyExit(ptyID uint32, sessionKey string, exitCode int, signal string) {
	if h.closed.Load() {
		return
	}
	id := sessionKey
	if id == "" {
		h.ptyMapMu.RLock()
		id = h.ptyToSession[ptyID]
		h.ptyMapMu.RUnlock()
	}
	if id == "" {
		return
	}
	h.mu.Lock()
	s := h.db.Sessions[id]
	if s == nil {
		h.mu.Unlock()
		return
	}
	wasExited := s.State == "exited"
	code := exitCode
	s.State = "exited"
	s.ExitCode = &code
	s.Agent = ""
	h.alternates[id] = false
	h.mouseTracking[id] = false
	_ = h.saveLocked()
	if !wasExited {
		h.broadcastLocked(id, map[string]any{"type": "exit", "exitCode": s.ExitCode})
		h.broadcastLocked(id, map[string]any{"type": "session.metadata", "cwd": s.Cwd, "gitBranch": s.GitBranch, "agent": s.Agent, "lastAgent": s.LastAgent, "tokenUsage": s.TokenUsage})
	}
	h.mu.Unlock()
	if !wasExited {
		h.onSessionExitedForRelay(id)
		kind := ""
		if exitCode != 0 {
			kind = "failure"
		}
		h.updateProgram(id, "", ProgramActivity{State: "exit", Kind: kind, Source: "process"})
	}
}

func (h *Host) handleStreamModeChange(id string, alt, mouse bool) {
	if h.closed.Load() {
		return
	}
	h.mu.Lock()
	if h.alternates == nil {
		h.alternates = map[string]bool{}
	}
	if h.mouseTracking == nil {
		h.mouseTracking = map[string]bool{}
	}
	if h.alternates[id] == alt && h.mouseTracking[id] == mouse {
		h.mu.Unlock()
		return
	}
	h.alternates[id] = alt
	h.mouseTracking[id] = mouse
	h.broadcastLocked(id, map[string]any{
		"type":          "session.alternate",
		"alternate":     alt,
		"mouseTracking": mouse,
	})
	h.mu.Unlock()
}

func (h *Host) handleStreamCwdChange(id string, dir string) {
	if h.closed.Load() || !filepath.IsAbs(dir) {
		return
	}
	info, err := os.Stat(dir)
	if err != nil || !info.IsDir() {
		return
	}
	branch := resolveGitBranch(dir)
	h.mu.Lock()
	s := h.db.Sessions[id]
	if s == nil || (s.Cwd == dir && s.GitBranch == branch) {
		h.mu.Unlock()
		return
	}
	s.Cwd = dir
	s.GitBranch = branch
	_ = h.saveLocked()
	h.broadcastLocked(id, map[string]any{
		"type":       "session.metadata",
		"cwd":        s.Cwd,
		"gitBranch":  s.GitBranch,
		"agent":      s.Agent,
		"lastAgent":  s.LastAgent,
		"tokenUsage": s.TokenUsage,
	})
	h.mu.Unlock()
	go h.ensureSessionGitBaseline(id, dir)
}

func (h *Host) sessionPID(id string) int {
	h.ptyMapMu.RLock()
	defer h.ptyMapMu.RUnlock()
	return h.sessionPIDs[id]
}

func (h *Host) saveLocked() error {
	if h.closed.Load() {
		return nil
	}
	return atomicJSON(filepath.Join(h.dir, "state.json"), h.db)
}

type sessionStateSnapshot struct {
	ptyID      uint32
	missing    bool
	dead       bool
	exitCode   *int
	cwd        string
	cachedCwd  string // Only refresh HEAD if this is still the session directory.
	gitBranch  string
	agent      string
	agentKnown bool
}

func (h *Host) notifyMetadataCheck() {
	if h.metaNotify == nil {
		return
	}
	select {
	case h.metaNotify <- struct{}{}:
	default:
	}
}

func (h *Host) sessionInputLockLocked(id string) *sync.Mutex {
	m := h.inputMu[id]
	if m == nil {
		m = &sync.Mutex{}
		h.inputMu[id] = m
	}
	return m
}

type liveSessionEntry struct {
	id     string
	ptyID  uint32
	pid    int
	fgPgid int
	alive  bool
	code   int
	oscCwd string
}

// Keep checking PTY health every second. Only defer the system-wide ps
// and lsof probes while the same foreground jobs have been quiet.
type metadataProbe struct {
	last time.Time
	jobs map[uint32][2]int // PTY ID -> root PID and foreground process group
}

func (p *metadataProbe) due(now time.Time, entries []liveSessionEntry, output map[string]time.Time) bool {
	if p.last.IsZero() || now.Sub(p.last) >= 5*time.Second {
		return true
	}
	for _, e := range entries {
		if e.alive && e.pid > 0 && (p.jobs[e.ptyID] != [2]int{e.pid, e.fgPgid} || output[e.id].After(p.last)) {
			return true
		}
	}
	return false
}

func (p *metadataProbe) record(now time.Time, entries []liveSessionEntry) {
	p.last = now
	p.jobs = make(map[uint32][2]int, len(entries))
	for _, e := range entries {
		if e.alive && e.pid > 0 {
			p.jobs[e.ptyID] = [2]int{e.pid, e.fgPgid}
		}
	}
}

// querySessions collects live PTY state, running AI agent classification, and
// working directories outside h.mu without spawning per-session subprocesses.
func (h *Host) querySessions() map[string]sessionStateSnapshot {
	return h.querySessionStates(nil)
}

func (h *Host) querySessionStates(probe *metadataProbe) map[string]sessionStateSnapshot {
	result := map[string]sessionStateSnapshot{}
	if h.ptyClient == nil || h.closed.Load() {
		return nil
	}
	// List and the OS probes run without h.mu. Only sessions that already
	// existed before List can be declared missing by this poll.
	h.mu.Lock()
	for id, session := range h.db.Sessions {
		if session.State != "starting" {
			result[id] = sessionStateSnapshot{ptyID: session.PtyID, missing: true, cachedCwd: session.Cwd}
		}
	}
	h.mu.Unlock()
	list, err := h.ptyClient.List()
	if err != nil {
		return nil
	}

	entries := make([]liveSessionEntry, 0, len(list))
	alivePIDs := make([]int, 0, len(list))
	needProcesses := false

	h.ptyMapMu.RLock()
	for _, sum := range list {
		id := sum.SessionKey
		if id == "" {
			id = h.ptyToSession[sum.PtyID]
		}
		if id == "" {
			continue
		}
		var oscCwd string
		if stream := h.terminalStream(id); stream != nil {
			oscCwd = stream.currentOscCwd()
		}
		entries = append(entries, liveSessionEntry{
			id:     id,
			ptyID:  sum.PtyID,
			pid:    sum.Pid,
			fgPgid: sum.FgPgid,
			alive:  sum.Alive,
			code:   sum.ExitCode,
			oscCwd: oscCwd,
		})
		if sum.Alive && sum.Pid > 0 {
			needProcesses = true
			alivePIDs = append(alivePIDs, sum.Pid)
		}
	}
	h.ptyMapMu.RUnlock()

	var procTable *processTable
	var pidCWDs map[int]string
	if needProcesses && probe != nil {
		now := time.Now()
		h.outputMu.Lock()
		needProcesses = probe.due(now, entries, h.lastOutputAt)
		h.outputMu.Unlock()
		if needProcesses {
			probe.record(now, entries)
		}
	}
	if needProcesses {
		// Both OS probes read the same PTY snapshot and are independent.
		var probes sync.WaitGroup
		probes.Go(func() { procTable = snapshotProcesses() })
		pidCWDs = runLsofCWD(alivePIDs)
		probes.Wait()
	}

	branchCache := map[string]string{}
	for _, item := range entries {
		snap := sessionStateSnapshot{ptyID: item.ptyID, dead: !item.alive}
		if !item.alive {
			code := item.code
			snap.exitCode = &code
		} else {
			if item.pid > 0 {
				h.ptyMapMu.Lock()
				h.sessionPIDs[item.id] = item.pid
				if item.fgPgid > 0 {
					h.sessionFgPgids[item.id] = item.fgPgid
				}
				h.ptyMapMu.Unlock()
			}
			// A timed-out ps or an incomplete snapshot cannot establish that
			// the agent exited. Keep its identity until we see the PTY root.
			if procTable != nil {
				if _, ok := procTable.byPID[item.pid]; ok {
					snap.agentKnown = true
					snap.agent = resolvePaneAgent(procTable, item.pid, "")
				}
			}
			cwd := pidCWDs[item.pid]
			if !needProcesses {
				// Continue tracking Git HEAD changes without a process scan.
				cwd = result[item.id].cachedCwd
			} else if item.oscCwd != "" {
				if cwd == "" {
					cwd = item.oscCwd
				} else if evalOsc, err1 := filepath.EvalSymlinks(item.oscCwd); err1 == nil {
					if evalPhys, err2 := filepath.EvalSymlinks(cwd); err2 == nil && evalOsc == evalPhys {
						// Preserve logical symlink path reported by OSC 7.
						cwd = item.oscCwd
					}
				}
			}
			if cwd != "" && filepath.IsAbs(cwd) {
				if info, err := os.Stat(cwd); err == nil && info.IsDir() {
					if needProcesses {
						snap.cwd = cwd
					} else {
						snap.cachedCwd = cwd
					}
					if branch, ok := branchCache[cwd]; ok {
						snap.gitBranch = branch
					} else {
						branch = resolveGitBranch(cwd)
						branchCache[cwd] = branch
						snap.gitBranch = branch
					}
				}
			}
		}
		result[item.id] = snap
	}
	return result
}

func (h *Host) applySessionStatesLocked(states map[string]sessionStateSnapshot) {
	if states == nil {
		return
	}
	changed := false
	for id, s := range h.db.Sessions {
		before := *s
		snap, ok := states[id]
		if !ok || snap.ptyID != s.PtyID {
			continue // Newly created or replaced since the poll began.
		}
		switch {
		case snap.missing:
			if s.State != "starting" && s.State != "exited" && s.State != "dormant" {
				s.State = "lost"
			}
			s.Agent = ""
		case snap.dead:
			s.State, s.ExitCode, s.Agent = "exited", snap.exitCode, ""
		default:
			s.State, s.ExitCode = "running", nil
			if snap.agentKnown {
				s.Agent = snap.agent
			}
		}
		if s.Agent != "" {
			s.LastAgent = s.Agent
			if s.ResumeAgent != "" && normalizePresetName(s.Agent) != s.ResumeAgent {
				s.forgetResume()
			}
		}
		if snap.cwd != "" {
			s.Cwd, s.GitBranch = snap.cwd, snap.gitBranch
		} else if !snap.missing && snap.cachedCwd != "" && snap.cachedCwd == s.Cwd {
			s.GitBranch = snap.gitBranch
		}
		if before.State != s.State {
			changed = true
			if s.State == "exited" {
				h.broadcastLocked(id, map[string]any{"type": "exit", "exitCode": s.ExitCode})
			}
		}
		if before.Agent != s.Agent {
			s.TokenUsage = nil
			go h.clearSessionTranscriptBinding(id)
		} else if !isTokenTrackedAgent(s.Agent) && s.TokenUsage != nil {
			s.TokenUsage = nil
		}
		if s.Cwd != before.Cwd || s.GitBranch != before.GitBranch || s.Agent != before.Agent || !sessionTokenUsageEqual(s.TokenUsage, before.TokenUsage) {
			changed = true
			h.broadcastLocked(id, map[string]any{
				"type":       "session.metadata",
				"cwd":        s.Cwd,
				"gitBranch":  s.GitBranch,
				"agent":      s.Agent,
				"lastAgent":  s.LastAgent,
				"tokenUsage": s.TokenUsage,
			})
			if s.Cwd != before.Cwd && s.Cwd != "" {
				go h.ensureSessionGitBaseline(id, s.Cwd)
			}
			if s.Agent != before.Agent && isTokenTrackedAgent(s.Agent) {
				go h.refreshLiveSessionTokenUsage(true)
			}
		}
	}
	if changed {
		_ = h.saveLocked()
	}
}

func (h *Host) pollSessions() {
	h.mu.Lock()
	hasSessions := len(h.db.Sessions) > 0
	h.mu.Unlock()
	if !hasSessions {
		h.monitorProbe = metadataProbe{}
		return
	}
	states := h.querySessionStates(&h.monitorProbe)
	h.mu.Lock()
	h.applySessionStatesLocked(states)
	for id := range h.writers {
		h.writerLocked(id)
	}
	h.mu.Unlock()
	h.sweepIdleStreams()
	h.refreshLiveSessionTokenUsage(false)
	h.pollRelayDetectors()
}

func (h *Host) Monitor(ctx context.Context) {
	if !h.monitoring.CompareAndSwap(false, true) {
		return
	}
	defer h.monitoring.Store(false)
	timer := time.NewTicker(time.Second)
	defer timer.Stop()
	checkpointTimer := time.NewTicker(periodicCheckpointEvery)
	defer checkpointTimer.Stop()
	var debounce *time.Timer
	var debounceCh <-chan time.Time
	defer func() {
		if debounce != nil {
			debounce.Stop()
		}
	}()
	for {
		select {
		case <-ctx.Done():
			return
		case <-checkpointTimer.C:
			h.checkpointDirtyStreams()
			h.expireAttachments(time.Now())
		case <-h.metaNotify:
			if debounce == nil {
				debounce = time.NewTimer(200 * time.Millisecond)
				debounceCh = debounce.C
			} else {
				if !debounce.Stop() {
					select {
					case <-debounce.C:
					default:
					}
				}
				debounce.Reset(200 * time.Millisecond)
				debounceCh = debounce.C
			}
		case <-debounceCh:
			debounceCh = nil
			h.monitorProbe.last = time.Time{}
			h.pollSessions()
		case <-timer.C:
			h.pollSessions()
		}
	}
}

func fail(w http.ResponseWriter, status int, code, message string) {
	writeJSON(w, status, map[string]any{"error": apiError{code, message, status == 503}})
}
func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

// orderedSessions returns a stable snapshot of the session map. Go map iteration
// is randomized, so a bare map walk would reorder every /v1/sessions response
// and make client lists jump on each refresh. Oldest terminals come first to
// match tab insertion order; the UUID tie-breaker keeps equal timestamps stable.
func orderedSessions(sessions map[string]*Session) []Session {
	type entry struct {
		session   Session
		createdAt time.Time
		valid     bool
	}
	entries := make([]entry, 0, len(sessions))
	for _, s := range sessions {
		createdAt, err := time.Parse(time.RFC3339Nano, s.CreatedAt)
		entries = append(entries, entry{session: *s, createdAt: createdAt, valid: err == nil})
	}
	sort.Slice(entries, func(i, j int) bool {
		a, b := entries[i], entries[j]
		if a.valid != b.valid {
			return a.valid
		}
		if a.valid && !a.createdAt.Equal(b.createdAt) {
			return a.createdAt.Before(b.createdAt)
		}
		return a.session.ID < b.session.ID
	})
	list := make([]Session, 0, len(entries))
	for _, item := range entries {
		list = append(list, item.session)
	}
	return list
}
func (h *Host) authenticateRequest(r *http.Request) (bool, *accessGrant) {
	header := r.Header.Get("Authorization")
	if !strings.HasPrefix(header, "Bearer ") {
		return false, nil
	}
	value := strings.TrimPrefix(header, "Bearer ")
	hash := sha256.Sum256([]byte(value))
	if h.tokenEnabled && subtle.ConstantTimeCompare(hash[:], h.tokenHash[:]) == 1 {
		return true, nil
	}
	peer, _ := tailscalePeerFromContext(r.Context())
	if grant, ok := h.findAuthorizedClient(value, peer); ok {
		return true, grant
	}
	return false, nil
}
func (h *Host) authenticated(r *http.Request) bool {
	h.authMu.Lock()
	defer h.authMu.Unlock()
	ok, _ := h.authenticateRequest(r)
	return ok
}
func (h *Host) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	// Native clients send no Origin; browser access is deliberately unsupported.
	if r.Header.Get("Origin") != "" {
		fail(w, 403, "FORBIDDEN", "Browser origins are not allowed")
		return
	}
	h.authMu.Lock()
	now := time.Now()
	key := r.RemoteAddr
	if i := strings.LastIndex(key, ":"); i >= 0 {
		key = key[:i]
	}
	a := h.attempts[key]
	if now.Sub(a.since) > time.Minute {
		a = attempt{since: now}
	}
	if a.count >= 20 {
		h.authMu.Unlock()
		fail(w, 429, "RESOURCE_EXHAUSTED", "Authentication rate limit")
		return
	}
	pairingRoute := r.URL.Path == "/v1/pairing" || strings.HasPrefix(r.URL.Path, "/v1/pairing/")
	tailscaleAuthRoute := r.URL.Path == "/v1/tailscale/authorize" && r.Method == "POST"
	tsPeer, hasTSPeer := tailscalePeerFromContext(r.Context())
	var authorized bool
	var matchedClient *accessGrant
	if pairingRoute {
		authorized = h.invitationAuthorized(r)
	} else if tailscaleAuthRoute {
		authorized = hasTSPeer
	} else {
		authorized, matchedClient = h.authenticateRequest(r)
	}
	if !authorized {
		a.count++
		if len(h.attempts) > 1024 {
			h.attempts = map[string]attempt{}
		}
		h.attempts[key] = a
	}
	h.authMu.Unlock()
	if !authorized {
		fail(w, 401, "UNAUTHORIZED", "Pairing required")
		return
	}
	if pairingRoute {
		h.pairing(w, r)
		return
	}
	if tailscaleAuthRoute {
		h.tailscaleAuthorize(w, r, tsPeer)
		return
	}
	if matchedClient != nil {
		h.touchClientGrant(matchedClient, clientMetadataFromRequest(r))
	}
	switch {
	case r.URL.Path == "/v1/workspace" && (r.Method == "GET" || r.Method == "PUT"):
		h.workspace(w, r)
	case r.Method == "GET" && r.URL.Path == "/v1/info":
		writeJSON(w, 200, map[string]any{"protocolVersion": 1, "hostId": h.db.HostID, "name": h.name, "platform": "macOS", "capabilities": hostCapabilities()})
	case r.Method == "GET" && r.URL.Path == "/v1/screen-sharing/status":
		h.screenSharingStatusHandler(w, r)
	case r.Method == "GET" && r.URL.Path == "/v1/screen-sharing/tunnel":
		h.screenSharingTunnel(w, r)
	case r.Method == "POST" && r.URL.Path == "/v1/screen-sharing/lock":
		h.screenSharingLockHandler(w, r)
	case r.Method == "GET" && r.URL.Path == "/v1/token-usage":
		h.hostTokenUsage(w, r)
	case r.URL.Path == "/v1/relay/settings" && (r.Method == "GET" || r.Method == "PUT"):
		h.relaySettingsHandler(w, r)
	case r.Method == "GET" && r.URL.Path == "/v1/relay/tabs":
		h.relayTabsHandler(w, r)
	case r.Method == "GET" && r.URL.Path == "/v1/relay/audit":
		h.relayAuditHandler(w, r)
	case r.Method == "GET" && r.URL.Path == "/v1/relay/hooks/status":
		h.relayHooksStatusHandler(w, r)
	case r.Method == "POST" && r.URL.Path == "/v1/relay/hooks/install":
		h.relayHooksInstallHandler(w, r)
	case r.URL.Path == "/v1/handoffs" && (r.Method == "GET" || r.Method == "POST"):
		h.handoffsHandler(w, r)
	case strings.HasPrefix(r.URL.Path, "/v1/handoffs/"):
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/v1/handoffs/"), "/")
		h.handoffByIDHandler(w, r, parts)
	case r.URL.Path == "/v1/runs" && (r.Method == "GET" || r.Method == "POST"):
		h.runsHandler(w, r)
	case strings.HasPrefix(r.URL.Path, "/v1/runs/"):
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/v1/runs/"), "/")
		h.runByIDHandler(w, r, parts)
	case r.URL.Path == "/v1/worktrees" && (r.Method == "GET" || r.Method == "POST"):
		h.worktreesHandler(w, r)
	case strings.HasPrefix(r.URL.Path, "/v1/worktrees/"):
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/v1/worktrees/"), "/")
		h.worktreeByIDHandler(w, r, parts)
	case r.URL.Path == "/v1/relay/activity/ack" && r.Method == "POST":
		h.acknowledgeProgram(w, r)
	case r.URL.Path == "/v1/attention" && (r.Method == "GET" || r.Method == "POST"):
		h.attentionHandler(w, r)
	case strings.HasPrefix(r.URL.Path, "/v1/attention/"):
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/v1/attention/"), "/")
		h.attentionByIDHandler(w, r, parts)
	case r.Method == "GET" && r.URL.Path == "/v1/playbooks":
		h.playbooksHandler(w, r)
	case r.Method == "GET" && r.URL.Path == "/v1/bus/events":
		h.busEventsWS(w, r)
	case r.Method == "GET" && r.URL.Path == "/v1/agent-sessions":
		h.agentSessionCatalog(w, r)
	case strings.HasPrefix(r.URL.Path, "/v1/agent-sessions/"):
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/v1/agent-sessions/"), "/")
		if len(parts) == 2 && parts[1] == "transcript" && r.Method == "GET" {
			h.agentSessionTranscript(w, r, parts[0])
			return
		}
		fail(w, 404, "NOT_FOUND", "Unknown agent session route")
	case r.Method == "GET" && r.URL.Path == "/v1/sessions":
		// Notification navigation needs the monitor's catalog, without
		// polling every process or capturing previews from unrelated panes.
		if r.URL.Query().Get("view") == "snapshot" {
			h.mu.Lock()
			list := orderedSessions(h.db.Sessions)
			h.mu.Unlock()
			writeJSON(w, 200, map[string]any{"sessions": list})
			return
		}
		// Monitor already polls on PTY changes and once per second. Reuse
		// its catalog while still sampling the live pane previews below.
		// Embedded callers without Monitor retain synchronous discovery.
		if !h.monitoring.Load() || r.URL.Query().Get("refresh") == "1" {
			h.mu.Lock()
			hasSessions := len(h.db.Sessions) > 0
			h.mu.Unlock()
			if hasSessions {
				if states := h.querySessions(); states != nil {
					h.mu.Lock()
					h.applySessionStatesLocked(states)
					h.mu.Unlock()
				}
				h.refreshLiveSessionTokenUsage(false)
			}
		}
		h.mu.Lock()
		list := orderedSessions(h.db.Sessions)
		h.mu.Unlock()
		writeJSON(w, 200, map[string]any{"sessions": h.sessionSummaries(list)})
	case r.Method == "POST" && r.URL.Path == "/v1/sessions":
		h.create(w, r)
	case strings.HasPrefix(r.URL.Path, "/v1/sessions/"):
		parts := strings.Split(strings.TrimPrefix(r.URL.Path, "/v1/sessions/"), "/")
		if (len(parts) == 2 || len(parts) == 3) && parts[1] == "attachments" {
			h.attachment(w, r, parts)
			return
		}
		if len(parts) == 1 && r.Method == "PATCH" {
			h.renameSession(w, r, parts[0])
			return
		}
		if len(parts) == 1 && r.Method == "DELETE" {
			h.closeSession(w, r, parts[0])
			return
		}
		if len(parts) == 2 {
			if r.Method == "POST" && parts[1] == "focus" {
				h.mu.Lock()
				exists := h.db.Sessions[parts[0]] != nil
				busy := h.writerLocked(parts[0]) != nil
				h.mu.Unlock()
				if !exists {
					fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
					return
				}
				if busy {
					fail(w, 409, "WRITER_CONFLICT", "An attached device controls input")
					return
				}
				h.publishBusEvent(BusEvent{Type: "session.focus_requested", SessionID: parts[0]})
				writeJSON(w, 202, map[string]string{"requested": parts[0]})
				return
			}
			if r.Method == "GET" && parts[1] == "terminal" {
				h.terminal(w, r, parts[0])
				return
			}
			if r.Method == "GET" && parts[1] == "history" {
				h.history(w, r, parts[0])
				return
			}
			if r.Method == "GET" && parts[1] == "diff" {
				h.sessionDiff(w, r, parts[0])
				return
			}
			if r.Method == "POST" && parts[1] == "diff-comments" {
				h.sessionDiffCommentsHandler(w, r, parts[0])
				return
			}
			if r.Method == "GET" && parts[1] == "transcript" {
				h.sessionTranscript(w, r, parts[0])
				return
			}
			if (r.Method == "GET" || r.Method == "HEAD") && parts[1] == "file" {
				h.previewFile(w, r, parts[0])
				return
			}
			if (r.Method == "GET" || r.Method == "HEAD") && parts[1] == "thumbnail" {
				h.previewThumbnail(w, r, parts[0])
				return
			}
			if r.Method == "GET" && parts[1] == "fetch" {
				h.fetchRemoteURL(w, r, parts[0])
				return
			}
			if (r.Method == "GET" || r.Method == "POST") && parts[1] == "messages" {
				h.sessionMessagesHandler(w, r, parts[0])
				return
			}
		}
		if len(parts) == 4 && r.Method == "POST" && parts[1] == "messages" && parts[3] == "ack" {
			h.sessionMessageAckHandler(w, r, parts[0], parts[2])
			return
		}
		if len(parts) == 2 && r.Method == "POST" && parts[1] == "proxy" {
			h.proxyLoopback(w, r, parts[0])
			return
		}
		if len(parts) == 3 && r.Method == "POST" && parts[1] == "files" && parts[2] == "resolve" {
			h.resolveFiles(w, r, parts[0])
			return
		}
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown session route")
	default:
		fail(w, 404, "INVALID_REQUEST", "Unknown route")
	}
}

type createRequest struct {
	RequestID          string   `json:"requestId"`
	Title              string   `json:"title"`
	Cwd                string   `json:"cwd"`
	Cols               int      `json:"cols"`
	Rows               int      `json:"rows"`
	Command            []string `json:"command"`
	Preset             string   `json:"preset,omitempty"`
	PermissionProfile  string   `json:"permissionProfile,omitempty"`
	MCPMode            string   `json:"mcpMode,omitempty"` // "auto" (default) | "off"
	BootstrapPrompt    string   `json:"bootstrapPrompt,omitempty"`
	SystemPromptAppend string   `json:"systemPromptAppend,omitempty"`
	RunID              string   `json:"runId,omitempty"`
	NodeID             string   `json:"nodeId,omitempty"`
	Role               string   `json:"role,omitempty"`
	WorktreeID         string   `json:"worktreeId,omitempty"`
}

func decode(w http.ResponseWriter, r *http.Request, v any) bool {
	return decodeWithLimit(w, r, v, 256*1024)
}
func decodeWithLimit(w http.ResponseWriter, r *http.Request, v any, limit int64) bool {
	r.Body = http.MaxBytesReader(w, r.Body, limit)
	d := json.NewDecoder(r.Body)
	d.DisallowUnknownFields()
	if e := d.Decode(v); e != nil {
		var maxErr *http.MaxBytesError
		if errors.As(e, &maxErr) {
			fail(w, 413, "FILE_TOO_LARGE", "Request body is too large")
			return false
		}
		fail(w, 400, "INVALID_REQUEST", "Invalid JSON request")
		return false
	}
	if d.Decode(new(any)) != io.EOF {
		fail(w, 400, "INVALID_REQUEST", "Unexpected request data")
		return false
	}
	return true
}
func validRequestID(id string) bool { return len(id) > 0 && len(id) <= 128 }
func (h *Host) replay(w http.ResponseWriter, key string, payload any) (string, bool) {
	b, _ := json.Marshal(payload)
	sum := sha256.Sum256(b)
	hash := hex.EncodeToString(sum[:])
	if receipt, ok := h.db.Receipts[key]; ok {
		if receipt.Hash != hash {
			fail(w, 409, "IDEMPOTENCY_CONFLICT", "Request ID has different content")
		} else if h.creating[key] {
			fail(w, 503, "REQUEST_IN_PROGRESS", "Terminal creation in progress")
		} else {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(receipt.Status)
			_, _ = w.Write(receipt.Body)
		}
		return hash, true
	}
	return hash, false
}
func (h *Host) record(key, hash string, status int, v any) error {
	b, e := json.Marshal(v)
	if e != nil {
		return e
	}
	h.db.Receipts[key] = receipt{hash, status, b}
	return h.saveLocked()
}
func validSize(cols, rows int) bool { return cols >= 1 && cols <= 500 && rows >= 1 && rows <= 300 }
func (h *Host) create(w http.ResponseWriter, r *http.Request) {
	var req createRequest
	if !decode(w, r, &req) {
		return
	}
	if !validRequestID(req.RequestID) {
		fail(w, 400, "INVALID_REQUEST", "requestId required")
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	hash, done := h.replay(w, req.RequestID, struct {
		Method string
		Body   createRequest
	}{"create", req})
	if done {
		return
	}
	if req.Cols == 0 {
		req.Cols = 120
	}
	if req.Rows == 0 {
		req.Rows = 36
	}
	if !validSize(req.Cols, req.Rows) || len(req.Title) > 256 {
		fail(w, 400, "INVALID_REQUEST", "Invalid terminal dimensions or title")
		return
	}
	var wtPort int
	if req.WorktreeID != "" {
		wt := h.getWorktreeSnapshot(req.WorktreeID)
		if wt == nil {
			fail(w, 404, "NOT_FOUND", "Worktree unavailable")
			return
		}
		req.Cwd = wt.Path
		wtPort = wt.Port
	}
	if req.Cwd == "" {
		req.Cwd, _ = os.UserHomeDir()
	}
	if !filepath.IsAbs(req.Cwd) {
		fail(w, 400, "INVALID_REQUEST", "Working directory must be absolute")
		return
	}
	cwd, e := filepath.EvalSymlinks(req.Cwd)
	if e != nil {
		fail(w, 400, "INVALID_REQUEST", "Working directory unavailable")
		return
	}
	fi, e := os.Stat(cwd)
	if e != nil || !fi.IsDir() {
		fail(w, 400, "INVALID_REQUEST", "Working directory unavailable")
		return
	}
	resolvedProfile := ""
	if req.Preset != "" {
		resolvedProfile = normalizePermissionProfile(req.PermissionProfile, req.WorktreeID != "")
	}
	customCommand := len(req.Command) > 0
	if !customCommand && req.Preset != "" {
		enableMCP := strings.ToLower(strings.TrimSpace(req.MCPMode)) != "off" && h.relaySettings().Policy != relayPolicyOff
		req.Command = h.buildPresetLaunchCommandWithOptions(PresetLaunchOptions{
			Preset:             req.Preset,
			PermissionProfile:  resolvedProfile,
			BootstrapPrompt:    req.BootstrapPrompt,
			SystemPromptAppend: req.SystemPromptAppend,
			EnableMCP:          enableMCP,
		})
	} else if !customCommand {
		req.Command = []string{h.shell, "-l"}
	}
	if len(req.Command) > 128 {
		fail(w, 400, "INVALID_REQUEST", "Too many arguments")
		return
	}
	for _, arg := range req.Command {
		if strings.ContainsRune(arg, 0) {
			fail(w, 400, "INVALID_REQUEST", "Invalid command argument")
			return
		}
	}
	if _, e = exec.LookPath(req.Command[0]); e != nil {
		fail(w, 400, "INVALID_REQUEST", "Executable unavailable")
		return
	}
	if len(h.db.Sessions) >= 128 {
		fail(w, 429, "RESOURCE_EXHAUSTED", "Session limit reached")
		return
	}
	s := &Session{
		ID:                newID(),
		Title:             req.Title,
		Cwd:               cwd,
		GitBranch:         resolveGitBranch(cwd),
		State:             "starting",
		CreatedAt:         time.Now().UTC().Format(time.RFC3339Nano),
		Cols:              req.Cols,
		Rows:              req.Rows,
		RunID:             req.RunID,
		NodeID:            req.NodeID,
		Role:              req.Role,
		WorktreeID:        req.WorktreeID,
		WorktreePort:      wtPort,
		PermissionProfile: resolvedProfile,
	}
	if !customCommand {
		s.Preset = normalizePresetName(req.Preset)
	}
	if s.Title == "" {
		s.Title = "Terminal"
	}
	h.db.Sessions[s.ID] = s
	unknown := map[string]any{"error": apiError{"UNKNOWN_RESULT", "Previous execution outcome must be inspected", false}}
	if e = h.record(req.RequestID, hash, 409, unknown); e != nil {
		delete(h.db.Sessions, s.ID)
		delete(h.db.Receipts, req.RequestID)
		fail(w, 500, "UNKNOWN_RESULT", "Could not persist command intent")
		return
	}
	if h.creating == nil {
		h.creating = make(map[string]bool)
	}
	h.creating[req.RequestID] = true
	defer delete(h.creating, req.RequestID)

	// Register the single-source terminalStream BEFORE spawning the OS PTY so
	// byte 0 of shell output (prompt, MOTD, OSC 7) is captured immediately.
	stream := newTerminalStream(h, s.ID, s.Cols, s.Rows, nil)
	h.registerTerminalStream(s.ID, stream)

	// Release h.mu while spawning the PTY and snapshotting initial git baseline
	// so pre-existing dirty files from other sessions never leak into this diff.
	h.mu.Unlock()
	var sum ptySessionSummary
	var launchErr error
	if h.ptyClient == nil {
		launchErr = errors.New("pty-host unavailable")
	} else {
		relayEnv := h.buildPTYRelayEnv(s.ID, "")
		sum, launchErr = h.ptyClient.Spawn(s.ID, req.Command, cwd, relayEnv, s.Cols, s.Rows)
	}
	if launchErr == nil {
		h.ensureSessionGitBaseline(s.ID, cwd)
	}
	h.mu.Lock()
	if launchErr != nil {
		s.State = "lost"
		_ = h.saveLocked()
		if dropped := h.takeTerminalStream(s.ID); dropped != nil {
			h.mu.Unlock()
			dropped.stop()
			dropped.wait()
			h.mu.Lock()
		}
		fail(w, 500, "UNKNOWN_RESULT", "Terminal launch failed; inspect sessions before retrying")
		return
	}
	s.PtyID = sum.PtyID
	if s.State != "exited" {
		s.State = "running"
	}
	if req.WorktreeID != "" {
		h.attachSessionToWorktree(req.WorktreeID, s.ID)
	}
	response := map[string]any{"session": s}
	if e = h.record(req.RequestID, hash, 201, response); e != nil {
		fail(w, 500, "UNKNOWN_RESULT", "Terminal started but receipt could not be saved")
		return
	}
	h.publishBusEvent(BusEvent{Type: "session.catalog_changed", SessionID: s.ID})
	writeJSON(w, 201, response)
}
func (h *Host) closeSession(w http.ResponseWriter, r *http.Request, id string) {
	var req struct {
		RequestID string `json:"requestId"`
	}
	if !decode(w, r, &req) {
		return
	}
	if !validRequestID(req.RequestID) {
		fail(w, 400, "INVALID_REQUEST", "requestId required")
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	hash, done := h.replay(w, req.RequestID, struct {
		Method, ID string
		Body       any
	}{"close", id, req})
	if done {
		return
	}
	if closingSession, ok := h.db.Sessions[id]; ok {
		closingInfo := sessionSnapshotInfo{
			id:        id,
			cwd:       closingSession.Cwd,
			agent:     closingSession.Agent,
			createdAt: parseSessionTimestamp(closingSession.CreatedAt),
		}
		// Record any files touched by the closing session before terminating its PTY
		// so sibling sessions sharing the same repo do not absorb its dirty files.
		h.mu.Unlock()
		h.recordClosedSessionAttribution(closingInfo)
		h.mu.Lock()
	}
	if closingSession, ok := h.db.Sessions[id]; ok {
		ptyID := closingSession.PtyID
		if ptyID != 0 && h.ptyClient != nil {
			h.mu.Unlock()
			err := h.ptyClient.Dispose(ptyID, 300)
			h.mu.Lock()
			if err != nil {
				fail(w, 500, "UNKNOWN_RESULT", "Could not stop session")
				return
			}
		}
		h.ptyMapMu.Lock()
		if ptyID != 0 {
			delete(h.ptyToSession, ptyID)
		}
		delete(h.sessionPIDs, id)
		delete(h.sessionFgPgids, id)
		h.ptyMapMu.Unlock()

		for _, v := range h.viewers[id] {
			v.stop()
		}
		delete(h.db.Sessions, id)
		h.cleanupClosedSessionDiffState(id)
		for wi := range h.db.Workspace.Workspaces {
			for ti := range h.db.Workspace.Workspaces[wi].Tabs {
				tab := &h.db.Workspace.Workspaces[wi].Tabs[ti]
				ids := []string{}
				for _, sid := range tab.SessionIDs {
					if sid != id {
						ids = append(ids, sid)
					}
				}
				tab.SessionIDs = ids
			}
		}
		h.db.Workspace.normalizeLayouts(h.db.Sessions)
		h.db.Workspace.Revision++
		delete(h.writers, id)
		delete(h.inputMu, id)
		delete(h.reviveMu, id)
		delete(h.alternates, id)
		delete(h.mouseTracking, id)
		delete(h.transcriptBacked, id)
		h.revokeSessionBusState(id)
		h.publishBusEvent(BusEvent{Type: "session.catalog_changed", SessionID: id})
		_ = os.Remove(filepath.Join(h.dir, "checkpoints", id+".s2"))
		stream := h.takeTerminalStream(id)
		if stream != nil {
			h.mu.Unlock()
			stream.stop()
			stream.wait()
			h.mu.Lock()
		}
		// A final in-flight ingest can still publish output until wait returns.
		h.clearSessionOutputState(id)
	}
	response := map[string]bool{"closed": true}
	if e := h.record(req.RequestID, hash, 200, response); e != nil {
		fail(w, 500, "UNKNOWN_RESULT", "Could not save close result")
		return
	}
	writeJSON(w, 200, response)
}
func (h *Host) captureSessionHistoryText(id string, n int) (string, bool, bool) {
	if n < 1 {
		n = 50000
	}
	if n > 50000 {
		n = 50000
	}
	stream := h.terminalStream(id)
	if stream == nil {
		return "", false, false
	}
	lines, truncated, inAlternate := stream.plainTextLines(n)
	text := strings.ToValidUTF8(strings.Join(lines, "\n"), "\uFFFD")
	return text, truncated, inAlternate
}

func (h *Host) history(w http.ResponseWriter, r *http.Request, id string) {
	n := 50000
	if value := r.URL.Query().Get("lines"); value != "" {
		var e error
		n, e = strconv.Atoi(value)
		if e != nil || n < 1 || n > 50000 {
			fail(w, 400, "INVALID_REQUEST", "Invalid history size")
			return
		}
	}
	h.mu.Lock()
	s, ok := h.db.Sessions[id]
	lost := ok && s.State == "lost"
	h.mu.Unlock()
	if !ok {
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
		return
	}
	if lost || h.terminalStream(id) == nil {
		fail(w, 503, "HOST_OFFLINE", "Session unavailable")
		return
	}
	text, truncated, _ := h.captureSessionHistoryText(id, n)
	writeJSON(w, 200, map[string]any{"text": text, "truncated": truncated})
}
func (h *Host) tailscaleAuthorize(w http.ResponseWriter, r *http.Request, peer tailscalePeerIdentity) {
	var input struct {
		ClientID    string `json:"clientId"`
		Name        string `json:"name"`
		DeviceModel string `json:"deviceModel,omitempty"`
		Platform    string `json:"platform,omitempty"`
		TokenSHA256 string `json:"tokenSHA256"`
	}
	if !decode(w, r, &input) {
		return
	}
	if peer.NodeID == "" || peer.UserID == 0 {
		fail(w, 403, "FORBIDDEN", "Missing verified Tailscale node identity")
		return
	}
	digest := sha256.Sum256([]byte(peer.NodeID))
	clientID := "tsnode-" + hex.EncodeToString(digest[:])
	headerMeta := clientMetadataFromRequest(r)
	meta := clientMetadata{
		Name:        sanitizeClientField(input.Name, 128),
		DeviceModel: sanitizeClientField(input.DeviceModel, 128),
		Platform:    sanitizePlatform(input.Platform),
	}.mergeFallback(headerMeta)
	name := meta.Name
	if name == "" {
		name = sanitizeClientField(peer.HostName, 128)
	}
	if name == "" {
		name = "Tailscale Device"
	}
	if err := writeApprovedAccessGrantWithMetadata(h.dir, clientID, clientID, name, input.TokenSHA256, h.db.HostID, peer, meta); err != nil {
		if errors.Is(err, errApprovalRequired) {
			fail(w, 403, "DEVICE_APPROVAL_REQUIRED", err.Error())
		} else if strings.Contains(err.Error(), "limit") {
			fail(w, 429, "RESOURCE_EXHAUSTED", err.Error())
		} else {
			fail(w, 400, "INVALID_REQUEST", err.Error())
		}
		return
	}
	_, pin, err := ensureTLS(h.dir)
	if err != nil {
		fail(w, 500, "UNKNOWN_RESULT", "Host certificate unavailable")
		return
	}
	writeJSON(w, 200, map[string]any{
		"protocolVersion":   1,
		"hostId":            h.db.HostID,
		"name":              h.name,
		"platform":          "macOS",
		"certificateSHA256": pin,
		"capabilities":      hostCapabilities(),
	})
}

func (h *Host) Pair(baseURL, pin string) (map[string]any, error) {
	raw := make([]byte, 32)
	if _, e := rand.Read(raw); e != nil {
		return nil, e
	}
	token := base64.RawURLEncoding.EncodeToString(raw)
	hash := sha256.Sum256([]byte(token))
	h.authMu.Lock()
	defer h.authMu.Unlock()
	if e := os.WriteFile(filepath.Join(h.dir, "token.sha256"), []byte(hex.EncodeToString(hash[:])), 0600); e != nil {
		return nil, e
	}
	h.tokenHash = hash
	h.tokenEnabled = true
	record := map[string]any{"baseURL": baseURL, "hostId": h.db.HostID, "certificateSHA256": pin, "token": token}
	return record, nil
}
