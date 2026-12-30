package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestParseClaudeTokenFileDeduplicatesStreamingMessages(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "session-1.jsonl")
	day1 := time.Date(2026, 12, 6, 14, 0, 0, 0, time.Local)
	day2 := time.Date(2026, 12, 7, 10, 0, 0, 0, time.Local)

	content := "" +
		`{"type":"user","uuid":"u1","timestamp":"` + day1.UTC().Format(time.RFC3339) + `","message":{"role":"user","content":"hello"}}` + "\n" +
		// Partial streaming assistant record for msg-1
		`{"type":"assistant","uuid":"a1a","timestamp":"` + day1.UTC().Format(time.RFC3339) + `","message":{"id":"msg-1","model":"claude-sonnet-4-5","usage":{"input_tokens":1000,"cache_creation_input_tokens":500,"cache_read_input_tokens":2000,"output_tokens":50}}}` + "\n" +
		// Final streaming assistant record for msg-1 (should replace a1a, not add!)
		`{"type":"assistant","uuid":"a1b","timestamp":"` + day1.UTC().Format(time.RFC3339) + `","message":{"id":"msg-1","model":"claude-sonnet-4-5","usage":{"input_tokens":1000,"cache_creation_input_tokens":500,"cache_read_input_tokens":2000,"output_tokens":300}}}` + "\n" +
		// Second turn on day 2
		`{"type":"assistant","uuid":"a2","timestamp":"` + day2.UTC().Format(time.RFC3339) + `","message":{"id":"msg-2","model":"claude-sonnet-4-5","usage":{"input_tokens":800,"cache_creation_input_tokens":0,"cache_read_input_tokens":3800,"output_tokens":200}}}` + "\n"

	if err := os.WriteFile(p, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}

	parsed, ok := parseClaudeTokenFile(p, day2)
	if !ok {
		t.Fatalf("expected parseClaudeTokenFile to succeed")
	}

	if parsed.session.InputTokens != 1800 {
		t.Fatalf("expected InputTokens=1800, got %d", parsed.session.InputTokens)
	}
	if parsed.session.CacheWriteTokens != 500 {
		t.Fatalf("expected CacheWriteTokens=500, got %d", parsed.session.CacheWriteTokens)
	}
	if parsed.session.CacheReadTokens != 5800 {
		t.Fatalf("expected CacheReadTokens=5800, got %d", parsed.session.CacheReadTokens)
	}
	if parsed.session.OutputTokens != 500 {
		t.Fatalf("expected OutputTokens=500, got %d", parsed.session.OutputTokens)
	}
	if parsed.session.TotalTokens != 8600 {
		t.Fatalf("expected TotalTokens=8600, got %d", parsed.session.TotalTokens)
	}
	if parsed.session.ContextTokens != 4600 {
		t.Fatalf("expected ContextTokens=4600 (last turn 800+3800), got %d", parsed.session.ContextTokens)
	}
	if parsed.session.ContextWindow != 200000 {
		t.Fatalf("expected ContextWindow=200000, got %d", parsed.session.ContextWindow)
	}
	if parsed.session.Model != "claude-sonnet-4-5" {
		t.Fatalf("expected Model=claude-sonnet-4-5, got %q", parsed.session.Model)
	}
	if parsed.byDay["2026-12-06"].TotalTokens != 3800 {
		t.Fatalf("expected day1 total=3800, got %d", parsed.byDay["2026-12-06"].TotalTokens)
	}
	if parsed.byDay["2026-12-07"].TotalTokens != 4800 {
		t.Fatalf("expected day2 total=4800, got %d", parsed.byDay["2026-12-07"].TotalTokens)
	}
}

