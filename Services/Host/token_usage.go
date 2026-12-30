package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

const (
	defaultTokenUsageDays    = 30
	maxTokenUsageDays        = 365
	tokenRefreshMinInterval  = 3 * time.Second
	maxTokenFileCacheEntries = 4096
	maxTokenFileCacheBytes   = 32 << 20
)

// SessionTokenUsage captures live per-session AI agent token consumption.
// InputTokens represents non-cached input tokens so that across all supported
// agents (Claude Code, Codex, Antigravity, Grok):
// TotalTokens == InputTokens + CacheReadTokens + CacheWriteTokens + OutputTokens
// (modulo provider-reported totals).
type SessionTokenUsage struct {
	InputTokens      int64   `json:"inputTokens"`
	OutputTokens     int64   `json:"outputTokens"`
	CacheReadTokens  int64   `json:"cacheReadTokens,omitempty"`
	CacheWriteTokens int64   `json:"cacheWriteTokens,omitempty"`
	TotalTokens      int64   `json:"totalTokens"`
	ContextTokens    int64   `json:"contextTokens,omitempty"`
	ContextWindow    int64   `json:"contextWindow,omitempty"`
	Model            string  `json:"model,omitempty"`
	UpdatedAt        string  `json:"updatedAt,omitempty"`
	EstimatedCostUSD float64 `json:"estimatedCostUsd,omitempty"`
}

func sessionTokenUsageEqual(a, b *SessionTokenUsage) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return *a == *b
}

func cloneSessionTokenUsage(src *SessionTokenUsage) *SessionTokenUsage {
	if src == nil {
		return nil
	}
	cp := *src
	return &cp
}

type TokenUsageTotals struct {
	InputTokens      int64   `json:"inputTokens"`
	OutputTokens     int64   `json:"outputTokens"`
	CacheReadTokens  int64   `json:"cacheReadTokens"`
	CacheWriteTokens int64   `json:"cacheWriteTokens"`
	TotalTokens      int64   `json:"totalTokens"`
	SessionCount     int     `json:"sessionCount"`
	EstimatedCostUSD float64 `json:"estimatedCostUsd"`
	UnpricedTokens   int64   `json:"unpricedTokens,omitempty"`
}

type AgentTokenUsageSummary struct {
	Agent            string  `json:"agent"`
	InputTokens      int64   `json:"inputTokens"`
	OutputTokens     int64   `json:"outputTokens"`
	CacheReadTokens  int64   `json:"cacheReadTokens"`
	CacheWriteTokens int64   `json:"cacheWriteTokens"`
	TotalTokens      int64   `json:"totalTokens"`
	SessionCount     int     `json:"sessionCount"`
	EstimatedCostUSD float64 `json:"estimatedCostUsd"`
	UnpricedTokens   int64   `json:"unpricedTokens,omitempty"`
}

type ModelTokenUsageSummary struct {
	Model            string  `json:"model"`
	InputTokens      int64   `json:"inputTokens"`
	OutputTokens     int64   `json:"outputTokens"`
	CacheReadTokens  int64   `json:"cacheReadTokens"`
	CacheWriteTokens int64   `json:"cacheWriteTokens"`
	TotalTokens      int64   `json:"totalTokens"`
	EstimatedCostUSD float64 `json:"estimatedCostUsd"`
	Priced           bool    `json:"priced"`
}

type DailyAgentTokenUsage struct {
	Agent            string  `json:"agent"`
	InputTokens      int64   `json:"inputTokens"`
	OutputTokens     int64   `json:"outputTokens"`
	CacheReadTokens  int64   `json:"cacheReadTokens"`
	CacheWriteTokens int64   `json:"cacheWriteTokens"`
	TotalTokens      int64   `json:"totalTokens"`
	EstimatedCostUSD float64 `json:"estimatedCostUsd"`
}

type DailyTokenUsage struct {
	Date             string                 `json:"date"`
	InputTokens      int64                  `json:"inputTokens"`
	OutputTokens     int64                  `json:"outputTokens"`
	CacheReadTokens  int64                  `json:"cacheReadTokens"`
	CacheWriteTokens int64                  `json:"cacheWriteTokens"`
	TotalTokens      int64                  `json:"totalTokens"`
	EstimatedCostUSD float64                `json:"estimatedCostUsd"`
	ByAgent          []DailyAgentTokenUsage `json:"byAgent"`
}

type HostTokenUsageResponse struct {
	HostID      string                   `json:"hostId,omitempty"`
	GeneratedAt string                   `json:"generatedAt"`
	Days        int                      `json:"days"`
	Today       TokenUsageTotals         `json:"today"`
	Totals      TokenUsageTotals         `json:"totals"`
	ByAgent     []AgentTokenUsageSummary `json:"byAgent"`
	ByModel     []ModelTokenUsageSummary `json:"byModel,omitempty"`
	Daily       []DailyTokenUsage        `json:"daily"`
}

type tokenBucket struct {
	InputTokens      int64
	OutputTokens     int64
	CacheReadTokens  int64
	CacheWriteTokens int64
	TotalTokens      int64
	EstimatedCostUSD float64
	UnpricedTokens   int64
}

func (b *tokenBucket) add(other tokenBucket) {
	b.InputTokens += other.InputTokens
	b.OutputTokens += other.OutputTokens
	b.CacheReadTokens += other.CacheReadTokens
	b.CacheWriteTokens += other.CacheWriteTokens
	b.TotalTokens += other.TotalTokens
	b.EstimatedCostUSD += other.EstimatedCostUSD
	b.UnpricedTokens += other.UnpricedTokens
}

type modelTokenBucket struct {
	tokenBucket
	Priced bool
}

type parsedTokenFile struct {
	size       int64
	modTime    time.Time
	agent      string
	session    SessionTokenUsage
	byDay      map[string]tokenBucket
	byDayModel map[string]map[string]modelTokenBucket
}

func addModelDayBucket(
	byDayModel map[string]map[string]modelTokenBucket,
	dayKey string,
	rawModel string,
	delta tokenBucket,
	priced bool,
) {
	if dayKey == "" || delta.TotalTokens <= 0 {
		return
	}
	modelName := strings.TrimSpace(rawModel)
	if modelName == "" {
		return
	}
	if byDayModel[dayKey] == nil {
		byDayModel[dayKey] = map[string]modelTokenBucket{}
	}
	entry := byDayModel[dayKey][modelName]
	entry.add(delta)
	if priced {
		entry.Priced = true
	}
	byDayModel[dayKey][modelName] = entry
}

func isTokenTrackedAgent(agent string) bool {
	switch strings.ToLower(strings.TrimSpace(agent)) {
	case "claude", "codex", "agy", "grok":
		return true
	default:
		return false
	}
}

func localDateKey(ts time.Time, fallback time.Time) string {
	if ts.IsZero() {
		ts = fallback
	}
	if ts.IsZero() {
		return ""
	}
	return ts.In(time.Local).Format("2006-01-02")
}

// MARK: - HTTP Endpoint: GET /v1/token-usage

func (h *Host) hostTokenUsage(w http.ResponseWriter, r *http.Request) {
	days := defaultTokenUsageDays
	if raw := strings.TrimSpace(r.URL.Query().Get("days")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n < 0 || n > maxTokenUsageDays {
			fail(w, 400, "INVALID_REQUEST", "Invalid days parameter")
			return
		}
		days = n
	}

	resp := h.collectHostTokenUsage(days, time.Now())
	writeJSON(w, 200, resp)
}

func (h *Host) hostHomeDir() string {
	if h.homeDirOverride != "" {
		return h.homeDirOverride
	}
	home, _ := os.UserHomeDir()
	return home
}

