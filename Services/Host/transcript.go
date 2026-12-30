package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	maxTranscriptCacheEntries       = 2
	maxTranscriptCacheBytes   int64 = 64 << 20
	maxTranscriptTotalBytes   int64 = 32 << 20
	maxTranscriptLineBytes          = 16 << 20
	maxTranscriptToolBytes          = 2 << 20
	maxTranscriptPageBytes    int64 = 4 << 20
	maxTranscriptToolsPerTurn       = 4096
	maxTerminalHistoryBytes         = 8 << 20
)

type transcriptToolCall struct {
	CallID          string `json:"callId,omitempty"`
	Name            string `json:"name"`
	Summary         string `json:"summary"`
	Detail          string `json:"detail,omitempty"`
	DetailTruncated bool   `json:"detailTruncated,omitempty"`
	Diff            string `json:"diff,omitempty"`
	Output          string `json:"output,omitempty"`
	OutputTruncated bool   `json:"outputTruncated,omitempty"`
}

type transcriptTurn struct {
	ID        string               `json:"id"`
	Role      string               `json:"role"`
	Timestamp string               `json:"timestamp,omitempty"`
	Text      string               `json:"text"`
	Tools     []transcriptToolCall `json:"tools,omitempty"`
}

type sessionTranscriptResponse struct {
	Source                     string           `json:"source"`
	Agent                      string           `json:"agent,omitempty"`
	Turns                      []transcriptTurn `json:"turns"`
	TerminalHistory            string           `json:"terminalHistory"`
	TerminalHistorySynthesized bool             `json:"terminalHistorySynthesized,omitempty"`
	Truncated                  bool             `json:"truncated"`
	TerminalHistoryTruncated   bool             `json:"terminalHistoryTruncated,omitempty"`
	HasMore                    bool             `json:"hasMore"`
	NextBefore                 *int             `json:"nextBefore,omitempty"`
	TotalTurns                 int              `json:"totalTurns"`
	AlternateScreen            bool             `json:"alternateScreen,omitempty"`
}

type transcriptCacheEntry struct {
	size      int64
	modTime   time.Time
	path      string
	bytes     int64
	lastUsed  time.Time
	turns     []transcriptTurn
	truncated bool
}

type transcriptParseCall struct {
	done      chan struct{}
	turns     []transcriptTurn
	truncated bool
}

type transcriptToolRef struct {
	turnID string
	tool   int
}

// transcriptBuilder keeps the complete parsed transcript within a bounded
// memory budget. Older turns are trimmed first as tool payloads, then as whole
// turns, so a pathological transcript cannot grow the Host without limit.
type transcriptBuilder struct {
	turns     []transcriptTurn
	index     map[string]int
	bytes     int64
	maxBytes  int64
	truncated bool
}

func newTranscriptBuilder(maxBytes int64) *transcriptBuilder {
	return &transcriptBuilder{
		index:    map[string]int{},
		maxBytes: maxBytes,
	}
}

func (b *transcriptBuilder) appendTurn(turn transcriptTurn) string {
	if len(turn.Tools) > maxTranscriptToolsPerTurn {
		turn.Tools = turn.Tools[:maxTranscriptToolsPerTurn]
		b.truncated = true
	}
	if turn.ID == "" {
		turn.ID = fmt.Sprintf("turn-%d", len(b.turns))
	}
	if _, exists := b.index[turn.ID]; exists {
		base := turn.ID
		for suffix := 2; ; suffix++ {
			candidate := fmt.Sprintf("%s-%d", base, suffix)
			if _, exists := b.index[candidate]; !exists {
				turn.ID = candidate
				break
			}
		}
	}
	b.index[turn.ID] = len(b.turns)
	b.turns = append(b.turns, turn)
	b.bytes += transcriptTurnBytes(turn)
	b.enforceBudget()
	return turn.ID
}

func (b *transcriptBuilder) last() *transcriptTurn {
	if len(b.turns) == 0 {
		return nil
	}
	return &b.turns[len(b.turns)-1]
}

func (b *transcriptBuilder) appendTextToLast(text string) {
	if text == "" || len(b.turns) == 0 {
		return
	}
	last := &b.turns[len(b.turns)-1]
	if last.Text != "" {
		last.Text += "\n\n"
		b.bytes += 2
	}
	last.Text += text
	b.bytes += int64(len(text))
	if len(last.Text) > maxTranscriptToolBytes {
		before := len(last.Text)
		last.Text = truncateTranscriptText(last.Text, maxTranscriptToolBytes, "\n... [truncated]")
		b.bytes += int64(len(last.Text) - before)
		b.truncated = true
	}
	b.enforceBudget()
}

func (b *transcriptBuilder) appendToolsToLast(tools []transcriptToolCall) []transcriptToolRef {
	if len(tools) == 0 || len(b.turns) == 0 {
		return nil
	}
	last := &b.turns[len(b.turns)-1]
	base := len(last.Tools)
	allowed := len(tools)
	if base+allowed > maxTranscriptToolsPerTurn {
		allowed = maxTranscriptToolsPerTurn - base
		if allowed < 0 {
			allowed = 0
		}
		b.truncated = true
	}
	appended := tools[:allowed]
	last.Tools = append(last.Tools, appended...)
	for _, tool := range appended {
		b.bytes += transcriptToolCallBytes(tool) + 64
	}
	refs := make([]transcriptToolRef, len(tools))
	for index := range appended {
		refs[index] = transcriptToolRef{turnID: last.ID, tool: base + index}
	}
	b.enforceBudget()
	return refs
}

func (b *transcriptBuilder) setLastTimestamp(timestamp string) {
	if timestamp == "" || len(b.turns) == 0 {
		return
	}
	b.turns[len(b.turns)-1].Timestamp = timestamp
}

func (b *transcriptBuilder) attach(ref transcriptToolRef, output string, sourceTruncated bool) bool {
	index, ok := b.index[ref.turnID]
	if !ok || index < 0 || index >= len(b.turns) ||
		ref.tool < 0 || ref.tool >= len(b.turns[index].Tools) {
		return false
	}
	tool := &b.turns[index].Tools[ref.tool]
	before := transcriptToolCallBytes(*tool)
	attachTranscriptToolOutput(tool, output, sourceTruncated)
	b.bytes += transcriptToolCallBytes(*tool) - before
	b.enforceBudget()
	return true
}

