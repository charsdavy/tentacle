package main

import (
	"path/filepath"
	"strings"
)

// Codex can report a transient thread from a child process (e.g. title
// generation). Never replace a recoverable conversation with such an ID.
func (h *Host) verifiedCodexThread(id, key, cwd string) bool {
	if !isValidAgentSessionID(key) || cwd == "" {
		return false
	}
	matches := func(path string) bool {
		if path == "" {
			return false
		}
		meta, ok := readCodexSessionMeta(path)
		return ok && meta.SessionID == key && canonicalDirPath(meta.Cwd) == canonicalDirPath(cwd)
	}
	if matches(h.boundTranscriptForSession(id)) {
		return true
	}
	root := filepath.Join(h.userHomeDir(), ".codex", "sessions")
	paths, _ := filepath.Glob(filepath.Join(root, "????", "??", "??", "rollout-*-"+key+".jsonl"))
	for _, path := range paths {
		if matches(path) {
			return true
		}
	}
	return false
}

func (h *Host) rememberHookResume(id, agent, key string) {
	if agent == "codex" {
		h.mu.Lock()
		s := h.db.Sessions[id]
		if s == nil {
			h.mu.Unlock()
			return
		}
		cwd := s.Cwd
		h.mu.Unlock()
		if !h.verifiedCodexThread(id, key, cwd) {
			return
		}
	}
	h.rememberResume(id, agent, key)
}

// Only exact hook identities and files held open by the foreground agent
// qualify. The catalog's fuzzy text/directory matches are for browsing only.
func transcriptKey(agent, path string) string {
	if path == "" {
		return ""
	}
	switch agent {
	case "codex":
		if meta, ok := readCodexSessionMeta(path); ok {
			return meta.SessionID
		}
	case "claude":
		name := filepath.Base(path)
		if strings.HasSuffix(name, ".jsonl") && !strings.HasPrefix(name, "agent-") {
			return strings.TrimSuffix(name, ".jsonl")
		}
	case "agy":
		const suffix = "/.system_generated/logs/transcript.jsonl"
		if strings.HasSuffix(path, suffix) {
			return filepath.Base(strings.TrimSuffix(path, suffix))
		}
	}
	return ""
}

func (h *Host) rememberResume(id, agent, key string) {
	if !isValidAgentSessionID(key) || resumeCommandFor(agent, key) == "" {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	s := h.db.Sessions[id]
	if s == nil || s.State != "running" || s.resumeNonce != "" ||
		(s.Agent != "" && normalizePresetName(s.Agent) != agent) ||
		(s.ResumeAgent == agent && s.AgentSessionKey == key) {
		return
	}
	s.ResumeAgent, s.AgentSessionKey = agent, key
	_ = h.saveLocked()
}

// Rebuild from an allowlist. Never replay startup prompts, arbitrary shell
// commands or flags that bypass approvals.
func (s *Session) resumeCommand() string {
	if !isValidAgentSessionID(s.AgentSessionKey) {
		return ""
	}
	if s.PermissionProfile == permissionProfileReadOnly {
		key := shellQuote(s.AgentSessionKey)
		switch s.ResumeAgent {
		case "claude":
			return "claude --permission-mode plan --resume " + key
		case "codex":
			return "codex -s read-only -a on-request resume " + key
		case "agy":
			return "agy --mode plan --conversation " + key
		}
	}
	return resumeCommandFor(s.ResumeAgent, s.AgentSessionKey)
}

func (s *Session) forgetResume() {
	s.ResumeAgent, s.AgentSessionKey, s.resumeNonce = "", "", ""
}

// Called with h.mu held. All viewers share a single decision for the new PTY.
func (h *Host) clearResumeLocked(s *Session) {
	if s.resumeNonce == "" {
		return
	}
	s.forgetResume()
	_ = h.saveLocked()
	h.broadcastLocked(s.ID, map[string]any{"type": "agent.cleared"})
}
