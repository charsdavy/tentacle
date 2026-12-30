package main

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func initTestGitRepo(t *testing.T) (string, func(...string)) {
	t.Helper()
	repoDir := t.TempDir()
	runGit := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", repoDir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=Test",
			"GIT_AUTHOR_EMAIL=test@example.com",
			"GIT_COMMITTER_NAME=Test",
			"GIT_COMMITTER_EMAIL=test@example.com",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v: %s", args, err, out)
		}
	}
	runGit("init")
	return repoDir, runGit
}

func TestSessionDiffGitAndClaudeAndTranscript(t *testing.T) {
	h, srv, token := fixture(t)
	fakeHome := t.TempDir()
	h.homeDirOverride = fakeHome

	repoDir, runGit := initTestGitRepo(t)
	fileA := filepath.Join(repoDir, "main.swift")
	if err := os.WriteFile(fileA, []byte("let line = \"short\"\nlet keep = true\n"), 0600); err != nil {
		t.Fatal(err)
	}
	runGit("add", "main.swift")
	runGit("commit", "-m", "initial")

	// Create session BEFORE edits so session baseline is clean and transcript belongs to this session.
	status, created := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       repoDir,
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-i"},
	})
	if status != 201 {
		t.Fatalf("create: %d %v", status, created)
	}
	id := created["session"].(map[string]any)["id"].(string)

	h.mu.Lock()
	h.db.Sessions[id].Agent = "claude"
	h.mu.Unlock()

	// Modify main.swift with a very long line (180+ chars) as part of THIS Claude session.
	longLine := "let veryLongExpression = configureHorizontalScrollDiffContainer(viewportWidth: 393, preserveCompleteUnwrappedLineContentWithoutAnyTruncationAtAll: true, enableSmoothScrolling: true)"
	if err := os.WriteFile(fileA, []byte(longLine+"\nlet keep = true\n"), 0600); err != nil {
		t.Fatal(err)
	}

	nowRFC := time.Now().UTC().Format(time.RFC3339)
	// Seed THIS Claude session's JSONL transcript with:
	// - applied Edit on main.swift (toolu_main) -> appears from git diff HEAD
	// - pending Edit on pending.swift (toolu_pending, no tool_result) -> appears with hasPendingApproval=true
	// - rejected Edit on rejected.swift (toolu_rejected, is_error=true) -> must NOT appear
	// - committed/reverted Edit on committed.swift (toolu_committed, not dirty in git) -> must NOT resurrect
	projectDirName := claudeProjectDirCandidates(repoDir)[0]
	claudeDir := filepath.Join(fakeHome, ".claude", "projects", projectDirName)
	if err := os.MkdirAll(claudeDir, 0700); err != nil {
		t.Fatal(err)
	}
	jsonlLines := []string{
		`{"type":"user","uuid":"u1","timestamp":"` + nowRFC + `","message":{"role":"user","content":"Fix the diff truncation on iOS"}}`,
		`{"type":"assistant","uuid":"a0","timestamp":"` + nowRFC + `","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_main","name":"Edit","input":{"file_path":"` + fileA + `","old_string":"let line = \"short\"\n","new_string":"` + strings.ReplaceAll(longLine, `"`, `\"`) + `\n"}},{"type":"tool_use","id":"toolu_rejected","name":"Edit","input":{"file_path":"` + filepath.Join(repoDir, "rejected.swift") + `","old_string":"a\n","new_string":"b\n"}},{"type":"tool_use","id":"toolu_committed","name":"Edit","input":{"file_path":"` + filepath.Join(repoDir, "committed.swift") + `","old_string":"old\n","new_string":"new\n"}}]}}`,
		`{"type":"user","uuid":"u2","timestamp":"` + nowRFC + `","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_main","is_error":false,"content":"ok"},{"type":"tool_result","tool_use_id":"toolu_rejected","is_error":true,"content":"rejected"},{"type":"tool_result","tool_use_id":"toolu_committed","is_error":false,"content":"ok"}]}}`,
		`{"type":"assistant","uuid":"a1","timestamp":"` + nowRFC + `","message":{"role":"assistant","content":[{"type":"text","text":"I will update the diff viewer to use a horizontal scroll view."},{"type":"tool_use","id":"toolu_pending","name":"Edit","input":{"file_path":"` + filepath.Join(repoDir, "pending.swift") + `","old_string":"let old = 1\n","new_string":"let updated = 2 // complete untruncated line\n"}}]}}`,
	}
	if err := os.WriteFile(filepath.Join(claudeDir, "session-1.jsonl"), []byte(strings.Join(jsonlLines, "\n")+"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	// 1. Verify /diff returns ONLY pending.swift + main.swift (NOT rejected.swift or committed.swift).
	status, diffBody := request(t, srv, token, "GET", "/v1/sessions/"+id+"/diff", nil)
	if status != 200 {
		t.Fatalf("diff status %d: %v", status, diffBody)
	}
	rawJSON, _ := json.Marshal(diffBody)
	var diffResp sessionDiffResponse
	if err := json.Unmarshal(rawJSON, &diffResp); err != nil {
		t.Fatal(err)
	}
	if !diffResp.HasPendingApproval {
		t.Fatalf("expected hasPendingApproval=true for pending Edit")
	}
	if len(diffResp.Files) != 2 {
		t.Fatalf("expected 2 diff files (pending.swift + main.swift), got %d: %+v", len(diffResp.Files), diffResp.Files)
	}
	foundLong := false
	foundPending := false
	for _, f := range diffResp.Files {
		if f.Path == "main.swift" && strings.Contains(f.UnifiedDiff, longLine) {
			foundLong = true
		}
		if f.Path == "pending.swift" && strings.Contains(f.UnifiedDiff, "+let updated = 2 // complete untruncated line") {
			foundPending = true
		}
	}
	if !foundLong || !foundPending {
		t.Fatalf("missing expected diff entries: foundLong=%v foundPending=%v files=%+v", foundLong, foundPending, diffResp.Files)
	}

	// 2. Verify /transcript returns structured user/assistant turns with embedded diff.
	status, transcriptBody := request(t, srv, token, "GET", "/v1/sessions/"+id+"/transcript", nil)
	if status != 200 {
		t.Fatalf("transcript status %d: %v", status, transcriptBody)
	}
	rawTranscript, _ := json.Marshal(transcriptBody)
	var transcriptResp sessionTranscriptResponse
	if err := json.Unmarshal(rawTranscript, &transcriptResp); err != nil {
		t.Fatal(err)
	}
	if transcriptResp.Source != "claude" || len(transcriptResp.Turns) < 2 {
		t.Fatalf("unexpected transcript: %+v", transcriptResp)
	}
	if transcriptResp.Turns[0].Role != "user" || !strings.Contains(transcriptResp.Turns[0].Text, "Fix the diff truncation") {
		t.Fatalf("unexpected user turn: %+v", transcriptResp.Turns[0])
	}
}

// These isolation tests assign an agent identity to a plain shell. Running
// the process monitor would correctly identify sleep and clear that identity
// between the two diff requests. Wait for real PTY output before matching.
func waitForTranscriptMarker(t *testing.T, h *Host, id, marker string) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		text, _, _ := h.captureSessionHistoryText(id, 80)
		if strings.Contains(text, marker) {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("missing PTY marker %q in session %s", marker, id)
}

func TestSessionDiffIsolatesSameAgentClaudeSessionsOpenAndClosed(t *testing.T) {
	h, srv, token := fixtureWithMonitor(t, false)
	fakeHome := t.TempDir()
	h.homeDirOverride = fakeHome

	repoDir, runGit := initTestGitRepo(t)
	fileB := filepath.Join(repoDir, "beta.swift")
	fileC := filepath.Join(repoDir, "gamma.swift")
	if err := os.WriteFile(fileB, []byte("let b = 1\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(fileC, []byte("let c = 1\n"), 0600); err != nil {
		t.Fatal(err)
	}
	runGit("add", ".")
	runGit("commit", "-m", "initial")

	createInRepo := func(cmd []string) string {
		status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{
			RequestID: newID(),
			Cwd:       repoDir,
			Cols:      80,
			Rows:      24,
			Command:   cmd,
		})
		if status != 201 {
			t.Fatalf("create: %d %v", status, out)
		}
		return out["session"].(map[string]any)["id"].(string)
	}
	fetchDiff := func(sid string) sessionDiffResponse {
		status, body := request(t, srv, token, "GET", "/v1/sessions/"+sid+"/diff", nil)
		if status != 200 {
			t.Fatalf("diff %s: %d %v", sid, status, body)
		}
		raw, _ := json.Marshal(body)
		var resp sessionDiffResponse
		if err := json.Unmarshal(raw, &resp); err != nil {
			t.Fatal(err)
		}
		return resp
	}

	// Concurrent Claude sessions B, C, and idle Claude session D in the SAME repo.
	idB := createInRepo([]string{"/bin/sh", "-c", "echo 'CLAUDE_TASK_B_UNIQUE_PROMPT'; sleep 30"})
	idC := createInRepo([]string{"/bin/sh", "-c", "echo 'CLAUDE_TASK_C_UNIQUE_PROMPT'; sleep 30"})
	idIdle := createInRepo([]string{"/bin/sh", "-c", "echo 'CLAUDE_IDLE_SESSION_D'; sleep 30"})
	waitForTranscriptMarker(t, h, idB, "CLAUDE_TASK_B_UNIQUE_PROMPT")
	waitForTranscriptMarker(t, h, idC, "CLAUDE_TASK_C_UNIQUE_PROMPT")
	waitForTranscriptMarker(t, h, idIdle, "CLAUDE_IDLE_SESSION_D")

	h.mu.Lock()
	h.db.Sessions[idB].Agent = "claude"
	h.db.Sessions[idC].Agent = "claude"
	h.db.Sessions[idIdle].Agent = "claude"
	h.mu.Unlock()

	if err := os.WriteFile(fileB, []byte("let b = 2\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(fileC, []byte("let c = 2\n"), 0600); err != nil {
		t.Fatal(err)
	}

	nowRFC := time.Now().UTC().Format(time.RFC3339)
	claudeDir := filepath.Join(fakeHome, ".claude", "projects", claudeProjectDirCandidates(repoDir)[0])
	if err := os.MkdirAll(claudeDir, 0700); err != nil {
		t.Fatal(err)
	}
	jsonlB := strings.Join([]string{
		`{"type":"user","uuid":"ub","timestamp":"` + nowRFC + `","message":{"role":"user","content":"CLAUDE_TASK_B_UNIQUE_PROMPT update beta"}}`,
		`{"type":"assistant","uuid":"ab","timestamp":"` + nowRFC + `","message":{"role":"assistant","content":[{"type":"tool_use","id":"tb1","name":"Edit","input":{"file_path":"` + fileB + `","old_string":"let b = 1\n","new_string":"let b = 2\n"}}]}}`,
		`{"type":"user","uuid":"ub2","timestamp":"` + nowRFC + `","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tb1","is_error":false,"content":"ok"}]}}`,
	}, "\n") + "\n"
	jsonlC := strings.Join([]string{
		`{"type":"user","uuid":"uc","timestamp":"` + nowRFC + `","message":{"role":"user","content":"CLAUDE_TASK_C_UNIQUE_PROMPT update gamma"}}`,
		`{"type":"assistant","uuid":"ac","timestamp":"` + nowRFC + `","message":{"role":"assistant","content":[{"type":"tool_use","id":"tc1","name":"Edit","input":{"file_path":"` + fileC + `","old_string":"let c = 1\n","new_string":"let c = 2\n"}}]}}`,
		`{"type":"user","uuid":"uc2","timestamp":"` + nowRFC + `","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tc1","is_error":false,"content":"ok"}]}}`,
	}, "\n") + "\n"
	if err := os.WriteFile(filepath.Join(claudeDir, "sess-b.jsonl"), []byte(jsonlB), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(claudeDir, "sess-c.jsonl"), []byte(jsonlC), 0600); err != nil {
		t.Fatal(err)
	}

	// B must ONLY see beta.swift, NEVER gamma.swift.
	diffB := fetchDiff(idB)
	if len(diffB.Files) != 1 || diffB.Files[0].Path != "beta.swift" {
		t.Fatalf("Claude session B leaked C's diff: %+v", diffB.Files)
	}
	// C must ONLY see gamma.swift, NEVER beta.swift.
	diffC := fetchDiff(idC)
	if len(diffC.Files) != 1 || diffC.Files[0].Path != "gamma.swift" {
		t.Fatalf("Claude session C leaked B's diff: %+v", diffC.Files)
	}
	// Idle Claude session D (no edits) must see 0 diffs.
	diffIdle := fetchDiff(idIdle)
	if len(diffIdle.Files) != 0 {
		t.Fatalf("Idle Claude session D leaked sibling diffs: %+v", diffIdle.Files)
	}

	// Now CLOSE session C and session B, then open a brand-new Claude session E in the same dirty repo.
	status, _ := request(t, srv, token, "DELETE", "/v1/sessions/"+idC, map[string]any{"requestId": newID()})
	if status != 200 {
		t.Fatalf("close C: %d", status)
	}
	status, _ = request(t, srv, token, "DELETE", "/v1/sessions/"+idB, map[string]any{"requestId": newID()})
	if status != 200 {
		t.Fatalf("close B: %d", status)
	}
	status, _ = request(t, srv, token, "DELETE", "/v1/sessions/"+idIdle, map[string]any{"requestId": newID()})
	if status != 200 {
		t.Fatalf("close Idle: %d", status)
	}

	idNew := createInRepo([]string{"/bin/sh", "-c", "echo 'BRAND_NEW_CLAUDE_SESSION_E'; sleep 30"})
	waitForTranscriptMarker(t, h, idNew, "BRAND_NEW_CLAUDE_SESSION_E")
	h.mu.Lock()
	h.db.Sessions[idNew].Agent = "claude"
	h.mu.Unlock()

	// Brand-new Claude session E (sole session in dirty repo!) must STILL see 0 diffs
	// and MUST NOT steal closed session B/C's transcripts or dirty git files.
	diffNew := fetchDiff(idNew)
	if len(diffNew.Files) != 0 {
		t.Fatalf("New Claude session E inherited closed sessions' diffs: %+v", diffNew.Files)
	}
	status, trBody := request(t, srv, token, "GET", "/v1/sessions/"+idNew+"/transcript", nil)
	if status != 200 || trBody["source"] != "terminal" {
		t.Fatalf("New Claude session E stole closed transcript: %d %v", status, trBody)
	}
}

func TestSessionDiffIsolatesSameAgentCodexSessionsOpenAndClosed(t *testing.T) {
	h, srv, token := fixtureWithMonitor(t, false)
	fakeHome := t.TempDir()
	h.homeDirOverride = fakeHome

	repoDir, runGit := initTestGitRepo(t)
	fileB := filepath.Join(repoDir, "codex_b.go")
	fileC := filepath.Join(repoDir, "codex_c.go")
	if err := os.WriteFile(fileB, []byte("package main\nvar b = 1\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(fileC, []byte("package main\nvar c = 1\n"), 0600); err != nil {
		t.Fatal(err)
	}
	runGit("add", ".")
	runGit("commit", "-m", "initial")

	createInRepo := func(cmd []string) string {
		status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{
			RequestID: newID(),
			Cwd:       repoDir,
			Cols:      80,
			Rows:      24,
			Command:   cmd,
		})
		if status != 201 {
			t.Fatalf("create: %d %v", status, out)
		}
		return out["session"].(map[string]any)["id"].(string)
	}
	fetchDiff := func(sid string) sessionDiffResponse {
		status, body := request(t, srv, token, "GET", "/v1/sessions/"+sid+"/diff", nil)
		if status != 200 {
			t.Fatalf("diff %s: %d %v", sid, status, body)
		}
		raw, _ := json.Marshal(body)
		var resp sessionDiffResponse
		if err := json.Unmarshal(raw, &resp); err != nil {
			t.Fatal(err)
		}
		return resp
	}

	idB := createInRepo([]string{"/bin/sh", "-c", "echo 'CODEX_SESSION_B_TASK_PROMPT'; sleep 30"})
	idC := createInRepo([]string{"/bin/sh", "-c", "echo 'CODEX_SESSION_C_TASK_PROMPT'; sleep 30"})
	waitForTranscriptMarker(t, h, idB, "CODEX_SESSION_B_TASK_PROMPT")
	waitForTranscriptMarker(t, h, idC, "CODEX_SESSION_C_TASK_PROMPT")

	h.mu.Lock()
	h.db.Sessions[idB].Agent = "codex"
	h.db.Sessions[idC].Agent = "codex"
	h.mu.Unlock()

	if err := os.WriteFile(fileB, []byte("package main\nvar b = 2\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(fileC, []byte("package main\nvar c = 2\n"), 0600); err != nil {
		t.Fatal(err)
	}

	nowRFC := time.Now().UTC().Format(time.RFC3339)
	codexDir := filepath.Join(fakeHome, ".codex", "sessions", "2026", "12", "07")
	if err := os.MkdirAll(codexDir, 0700); err != nil {
		t.Fatal(err)
	}
	rolloutB := strings.Join([]string{
		`{"timestamp":"` + nowRFC + `","type":"session_meta","payload":{"id":"codex-b","timestamp":"` + nowRFC + `","cwd":"` + repoDir + `"}}`,
		`{"timestamp":"` + nowRFC + `","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"CODEX_SESSION_B_TASK_PROMPT fix b"}]}}`,
		`{"timestamp":"` + nowRFC + `","type":"response_item","payload":{"type":"custom_tool_call","call_id":"cb1","name":"apply_patch","input":"*** Begin Patch\n*** Update File: codex_b.go\n@@\n-var b = 1\n+var b = 2\n*** End Patch"}}`,
		`{"timestamp":"` + nowRFC + `","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"cb1","output":"ok"}}`,
	}, "\n") + "\n"
	rolloutC := strings.Join([]string{
		`{"timestamp":"` + nowRFC + `","type":"session_meta","payload":{"id":"codex-c","timestamp":"` + nowRFC + `","cwd":"` + repoDir + `"}}`,
		`{"timestamp":"` + nowRFC + `","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"CODEX_SESSION_C_TASK_PROMPT fix c"}]}}`,
		`{"timestamp":"` + nowRFC + `","type":"response_item","payload":{"type":"custom_tool_call","call_id":"cc1","name":"apply_patch","input":"*** Begin Patch\n*** Update File: codex_c.go\n@@\n-var c = 1\n+var c = 2\n*** End Patch"}}`,
		`{"timestamp":"` + nowRFC + `","type":"response_item","payload":{"type":"custom_tool_call_output","call_id":"cc1","output":"ok"}}`,
	}, "\n") + "\n"
	if err := os.WriteFile(filepath.Join(codexDir, "rollout-b.jsonl"), []byte(rolloutB), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(codexDir, "rollout-c.jsonl"), []byte(rolloutC), 0600); err != nil {
		t.Fatal(err)
	}

	// Codex B must ONLY see codex_b.go, NEVER codex_c.go.
	diffB := fetchDiff(idB)
	if len(diffB.Files) != 1 || diffB.Files[0].Path != "codex_b.go" {
		t.Fatalf("Codex session B leaked C's diff: %+v", diffB.Files)
	}
	// Codex C must ONLY see codex_c.go, NEVER codex_b.go.
	diffC := fetchDiff(idC)
	if len(diffC.Files) != 1 || diffC.Files[0].Path != "codex_c.go" {
		t.Fatalf("Codex session C leaked B's diff: %+v", diffC.Files)
	}
	// Codex B's transcript must belong to B, not C.
	status, trB := request(t, srv, token, "GET", "/v1/sessions/"+idB+"/transcript", nil)
	rawTrB, _ := json.Marshal(trB)
	if status != 200 || trB["source"] != "codex" || !strings.Contains(string(rawTrB), "CODEX_SESSION_B_TASK_PROMPT") || strings.Contains(string(rawTrB), "CODEX_SESSION_C_TASK_PROMPT") {
		t.Fatalf("Codex session B transcript contaminated: %d %s", status, rawTrB)
	}

	// Close both Codex B and C, then open a brand-new Codex session D in the same dirty repo.
	if st, _ := request(t, srv, token, "DELETE", "/v1/sessions/"+idB, map[string]any{"requestId": newID()}); st != 200 {
		t.Fatalf("close codex B: %d", st)
	}
	if st, _ := request(t, srv, token, "DELETE", "/v1/sessions/"+idC, map[string]any{"requestId": newID()}); st != 200 {
		t.Fatalf("close codex C: %d", st)
	}
	idNew := createInRepo([]string{"/bin/sh", "-c", "echo 'CODEX_FRESH_SESSION_D'; sleep 30"})
	waitForTranscriptMarker(t, h, idNew, "CODEX_FRESH_SESSION_D")
	h.mu.Lock()
	h.db.Sessions[idNew].Agent = "codex"
	h.mu.Unlock()
	diffNew := fetchDiff(idNew)
	if len(diffNew.Files) != 0 {
		t.Fatalf("New Codex session D inherited closed Codex sessions' diffs: %+v", diffNew.Files)
	}
	stTrNew, trNew := request(t, srv, token, "GET", "/v1/sessions/"+idNew+"/transcript", nil)
	if stTrNew != 200 || trNew["source"] != "terminal" {
		t.Fatalf("New Codex session D stole closed Codex transcript: %d %v", stTrNew, trNew)
	}
}

func TestSessionDiffIsolatesGenericAgentAndPreExistingDirtyBaseline(t *testing.T) {
	h, srv, token := fixture(t)
	repoDir, runGit := initTestGitRepo(t)

	preFile := filepath.Join(repoDir, "preexisting.swift")
	fileB := filepath.Join(repoDir, "task_b.swift")
	fileC := filepath.Join(repoDir, "task_c.swift")
	for _, pair := range [][2]string{
		{preFile, "let pre = 1\n"},
		{fileB, "let b = 1\n"},
		{fileC, "let c = 1\n"},
	} {
		if err := os.WriteFile(pair[0], []byte(pair[1]), 0600); err != nil {
			t.Fatal(err)
		}
	}
	runGit("add", ".")
	runGit("commit", "-m", "initial")

	// Dirty preexisting.swift BEFORE Session B or C even exists!
	if err := os.WriteFile(preFile, []byte("let pre = 2 // from earlier external session\n"), 0600); err != nil {
		t.Fatal(err)
	}

	createInRepo := func(cmd []string) string {
		status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{
			RequestID: newID(),
			Cwd:       repoDir,
			Cols:      80,
			Rows:      24,
			Command:   cmd,
		})
		if status != 201 {
			t.Fatalf("create: %d %v", status, out)
		}
		return out["session"].(map[string]any)["id"].(string)
	}
	fetchDiff := func(sid string) sessionDiffResponse {
		status, body := request(t, srv, token, "GET", "/v1/sessions/"+sid+"/diff", nil)
		if status != 200 {
			t.Fatalf("diff %s: %d %v", sid, status, body)
		}
		raw, _ := json.Marshal(body)
		var resp sessionDiffResponse
		if err := json.Unmarshal(raw, &resp); err != nil {
			t.Fatal(err)
		}
		return resp
	}

	// Two sessions running the SAME generic agent ("agy") in the same repo.
	idB := createInRepo([]string{"/bin/sh", "-c", "echo 'Edited task_b.swift'; sleep 30"})
	idC := createInRepo([]string{"/bin/sh", "-c", "echo 'Edited task_c.swift'; sleep 30"})
	time.Sleep(150 * time.Millisecond)

	h.mu.Lock()
	h.db.Sessions[idB].Agent = "agy"
	h.db.Sessions[idC].Agent = "agy"
	h.mu.Unlock()

	if err := os.WriteFile(fileB, []byte("let b = 2\n"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(fileC, []byte("let c = 2\n"), 0600); err != nil {
		t.Fatal(err)
	}

	// B sees ONLY task_b.swift (neither preexisting.swift nor C's task_c.swift).
	diffB := fetchDiff(idB)
	if len(diffB.Files) != 1 || diffB.Files[0].Path != "task_b.swift" {
		t.Fatalf("Session B leaked preexisting or C's diff: %+v", diffB.Files)
	}
	// C sees ONLY task_c.swift (neither preexisting.swift nor B's task_b.swift).
	diffC := fetchDiff(idC)
	if len(diffC.Files) != 1 || diffC.Files[0].Path != "task_c.swift" {
		t.Fatalf("Session C leaked preexisting or B's diff: %+v", diffC.Files)
	}

	// Close C: B (now the sole active session in repo!) must STILL NOT absorb C's task_c.swift
	// or preexisting.swift!
	status, _ := request(t, srv, token, "DELETE", "/v1/sessions/"+idC, map[string]any{"requestId": newID()})
	if status != 200 {
		t.Fatalf("close C: %d", status)
	}
	diffBAfterClose := fetchDiff(idB)
	if len(diffBAfterClose.Files) != 1 || diffBAfterClose.Files[0].Path != "task_b.swift" {
		t.Fatalf("Session B absorbed closed session C's diff: %+v", diffBAfterClose.Files)
	}

	// If B itself later modifies preexisting.swift (changing its hash from baseline),
	// B accurately picks up its own new modification.
	if err := os.WriteFile(preFile, []byte("let pre = 3 // now edited by B\n"), 0600); err != nil {
		t.Fatal(err)
	}
	diffBModifiedPre := fetchDiff(idB)
	foundPre := false
	for _, f := range diffBModifiedPre.Files {
		if f.Path == "preexisting.swift" {
			foundPre = true
		}
		if f.Path == "task_c.swift" {
			t.Fatalf("task_c.swift must never appear in B: %+v", diffBModifiedPre.Files)
		}
	}
	if !foundPre {
		t.Fatalf("expected preexisting.swift to appear after B modified it: %+v", diffBModifiedPre.Files)
	}
}

func TestUnifiedDiffParserHandlesHunkDashesAndOversizedJSONLLine(t *testing.T) {
	raw := strings.Join([]string{
		"diff --git a/query.sql b/query.sql",
		"index 111..222 100644",
		"--- a/query.sql",
		"+++ b/query.sql",
		"@@ -1,3 +1,3 @@",
		" SELECT 1;",
		"--- old sql comment",
		"+++ /dev/null",
		" SELECT 2;",
	}, "\n")
	files := parseUnifiedDiffFiles(raw, "git", false)
	if len(files) != 1 {
		t.Fatalf("expected 1 file, got %d", len(files))
	}
	f := files[0]
	if f.Path != "query.sql" || f.Status != "modified" || f.Additions != 1 || f.Deletions != 1 {
		t.Fatalf("hunk ---/+++ corrupted parser: %+v", f)
	}

	tmp := filepath.Join(t.TempDir(), "huge.jsonl")
	huge := `{"type":"user","huge":"` + strings.Repeat("A", maxClaudeJSONLLineBytes+64) + `"}`
	tail := `{"type":"user","uuid":"u-after","message":{"role":"user","content":"kept after huge line"}}`
	if err := os.WriteFile(tmp, []byte(huge+"\n"+tail+"\n"), 0600); err != nil {
		t.Fatal(err)
	}
	lines, truncated, err := readJSONLTailLines(tmp, maxClaudeJSONLScanBytes)
	if err != nil {
		t.Fatal(err)
	}
	if !truncated || len(lines) != 1 || !strings.Contains(lines[0], "kept after huge line") {
		t.Fatalf("expected oversized line skipped and tail preserved: truncated=%v lines=%d", truncated, len(lines))
	}
}

func TestLoopbackMappingAndNativeED3AndScrollbackSync(t *testing.T) {
	h, srv, token := fixture(t)

	parsed, err := validatedLoopbackURL("http://0.0.0.0:3000/app")
	if err != nil || parsed.Host != "127.0.0.1:3000" {
		t.Fatalf("expected 0.0.0.0 loopback mapping, got %v %v", parsed, err)
	}

	id := newSession(t, srv, token)
	conn, ctx := dialTerminal(t, srv, token, id)
	defer conn.CloseNow()
	receive(t, ctx, conn, "ready")
	_ = collectStreamScrollback(t, ctx, conn)
	send(t, ctx, conn, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]

	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("printf 'PRE_CLEAR_%02d\\n' $(seq 1 40)\n")),
	})

	stream := h.terminalStream(id)
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		lines, _, _ := stream.plainTextLines(200)
		if strings.Contains(strings.Join(lines, "\n"), "PRE_CLEAR_40") {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}

	// Native CSI 2J + CSI 3J + CSI H passes straight through to viewers and
	// clears cvt.Emulator scrollback directly without any tmux workaround.
	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("printf '\\033[2J\\033[3J\\033[HPOST_%s_OK\\n' CLEAR\n")),
	})

	var live strings.Builder
	deadline = time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) && !strings.Contains(live.String(), "POST_CLEAR_OK") {
		m := receive(t, ctx, conn, "output")
		b, _ := base64.StdEncoding.DecodeString(m["data"].(string))
		live.Write(b)
	}
	if !strings.Contains(live.String(), "\x1b[3J") {
		t.Fatalf("expected native CSI 3J passthrough in live output, got %q", live.String())
	}

	send(t, ctx, conn, map[string]any{"type": "scrollback.sync", "force": true})
	snap := collectStreamScrollback(t, ctx, conn)
	if !strings.Contains(snap, "\x1b[3J") || !strings.Contains(snap, "POST_CLEAR_OK") || strings.Contains(snap, "PRE_CLEAR_01") {
		t.Fatalf("expected clean post-ED3 snapshot without stale lines, got %q", snap)
	}
}
