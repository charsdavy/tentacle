package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	agentSessionCatalogTTL         = 15 * time.Second
	agentSessionCatalogMaxItems    = 2000
	agentSessionCatalogMaxPerRoot  = 800
	agentSessionCatalogScanBytes   = 8 << 20
	agentSessionCatalogScanBudget  = 3 * time.Second
	deepSearchCacheTTL             = 2 * time.Minute
	deepSearchCacheMaxEntries      = 8
	agentSessionCatalogDiskVersion = 1
	agentSessionCatalogDiskName    = "agent-session-catalog.json"
)

type agentSessionCatalogItem struct {
	ID                 string `json:"id"`
	Agent              string `json:"agent"`
	Title              string `json:"title"`
	Preview            string `json:"preview,omitempty"`
	Cwd                string `json:"cwd"`
	Branch             string `json:"branch,omitempty"`
	Model              string `json:"model,omitempty"`
	CreatedAt          string `json:"createdAt,omitempty"`
	UpdatedAt          string `json:"updatedAt"`
	MessageCount       int    `json:"messageCount"`
	TranscriptPath     string `json:"transcriptPath"`
	SessionKey         string `json:"sessionKey,omitempty"`
	ResumeCommand      string `json:"resumeCommand,omitempty"`
	Match              string `json:"match,omitempty"`
	ActiveSessionID    string `json:"activeSessionId,omitempty"`
	ActiveSessionState string `json:"activeSessionState,omitempty"`
	ActiveSessionTitle string `json:"activeSessionTitle,omitempty"`
	updated            time.Time
}

type agentSessionCatalogResponse struct {
	Sessions      []agentSessionCatalogItem `json:"sessions"`
	Total         int                       `json:"total"`
	HasMore       bool                      `json:"hasMore"`
	NextOffset    int                       `json:"nextOffset,omitempty"`
	DeepTruncated bool                      `json:"deepTruncated,omitempty"`
}

type agentSessionTranscriptResponse struct {
	ID         string           `json:"id"`
	Agent      string           `json:"agent"`
	Title      string           `json:"title"`
	Cwd        string           `json:"cwd"`
	Turns      []transcriptTurn `json:"turns"`
	HasMore    bool             `json:"hasMore"`
	NextBefore *int             `json:"nextBefore,omitempty"`
	TotalTurns int              `json:"totalTurns"`
	Truncated  bool             `json:"truncated"`
}

type catalogFile struct {
	path string
	info os.FileInfo
}

type deepSearchCacheEntry struct {
	at        time.Time
	items     []agentSessionCatalogItem
	truncated bool
}

type agentSessionCatalogDisk struct {
	Version  int                       `json:"version"`
	CachedAt time.Time                 `json:"cachedAt"`
	Items    []agentSessionCatalogItem `json:"items"`
}

func (h *Host) agentSessionCatalog(w http.ResponseWriter, r *http.Request) {
	query := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("q")))
	limit := 50
	if raw := strings.TrimSpace(r.URL.Query().Get("limit")); raw != "" {
		if parsed, err := strconv.Atoi(raw); err == nil && parsed > 0 {
			limit = min(parsed, 200)
		}
	}
	offset := 0
	if raw := strings.TrimSpace(r.URL.Query().Get("offset")); raw != "" {
		if parsed, err := strconv.Atoi(raw); err == nil && parsed > 0 {
			offset = parsed
		}
	}
	force := r.URL.Query().Get("refresh") == "1"
	deep := r.URL.Query().Get("deep") == "1"

	items := h.loadAgentSessionCatalog(force)
	deepTruncated := false
	var filtered []agentSessionCatalogItem
	if query == "" {
		filtered = items
	} else if deep {
		key := h.deepSearchCacheKey(query)
		if cached, truncated, ok := h.cachedDeepSearch(key); ok {
			filtered = cached
			deepTruncated = truncated
		} else {
			filtered, deepTruncated = h.computeDeepSearch(items, query)
			h.storeDeepSearch(key, filtered, deepTruncated)
		}
	} else {
		filtered = make([]agentSessionCatalogItem, 0, len(items))
		for _, item := range items {
			if catalogItemMatches(item, query) {
				filtered = append(filtered, item)
			}
		}
	}
	total := len(filtered)
	start := min(offset, total)
	end := min(start+limit, total)
	page := filtered[start:end]
	h.annotateCatalogActiveSessions(page)
	if page == nil {
		page = []agentSessionCatalogItem{}
	}
	response := agentSessionCatalogResponse{
		Sessions:      page,
		Total:         total,
		HasMore:       end < total,
		DeepTruncated: deepTruncated,
	}
	if response.HasMore {
		response.NextOffset = end
	}
	writeJSON(w, 200, response)
}

