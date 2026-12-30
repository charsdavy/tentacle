package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func initMultiAgentTestGitRepo(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	runGit := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=Tester",
			"GIT_AUTHOR_EMAIL=test@tentacle.local",
			"GIT_COMMITTER_NAME=Tester",
			"GIT_COMMITTER_EMAIL=test@tentacle.local",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v failed: %s (%v)", args, string(out), err)
		}
	}
	runGit("init", "-b", "main")
	if err := os.WriteFile(filepath.Join(dir, "app.txt"), []byte("line1\nline2\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".env.local"), []byte("SECRET=dev\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, ".gitignore"), []byte(".env.local\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit("add", "app.txt", ".gitignore")
	runGit("commit", "-m", "initial")
	return dir
}

func TestZeroTouchMCPAndPermissionProfiles(t *testing.T) {
	h, _, _ := fixture(t)

	// Claude readonly must use plan mode + hooks + mcp-config + optional system prompt.
	claudeRO := strings.Join(h.buildPresetLaunchCommandWithOptions(PresetLaunchOptions{
		Preset:             "claude",
		PermissionProfile:  permissionProfileReadOnly,
		SystemPromptAppend: "You are a reviewer.",
		EnableMCP:          true,
	}), " ")
	if !strings.Contains(claudeRO, "--permission-mode plan") {
		t.Fatalf("expected claude readonly plan mode, got: %s", claudeRO)
	}
	if !strings.Contains(claudeRO, "--mcp-config") || !strings.Contains(claudeRO, "--settings") {
		t.Fatalf("expected claude zero-touch hooks and mcp-config, got: %s", claudeRO)
	}
	if !strings.Contains(claudeRO, "--append-system-prompt") {
		t.Fatalf("expected system prompt append, got: %s", claudeRO)
	}

	// Codex readonly must use read-only sandbox + notify + mcp_servers.tentacle.
	codexRO := strings.Join(h.buildPresetLaunchCommandWithOptions(PresetLaunchOptions{
		Preset:            "codex",
		PermissionProfile: permissionProfileReadOnly,
		EnableMCP:         true,
	}), " ")
	if !strings.Contains(codexRO, "-s read-only") {
		t.Fatalf("expected codex readonly sandbox, got: %s", codexRO)
	}
	if !strings.Contains(codexRO, "mcp_servers.tentacle.command=") || !strings.Contains(codexRO, "notify=") {
		t.Fatalf("expected codex notify and MCP auto-wire, got: %s", codexRO)
	}

	// Codex worktree_auto must use autonomous flag.
	codexWT := strings.Join(h.buildPresetLaunchCommandWithOptions(PresetLaunchOptions{
		Preset:            "codex",
		PermissionProfile: permissionProfileWorktreeAuto,
		EnableMCP:         true,
	}), " ")
	if !strings.Contains(codexWT, "--dangerously-bypass-approvals-and-sandbox") {
		t.Fatalf("expected codex worktree_auto bypass flag, got: %s", codexWT)
	}
}

func TestBusStatePersistenceAcrossReload(t *testing.T) {
	h, srv, token := fixture(t)
	sessA := newSession(t, srv, token)
	sessB := newSession(t, srv, token)

	tokA := h.mintSessionIPCToken(sessA)
	if _, err := h.setSessionAlias(sessB, "reviewer"); err != nil {
		t.Fatalf("set alias: %v", err)
	}
	if _, err := h.sendTabMessage(sessA, sessB, "question", "Check edge cases", "", ""); err != nil {
		t.Fatalf("send msg: %v", err)
	}

	// Simulate Host hot-restart by loading a fresh sessionBus from the same stateDir.
	reloaded := newSessionBus(h.dir)
	if reloaded.aliases[sessB] != "reviewer" {
		t.Fatalf("expected persisted alias 'reviewer', got %q", reloaded.aliases[sessB])
	}
	if len(reloaded.mailboxes[sessB]) != 1 || reloaded.mailboxes[sessB][0].Body != "Check edge cases" {
		t.Fatalf("expected persisted mailbox message, got %+v", reloaded.mailboxes[sessB])
	}
	if reloaded.sessionTokens[sessA] != tokA {
		t.Fatalf("expected persisted IPC token for %s", sessA)
	}
}

func TestGitWorktreeLifecyclePortsConflictsAndBidirectionalHandoff(t *testing.T) {
	h, _, _ := fixture(t)
	repo := initMultiAgentTestGitRepo(t)
	ctx := context.Background()

	// Create two worktrees and verify isolated ports, .env.local bootstrap copy, and conflict detection.
	wt1, err := h.createWorktree(ctx, CreateWorktreeRequest{Cwd: repo, Role: "worker-a"})
	if err != nil {
		t.Fatalf("create wt1: %v", err)
	}
	wt2, err := h.createWorktree(ctx, CreateWorktreeRequest{Cwd: repo, Role: "worker-b"})
	if err != nil {
		t.Fatalf("create wt2: %v", err)
	}
	if wt1.Port == 0 || wt2.Port == 0 || wt1.Port == wt2.Port {
		t.Fatalf("expected unique non-zero worktree ports, got wt1=%d wt2=%d", wt1.Port, wt2.Port)
	}
	if _, err := os.Stat(filepath.Join(wt1.Path, ".env.local")); err != nil {
		t.Fatalf("expected .env.local copied into worktree: %v", err)
	}

	// Modify same file in both worktrees -> conflict warning must surface in listWorktrees.
	if err := os.WriteFile(filepath.Join(wt1.Path, "app.txt"), []byte("line1\nworker-a\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(wt2.Path, "app.txt"), []byte("line1\nworker-b\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	listed := h.listWorktrees(ctx, wt1.RepoRoot, "", true)
	if len(listed) != 2 || len(listed[0].ConflictFiles) == 0 || listed[0].ConflictFiles[0] != "app.txt" {
		t.Fatalf("expected conflictFiles=[app.txt], got %+v", listed)
	}

	// Worktree diff must report app.txt.
	diff, err := h.collectWorktreeDiff(ctx, wt1)
	if err != nil || diff.Summary.Files != 1 {
		t.Fatalf("unexpected worktree diff: err=%v summary=%+v", err, diff.Summary)
	}

	// Discard wt2 and squash_apply wt1 back into main repo.
	if _, err := h.mergeWorktree(ctx, wt2.ID, MergeWorktreeRequest{Mode: "discard"}); err != nil {
		t.Fatalf("discard wt2: %v", err)
	}
	if _, err := h.mergeWorktree(ctx, wt1.ID, MergeWorktreeRequest{Mode: "squash_apply"}); err != nil {
		t.Fatalf("merge wt1: %v", err)
	}
	mainContent, _ := os.ReadFile(filepath.Join(repo, "app.txt"))
	if !strings.Contains(string(mainContent), "worker-a") {
		t.Fatalf("expected squash_apply changes in main repo, got %q", string(mainContent))
	}

	// Test bidirectional Main -> Worktree detach and Worktree -> Main handoff.
	detached, _, err := h.detachToWorktree(ctx, DetachWorktreeRequest{Cwd: repo, Role: "detached"})
	if err != nil {
		t.Fatalf("detachToWorktree: %v", err)
	}
	// Main repo must now be clean again!
	if dirty := listDirtyFilesInDir(ctx, repo); len(dirty) != 0 {
		t.Fatalf("expected clean main repo after detach, got %v", dirty)
	}
	wtDetachedContent, _ := os.ReadFile(filepath.Join(detached.Path, "app.txt"))
	if !strings.Contains(string(wtDetachedContent), "worker-a") {
		t.Fatalf("expected detached changes inside worktree, got %q", string(wtDetachedContent))
	}
	// Handoff worktree back to clean main repo.
	if _, err := h.handoffWorktreeToMain(ctx, detached.ID, true); err != nil {
		t.Fatalf("handoffWorktreeToMain: %v", err)
	}
	restoredMain, _ := os.ReadFile(filepath.Join(repo, "app.txt"))
	if !strings.Contains(string(restoredMain), "worker-a") {
		t.Fatalf("expected handed-off changes back in main repo, got %q", string(restoredMain))
	}
}

func TestAgentRunBlackboardVerdictAttentionAndDiffComments(t *testing.T) {
	h, srv, token := fixture(t)
	repo := initMultiAgentTestGitRepo(t)
	ctx := context.Background()

	// Create a review_loop run anchored on a coder session.
	coderSess := newSession(t, srv, token)
	run, err := h.createAgentRun(ctx, CreateRunRequest{
		SourceSessionID: coderSess,
		Title:           "Auth Refactor Review",
		Topology:        "review_loop",
		Goal:            "Review auth refactor",
		Cwd:             repo,
		MaxRounds:       3,
		MaxCostUSD:      5.0,
		Nodes: []CreateRunNodeSpec{
			{ID: "reviewer", Role: "reviewer", Title: "Reviewer", AgentPreset: "terminal", PermissionProfile: permissionProfileReadOnly},
		},
	})
	if err != nil {
		t.Fatalf("createAgentRun: %v", err)
	}
	if len(run.Nodes) != 2 || run.Nodes[1].PermissionProfile != permissionProfileReadOnly {
		t.Fatalf("unexpected run nodes: %+v", run.Nodes)
	}
	reviewerSess := run.Nodes[1].SessionID

	// Test Blackboard CAS update via MCP tools.
	tokRev := h.mintSessionIPCToken(reviewerSess)
	ipcRev := newRelayIPCClient(h.bus.ipcSocketPath, tokRev)

	var mcpOut bytes.Buffer
	mcpReq := func(id int, name string, args map[string]any) map[string]any {
		t.Helper()
		mcpOut.Reset()
		line, _ := json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"id":      id,
			"method":  "tools/call",
			"params":  map[string]any{"name": name, "arguments": args},
		})
		if err := serveMCPStdio(ipcRev, bytes.NewReader(append(line, '\n')), &mcpOut); err != nil {
			t.Fatalf("mcp %s: %v", name, err)
		}
		var resp struct {
			Result struct {
				Content []struct {
					Text string `json:"text"`
				} `json:"content"`
				IsError bool `json:"isError"`
			} `json:"result"`
		}
		if err := json.Unmarshal(mcpOut.Bytes(), &resp); err != nil {
			t.Fatalf("decode mcp resp: %v", err)
		}
		if resp.Result.IsError {
			t.Fatalf("mcp %s error: %s", name, resp.Result.Content[0].Text)
		}
		var parsed map[string]any
		_ = json.Unmarshal([]byte(resp.Result.Content[0].Text), &parsed)
		return parsed
	}

	boardResp := mcpReq(1, "tentacle_board_write", map[string]any{
		"expectedRevision": 1,
		"setNotes":         map[string]any{"api_contract": "use snake_case"},
		"upsertTasks":      []map[string]any{{"title": "Check auth middleware", "status": "done"}},
	})
	if boardResp["board"] == nil {
		t.Fatalf("expected board payload, got %+v", boardResp)
	}

	// Reviewer submits request_changes -> must increment CurrentRound to 2 and deliver message to coder!
	mcpReq(2, "tentacle_submit_verdict", map[string]any{
		"verdict":  "request_changes",
		"summary":  "Missing nil check",
		"findings": []string{"auth.go:42 handle nil token"},
	})
	afterLoop, _ := h.getAgentRun(run.ID)
	if afterLoop.CurrentRound != 2 {
		t.Fatalf("expected round 2 after request_changes, got %d", afterLoop.CurrentRound)
	}
	if msgs := h.listTabMessages(coderSess, true); len(msgs) == 0 {
		t.Fatal("expected review feedback message delivered to coder session")
	}

	// Reviewer asks human a structured question (non-blocking wait=false) -> user responds via REST.
	askResp := mcpReq(3, "tentacle_ask_human", map[string]any{
		"title":   "Keep legacy token route?",
		"body":    "Found deprecated /v0/token handler.",
		"options": []map[string]any{{"id": "keep", "label": "Keep for 1 release", "recommended": true}, {"id": "drop", "label": "Remove now"}},
		"wait":    false,
	})
	attMap, _ := askResp["item"].(map[string]any)
	attID, _ := attMap["id"].(string)
	if attID == "" {
		t.Fatalf("expected attention item id, got %+v", askResp)
	}
	resolved, err := h.respondAttentionItem(attID, RespondAttentionRequest{
		SelectedOption: "keep",
		ResponseText:   "Keep it with deprecation header.",
	})
	if err != nil || resolved.Status != attentionStatusResolved {
		t.Fatalf("expected resolved attention item, got err=%v status=%s", err, resolved.Status)
	}

	// Inline Diff Comments REST endpoint.
	dcBody, _ := json.Marshal(DiffCommentsRequest{
		Summary: "Minor cleanups",
		Comments: []DiffInlineComment{
			{Path: "app.txt", LineStart: 2, Body: "Use a constant here"},
		},
	})
	httpReq, _ := http.NewRequest("POST", srv.URL+"/v1/sessions/"+coderSess+"/diff-comments", bytes.NewReader(dcBody))
	httpReq.Header.Set("Authorization", "Bearer "+token)
	httpReq.Header.Set("Content-Type", "application/json")
	httpResp, err := srv.Client().Do(httpReq)
	if err != nil {
		t.Fatalf("diff-comments http: %v", err)
	}
	defer httpResp.Body.Close()
	if httpResp.StatusCode != 201 {
		t.Fatalf("expected 201 from diff-comments, got %d", httpResp.StatusCode)
	}

	// Kill Switch aborts run cleanly.
	aborted, err := h.abortAgentRun(ctx, run.ID, true)
	if err != nil || aborted.Status != runStatusCancelled {
		t.Fatalf("expected cancelled run, got err=%v status=%s", err, aborted.Status)
	}
	_ = time.Now()
}
