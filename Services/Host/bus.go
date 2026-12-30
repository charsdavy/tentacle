package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

const (
	relayPolicyAuto    = "workspace-auto"
	relayPolicyConfirm = "workspace-confirm"
	relayPolicyOff     = "off"

	defaultRelayMaxChainDepth = 8
	maxRelayMaxChainDepth     = 32

	maxMailboxMessagesPerSession = 100
	maxMailboxBytesPerSession    = 2 << 20
	maxMessageBodyBytes          = 32 * 1024
	maxAuditEntries              = 256
	relayRateLimitWindow         = 10 * time.Second
	relayRateLimitMaxPerWindow   = 2
	humanTypingGuardDuration     = 3 * time.Second
	hookActiveSuppressWindow     = 30 * time.Second
	maxBusEventSubscribers       = 64
	busSubscriberBufferSize      = 128
)

const (
	activityIdleShell         = "idle_shell"
	activityAgentBusy         = "agent_busy"
	activityAgentWaitingInput = "agent_waiting_input"
	activityExited            = "exited"
	activityLost              = "lost"
)

type RelaySettings struct {
	Policy        string `json:"policy"`
	MaxChainDepth int    `json:"maxChainDepth"`
}

func defaultRelaySettings() RelaySettings {
	return RelaySettings{
		Policy:        relayPolicyAuto,
		MaxChainDepth: defaultRelayMaxChainDepth,
	}
}

func normalizeRelaySettings(s RelaySettings) (RelaySettings, error) {
	if s.Policy == "" {
		s.Policy = relayPolicyAuto
	}
	switch s.Policy {
	case relayPolicyAuto, relayPolicyConfirm, relayPolicyOff:
	default:
		return RelaySettings{}, errors.New("policy must be workspace-auto, workspace-confirm, or off")
	}
	if s.MaxChainDepth == 0 {
		s.MaxChainDepth = defaultRelayMaxChainDepth
	}
	if s.MaxChainDepth < 1 || s.MaxChainDepth > maxRelayMaxChainDepth {
		return RelaySettings{}, fmt.Errorf("maxChainDepth must be between 1 and %d", maxRelayMaxChainDepth)
	}
	return s, nil
}

type TabSummary struct {
	Program       *ProgramActivity `json:"program,omitempty"`
	SessionID     string           `json:"sessionId"`
	WorkspaceID   string           `json:"workspaceId,omitempty"`
	TabID         string           `json:"tabId,omitempty"`
	TabName       string           `json:"tabName,omitempty"`
	Alias         string           `json:"alias,omitempty"`
	Title         string           `json:"title"`
	Cwd           string           `json:"cwd"`
	GitBranch     string           `json:"gitBranch,omitempty"`
	Agent         string           `json:"agent,omitempty"`
	LastAgent     string           `json:"lastAgent,omitempty"`
	State         string           `json:"state"`
	ActivityState string           `json:"activityState"`
	HookActive    bool             `json:"hookActive,omitempty"`
	LastOutputAt  string           `json:"lastOutputAt,omitempty"`
}

type TabMessage struct {
	ID            string `json:"id"`
	WorkspaceID   string `json:"workspaceId,omitempty"`
	FromSessionID string `json:"fromSessionId"`
	FromTitle     string `json:"fromTitle,omitempty"`
	ToSessionID   string `json:"toSessionId"`
	Kind          string `json:"kind"`
	Body          string `json:"body"`
	HandoffID     string `json:"handoffId,omitempty"`
	ReplyTo       string `json:"replyTo,omitempty"`
	CreatedAt     string `json:"createdAt"`
	AckedAt       string `json:"ackedAt,omitempty"`
}

type BusEvent struct {
	Seq         uint64 `json:"seq"`
	Type        string `json:"type"`
	Timestamp   string `json:"timestamp"`
	WorkspaceID string `json:"workspaceId,omitempty"`
	SessionID   string `json:"sessionId,omitempty"`
	HandoffID   string `json:"handoffId,omitempty"`
	Payload     any    `json:"payload,omitempty"`
}