func (h *Host) agentSessionTranscript(w http.ResponseWriter, r *http.Request, id string) {
	items := h.loadAgentSessionCatalog(false)
	var item *agentSessionCatalogItem
	for index := range items {
		if items[index].ID == id {
			item = &items[index]
			break
		}
	}
	if item == nil {
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown agent session")
		return
	}

	limit := 0
	if raw := strings.TrimSpace(r.URL.Query().Get("turns")); raw != "" {
		parsed, err := strconv.Atoi(raw)
		if err != nil || parsed < 0 {
			fail(w, 400, "INVALID_REQUEST", "Invalid transcript turn limit")
			return
		}
		limit = parsed
	}
	var before *int
	if raw := strings.TrimSpace(r.URL.Query().Get("before")); raw != "" {
		parsed, err := strconv.Atoi(raw)
		if err != nil || parsed < 0 {
			fail(w, 400, "INVALID_REQUEST", "Invalid transcript cursor")
			return
		}
		before = &parsed
	}

	turns, truncated := h.cachedSessionTranscript(item.Agent, item.TranscriptPath, item.Cwd)
	page, hasMore, nextBefore, pageTruncated := paginateTranscriptPage(
		turns,
		before,
		limit,
		maxTranscriptPageBytes,
	)
	if page == nil {
		page = []transcriptTurn{}
	}
	writeJSON(w, 200, agentSessionTranscriptResponse{
		ID:         item.ID,
		Agent:      item.Agent,
		Title:      item.Title,
		Cwd:        item.Cwd,
		Turns:      page,
		HasMore:    hasMore,
		NextBefore: nextBefore,
		TotalTurns: len(turns),
		Truncated:  truncated || pageTruncated,
	})
}

func catalogItemMatches(item agentSessionCatalogItem, query string) bool {
	for _, value := range []string{item.Agent, item.Title, item.Preview, item.Cwd, item.Branch, item.Model, item.SessionKey} {
		if value != "" && strings.Contains(strings.ToLower(value), query) {
			return true
		}
	}
	return false
}

func (h *Host) computeDeepSearch(items []agentSessionCatalogItem, query string) ([]agentSessionCatalogItem, bool) {
	filtered := make([]agentSessionCatalogItem, 0, len(items))
	deadline := time.Now().Add(2 * time.Second)
	truncated := false
	for _, item := range items {
		if catalogItemMatches(item, query) {
			filtered = append(filtered, item)
			continue
		}
		if time.Now().After(deadline) {
			truncated = true
			continue
		}
		candidate := item
		if h.searchCatalogItemContent(&candidate, query) {
			filtered = append(filtered, candidate)
		}
	}
	return filtered, truncated
}

func (h *Host) deepSearchCacheKey(query string) string {
	h.sessionCatalogMu.Lock()
	generation := h.sessionCatalogGeneration
	h.sessionCatalogMu.Unlock()
	return query + "\x00" + strconv.FormatUint(generation, 10)
}