func TestParseCodexTokenFileComputesCumulativeDeltasAndNoDuplicates(t *testing.T) {
	dir := t.TempDir()
	p := filepath.Join(dir, "rollout-1.jsonl")
	day1 := time.Date(2026, 12, 6, 23, 30, 0, 0, time.Local)
	day2 := time.Date(2026, 12, 7, 9, 15, 0, 0, time.Local)

	content := "" +
		`{"timestamp":"` + day1.UTC().Format(time.RFC3339) + `","type":"turn_context","payload":{"model":"gpt-5.3-codex"}}` + "\n" +
		`{"timestamp":"` + day1.UTC().Format(time.RFC3339) + `","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":8000,"cached_input_tokens":5000,"cache_write_input_tokens":0,"output_tokens":200,"total_tokens":8200},"last_token_usage":{"input_tokens":8000,"cached_input_tokens":5000,"output_tokens":200,"total_tokens":8200},"model_context_window":258400}}}` + "\n" +
		// Duplicate token_count with same totals should be ignored
		`{"timestamp":"` + day1.UTC().Format(time.RFC3339) + `","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":8000,"cached_input_tokens":5000,"cache_write_input_tokens":0,"output_tokens":200,"total_tokens":8200},"last_token_usage":{"input_tokens":8000,"cached_input_tokens":5000,"output_tokens":200,"total_tokens":8200},"model_context_window":258400}}}` + "\n" +
		// Next turn on day 2
		`{"timestamp":"` + day2.UTC().Format(time.RFC3339) + `","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":20000,"cached_input_tokens":14000,"cache_write_input_tokens":0,"output_tokens":500,"total_tokens":20500},"last_token_usage":{"input_tokens":12000,"cached_input_tokens":9000,"output_tokens":300,"total_tokens":12300},"model_context_window":258400}}}` + "\n"

	if err := os.WriteFile(p, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}

	parsed, ok := parseCodexTokenFile(p, day2)
	if !ok {
		t.Fatalf("expected parseCodexTokenFile to succeed")
	}

	if parsed.session.InputTokens != 6000 {
		t.Fatalf("expected uncached InputTokens=6000, got %d", parsed.session.InputTokens)
	}
	if parsed.session.CacheReadTokens != 14000 {
		t.Fatalf("expected CacheReadTokens=14000, got %d", parsed.session.CacheReadTokens)
	}
	if parsed.session.OutputTokens != 500 {
		t.Fatalf("expected OutputTokens=500, got %d", parsed.session.OutputTokens)
	}
	if parsed.session.TotalTokens != 20500 {
		t.Fatalf("expected TotalTokens=20500, got %d", parsed.session.TotalTokens)
	}
	if parsed.session.ContextTokens != 12000 {
		t.Fatalf("expected ContextTokens=12000, got %d", parsed.session.ContextTokens)
	}
	if parsed.session.ContextWindow != 258400 {
		t.Fatalf("expected ContextWindow=258400, got %d", parsed.session.ContextWindow)
	}
	if parsed.session.Model != "gpt-5.3-codex" {
		t.Fatalf("expected Model=gpt-5.3-codex, got %q", parsed.session.Model)
	}
	if parsed.byDay["2026-12-06"].TotalTokens != 8200 {
		t.Fatalf("expected day1 delta=8200, got %d", parsed.byDay["2026-12-06"].TotalTokens)
	}
	if parsed.byDay["2026-12-07"].TotalTokens != 12300 {
		t.Fatalf("expected day2 delta=12300, got %d", parsed.byDay["2026-12-07"].TotalTokens)
	}
}