func (h *Host) collectHostTokenUsage(days int, now time.Time) HostTokenUsageResponse {
	homeDir := h.hostHomeDir()
	localNow := now.In(time.Local)
	todayKey := localNow.Format("2006-01-02")
	todayStart := time.Date(localNow.Year(), localNow.Month(), localNow.Day(), 0, 0, 0, 0, time.Local)

	cutoffKey := ""
	var cutoffTime time.Time
	if days > 0 {
		cutoffTime = todayStart.AddDate(0, 0, -(days - 1))
		cutoffKey = cutoffTime.Format("2006-01-02")
	}

	type fileRef struct {
		agent string
		path  string
		info  os.FileInfo
	}
	var files []fileRef
	seen := map[string]bool{}

	addCandidate := func(agent, path string, info os.FileInfo) {
		if info == nil || info.IsDir() || info.Size() == 0 {
			return
		}
		// Skip files not modified since before the requested window (and before today).
		if !cutoffTime.IsZero() && info.ModTime().Before(cutoffTime) && info.ModTime().Before(todayStart) {
			return
		}
		canon := canonicalFilePath(path)
		if canon == "" || seen[canon] {
			return
		}
		seen[canon] = true
		files = append(files, fileRef{agent: agent, path: canon, info: info})
	}

	if homeDir != "" {
		// 1. Claude Code transcripts (~/.claude/projects/**/*.jsonl)
		claudeRoot := filepath.Join(homeDir, ".claude", "projects")
		if info, err := os.Stat(claudeRoot); err == nil && info.IsDir() {
			_ = filepath.WalkDir(claudeRoot, func(path string, d os.DirEntry, err error) error {
				if err != nil || d.IsDir() || !strings.HasSuffix(d.Name(), ".jsonl") {
					return nil
				}
				if fi, e := d.Info(); e == nil {
					addCandidate("claude", path, fi)
				}
				return nil
			})
		}

		// 2. Codex transcripts (~/.codex/sessions/**/*.jsonl)
		codexRoot := filepath.Join(homeDir, ".codex", "sessions")
		if info, err := os.Stat(codexRoot); err == nil && info.IsDir() {
			_ = filepath.WalkDir(codexRoot, func(path string, d os.DirEntry, err error) error {
				if err != nil || d.IsDir() || !strings.HasSuffix(d.Name(), ".jsonl") {
					return nil
				}
				if fi, e := d.Info(); e == nil {
					addCandidate("codex", path, fi)
				}
				return nil
			})
		}

		// 3. Antigravity transcripts (~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl)
		agyBrainRoot := filepath.Join(homeDir, ".gemini", "antigravity-cli", "brain")
		if entries, err := os.ReadDir(agyBrainRoot); err == nil {
			for _, entry := range entries {
				if !entry.IsDir() {
					continue
				}
				transcriptPath := filepath.Join(agyBrainRoot, entry.Name(), ".system_generated", "logs", "transcript.jsonl")
				if fi, e := os.Stat(transcriptPath); e == nil && !fi.IsDir() {
					addCandidate("agy", transcriptPath, fi)
				}
			}
		}

		// 4. Grok CLI sessions (~/.grok/sessions/<encoded-cwd>/<session-id>/usage.json)
		// Subagent sessions are skipped because Grok rolls their usage up into the
		// parent interactive session's usage.json.
		grokSessionsRoot := filepath.Join(homeDir, ".grok", "sessions")
		if cwdEntries, err := os.ReadDir(grokSessionsRoot); err == nil {
			for _, cwdEntry := range cwdEntries {
				if !cwdEntry.IsDir() {
					continue
				}
				cwdDir := filepath.Join(grokSessionsRoot, cwdEntry.Name())
				sessionEntries, err := os.ReadDir(cwdDir)
				if err != nil {
					continue
				}
				for _, sessionEntry := range sessionEntries {
					if !sessionEntry.IsDir() {
						continue
					}
					sessionDir := filepath.Join(cwdDir, sessionEntry.Name())
					usagePath := filepath.Join(sessionDir, "usage.json")
					fi, e := os.Stat(usagePath)
					if e != nil || fi.IsDir() || fi.Size() == 0 {
						continue
					}
					if !cutoffTime.IsZero() && fi.ModTime().Before(cutoffTime) && fi.ModTime().Before(todayStart) {
						continue
					}
					if isGrokSubagentSessionDir(sessionDir) {
						continue
					}
					addCandidate("grok", usagePath, fi)
				}
			}
		}
	}

	var todayTotals TokenUsageTotals
	var periodTotals TokenUsageTotals
	agentTotals := map[string]*AgentTokenUsageSummary{}
	modelTotals := map[string]*ModelTokenUsageSummary{}
	dailyByDate := map[string]map[string]*tokenBucket{}

	for _, f := range files {
		parsed, ok := h.parseTokenFileCached(f.agent, f.path, f.info)
		if !ok || len(parsed.byDay) == 0 {
			continue
		}
		countedPeriod := false
		countedToday := false
		for dateKey, bucket := range parsed.byDay {
			if bucket.TotalTokens <= 0 {
				continue
			}
			if dateKey == todayKey {
				todayTotals.InputTokens += bucket.InputTokens
				todayTotals.OutputTokens += bucket.OutputTokens
				todayTotals.CacheReadTokens += bucket.CacheReadTokens
				todayTotals.CacheWriteTokens += bucket.CacheWriteTokens
				todayTotals.TotalTokens += bucket.TotalTokens
				todayTotals.EstimatedCostUSD += bucket.EstimatedCostUSD
				todayTotals.UnpricedTokens += bucket.UnpricedTokens
				if !countedToday {
					todayTotals.SessionCount++
					countedToday = true
				}
			}
			if cutoffKey != "" && dateKey < cutoffKey {
				continue
			}
			periodTotals.InputTokens += bucket.InputTokens
			periodTotals.OutputTokens += bucket.OutputTokens
			periodTotals.CacheReadTokens += bucket.CacheReadTokens
			periodTotals.CacheWriteTokens += bucket.CacheWriteTokens
			periodTotals.TotalTokens += bucket.TotalTokens
			periodTotals.EstimatedCostUSD += bucket.EstimatedCostUSD
			periodTotals.UnpricedTokens += bucket.UnpricedTokens

			ag := agentTotals[f.agent]
			if ag == nil {
				ag = &AgentTokenUsageSummary{Agent: f.agent}
				agentTotals[f.agent] = ag
			}
			ag.InputTokens += bucket.InputTokens
			ag.OutputTokens += bucket.OutputTokens
			ag.CacheReadTokens += bucket.CacheReadTokens
			ag.CacheWriteTokens += bucket.CacheWriteTokens
			ag.TotalTokens += bucket.TotalTokens
			ag.EstimatedCostUSD += bucket.EstimatedCostUSD
			ag.UnpricedTokens += bucket.UnpricedTokens
			if !countedPeriod {
				ag.SessionCount++
				periodTotals.SessionCount++
				countedPeriod = true
			}

			if dailyByDate[dateKey] == nil {
				dailyByDate[dateKey] = map[string]*tokenBucket{}
			}
			db := dailyByDate[dateKey][f.agent]
			if db == nil {
				db = &tokenBucket{}
				dailyByDate[dateKey][f.agent] = db
			}
			db.add(bucket)

			if dayModels := parsed.byDayModel[dateKey]; len(dayModels) > 0 {
				for modelName, mb := range dayModels {
					if mb.TotalTokens <= 0 {
						continue
					}
					ms := modelTotals[modelName]
					if ms == nil {
						ms = &ModelTokenUsageSummary{Model: modelName}
						modelTotals[modelName] = ms
					}
					ms.InputTokens += mb.InputTokens
					ms.OutputTokens += mb.OutputTokens
					ms.CacheReadTokens += mb.CacheReadTokens
					ms.CacheWriteTokens += mb.CacheWriteTokens
					ms.TotalTokens += mb.TotalTokens
					ms.EstimatedCostUSD += mb.EstimatedCostUSD
					if mb.Priced {
						ms.Priced = true
					}
				}
			}
		}
	}

	todayTotals.EstimatedCostUSD = roundUSD(todayTotals.EstimatedCostUSD)
	periodTotals.EstimatedCostUSD = roundUSD(periodTotals.EstimatedCostUSD)

	byAgent := make([]AgentTokenUsageSummary, 0, len(agentTotals))
	for _, s := range agentTotals {
		if s.TotalTokens > 0 {
			s.EstimatedCostUSD = roundUSD(s.EstimatedCostUSD)
			byAgent = append(byAgent, *s)
		}
	}
	sort.Slice(byAgent, func(i, j int) bool {
		if byAgent[i].TotalTokens != byAgent[j].TotalTokens {
			return byAgent[i].TotalTokens > byAgent[j].TotalTokens
		}
		return byAgent[i].Agent < byAgent[j].Agent
	})

	byModel := make([]ModelTokenUsageSummary, 0, len(modelTotals))
	for _, m := range modelTotals {
		if m.TotalTokens > 0 {
			m.EstimatedCostUSD = roundUSD(m.EstimatedCostUSD)
			byModel = append(byModel, *m)
		}
	}
	sort.Slice(byModel, func(i, j int) bool {
		if byModel[i].EstimatedCostUSD != byModel[j].EstimatedCostUSD {
			return byModel[i].EstimatedCostUSD > byModel[j].EstimatedCostUSD
		}
		if byModel[i].TotalTokens != byModel[j].TotalTokens {
			return byModel[i].TotalTokens > byModel[j].TotalTokens
		}
		return byModel[i].Model < byModel[j].Model
	})

	var dateKeys []string
	if days > 0 && days <= 90 {
		for i := 0; i < days; i++ {
			dateKeys = append(dateKeys, cutoffTime.AddDate(0, 0, i).Format("2006-01-02"))
		}
	} else {
		for k := range dailyByDate {
			dateKeys = append(dateKeys, k)
		}
		sort.Strings(dateKeys)
	}

	daily := make([]DailyTokenUsage, 0, len(dateKeys))
	for _, dateKey := range dateKeys {
		entry := DailyTokenUsage{
			Date:    dateKey,
			ByAgent: []DailyAgentTokenUsage{},
		}
		if agentMap := dailyByDate[dateKey]; len(agentMap) > 0 {
			for agent, b := range agentMap {
				if b.TotalTokens <= 0 {
					continue
				}
				entry.InputTokens += b.InputTokens
				entry.OutputTokens += b.OutputTokens
				entry.CacheReadTokens += b.CacheReadTokens
				entry.CacheWriteTokens += b.CacheWriteTokens
				entry.TotalTokens += b.TotalTokens
				entry.EstimatedCostUSD += b.EstimatedCostUSD
				entry.ByAgent = append(entry.ByAgent, DailyAgentTokenUsage{
					Agent:            agent,
					InputTokens:      b.InputTokens,
					OutputTokens:     b.OutputTokens,
					CacheReadTokens:  b.CacheReadTokens,
					CacheWriteTokens: b.CacheWriteTokens,
					TotalTokens:      b.TotalTokens,
					EstimatedCostUSD: roundUSD(b.EstimatedCostUSD),
				})
			}
			entry.EstimatedCostUSD = roundUSD(entry.EstimatedCostUSD)
			sort.Slice(entry.ByAgent, func(i, j int) bool {
				if entry.ByAgent[i].TotalTokens != entry.ByAgent[j].TotalTokens {
					return entry.ByAgent[i].TotalTokens > entry.ByAgent[j].TotalTokens
				}
				return entry.ByAgent[i].Agent < entry.ByAgent[j].Agent
			})
		}
		daily = append(daily, entry)
	}

	h.mu.Lock()
	hostID := h.db.HostID
	h.mu.Unlock()

	return HostTokenUsageResponse{
		HostID:      hostID,
		GeneratedAt: now.UTC().Format(time.RFC3339),
		Days:        days,
		Today:       todayTotals,
		Totals:      periodTotals,
		ByAgent:     byAgent,
		ByModel:     byModel,
		Daily:       daily,
	}
}