func (h *Host) cachedDeepSearch(key string) ([]agentSessionCatalogItem, bool, bool) {
	h.deepSearchMu.Lock()
	defer h.deepSearchMu.Unlock()
	entry, ok := h.deepSearchCache[key]
	if !ok {
		return nil, false, false
	}
	if time.Since(entry.at) > deepSearchCacheTTL {
		delete(h.deepSearchCache, key)
		return nil, false, false
	}
	return append([]agentSessionCatalogItem(nil), entry.items...), entry.truncated, true
}

func (h *Host) storeDeepSearch(key string, items []agentSessionCatalogItem, truncated bool) {
	h.deepSearchMu.Lock()
	defer h.deepSearchMu.Unlock()
	if h.deepSearchCache == nil {
		h.deepSearchCache = map[string]deepSearchCacheEntry{}
	}
	now := time.Now()
	for existingKey, entry := range h.deepSearchCache {
		if now.Sub(entry.at) > deepSearchCacheTTL {
			delete(h.deepSearchCache, existingKey)
		}
	}
	if len(h.deepSearchCache) >= deepSearchCacheMaxEntries {
		oldestKey := ""
		var oldest time.Time
		for existingKey, entry := range h.deepSearchCache {
			if oldestKey == "" || entry.at.Before(oldest) {
				oldestKey = existingKey
				oldest = entry.at
			}
		}
		if oldestKey != "" {
			delete(h.deepSearchCache, oldestKey)
		}
	}
	h.deepSearchCache[key] = deepSearchCacheEntry{
		at:        now,
		items:     append([]agentSessionCatalogItem(nil), items...),
		truncated: truncated,
	}
}

func (h *Host) searchCatalogItemContent(item *agentSessionCatalogItem, query string) bool {
	turns, _ := h.cachedSessionTranscript(item.Agent, item.TranscriptPath, item.Cwd)
	for _, turn := range turns {
		if snippet, ok := catalogMatchSnippet(turn.Text, query); ok {
			item.Match = snippet
			return true
		}
		for _, tool := range turn.Tools {
			for _, value := range []string{tool.Name, tool.Summary, tool.Detail, tool.Diff, tool.Output} {
				if snippet, ok := catalogMatchSnippet(value, query); ok {
					item.Match = snippet
					return true
				}
			}
		}
	}
	return false
}

func catalogMatchSnippet(text, query string) (string, bool) {
	if text == "" || query == "" {
		return "", false
	}
	index := strings.Index(strings.ToLower(text), query)
	if index < 0 {
		return "", false
	}
	start := index - 80
	if start < 0 {
		start = 0
	}
	for start > 0 && !utf8.RuneStart(text[start]) {
		start--
	}
	end := index + len(query) + 80
	if end > len(text) {
		end = len(text)
	}
	for end < len(text) && !utf8.RuneStart(text[end]) {
		end++
	}
	snippet := catalogSnippet(text[start:end], 240)
	if start > 0 {
		snippet = "…" + snippet
	}
	if end < len(text) {
		snippet += "…"
	}
	return snippet, true
}

func (h *Host) loadAgentSessionCatalog(force bool) []agentSessionCatalogItem {
	h.sessionCatalogMu.Lock()
	if !force && !h.sessionCatalogAt.IsZero() && time.Since(h.sessionCatalogAt) < agentSessionCatalogTTL {
		items := h.sessionCatalogItems
		h.sessionCatalogMu.Unlock()
		return items
	}
	if !force {
		if items, cachedAt, ok := h.loadAgentSessionCatalogFromDisk(); ok {
			h.sessionCatalogItems = items
			h.sessionCatalogAt = time.Now()
			h.sessionCatalogGeneration++
			h.sessionCatalogMu.Unlock()
			if time.Since(cachedAt) > agentSessionCatalogTTL {
				go h.refreshAgentSessionCatalogInBackground()
			}
			return items
		}
	}
	if h.sessionCatalogScanning {
		items := h.sessionCatalogItems
		h.sessionCatalogMu.Unlock()
		return items
	}
	h.sessionCatalogScanning = true
	h.sessionCatalogMu.Unlock()

	items := h.scanAgentSessionCatalog()

	h.sessionCatalogMu.Lock()
	h.sessionCatalogItems = items
	h.sessionCatalogAt = time.Now()
	h.sessionCatalogGeneration++
	h.sessionCatalogScanning = false
	h.sessionCatalogMu.Unlock()
	h.saveAgentSessionCatalog(items)
	return items
}

