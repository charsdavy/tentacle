package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestParseCodexTranscriptKeepsOldTurnsAndToolOutputs(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "rollout.jsonl")
	lines := []string{
		`{"timestamp":"2026-12-09T00:00:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"first prompt"}]}}`,
		`{"timestamp":"2026-12-09T00:00:01Z","type":"response_item","payload":{"type":"reasoning","content":"` + strings.Repeat("x", 9<<20) + `"}}`,
		`{"timestamp":"2026-12-09T00:00:02Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"answer"}]}}`,
		`{"timestamp":"2026-12-09T00:00:03Z","type":"response_item","payload":{"type":"function_call","call_id":"call-1","name":"exec_command","arguments":"{\"cmd\":\"echo hello\"}"}}`,
		`{"timestamp":"2026-12-09T00:00:04Z","type":"response_item","payload":{"type":"function_call_output","call_id":"call-1","output":"hello output"}}`,
		`{"timestamp":"2026-12-09T00:00:05Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"second prompt"}]}}`,
	}
	if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	turns, truncated := parseCodexTranscript(path, dir)
	if truncated {
		t.Fatalf("did not expect truncation for a complete file")
	}
	if len(turns) != 3 {
		t.Fatalf("expected 3 turns, got %d: %+v", len(turns), turns)
	}
	if turns[0].Role != "user" || turns[0].Text != "first prompt" {
		t.Fatalf("old turn missing after large tool record: %+v", turns[0])
	}
	if len(turns[1].Tools) != 1 {
		t.Fatalf("expected tool call on assistant turn: %+v", turns[1])
	}
	if turns[1].Tools[0].Output != "hello output" {
		t.Fatalf("tool output not attached: %+v", turns[1].Tools[0])
	}
}

func TestParseClaudeTranscriptAttachesToolResults(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "session.jsonl")
	lines := []string{
		`{"type":"user","uuid":"u1","timestamp":"2026-12-09T00:00:00Z","message":{"role":"user","content":"run it"}}`,
		`{"type":"assistant","uuid":"a1","timestamp":"2026-12-09T00:00:01Z","message":{"role":"assistant","content":[{"type":"text","text":"running"},{"type":"tool_use","id":"tool-1","name":"Bash","input":{"command":"echo hi"}}]}}`,
		`{"type":"user","uuid":"u2","timestamp":"2026-12-09T00:00:02Z","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tool-1","content":"hi"}]}}`,
	}
	if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	turns, truncated := parseClaudeTranscript(path, dir)
	if truncated {
		t.Fatalf("did not expect truncation")
	}
	if len(turns) != 2 {
		t.Fatalf("expected 2 turns, got %d: %+v", len(turns), turns)
	}
	if len(turns[1].Tools) != 1 || turns[1].Tools[0].Output != "hi" {
		t.Fatalf("claude tool result not attached: %+v", turns[1].Tools)
	}
}

func TestParseCodexTranscriptKeepsEveryVisibleAssistantMessage(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "rollout.jsonl")
	lines := []string{
		`{"timestamp":"2026-12-09T00:00:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>generated</environment_context>"}]}}`,
		`{"timestamp":"2026-12-09T00:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"real prompt"}]}}`,
		`{"timestamp":"2026-12-09T00:00:02Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"first update"}]}}`,
		`{"timestamp":"2026-12-09T00:00:03Z","type":"response_item","payload":{"type":"function_call","call_id":"call-1","name":"exec_command","arguments":"{\"cmd\":\"echo hi\"}"}}`,
		`{"timestamp":"2026-12-09T00:00:04Z","type":"response_item","payload":{"type":"function_call_output","call_id":"call-1","output":"hi"}}`,
		`{"timestamp":"2026-12-09T00:00:05Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"second update"}]}}`,
		`{"timestamp":"2026-12-09T00:00:06Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"final answer"}]}}`,
	}
	if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	turns, truncated := parseCodexTranscript(path, dir)
	if truncated {
		t.Fatal("did not expect truncation")
	}
	if len(turns) != 4 {
		t.Fatalf("expected one turn per visible Codex message, got %d: %+v", len(turns), turns)
	}
	wantText := []string{"real prompt", "first update", "second update", "final answer"}
	for index, want := range wantText {
		if turns[index].Text != want {
			t.Fatalf("turn %d text = %q, want %q", index, turns[index].Text, want)
		}
	}
	if len(turns[1].Tools) != 1 || turns[1].Tools[0].Output != "hi" {
		t.Fatalf("tool output should attach to the preceding assistant message: %+v", turns[1].Tools)
	}
}