// MARK: - Live Per-Session Token Usage Refresh

// refreshLiveSessionTokenUsage updates TokenUsage for running AI agent sessions
// outside h.mu, throttled so 1s tmux polling stays lightweight.
func (h *Host) refreshLiveSessionTokenUsage(force bool) {
	now := time.Now()
	h.tokenMu.Lock()
	if !force && !h.lastTokenRefresh.IsZero() && now.Sub(h.lastTokenRefresh) < tokenRefreshMinInterval {
		h.tokenMu.Unlock()
		return
	}
	if h.tokenRefreshRunning {
		h.tokenMu.Unlock()
		return
	}
	h.tokenRefreshRunning = true
	h.lastTokenRefresh = now
	h.tokenMu.Unlock()

	defer func() {
		h.tokenMu.Lock()
		h.tokenRefreshRunning = false
		h.tokenMu.Unlock()
	}()

	h.mu.Lock()
	var active []sessionSnapshotInfo
	var allLive []sessionSnapshotInfo
	for id, s := range h.db.Sessions {
		if s == nil || s.State != "running" {
			continue
		}
		snap := sessionSnapshotInfo{
			id:        id,
			cwd:       s.Cwd,
			agent:     s.Agent,
			lastAgent: s.LastAgent,
			createdAt: parseSessionTimestamp(s.CreatedAt),
		}
		allLive = append(allLive, snap)
		if isTokenTrackedAgent(s.Agent) {
			active = append(active, snap)
		}
	}
	h.mu.Unlock()

	if len(active) == 0 {
		return
	}

	homeDir := h.hostHomeDir()
	if homeDir == "" {
		return
	}

	type usageUpdate struct {
		id    string
		agent string
		usage *SessionTokenUsage
	}
	var updates []usageUpdate

	for _, target := range active {
		agentLower := strings.ToLower(target.agent)
		var siblings []sessionSnapshotInfo
		for _, other := range allLive {
			if other.id != target.id {
				siblings = append(siblings, other)
			}
		}

		// Re-resolve instead of blindly reusing the binding: Codex/Claude can
		// switch conversations without restarting their process, and a stale
		// binding would keep reporting the previous session's token usage.
		paneOutput := h.capturePaneTextForCorrelation(target.id)
		repoRoot := ""
		if agentLower == "codex" && target.cwd != "" {
			repoRoot = resolveGitRepoRoot(context.Background(), target.cwd)
		}
		transcriptPath := h.resolveSessionTokenTranscript(target, siblings, homeDir, paneOutput, repoRoot)
		if transcriptPath == "" {
			continue
		}
		info, err := os.Stat(transcriptPath)
		if err != nil || info.IsDir() || info.Size() == 0 {
			continue
		}
		parsed, ok := h.parseTokenFileCached(agentLower, transcriptPath, info)
		if !ok || parsed.session.TotalTokens <= 0 {
			continue
		}
		usageCopy := parsed.session
		if agentLower == "grok" {
			enrichGrokLiveSessionContext(filepath.Dir(transcriptPath), &usageCopy)
		}
		updates = append(updates, usageUpdate{
			id:    target.id,
			agent: target.agent,
			usage: &usageCopy,
		})
	}

	if len(updates) == 0 {
		return
	}

	h.mu.Lock()
	changed := false
	for _, u := range updates {
		s := h.db.Sessions[u.id]
		if s == nil || s.State != "running" || !strings.EqualFold(s.Agent, u.agent) {
			continue
		}
		if !sessionTokenUsageEqual(s.TokenUsage, u.usage) {
			s.TokenUsage = cloneSessionTokenUsage(u.usage)
			changed = true
			h.broadcastLocked(u.id, map[string]any{
				"type":       "session.metadata",
				"cwd":        s.Cwd,
				"gitBranch":  s.GitBranch,
				"agent":      s.Agent,
				"tokenUsage": s.TokenUsage,
			})
		}
	}
	if changed {
		_ = h.saveLocked()
	}
	h.mu.Unlock()
}

func (h *Host) boundTranscriptForAgent(sessionID, agentLower, homeDir string) string {
	bound := h.boundTranscriptForSession(sessionID)
	if bound == "" {
		return ""
	}
	var expectedRoot string
	switch agentLower {
	case "claude":
		expectedRoot = canonicalDirPath(filepath.Join(homeDir, ".claude", "projects"))
	case "codex":
		expectedRoot = canonicalDirPath(filepath.Join(homeDir, ".codex", "sessions"))
	case "agy":
		expectedRoot = canonicalDirPath(filepath.Join(homeDir, ".gemini", "antigravity-cli", "brain"))
	case "grok":
		expectedRoot = canonicalDirPath(filepath.Join(homeDir, ".grok", "sessions"))
	default:
		return ""
	}
	if expectedRoot == "" || !strings.HasPrefix(bound, expectedRoot+string(filepath.Separator)) {
		return ""
	}
	if info, err := os.Stat(bound); err == nil && !info.IsDir() && info.Size() > 0 {
		return bound
	}
	return ""
}

func (h *Host) clearSessionTranscriptBinding(sessionID string) {
	h.diffMu.Lock()
	defer h.diffMu.Unlock()
	if h.sessionTranscripts != nil {
		delete(h.sessionTranscripts, sessionID)
	}
}

func (h *Host) resolveSessionTokenTranscript(
	target sessionSnapshotInfo,
	siblings []sessionSnapshotInfo,
	homeDir string,
	paneOutput string,
	repoRoot string,
) string {
	switch strings.ToLower(target.agent) {
	case "claude", "codex":
		return h.resolveSessionTranscript(target, siblings, homeDir, paneOutput, repoRoot)
	case "agy":
		return h.resolveSessionAgyTranscript(target, siblings, homeDir, paneOutput)
	case "grok":
		return h.resolveSessionGrokUsagePath(target, siblings, homeDir)
	default:
		return ""
	}
}

// MARK: - Antigravity (agy) Session-to-Transcript Resolution