func (b *transcriptBuilder) enforceBudget() {
	if b.maxBytes <= 0 {
		return
	}
	slack := b.maxBytes / 8
	if slack > int64(maxTranscriptToolBytes) {
		slack = int64(maxTranscriptToolBytes)
	}
	if b.bytes <= b.maxBytes+slack {
		return
	}

	for index := range b.turns {
		if b.bytes <= b.maxBytes {
			return
		}
		for toolIndex := range b.turns[index].Tools {
			tool := &b.turns[index].Tools[toolIndex]
			removed := int64(len(tool.Detail) + len(tool.Diff) + len(tool.Output))
			if removed == 0 {
				continue
			}
			tool.Detail = ""
			tool.Diff = ""
			tool.Output = ""
			tool.DetailTruncated = true
			tool.OutputTruncated = true
			b.bytes -= removed
			b.truncated = true
			if b.bytes <= b.maxBytes {
				return
			}
		}
	}

	total := int64(0)
	keepFrom := len(b.turns)
	for index := len(b.turns) - 1; index >= 0; index-- {
		size := transcriptTurnBytes(b.turns[index])
		if total > 0 && total+size > b.maxBytes {
			break
		}
		total += size
		keepFrom = index
	}
	if keepFrom <= 0 {
		return
	}
	b.turns = append([]transcriptTurn(nil), b.turns[keepFrom:]...)
	b.bytes = transcriptTurnsBytes(b.turns)
	b.truncated = true
	b.index = make(map[string]int, len(b.turns))
	for index, turn := range b.turns {
		b.index[turn.ID] = index
	}
}

func (h *Host) sessionTranscript(w http.ResponseWriter, r *http.Request, id string) {
	limit := 0
	if raw := strings.TrimSpace(r.URL.Query().Get("turns")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 0 {
			fail(w, 400, "INVALID_REQUEST", "Invalid transcript turn limit")
			return
		}
		limit = n
	}

	var before *int
	if raw := strings.TrimSpace(r.URL.Query().Get("before")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 0 {
			fail(w, 400, "INVALID_REQUEST", "Invalid transcript cursor")
			return
		}
		before = &n
	}

	target, siblings, ok := h.snapshotSessionWithSiblings(id)
	if !ok {
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
		return
	}
	if target.agent == "" {
		target.agent = target.lastAgent
	}

	// Older pages are transport-only: the raw terminal history is already
	// delivered with the first page and clients discard it for paged requests.
	// Capturing 50k lines on every page otherwise multiplies both CPU and peak
	// memory by the number of pages requested.
	var historyText string
	var historyTruncated bool
	var alternateScreen bool
	if before == nil {
		historyText, historyTruncated, alternateScreen = h.captureSessionHistoryText(id, 50000)
		var capped bool
		historyText, capped = boundTerminalHistory(historyText, maxTerminalHistoryBytes)
		historyTruncated = historyTruncated || capped
	}

	var turns []transcriptTurn
	source := "terminal"
	fileTruncated := false

	agentLower := strings.ToLower(target.agent)
	transcriptPath := ""
	if target.cwd != "" && isTranscriptAgent(agentLower) {
		homeDir := h.homeDirOverride
		if homeDir == "" {
			homeDir, _ = os.UserHomeDir()
		}
		repoRoot := resolveGitRepoRoot(r.Context(), target.cwd)
		transcriptPath = h.resolveSessionTranscript(target, siblings, homeDir, historyText, repoRoot)
	}
	// Agent panes clear their live identity when the process exits. The bound
	// transcript still owns the complete conversation, so keep reading it based
	// on the binding path instead of falling back to the bounded tmux scrollback.
	if transcriptPath == "" {
		if bound := h.boundTranscriptForSession(id); bound != "" {
			if boundAgent := transcriptAgentFromPath(bound); boundAgent != "" {
				if info, err := os.Stat(bound); err == nil && !info.IsDir() && info.Size() > 0 {
					agentLower = boundAgent
					transcriptPath = bound
				}
			}
		}
	}
	if transcriptPath != "" {
		parsedTurns, parsedTruncated := h.cachedSessionTranscript(agentLower, transcriptPath, target.cwd)
		if len(parsedTurns) > 0 {
			turns = parsedTurns
			source = agentLower
			fileTruncated = parsedTruncated
		}
	}

	if turns == nil {
		turns = []transcriptTurn{}
	}

	// tmux discards alternate-screen scrollback, so a full-screen agent leaves
	// only the visible viewport in capture-pane. The agent transcript still has
	// the complete conversation, so use it as the raw-history source instead of
	// presenting a truncated screen as if it were the whole session.
	historySynthesized := false
	if before == nil && alternateScreen && source != "terminal" && len(turns) > 0 {
		var capped bool
		historyText, capped = formatTranscriptTurnsAsTextBounded(turns, maxTerminalHistoryBytes)
		historyTruncated = fileTruncated || capped
		historySynthesized = true
	}

	page, hasMore, nextBefore, pageTruncated := paginateTranscriptPage(
		turns,
		before,
		limit,
		maxTranscriptPageBytes,
	)
	if page == nil {
		page = []transcriptTurn{}
	}
	writeJSON(w, 200, sessionTranscriptResponse{
		Source:                     source,
		Agent:                      transcriptAgentForResponse(target.agent, source),
		Turns:                      page,
		TerminalHistory:            historyText,
		TerminalHistorySynthesized: historySynthesized,
		Truncated:                  fileTruncated || pageTruncated,
		TerminalHistoryTruncated:   historyTruncated,
		HasMore:                    hasMore,
		NextBefore:                 nextBefore,
		TotalTurns:                 len(turns),
		AlternateScreen:            alternateScreen,
	})
}

func transcriptAgentForResponse(liveAgent, source string) string {
	if strings.TrimSpace(liveAgent) != "" {
		return liveAgent
	}
	if isTranscriptAgent(strings.ToLower(source)) {
		return source
	}
	return ""
}

func formatTranscriptTurnsAsText(turns []transcriptTurn) string {
	text, _ := formatTranscriptTurnsAsTextBounded(turns, 0)
	return text
}