func TestParseAgyTokenFileAndHostAggregation(t *testing.T) {
	home := t.TempDir()
	now := time.Date(2026, 12, 7, 15, 0, 0, 0, time.Local)
	yesterday := now.AddDate(0, 0, -1)

	// 1. Claude file
	claudeDir := filepath.Join(home, ".claude", "projects", "-tmp-demo")
	if err := os.MkdirAll(claudeDir, 0700); err != nil {
		t.Fatal(err)
	}
	claudeFile := filepath.Join(claudeDir, "c1.jsonl")
	if err := os.WriteFile(claudeFile, []byte(
		`{"type":"assistant","uuid":"a1","timestamp":"`+now.UTC().Format(time.RFC3339)+`","message":{"id":"m1","model":"claude-opus-4-6","usage":{"input_tokens":1000,"cache_creation_input_tokens":200,"cache_read_input_tokens":3000,"output_tokens":400}}}`+"\n",
	), 0600); err != nil {
		t.Fatal(err)
	}

	// 2. Codex file
	codexDir := filepath.Join(home, ".codex", "sessions", "2026", "12", "06")
	if err := os.MkdirAll(codexDir, 0700); err != nil {
		t.Fatal(err)
	}
	codexFile := filepath.Join(codexDir, "rollout-test.jsonl")
	if err := os.WriteFile(codexFile, []byte(
		`{"timestamp":"`+yesterday.UTC().Format(time.RFC3339)+`","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":5000,"cached_input_tokens":2000,"output_tokens":300,"total_tokens":5300},"last_token_usage":{"input_tokens":5000,"cached_input_tokens":2000,"output_tokens":300,"total_tokens":5300},"model_context_window":200000}}}`+"\n",
	), 0600); err != nil {
		t.Fatal(err)
	}

	// 3. Antigravity file
	agyDir := filepath.Join(home, ".gemini", "antigravity-cli", "brain", "conv-12345678", ".system_generated", "logs")
	if err := os.MkdirAll(agyDir, 0700); err != nil {
		t.Fatal(err)
	}
	agyFile := filepath.Join(agyDir, "transcript.jsonl")
	if err := os.WriteFile(agyFile, []byte(
		`{"step_index":1,"type":"PLANNER_RESPONSE","model":"gemini-4-neon-high","created_at":"`+now.UTC().Format(time.RFC3339)+`","input_tokens":2000,"cache_read_tokens":1000,"output_tokens":150}`+"\n"+
			`{"step_index":2,"type":"PLANNER_RESPONSE","model":"gemini-4-neon-high","created_at":"`+now.UTC().Format(time.RFC3339)+`","input_tokens":500,"cache_read_tokens":3000,"output_tokens":250}`+"\n",
	), 0600); err != nil {
		t.Fatal(err)
	}

	h := &Host{
		homeDirOverride: home,
		db:              database{HostID: "host-local-123"},
		tokenFileCache:  map[string]parsedTokenFile{},
	}

	resp := h.collectHostTokenUsage(7, now)
	if resp.HostID != "host-local-123" {
		t.Fatalf("expected hostId=host-local-123, got %q", resp.HostID)
	}
	if resp.Days != 7 {
		t.Fatalf("expected days=7, got %d", resp.Days)
	}
	// Today: claude (4600) + agy (3150 + 3750 = 6900) = 11500
	if resp.Today.TotalTokens != 11500 {
		t.Fatalf("expected today total=11500, got %d", resp.Today.TotalTokens)
	}
	if resp.Today.SessionCount != 2 {
		t.Fatalf("expected today sessionCount=2, got %d", resp.Today.SessionCount)
	}
	// 7-day total: 11500 + codex (5300) = 16800
	if resp.Totals.TotalTokens != 16800 {
		t.Fatalf("expected period total=16800, got %d", resp.Totals.TotalTokens)
	}
	if resp.Totals.SessionCount != 3 {
		t.Fatalf("expected period sessionCount=3, got %d", resp.Totals.SessionCount)
	}
	if len(resp.ByAgent) != 3 {
		t.Fatalf("expected 3 agents, got %d", len(resp.ByAgent))
	}
	// Sorted descending: agy (6900), codex (5300), claude (4600)
	if resp.ByAgent[0].Agent != "agy" || resp.ByAgent[0].TotalTokens != 6900 {
		t.Fatalf("unexpected top agent: %+v", resp.ByAgent[0])
	}
	if resp.ByAgent[1].Agent != "codex" || resp.ByAgent[1].TotalTokens != 5300 {
		t.Fatalf("unexpected second agent: %+v", resp.ByAgent[1])
	}
	if resp.ByAgent[2].Agent != "claude" || resp.ByAgent[2].TotalTokens != 4600 {
		t.Fatalf("unexpected third agent: %+v", resp.ByAgent[2])
	}
	if len(resp.Daily) != 7 {
		t.Fatalf("expected 7 continuous days, got %d", len(resp.Daily))
	}

	// Verify HTTP handler validates days and serves JSON.
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/v1/token-usage?days=7", nil)
	h.hostTokenUsage(rec, req)
	if rec.Code != 200 {
		t.Fatalf("expected 200, got %d", rec.Code)
	}
	var decoded HostTokenUsageResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &decoded); err != nil {
		t.Fatalf("failed to decode response: %v", err)
	}
	if decoded.HostID != "host-local-123" {
		t.Fatalf("expected decoded hostId=host-local-123, got %q", decoded.HostID)
	}
	if decoded.Days != 7 {
		t.Fatalf("expected decoded days=7, got %d", decoded.Days)
	}

	badRec := httptest.NewRecorder()
	badReq := httptest.NewRequest(http.MethodGet, "/v1/token-usage?days=999", nil)
	h.hostTokenUsage(badRec, badReq)
	if badRec.Code != 400 {
		t.Fatalf("expected 400 for days=999, got %d", badRec.Code)
	}
}