func (h *Host) resolveSessionAgyTranscript(
	target sessionSnapshotInfo,
	siblings []sessionSnapshotInfo,
	homeDir string,
	paneOutput string,
) string {
	if homeDir == "" || !strings.EqualFold(target.agent, "agy") {
		return ""
	}
	agyRoot := filepath.Join(homeDir, ".gemini", "antigravity-cli")
	brainRoot := filepath.Join(agyRoot, "brain")
	if info, err := os.Stat(brainRoot); err != nil || !info.IsDir() {
		return ""
	}

	procInfo := h.inspectPaneAgentProcesses(target.id, "agy")
	bound := h.boundTranscriptForAgent(target.id, "agy", homeDir)

	// 1. Explicit CLI conversation/session ID.
	if procInfo.explicitSessionID != "" {
		candidate := canonicalFilePath(filepath.Join(brainRoot, procInfo.explicitSessionID, ".system_generated", "logs", "transcript.jsonl"))
		if info, err := os.Stat(candidate); err == nil && !info.IsDir() && info.Size() > 0 {
			if h.bindSessionTranscript(target.id, candidate) {
				return candidate
			}
		}
	}

	// 2. Prefer the conversation currently held open by this pane's agy process.
	// agy can start a new conversation without restarting, so the binding must
	// not outrank a live presence/lock or brain file descriptor.
	var openPaths []string
	for _, convID := range openAgyConversationIDsForPIDs(procInfo.pids, agyRoot) {
		candidate := canonicalFilePath(filepath.Join(brainRoot, convID, ".system_generated", "logs", "transcript.jsonl"))
		if info, err := os.Stat(candidate); err == nil && !info.IsDir() && info.Size() > 0 {
			openPaths = append(openPaths, candidate)
		}
	}
	openPaths = newestTranscriptPaths(openPaths)
	if path, ok := preferredOpenTranscriptPath(bound, openPaths); ok {
		if path == bound || h.bindSessionTranscript(target.id, path) {
			if len(openPaths) == 1 {
				h.rememberResume(target.id, "agy", transcriptKey("agy", path))
			}
			return path
		}
	}

	// 3. Reuse the binding only when there is no newer live conversation.
	if bound != "" {
		if info, err := os.Stat(bound); err == nil && !info.IsDir() && info.Size() > 0 {
			return bound
		}
	}

	// 4. Match via ~/.gemini/antigravity-cli/history.jsonl entries for this workspace.
	minCreatedTime := target.createdAt
	if !procInfo.earliestStart.IsZero() && procInfo.earliestStart.After(minCreatedTime) {
		minCreatedTime = procInfo.earliestStart
	}
	if !minCreatedTime.IsZero() {
		minCreatedTime = minCreatedTime.Add(-5 * time.Second)
	}

	canonCwd := canonicalDirPath(target.cwd)
	historyPath := filepath.Join(agyRoot, "history.jsonl")
	type agyCandidate struct {
		path    string
		modTime time.Time
	}
	var candidates []agyCandidate
	seen := map[string]bool{}

	_ = scanJSONLLines(historyPath, func(line []byte) {
		var rec struct {
			ConversationID string `json:"conversationId"`
			Workspace      string `json:"workspace"`
			Timestamp      int64  `json:"timestamp"`
		}
		if json.Unmarshal(line, &rec) != nil || rec.ConversationID == "" {
			return
		}
		if canonCwd != "" && rec.Workspace != "" {
			if canonicalDirPath(rec.Workspace) != canonCwd {
				return
			}
		}
		transcriptPath := canonicalFilePath(filepath.Join(brainRoot, rec.ConversationID, ".system_generated", "logs", "transcript.jsonl"))
		if seen[transcriptPath] {
			return
		}
		seen[transcriptPath] = true
		if owner := h.transcriptOwner(transcriptPath); owner != "" && owner != target.id {
			return
		}
		info, err := os.Stat(transcriptPath)
		if err != nil || info.IsDir() || info.Size() == 0 {
			return
		}
		if !minCreatedTime.IsZero() && info.ModTime().Before(minCreatedTime) {
			return
		}
		candidates = append(candidates, agyCandidate{path: transcriptPath, modTime: info.ModTime()})
	})

	if len(candidates) == 0 {
		return ""
	}
	sort.Slice(candidates, func(i, j int) bool {
		return candidates[i].modTime.After(candidates[j].modTime)
	})
	if len(candidates) > 12 {
		candidates = candidates[:12]
	}

	var siblingPanes []string
	for _, sib := range siblings {
		if sib.id == target.id || !strings.EqualFold(sib.agent, "agy") {
			continue
		}
		if canonCwd == "" || canonicalDirPath(sib.cwd) == canonCwd {
			siblingPanes = append(siblingPanes, h.capturePaneTextForCorrelation(sib.id))
		}
	}

	if paneOutput != "" {
		bestIdx := -1
		bestScore := 0
		tied := false
		maxCheck := min(len(candidates), 8)
		for i := 0; i < maxCheck; i++ {
			score := scoreAgyTranscriptAgainstPane(candidates[i].path, paneOutput)
			if score <= 0 {
				continue
			}
			contested := false
			for _, sibPane := range siblingPanes {
				if sibPane != "" && scoreAgyTranscriptAgainstPane(candidates[i].path, sibPane) >= score {
					contested = true
					break
				}
			}
			if contested {
				continue
			}
			if score > bestScore {
				bestScore = score
				bestIdx = i
				tied = false
			} else if score == bestScore {
				tied = true
			}
		}
		if bestIdx >= 0 && bestScore > 0 && !tied {
			if h.bindSessionTranscript(target.id, candidates[bestIdx].path) {
				return candidates[bestIdx].path
			}
		}
	}

	if len(siblingPanes) > 0 {
		return ""
	}
	if len(candidates) == 1 {
		if h.bindSessionTranscript(target.id, candidates[0].path) {
			return candidates[0].path
		}
	}
	return ""
}

func openAgyConversationIDsForPIDs(pids []int, agyRoot string) []string {
	if len(pids) == 0 || agyRoot == "" {
		return nil
	}
	pidStrs := make([]string, 0, len(pids))
	for _, pid := range pids {
		pidStrs = append(pidStrs, strconv.Itoa(pid))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "lsof", "-Fn", "-p", strings.Join(pidStrs, ",")).Output()
	if err != nil && len(out) == 0 {
		return nil
	}
	canonPresence := canonicalDirPath(filepath.Join(agyRoot, "presence")) + string(filepath.Separator)
	canonBrain := canonicalDirPath(filepath.Join(agyRoot, "brain")) + string(filepath.Separator)
	var ids []string
	seen := map[string]bool{}
	for _, line := range strings.Split(string(out), "\n") {
		if !strings.HasPrefix(line, "n/") {
			continue
		}
		p := canonicalFilePath(line[1:])
		var convID string
		switch {
		case strings.HasPrefix(p, canonPresence) && strings.HasSuffix(p, ".lock"):
			base := strings.TrimSuffix(filepath.Base(p), ".lock")
			if isValidAgentSessionID(base) {
				convID = base
			}
		case strings.HasPrefix(p, canonBrain):
			rel := strings.TrimPrefix(p, canonBrain)
			if slash := strings.IndexByte(rel, filepath.Separator); slash > 0 {
				cand := rel[:slash]
				if isValidAgentSessionID(cand) {
					convID = cand
				}
			}
		}
		if convID != "" && !seen[convID] {
			seen[convID] = true
			ids = append(ids, convID)
		}
	}
	return ids
}

func scoreAgyTranscriptAgainstPane(jsonlPath, paneOutput string) int {
	lines, _, err := readJSONLTailLines(jsonlPath, 512<<10)
	if err != nil || len(lines) == 0 {
		return 0
	}
	score := 0
	checked := 0
	seenTokens := map[string]bool{}
	for i := len(lines) - 1; i >= 0 && checked < 40; i-- {
		var rec struct {
			Type    string `json:"type"`
			Content string `json:"content"`
		}
		if json.Unmarshal([]byte(lines[i]), &rec) != nil || rec.Content == "" {
			continue
		}
		if rec.Type != "USER_INPUT" && rec.Type != "PLANNER_RESPONSE" {
			continue
		}
		anchor := transcriptAnchorSnippet(rec.Content)
		if anchor == "" {
			continue
		}
		checked++
		if strings.Contains(paneOutput, anchor) {
			if rec.Type == "USER_INPUT" {
				score += 6
			} else {
				score += 4
			}
		} else {
			for _, tok := range distinctiveAnchorTokens(anchor) {
				if seenTokens[tok] {
					continue
				}
				seenTokens[tok] = true
				if strings.Contains(paneOutput, tok) {
					score += 2
				}
			}
		}
	}
	return score
}

// MARK: - Cached Transcript Token Parsers (Claude, Codex, Antigravity)

func (h *Host) parseTokenFileCached(agent, path string, info os.FileInfo) (parsedTokenFile, bool) {
	if info == nil {
		var err error
		info, err = os.Stat(path)
		if err != nil {
			return parsedTokenFile{}, false
		}
	}
	size := info.Size()
	modTime := info.ModTime()

	h.tokenMu.Lock()
	if h.tokenFileCache != nil {
		if cached, ok := h.tokenFileCache[path]; ok && cached.agent == agent && cached.size == size && cached.modTime.Equal(modTime) {
			h.tokenMu.Unlock()
			return cached, true
		}
	}
	h.tokenMu.Unlock()

	var parsed parsedTokenFile
	var ok bool
	switch agent {
	case "claude":
		parsed, ok = parseClaudeTokenFile(path, modTime)
	case "codex":
		parsed, ok = parseCodexTokenFile(path, modTime)
	case "agy":
		parsed, ok = parseAgyTokenFile(path, modTime)
	case "grok":
		parsed, ok = parseGrokTokenFile(path, modTime)
	default:
		return parsedTokenFile{}, false
	}
	if !ok {
		return parsedTokenFile{}, false
	}
	parsed.size = size
	parsed.modTime = modTime
	parsed.agent = agent
	entryBytes := parsedTokenFileBytes(parsed)

	h.tokenMu.Lock()
	if h.tokenFileCache == nil {
		h.tokenFileCache = map[string]parsedTokenFile{}
	}
	if existing, ok := h.tokenFileCache[path]; ok {
		h.tokenFileCacheBytes -= parsedTokenFileBytes(existing)
		if h.tokenFileCacheBytes < 0 {
			h.tokenFileCacheBytes = 0
		}
	}
	if len(h.tokenFileCache) >= maxTokenFileCacheEntries ||
		h.tokenFileCacheBytes+entryBytes > maxTokenFileCacheBytes {
		h.tokenFileCache = map[string]parsedTokenFile{}
		h.tokenFileCacheBytes = 0
	}
	h.tokenFileCache[path] = parsed
	h.tokenFileCacheBytes += entryBytes
	h.tokenMu.Unlock()

	return parsed, true
}

func parsedTokenFileBytes(parsed parsedTokenFile) int64 {
	total := int64(len(parsed.agent) + 64)
	for dateKey := range parsed.byDay {
		total += int64(len(dateKey) + 64)
	}
	for dateKey, models := range parsed.byDayModel {
		total += int64(len(dateKey) + 32)
		for model := range models {
			total += int64(len(model) + 96)
		}
	}
	return total
}

func scanJSONLLines(path string, fn func(line []byte)) error {
	_, err := scanJSONLLinesBounded(path, maxTranscriptLineBytes, fn)
	return err
}

func inferClaudeContextWindow(model string, contextTokens int64) int64 {
	if contextTokens > 200_000 {
		return 1_000_000
	}
	lower := strings.ToLower(model)
	if strings.Contains(lower, "claude") {
		if strings.Contains(lower, "[1m]") || strings.Contains(lower, "-1m") {
			return 1_000_000
		}
		return 200_000
	}
	return 0
}