// terminalScrollbackSeedText renders the session's agent conversation for the
// live terminal's scrollback. tmux keeps no alternate-screen history, so a TUI
// pane would otherwise replay only its visible viewport. The full-history sheet
// already renders the same transcript; seeding the terminal with it keeps both
// surfaces from disagreeing about what the session contains.
func (h *Host) terminalScrollbackSeedText(id string, maxBytes int) (string, bool) {
	target, siblings, ok := h.snapshotSessionWithSiblings(id)
	if !ok {
		return "", false
	}
	if target.agent == "" {
		target.agent = target.lastAgent
	}
	agentLower := strings.ToLower(target.agent)
	transcriptPath := ""
	if target.cwd != "" && isTranscriptAgent(agentLower) {
		homeDir := h.homeDirOverride
		if homeDir == "" {
			homeDir, _ = os.UserHomeDir()
		}
		repoRoot := resolveGitRepoRoot(context.Background(), target.cwd)
		transcriptPath = h.resolveSessionTranscript(
			target,
			siblings,
			homeDir,
			h.capturePaneTextForCorrelation(id),
			repoRoot,
		)
	}
	if transcriptPath == "" {
		if bound := h.boundTranscriptForSession(id); bound != "" {
			if boundAgent := transcriptAgentFromPath(bound); boundAgent != "" {
				if info, err := os.Stat(bound); err == nil && !info.IsDir() && info.Size() > 0 {
					agentLower = boundAgent
					transcriptPath = bound
				}
			}
		}
	}
	if transcriptPath == "" {
		return "", false
	}
	turns, _ := h.cachedSessionTranscript(agentLower, transcriptPath, target.cwd)
	if len(turns) == 0 {
		return "", false
	}
	turns = transcriptTurnsTailWithinBudget(turns, int64(maxBytes))
	text, _ := formatTranscriptTurnsAsTextBounded(turns, 0)
	text = strings.TrimSpace(text)
	if text == "" {
		return "", false
	}
	h.mu.Lock()
	if h.transcriptBacked == nil {
		h.transcriptBacked = map[string]bool{}
	}
	h.transcriptBacked[id] = true
	h.mu.Unlock()
	return text, true
}

func (h *Host) transcriptBackedHistory(id string) bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.transcriptBacked[id]
}

func transcriptTurnsTailWithinBudget(turns []transcriptTurn, maxBytes int64) []transcriptTurn {
	if maxBytes <= 0 {
		return turns
	}
	total := int64(0)
	start := len(turns)
	for index := len(turns) - 1; index >= 0; index-- {
		size := transcriptTurnBytes(turns[index])
		if total > 0 && total+size > maxBytes {
			break
		}
		total += size
		start = index
	}
	return turns[start:]
}

// transcriptScrollbackSeed turns the transcript into terminal bytes that push
// history above the visible viewport before tmux paints the current TUI screen.
func transcriptScrollbackSeed(text string, viewerRows int) []byte {
	return transcriptScrollbackSeedData(text, viewerRows, 80).data
}

func transcriptScrollbackSeedData(text string, viewerRows, viewerCols int) scrollbackSeed {
	lines := transcriptScrollbackLines(text)
	if len(lines) == 0 {
		return scrollbackSeed{}
	}
	return scrollbackSeed{
		data:       formatHistoryLinesForScrollback(lines, viewerRows, viewerCols),
		historyKey: scrollbackHistoryKey(lines),
	}
}

func transcriptScrollbackLines(text string) []string {
	if strings.TrimSpace(text) == "" {
		return nil
	}
	lines := strings.Split(sanitizeTerminalHistoryText(text), "\n")
	marked := make([]string, 0, len(lines)+2)
	marked = append(marked, "", "[earlier conversation restored from agent transcript]")
	marked = append(marked, lines...)
	return marked
}

// Tool output is untrusted terminal text. Strip escape sequences and C0
// controls before replaying it as scrollback so a transcript cannot inject
// cursor movement, clipboard writes, or other terminal state.
func sanitizeTerminalHistoryText(text string) string {
	text = strings.ReplaceAll(text, "\r\n", "\n")
	text = ansiEscapePattern.ReplaceAllString(text, "")
	return strings.Map(func(r rune) rune {
		switch r {
		case '\n', '\t':
			return r
		}
		if r < 0x20 || r == 0x7f {
			return ' '
		}
		return r
	}, text)
}

func formatTranscriptTurnsAsTextBounded(turns []transcriptTurn, maxBytes int) (string, bool) {
	var builder strings.Builder
	remaining := maxBytes
	truncated := false
	write := func(value string) bool {
		if value == "" {
			return true
		}
		if maxBytes <= 0 {
			builder.WriteString(value)
			return true
		}
		if remaining <= 0 {
			truncated = true
			return false
		}
		if len(value) <= remaining {
			builder.WriteString(value)
			remaining -= len(value)
			return true
		}
		cut := remaining
		for cut > 0 && !utf8.RuneStart(value[cut]) {
			cut--
		}
		builder.WriteString(value[:cut])
		remaining = 0
		truncated = true
		return false
	}
	for index, turn := range turns {
		if index > 0 {
			if !write("\n\n") {
				break
			}
		}
		role := strings.ToUpper(strings.TrimSpace(turn.Role))
		if role == "" {
			role = "MESSAGE"
		}
		if !write(role) || !write(":") {
			break
		}
		if text := strings.TrimSpace(turn.Text); text != "" {
			if !write("\n") || !write(text) {
				break
			}
		}
		broke := false
		for _, tool := range turn.Tools {
			if !write("\n\n[") {
				broke = true
				break
			}
			toolName := tool.Name
			if toolName == "" {
				toolName = "tool"
			}
			if !write(toolName) {
				broke = true
				break
			}
			if summary := strings.TrimSpace(tool.Summary); summary != "" {
				if !write("] ") || !write(summary) {
					broke = true
					break
				}
			} else {
				if !write("]") {
					broke = true
					break
				}
			}
			if detail := strings.TrimSpace(tool.Detail); detail != "" {
				if !write("\n") || !write(detail) {
					broke = true
					break
				}
				if tool.DetailTruncated {
					if !write("\n... [truncated]") {
						broke = true
						break
					}
				}
			}
			if diff := strings.TrimSpace(tool.Diff); diff != "" {
				if !write("\n") || !write(diff) {
					broke = true
					break
				}
			}
			if output := strings.TrimSpace(tool.Output); output != "" {
				if !write("\n") || !write(output) {
					broke = true
					break
				}
				if tool.OutputTruncated {
					if !write("\n... [truncated]") {
						broke = true
						break
					}
				}
			}
		}
		if broke {
			break
		}
	}
	return builder.String(), truncated
}