func TestParseClaudeTranscriptSplitsDistinctAssistantMessages(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "session.jsonl")
	lines := []string{
		`{"type":"user","uuid":"u1","timestamp":"2026-12-09T00:00:00Z","message":{"role":"user","content":"do it"}}`,
		`{"type":"assistant","uuid":"a1","timestamp":"2026-12-09T00:00:01Z","message":{"id":"msg-1","role":"assistant","content":[{"type":"text","text":"stream chunk one"}]}}`,
		`{"type":"assistant","uuid":"a2","timestamp":"2026-12-09T00:00:02Z","message":{"id":"msg-1","role":"assistant","content":[{"type":"text","text":"stream chunk two"}]}}`,
		`{"type":"assistant","uuid":"a3","timestamp":"2026-12-09T00:00:03Z","message":{"id":"msg-2","role":"assistant","content":[{"type":"text","text":"separate reply"}]}}`,
	}
	if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	turns, truncated := parseClaudeTranscript(path, dir)
	if truncated {
		t.Fatal("did not expect truncation")
	}
	if len(turns) != 3 {
		t.Fatalf("expected streaming chunks to merge but distinct messages to split, got %d: %+v", len(turns), turns)
	}
	if turns[1].Text != "stream chunk one\n\nstream chunk two" {
		t.Fatalf("streaming chunks merged incorrectly: %q", turns[1].Text)
	}
	if turns[2].Text != "separate reply" {
		t.Fatalf("distinct assistant message merged incorrectly: %q", turns[2].Text)
	}
}

func TestFormatTranscriptTurnsAsTextIncludesMessagesAndTools(t *testing.T) {
	text := formatTranscriptTurnsAsText([]transcriptTurn{
		{ID: "u1", Role: "user", Text: "do it"},
		{
			ID:   "a1",
			Role: "assistant",
			Text: "working",
			Tools: []transcriptToolCall{{
				Name:    "exec_command",
				Summary: "echo hi",
				Output:  "hi",
			}},
		},
	})
	for _, want := range []string{"USER:\ndo it", "ASSISTANT:\nworking", "[exec_command] echo hi", "hi"} {
		if !strings.Contains(text, want) {
			t.Fatalf("formatted transcript missing %q:\n%s", want, text)
		}
	}
}

func TestPaginateTranscriptUsesCursor(t *testing.T) {
	turns := make([]transcriptTurn, 10)
	for index := range turns {
		turns[index] = transcriptTurn{ID: strings.Repeat("t", index+1), Role: "user", Text: "x"}
	}

	page, hasMore, next := paginateTranscript(turns, nil, 4)
	if !hasMore || next == nil || *next != 6 || len(page) != 4 || page[3].ID != "tttttttttt" {
		t.Fatalf("unexpected newest page: page=%d hasMore=%v next=%v", len(page), hasMore, next)
	}

	page, hasMore, next = paginateTranscript(turns, next, 4)
	if !hasMore || next == nil || *next != 2 || len(page) != 4 || page[0].ID != "ttt" {
		t.Fatalf("unexpected middle page: page=%d hasMore=%v next=%v", len(page), hasMore, next)
	}

	page, hasMore, next = paginateTranscript(turns, next, 4)
	if hasMore || next != nil || len(page) != 2 || page[0].ID != "t" {
		t.Fatalf("unexpected oldest page: page=%d hasMore=%v next=%v", len(page), hasMore, next)
	}

	page, hasMore, next = paginateTranscript(turns, nil, 0)
	if hasMore || next != nil || len(page) != len(turns) {
		t.Fatalf("limit zero should return the complete transcript: page=%d hasMore=%v next=%v", len(page), hasMore, next)
	}
}