func parseClaudeTokenFile(path string, fallbackTime time.Time) (parsedTokenFile, bool) {
	type msgEntry struct {
		order        int
		input        int64
		output       int64
		cacheRead    int64
		cacheWrite   int64
		cacheWrite5m int64
		cacheWrite1h int64
		model        string
		ts           time.Time
		tsRaw        string
	}
	byMsgID := map[string]msgEntry{}
	var orderCounter int

	err := scanJSONLLines(path, func(line []byte) {
		if !bytes.Contains(line, []byte(`"usage"`)) {
			return
		}
		var rec struct {
			Type      string `json:"type"`
			UUID      string `json:"uuid"`
			Timestamp string `json:"timestamp"`
			Message   struct {
				ID    string `json:"id"`
				Model string `json:"model"`
				Usage *struct {
					InputTokens              int64 `json:"input_tokens"`
					OutputTokens             int64 `json:"output_tokens"`
					CacheCreationInputTokens int64 `json:"cache_creation_input_tokens"`
					CacheReadInputTokens     int64 `json:"cache_read_input_tokens"`
					CacheCreation            *struct {
						Ephemeral5mInputTokens int64 `json:"ephemeral_5m_input_tokens"`
						Ephemeral1hInputTokens int64 `json:"ephemeral_1h_input_tokens"`
					} `json:"cache_creation"`
				} `json:"usage"`
			} `json:"message"`
		}
		if json.Unmarshal(line, &rec) != nil || rec.Type != "assistant" || rec.Message.Usage == nil {
			return
		}
		u := rec.Message.Usage
		if u.InputTokens+u.OutputTokens+u.CacheCreationInputTokens+u.CacheReadInputTokens <= 0 {
			return
		}
		key := rec.Message.ID
		if key == "" {
			key = rec.UUID
		}
		orderCounter++
		if key == "" {
			key = "line-" + strconv.Itoa(orderCounter)
		}
		ts := parseSessionTimestamp(rec.Timestamp)
		cw5m := u.CacheCreationInputTokens
		cw1h := int64(0)
		if u.CacheCreation != nil && (u.CacheCreation.Ephemeral5mInputTokens > 0 || u.CacheCreation.Ephemeral1hInputTokens > 0) {
			cw5m = u.CacheCreation.Ephemeral5mInputTokens
			cw1h = u.CacheCreation.Ephemeral1hInputTokens
			if rem := u.CacheCreationInputTokens - (cw5m + cw1h); rem > 0 {
				cw5m += rem
			}
		}
		next := msgEntry{
			order:        orderCounter,
			input:        u.InputTokens,
			output:       u.OutputTokens,
			cacheRead:    u.CacheReadInputTokens,
			cacheWrite:   u.CacheCreationInputTokens,
			cacheWrite5m: cw5m,
			cacheWrite1h: cw1h,
			model:        rec.Message.Model,
			ts:           ts,
			tsRaw:        rec.Timestamp,
		}
		if prev, exists := byMsgID[key]; exists {
			// Streaming updates for the same message.id monotonically grow output_tokens;
			// preserve the entry with the highest total/output.
			prevSum := prev.input + prev.output + prev.cacheRead + prev.cacheWrite
			nextSum := next.input + next.output + next.cacheRead + next.cacheWrite
			if next.output < prev.output || (next.output == prev.output && nextSum < prevSum) {
				return
			}
			next.order = prev.order
		}
		byMsgID[key] = next
	})
	if err != nil {
		return parsedTokenFile{}, false
	}

	entries := make([]msgEntry, 0, len(byMsgID))
	for _, e := range byMsgID {
		entries = append(entries, e)
	}
	sort.Slice(entries, func(i, j int) bool {
		return entries[i].order < entries[j].order
	})

	byDay := map[string]tokenBucket{}
	byDayModel := map[string]map[string]modelTokenBucket{}
	var session SessionTokenUsage
	var sessionCost float64
	for _, e := range entries {
		total := e.input + e.output + e.cacheRead + e.cacheWrite
		ctxTokens := e.input + e.cacheRead + e.cacheWrite
		cost, priced := estimateTurnCostUSD("claude", e.model, e.input, e.output, e.cacheRead, e.cacheWrite5m, e.cacheWrite1h, ctxTokens)
		unpriced := int64(0)
		if !priced {
			unpriced = total
		}
		session.InputTokens += e.input
		session.OutputTokens += e.output
		session.CacheReadTokens += e.cacheRead
		session.CacheWriteTokens += e.cacheWrite
		session.TotalTokens += total
		session.ContextTokens = ctxTokens
		sessionCost += cost
		if e.model != "" {
			session.Model = e.model
		}
		if e.tsRaw != "" {
			session.UpdatedAt = e.tsRaw
		}
		if dayKey := localDateKey(e.ts, fallbackTime); dayKey != "" {
			delta := tokenBucket{
				InputTokens:      e.input,
				OutputTokens:     e.output,
				CacheReadTokens:  e.cacheRead,
				CacheWriteTokens: e.cacheWrite,
				TotalTokens:      total,
				EstimatedCostUSD: cost,
				UnpricedTokens:   unpriced,
			}
			b := byDay[dayKey]
			b.add(delta)
			byDay[dayKey] = b
			addModelDayBucket(byDayModel, dayKey, e.model, delta, priced)
		}
	}
	session.EstimatedCostUSD = roundUSD(sessionCost)
	session.ContextWindow = inferClaudeContextWindow(session.Model, session.ContextTokens)
	if session.UpdatedAt == "" && !fallbackTime.IsZero() && session.TotalTokens > 0 {
		session.UpdatedAt = fallbackTime.UTC().Format(time.RFC3339)
	}
	return parsedTokenFile{
		session:    session,
		byDay:      byDay,
		byDayModel: byDayModel,
	}, true
}

type codexUsageRaw struct {
	InputTokens           int64 `json:"input_tokens"`
	CachedInputTokens     int64 `json:"cached_input_tokens"`
	CacheWriteInputTokens int64 `json:"cache_write_input_tokens"`
	OutputTokens          int64 `json:"output_tokens"`
	ReasoningOutputTokens int64 `json:"reasoning_output_tokens"`
	TotalTokens           int64 `json:"total_tokens"`
}

func normalizeCodexBucket(u codexUsageRaw) tokenBucket {
	cacheRead := u.CachedInputTokens
	cacheWrite := u.CacheWriteInputTokens
	uncachedInput := u.InputTokens - cacheRead
	if uncachedInput < 0 {
		uncachedInput = 0
	}
	output := u.OutputTokens
	total := u.TotalTokens
	if total <= 0 {
		total = uncachedInput + cacheRead + cacheWrite + output
	}
	return tokenBucket{
		InputTokens:      uncachedInput,
		OutputTokens:     output,
		CacheReadTokens:  cacheRead,
		CacheWriteTokens: cacheWrite,
		TotalTokens:      total,
	}
}

func diffTokenBucket(curr, prev tokenBucket) tokenBucket {
	clamp := func(v int64) int64 {
		if v < 0 {
			return 0
		}
		return v
	}
	d := tokenBucket{
		InputTokens:      clamp(curr.InputTokens - prev.InputTokens),
		OutputTokens:     clamp(curr.OutputTokens - prev.OutputTokens),
		CacheReadTokens:  clamp(curr.CacheReadTokens - prev.CacheReadTokens),
		CacheWriteTokens: clamp(curr.CacheWriteTokens - prev.CacheWriteTokens),
		TotalTokens:      clamp(curr.TotalTokens - prev.TotalTokens),
	}
	if d.TotalTokens == 0 {
		d.TotalTokens = d.InputTokens + d.OutputTokens + d.CacheReadTokens + d.CacheWriteTokens
	}
	return d
}