func boundTerminalHistory(text string, maxBytes int) (string, bool) {
	if maxBytes <= 0 || len(text) <= maxBytes {
		return text, false
	}
	cut := len(text) - maxBytes
	if index := strings.IndexByte(text[cut:], '\n'); index >= 0 {
		cut += index + 1
	} else {
		for cut < len(text) && !utf8.RuneStart(text[cut]) {
			cut++
		}
	}
	return strings.Clone(text[cut:]), true
}

func isTranscriptAgent(agent string) bool {
	switch agent {
	case "claude", "codex", "agy":
		return true
	default:
		return false
	}
}

// paginateTranscript is a transport convenience, not a content limit. A limit
// of zero returns the complete transcript; any positive value returns that many
// newest turns and a cursor for older ones.
func paginateTranscript(all []transcriptTurn, before *int, limit int) ([]transcriptTurn, bool, *int) {
	end := len(all)
	if before != nil {
		if *before < end {
			end = *before
		}
		if end < 0 {
			end = 0
		}
	}

	start := 0
	if limit > 0 {
		start = end - limit
		if start < 0 {
			start = 0
		}
	}

	page := all[start:end]
	hasMore := start > 0
	var nextBefore *int
	if hasMore {
		cursor := start
		nextBefore = &cursor
	}
	return page, hasMore, nextBefore
}

// paginateTranscriptPage keeps the complete parsed transcript available to the
// cursor while bounding one reply. If the requested window is still too large,
// tool payloads are trimmed first and the oldest turns in the window are left
// for the next page. The cursor therefore always moves backwards until the
// actual first turn, instead of silently deleting the beginning.
func paginateTranscriptPage(
	all []transcriptTurn,
	before *int,
	limit int,
	maxBytes int64,
) ([]transcriptTurn, bool, *int, bool) {
	end := len(all)
	if before != nil {
		if *before < end {
			end = *before
		}
		if end < 0 {
			end = 0
		}
	}
	start := 0
	if limit > 0 {
		start = end - limit
		if start < 0 {
			start = 0
		}
	}

	page := cloneTranscriptTurns(all[start:end])
	truncated := false
	if maxBytes > 0 && transcriptTurnsBytes(page) > maxBytes {
		page, truncated = boundTranscriptTurnsWithLimit(page, maxBytes, false)
		start = end - len(page)
	}
	hasMore := start > 0
	var nextBefore *int
	if hasMore {
		cursor := start
		nextBefore = &cursor
	}
	return page, hasMore, nextBefore, truncated
}

func cloneTranscriptTurns(turns []transcriptTurn) []transcriptTurn {
	if len(turns) == 0 {
		return nil
	}
	cloned := make([]transcriptTurn, len(turns))
	for index, turn := range turns {
		cloned[index] = turn
		if len(turn.Tools) > 0 {
			cloned[index].Tools = append([]transcriptToolCall(nil), turn.Tools...)
		}
	}
	return cloned
}

func (h *Host) cachedSessionTranscript(agent, path, cwd string) ([]transcriptTurn, bool) {
	info, err := os.Stat(path)
	if err != nil {
		return nil, false
	}
	key := agent + "\x00" + cwd + "\x00" + path

	h.transcriptMu.Lock()
	if h.transcriptCache != nil {
		if entry, ok := h.transcriptCache[key]; ok && entry.size == info.Size() && entry.modTime.Equal(info.ModTime()) {
			entry.lastUsed = time.Now()
			h.transcriptCache[key] = entry
			h.transcriptMu.Unlock()
			return entry.turns, entry.truncated
		}
	}
	if call := h.transcriptInflight[key]; call != nil {
		h.transcriptMu.Unlock()
		<-call.done
		return call.turns, call.truncated
	}
	call := &transcriptParseCall{done: make(chan struct{})}
	if h.transcriptInflight == nil {
		h.transcriptInflight = map[string]*transcriptParseCall{}
	}
	h.transcriptInflight[key] = call
	h.transcriptMu.Unlock()

	var turns []transcriptTurn
	var truncated bool
	switch agent {
	case "claude":
		turns, truncated = parseClaudeTranscript(path, cwd)
	case "agy":
		turns, truncated = parseAgyTranscript(path, cwd)
	default:
		turns, truncated = parseCodexTranscript(path, cwd)
	}
	turns, truncated = boundTranscriptTurnsWithLimit(turns, maxTranscriptTotalBytes, truncated)
	entryBytes := transcriptTurnsBytes(turns)

	h.transcriptMu.Lock()
	call.turns = turns
	call.truncated = truncated
	delete(h.transcriptInflight, key)
	close(call.done)
	if h.transcriptCache == nil {
		h.transcriptCache = map[string]transcriptCacheEntry{}
	}
	if entryBytes <= maxTranscriptCacheBytes {
		h.storeTranscriptCacheLocked(key, path, info.Size(), info.ModTime(), turns, truncated, entryBytes)
	}
	h.transcriptMu.Unlock()

	return turns, truncated
}

func (h *Host) storeTranscriptCacheLocked(
	key, path string,
	size int64,
	modTime time.Time,
	turns []transcriptTurn,
	truncated bool,
	entryBytes int64,
) {
	delete(h.transcriptCache, key)
	for len(h.transcriptCache) >= maxTranscriptCacheEntries || h.transcriptCacheBytesLocked()+entryBytes > maxTranscriptCacheBytes {
		oldestKey := ""
		var oldest transcriptCacheEntry
		for candidateKey, entry := range h.transcriptCache {
			if oldestKey == "" || entry.lastUsed.Before(oldest.lastUsed) {
				oldestKey = candidateKey
				oldest = entry
			}
		}
		if oldestKey == "" {
			break
		}
		delete(h.transcriptCache, oldestKey)
	}
	h.transcriptCache[key] = transcriptCacheEntry{
		size:      size,
		modTime:   modTime,
		path:      path,
		bytes:     entryBytes,
		lastUsed:  time.Now(),
		turns:     turns,
		truncated: truncated,
	}
}

func (h *Host) transcriptCacheBytesLocked() int64 {
	total := int64(0)
	for _, entry := range h.transcriptCache {
		total += entry.bytes
	}
	return total
}

func (h *Host) evictTranscriptCacheForPath(path string) {
	if path == "" {
		return
	}
	canonical := canonicalFilePath(path)
	h.transcriptMu.Lock()
	defer h.transcriptMu.Unlock()
	for key, entry := range h.transcriptCache {
		if entry.path == path || (canonical != "" && entry.path == canonical) {
			delete(h.transcriptCache, key)
		}
	}
}