type RelayAuditEntry struct {
	ID            string `json:"id"`
	Timestamp     string `json:"timestamp"`
	Action        string `json:"action"`
	HandoffID     string `json:"handoffId,omitempty"`
	FromSessionID string `json:"fromSessionId,omitempty"`
	ToSessionID   string `json:"toSessionId,omitempty"`
	TriggerSource string `json:"triggerSource,omitempty"`
	Detail        string `json:"detail,omitempty"`
}

type sessionActivityRecord struct {
	programs            map[string]ProgramActivity
	state               string
	hookActive          bool
	lastHookAt          time.Time
	lastHookEvent       string
	lastTurnMessage     string
	lastTranscriptPath  string
	lastHumanInputAt    time.Time
	lastAlertAt         time.Time
	lastTranscriptTurns int
	lastBusyAt          time.Time
	lastObservedDoneAt  time.Time
}

type busSubscriber struct {
	id          uint64
	workspaceID string
	sessionID   string
	fromSession string
	ch          chan BusEvent
	cursor      uint64
	overflow    chan struct{}
	closed      atomic.Bool
}

type sessionBus struct {
	programMu     sync.Mutex
	mu            sync.Mutex
	stateDir      string
	settings      RelaySettings
	aliases       map[string]string
	mailboxes     map[string][]TabMessage
	handoffs      map[string]*HandoffPacket
	audit         []RelayAuditEntry
	activity      map[string]*sessionActivityRecord
	rateWindow    map[string][]time.Time
	eventSeq      uint64
	subscribers   map[uint64]*busSubscriber
	nextSubID     uint64
	ipcTokenHash  map[string]string // sha256(token) -> sessionID
	sessionTokens map[string]string // sessionID -> raw token
	ipcSocketPath string
	ipcBinDir     string
	ipcListener   net.Listener
	ipcServer     *http.Server
	runs          map[string]*AgentRun
	boards        map[string]*RunBlackboard
	attention     map[string]*AttentionItem
	worktrees     map[string]*ManagedWorktree
}

type persistedBusState struct {
	Version       int                     `json:"version"`
	Aliases       map[string]string       `json:"aliases,omitempty"`
	Mailboxes     map[string][]TabMessage `json:"mailboxes,omitempty"`
	SessionTokens map[string]string       `json:"sessionTokens,omitempty"`
	Audit         []RelayAuditEntry       `json:"audit,omitempty"`
}

func newSessionBus(stateDir string) *sessionBus {
	b := &sessionBus{
		stateDir:      stateDir,
		settings:      defaultRelaySettings(),
		aliases:       map[string]string{},
		mailboxes:     map[string][]TabMessage{},
		handoffs:      map[string]*HandoffPacket{},
		activity:      map[string]*sessionActivityRecord{},
		rateWindow:    map[string][]time.Time{},
		subscribers:   map[uint64]*busSubscriber{},
		ipcTokenHash:  map[string]string{},
		sessionTokens: map[string]string{},
		runs:          map[string]*AgentRun{},
		boards:        map[string]*RunBlackboard{},
		attention:     map[string]*AttentionItem{},
		worktrees:     map[string]*ManagedWorktree{},
	}
	if loaded, err := readRelaySettings(stateDir); err == nil {
		b.settings = loaded
	}
	b.loadPersistedBusState(stateDir)
	b.loadPersistedHandoffs(stateDir)
	b.loadPersistedWorktrees(stateDir)
	b.loadPersistedRuns(stateDir)
	b.loadPersistedAttention(stateDir)
	return b
}

func (b *sessionBus) loadPersistedBusState(stateDir string) {
	if stateDir == "" {
		return
	}
	raw, err := os.ReadFile(filepath.Join(stateDir, "bus-state.json"))
	if err != nil {
		return
	}
	var snap persistedBusState
	if err := json.Unmarshal(raw, &snap); err != nil {
		return
	}
	if snap.Aliases != nil {
		b.aliases = snap.Aliases
	}
	if snap.Mailboxes != nil {
		b.mailboxes = snap.Mailboxes
	}
	if snap.SessionTokens != nil {
		for sid, tok := range snap.SessionTokens {
			if sid == "" || tok == "" {
				continue
			}
			b.sessionTokens[sid] = tok
			sum := sha256.Sum256([]byte(tok))
			b.ipcTokenHash[hex.EncodeToString(sum[:])] = sid
		}
	}
	if len(snap.Audit) > 0 {
		if len(snap.Audit) > maxAuditEntries {
			snap.Audit = snap.Audit[len(snap.Audit)-maxAuditEntries:]
		}
		b.audit = snap.Audit
	}
}