func TestTranscriptToolOutputIsNotCapped(t *testing.T) {
	call := transcriptToolCall{}
	large := strings.Repeat("x", 200_000)
	attachTranscriptToolOutput(&call, large, false)
	if call.Output != large || call.OutputTruncated {
		t.Fatalf("output unexpectedly truncated: len=%d flag=%v", len(call.Output), call.OutputTruncated)
	}
}

func TestTranscriptToolOutputIsCapped(t *testing.T) {
	call := transcriptToolCall{}
	large := strings.Repeat("x", maxTranscriptToolBytes+1024)
	attachTranscriptToolOutput(&call, large, false)
	if len(call.Output) > maxTranscriptToolBytes {
		t.Fatalf("output cap not enforced: len=%d", len(call.Output))
	}
	if !call.OutputTruncated {
		t.Fatal("capped output should be marked truncated")
	}
}

func TestBoundTranscriptTurnsDropsOldestTurns(t *testing.T) {
	turns := []transcriptTurn{
		{ID: "old", Role: "user", Text: strings.Repeat("a", 40)},
		{ID: "middle", Role: "assistant", Text: strings.Repeat("b", 40)},
		{ID: "new", Role: "user", Text: strings.Repeat("c", 40)},
	}
	bound, truncated := boundTranscriptTurnsWithLimit(turns, 110, false)
	if !truncated {
		t.Fatal("expected truncation")
	}
	if len(bound) != 2 || bound[0].ID != "middle" || bound[1].ID != "new" {
		t.Fatalf("unexpected bounded turns: %+v", bound)
	}
}

func TestBoundTranscriptTurnsTrimsOldToolOutputBeforeDroppingMessages(t *testing.T) {
	turns := []transcriptTurn{
		{ID: "old-user", Role: "user", Text: "old prompt"},
		{ID: "old-assistant", Role: "assistant", Text: "old answer", Tools: []transcriptToolCall{
			{Name: "exec_command", Summary: "old command", Output: strings.Repeat("x", 200)},
		}},
		{ID: "new-user", Role: "user", Text: "new prompt"},
		{ID: "new-assistant", Role: "assistant", Text: "new answer", Tools: []transcriptToolCall{
			{Name: "exec_command", Summary: "new command", Output: strings.Repeat("y", 200)},
		}},
	}
	limit := transcriptTurnsBytes(turns) - 100
	bound, truncated := boundTranscriptTurnsWithLimit(turns, limit, false)
	if !truncated {
		t.Fatal("expected truncation")
	}
	if len(bound) != len(turns) {
		t.Fatalf("message turns were dropped before old tool output: %+v", bound)
	}
	if bound[1].Tools[0].Output != "" || !bound[1].Tools[0].OutputTruncated {
		t.Fatalf("oldest tool output should be trimmed first: %+v", bound[1].Tools[0])
	}
	if bound[3].Tools[0].Output == "" {
		t.Fatalf("newest tool output should be retained: %+v", bound[3].Tools[0])
	}
}

func TestPaginatedTranscriptKeepsEveryTurnReachableUnderByteBudget(t *testing.T) {
	turns := make([]transcriptTurn, 120)
	for index := range turns {
		turns[index] = transcriptTurn{
			ID:   fmt.Sprintf("turn-%03d", index),
			Role: "user",
			Text: strings.Repeat("x", 1024),
		}
	}

	var before *int
	seen := 0
	for pageNumber := 0; pageNumber < 1000; pageNumber++ {
		page, hasMore, next, _ := paginateTranscriptPage(turns, before, 0, 8*1024)
		seen += len(page)
		if !hasMore {
			break
		}
		if next == nil || before != nil && *next >= *before {
			t.Fatalf("cursor did not move backwards: before=%v next=%v", before, next)
		}
		before = next
	}
	if seen != len(turns) {
		t.Fatalf("paged turns = %d, want %d", seen, len(turns))
	}
}

