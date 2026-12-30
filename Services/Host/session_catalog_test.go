package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

func writeCatalogFixture(t *testing.T, path string, lines []string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
}

func TestAgentSessionCatalogScansClaudeAndCodex(t *testing.T) {
	h, srv, token := fixture(t)
	home := t.TempDir()
	h.homeDirOverride = home
	cwd := filepath.Join(home, "project")
	if err := os.MkdirAll(cwd, 0700); err != nil {
		t.Fatal(err)
	}

	writeCatalogFixture(t, filepath.Join(home, ".claude", "projects", "-tmp-project", "claude-session.jsonl"), []string{
		`{"type":"user","message":{"role":"user","content":"Fix the login bug"},"cwd":"` + cwd + `","sessionId":"claude-session","gitBranch":"main","timestamp":"2026-12-09T10:00:00Z"}`,
		`{"type":"assistant","message":{"role":"assistant","model":"claude-sonnet","content":[{"type":"text","text":"Done with the login fix"}]},"cwd":"` + cwd + `","sessionId":"claude-session","timestamp":"2026-12-09T10:01:00Z"}`,
	})
	writeCatalogFixture(t, filepath.Join(home, ".codex", "sessions", "2026", "12", "09", "rollout-codex-session.jsonl"), []string{
		`{"timestamp":"2026-12-09T11:00:00Z","type":"session_meta","payload":{"id":"codex-session","session_id":"codex-session","cwd":"` + cwd + `","timestamp":"2026-12-09T11:00:00Z"}}`,
		`{"timestamp":"2026-12-09T11:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Add the history panel"}]}}`,
		`{"timestamp":"2026-12-09T11:00:02Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"History panel implemented"}]}}`,
	})

	items := h.loadAgentSessionCatalog(true)
	if len(items) != 2 {
		t.Fatalf("catalog items = %d, want 2", len(items))
	}
	if items[0].Agent != "codex" || items[0].Title != "Add the history panel" {
		t.Fatalf("newest item = %#v", items[0])
	}
	if items[1].Agent != "claude" || items[1].Title != "Fix the login bug" {
		t.Fatalf("older item = %#v", items[1])
	}
	if items[1].MessageCount != 2 || items[1].Branch != "main" {
		t.Fatalf("claude metadata = %#v", items[1])
	}
	if items[0].SessionKey != "codex-session" || items[1].SessionKey != "claude-session" {
		t.Fatalf("session keys = %q %q", items[0].SessionKey, items[1].SessionKey)
	}

	status, body := request(t, srv, token, "GET", "/v1/agent-sessions?q=history&limit=1", nil)
	if status != 200 {
		t.Fatalf("catalog status %d: %v", status, body)
	}
	sessions := body["sessions"].([]any)
	if len(sessions) != 1 || body["hasMore"] != false {
		t.Fatalf("filtered catalog = %#v", body)
	}
	codexID := items[0].ID
	status, body = request(t, srv, token, "GET", "/v1/agent-sessions/"+codexID+"/transcript?turns=10", nil)
	if status != 200 {
		t.Fatalf("transcript status %d: %v", status, body)
	}
	if body["agent"] != "codex" || body["totalTurns"] != float64(2) {
		t.Fatalf("transcript response = %#v", body)
	}
	turns, _ := json.Marshal(body["turns"])
	if !strings.Contains(string(turns), "Add the history panel") || !strings.Contains(string(turns), "History panel implemented") {
		t.Fatalf("transcript turns = %s", turns)
	}

	status, _ = request(t, srv, token, "GET", "/v1/agent-sessions/missing/transcript", nil)
	if status != 404 {
		t.Fatalf("missing transcript status = %d", status)
	}
}

func TestAgentSessionCatalogSortsAndPaginates(t *testing.T) {
	h, srv, token := fixture(t)
	home := t.TempDir()
	h.homeDirOverride = home
	cwd := filepath.Join(home, "project")
	if err := os.MkdirAll(cwd, 0700); err != nil {
		t.Fatal(err)
	}
	for index, timestamp := range []string{"2026-12-09T10:00:00Z", "2026-12-09T12:00:00Z", "2026-12-09T11:00:00Z"} {
		sessionID := "claude-" + string(rune('a'+index))
		writeCatalogFixture(t, filepath.Join(home, ".claude", "projects", "-tmp-project", sessionID+".jsonl"), []string{
			`{"type":"user","message":{"role":"user","content":"prompt ` + sessionID + `"},"cwd":"` + cwd + `","sessionId":"` + sessionID + `","timestamp":"` + timestamp + `"}`,
		})
	}
	items := h.loadAgentSessionCatalog(true)
	if len(items) != 3 || items[0].SessionKey != "claude-b" || items[2].SessionKey != "claude-a" {
		t.Fatalf("catalog order = %#v", items)
	}
	status, body := request(t, srv, token, "GET", "/v1/agent-sessions?limit=2", nil)
	if status != 200 || body["hasMore"] != true || body["nextOffset"] != float64(2) {
		t.Fatalf("first page = %#v", body)
	}
	status, body = request(t, srv, token, "GET", "/v1/agent-sessions?limit=2&offset=2", nil)
	if status != 200 || body["hasMore"] != false || len(body["sessions"].([]any)) != 1 {
		t.Fatalf("second page = %#v", body)
	}
}