func transcriptTurnsBytes(turns []transcriptTurn) int64 {
	total := int64(0)
	for _, turn := range turns {
		total += transcriptTurnBytes(turn)
	}
	return total
}

func transcriptTurnBytes(turn transcriptTurn) int64 {
	total := int64(len(turn.ID) + len(turn.Role) + len(turn.Timestamp) + len(turn.Text))
	total += int64(len(turn.Tools)) * 64
	for _, tool := range turn.Tools {
		total += transcriptToolCallBytes(tool)
	}
	return total
}

func transcriptToolCallBytes(tool transcriptToolCall) int64 {
	return int64(len(tool.CallID) + len(tool.Name) + len(tool.Summary) + len(tool.Detail) + len(tool.Diff) + len(tool.Output))
}

func boundTranscriptTurnsWithLimit(turns []transcriptTurn, maxBytes int64, truncated bool) ([]transcriptTurn, bool) {
	total := transcriptTurnsBytes(turns)
	if total > maxBytes {
		// Preserve message rows whenever possible. Tool output dominates large
		// transcripts, so trim the oldest tool payloads before considering
		// dropping whole turns; dropping a turn also drops a user-visible
		// message, which is exactly the history loss this endpoint must avoid.
		for index := range turns {
			if total <= maxBytes {
				break
			}
			for toolIndex := range turns[index].Tools {
				tool := &turns[index].Tools[toolIndex]
				removed := int64(len(tool.Detail) + len(tool.Diff) + len(tool.Output))
				if removed == 0 {
					continue
				}
				tool.Detail = ""
				tool.Diff = ""
				tool.Output = ""
				tool.DetailTruncated = true
				tool.OutputTruncated = true
				total -= removed
				truncated = true
			}
		}
	}

	total = 0
	keepFrom := len(turns)
	for index := len(turns) - 1; index >= 0; index-- {
		size := transcriptTurnBytes(turns[index])
		if total > 0 && total+size > maxBytes {
			truncated = true
			break
		}
		total += size
		keepFrom = index
	}
	if keepFrom > 0 {
		bounded := make([]transcriptTurn, len(turns)-keepFrom)
		copy(bounded, turns[keepFrom:])
		turns = bounded
		truncated = true
	}
	return turns, truncated
}

// scanTranscriptJSONL streams the file instead of loading a fixed tail window.
// Tool output usually dominates agent transcripts, so a tail window would
// silently bias history toward the newest few prompts. Individual oversized
// records are skipped and reported as truncated.
func scanTranscriptJSONL(path string, visit func([]byte)) (bool, error) {
	return scanJSONLLinesBounded(path, maxTranscriptLineBytes, visit)
}

// scanJSONLLinesBounded reads newline-delimited records without ever retaining
// more than maxLineBytes for a single record. Oversized records are skipped and
// reported as truncated so a pathological tool output cannot exhaust memory.
func scanJSONLLinesBounded(path string, maxLineBytes int, visit func([]byte)) (bool, error) {
	f, err := os.Open(path)
	if err != nil {
		return false, err
	}
	defer f.Close()

	reader := bufio.NewReaderSize(f, 256<<10)
	var buffered []byte
	oversized := false
	truncated := false
	for {
		fragment, readErr := reader.ReadSlice('\n')
		if len(fragment) > 0 {
			if !oversized {
				if len(buffered) == 0 && readErr != bufio.ErrBufferFull {
					if len(fragment) > maxLineBytes {
						truncated = true
					} else {
						trimmed := bytes.TrimSpace(fragment)
						if len(trimmed) > 0 {
							visit(trimmed)
						}
					}
				} else {
					if len(buffered)+len(fragment) > maxLineBytes {
						oversized = true
						truncated = true
						buffered = nil
					} else {
						buffered = append(buffered, fragment...)
						if readErr != bufio.ErrBufferFull {
							trimmed := bytes.TrimSpace(buffered)
							if len(trimmed) > 0 {
								visit(trimmed)
							}
							buffered = buffered[:0]
						}
					}
				}
			}
		}
		if readErr == nil {
			oversized = false
			continue
		}
		if readErr == io.EOF {
			return truncated, nil
		}
		if readErr != bufio.ErrBufferFull {
			return truncated, readErr
		}
	}
}

func parseClaudeTranscript(jsonlPath, cwd string) ([]transcriptTurn, bool) {
	builder := newTranscriptBuilder(maxTranscriptTotalBytes)
	resultsByID := map[string]string{}
	truncatedResults := map[string]bool{}
	refsByID := map[string]transcriptToolRef{}
	lastAssistantMessageID := ""

	lineTruncated, err := scanTranscriptJSONL(jsonlPath, func(line []byte) {
		var rec claudeRawRecord
		if json.Unmarshal(line, &rec) != nil || rec.IsMeta || len(rec.Message) == 0 {
			return
		}
		if rec.Type != "user" && rec.Type != "assistant" {
			return
		}
		var msg claudeRawMessage
		if json.Unmarshal(rec.Message, &msg) != nil || len(msg.Content) == 0 {
			return
		}

		if rec.Type == "user" {
			lastAssistantMessageID = ""
			var blocks []claudeContentBlock
			if json.Unmarshal(msg.Content, &blocks) == nil {
				for _, block := range blocks {
					if block.Type == "tool_result" && block.ToolUseID != "" {
						if result := claudeToolResultText(block.Content, block.Text); result != "" {
							result, capped := capTranscriptText(result)
							if ref, ok := refsByID[block.ToolUseID]; ok {
								builder.attach(ref, result, capped)
							} else {
								resultsByID[block.ToolUseID] = result
								if capped {
									truncatedResults[block.ToolUseID] = true
								}
							}
						}
					}
				}
			}
		}

		textParts, tools := extractClaudeMessageContent(msg.Content, cwd)
		joinedText := strings.TrimSpace(strings.Join(textParts, "\n\n"))
		if joinedText != "" {
			var capped bool
			joinedText, capped = capTranscriptText(joinedText)
			builder.truncated = builder.truncated || capped
		}
		if joinedText == "" && len(tools) == 0 {
			return
		}
		if rec.Type == "user" && joinedText == "" {
			return
		}
		if rec.Type == "user" && strings.HasPrefix(joinedText, "<local-command-caveat>") && !strings.Contains(joinedText, "\n") {
			return
		}

		sameAssistantMessage := rec.Type == "assistant" &&
			builder.last() != nil &&
			builder.last().Role == "assistant" &&
			(msg.ID == "" || lastAssistantMessageID == "" || msg.ID == lastAssistantMessageID)
		if sameAssistantMessage {
			if joinedText != "" {
				builder.appendTextToLast(joinedText)
			}
			refs := builder.appendToolsToLast(tools)
			for index, tool := range tools {
				if tool.CallID != "" {
					ref := refs[index]
					refsByID[tool.CallID] = ref
					if result, ok := resultsByID[tool.CallID]; ok && builder.attach(ref, result, truncatedResults[tool.CallID]) {
						delete(resultsByID, tool.CallID)
						delete(truncatedResults, tool.CallID)
					}
				}
			}
			builder.setLastTimestamp(rec.Timestamp)
			if msg.ID != "" {
				lastAssistantMessageID = msg.ID
			}
			return
		}

		turnID := builder.appendTurn(transcriptTurn{
			ID:        rec.UUID,
			Role:      rec.Type,
			Timestamp: rec.Timestamp,
			Text:      joinedText,
			Tools:     tools,
		})
		for index, tool := range tools {
			if tool.CallID != "" {
				ref := transcriptToolRef{turnID: turnID, tool: index}
				refsByID[tool.CallID] = ref
				if result, ok := resultsByID[tool.CallID]; ok && builder.attach(ref, result, truncatedResults[tool.CallID]) {
					delete(resultsByID, tool.CallID)
					delete(truncatedResults, tool.CallID)
				}
			}
		}
		if rec.Type == "assistant" {
			lastAssistantMessageID = msg.ID
		}
	})
	if err != nil {
		return nil, false
	}

	for callID, ref := range refsByID {
		result, ok := resultsByID[callID]
		if !ok || result == "" {
			continue
		}
		builder.attach(ref, result, truncatedResults[callID])
	}

	return builder.turns, builder.truncated || lineTruncated
}