func (h *Host) refreshAgentSessionCatalogInBackground() {
	h.sessionCatalogMu.Lock()
	if h.sessionCatalogScanning {
		h.sessionCatalogMu.Unlock()
		return
	}
	h.sessionCatalogScanning = true
	h.sessionCatalogMu.Unlock()

	items := h.scanAgentSessionCatalog()

	h.sessionCatalogMu.Lock()
	h.sessionCatalogItems = items
	h.sessionCatalogAt = time.Now()
	h.sessionCatalogGeneration++
	h.sessionCatalogScanning = false
	h.sessionCatalogMu.Unlock()
	h.saveAgentSessionCatalog(items)
}

func (h *Host) agentSessionCatalogDiskPath() string {
	if h.dir == "" {
		return ""
	}
	return filepath.Join(h.dir, agentSessionCatalogDiskName)
}

func (h *Host) loadAgentSessionCatalogFromDisk() ([]agentSessionCatalogItem, time.Time, bool) {
	path := h.agentSessionCatalogDiskPath()
	if path == "" {
		return nil, time.Time{}, false
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, time.Time{}, false
	}
	var cache agentSessionCatalogDisk
	if json.Unmarshal(data, &cache) != nil || cache.Version != agentSessionCatalogDiskVersion {
		return nil, time.Time{}, false
	}
	for index := range cache.Items {
		if timestamp, err := time.Parse(time.RFC3339, cache.Items[index].UpdatedAt); err == nil {
			cache.Items[index].updated = timestamp
		}
	}
	return cache.Items, cache.CachedAt, true
}

func (h *Host) saveAgentSessionCatalog(items []agentSessionCatalogItem) {
	path := h.agentSessionCatalogDiskPath()
	if path == "" {
		return
	}
	data, err := json.Marshal(agentSessionCatalogDisk{
		Version:  agentSessionCatalogDiskVersion,
		CachedAt: time.Now().UTC(),
		Items:    items,
	})
	if err != nil {
		return
	}
	temporary := path + ".tmp"
	if err := os.WriteFile(temporary, data, 0600); err != nil {
		return
	}
	_ = os.Rename(temporary, path)
}

func (h *Host) annotateCatalogActiveSessions(items []agentSessionCatalogItem) {
	if len(items) == 0 {
		return
	}
	h.mu.Lock()
	sessions := make([]Session, 0, len(h.db.Sessions))
	for _, session := range h.db.Sessions {
		if session != nil {
			sessions = append(sessions, *session)
		}
	}
	h.mu.Unlock()
	index := make(map[string]Session, len(sessions))
	for _, session := range sessions {
		path := h.boundTranscriptForSession(session.ID)
		if path == "" {
			continue
		}
		key := canonicalFilePath(path)
		if existing, ok := index[key]; ok && existing.State == "running" {
			continue
		}
		index[key] = session
	}
	for position := range items {
		if session, ok := index[canonicalFilePath(items[position].TranscriptPath)]; ok {
			items[position].ActiveSessionID = session.ID
			items[position].ActiveSessionState = session.State
			items[position].ActiveSessionTitle = session.Title
		}
	}
}