func TestBoundTranscriptSurvivesAgentExit(t *testing.T) {
	h, srv, token := fixture(t)
	dir := t.TempDir()
	path := filepath.Join(dir, ".codex", "sessions", "2026", "12", "09", "rollout.jsonl")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	lines := []string{
		`{"timestamp":"2026-12-09T00:00:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"old prompt"}]}}`,
		`{"timestamp":"2026-12-09T00:00:01Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"old answer"}]}}`,
	}
	if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	id := newID()
	h.mu.Lock()
	h.db.Sessions[id] = &Session{
		ID:        id,
		Title:     "Exited agent",
		Cwd:       dir,
		State:     "running",
		CreatedAt: time.Now().UTC().Format(time.RFC3339Nano),
		Cols:      80,
		Rows:      24,
	}
	h.mu.Unlock()
	if !h.bindSessionTranscript(id, path) {
		t.Fatal("bind failed")
	}

	status, body := request(t, srv, token, "GET", "/v1/sessions/"+id+"/transcript?turns=1000", nil)
	if status != 200 {
		t.Fatalf("transcript status %d: %v", status, body)
	}
	raw, _ := json.Marshal(body)
	var page sessionTranscriptResponse
	if err := json.Unmarshal(raw, &page); err != nil {
		t.Fatal(err)
	}
	if page.Source != "codex" || page.Agent != "codex" || len(page.Turns) != 2 {
		t.Fatalf("bound transcript was not used after agent exit: %+v", page)
	}
}

func TestTranscriptReturnsEveryMessageBeyondFifty(t *testing.T) {
	h, srv, token := fixture(t)
	dir := t.TempDir()
	path := filepath.Join(dir, ".codex", "sessions", "2026", "12", "09", "rollout.jsonl")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	lines := make([]string, 0, 120)
	for index := 0; index < 120; index++ {
		role := "user"
		if index%2 == 1 {
			role = "assistant"
		}
		text := fmt.Sprintf("message-%03d", index)
		lines = append(lines, fmt.Sprintf(
			`{"timestamp":"2026-12-09T00:00:00Z","type":"response_item","payload":{"type":"message","role":"%s","content":[{"type":"input_text","text":"%s"}]}}`,
			role,
			text,
		))
	}
	if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	id := newID()
	h.mu.Lock()
	h.db.Sessions[id] = &Session{
		ID:        id,
		Title:     "Long transcript",
		Cwd:       dir,
		State:     "running",
		CreatedAt: time.Now().UTC().Format(time.RFC3339Nano),
		Cols:      80,
		Rows:      24,
	}
	h.mu.Unlock()
	if !h.bindSessionTranscript(id, path) {
		t.Fatal("bind failed")
	}

	status, body := request(t, srv, token, "GET", "/v1/sessions/"+id+"/transcript?turns=1000", nil)
	if status != 200 {
		t.Fatalf("transcript status %d: %v", status, body)
	}
	raw, _ := json.Marshal(body)
	var page sessionTranscriptResponse
	if err := json.Unmarshal(raw, &page); err != nil {
		t.Fatal(err)
	}
	if page.TotalTurns != 120 || len(page.Turns) != 120 || page.HasMore {
		t.Fatalf("expected all 120 turns, got total=%d page=%d hasMore=%v", page.TotalTurns, len(page.Turns), page.HasMore)
	}
	if page.Turns[0].Text != "message-000" || page.Turns[119].Text != "message-119" {
		t.Fatalf("unexpected turn bounds: %q .. %q", page.Turns[0].Text, page.Turns[119].Text)
	}
}