func TestResolveSessionAgyTranscriptViaHistory(t *testing.T) {
	home := t.TempDir()
	workspace := filepath.Join(home, "proj")
	if err := os.MkdirAll(workspace, 0700); err != nil {
		t.Fatal(err)
	}
	convID := "ef4a7210-40d5-4619-8176-33c7d575f5f0"
	agyRoot := filepath.Join(home, ".gemini", "antigravity-cli")
	logDir := filepath.Join(agyRoot, "brain", convID, ".system_generated", "logs")
	if err := os.MkdirAll(logDir, 0700); err != nil {
		t.Fatal(err)
	}
	transcriptPath := filepath.Join(logDir, "transcript.jsonl")
	if err := os.WriteFile(transcriptPath, []byte(
		`{"step_index":1,"type":"USER_INPUT","content":"Implement token usage panel"}`+"\n"+
			`{"step_index":2,"type":"PLANNER_RESPONSE","model":"gemini-4-neon-high","created_at":"`+time.Now().UTC().Format(time.RFC3339)+`","input_tokens":3000,"cache_read_tokens":500,"output_tokens":120}`+"\n",
	), 0600); err != nil {
		t.Fatal(err)
	}
	histLine := `{"conversationId":"` + convID + `","workspace":"` + workspace + `","timestamp":1796638845000}` + "\n"
	if err := os.WriteFile(filepath.Join(agyRoot, "history.jsonl"), []byte(histLine), 0600); err != nil {
		t.Fatal(err)
	}

	h := &Host{
		homeDirOverride:    home,
		sessionTranscripts: map[string]string{},
		transcriptOwners:   map[string]string{},
		tokenFileCache:     map[string]parsedTokenFile{},
	}
	target := sessionSnapshotInfo{
		id:        "sess-1",
		cwd:       workspace,
		agent:     "agy",
		createdAt: time.Now().Add(-1 * time.Minute),
	}
	resolved := h.resolveSessionAgyTranscript(target, nil, home, "Implement token usage panel")
	if canonicalFilePath(resolved) != canonicalFilePath(transcriptPath) {
		t.Fatalf("expected %q, got %q", transcriptPath, resolved)
	}
}