func extractClaudeMessageContent(rawContent json.RawMessage, cwd string) ([]string, []transcriptToolCall) {
	var plain string
	if json.Unmarshal(rawContent, &plain) == nil {
		if trimmed := strings.TrimSpace(plain); trimmed != "" {
			return []string{trimmed}, nil
		}
		return nil, nil
	}

	var blocks []claudeContentBlock
	if json.Unmarshal(rawContent, &blocks) != nil {
		return nil, nil
	}

	var texts []string
	var tools []transcriptToolCall
	for _, b := range blocks {
		switch b.Type {
		case "text":
			if trimmed := strings.TrimSpace(b.Text); trimmed != "" {
				texts = append(texts, trimmed)
			}
		case "tool_use":
			call := summarizeClaudeToolCall(b.Name, b.Input, cwd)
			call.CallID = b.ID
			tools = append(tools, call)
		}
	}
	return texts, tools
}

func claudeToolResultText(raw json.RawMessage, fallback string) string {
	var plain string
	if json.Unmarshal(raw, &plain) == nil {
		return strings.TrimSpace(plain)
	}
	var blocks []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(raw, &blocks) == nil {
		var parts []string
		for _, block := range blocks {
			if text := strings.TrimSpace(block.Text); text != "" {
				parts = append(parts, text)
			}
		}
		if len(parts) > 0 {
			return strings.Join(parts, "\n\n")
		}
	}
	return strings.TrimSpace(fallback)
}

func summarizeClaudeToolCall(name string, rawInput json.RawMessage, cwd string) transcriptToolCall {
	call := transcriptToolCall{Name: name}
	switch name {
	case "Edit", "MultiEdit", "Write":
		diffs := diffFilesFromClaudeTool(name, rawInput, cwd)
		if len(diffs) > 0 {
			call.Summary = diffs[0].Path
			call.Diff = truncateTranscriptText(diffs[0].UnifiedDiff, maxTranscriptToolBytes, "\n... [diff truncated]")
			return call
		}
	case "Bash":
		var input struct {
			Command     string `json:"command"`
			Description string `json:"description"`
		}
		if json.Unmarshal(rawInput, &input) == nil {
			if input.Description != "" {
				call.Summary = firstLineTruncated(input.Description, 120)
			} else {
				call.Summary = firstLineTruncated(input.Command, 120)
			}
			call.Detail, call.DetailTruncated = capTranscriptText(strings.TrimSpace(input.Command))
			return call
		}
	case "Read":
		var input struct {
			FilePath string `json:"file_path"`
		}
		if json.Unmarshal(rawInput, &input) == nil && input.FilePath != "" {
			call.Summary = displayRelativePath(input.FilePath, cwd)
			return call
		}
	case "Grep", "Glob":
		var input struct {
			Pattern string `json:"pattern"`
			Path    string `json:"path"`
		}
		if json.Unmarshal(rawInput, &input) == nil {
			if input.Path != "" {
				call.Summary = fmt.Sprintf("%s (%s)", input.Pattern, displayRelativePath(input.Path, cwd))
			} else {
				call.Summary = input.Pattern
			}
			return call
		}
	}

	var generic map[string]any
	if json.Unmarshal(rawInput, &generic) == nil {
		for _, key := range []string{"file_path", "path", "url", "query", "command", "description", "prompt"} {
			if val, ok := generic[key].(string); ok && strings.TrimSpace(val) != "" {
				call.Summary = firstLineTruncated(val, 120)
				call.Detail, call.DetailTruncated = capTranscriptText(val)
				return call
			}
		}
	}
	return call
}

func firstLineTruncated(s string, maxLen int) string {
	s = strings.TrimSpace(strings.ReplaceAll(s, "\r\n", "\n"))
	if idx := strings.IndexByte(s, '\n'); idx >= 0 {
		s = strings.TrimSpace(s[:idx])
	}
	if maxLen <= 1 {
		return "…"
	}
	runes := 0
	for index := range s {
		if runes == maxLen {
			return strings.Clone(s[:index]) + "…"
		}
		runes++
	}
	return strings.Clone(s)
}

