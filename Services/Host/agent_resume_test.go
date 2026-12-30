package main

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestResumeAllowlistAndColdPersistence(t *testing.T) {
	for _, a := range []string{"claude", "codex", "agy"} {
		s := &Session{ID: "one", State: "running", Agent: a, ResumeAgent: a, AgentSessionKey: "real-key-123", PermissionProfile: permissionProfileReadOnly}
		db := database{Sessions: map[string]*Session{s.ID: s}}
		markSessionsDormantInDatabase(&db)
		b, err := json.Marshal(db)
		if err != nil {
			t.Fatal(err)
		}
		var restored database
		if err = json.Unmarshal(b, &restored); err != nil {
			t.Fatal(err)
		}
		r := restored.Sessions[s.ID]
		cmd := r.resumeCommand()
		if r.State != "dormant" || !strings.Contains(cmd, "'real-key-123'") || strings.Contains(cmd, "bypass") || !(strings.Contains(cmd, "plan") || strings.Contains(cmd, "read-only")) {
			t.Fatal(a, cmd)
		}
		for _, invalid := range []string{"--dangerous", "injected;ls", "line\nbreak", "../anything", ""} {
			r.AgentSessionKey = invalid
			if r.resumeCommand() != "" {
				t.Fatal("unsafe key", invalid)
			}
		}
	}
	if (&Session{ResumeAgent: "sh", AgentSessionKey: "123456789"}).resumeCommand() != "" {
		t.Fatal("unexpected shell replay")
	}
}

func TestResumeDismissChecksWriterAndNonce(t *testing.T) {
	h, srv, token := fixtureWithMonitor(t, false)
	id := newSession(t, srv, token)
	h.rememberResume(id, "codex", "0123456789")
	h.mu.Lock()
	h.db.Sessions[id].resumeNonce = "valid"
	h.mu.Unlock()
	conn, ctx := dialTerminalStream(t, srv, token, id, "device=macos")
	ready := receive(t, ctx, conn, "ready")
	if ready["resumeNonce"] != "valid" || ready["resumeAgent"] != "codex" {
		t.Fatal(ready)
	}
	send(t, ctx, conn, map[string]any{"type": "agent.resume", "nonce": "valid"})
	if receive(t, ctx, conn, "error")["code"] != "WRITER_CONFLICT" {
		t.Fatal("missing conflict")
	}
	send(t, ctx, conn, map[string]any{"type": "writer.acquire", "takeover": true})
	lease := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]
	for _, key := range []string{"stale", "valid"} {
		send(t, ctx, conn, map[string]any{"type": "agent.dismiss", "nonce": key, "leaseEpoch": lease})
		receive(t, ctx, conn, "agent.cleared")
		h.mu.Lock()
		pending := h.db.Sessions[id].AgentSessionKey != ""
		h.mu.Unlock()
		if pending != (key == "stale") {
			t.Fatal("unexpected disposition", key)
		}
	}
}

func TestResumeAgyPromptAndID(t *testing.T) {
	h, _, _ := fixtureWithMonitor(t, false)
	command := h.buildPresetLaunchCommandWithOptions(PresetLaunchOptions{Preset: "agy", PermissionProfile: permissionProfileReadOnly, BootstrapPrompt: "abc"})
	if !strings.Contains(strings.Join(command, " "), "agy --mode plan -i 'abc'") {
		t.Fatal(command)
	}
	if extractAgentSessionIDFromArgs("agy", "agy --conversation abcd1234") != "abcd1234" {
		t.Fatal("missing conversation")
	}
}

func TestResumeRejectsTransientCodexIdentity(t *testing.T) {
	home := t.TempDir()
	h := &Host{homeDirOverride: home}
	root := filepath.Join(home, ".codex", "sessions", "2026", "12", "23")
	if err := os.MkdirAll(root, 0700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(root, "rollout-demo-original123.jsonl")
	if err := os.WriteFile(path, []byte(`{"type":"session_meta","payload":{"id":"original123","cwd":"/tmp"}}`), 0600); err != nil {
		t.Fatal(err)
	}
	if !h.verifiedCodexThread("s", "original123", "/tmp") || h.verifiedCodexThread("s", "transient123", "/tmp") || h.verifiedCodexThread("s", "original123", "/") {
		t.Fatal("incorrect session binding")
	}
}