func TestModelPricingAndCostEstimation(t *testing.T) {
	approxEqual := func(got, want float64) bool {
		diff := got - want
		if diff < 0 {
			diff = -diff
		}
		return diff < 1e-6
	}

	// Claude Sonnet 4.5: $3/M in, $15/M out, $0.30/M cache read, $3.75/M cache write 5m, $6/M cache write 1h
	cost, priced := estimateTurnCostUSD("claude", "us.anthropic.claude-sonnet-4-5-20250929-v1:0", 1_000_000, 100_000, 2_000_000, 500_000, 250_000, 3_750_000)
	if !priced {
		t.Fatalf("expected claude-sonnet-4-5 to be priced")
	}
	// 3.0 + 1.5 + 0.6 + 1.875 + 1.5 = 8.475
	if !approxEqual(cost, 8.475) {
		t.Fatalf("expected claude cost=8.475, got %f", cost)
	}

	// GPT-6.2 Astra: $8/M in, $40/M out, $0.40/M cache read
	cost, priced = estimateTurnCostUSD("codex", "gpt-6.2-astra", 500_000, 100_000, 1_000_000, 0, 0, 1_500_000)
	if !priced {
		t.Fatalf("expected gpt-6.2-astra to be priced")
	}
	// 4.0 + 4.0 + 0.4 = 8.4
	if !approxEqual(cost, 8.4) {
		t.Fatalf("expected gpt-6.2-astra cost=8.4, got %f", cost)
	}

	// Gemini 4 Neon High: $3/M in, $15/M out, $0.30/M cache read
	cost, priced = estimateTurnCostUSD("agy", "gemini-4-neon-high", 1_000_000, 200_000, 1_000_000, 0, 0, 2_000_000)
	if !priced {
		t.Fatalf("expected gemini-4-neon-high to be priced")
	}
	// 3.0 + 3.0 + 0.3 = 6.3
	if !approxEqual(cost, 6.3) {
		t.Fatalf("expected gemini-4-neon-high cost=6.3, got %f", cost)
	}

	// DeepSeek V4 Flash Vision: $0.30/M in, $1.20/M out, $0.006/M cache read
	cost, priced = estimateTurnCostUSD("claude", "deepseek-v4-flash-vision-exp", 1_000_000, 500_000, 1_000_000, 0, 0, 2_000_000)
	if !priced {
		t.Fatalf("expected deepseek-v4-flash-vision-exp to be priced")
	}
	// 0.30 + 0.60 + 0.006 = 0.906
	if !approxEqual(cost, 0.906) {
		t.Fatalf("expected deepseek cost=0.906, got %f", cost)
	}

	// Gemini 2.5 Pro long context (>200K): $2.50/M in, $15/M out, $0.25/M cache read
	cost, priced = estimateTurnCostUSD("agy", "gemini-2.5-pro", 1_000_000, 100_000, 0, 0, 0, 250_000)
	if !priced {
		t.Fatalf("expected gemini-2.5-pro to be priced")
	}
	// 2.50 + 1.50 = 4.0
	if !approxEqual(cost, 4.0) {
		t.Fatalf("expected gemini-2.5-pro long-context cost=4.0, got %f", cost)
	}

	// Grok 4.7 Build standard context: $2/M in, $6/M out, $0.50/M cache read
	cost, priced = estimateTurnCostUSD("grok", "grok-4.7-build", 500_000, 100_000, 1_000_000, 0, 0, 150_000)
	if !priced {
		t.Fatalf("expected grok-4.7-build to be priced")
	}
	// 1.0 + 0.6 + 0.5 = 2.1
	if !approxEqual(cost, 2.1) {
		t.Fatalf("expected grok-4.7-build cost=2.1, got %f", cost)
	}

	// Grok 4.7 Build long context (>200K): $4/M in, $12/M out, $1/M cache read
	cost, priced = estimateTurnCostUSD("grok", "xai/grok-4.7-build", 500_000, 100_000, 1_000_000, 0, 0, 250_000)
	if !priced {
		t.Fatalf("expected xai/grok-4.7-build to be priced")
	}
	// 2.0 + 1.2 + 1.0 = 4.2
	if !approxEqual(cost, 4.2) {
		t.Fatalf("expected xai/grok-4.7-build long-context cost=4.2, got %f", cost)
	}

	// Grok Code Fast: $0.20/M in, $1.50/M out, $0.02/M cache read
	cost, priced = estimateTurnCostUSD("grok", "grok-code-fast-1", 1_000_000, 200_000, 1_000_000, 0, 0, 100_000)
	if !priced {
		t.Fatalf("expected grok-code-fast-1 to be priced")
	}
	// 0.20 + 0.30 + 0.02 = 0.52
	if !approxEqual(cost, 0.52) {
		t.Fatalf("expected grok-code-fast-1 cost=0.52, got %f", cost)
	}

	// Unknown custom model should be marked unpriced rather than guessing.
	cost, priced = estimateTurnCostUSD("claude", "my-private-local-llm-7b", 100_000, 10_000, 0, 0, 0, 100_000)
	if priced || cost != 0 {
		t.Fatalf("expected unknown model to be unpriced with cost=0, got priced=%v cost=%f", priced, cost)
	}
}