func attachTranscriptToolOutput(call *transcriptToolCall, output string, sourceTruncated bool) {
	if call == nil {
		return
	}
	output = strings.TrimSpace(output)
	if output == "" {
		return
	}
	if len(output) > maxTranscriptToolBytes {
		output = truncateTranscriptText(output, maxTranscriptToolBytes, "\n... [truncated]")
		sourceTruncated = true
	}
	if call.Output != "" {
		call.Output += "\n\n" + output
	} else {
		call.Output = output
	}
	if len(call.Output) > maxTranscriptToolBytes {
		call.Output = truncateTranscriptText(call.Output, maxTranscriptToolBytes, "\n... [truncated]")
		sourceTruncated = true
	}
	if sourceTruncated {
		call.OutputTruncated = true
	}
}

func capTranscriptText(value string) (string, bool) {
	if len(value) <= maxTranscriptToolBytes {
		return strings.Clone(value), false
	}
	return truncateTranscriptText(value, maxTranscriptToolBytes, "\n... [truncated]"), true
}

func truncateTranscriptText(value string, maxBytes int, suffix string) string {
	if len(value) <= maxBytes {
		return value
	}
	budget := maxBytes - len(suffix)
	if budget < 0 {
		budget = 0
	}
	return truncateUTF8LinesWithSuffix(value, budget, suffix)
}

func parseCodexTranscript(jsonlPath, cwd string) ([]transcriptTurn, bool) {
	builder := newTranscriptBuilder(maxTranscriptTotalBytes)
	outputsByID := map[string]string{}
	truncatedOutputs := map[string]bool{}
	refsByID := map[string]transcriptToolRef{}

	lineTruncated, err := scanTranscriptJSONL(jsonlPath, func(line []byte) {
		var rec codexRawRecord
		if json.Unmarshal(line, &rec) != nil || rec.Type != "response_item" {
			return
		}
		var item codexResponseItem
		if json.Unmarshal(rec.Payload, &item) != nil {
			return
		}
		switch item.Type {
		case "message":
			if item.Role != "user" && item.Role != "assistant" {
				return
			}
			text := extractCodexMessageText(item.Content)
			if text == "" {
				return
			}
			var capped bool
			text, capped = capTranscriptText(text)
			builder.truncated = builder.truncated || capped
			if item.Role == "user" && isSyntheticCodexUserText(text) {
				return
			}
			// Codex emits every visible commentary/final message as its own
			// response_item. Keep those boundaries so the history view matches
			// the TUI instead of collapsing a whole response into one row.
			builder.appendTurn(transcriptTurn{
				Role:      item.Role,
				Timestamp: rec.Timestamp,
				Text:      text,
			})
		case "custom_tool_call", "function_call":
			payloadText := item.Input
			if payloadText == "" {
				payloadText = item.Arguments
			}
			call := summarizeCodexToolCall(item.Name, payloadText, cwd)
			call.CallID = item.CallID
			if last := builder.last(); last != nil && last.Role == "assistant" {
				refs := builder.appendToolsToLast([]transcriptToolCall{call})
				if item.CallID != "" {
					ref := refs[0]
					refsByID[item.CallID] = ref
					if output, ok := outputsByID[item.CallID]; ok && builder.attach(ref, output, truncatedOutputs[item.CallID]) {
						delete(outputsByID, item.CallID)
						delete(truncatedOutputs, item.CallID)
					}
				}
			} else {
				turnID := builder.appendTurn(transcriptTurn{
					Role:      "assistant",
					Timestamp: rec.Timestamp,
					Tools:     []transcriptToolCall{call},
				})
				if item.CallID != "" {
					ref := transcriptToolRef{turnID: turnID, tool: 0}
					refsByID[item.CallID] = ref
					if output, ok := outputsByID[item.CallID]; ok && builder.attach(ref, output, truncatedOutputs[item.CallID]) {
						delete(outputsByID, item.CallID)
						delete(truncatedOutputs, item.CallID)
					}
				}
			}
		case "custom_tool_call_output", "function_call_output":
			if item.CallID == "" {
				return
			}
			if output := rawCodexOutputText(item.Output); output != "" {
				output, capped := capTranscriptText(output)
				if ref, ok := refsByID[item.CallID]; ok {
					builder.attach(ref, output, capped)
				} else {
					outputsByID[item.CallID] = output
					if capped {
						truncatedOutputs[item.CallID] = true
					}
				}
			}
		}
	})
	if err != nil {
		return nil, false
	}

	for callID, ref := range refsByID {
		output, ok := outputsByID[callID]
		if !ok || output == "" {
			continue
		}
		builder.attach(ref, output, truncatedOutputs[callID])
	}

	return builder.turns, builder.truncated || lineTruncated
}

func isSyntheticCodexUserText(text string) bool {
	trimmed := strings.TrimSpace(text)
	for _, prefix := range []string{
		"<environment_context>",
		"<user_instructions>",
		"<skills_instructions>",
		"# AGENTS.md instructions for ",
	} {
		if strings.HasPrefix(trimmed, prefix) {
			return true
		}
	}
	return false
}

func summarizeCodexToolCall(name, payloadText, cwd string) transcriptToolCall {
	call := transcriptToolCall{Name: name}
	if strings.Contains(payloadText, "*** Begin Patch") || strings.EqualFold(name, "apply_patch") {
		patchFiles := parseCodexApplyPatchFiles(payloadText, cwd)
		if len(patchFiles) > 0 {
			call.Summary = patchFiles[0].Path
			call.Diff = truncateTranscriptText(patchFiles[0].UnifiedDiff, maxTranscriptToolBytes, "\n... [diff truncated]")
		}
		return call
	}

	var input map[string]any
	if json.Unmarshal([]byte(payloadText), &input) == nil {
		for _, key := range []string{"cmd", "command", "query", "path", "file_path", "url", "description", "prompt"} {
			val, ok := input[key].(string)
			if !ok || strings.TrimSpace(val) == "" {
				continue
			}
			call.Summary = firstLineTruncated(val, 120)
			call.Detail, call.DetailTruncated = capTranscriptText(val)
			return call
		}
	}

	var plain string
	if json.Unmarshal([]byte(payloadText), &plain) == nil {
		call.Summary = firstLineTruncated(plain, 120)
		call.Detail, call.DetailTruncated = capTranscriptText(plain)
		return call
	}

	call.Summary = firstLineTruncated(payloadText, 120)
	call.Detail, call.DetailTruncated = capTranscriptText(payloadText)
	return call
}

func rawCodexOutputText(raw json.RawMessage) string {
	if len(raw) == 0 {
		return ""
	}
	var plain string
	if json.Unmarshal(raw, &plain) == nil {
		return strings.TrimSpace(plain)
	}
	var parts []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(raw, &parts) == nil {
		var output []string
		for _, part := range parts {
			if text := strings.TrimSpace(part.Text); text != "" {
				output = append(output, text)
			}
		}
		return strings.Join(output, "\n\n")
	}
	return ""
}