func (h *Host) scanAgentSessionCatalog() []agentSessionCatalogItem {
	home := h.hostHomeDir()
	if home == "" {
		return nil
	}
	branchCache := map[string]string{}
	var items []agentSessionCatalogItem
	deadline := time.Now().Add(agentSessionCatalogScanBudget)
	for _, file := range collectCatalogFiles(filepath.Join(home, ".claude", "projects"), agentSessionCatalogMaxPerRoot) {
		if time.Now().After(deadline) {
			break
		}
		if item, ok := scanClaudeCatalogFile(file, branchCache); ok {
			item.ResumeCommand = resumeCommandFor("claude", item.SessionKey)
			items = append(items, item)
		}
	}
	for _, file := range collectCatalogFiles(filepath.Join(home, ".codex", "sessions"), agentSessionCatalogMaxPerRoot) {
		if time.Now().After(deadline) {
			break
		}
		if item, ok := scanCodexCatalogFile(file, branchCache); ok {
			item.ResumeCommand = resumeCommandFor("codex", item.SessionKey)
			items = append(items, item)
		}
	}
	items = append(items, h.scanAgyCatalog(home, branchCache, deadline)...)
	sort.Slice(items, func(left, right int) bool {
		if items[left].updated.Equal(items[right].updated) {
			return items[left].ID < items[right].ID
		}
		return items[left].updated.After(items[right].updated)
	})
	seen := make(map[string]bool, len(items))
	unique := items[:0]
	for _, item := range items {
		if seen[item.ID] {
			continue
		}
		seen[item.ID] = true
		unique = append(unique, item)
	}
	items = unique
	if len(items) > agentSessionCatalogMaxItems {
		items = items[:agentSessionCatalogMaxItems]
	}
	return items
}

func collectCatalogFiles(root string, maxFiles int) []catalogFile {
	var files []catalogFile
	_ = filepath.WalkDir(root, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() || !strings.HasSuffix(entry.Name(), ".jsonl") {
			return nil
		}
		info, err := entry.Info()
		if err != nil || info.Size() == 0 {
			return nil
		}
		files = append(files, catalogFile{path: path, info: info})
		return nil
	})
	sort.Slice(files, func(left, right int) bool {
		return files[left].info.ModTime().After(files[right].info.ModTime())
	})
	if len(files) > maxFiles {
		files = files[:maxFiles]
	}
	return files
}

func resumeCommandFor(agent, sessionKey string) string {
	if strings.TrimSpace(sessionKey) == "" {
		return ""
	}
	switch agent {
	case "claude":
		return "claude --resume " + shellQuote(sessionKey)
	case "codex":
		return "codex resume " + shellQuote(sessionKey)
	case "agy":
		return "agy --conversation " + shellQuote(sessionKey)
	default:
		return ""
	}
}

func shellQuote(value string) string {
	if value == "" {
		return "''"
	}
	return "'" + strings.ReplaceAll(value, "'", "'\\''") + "'"
}