func TestHostAggregationIncludesEstimatedCostsAndByModel(t *testing.T) {
	home := t.TempDir()
	now := time.Date(2026, 12, 8, 12, 0, 0, 0, time.Local)

	// Claude session with two turns: one known model (with 5m+1h cache write) and one unknown model.
	claudeDir := filepath.Join(home, ".claude", "projects", "-tmp-cost")
	if err := os.MkdirAll(claudeDir, 0700); err != nil {
		t.Fatal(err)
	}
	claudeContent := "" +
		`{"type":"assistant","uuid":"a1","timestamp":"` + now.UTC().Format(time.RFC3339) + `","message":{"id":"m1","model":"claude-sonnet-4-5","usage":{"input_tokens":100000,"cache_creation_input_tokens":100000,"cache_creation":{"ephemeral_5m_input_tokens":60000,"ephemeral_1h_input_tokens":40000},"cache_read_input_tokens":200000,"output_tokens":50000}}}` + "\n" +
		`{"type":"assistant","uuid":"a2","timestamp":"` + now.UTC().Format(time.RFC3339) + `","message":{"id":"m2","model":"custom-unpriced-model","usage":{"input_tokens":5000,"output_tokens":1000}}}` + "\n"
	if err := os.WriteFile(filepath.Join(claudeDir, "s1.jsonl"), []byte(claudeContent), 0600); err != nil {
		t.Fatal(err)
	}

	h := &Host{
		homeDirOverride: home,
		db:              database{HostID: "host-cost-test"},
		tokenFileCache:  map[string]parsedTokenFile{},
	}
	resp := h.collectHostTokenUsage(7, now)

	// Expected Sonnet 4.5 cost:
	// input: 100k * 3 / 1M = 0.30
	// cache5m: 60k * 3.75 / 1M = 0.225
	// cache1h: 40k * 6.0 / 1M = 0.24
	// cacheRead: 200k * 0.30 / 1M = 0.06
	// output: 50k * 15 / 1M = 0.75
	// total = 1.575
	wantCost := 1.575
	if diff := resp.Totals.EstimatedCostUSD - wantCost; diff < -1e-6 || diff > 1e-6 {
		t.Fatalf("expected Totals.EstimatedCostUSD=%f, got %f", wantCost, resp.Totals.EstimatedCostUSD)
	}
	if diff := resp.Today.EstimatedCostUSD - wantCost; diff < -1e-6 || diff > 1e-6 {
		t.Fatalf("expected Today.EstimatedCostUSD=%f, got %f", wantCost, resp.Today.EstimatedCostUSD)
	}
	if resp.Totals.UnpricedTokens != 6000 {
		t.Fatalf("expected UnpricedTokens=6000, got %d", resp.Totals.UnpricedTokens)
	}
	if len(resp.ByModel) != 2 {
		t.Fatalf("expected 2 models in ByModel, got %d", len(resp.ByModel))
	}
	if resp.ByModel[0].Model != "claude-sonnet-4-5" || !resp.ByModel[0].Priced {
		t.Fatalf("unexpected top model: %+v", resp.ByModel[0])
	}
	if resp.ByModel[1].Model != "custom-unpriced-model" || resp.ByModel[1].Priced {
		t.Fatalf("unexpected unpriced model: %+v", resp.ByModel[1])
	}
	if len(resp.ByAgent) != 1 || resp.ByAgent[0].UnpricedTokens != 6000 {
		t.Fatalf("unexpected ByAgent summary: %+v", resp.ByAgent)
	}
}