type agyRecord struct {
	StepIndex       int           `json:"step_index"`
	Type            string        `json:"type"`
	Status          string        `json:"status"`
	CreatedAt       string        `json:"created_at"`
	Content         string        `json:"content"`
	Thinking        string        `json:"thinking"`
	ToolCalls       []agyToolCall `json:"tool_calls"`
	TruncatedFields []string      `json:"truncated_fields"`
}

type agyToolCall struct {
	Name string         `json:"name"`
	Args map[string]any `json:"args"`
}

func parseAgyTranscript(jsonlPath, cwd string) ([]transcriptTurn, bool) {
	builder := newTranscriptBuilder(maxTranscriptTotalBytes)
	var pending []transcriptToolRef
	sourceTruncated := false

	lineTruncated, err := scanTranscriptJSONL(jsonlPath, func(line []byte) {
		var rec agyRecord
		if json.Unmarshal(line, &rec) != nil {
			return
		}
		if len(rec.TruncatedFields) > 0 {
			sourceTruncated = true
		}
		switch rec.Type {
		case "USER_INPUT":
			text := cleanAgyUserInput(rec.Content)
			if text == "" {
				return
			}
			var capped bool
			text, capped = capTranscriptText(text)
			builder.truncated = builder.truncated || capped
			builder.appendTurn(transcriptTurn{
				ID:        fmt.Sprintf("agy-%d", rec.StepIndex),
				Role:      "user",
				Timestamp: rec.CreatedAt,
				Text:      text,
			})
			pending = nil
		case "PLANNER_RESPONSE":
			text := strings.TrimSpace(rec.Content)
			if text != "" {
				var capped bool
				text, capped = capTranscriptText(text)
				builder.truncated = builder.truncated || capped
			}
			tools := make([]transcriptToolCall, 0, len(rec.ToolCalls))
			for _, tool := range rec.ToolCalls {
				tools = append(tools, summarizeAgyToolCall(tool.Name, tool.Args))
			}
			if text == "" && len(tools) == 0 {
				return
			}
			if last := builder.last(); last != nil && last.Role == "assistant" {
				if text != "" {
					builder.appendTextToLast(text)
				}
				pending = append(pending, builder.appendToolsToLast(tools)...)
				builder.setLastTimestamp(rec.CreatedAt)
			} else {
				turnID := builder.appendTurn(transcriptTurn{
					ID:        fmt.Sprintf("agy-%d", rec.StepIndex),
					Role:      "assistant",
					Timestamp: rec.CreatedAt,
					Text:      text,
					Tools:     tools,
				})
				for index := range tools {
					pending = append(pending, transcriptToolRef{turnID: turnID, tool: index})
				}
			}
		case "GENERIC":
			output := strings.TrimSpace(rec.Content)
			if output == "" {
				return
			}
			truncated := containsString(rec.TruncatedFields, "content")
			var capped bool
			output, capped = capTranscriptText(output)
			truncated = truncated || capped
			if len(pending) > 0 {
				ref := pending[0]
				pending = pending[1:]
				builder.attach(ref, output, truncated)
				return
			}
			if last := builder.last(); last != nil && last.Role == "assistant" && len(last.Tools) > 0 {
				builder.attach(transcriptToolRef{turnID: last.ID, tool: len(last.Tools) - 1}, output, truncated)
				return
			}
			builder.appendTurn(transcriptTurn{
				ID:        fmt.Sprintf("agy-result-%d", rec.StepIndex),
				Role:      "assistant",
				Timestamp: rec.CreatedAt,
				Tools: []transcriptToolCall{{
					Name:            "result",
					Summary:         "result",
					Output:          output,
					OutputTruncated: truncated,
				}},
			})
		}
	})
	if err != nil {
		return nil, false
	}

	return builder.turns, sourceTruncated || lineTruncated || builder.truncated
}

func cleanAgyUserInput(content string) string {
	content = strings.TrimSpace(content)
	if start := strings.Index(content, "<USER_REQUEST>"); start >= 0 {
		content = content[start+len("<USER_REQUEST>"):]
		if end := strings.Index(content, "</USER_REQUEST>"); end >= 0 {
			content = content[:end]
		}
	}
	return strings.Clone(strings.TrimSpace(content))
}

func summarizeAgyToolCall(name string, args map[string]any) transcriptToolCall {
	call := transcriptToolCall{Name: name}
	summaryKeys := []string{"toolSummary", "CommandLine", "cmd", "command", "Path", "path", "Action", "query", "url", "description"}
	for _, key := range summaryKeys {
		if value, ok := args[key]; ok {
			if text := agyArgString(value); strings.TrimSpace(text) != "" {
				call.Summary = firstLineTruncated(text, 120)
				break
			}
		}
	}
	if call.Summary == "" {
		keys := make([]string, 0, len(args))
		for key := range args {
			keys = append(keys, key)
		}
		sort.Strings(keys)
		for _, key := range keys {
			if text := agyArgString(args[key]); strings.TrimSpace(text) != "" {
				call.Summary = firstLineTruncated(text, 120)
				break
			}
		}
	}
	call.Detail, call.DetailTruncated = capTranscriptText(agyArgsDetail(args))
	return call
}

func agyArgsDetail(args map[string]any) string {
	if len(args) == 0 {
		return ""
	}
	keys := make([]string, 0, len(args))
	for key := range args {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	lines := make([]string, 0, len(keys))
	for _, key := range keys {
		lines = append(lines, key+": "+agyArgString(args[key]))
	}
	return strings.Join(lines, "\n")
}

func agyArgString(value any) string {
	switch typed := value.(type) {
	case string:
		trimmed := strings.TrimSpace(typed)
		if strings.HasPrefix(trimmed, `"`) {
			var decoded string
			if json.Unmarshal([]byte(trimmed), &decoded) == nil {
				return decoded
			}
		}
		return trimmed
	case float64:
		return strconv.FormatFloat(typed, 'f', -1, 64)
	case bool:
		return strconv.FormatBool(typed)
	default:
		encoded, _ := json.Marshal(typed)
		return string(encoded)
	}
}

func containsString(values []string, target string) bool {
	for _, value := range values {
		if value == target {
			return true
		}
	}
	return false
}