func scanClaudeCatalogFile(file catalogFile, branchCache map[string]string) (agentSessionCatalogItem, bool) {
	var record struct {
		Type      string `json:"type"`
		Timestamp string `json:"timestamp"`
		Cwd       string `json:"cwd"`
		GitBranch string `json:"gitBranch"`
		SessionID string `json:"sessionId"`
		IsMeta    bool   `json:"isMeta"`
		Message   struct {
			Content json.RawMessage `json:"content"`
			Model   string          `json:"model"`
		} `json:"message"`
	}
	var title, preview, cwd, branch, sessionKey, model string
	var created, updated time.Time
	messageCount := 0
	truncatedScan, err := scanCatalogLines(file.path, agentSessionCatalogScanBytes, func(line []byte) {
		if json.Unmarshal(line, &record) != nil || record.IsMeta {
			return
		}
		if sessionKey == "" {
			sessionKey = strings.TrimSpace(record.SessionID)
		}
		if cwd == "" {
			cwd = strings.TrimSpace(record.Cwd)
		}
		if branch == "" {
			branch = strings.TrimSpace(record.GitBranch)
		}
		if model == "" {
			model = strings.TrimSpace(record.Message.Model)
		}
		if timestamp := parseSessionTimestamp(record.Timestamp); !timestamp.IsZero() {
			if created.IsZero() {
				created = timestamp
			}
			updated = timestamp
		}
		if record.Type != "user" && record.Type != "assistant" {
			return
		}
		text := claudeCatalogText(record.Message.Content)
		if text == "" {
			return
		}
		if record.Type == "user" {
			if isCatalogSyntheticUserText(text) {
				return
			}
			if title == "" {
				title = catalogSnippet(text, 160)
			}
		} else {
			preview = catalogSnippet(text, 180)
		}
		messageCount++
	})
	if err != nil {
		return agentSessionCatalogItem{}, false
	}
	if sessionKey == "" {
		sessionKey = strings.TrimSuffix(filepath.Base(file.path), ".jsonl")
	}
	if sessionKey == "" {
		return agentSessionCatalogItem{}, false
	}
	if cwd == "" {
		return agentSessionCatalogItem{}, false
	}
	if branch == "" {
		if cached, ok := branchCache[cwd]; ok {
			branch = cached
		} else {
			branch = resolveGitBranch(cwd)
			branchCache[cwd] = branch
		}
	}
	if updated.IsZero() {
		updated = file.info.ModTime()
	} else if truncatedScan && file.info.ModTime().After(updated) {
		updated = file.info.ModTime()
	}
	if created.IsZero() {
		created = updated
	}
	if title == "" {
		title = sessionKey
	}
	return agentSessionCatalogItem{
		ID:             "claude-" + sessionKey,
		Agent:          "claude",
		Title:          title,
		Preview:        preview,
		Cwd:            cwd,
		Branch:         branch,
		Model:          model,
		CreatedAt:      created.UTC().Format(time.RFC3339),
		UpdatedAt:      updated.UTC().Format(time.RFC3339),
		MessageCount:   messageCount,
		TranscriptPath: file.path,
		SessionKey:     sessionKey,
		updated:        updated,
	}, true
}

func scanCodexCatalogFile(file catalogFile, branchCache map[string]string) (agentSessionCatalogItem, bool) {
	meta, ok := readCodexSessionMeta(file.path)
	if !ok || meta.Cwd == "" || meta.SessionID == "" {
		return agentSessionCatalogItem{}, false
	}
	var title, preview, model string
	var created, updated time.Time
	messageCount := 0
	truncatedScan, err := scanCatalogLines(file.path, agentSessionCatalogScanBytes, func(line []byte) {
		var record codexRawRecord
		if json.Unmarshal(line, &record) != nil {
			return
		}
		if timestamp := parseSessionTimestamp(record.Timestamp); !timestamp.IsZero() {
			if created.IsZero() {
				created = timestamp
			}
			updated = timestamp
		}
		switch record.Type {
		case "turn_context":
			var context struct {
				Model string `json:"model"`
				Cwd   string `json:"cwd"`
			}
			if json.Unmarshal(record.Payload, &context) == nil {
				if model == "" {
					model = strings.TrimSpace(context.Model)
				}
			}
		case "response_item":
			var item codexResponseItem
			if json.Unmarshal(record.Payload, &item) != nil || item.Type != "message" {
				return
			}
			if item.Role != "user" && item.Role != "assistant" {
				return
			}
			text := extractCodexMessageText(item.Content)
			if text == "" {
				return
			}
			if item.Role == "user" {
				if isSyntheticCodexUserText(text) {
					return
				}
				if title == "" {
					title = catalogSnippet(text, 160)
				}
			} else {
				preview = catalogSnippet(text, 180)
			}
			messageCount++
		}
	})
	if err != nil {
		return agentSessionCatalogItem{}, false
	}
	if meta.Cwd == "" {
		return agentSessionCatalogItem{}, false
	}
	branch := ""
	if cached, ok := branchCache[meta.Cwd]; ok {
		branch = cached
	} else {
		branch = resolveGitBranch(meta.Cwd)
		branchCache[meta.Cwd] = branch
	}
	if updated.IsZero() {
		updated = file.info.ModTime()
	} else if truncatedScan && file.info.ModTime().After(updated) {
		updated = file.info.ModTime()
	}
	if created.IsZero() {
		created = meta.Timestamp
	}
	if created.IsZero() {
		created = updated
	}
	if title == "" {
		title = meta.SessionID
	}
	return agentSessionCatalogItem{
		ID:             "codex-" + meta.SessionID,
		Agent:          "codex",
		Title:          title,
		Preview:        preview,
		Cwd:            meta.Cwd,
		Branch:         branch,
		Model:          model,
		CreatedAt:      created.UTC().Format(time.RFC3339),
		UpdatedAt:      updated.UTC().Format(time.RFC3339),
		MessageCount:   messageCount,
		TranscriptPath: file.path,
		SessionKey:     meta.SessionID,
		updated:        updated,
	}, true
}