func TestParseGrokTokenFileAndSubagentExclusion(t *testing.T) {
	home := t.TempDir()
	workspace := filepath.Join(home, "codes", "demo")
	if err := os.MkdirAll(workspace, 0700); err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 12, 14, 15, 0, 0, 0, time.Local)
	yesterday := now.AddDate(0, 0, -1)

	encodedCwd := url.PathEscape(workspace)
	mainID := "01a27250-d0f4-72c2-9fc1-354f32b6515a"
	subID := "01a27254-5412-7843-b3de-ac29d5c191c4"
	subResumeID := "01a27269-f5d6-7b42-a499-7d1ec778121c"

	mainDir := filepath.Join(home, ".grok", "sessions", encodedCwd, mainID)
	subDir := filepath.Join(home, ".grok", "sessions", encodedCwd, subID)
	subResumeDir := filepath.Join(home, ".grok", "sessions", encodedCwd, subResumeID)
	for _, d := range []string{mainDir, subDir, subResumeDir} {
		if err := os.MkdirAll(d, 0700); err != nil {
			t.Fatal(err)
		}
	}

	// Main session: turn 1 yesterday (10000 in, 6000 cached, 500 out, costUsdTicks=1500000000 -> $0.15)
	// turn 2 today (20000 in, 15000 cached, 1000 out, costUsdTicks=2500000000 -> $0.25)
	// plus in-flight delta in session totals (5000 in, 4000 cached, 200 out, costUsdTicks=500000000 -> $0.05)
	mainUsage := `{
  "sessionId": "` + mainID + `",
  "updatedAt": "` + now.UTC().Format(time.RFC3339) + `",
  "session": {
    "inputTokens": 35000,
    "outputTokens": 1700,
    "cachedReadTokens": 25000,
    "cacheCreationTokens": 0,
    "reasoningTokens": 900,
    "totalTokens": 36700,
    "modelCalls": 12,
    "costUsdTicks": 4500000000,
    "turnCount": 2,
    "primaryModelId": "grok-4.7-build",
    "modelUsage": {
      "grok-4.7-build": {
        "inputTokens": 35000,
        "outputTokens": 1700,
        "cachedReadTokens": 25000,
        "cacheCreationTokens": 0,
        "reasoningTokens": 900,
        "totalTokens": 36700,
        "modelCalls": 12,
        "costUsdTicks": 4500000000
      }
    }
  },
  "turns": [
    {
      "turnNumber": 1,
      "endedAt": "` + yesterday.UTC().Format(time.RFC3339) + `",
      "inputTokens": 10000,
      "outputTokens": 500,
      "cachedReadTokens": 6000,
      "cacheCreationTokens": 0,
      "reasoningTokens": 200,
      "totalTokens": 10500,
      "costUsdTicks": 1500000000,
      "primaryModelId": "grok-4.7-build",
      "modelUsage": {
        "grok-4.7-build": {
          "inputTokens": 10000,
          "outputTokens": 500,
          "cachedReadTokens": 6000,
          "cacheCreationTokens": 0,
          "totalTokens": 10500,
          "costUsdTicks": 1500000000
        }
      }
    },
    {
      "turnNumber": 2,
      "endedAt": "` + now.UTC().Format(time.RFC3339) + `",
      "inputTokens": 20000,
      "outputTokens": 1000,
      "cachedReadTokens": 15000,
      "cacheCreationTokens": 0,
      "reasoningTokens": 500,
      "totalTokens": 21000,
      "costUsdTicks": 2500000000,
      "primaryModelId": "grok-4.7-build",
      "modelUsage": {
        "grok-4.7-build": {
          "inputTokens": 20000,
          "outputTokens": 1000,
          "cachedReadTokens": 15000,
          "cacheCreationTokens": 0,
          "totalTokens": 21000,
          "costUsdTicks": 2500000000
        }
      }
    }
  ]
}`
	if err := os.WriteFile(filepath.Join(mainDir, "usage.json"), []byte(mainUsage), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(mainDir, "summary.json"), []byte(`{"current_model_id":"grok-4.7","context_window":500000}`), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(mainDir, "updates.jsonl"), []byte(
		`{"method":"session/update","params":{"_meta":{"totalTokens":120000}}}`+"\n"+
			`{"method":"session/update","params":{"_meta":{"totalTokens":261539}}}`+"\n",
	), 0600); err != nil {
		t.Fatal(err)
	}

	// Subagent & subagent_resume sessions should be ignored because Grok rolls them up into parent usage.json.
	subUsage := `{
  "sessionId": "` + subID + `",
  "updatedAt": "` + now.UTC().Format(time.RFC3339) + `",
  "session": {
    "inputTokens": 999999,
    "outputTokens": 11111,
    "cachedReadTokens": 800000,
    "totalTokens": 1011110,
    "costUsdTicks": 99000000000,
    "primaryModelId": "grok-4.7-build"
  },
  "turns": []
}`
	if err := os.WriteFile(filepath.Join(subDir, "usage.json"), []byte(subUsage), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(subDir, "summary.json"), []byte(`{"session_kind":"subagent","current_model_id":"grok-4.7"}`), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(subResumeDir, "usage.json"), []byte(subUsage), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(subResumeDir, "summary.json"), []byte(`{"session_kind":"subagent_resume","current_model_id":"grok-4.7"}`), 0600); err != nil {
		t.Fatal(err)
	}

	// 1. Direct parse & live context enrichment
	parsed, ok := parseGrokTokenFile(filepath.Join(mainDir, "usage.json"), now)
	if !ok {
		t.Fatalf("expected parseGrokTokenFile to succeed")
	}
	if parsed.session.InputTokens != 10000 {
		t.Fatalf("expected uncached InputTokens=10000, got %d", parsed.session.InputTokens)
	}
	if parsed.session.CacheReadTokens != 25000 {
		t.Fatalf("expected CacheReadTokens=25000, got %d", parsed.session.CacheReadTokens)
	}
	if parsed.session.OutputTokens != 1700 {
		t.Fatalf("expected OutputTokens=1700, got %d", parsed.session.OutputTokens)
	}
	if parsed.session.TotalTokens != 36700 {
		t.Fatalf("expected TotalTokens=36700, got %d", parsed.session.TotalTokens)
	}
	if diff := parsed.session.EstimatedCostUSD - 0.45; diff < -1e-6 || diff > 1e-6 {
		t.Fatalf("expected EstimatedCostUSD=0.45, got %f", parsed.session.EstimatedCostUSD)
	}
	if parsed.session.Model != "grok-4.7-build" {
		t.Fatalf("expected Model=grok-4.7-build, got %q", parsed.session.Model)
	}
	usageCopy := parsed.session
	enrichGrokLiveSessionContext(mainDir, &usageCopy)
	if usageCopy.ContextTokens != 261539 {
		t.Fatalf("expected ContextTokens=261539, got %d", usageCopy.ContextTokens)
	}
	if usageCopy.ContextWindow != 500000 {
		t.Fatalf("expected ContextWindow=500000, got %d", usageCopy.ContextWindow)
	}

	// 2. Host-wide aggregation excludes subagents and splits by day accurately
	h := &Host{
		homeDirOverride:    home,
		db:                 database{HostID: "host-grok-test"},
		sessionTranscripts: map[string]string{},
		transcriptOwners:   map[string]string{},
		tokenFileCache:     map[string]parsedTokenFile{},
	}
	resp := h.collectHostTokenUsage(7, now)
	if resp.Totals.SessionCount != 1 {
		t.Fatalf("expected exactly 1 top-level Grok session (subagents excluded), got %d", resp.Totals.SessionCount)
	}
	if resp.Totals.TotalTokens != 36700 {
		t.Fatalf("expected Totals.TotalTokens=36700, got %d", resp.Totals.TotalTokens)
	}
	// Today: turn 2 (21000) + in-flight delta (5200) = 26200; cost = 0.25 + 0.05 = 0.30
	if resp.Today.TotalTokens != 26200 {
		t.Fatalf("expected Today.TotalTokens=26200, got %d", resp.Today.TotalTokens)
	}
	if diff := resp.Today.EstimatedCostUSD - 0.30; diff < -1e-6 || diff > 1e-6 {
		t.Fatalf("expected Today.EstimatedCostUSD=0.30, got %f", resp.Today.EstimatedCostUSD)
	}
	if diff := resp.Totals.EstimatedCostUSD - 0.45; diff < -1e-6 || diff > 1e-6 {
		t.Fatalf("expected Totals.EstimatedCostUSD=0.45, got %f", resp.Totals.EstimatedCostUSD)
	}
	if len(resp.ByAgent) != 1 || resp.ByAgent[0].Agent != "grok" {
		t.Fatalf("unexpected ByAgent: %+v", resp.ByAgent)
	}
	if len(resp.ByModel) != 1 || resp.ByModel[0].Model != "grok-4.7-build" || !resp.ByModel[0].Priced {
		t.Fatalf("unexpected ByModel: %+v", resp.ByModel)
	}

	// 3. Live session resolution via CWD fallback skips subagents and resolves main usage.json
	resolved := h.resolveSessionGrokUsagePath(sessionSnapshotInfo{
		id:        "sess-grok-1",
		cwd:       workspace,
		agent:     "grok",
		createdAt: time.Now().Add(-1 * time.Minute),
	}, nil, home)
	wantPath := canonicalFilePath(filepath.Join(mainDir, "usage.json"))
	if canonicalFilePath(resolved) != wantPath {
		t.Fatalf("expected resolved=%q, got %q", wantPath, resolved)
	}

	// 4. active_sessions.json PID correlation resolves the exact session
	activeJSON := `[{"session_id":"` + mainID + `","pid":42424,"cwd":"` + workspace + `","opened_at":"` + now.UTC().Format(time.RFC3339) + `"}]`
	if err := os.WriteFile(filepath.Join(home, ".grok", "active_sessions.json"), []byte(activeJSON), 0600); err != nil {
		t.Fatal(err)
	}
	activePaths := activeGrokUsagePathsForPIDs(filepath.Join(home, ".grok"), filepath.Join(home, ".grok", "sessions"), []int{42424})
	if len(activePaths) != 1 || canonicalFilePath(activePaths[0]) != wantPath {
		t.Fatalf("expected activePaths=[%q], got %v", wantPath, activePaths)
	}
}