func (b *sessionBus) persistBusStateLocked() {
	if b.stateDir == "" {
		return
	}
	snap := persistedBusState{
		Version:       1,
		Aliases:       b.aliases,
		Mailboxes:     b.mailboxes,
		SessionTokens: b.sessionTokens,
		Audit:         b.audit,
	}
	_ = atomicJSON(filepath.Join(b.stateDir, "bus-state.json"), snap)
}

func readRelaySettings(stateDir string) (RelaySettings, error) {
	raw, err := os.ReadFile(filepath.Join(stateDir, "relay-settings.json"))
	if err != nil {
		if os.IsNotExist(err) {
			return defaultRelaySettings(), nil
		}
		return defaultRelaySettings(), err
	}
	var parsed RelaySettings
	if err := json.Unmarshal(raw, &parsed); err != nil {
		return defaultRelaySettings(), err
	}
	return normalizeRelaySettings(parsed)
}

func writeRelaySettings(stateDir string, s RelaySettings) error {
	norm, err := normalizeRelaySettings(s)
	if err != nil {
		return err
	}
	return atomicJSON(filepath.Join(stateDir, "relay-settings.json"), norm)
}

func (h *Host) relaySettings() RelaySettings {
	if h.bus == nil {
		return defaultRelaySettings()
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	return h.bus.settings
}

func (h *Host) setRelaySettings(next RelaySettings) (RelaySettings, error) {
	norm, err := normalizeRelaySettings(next)
	if err != nil {
		return RelaySettings{}, err
	}
	if err := writeRelaySettings(h.dir, norm); err != nil {
		return RelaySettings{}, err
	}
	if h.bus != nil {
		h.bus.mu.Lock()
		h.bus.settings = norm
		h.bus.mu.Unlock()
	}
	return norm, nil
}

func (h *Host) mintSessionIPCToken(sessionID string) string {
	if h.bus == nil || sessionID == "" {
		return ""
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	if existing := h.bus.sessionTokens[sessionID]; existing != "" {
		return existing
	}
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return ""
	}
	token := base64.RawURLEncoding.EncodeToString(raw)
	sum := sha256.Sum256([]byte(token))
	digest := hex.EncodeToString(sum[:])
	h.bus.sessionTokens[sessionID] = token
	h.bus.ipcTokenHash[digest] = sessionID
	h.bus.persistBusStateLocked()
	return token
}

func (h *Host) revokeSessionBusState(sessionID string) {
	if h.bus == nil || sessionID == "" {
		return
	}
	h.bus.mu.Lock()
	if token := h.bus.sessionTokens[sessionID]; token != "" {
		sum := sha256.Sum256([]byte(token))
		delete(h.bus.ipcTokenHash, hex.EncodeToString(sum[:]))
		delete(h.bus.sessionTokens, sessionID)
	}
	delete(h.bus.aliases, sessionID)
	delete(h.bus.mailboxes, sessionID)
	delete(h.bus.activity, sessionID)
	for key := range h.bus.rateWindow {
		if strings.HasPrefix(key, sessionID+":") || strings.HasSuffix(key, ":"+sessionID) {
			delete(h.bus.rateWindow, key)
		}
	}
	h.bus.persistBusStateLocked()
	h.bus.mu.Unlock()
}

func (h *Host) authenticateIPCToken(raw string) (string, bool) {
	if h.bus == nil || raw == "" {
		return "", false
	}
	sum := sha256.Sum256([]byte(raw))
	digest := hex.EncodeToString(sum[:])
	h.bus.mu.Lock()
	sessionID, ok := h.bus.ipcTokenHash[digest]
	h.bus.mu.Unlock()
	return sessionID, ok
}

func (h *Host) sessionLocationLocked(sessionID string) (workspaceID, tabID, tabName string) {
	for _, ws := range h.db.Workspace.Workspaces {
		for _, tab := range ws.Tabs {
			for _, sid := range tab.SessionIDs {
				if sid == sessionID {
					return ws.ID, tab.ID, tab.Name
				}
			}
		}
	}
	return "", "", ""
}

func (h *Host) sessionWorkspaceID(sessionID string) string {
	h.mu.Lock()
	defer h.mu.Unlock()
	wsID, _, _ := h.sessionLocationLocked(sessionID)
	return wsID
}

func (h *Host) sessionsShareWorkspace(a, b string) bool {
	if a == b {
		return true
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.db.Sessions[a] == nil || h.db.Sessions[b] == nil {
		return false
	}
	wsA, _, _ := h.sessionLocationLocked(a)
	wsB, _, _ := h.sessionLocationLocked(b)
	// Sessions not yet assigned to a workspace share the implicit default workspace.
	return wsA == wsB
}

func (h *Host) listWorkspaceTabs(workspaceID string, includeAll bool) []TabSummary {
	h.mu.Lock()
	ordered := orderedSessions(h.db.Sessions)
	type loc struct {
		wsID, tabID, tabName string
	}
	locs := make(map[string]loc, len(ordered))
	for _, s := range ordered {
		wsID, tabID, tabName := h.sessionLocationLocked(s.ID)
		locs[s.ID] = loc{wsID, tabID, tabName}
	}
	h.mu.Unlock()

	h.outputMu.Lock()
	lastOut := make(map[string]time.Time, len(ordered))
	for _, s := range ordered {
		lastOut[s.ID] = h.lastOutputAt[s.ID]
	}
	h.outputMu.Unlock()

	var aliases map[string]string
	programs := map[string]*ProgramActivity{}
	activitySnap := map[string]struct {
		state      string
		hookActive bool
	}{}
	if h.bus != nil {
		h.bus.mu.Lock()
		aliases = make(map[string]string, len(h.bus.aliases))
		for k, v := range h.bus.aliases {
			aliases[k] = v
		}
		for sid, rec := range h.bus.activity {
			programs[sid] = rec.currentProgram()
			activitySnap[sid] = struct {
				state      string
				hookActive bool
			}{state: rec.state, hookActive: rec.hookActive}
		}
		h.bus.mu.Unlock()
	}

	result := make([]TabSummary, 0, len(ordered))
	for _, s := range ordered {
		l := locs[s.ID]
		if !includeAll && l.wsID != workspaceID {
			continue
		}
		act := activitySnap[s.ID]
		actState := act.state
		if actState == "" {
			actState = deriveDefaultActivityState(s)
		}
		item := TabSummary{
			Program:       programs[s.ID],
			SessionID:     s.ID,
			WorkspaceID:   l.wsID,
			TabID:         l.tabID,
			TabName:       l.tabName,
			Alias:         aliases[s.ID],
			Title:         s.Title,
			Cwd:           s.Cwd,
			GitBranch:     s.GitBranch,
			Agent:         s.Agent,
			LastAgent:     s.LastAgent,
			State:         s.State,
			ActivityState: actState,
			HookActive:    act.hookActive,
		}
		if at := lastOut[s.ID]; !at.IsZero() {
			item.LastOutputAt = at.Format(time.RFC3339Nano)
		}
		result = append(result, item)
	}
	return result
}

func deriveDefaultActivityState(s Session) string {
	switch s.State {
	case "exited":
		return activityExited
	case "lost":
		return activityLost
	case "dormant":
		return activityIdleShell
	}
	if s.Agent != "" {
		return activityAgentBusy
	}
	return activityIdleShell
}

func normalizeTabAlias(raw string) (string, error) {
	trimmed := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(raw), "@"))
	if trimmed == "" || len(trimmed) > 32 {
		return "", errors.New("alias must be 1..32 characters")
	}
	for _, r := range trimmed {
		valid := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_'
		if !valid {
			return "", errors.New("alias may only contain letters, digits, '-' or '_'")
		}
	}
	return strings.ToLower(trimmed), nil
}