type agyHistoryInfo struct {
	workspace string
	title     string
	updated   time.Time
}

func (h *Host) scanAgyCatalog(home string, branchCache map[string]string, deadline time.Time) []agentSessionCatalogItem {
	agyRoot := filepath.Join(home, ".gemini", "antigravity-cli")
	brainRoot := filepath.Join(agyRoot, "brain")
	entries, err := os.ReadDir(brainRoot)
	if err != nil {
		return nil
	}
	history := loadAgyHistory(filepath.Join(agyRoot, "history.jsonl"))
	type agyConversation struct {
		id   string
		file catalogFile
	}
	conversations := make([]agyConversation, 0, len(entries))
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		path := filepath.Join(brainRoot, entry.Name(), ".system_generated", "logs", "transcript.jsonl")
		info, err := os.Stat(path)
		if err != nil || info.Size() == 0 {
			continue
		}
		conversations = append(conversations, agyConversation{
			id:   entry.Name(),
			file: catalogFile{path: path, info: info},
		})
	}
	sort.Slice(conversations, func(left, right int) bool {
		return conversations[left].file.info.ModTime().After(conversations[right].file.info.ModTime())
	})
	if len(conversations) > agentSessionCatalogMaxPerRoot {
		conversations = conversations[:agentSessionCatalogMaxPerRoot]
	}
	var items []agentSessionCatalogItem
	for _, conversation := range conversations {
		if time.Now().After(deadline) {
			break
		}
		if item, ok := scanAgyCatalogFile(conversation.id, conversation.file, history[conversation.id], branchCache); ok {
			item.ResumeCommand = resumeCommandFor("agy", item.SessionKey)
			items = append(items, item)
		}
	}
	return items
}

func loadAgyHistory(path string) map[string]agyHistoryInfo {
	result := map[string]agyHistoryInfo{}
	_, _ = scanCatalogLines(path, agentSessionCatalogScanBytes, func(line []byte) {
		var record struct {
			ConversationID string `json:"conversationId"`
			Workspace      string `json:"workspace"`
			Display        string `json:"display"`
			Timestamp      int64  `json:"timestamp"`
		}
		if json.Unmarshal(line, &record) != nil || record.ConversationID == "" {
			return
		}
		info := result[record.ConversationID]
		if info.workspace == "" {
			info.workspace = record.Workspace
		}
		if info.title == "" {
			display := strings.TrimSpace(record.Display)
			if display != "" && !strings.HasPrefix(display, "/") {
				info.title = catalogSnippet(display, 160)
			}
		}
		if record.Timestamp > 0 {
			updated := time.UnixMilli(record.Timestamp)
			if updated.After(info.updated) {
				info.updated = updated
			}
		}
		result[record.ConversationID] = info
	})
	return result
}