func TestScanJSONLLinesBoundedSkipsOversizedRecord(t *testing.T) {
	path := filepath.Join(t.TempDir(), "records.jsonl")
	content := "ok\n" + strings.Repeat("x", 64) + "\ntail\n"
	if err := os.WriteFile(path, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
	var lines []string
	truncated, err := scanJSONLLinesBounded(path, 32, func(line []byte) {
		lines = append(lines, string(line))
	})
	if err != nil {
		t.Fatal(err)
	}
	if !truncated {
		t.Fatal("expected oversized record to mark truncation")
	}
	if len(lines) != 2 || lines[0] != "ok" || lines[1] != "tail" {
		t.Fatalf("unexpected lines: %#v", lines)
	}
}

func TestEvictTranscriptCacheForPath(t *testing.T) {
	path := "/tmp/tentacle-transcript.jsonl"
	h := &Host{
		transcriptCache: map[string]transcriptCacheEntry{
			"a": {path: path, turns: []transcriptTurn{{ID: "a"}}},
			"b": {path: "/tmp/other.jsonl", turns: []transcriptTurn{{ID: "b"}}},
		},
	}
	h.evictTranscriptCacheForPath(path)
	if _, ok := h.transcriptCache["a"]; ok {
		t.Fatal("entry for evicted path still present")
	}
	if _, ok := h.transcriptCache["b"]; !ok {
		t.Fatal("unrelated entry was evicted")
	}
}

func TestParseAgyTranscriptNormalizesTurnsAndToolOutputs(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "transcript.jsonl")
	lines := []string{
		`{"step_index":0,"type":"USER_INPUT","created_at":"2026-10-21T15:35:13Z","content":"<USER_REQUEST>\nrun the task\n</USER_REQUEST>\n<ADDITIONAL_METADATA>ignored</ADDITIONAL_METADATA>"}`,
		`{"step_index":1,"type":"PLANNER_RESPONSE","created_at":"2026-10-21T15:35:14Z","content":"working","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"echo hi\"","toolSummary":"\"Run echo\""}}]}`,
		`{"step_index":2,"type":"GENERIC","created_at":"2026-10-21T15:35:15Z","content":"hi"}`,
		`{"step_index":3,"type":"PLANNER_RESPONSE","created_at":"2026-10-21T15:35:16Z","content":"","tool_calls":[{"name":"read_file","args":{"Path":"\"/tmp/a.txt\"","StartLine":"1","EndLine":"20"}}]}`,
		`{"step_index":4,"type":"GENERIC","created_at":"2026-10-21T15:35:17Z","content":"file body","truncated_fields":["content"]}`,
	}
	if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	turns, truncated := parseAgyTranscript(path, dir)
	if !truncated {
		t.Fatal("expected source truncation to be surfaced")
	}
	if len(turns) != 2 {
		t.Fatalf("expected 2 turns, got %d: %+v", len(turns), turns)
	}
	if turns[0].Role != "user" || turns[0].Text != "run the task" {
		t.Fatalf("unexpected user turn: %+v", turns[0])
	}
	if len(turns[1].Tools) != 2 {
		t.Fatalf("expected 2 tool calls, got %+v", turns[1].Tools)
	}
	if turns[1].Tools[0].Summary != "Run echo" || turns[1].Tools[0].Output != "hi" {
		t.Fatalf("unexpected command tool: %+v", turns[1].Tools[0])
	}
	if turns[1].Tools[1].Summary != "/tmp/a.txt" || turns[1].Tools[1].Output != "file body" || !turns[1].Tools[1].OutputTruncated {
		t.Fatalf("unexpected read tool: %+v", turns[1].Tools[1])
	}
}

func TestBindSessionTranscriptRebindsOwner(t *testing.T) {
	h := &Host{
		sessionTranscripts: map[string]string{},
		transcriptOwners:   map[string]string{},
	}
	first := filepath.Join(t.TempDir(), "first.jsonl")
	second := filepath.Join(t.TempDir(), "second.jsonl")
	for _, path := range []string{first, second} {
		if err := os.WriteFile(path, []byte("{}\n"), 0600); err != nil {
			t.Fatal(err)
		}
	}

	if !h.bindSessionTranscript("session-a", first) {
		t.Fatal("first bind failed")
	}
	if !h.bindSessionTranscript("session-a", second) {
		t.Fatal("rebind failed")
	}
	if owner := h.transcriptOwner(canonicalFilePath(first)); owner != "" {
		t.Fatalf("old transcript still owned by %q", owner)
	}
	if owner := h.transcriptOwner(canonicalFilePath(second)); owner != "session-a" {
		t.Fatalf("new transcript owner = %q", owner)
	}
}