func (h *Host) setSessionAlias(sessionID, rawAlias string) (string, error) {
	alias, err := normalizeTabAlias(rawAlias)
	if err != nil {
		return "", err
	}
	wsID := h.sessionWorkspaceID(sessionID)
	tabs := h.listWorkspaceTabs(wsID, false)
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	for _, tab := range tabs {
		if tab.SessionID != sessionID && strings.EqualFold(h.bus.aliases[tab.SessionID], alias) {
			delete(h.bus.aliases, tab.SessionID)
		}
	}
	h.bus.aliases[sessionID] = alias
	h.bus.persistBusStateLocked()
	return alias, nil
}

// resolveSessionTarget resolves a session reference (exact ID, >=6-char ID prefix,
// @alias, tab name, or session title) within the given workspace.
func (h *Host) resolveSessionTarget(workspaceID, ref string) (TabSummary, error) {
	trimmed := strings.TrimSpace(ref)
	if trimmed == "" {
		return TabSummary{}, errors.New("target session reference required")
	}
	tabs := h.listWorkspaceTabs(workspaceID, false)
	clean := strings.TrimPrefix(trimmed, "@")
	lower := strings.ToLower(clean)

	// 1. Exact session ID match.
	for _, tab := range tabs {
		if tab.SessionID == trimmed || tab.SessionID == clean {
			return tab, nil
		}
	}
	// 2. Exact alias match.
	for _, tab := range tabs {
		if tab.Alias != "" && strings.ToLower(tab.Alias) == lower {
			return tab, nil
		}
	}
	// 3. Unique session ID prefix (>= 6 chars).
	if len(clean) >= 6 {
		var matches []TabSummary
		for _, tab := range tabs {
			if strings.HasPrefix(strings.ToLower(tab.SessionID), lower) {
				matches = append(matches, tab)
			}
		}
		if len(matches) == 1 {
			return matches[0], nil
		}
		if len(matches) > 1 {
			return TabSummary{}, fmt.Errorf("ambiguous session prefix %q", ref)
		}
	}
	// 4. Case-insensitive tab name or session title match.
	var nameMatches []TabSummary
	for _, tab := range tabs {
		if strings.ToLower(tab.TabName) == lower || strings.ToLower(tab.Title) == lower {
			nameMatches = append(nameMatches, tab)
		}
	}
	if len(nameMatches) == 1 {
		return nameMatches[0], nil
	}
	if len(nameMatches) > 1 {
		return TabSummary{}, fmt.Errorf("ambiguous tab title %q; use session ID or set an alias", ref)
	}
	return TabSummary{}, fmt.Errorf("target tab %q not found in workspace", ref)
}