func parseCodexTokenFile(path string, fallbackTime time.Time) (parsedTokenFile, bool) {
	byDay := map[string]tokenBucket{}
	byDayModel := map[string]map[string]modelTokenBucket{}
	var prevCum tokenBucket
	var session SessionTokenUsage

	err := scanJSONLLines(path, func(line []byte) {
		hasTokenCount := bytes.Contains(line, []byte(`"token_count"`))
		hasTurnCtx := bytes.Contains(line, []byte(`"turn_context"`))
		hasSessionMeta := bytes.Contains(line, []byte(`"session_meta"`))
		if !hasTokenCount && !hasTurnCtx && !hasSessionMeta {
			return
		}
		var rec struct {
			Timestamp string          `json:"timestamp"`
			Type      string          `json:"type"`
			Payload   json.RawMessage `json:"payload"`
		}
		if json.Unmarshal(line, &rec) != nil {
			return
		}
		switch rec.Type {
		case "turn_context", "session_meta":
			var meta struct {
				Model string `json:"model"`
			}
			if json.Unmarshal(rec.Payload, &meta) == nil && meta.Model != "" {
				session.Model = meta.Model
			}
		case "event_msg":
			var ev struct {
				Type string `json:"type"`
				Info *struct {
					TotalTokenUsage    *codexUsageRaw `json:"total_token_usage"`
					LastTokenUsage     *codexUsageRaw `json:"last_token_usage"`
					ModelContextWindow int64          `json:"model_context_window"`
				} `json:"info"`
			}
			if json.Unmarshal(rec.Payload, &ev) != nil || ev.Type != "token_count" || ev.Info == nil {
				return
			}
			ts := parseSessionTimestamp(rec.Timestamp)
			dayKey := localDateKey(ts, fallbackTime)
			ctxTokens := int64(0)
			if ev.Info.LastTokenUsage != nil && ev.Info.LastTokenUsage.InputTokens > 0 {
				ctxTokens = ev.Info.LastTokenUsage.InputTokens
				session.ContextTokens = ctxTokens
			}
			if ev.Info.TotalTokenUsage != nil {
				curr := normalizeCodexBucket(*ev.Info.TotalTokenUsage)
				var delta tokenBucket
				if curr.TotalTokens > prevCum.TotalTokens {
					delta = diffTokenBucket(curr, prevCum)
					prevCum = curr
				} else if curr.TotalTokens < prevCum.TotalTokens && ev.Info.LastTokenUsage != nil {
					delta = normalizeCodexBucket(*ev.Info.LastTokenUsage)
					prevCum = curr
				}
				if delta.TotalTokens > 0 && dayKey != "" {
					cost, priced := estimateTurnCostUSD(
						"codex",
						session.Model,
						delta.InputTokens,
						delta.OutputTokens,
						delta.CacheReadTokens,
						delta.CacheWriteTokens,
						0,
						ctxTokens,
					)
					delta.EstimatedCostUSD = cost
					if !priced {
						delta.UnpricedTokens = delta.TotalTokens
					}
					b := byDay[dayKey]
					b.add(delta)
					byDay[dayKey] = b
					addModelDayBucket(byDayModel, dayKey, session.Model, delta, priced)
				}
			}
			if ev.Info.ModelContextWindow > 0 {
				session.ContextWindow = ev.Info.ModelContextWindow
			}
			if rec.Timestamp != "" {
				session.UpdatedAt = rec.Timestamp
			}
		}
	})
	if err != nil {
		return parsedTokenFile{}, false
	}

	var totalBucket tokenBucket
	for _, b := range byDay {
		totalBucket.add(b)
	}
	if totalBucket.TotalTokens == 0 && prevCum.TotalTokens > 0 {
		totalBucket = prevCum
		cost, _ := estimateTurnCostUSD(
			"codex",
			session.Model,
			totalBucket.InputTokens,
			totalBucket.OutputTokens,
			totalBucket.CacheReadTokens,
			totalBucket.CacheWriteTokens,
			0,
			session.ContextTokens,
		)
		totalBucket.EstimatedCostUSD = cost
	}
	session.InputTokens = totalBucket.InputTokens
	session.OutputTokens = totalBucket.OutputTokens
	session.CacheReadTokens = totalBucket.CacheReadTokens
	session.CacheWriteTokens = totalBucket.CacheWriteTokens
	session.TotalTokens = totalBucket.TotalTokens
	session.EstimatedCostUSD = roundUSD(totalBucket.EstimatedCostUSD)
	if session.UpdatedAt == "" && !fallbackTime.IsZero() && session.TotalTokens > 0 {
		session.UpdatedAt = fallbackTime.UTC().Format(time.RFC3339)
	}

	return parsedTokenFile{
		session:    session,
		byDay:      byDay,
		byDayModel: byDayModel,
	}, true
}

func parseAgyTokenFile(path string, fallbackTime time.Time) (parsedTokenFile, bool) {
	type stepEntry struct {
		order     int
		input     int64
		cacheRead int64
		output    int64
		model     string
		ts        time.Time
		tsRaw     string
	}
	byStep := map[string]stepEntry{}
	orderCounter := 0

	err := scanJSONLLines(path, func(line []byte) {
		if !bytes.Contains(line, []byte(`"input_tokens"`)) && !bytes.Contains(line, []byte(`"output_tokens"`)) {
			return
		}
		var rec struct {
			StepIndex       int    `json:"step_index"`
			Model           string `json:"model"`
			CreatedAt       string `json:"created_at"`
			InputTokens     int64  `json:"input_tokens"`
			CacheReadTokens int64  `json:"cache_read_tokens"`
			OutputTokens    int64  `json:"output_tokens"`
		}
		if json.Unmarshal(line, &rec) != nil {
			return
		}
		if rec.InputTokens+rec.CacheReadTokens+rec.OutputTokens <= 0 {
			return
		}
		orderCounter++
		key := "line-" + strconv.Itoa(orderCounter)
		if rec.StepIndex > 0 {
			key = "step-" + strconv.Itoa(rec.StepIndex)
		}
		entry := stepEntry{
			order:     orderCounter,
			input:     rec.InputTokens,
			cacheRead: rec.CacheReadTokens,
			output:    rec.OutputTokens,
			model:     rec.Model,
			ts:        parseSessionTimestamp(rec.CreatedAt),
			tsRaw:     rec.CreatedAt,
		}
		if prev, exists := byStep[key]; exists {
			prevSum := prev.input + prev.cacheRead + prev.output
			nextSum := entry.input + entry.cacheRead + entry.output
			if nextSum < prevSum {
				return
			}
			entry.order = prev.order
		}
		byStep[key] = entry
	})
	if err != nil {
		return parsedTokenFile{}, false
	}

	entries := make([]stepEntry, 0, len(byStep))
	for _, e := range byStep {
		entries = append(entries, e)
	}
	sort.Slice(entries, func(i, j int) bool {
		return entries[i].order < entries[j].order
	})

	byDay := map[string]tokenBucket{}
	byDayModel := map[string]map[string]modelTokenBucket{}
	var session SessionTokenUsage
	var sessionCost float64
	for _, e := range entries {
		total := e.input + e.cacheRead + e.output
		ctxTokens := e.input + e.cacheRead
		cost, priced := estimateTurnCostUSD("agy", e.model, e.input, e.output, e.cacheRead, 0, 0, ctxTokens)
		unpriced := int64(0)
		if !priced {
			unpriced = total
		}
		session.InputTokens += e.input
		session.CacheReadTokens += e.cacheRead
		session.OutputTokens += e.output
		session.TotalTokens += total
		session.ContextTokens = ctxTokens
		sessionCost += cost
		if e.model != "" {
			session.Model = e.model
		}
		if e.tsRaw != "" {
			session.UpdatedAt = e.tsRaw
		}
		if dayKey := localDateKey(e.ts, fallbackTime); dayKey != "" {
			delta := tokenBucket{
				InputTokens:      e.input,
				CacheReadTokens:  e.cacheRead,
				OutputTokens:     e.output,
				TotalTokens:      total,
				EstimatedCostUSD: cost,
				UnpricedTokens:   unpriced,
			}
			b := byDay[dayKey]
			b.add(delta)
			byDay[dayKey] = b
			addModelDayBucket(byDayModel, dayKey, e.model, delta, priced)
		}
	}
	session.EstimatedCostUSD = roundUSD(sessionCost)
	if session.UpdatedAt == "" && !fallbackTime.IsZero() && session.TotalTokens > 0 {
		session.UpdatedAt = fallbackTime.UTC().Format(time.RFC3339)
	}

	return parsedTokenFile{
		session:    session,
		byDay:      byDay,
		byDayModel: byDayModel,
	}, true
}

// MARK: - Grok CLI Session Resolution & Token Parsing

const grokCostTicksPerUSD = 1e10

type grokSummaryMeta struct {
	SessionKind    string `json:"session_kind"`
	CurrentModelID string `json:"current_model_id"`
	ContextWindow  int64  `json:"context_window"`
}

func readGrokSummaryMeta(sessionDir string) (grokSummaryMeta, bool) {
	data, err := os.ReadFile(filepath.Join(sessionDir, "summary.json"))
	if err != nil || len(data) == 0 {
		return grokSummaryMeta{}, false
	}
	var meta grokSummaryMeta
	if json.Unmarshal(data, &meta) != nil {
		return grokSummaryMeta{}, false
	}
	return meta, true
}

func isGrokSubagentSessionDir(sessionDir string) bool {
	meta, ok := readGrokSummaryMeta(sessionDir)
	if !ok {
		return false
	}
	return strings.HasPrefix(strings.ToLower(strings.TrimSpace(meta.SessionKind)), "subagent")
}

func inferGrokContextWindow(model string, contextTokens int64) int64 {
	if contextTokens > 256_000 {
		return 500_000
	}
	lower := strings.ToLower(model)
	if strings.Contains(lower, "grok-4.3") || strings.Contains(lower, "grok-4-3") ||
		strings.Contains(lower, "grok-4.20") || strings.Contains(lower, "grok-4-20") {
		return 1_000_000
	}
	if strings.Contains(lower, "grok") {
		return 256_000
	}
	return 0
}

func readGrokLatestContextTokens(sessionDir string) int64 {
	updatesPath := filepath.Join(sessionDir, "updates.jsonl")
	lines, _, err := readJSONLTailLines(updatesPath, 64<<10)
	if err != nil || len(lines) == 0 {
		return 0
	}
	for i := len(lines) - 1; i >= 0; i-- {
		line := lines[i]
		if !strings.Contains(line, `"totalTokens"`) {
			continue
		}
		var rec struct {
			Params struct {
				Meta struct {
					TotalTokens int64 `json:"totalTokens"`
				} `json:"_meta"`
			} `json:"params"`
		}
		if json.Unmarshal([]byte(line), &rec) == nil && rec.Params.Meta.TotalTokens > 0 {
			return rec.Params.Meta.TotalTokens
		}
	}
	return 0
}

func enrichGrokLiveSessionContext(sessionDir string, usage *SessionTokenUsage) {
	if sessionDir == "" || usage == nil {
		return
	}
	if meta, ok := readGrokSummaryMeta(sessionDir); ok {
		if usage.Model == "" && meta.CurrentModelID != "" {
			usage.Model = meta.CurrentModelID
		}
		if meta.ContextWindow > 0 {
			usage.ContextWindow = meta.ContextWindow
		}
	}
	if ctxTokens := readGrokLatestContextTokens(sessionDir); ctxTokens > 0 {
		usage.ContextTokens = ctxTokens
	}
	if usage.ContextWindow <= 0 {
		usage.ContextWindow = inferGrokContextWindow(usage.Model, usage.ContextTokens)
	}
}