func TestPreferredOpenTranscriptPathFollowsAgentProcess(t *testing.T) {
	if path, ok := preferredOpenTranscriptPath("/old", []string{"/new", "/old"}); !ok || path != "/new" {
		t.Fatalf("expected newest open path, got %q ok=%v", path, ok)
	}
	if path, ok := preferredOpenTranscriptPath("/old", []string{"/old"}); !ok || path != "/old" {
		t.Fatalf("expected retained binding, got %q ok=%v", path, ok)
	}
	if _, ok := preferredOpenTranscriptPath("/old", nil); ok {
		t.Fatal("did not expect a path without open transcripts")
	}
}

func TestSessionTranscriptEndpointPagesFullHistory(t *testing.T) {
	// The shell below stands in for Codex. Don't let the process monitor
	// replace the injected agent and transcript binding between page reads.
	h, srv, token := fixtureWithMonitor(t, false)
	h.homeDirOverride = t.TempDir()
	id := newSession(t, srv, token)

	dir := t.TempDir()
	path := filepath.Join(h.homeDirOverride, ".codex", "sessions", "2026", "12", "09", "rollout.jsonl")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	lines := []string{
		`{"timestamp":"2026-12-09T00:00:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"one"}]}}`,
		`{"timestamp":"2026-12-09T00:00:01Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"two"}]}}`,
		`{"timestamp":"2026-12-09T00:00:02Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"three"}]}}`,
		`{"timestamp":"2026-12-09T00:00:03Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"four"}]}}`,
		`{"timestamp":"2026-12-09T00:00:04Z","type":"response_item","payload":{"type":"function_call","call_id":"call-1","name":"exec_command","arguments":"{\"cmd\":\"echo five\"}"}}`,
		`{"timestamp":"2026-12-09T00:00:05Z","type":"response_item","payload":{"type":"function_call_output","call_id":"call-1","output":"five output"}}`,
	}
	if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	h.mu.Lock()
	h.db.Sessions[id].Agent = "codex"
	h.db.Sessions[id].Cwd = dir
	h.mu.Unlock()
	if !h.bindSessionTranscript(id, path) {
		t.Fatal("bind failed")
	}

	status, body := request(t, srv, token, "GET", "/v1/sessions/"+id+"/transcript?turns=2", nil)
	if status != 200 {
		t.Fatalf("transcript status %d: %v", status, body)
	}
	raw, _ := json.Marshal(body)
	var page sessionTranscriptResponse
	if err := json.Unmarshal(raw, &page); err != nil {
		t.Fatal(err)
	}
	if page.Source != "codex" || page.TotalTurns != 4 || !page.HasMore || page.NextBefore == nil || *page.NextBefore != 2 {
		t.Fatalf("unexpected page: %+v", page)
	}
	if len(page.Turns) != 2 || page.Turns[0].Text != "three" {
		t.Fatalf("unexpected newest page turns: %+v", page.Turns)
	}
	if len(page.Turns[1].Tools) != 1 || page.Turns[1].Tools[0].Output != "five output" {
		t.Fatalf("tool output missing: %+v", page.Turns[1].Tools)
	}

	status, body = request(t, srv, token, "GET", "/v1/sessions/"+id+"/transcript?turns=2&before="+strconv.Itoa(*page.NextBefore), nil)
	if status != 200 {
		t.Fatalf("older transcript status %d: %v", status, body)
	}
	raw, _ = json.Marshal(body)
	var older sessionTranscriptResponse
	if err := json.Unmarshal(raw, &older); err != nil {
		t.Fatal(err)
	}
	if older.HasMore || older.NextBefore != nil || len(older.Turns) != 2 || older.Turns[0].Text != "one" || older.Turns[1].Text != "two" {
		t.Fatalf("unexpected older page: %+v", older)
	}
	if older.TerminalHistory != "" {
		t.Fatal("older pages should not resend terminal history")
	}

	status, body = request(t, srv, token, "GET", "/v1/sessions/"+id+"/transcript?turns=0", nil)
	if status != 200 {
		t.Fatalf("complete transcript status %d: %v", status, body)
	}
	raw, _ = json.Marshal(body)
	var complete sessionTranscriptResponse
	if err := json.Unmarshal(raw, &complete); err != nil {
		t.Fatal(err)
	}
	if complete.HasMore || complete.NextBefore != nil || len(complete.Turns) != 4 || complete.Turns[0].Text != "one" {
		t.Fatalf("turns=0 should return the complete transcript: %+v", complete)
	}
}