func (h *Host) publishBusEvent(ev BusEvent) {
	if h.bus == nil {
		return
	}
	if ev.Timestamp == "" {
		ev.Timestamp = time.Now().UTC().Format(time.RFC3339Nano)
	}
	h.bus.mu.Lock()
	h.bus.eventSeq++
	ev.Seq = h.bus.eventSeq
	// Serialize nonblocking delivery with sequence allocation, including concurrent publishers.
	defer h.bus.mu.Unlock()
	for _, sub := range h.bus.subscribers {
		if sub.closed.Load() {
			continue
		}
		if sub.workspaceID != "" && ev.WorkspaceID != "" && sub.workspaceID != ev.WorkspaceID {
			continue
		}
		if sub.sessionID != "" && ev.SessionID != "" && sub.sessionID != ev.SessionID {
			continue
		}
		select {
		case sub.ch <- ev:
		default:
			select {
			case sub.overflow <- struct{}{}:
			default:
			}
		}
	}
}

func (h *Host) subscribeBusEvents(workspaceID, sessionID, fromSession string) (*busSubscriber, func(), error) {
	if h.bus == nil {
		return nil, nil, errors.New("session bus unavailable")
	}
	h.bus.mu.Lock()
	if len(h.bus.subscribers) >= maxBusEventSubscribers {
		h.bus.mu.Unlock()
		return nil, nil, errors.New("too many active event subscribers")
	}
	h.bus.nextSubID++
	sub := &busSubscriber{
		id:          h.bus.nextSubID,
		workspaceID: workspaceID,
		sessionID:   sessionID,
		fromSession: fromSession,
		ch:          make(chan BusEvent, busSubscriberBufferSize),
		cursor:      h.bus.eventSeq,
		overflow:    make(chan struct{}, 1),
	}
	h.bus.subscribers[sub.id] = sub
	h.bus.mu.Unlock()

	unsub := func() {
		if sub.closed.Swap(true) {
			return
		}
		h.bus.mu.Lock()
		delete(h.bus.subscribers, sub.id)
		h.bus.mu.Unlock()
	}
	return sub, unsub, nil
}