func (h *Host) resolveSessionGrokUsagePath(
	target sessionSnapshotInfo,
	siblings []sessionSnapshotInfo,
	homeDir string,
) string {
	if homeDir == "" || !strings.EqualFold(target.agent, "grok") {
		return ""
	}
	grokRoot := filepath.Join(homeDir, ".grok")
	sessionsRoot := filepath.Join(grokRoot, "sessions")
	if info, err := os.Stat(sessionsRoot); err != nil || !info.IsDir() {
		return ""
	}

	procInfo := h.inspectPaneAgentProcesses(target.id, "grok")
	bound := h.boundTranscriptForAgent(target.id, "grok", homeDir)

	// 1. Explicit CLI --resume / -r session ID.
	if procInfo.explicitSessionID != "" {
		if candidate := findGrokUsagePathBySessionID(sessionsRoot, procInfo.explicitSessionID, target.cwd); candidate != "" {
			if candidate == bound || h.bindSessionTranscript(target.id, candidate) {
				return candidate
			}
		}
	}

	// 2. Prefer the session currently held open by this pane's grok process.
	openPaths := newestTranscriptPaths(openGrokUsagePathsForPIDs(procInfo.pids, sessionsRoot))
	if path, ok := preferredOpenTranscriptPath(bound, openPaths); ok {
		if path == bound || h.bindSessionTranscript(target.id, path) {
			return path
		}
	}

	// 3. Fall back to ~/.grok/active_sessions.json matched by PID.
	activePaths := activeGrokUsagePathsForPIDs(grokRoot, sessionsRoot, procInfo.pids)
	if path, ok := preferredOpenTranscriptPath(bound, activePaths); ok {
		if path == bound || h.bindSessionTranscript(target.id, path) {
			return path
		}
	}

	// 4. Reuse existing binding when still valid.
	if bound != "" {
		if info, err := os.Stat(bound); err == nil && !info.IsDir() && info.Size() > 0 {
			return bound
		}
	}

	// 5. Fallback by CWD when this pane is the sole grok session in that directory.
	canonCwd := canonicalDirPath(target.cwd)
	if canonCwd == "" {
		return ""
	}
	for _, sib := range siblings {
		if sib.id != target.id && strings.EqualFold(sib.agent, "grok") && canonicalDirPath(sib.cwd) == canonCwd {
			return ""
		}
	}

	minCreatedTime := target.createdAt
	if !procInfo.earliestStart.IsZero() && procInfo.earliestStart.After(minCreatedTime) {
		minCreatedTime = procInfo.earliestStart
	}
	if !minCreatedTime.IsZero() {
		minCreatedTime = minCreatedTime.Add(-5 * time.Second)
	}

	var candidates []string
	cwdEntries, err := os.ReadDir(sessionsRoot)
	if err != nil {
		return ""
	}
	for _, cwdEntry := range cwdEntries {
		if !cwdEntry.IsDir() {
			continue
		}
		unescaped, err := url.PathUnescape(cwdEntry.Name())
		if err != nil || canonicalDirPath(unescaped) != canonCwd {
			continue
		}
		cwdDir := filepath.Join(sessionsRoot, cwdEntry.Name())
		sessionEntries, err := os.ReadDir(cwdDir)
		if err != nil {
			continue
		}
		for _, sessionEntry := range sessionEntries {
			if !sessionEntry.IsDir() {
				continue
			}
			sessionDir := filepath.Join(cwdDir, sessionEntry.Name())
			if isGrokSubagentSessionDir(sessionDir) {
				continue
			}
			usagePath := canonicalFilePath(filepath.Join(sessionDir, "usage.json"))
			if owner := h.transcriptOwner(usagePath); owner != "" && owner != target.id {
				continue
			}
			info, err := os.Stat(usagePath)
			if err != nil || info.IsDir() || info.Size() == 0 {
				continue
			}
			if !minCreatedTime.IsZero() && info.ModTime().Before(minCreatedTime) {
				continue
			}
			candidates = append(candidates, usagePath)
		}
	}
	if len(candidates) == 1 {
		if h.bindSessionTranscript(target.id, candidates[0]) {
			return candidates[0]
		}
	}
	return ""
}

func findGrokUsagePathBySessionID(sessionsRoot, sessionID, cwd string) string {
	if sessionsRoot == "" || sessionID == "" {
		return ""
	}
	checkDir := func(cwdDir string) string {
		sessionDir := filepath.Join(cwdDir, sessionID)
		if isGrokSubagentSessionDir(sessionDir) {
			return ""
		}
		usagePath := canonicalFilePath(filepath.Join(sessionDir, "usage.json"))
		if info, err := os.Stat(usagePath); err == nil && !info.IsDir() && info.Size() > 0 {
			return usagePath
		}
		return ""
	}
	if cwd != "" {
		for _, candidateCwd := range []string{cwd, canonicalDirPath(cwd)} {
			if candidateCwd == "" {
				continue
			}
			if found := checkDir(filepath.Join(sessionsRoot, url.PathEscape(candidateCwd))); found != "" {
				return found
			}
		}
	}
	entries, err := os.ReadDir(sessionsRoot)
	if err != nil {
		return ""
	}
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		if found := checkDir(filepath.Join(sessionsRoot, entry.Name())); found != "" {
			return found
		}
	}
	return ""
}

func openGrokUsagePathsForPIDs(pids []int, sessionsRoot string) []string {
	if len(pids) == 0 || sessionsRoot == "" {
		return nil
	}
	pidStrs := make([]string, 0, len(pids))
	for _, pid := range pids {
		pidStrs = append(pidStrs, strconv.Itoa(pid))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "lsof", "-Fn", "-p", strings.Join(pidStrs, ",")).Output()
	if err != nil && len(out) == 0 {
		return nil
	}
	canonRoot := canonicalDirPath(sessionsRoot) + string(filepath.Separator)
	var paths []string
	seen := map[string]bool{}
	for _, line := range strings.Split(string(out), "\n") {
		if !strings.HasPrefix(line, "n/") {
			continue
		}
		p := canonicalFilePath(line[1:])
		if !strings.HasPrefix(p, canonRoot) {
			continue
		}
		rel := strings.TrimPrefix(p, canonRoot)
		parts := strings.Split(rel, string(filepath.Separator))
		if len(parts) < 3 {
			continue
		}
		sessionDir := filepath.Join(canonRoot, parts[0], parts[1])
		if isGrokSubagentSessionDir(sessionDir) {
			continue
		}
		usagePath := canonicalFilePath(filepath.Join(sessionDir, "usage.json"))
		if seen[usagePath] {
			continue
		}
		if info, err := os.Stat(usagePath); err == nil && !info.IsDir() && info.Size() > 0 {
			seen[usagePath] = true
			paths = append(paths, usagePath)
		}
	}
	return paths
}

func activeGrokUsagePathsForPIDs(grokRoot, sessionsRoot string, pids []int) []string {
	if len(pids) == 0 || grokRoot == "" || sessionsRoot == "" {
		return nil
	}
	data, err := os.ReadFile(filepath.Join(grokRoot, "active_sessions.json"))
	if err != nil || len(data) == 0 {
		return nil
	}
	var records []struct {
		SessionID string `json:"session_id"`
		PID       int    `json:"pid"`
		Cwd       string `json:"cwd"`
		OpenedAt  string `json:"opened_at"`
	}
	if json.Unmarshal(data, &records) != nil {
		return nil
	}
	pidSet := make(map[int]bool, len(pids))
	for _, pid := range pids {
		pidSet[pid] = true
	}
	type matchedEntry struct {
		usagePath string
		openedAt  time.Time
		modTime   time.Time
	}
	var matched []matchedEntry
	seen := map[string]bool{}
	for _, rec := range records {
		if !pidSet[rec.PID] || rec.SessionID == "" {
			continue
		}
		usagePath := findGrokUsagePathBySessionID(sessionsRoot, rec.SessionID, rec.Cwd)
		if usagePath == "" || seen[usagePath] {
			continue
		}
		info, err := os.Stat(usagePath)
		if err != nil || info.IsDir() || info.Size() == 0 {
			continue
		}
		seen[usagePath] = true
		matched = append(matched, matchedEntry{
			usagePath: usagePath,
			openedAt:  parseSessionTimestamp(rec.OpenedAt),
			modTime:   info.ModTime(),
		})
	}
	sort.SliceStable(matched, func(i, j int) bool {
		if !matched[i].modTime.Equal(matched[j].modTime) {
			return matched[i].modTime.After(matched[j].modTime)
		}
		return matched[i].openedAt.After(matched[j].openedAt)
	})
	paths := make([]string, len(matched))
	for i, m := range matched {
		paths[i] = m.usagePath
	}
	return paths
}

type grokModelUsageRaw struct {
	InputTokens         int64 `json:"inputTokens"`
	OutputTokens        int64 `json:"outputTokens"`
	CachedReadTokens    int64 `json:"cachedReadTokens"`
	CacheCreationTokens int64 `json:"cacheCreationTokens"`
	ReasoningTokens     int64 `json:"reasoningTokens"`
	TotalTokens         int64 `json:"totalTokens"`
	ModelCalls          int64 `json:"modelCalls"`
	CostUsdTicks        int64 `json:"costUsdTicks"`
}