func TestAgentSessionCatalogCacheAndRefresh(t *testing.T) {
	h, _, _ := fixture(t)
	home := t.TempDir()
	h.homeDirOverride = home
	cwd := filepath.Join(home, "project")
	if err := os.MkdirAll(cwd, 0700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(home, ".claude", "projects", "-tmp-project", "first.jsonl")
	writeCatalogFixture(t, path, []string{
		`{"type":"user","message":{"role":"user","content":"first"},"cwd":"` + cwd + `","sessionId":"first","timestamp":"2026-12-09T10:00:00Z"}`,
	})
	if items := h.loadAgentSessionCatalog(true); len(items) != 1 {
		t.Fatalf("initial catalog = %d", len(items))
	}
	writeCatalogFixture(t, filepath.Join(home, ".claude", "projects", "-tmp-project", "second.jsonl"), []string{
		`{"type":"user","message":{"role":"user","content":"second"},"cwd":"` + cwd + `","sessionId":"second","timestamp":"2026-12-09T10:01:00Z"}`,
	})
	if items := h.loadAgentSessionCatalog(false); len(items) != 1 {
		t.Fatalf("cached catalog = %d", len(items))
	}
	if items := h.loadAgentSessionCatalog(true); len(items) != 2 {
		t.Fatalf("refreshed catalog = %d", len(items))
	}
}

func TestAgentSessionCatalogFallsBackToFileModTime(t *testing.T) {
	h, _, _ := fixture(t)
	home := t.TempDir()
	h.homeDirOverride = home
	cwd := filepath.Join(home, "project")
	if err := os.MkdirAll(cwd, 0700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(home, ".claude", "projects", "-tmp-project", "no-timestamp.jsonl")
	writeCatalogFixture(t, path, []string{
		`{"type":"user","message":{"role":"user","content":"no timestamp"},"cwd":"` + cwd + `","sessionId":"no-timestamp"}`,
	})
	modTime := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	if err := os.Chtimes(path, modTime, modTime); err != nil {
		t.Fatal(err)
	}
	items := h.loadAgentSessionCatalog(true)
	if len(items) != 1 || !strings.HasPrefix(items[0].UpdatedAt, "2026-12-01") {
		t.Fatalf("modtime fallback = %#v", items)
	}
}

func TestAgentSessionCatalogScansAgy(t *testing.T) {
	h, srv, token := fixture(t)
	home := t.TempDir()
	h.homeDirOverride = home
	cwd := filepath.Join(home, "project")
	if err := os.MkdirAll(cwd, 0700); err != nil {
		t.Fatal(err)
	}
	agyRoot := filepath.Join(home, ".gemini", "antigravity-cli")
	writeCatalogFixture(t, filepath.Join(agyRoot, "history.jsonl"), []string{
		`{"conversationId":"agy-session","workspace":"` + cwd + `","display":"Fix the agy bug","timestamp":` + strconv.FormatInt(time.Date(2026, 12, 9, 13, 0, 0, 0, time.UTC).UnixMilli(), 10) + `}`,
	})
	writeCatalogFixture(t, filepath.Join(agyRoot, "brain", "agy-session", ".system_generated", "logs", "transcript.jsonl"), []string{
		`{"step_index":0,"type":"USER_INPUT","created_at":"2026-12-09T13:00:00Z","content":"<USER_REQUEST>\nFix the agy bug\n</USER_REQUEST>"}`,
		`{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-12-09T13:01:00Z","content":"Fixed the agy bug"}`,
	})

	items := h.loadAgentSessionCatalog(true)
	if len(items) != 1 || items[0].Agent != "agy" {
		t.Fatalf("agy catalog = %#v", items)
	}
	item := items[0]
	if item.SessionKey != "agy-session" || item.Title != "Fix the agy bug" || item.MessageCount != 2 {
		t.Fatalf("agy item = %#v", item)
	}
	if item.ResumeCommand != "agy --conversation 'agy-session'" {
		t.Fatalf("agy resume = %q", item.ResumeCommand)
	}
	status, body := request(t, srv, token, "GET", "/v1/agent-sessions/"+item.ID+"/transcript?turns=10", nil)
	if status != 200 || body["totalTurns"] != float64(2) {
		t.Fatalf("agy transcript = %d %#v", status, body)
	}
}

func TestAgentSessionCatalogDeepSearch(t *testing.T) {
	h, srv, token := fixture(t)
	home := t.TempDir()
	h.homeDirOverride = home
	cwd := filepath.Join(home, "project")
	if err := os.MkdirAll(cwd, 0700); err != nil {
		t.Fatal(err)
	}
	writeCatalogFixture(t, filepath.Join(home, ".claude", "projects", "-tmp-project", "deep.jsonl"), []string{
		`{"type":"user","message":{"role":"user","content":"intro prompt"},"cwd":"` + cwd + `","sessionId":"deep","timestamp":"2026-12-09T10:00:00Z"}`,
		`{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"first answer"}]},"cwd":"` + cwd + `","sessionId":"deep","timestamp":"2026-12-09T10:01:00Z"}`,
		`{"type":"user","message":{"role":"user","content":"please find the hidden needle phrase"},"cwd":"` + cwd + `","sessionId":"deep","timestamp":"2026-12-09T10:02:00Z"}`,
		`{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"final answer"}]},"cwd":"` + cwd + `","sessionId":"deep","timestamp":"2026-12-09T10:03:00Z"}`,
	})

	status, body := request(t, srv, token, "GET", "/v1/agent-sessions?q=needle", nil)
	if status != 200 || body["total"] != float64(0) {
		t.Fatalf("metadata search unexpectedly matched: %d %#v", status, body)
	}
	status, body = request(t, srv, token, "GET", "/v1/agent-sessions?q=needle&deep=1", nil)
	if status != 200 || body["total"] != float64(1) {
		t.Fatalf("deep search = %d %#v", status, body)
	}
	sessions := body["sessions"].([]any)
	item := sessions[0].(map[string]any)
	if !strings.Contains(item["match"].(string), "needle") {
		t.Fatalf("deep search snippet = %#v", item)
	}
}

func TestAgentSessionCatalogMarksActiveSession(t *testing.T) {
	h, srv, token := fixture(t)
	home := t.TempDir()
	h.homeDirOverride = home
	cwd := filepath.Join(home, "project")
	if err := os.MkdirAll(cwd, 0700); err != nil {
		t.Fatal(err)
	}
	transcriptPath := filepath.Join(home, ".claude", "projects", "-tmp-project", "active.jsonl")
	writeCatalogFixture(t, transcriptPath, []string{
		`{"type":"user","message":{"role":"user","content":"active session prompt"},"cwd":"` + cwd + `","sessionId":"active","timestamp":"2026-12-09T10:00:00Z"}`,
	})
	status, created := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       cwd,
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-i"},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, created)
	}
	sessionID := created["session"].(map[string]any)["id"].(string)
	if !h.bindSessionTranscript(sessionID, transcriptPath) {
		t.Fatal("failed to bind transcript")
	}

	status, body := request(t, srv, token, "GET", "/v1/agent-sessions", nil)
	if status != 200 {
		t.Fatalf("catalog %d: %v", status, body)
	}
	item := body["sessions"].([]any)[0].(map[string]any)
	if item["activeSessionId"] != sessionID || item["activeSessionState"] == "" {
		t.Fatalf("active session annotation = %#v", item)
	}
}

func TestDeepSearchCacheReusesResultsAndInvalidatesOnCatalogRefresh(t *testing.T) {
	h, _, _ := fixture(t)
	key := h.deepSearchCacheKey("needle")
	h.storeDeepSearch(key, []agentSessionCatalogItem{{
		ID:    "claude-cache",
		Agent: "claude",
		Match: "…needle…",
	}}, true)
	cached, truncated, ok := h.cachedDeepSearch(key)
	if !ok || !truncated || len(cached) != 1 || cached[0].ID != "claude-cache" {
		t.Fatalf("deep search cache = %#v %v %v", cached, truncated, ok)
	}
	h.sessionCatalogGeneration++
	if _, _, ok := h.cachedDeepSearch(h.deepSearchCacheKey("needle")); ok {
		t.Fatal("deep search cache survived catalog generation change")
	}
}

func TestAgentSessionCatalogPersistsAcrossHostRestart(t *testing.T) {
	h, _, _ := fixture(t)
	home := t.TempDir()
	h.homeDirOverride = home
	cwd := filepath.Join(home, "project")
	if err := os.MkdirAll(cwd, 0700); err != nil {
		t.Fatal(err)
	}
	writeCatalogFixture(t, filepath.Join(home, ".claude", "projects", "-tmp-project", "persisted.jsonl"), []string{
		`{"type":"user","message":{"role":"user","content":"persisted prompt"},"cwd":"` + cwd + `","sessionId":"persisted","timestamp":"2026-12-09T10:00:00Z"}`,
	})
	items := h.loadAgentSessionCatalog(true)
	if len(items) != 1 {
		t.Fatalf("catalog items = %d", len(items))
	}
	path := filepath.Join(h.dir, agentSessionCatalogDiskName)
	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("catalog disk cache missing: %v", err)
	}
	if info.Mode().Perm() != 0600 {
		t.Fatalf("catalog cache permissions = %o", info.Mode().Perm())
	}

	// A fresh Host with the same state dir must answer from disk without
	// rescanning the now-unavailable home directory.
	restarted := &Host{dir: h.dir, homeDirOverride: filepath.Join(t.TempDir(), "missing")}
	cached := restarted.loadAgentSessionCatalog(false)
	if len(cached) != 1 || cached[0].ID != items[0].ID || cached[0].SessionKey != "persisted" {
		t.Fatalf("disk catalog = %#v", cached)
	}
}