func (h *Host) hasActiveIPCWaiter(sessionID string) bool {
	if h.bus == nil || sessionID == "" {
		return false
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	for _, sub := range h.bus.subscribers {
		if !sub.closed.Load() && sub.sessionID == sessionID {
			return true
		}
	}
	return false
}

func (h *Host) recordAudit(entry RelayAuditEntry) {
	if h.bus == nil {
		return
	}
	if entry.ID == "" {
		entry.ID = "aud_" + strings.ReplaceAll(newID(), "-", "")[:12]
	}
	if entry.Timestamp == "" {
		entry.Timestamp = time.Now().UTC().Format(time.RFC3339Nano)
	}
	h.bus.mu.Lock()
	h.bus.audit = append(h.bus.audit, entry)
	if len(h.bus.audit) > maxAuditEntries {
		h.bus.audit = append([]RelayAuditEntry(nil), h.bus.audit[len(h.bus.audit)-maxAuditEntries:]...)
	}
	h.bus.persistBusStateLocked()
	h.bus.mu.Unlock()
	h.publishBusEvent(BusEvent{
		Type:      "relay.audit",
		SessionID: entry.ToSessionID,
		HandoffID: entry.HandoffID,
		Payload:   entry,
	})
}

func (h *Host) recentAuditEntries(limit int) []RelayAuditEntry {
	if h.bus == nil {
		return nil
	}
	if limit <= 0 || limit > maxAuditEntries {
		limit = 50
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	n := len(h.bus.audit)
	if n == 0 {
		return []RelayAuditEntry{}
	}
	start := n - limit
	if start < 0 {
		start = 0
	}
	out := make([]RelayAuditEntry, n-start)
	copy(out, h.bus.audit[start:])
	return out
}

func (h *Host) sendTabMessage(fromSessionID, toSessionID, kind, body, handoffID, replyTo string) (TabMessage, error) {
	if h.bus == nil {
		return TabMessage{}, errors.New("session bus unavailable")
	}
	body = strings.TrimSpace(body)
	if body == "" {
		return TabMessage{}, errors.New("message body is required")
	}
	if len(body) > maxMessageBodyBytes {
		return TabMessage{}, fmt.Errorf("message body exceeds %d bytes", maxMessageBodyBytes)
	}
	if kind == "" {
		kind = "text"
	}
	switch kind {
	case "text", "handoff", "question", "reply", "signal":
	default:
		return TabMessage{}, errors.New("invalid message kind")
	}

	h.mu.Lock()
	target := h.db.Sessions[toSessionID]
	var fromTitle string
	if fromSessionID != "" {
		if from := h.db.Sessions[fromSessionID]; from != nil {
			fromTitle = from.Title
		}
	}
	wsTo, _, _ := h.sessionLocationLocked(toSessionID)
	wsFrom := wsTo
	if fromSessionID != "" {
		wsFrom, _, _ = h.sessionLocationLocked(fromSessionID)
	}
	h.mu.Unlock()

	if target == nil {
		return TabMessage{}, errors.New("target session not found")
	}
	if fromSessionID != "" && wsFrom != wsTo {
		return TabMessage{}, errors.New("target session is in a different workspace")
	}

	msg := TabMessage{
		ID:            "msg_" + strings.ReplaceAll(newID(), "-", "")[:12],
		WorkspaceID:   wsTo,
		FromSessionID: fromSessionID,
		FromTitle:     fromTitle,
		ToSessionID:   toSessionID,
		Kind:          kind,
		Body:          body,
		HandoffID:     handoffID,
		ReplyTo:       replyTo,
		CreatedAt:     time.Now().UTC().Format(time.RFC3339Nano),
	}

	h.bus.mu.Lock()
	box := append(h.bus.mailboxes[toSessionID], msg)
	// Enforce count and byte caps.
	if len(box) > maxMailboxMessagesPerSession {
		box = append([]TabMessage(nil), box[len(box)-maxMailboxMessagesPerSession:]...)
	}
	for mailboxByteSize(box) > maxMailboxBytesPerSession && len(box) > 1 {
		box = box[1:]
	}
	h.bus.mailboxes[toSessionID] = box
	h.bus.persistBusStateLocked()
	h.bus.mu.Unlock()

	h.publishBusEvent(BusEvent{
		Type:        "message.received",
		WorkspaceID: wsTo,
		SessionID:   toSessionID,
		HandoffID:   handoffID,
		Payload:     msg,
	})
	return msg, nil
}

func mailboxByteSize(msgs []TabMessage) int {
	total := 0
	for _, m := range msgs {
		total += len(m.Body) + len(m.ID) + len(m.FromSessionID) + len(m.ToSessionID) + 128
	}
	return total
}

func (h *Host) listTabMessages(sessionID string, unackedOnly bool) []TabMessage {
	if h.bus == nil {
		return []TabMessage{}
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	src := h.bus.mailboxes[sessionID]
	out := make([]TabMessage, 0, len(src))
	for _, m := range src {
		if unackedOnly && m.AckedAt != "" {
			continue
		}
		out = append(out, m)
	}
	return out
}

func (h *Host) ackTabMessage(sessionID, msgID string) (TabMessage, bool) {
	if h.bus == nil {
		return TabMessage{}, false
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	box := h.bus.mailboxes[sessionID]
	for i := range box {
		if box[i].ID == msgID {
			if box[i].AckedAt == "" {
				box[i].AckedAt = time.Now().UTC().Format(time.RFC3339Nano)
				h.bus.persistBusStateLocked()
			}
			return box[i], true
		}
	}
	return TabMessage{}, false
}

func (h *Host) noteHumanInput(sessionID string) {
	if h.bus == nil || sessionID == "" {
		return
	}
	h.bus.mu.Lock()
	rec := h.bus.ensureActivityLocked(sessionID)
	rec.lastHumanInputAt = time.Now()
	h.bus.mu.Unlock()
}

func (b *sessionBus) ensureActivityLocked(sessionID string) *sessionActivityRecord {
	rec := b.activity[sessionID]
	if rec == nil {
		rec = &sessionActivityRecord{}
		b.activity[sessionID] = rec
	}
	return rec
}

func (h *Host) checkAutoDeliveryRateLimit(fromSession, toSession string) bool {
	if h.bus == nil {
		return true
	}
	key := fromSession + ":" + toSession
	now := time.Now()
	cutoff := now.Add(-relayRateLimitWindow)

	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	list := h.bus.rateWindow[key]
	kept := list[:0]
	for _, t := range list {
		if t.After(cutoff) {
			kept = append(kept, t)
		}
	}
	if len(kept) >= relayRateLimitMaxPerWindow {
		h.bus.rateWindow[key] = kept
		return false
	}
	kept = append(kept, now)
	h.bus.rateWindow[key] = kept
	return true
}

func (h *Host) buildPTYRelayEnv(sessionID, incomingHandoffID string) map[string]string {
	if h.bus == nil {
		return nil
	}
	settings := h.relaySettings()
	if settings.Policy == relayPolicyOff {
		return nil
	}
	h.bus.mu.Lock()
	sockPath := h.bus.ipcSocketPath
	binDir := h.bus.ipcBinDir
	h.bus.mu.Unlock()
	if sockPath == "" {
		return nil
	}
	token := h.mintSessionIPCToken(sessionID)
	if token == "" {
		return nil
	}
	h.mu.Lock()
	wsID, _, _ := h.sessionLocationLocked(sessionID)
	var runID, nodeID, role, wtID string
	var wtPort int
	if s := h.db.Sessions[sessionID]; s != nil {
		runID = s.RunID
		nodeID = s.NodeID
		role = s.Role
		wtID = s.WorktreeID
		wtPort = s.WorktreePort
	}
	h.mu.Unlock()

	env := map[string]string{
		"TENTACLE_SESSION_ID": sessionID,
		"TENTACLE_IPC_SOCKET": sockPath,
		"TENTACLE_IPC_TOKEN":  token,
	}
	if wsID != "" {
		env["TENTACLE_WORKSPACE_ID"] = wsID
	}
	if incomingHandoffID != "" {
		env["TENTACLE_INCOMING_HANDOFF"] = incomingHandoffID
	}
	if runID != "" {
		env["TENTACLE_RUN_ID"] = runID
	}
	if nodeID != "" {
		env["TENTACLE_NODE_ID"] = nodeID
	}
	if role != "" {
		env["TENTACLE_ROLE"] = role
	}
	if wtID != "" {
		env["TENTACLE_WORKTREE_ID"] = wtID
		if wt := h.getWorktreeSnapshot(wtID); wt != nil {
			env["TENTACLE_WORKTREE_INDEX"] = fmt.Sprintf("%d", wt.SlotIndex)
			if wt.Port > 0 {
				env["TENTACLE_PORT"] = fmt.Sprintf("%d", wt.Port)
			}
		} else if wtPort > 0 {
			env["TENTACLE_PORT"] = fmt.Sprintf("%d", wtPort)
		}
	}
	if binDir != "" {
		existingPath := os.Getenv("PATH")
		if existingPath == "" {
			env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + binDir
		} else if !strings.Contains(":"+existingPath+":", ":"+binDir+":") {
			env["PATH"] = existingPath + ":" + binDir
		}
	}
	return env
}

// REST handlers for /v1/relay/settings, /v1/sessions/{id}/messages, /v1/relay/audit.

func (h *Host) relaySettingsHandler(w http.ResponseWriter, r *http.Request) {
	if r.Method == "GET" {
		writeJSON(w, 200, h.relaySettings())
		return
	}
	var req RelaySettings
	if !decode(w, r, &req) {
		return
	}
	updated, err := h.setRelaySettings(req)
	if err != nil {
		fail(w, 400, "INVALID_REQUEST", err.Error())
		return
	}
	writeJSON(w, 200, updated)
}

func (h *Host) sessionMessagesHandler(w http.ResponseWriter, r *http.Request, sessionID string) {
	h.mu.Lock()
	_, exists := h.db.Sessions[sessionID]
	h.mu.Unlock()
	if !exists {
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
		return
	}
	if r.Method == "GET" {
		unackedOnly := r.URL.Query().Get("unacked") == "1" || r.URL.Query().Get("unacked") == "true"
		msgs := h.listTabMessages(sessionID, unackedOnly)
		writeJSON(w, 200, map[string]any{"messages": msgs})
		return
	}
	if r.Method == "POST" {
		var req struct {
			FromSessionID string `json:"fromSessionId"`
			Kind          string `json:"kind"`
			Body          string `json:"body"`
			HandoffID     string `json:"handoffId"`
			ReplyTo       string `json:"replyTo"`
		}
		if !decode(w, r, &req) {
			return
		}
		msg, err := h.sendTabMessage(req.FromSessionID, sessionID, req.Kind, req.Body, req.HandoffID, req.ReplyTo)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 201, map[string]any{"message": msg})
		return
	}
	fail(w, 405, "INVALID_REQUEST", "Method not allowed")
}

func (h *Host) sessionMessageAckHandler(w http.ResponseWriter, r *http.Request, sessionID, msgID string) {
	msg, ok := h.ackTabMessage(sessionID, msgID)
	if !ok {
		fail(w, 404, "NOT_FOUND", "Message not found")
		return
	}
	writeJSON(w, 200, map[string]any{"message": msg})
}

func (h *Host) relayTabsHandler(w http.ResponseWriter, r *http.Request) {
	wsID := strings.TrimSpace(r.URL.Query().Get("workspaceId"))
	includeAll := r.URL.Query().Get("all") == "1" || wsID == ""
	tabs := h.listWorkspaceTabs(wsID, includeAll)
	writeJSON(w, 200, map[string]any{"tabs": tabs})
}

func (h *Host) relayAuditHandler(w http.ResponseWriter, r *http.Request) {
	entries := h.recentAuditEntries(100)
	sort.SliceStable(entries, func(i, j int) bool {
		return entries[i].Timestamp > entries[j].Timestamp
	})
	writeJSON(w, 200, map[string]any{"entries": entries})
}