type grokTurnUsageRaw struct {
	TurnNumber          int                          `json:"turnNumber"`
	EndedAt             string                       `json:"endedAt"`
	InputTokens         int64                        `json:"inputTokens"`
	OutputTokens        int64                        `json:"outputTokens"`
	CachedReadTokens    int64                        `json:"cachedReadTokens"`
	CacheCreationTokens int64                        `json:"cacheCreationTokens"`
	ReasoningTokens     int64                        `json:"reasoningTokens"`
	TotalTokens         int64                        `json:"totalTokens"`
	ModelCalls          int64                        `json:"modelCalls"`
	CostUsdTicks        int64                        `json:"costUsdTicks"`
	PrimaryModelID      string                       `json:"primaryModelId"`
	ModelUsage          map[string]grokModelUsageRaw `json:"modelUsage"`
}

type grokUsageFile struct {
	SessionID string             `json:"sessionId"`
	UpdatedAt string             `json:"updatedAt"`
	Session   *grokTurnUsageRaw  `json:"session"`
	Turns     []grokTurnUsageRaw `json:"turns"`
}

func normalizeGrokBucket(u grokModelUsageRaw) tokenBucket {
	cacheRead := u.CachedReadTokens
	if cacheRead < 0 {
		cacheRead = 0
	}
	cacheWrite := u.CacheCreationTokens
	if cacheWrite < 0 {
		cacheWrite = 0
	}
	uncachedInput := u.InputTokens - cacheRead
	if cacheWrite > 0 && u.TotalTokens > 0 && u.InputTokens+u.OutputTokens == u.TotalTokens {
		uncachedInput -= cacheWrite
	}
	if uncachedInput < 0 {
		uncachedInput = 0
	}
	output := u.OutputTokens
	if output < 0 {
		output = 0
	}
	total := u.TotalTokens
	if total <= 0 {
		total = uncachedInput + cacheRead + cacheWrite + output
	}
	return tokenBucket{
		InputTokens:      uncachedInput,
		OutputTokens:     output,
		CacheReadTokens:  cacheRead,
		CacheWriteTokens: cacheWrite,
		TotalTokens:      total,
	}
}

func grokEntryCost(modelName string, raw grokModelUsageRaw, bucket tokenBucket) (float64, bool) {
	if raw.CostUsdTicks > 0 {
		return float64(raw.CostUsdTicks) / grokCostTicksPerUSD, true
	}
	ctxTokens := bucket.InputTokens + bucket.CacheReadTokens + bucket.CacheWriteTokens
	return estimateTurnCostUSD(
		"grok",
		modelName,
		bucket.InputTokens,
		bucket.OutputTokens,
		bucket.CacheReadTokens,
		bucket.CacheWriteTokens,
		0,
		ctxTokens,
	)
}

func parseGrokTokenFile(path string, fallbackTime time.Time) (parsedTokenFile, bool) {
	data, err := os.ReadFile(path)
	if err != nil || len(data) == 0 {
		return parsedTokenFile{}, false
	}
	var file grokUsageFile
	if json.Unmarshal(data, &file) != nil {
		return parsedTokenFile{}, false
	}

	byDay := map[string]tokenBucket{}
	byDayModel := map[string]map[string]modelTokenBucket{}
	var session SessionTokenUsage
	var sessionCost float64
	summedByModel := map[string]grokModelUsageRaw{}
	var summedTotal grokModelUsageRaw

	applyUsage := func(dayKey, modelName string, raw grokModelUsageRaw, tsRaw string) {
		bucket := normalizeGrokBucket(raw)
		if bucket.TotalTokens <= 0 {
			return
		}
		cost, priced := grokEntryCost(modelName, raw, bucket)
		bucket.EstimatedCostUSD = cost
		if !priced {
			bucket.UnpricedTokens = bucket.TotalTokens
		}

		session.InputTokens += bucket.InputTokens
		session.OutputTokens += bucket.OutputTokens
		session.CacheReadTokens += bucket.CacheReadTokens
		session.CacheWriteTokens += bucket.CacheWriteTokens
		session.TotalTokens += bucket.TotalTokens
		sessionCost += cost
		if modelName != "" {
			session.Model = modelName
		}
		if tsRaw != "" {
			session.UpdatedAt = tsRaw
		}

		if dayKey != "" {
			b := byDay[dayKey]
			b.add(bucket)
			byDay[dayKey] = b
			addModelDayBucket(byDayModel, dayKey, modelName, bucket, priced)
		}

		summedTotal.InputTokens += raw.InputTokens
		summedTotal.OutputTokens += raw.OutputTokens
		summedTotal.CachedReadTokens += raw.CachedReadTokens
		summedTotal.CacheCreationTokens += raw.CacheCreationTokens
		summedTotal.TotalTokens += raw.TotalTokens
		summedTotal.CostUsdTicks += raw.CostUsdTicks
		if modelName != "" {
			prev := summedByModel[modelName]
			prev.InputTokens += raw.InputTokens
			prev.OutputTokens += raw.OutputTokens
			prev.CachedReadTokens += raw.CachedReadTokens
			prev.CacheCreationTokens += raw.CacheCreationTokens
			prev.TotalTokens += raw.TotalTokens
			prev.CostUsdTicks += raw.CostUsdTicks
			summedByModel[modelName] = prev
		}
	}

	applyTurnBlock := func(turn grokTurnUsageRaw, tsRaw string) {
		dayKey := localDateKey(parseSessionTimestamp(tsRaw), fallbackTime)
		if len(turn.ModelUsage) > 0 {
			modelNames := make([]string, 0, len(turn.ModelUsage))
			for m := range turn.ModelUsage {
				modelNames = append(modelNames, m)
			}
			sort.Strings(modelNames)
			for _, m := range modelNames {
				applyUsage(dayKey, m, turn.ModelUsage[m], tsRaw)
			}
			return
		}
		raw := grokModelUsageRaw{
			InputTokens:         turn.InputTokens,
			OutputTokens:        turn.OutputTokens,
			CachedReadTokens:    turn.CachedReadTokens,
			CacheCreationTokens: turn.CacheCreationTokens,
			ReasoningTokens:     turn.ReasoningTokens,
			TotalTokens:         turn.TotalTokens,
			ModelCalls:          turn.ModelCalls,
			CostUsdTicks:        turn.CostUsdTicks,
		}
		applyUsage(dayKey, strings.TrimSpace(turn.PrimaryModelID), raw, tsRaw)
	}

	if len(file.Turns) > 0 {
		for _, turn := range file.Turns {
			tsRaw := turn.EndedAt
			if tsRaw == "" {
				tsRaw = file.UpdatedAt
			}
			applyTurnBlock(turn, tsRaw)
		}
		// Account for any in-flight tokens recorded in session totals ahead of turns.
		if file.Session != nil && file.Session.TotalTokens > summedTotal.TotalTokens {
			dayKey := localDateKey(parseSessionTimestamp(file.UpdatedAt), fallbackTime)
			if len(file.Session.ModelUsage) > 0 {
				modelNames := make([]string, 0, len(file.Session.ModelUsage))
				for m := range file.Session.ModelUsage {
					modelNames = append(modelNames, m)
				}
				sort.Strings(modelNames)
				for _, m := range modelNames {
					curr := file.Session.ModelUsage[m]
					prev := summedByModel[m]
					diff := grokModelUsageRaw{
						InputTokens:         max(int64(0), curr.InputTokens-prev.InputTokens),
						OutputTokens:        max(int64(0), curr.OutputTokens-prev.OutputTokens),
						CachedReadTokens:    max(int64(0), curr.CachedReadTokens-prev.CachedReadTokens),
						CacheCreationTokens: max(int64(0), curr.CacheCreationTokens-prev.CacheCreationTokens),
						TotalTokens:         max(int64(0), curr.TotalTokens-prev.TotalTokens),
						CostUsdTicks:        max(int64(0), curr.CostUsdTicks-prev.CostUsdTicks),
					}
					if diff.TotalTokens > 0 || diff.InputTokens+diff.OutputTokens > 0 {
						applyUsage(dayKey, m, diff, file.UpdatedAt)
					}
				}
			} else {
				diff := grokModelUsageRaw{
					InputTokens:         max(int64(0), file.Session.InputTokens-summedTotal.InputTokens),
					OutputTokens:        max(int64(0), file.Session.OutputTokens-summedTotal.OutputTokens),
					CachedReadTokens:    max(int64(0), file.Session.CachedReadTokens-summedTotal.CachedReadTokens),
					CacheCreationTokens: max(int64(0), file.Session.CacheCreationTokens-summedTotal.CacheCreationTokens),
					TotalTokens:         max(int64(0), file.Session.TotalTokens-summedTotal.TotalTokens),
					CostUsdTicks:        max(int64(0), file.Session.CostUsdTicks-summedTotal.CostUsdTicks),
				}
				applyUsage(dayKey, strings.TrimSpace(file.Session.PrimaryModelID), diff, file.UpdatedAt)
			}
		}
	} else if file.Session != nil {
		applyTurnBlock(*file.Session, file.UpdatedAt)
	}

	if file.Session != nil && strings.TrimSpace(file.Session.PrimaryModelID) != "" {
		session.Model = strings.TrimSpace(file.Session.PrimaryModelID)
	}
	if file.UpdatedAt != "" && session.TotalTokens > 0 {
		session.UpdatedAt = file.UpdatedAt
	} else if session.UpdatedAt == "" && !fallbackTime.IsZero() && session.TotalTokens > 0 {
		session.UpdatedAt = fallbackTime.UTC().Format(time.RFC3339)
	}
	session.EstimatedCostUSD = roundUSD(sessionCost)

	return parsedTokenFile{
		session:    session,
		byDay:      byDay,
		byDayModel: byDayModel,
	}, true
}
