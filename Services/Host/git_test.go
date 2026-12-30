package main

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"testing"
)

func TestResolveGitBranch(t *testing.T) {
	t.Run("non-git directory returns empty", func(t *testing.T) {
		dir := t.TempDir()
		if got := resolveGitBranch(dir); got != "" {
			t.Fatalf("expected empty branch, got %q", got)
		}
		if got := resolveGitBranch(""); got != "" {
			t.Fatalf("expected empty branch for empty path, got %q", got)
		}
		if got := resolveGitBranch("relative/path"); got != "" {
			t.Fatalf("expected empty branch for relative path, got %q", got)
		}
	})

	t.Run("normal repo root and nested subdirectory", func(t *testing.T) {
		root := t.TempDir()
		if err := os.MkdirAll(filepath.Join(root, ".git"), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(root, ".git", "HEAD"), []byte("ref: refs/heads/feat/sidebar-git\n"), 0644); err != nil {
			t.Fatal(err)
		}
		nested := filepath.Join(root, "a", "b", "c")
		if err := os.MkdirAll(nested, 0755); err != nil {
			t.Fatal(err)
		}
		if got := resolveGitBranch(root); got != "feat/sidebar-git" {
			t.Fatalf("root branch = %q, want %q", got, "feat/sidebar-git")
		}
		if got := resolveGitBranch(nested); got != "feat/sidebar-git" {
			t.Fatalf("nested branch = %q, want %q", got, "feat/sidebar-git")
		}
	})

	t.Run("worktree gitdir file relative and absolute", func(t *testing.T) {
		base := t.TempDir()
		realGitDir := filepath.Join(base, "actual-gitdir")
		if err := os.MkdirAll(realGitDir, 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(realGitDir, "HEAD"), []byte("ref: refs/heads/worktree-branch\n"), 0644); err != nil {
			t.Fatal(err)
		}

		wtAbs := filepath.Join(base, "wt-abs")
		if err := os.MkdirAll(wtAbs, 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(wtAbs, ".git"), []byte("gitdir: "+realGitDir+"\n"), 0644); err != nil {
			t.Fatal(err)
		}
		if got := resolveGitBranch(wtAbs); got != "worktree-branch" {
			t.Fatalf("absolute worktree branch = %q, want %q", got, "worktree-branch")
		}

		wtRel := filepath.Join(base, "wt-rel")
		if err := os.MkdirAll(wtRel, 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(wtRel, ".git"), []byte("gitdir: ../actual-gitdir\n"), 0644); err != nil {
			t.Fatal(err)
		}
		if got := resolveGitBranch(wtRel); got != "worktree-branch" {
			t.Fatalf("relative worktree branch = %q, want %q", got, "worktree-branch")
		}
	})

	t.Run("detached HEAD returns 7-char short sha", func(t *testing.T) {
		root := t.TempDir()
		if err := os.MkdirAll(filepath.Join(root, ".git"), 0755); err != nil {
			t.Fatal(err)
		}
		sha := "848cc6f1234567890abcdef1234567890abcdef1"
		if err := os.WriteFile(filepath.Join(root, ".git", "HEAD"), []byte(sha+"\n"), 0644); err != nil {
			t.Fatal(err)
		}
		if got := resolveGitBranch(root); got != "848cc6f" {
			t.Fatalf("detached branch = %q, want %q", got, "848cc6f")
		}
	})

	t.Run("tag ref and corrupted HEAD", func(t *testing.T) {
		root := t.TempDir()
		if err := os.MkdirAll(filepath.Join(root, ".git"), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(root, ".git", "HEAD"), []byte("ref: refs/tags/v1.2.3\n"), 0644); err != nil {
			t.Fatal(err)
		}
		if got := resolveGitBranch(root); got != "v1.2.3" {
			t.Fatalf("tag ref = %q, want %q", got, "v1.2.3")
		}
		if err := os.WriteFile(filepath.Join(root, ".git", "HEAD"), []byte("not-a-valid-head\n"), 0644); err != nil {
			t.Fatal(err)
		}
		if got := resolveGitBranch(root); got != "" {
			t.Fatalf("corrupted HEAD = %q, want empty", got)
		}
	})
}

func TestSessionMetadataLiveCwdAndGitBranch(t *testing.T) {
	_, srv, token := fixture(t)

	nonGitDir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	repoDir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(repoDir, ".git"), 0755); err != nil {
		t.Fatal(err)
	}
	headPath := filepath.Join(repoDir, ".git", "HEAD")
	if err := os.WriteFile(headPath, []byte("ref: refs/heads/main\n"), 0644); err != nil {
		t.Fatal(err)
	}

	status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       nonGitDir,
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-i"},
	})
	if status != 201 {
		t.Fatalf("create failed: %d %v", status, out)
	}
	session := out["session"].(map[string]any)
	id := session["id"].(string)
	if session["cwd"] != nonGitDir {
		t.Fatalf("initial cwd = %v, want %s", session["cwd"], nonGitDir)
	}
	if branch, ok := session["gitBranch"]; ok && branch != "" {
		t.Fatalf("expected empty initial gitBranch, got %v", branch)
	}

	c, ctx := dialTerminal(t, srv, token, id)
	ready := receive(t, ctx, c, "ready")
	if ready["cwd"] != nonGitDir {
		t.Fatalf("ready cwd = %v, want %s", ready["cwd"], nonGitDir)
	}
	if ready["gitBranch"] != "" {
		t.Fatalf("ready gitBranch = %v, want empty", ready["gitBranch"])
	}

	send(t, ctx, c, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, ctx, c, "writer")["writer"].(map[string]any)["leaseEpoch"]

	// 1. cd into git repo -> cwd and gitBranch update live
	send(t, ctx, c, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("cd " + repoDir + "\n")),
	})
	for {
		meta := receive(t, ctx, c, "session.metadata")
		if meta["cwd"] == repoDir && meta["gitBranch"] == "main" {
			break
		}
	}

	// 2. Switch git branch in place without cd -> gitBranch updates live
	if err := os.WriteFile(headPath, []byte("ref: refs/heads/feat/live-branch\n"), 0644); err != nil {
		t.Fatal(err)
	}
	for {
		meta := receive(t, ctx, c, "session.metadata")
		if meta["cwd"] == repoDir && meta["gitBranch"] == "feat/live-branch" {
			break
		}
	}

	// 3. GET /v1/sessions also returns updated cwd and gitBranch
	status, listed := request(t, srv, token, "GET", "/v1/sessions", nil)
	if status != 200 {
		t.Fatalf("list sessions failed: %d", status)
	}
	found := false
	for _, raw := range listed["sessions"].([]any) {
		item := raw.(map[string]any)
		if item["id"] == id {
			found = true
			if item["cwd"] != repoDir || item["gitBranch"] != "feat/live-branch" {
				t.Fatalf("listed session metadata = (%v, %v), want (%s, feat/live-branch)", item["cwd"], item["gitBranch"], repoDir)
			}
		}
	}
	if !found {
		t.Fatal("session missing from GET /v1/sessions")
	}

	// 4. cd back out of git repo -> gitBranch clears to ""
	send(t, ctx, c, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("cd " + nonGitDir + "\n")),
	})
	for {
		meta := receive(t, ctx, c, "session.metadata")
		if meta["cwd"] == nonGitDir && meta["gitBranch"] == "" {
			break
		}
	}
}