func TestAlternateScreenTranscriptUsesCompleteSessionHistory(t *testing.T) {
	h, srv, token := fixture(t)
	dir := t.TempDir()
	home := t.TempDir()
	h.homeDirOverride = home
	fakeCodex := filepath.Join(dir, "codex")
	if err := os.WriteFile(fakeCodex, []byte("#!/bin/sh\nprintf '\\033[?1049h'\nsleep 30\n"), 0755); err != nil {
		t.Fatal(err)
	}
	status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       dir,
		Cols:      80,
		Rows:      24,
		Command:   []string{fakeCodex},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, out)
	}
	id := out["session"].(map[string]any)["id"].(string)

	deadline := time.Now().Add(5 * time.Second)
	for {
		stream := h.terminalStream(id)
		if stream != nil && stream.alternate.Load() {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("session did not enter the alternate screen")
		}
		time.Sleep(20 * time.Millisecond)
	}

	path := filepath.Join(home, ".codex", "sessions", "2026", "12", "09", "rollout.jsonl")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	lines := []string{
		`{"timestamp":"2026-12-09T00:00:00Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"oldest prompt"}]}}`,
		`{"timestamp":"2026-12-09T00:00:01Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"first visible update"}]}}`,
		`{"timestamp":"2026-12-09T00:00:02Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"second visible update"}]}}`,
		`{"timestamp":"2026-12-09T00:00:03Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"newest prompt"}]}}`,
	}
	if err := os.WriteFile(path, []byte(strings.Join(lines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	h.mu.Lock()
	h.db.Sessions[id].Agent = "codex"
	h.db.Sessions[id].Cwd = dir
	h.mu.Unlock()
	if !h.bindSessionTranscript(id, path) {
		t.Fatal("bind failed")
	}

	status, body := request(t, srv, token, "GET", "/v1/sessions/"+id+"/transcript?turns=1000", nil)
	if status != 200 {
		t.Fatalf("transcript status %d: %v", status, body)
	}
	raw, _ := json.Marshal(body)
	var page sessionTranscriptResponse
	if err := json.Unmarshal(raw, &page); err != nil {
		t.Fatal(err)
	}
	if !page.AlternateScreen {
		t.Fatalf("expected alternate screen: %+v", page)
	}
	if !page.TerminalHistorySynthesized {
		t.Fatalf("expected alternate-screen raw history to be reconstructed from the transcript: source=%s agent=%s turns=%d history=%q", page.Source, page.Agent, len(page.Turns), page.TerminalHistory)
	}
	if len(page.Turns) != 4 {
		t.Fatalf("expected every message in the transcript, got %d: %+v", len(page.Turns), page.Turns)
	}
	for _, want := range []string{"oldest prompt", "first visible update", "second visible update", "newest prompt"} {
		if !strings.Contains(page.TerminalHistory, want) {
			t.Fatalf("reconstructed history missing %q:\n%s", want, page.TerminalHistory)
		}
	}
}

func TestTranscriptBuilderBoundsTotalBytes(t *testing.T) {
	builder := newTranscriptBuilder(230)
	oldID := builder.appendTurn(transcriptTurn{
		ID:   "old",
		Role: "user",
		Text: strings.Repeat("a", 100),
	})
	builder.appendTurn(transcriptTurn{
		ID:   "middle",
		Role: "assistant",
		Text: strings.Repeat("b", 100),
	})
	newestID := builder.appendTurn(transcriptTurn{
		ID:   "new",
		Role: "user",
		Text: strings.Repeat("c", 100),
	})

	if builder.bytes > 230 {
		t.Fatalf("builder bytes = %d", builder.bytes)
	}
	if len(builder.turns) != 2 || builder.turns[0].ID != "middle" || builder.turns[1].ID != newestID {
		t.Fatalf("unexpected bounded turns: %+v", builder.turns)
	}
	if !builder.truncated {
		t.Fatal("expected truncation")
	}
	if builder.attach(transcriptToolRef{turnID: oldID, tool: 0}, "output", false) {
		t.Fatal("dropped turn should not accept tool output")
	}
}

func TestTranscriptBuilderCapsToolsPerTurn(t *testing.T) {
	builder := newTranscriptBuilder(8 << 20)
	tools := make([]transcriptToolCall, maxTranscriptToolsPerTurn+16)
	for index := range tools {
		tools[index] = transcriptToolCall{Name: "tool", Summary: strconv.Itoa(index)}
	}
	builder.appendTurn(transcriptTurn{Role: "assistant", Tools: tools})

	if len(builder.turns) != 1 || len(builder.turns[0].Tools) != maxTranscriptToolsPerTurn {
		t.Fatalf("tools per turn = %d", len(builder.turns[0].Tools))
	}
	if !builder.truncated {
		t.Fatal("expected truncation")
	}
}

func TestFormatTranscriptTurnsAsTextBoundedStopsAtLimit(t *testing.T) {
	text, truncated := formatTranscriptTurnsAsTextBounded([]transcriptTurn{{
		Role: "user",
		Text: strings.Repeat("x", 1000),
	}}, 64)
	if !truncated {
		t.Fatal("expected truncation")
	}
	if len(text) > 64 {
		t.Fatalf("bounded history length = %d", len(text))
	}
}

func TestBoundTerminalHistoryKeepsNewestTail(t *testing.T) {
	text, truncated := boundTerminalHistory("old line\nnew line\n", 10)
	if !truncated {
		t.Fatal("expected truncation")
	}
	if text != "new line\n" {
		t.Fatalf("bounded history = %q", text)
	}
}

func TestTranscriptScrollbackSeedKeepsEveryTurn(t *testing.T) {
	turns := make([]transcriptTurn, 100)
	for index := range turns {
		turns[index] = transcriptTurn{Role: "assistant", Text: fmt.Sprintf("message-%03d", index+1)}
	}
	text, _ := formatTranscriptTurnsAsTextBounded(turns, 0)
	seed := string(transcriptScrollbackSeed(text, 24))
	for index := 1; index <= 100; index++ {
		want := fmt.Sprintf("message-%03d", index)
		if !strings.Contains(seed, want) {
			t.Fatalf("seed lost %s", want)
		}
	}
	if !strings.Contains(seed, "\x1b[23S") {
		t.Fatalf("seed did not push history above the viewport: %q", seed[len(seed)-32:])
	}
}

func TestTranscriptTurnsTailWithinBudgetKeepsNewest(t *testing.T) {
	turns := make([]transcriptTurn, 10)
	for index := range turns {
		turns[index] = transcriptTurn{Role: "assistant", Text: strings.Repeat("x", 100) + strconv.Itoa(index)}
	}
	tail := transcriptTurnsTailWithinBudget(turns, int64(transcriptTurnBytes(turns[9]))*2)
	if len(tail) != 2 {
		t.Fatalf("tail turns = %d, want 2", len(tail))
	}
	if !strings.HasSuffix(tail[1].Text, "9") || !strings.HasSuffix(tail[0].Text, "8") {
		t.Fatalf("tail kept wrong turns: %q %q", tail[0].Text, tail[1].Text)
	}
}

func TestTranscriptScrollbackSanitizesTerminalControls(t *testing.T) {
	lines := transcriptScrollbackLines("hello\x1b]52;c;Zm9v\x07\x00world\x1b[31mred")
	joined := strings.Join(lines, "\n")
	if strings.ContainsAny(joined, "\x1b\x00\x07") {
		t.Fatalf("control bytes survived sanitization: %q", joined)
	}
	if !strings.Contains(joined, "hello") || !strings.Contains(joined, "world") || !strings.Contains(joined, "red") {
		t.Fatalf("sanitization lost text: %q", joined)
	}
}