func scanAgyCatalogFile(id string, file catalogFile, history agyHistoryInfo, branchCache map[string]string) (agentSessionCatalogItem, bool) {
	var title, preview string
	var created, updated time.Time
	messageCount := 0
	truncatedScan, err := scanCatalogLines(file.path, agentSessionCatalogScanBytes, func(line []byte) {
		var record agyRecord
		if json.Unmarshal(line, &record) != nil {
			return
		}
		if timestamp := parseSessionTimestamp(record.CreatedAt); !timestamp.IsZero() {
			if created.IsZero() {
				created = timestamp
			}
			if timestamp.After(updated) {
				updated = timestamp
			}
		}
		switch record.Type {
		case "USER_INPUT":
			text := cleanAgyUserInput(record.Content)
			if text == "" {
				return
			}
			if title == "" {
				title = catalogSnippet(text, 160)
			}
			messageCount++
		case "PLANNER_RESPONSE":
			text := strings.TrimSpace(record.Content)
			if text != "" {
				preview = catalogSnippet(text, 180)
			}
			if text != "" || len(record.ToolCalls) > 0 {
				messageCount++
			}
		}
	})
	if err != nil {
		return agentSessionCatalogItem{}, false
	}
	cwd := history.workspace
	if cwd == "" {
		return agentSessionCatalogItem{}, false
	}
	if title == "" {
		title = history.title
	}
	if title == "" {
		title = id
	}
	if history.updated.After(updated) {
		updated = history.updated
	}
	if updated.IsZero() || (truncatedScan && file.info.ModTime().After(updated)) {
		updated = file.info.ModTime()
	}
	if created.IsZero() {
		created = updated
	}
	branch := ""
	if cached, ok := branchCache[cwd]; ok {
		branch = cached
	} else {
		branch = resolveGitBranch(cwd)
		branchCache[cwd] = branch
	}
	return agentSessionCatalogItem{
		ID:             "agy-" + id,
		Agent:          "agy",
		Title:          title,
		Preview:        preview,
		Cwd:            cwd,
		Branch:         branch,
		CreatedAt:      created.UTC().Format(time.RFC3339),
		UpdatedAt:      updated.UTC().Format(time.RFC3339),
		MessageCount:   messageCount,
		TranscriptPath: file.path,
		SessionKey:     id,
		updated:        updated,
	}, true
}

func claudeCatalogText(raw json.RawMessage) string {
	if len(raw) == 0 {
		return ""
	}
	var plain string
	if json.Unmarshal(raw, &plain) == nil {
		return strings.TrimSpace(plain)
	}
	var blocks []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(raw, &blocks) != nil {
		return ""
	}
	parts := make([]string, 0, len(blocks))
	for _, block := range blocks {
		switch block.Type {
		case "text", "input_text", "output_text":
			if text := strings.TrimSpace(block.Text); text != "" {
				parts = append(parts, text)
			}
		}
	}
	return strings.TrimSpace(strings.Join(parts, "\n\n"))
}

func isCatalogSyntheticUserText(text string) bool {
	trimmed := strings.TrimSpace(text)
	for _, prefix := range []string{
		"<local-command-caveat>",
		"<command-name>",
		"<command-message>",
		"<bash-input>",
		"<bash-stdout>",
		"<bash-stderr>",
		"<local-command-stdout>",
		"<local-command-stderr>",
		"<system-reminder>",
		"<user_instructions>",
		"<environment_context>",
		"# AGENTS.md instructions",
	} {
		if strings.HasPrefix(trimmed, prefix) {
			return true
		}
	}
	return false
}

func catalogSnippet(text string, maxBytes int) string {
	text = strings.Join(strings.Fields(text), " ")
	return truncateTranscriptText(text, maxBytes, "…")
}

func scanCatalogLines(path string, maxBytes int, visit func([]byte)) (bool, error) {
	file, err := os.Open(path)
	if err != nil {
		return false, err
	}
	defer file.Close()
	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 64*1024), maxBytes)
	readBytes := 0
	truncated := false
	for scanner.Scan() {
		line := scanner.Bytes()
		readBytes += len(line) + 1
		if readBytes > maxBytes {
			truncated = true
			break
		}
		visit(line)
	}
	err = scanner.Err()
	if errors.Is(err, bufio.ErrTooLong) {
		err = nil
	}
	return truncated, err
}
