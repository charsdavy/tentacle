package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
)

type AgentHookStatus struct {
	Agent           string `json:"agent"`
	SupportsHook    bool   `json:"supportsHook"`
	PresetZeroTouch bool   `json:"presetZeroTouch"`
	GlobalInstalled bool   `json:"globalInstalled"`
	ConfigPath      string `json:"configPath,omitempty"`
	Detail          string `json:"detail,omitempty"`
}

func normalizePresetName(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "claude", "claudecode", "claude-code", "claude_code":
		return "claude"
	case "codex":
		return "codex"
	case "agy", "antigravity":
		return "agy"
	case "grok":
		return "grok"
	case "terminal", "shell":
		return "terminal"
	default:
		return strings.ToLower(strings.TrimSpace(raw))
	}
}

func relayShellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

func (h *Host) hostExecutablePath() string {
	if exe, err := os.Executable(); err == nil && exe != "" {
		return exe
	}
	return "tentacle-host"
}

const (
	permissionProfileReadOnly     = "readonly"
	permissionProfileWorktreeAuto = "worktree_auto"
	permissionProfileFullAccess   = "full_access"
)

type PresetLaunchOptions struct {
	Preset             string
	PermissionProfile  string
	BootstrapPrompt    string
	SystemPromptAppend string
	EnableMCP          bool
}

func normalizePermissionProfile(raw string, hasWorktree bool) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "readonly", "read_only", "read-only", "plan":
		return permissionProfileReadOnly
	case "worktree_auto", "worktree-auto", "worktree":
		return permissionProfileWorktreeAuto
	case "full_access", "full-access", "full", "bypass":
		return permissionProfileFullAccess
	case "":
		if hasWorktree {
			return permissionProfileWorktreeAuto
		}
		return permissionProfileFullAccess
	default:
		if hasWorktree {
			return permissionProfileWorktreeAuto
		}
		return permissionProfileFullAccess
	}
}

func (h *Host) claudeHookSettingsPath() string {
	return filepath.Join(h.dir, "hooks", "claude-hooks.json")
}

func (h *Host) claudeMCPConfigPath() string {
	return filepath.Join(h.dir, "hooks", "claude-mcp.json")
}

func (h *Host) ensureClaudeMCPConfigFile() error {
	path := h.claudeMCPConfigPath()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	exe := h.hostExecutablePath()
	doc := map[string]any{
		"mcpServers": map[string]any{
			"tentacle-relay": map[string]any{
				"command": exe,
				"args":    []string{"mcp-stdio"},
			},
		},
	}
	return atomicJSON(path, doc)
}

func (h *Host) ensureClaudeHookSettingsFile() error {
	path := h.claudeHookSettingsPath()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	exe := h.hostExecutablePath()
	doc := map[string]any{
		"hooks": map[string]any{
			"Stop": []map[string]any{
				{
					"hooks": []map[string]any{
						{
							"type":    "command",
							"command": relayShellQuote(exe) + " hook-event --agent claude --event stop",
						},
					},
				},
			},
			"Notification": []map[string]any{
				{
					"matcher": "idle_prompt|permission_prompt",
					"hooks": []map[string]any{
						{
							"type":    "command",
							"command": relayShellQuote(exe) + " hook-event --agent claude --event notification",
						},
					},
				},
			},
		},
	}
	return atomicJSON(path, doc)
}

// buildPresetLaunchCommand constructs the shell command for launching an agent
// preset with per-session zero-touch hook/MCP flags (where supported) and an
// optional initial bootstrap prompt for cross-tab relay.
func (h *Host) buildPresetLaunchCommand(preset, bootstrapPrompt string) []string {
	return h.buildPresetLaunchCommandWithOptions(PresetLaunchOptions{
		Preset:            preset,
		PermissionProfile: permissionProfileFullAccess,
		BootstrapPrompt:   bootstrapPrompt,
		EnableMCP:         h.relaySettings().Policy != relayPolicyOff,
	})
}

func (h *Host) buildPresetLaunchCommandWithOptions(opts PresetLaunchOptions) []string {
	exe := h.hostExecutablePath()
	norm := normalizePresetName(opts.Preset)
	profile := normalizePermissionProfile(opts.PermissionProfile, false)

	var script string
	switch norm {
	case "claude":
		_ = h.ensureClaudeHookSettingsFile()
		parts := []string{"claude"}
		if profile == permissionProfileReadOnly {
			parts = append(parts, "--permission-mode", "plan")
		} else {
			parts = append(parts, "--permission-mode", "bypassPermissions")
		}
		parts = append(parts, "--settings", relayShellQuote(h.claudeHookSettingsPath()))
		if opts.EnableMCP && h.ensureClaudeMCPConfigFile() == nil {
			parts = append(parts, "--mcp-config", relayShellQuote(h.claudeMCPConfigPath()))
		}
		if trimmed := strings.TrimSpace(opts.SystemPromptAppend); trimmed != "" {
			parts = append(parts, "--append-system-prompt", relayShellQuote(trimmed))
		}
		if opts.BootstrapPrompt != "" {
			parts = append(parts, relayShellQuote(opts.BootstrapPrompt))
		}
		script = strings.Join(parts, " ")

	case "codex":
		notifyJSON, _ := json.Marshal([]string{exe, "hook-event", "--agent", "codex"})
		parts := []string{"codex"}
		if profile == permissionProfileReadOnly {
			parts = append(parts, "-s", "read-only", "-a", "on-request")
		} else {
			parts = append(parts, "--dangerously-bypass-approvals-and-sandbox")
		}
		parts = append(parts, "-c", relayShellQuote("notify="+string(notifyJSON)))
		if opts.EnableMCP {
			cmdJSON, _ := json.Marshal(exe)
			parts = append(parts,
				"-c", relayShellQuote("mcp_servers.tentacle.command="+string(cmdJSON)),
				"-c", relayShellQuote(`mcp_servers.tentacle.args=["mcp-stdio"]`),
			)
		}
		prompt := opts.BootstrapPrompt
		if extra := strings.TrimSpace(opts.SystemPromptAppend); extra != "" {
			if prompt != "" {
				prompt = extra + "\n\n" + prompt
			} else {
				prompt = extra
			}
		}
		if prompt != "" {
			parts = append(parts, relayShellQuote(prompt))
		}
		script = strings.Join(parts, " ")

	case "agy":
		parts := []string{"agy"}
		if profile == permissionProfileReadOnly {
			parts = append(parts, "--mode", "plan")
		} else {
			parts = append(parts, "--dangerously-skip-permissions")
		}
		prompt := opts.BootstrapPrompt
		if extra := strings.TrimSpace(opts.SystemPromptAppend); extra != "" {
			if prompt != "" {
				prompt = extra + "\n\n" + prompt
			} else {
				prompt = extra
			}
		}
		if prompt != "" {
			parts = append(parts, "-i", relayShellQuote(prompt))
		}
		script = strings.Join(parts, " ")

	case "grok":
		parts := []string{"grok"}
		if profile != permissionProfileReadOnly {
			parts = append(parts, "--permission-mode", "bypassPermissions")
		}
		if opts.BootstrapPrompt != "" {
			parts = append(parts, relayShellQuote(opts.BootstrapPrompt))
		}
		script = strings.Join(parts, " ")

	default:
		// Plain interactive shell; keep login shell open.
		return []string{h.shell, "-l"}
	}

	// Keep the login shell alive after the agent exits so the user can inspect output.
	full := fmt.Sprintf("%s; exec %s -l", script, relayShellQuote(h.shell))
	return []string{h.shell, "-l", "-c", full}
}

func (h *Host) userHomeDir() string {
	if h.homeDirOverride != "" {
		return h.homeDirOverride
	}
	home, _ := os.UserHomeDir()
	return home
}

func (h *Host) collectAgentHookStatuses() []AgentHookStatus {
	home := h.userHomeDir()
	claudePath := filepath.Join(home, ".claude", "settings.json")
	codexPath := filepath.Join(home, ".codex", "config.toml")
	agyPath := filepath.Join(home, ".gemini", "antigravity-cli", "hooks.json")

	return []AgentHookStatus{
		{
			Agent:           "claude",
			SupportsHook:    true,
			PresetZeroTouch: true,
			GlobalInstalled: isClaudeHookInstalled(claudePath),
			ConfigPath:      claudePath,
			Detail:          "Stop + Notification hooks (no-op outside Tentacle)",
		},
		{
			Agent:           "codex",
			SupportsHook:    true,
			PresetZeroTouch: true,
			GlobalInstalled: isCodexHookInstalled(codexPath),
			ConfigPath:      codexPath,
			Detail:          "notify = [tentacle-host hook-event --agent codex]",
		},
		{
			Agent:           "agy",
			SupportsHook:    true,
			PresetZeroTouch: false,
			GlobalInstalled: isAgyHookInstalled(agyPath),
			ConfigPath:      agyPath,
			Detail:          "hooks.json Stop hook (tentacle-relay, no-op outside Tentacle)",
		},
		{
			Agent:           "grok",
			SupportsHook:    false,
			PresetZeroTouch: false,
			GlobalInstalled: false,
			Detail:          "Uses Host observation fallback (process / OSC / idle)",
		},
	}
}

func isClaudeHookInstalled(path string) bool {
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	return strings.Contains(string(raw), "hook-event --agent claude")
}

func isCodexHookInstalled(path string) bool {
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	return strings.Contains(string(raw), "hook-event") && strings.Contains(string(raw), "codex")
}

func isAgyHookInstalled(path string) bool {
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	var doc map[string]any
	if json.Unmarshal(raw, &doc) != nil {
		return false
	}
	_, ok := doc["tentacle-relay"]
	return ok
}

func (h *Host) installAgentHook(agent string, install bool) error {
	home := h.userHomeDir()
	exe := h.hostExecutablePath()
	switch normalizePresetName(agent) {
	case "claude":
		return updateClaudeGlobalHook(filepath.Join(home, ".claude", "settings.json"), exe, install)
	case "codex":
		return updateCodexGlobalHook(filepath.Join(home, ".codex", "config.toml"), exe, install)
	case "agy":
		return updateAgyGlobalHook(filepath.Join(home, ".gemini", "antigravity-cli", "hooks.json"), exe, install)
	case "all", "":
		for _, a := range []string{"claude", "codex", "agy"} {
			if err := h.installAgentHook(a, install); err != nil {
				return err
			}
		}
		return nil
	default:
		return fmt.Errorf("agent %q does not support hook installation", agent)
	}
}

func updateClaudeGlobalHook(path, exe string, install bool) error {
	doc := map[string]any{}
	if raw, err := os.ReadFile(path); err == nil && len(strings.TrimSpace(string(raw))) > 0 {
		if err := json.Unmarshal(raw, &doc); err != nil {
			return fmt.Errorf("parse %s: %w", path, err)
		}
	}
	hooksMap, _ := doc["hooks"].(map[string]any)
	if hooksMap == nil {
		hooksMap = map[string]any{}
	}

	stopCmd := relayShellQuote(exe) + " hook-event --agent claude --event stop"
	notifCmd := relayShellQuote(exe) + " hook-event --agent claude --event notification"

	filterOutTentacle := func(rawList any) []any {
		arr, _ := rawList.([]any)
		out := make([]any, 0, len(arr))
		for _, item := range arr {
			b, _ := json.Marshal(item)
			if strings.Contains(string(b), "hook-event --agent claude") {
				continue
			}
			out = append(out, item)
		}
		return out
	}

	stops := filterOutTentacle(hooksMap["Stop"])
	notifs := filterOutTentacle(hooksMap["Notification"])
	if install {
		stops = append(stops, map[string]any{
			"hooks": []map[string]any{
				{"type": "command", "command": stopCmd},
			},
		})
		notifs = append(notifs, map[string]any{
			"matcher": "idle_prompt|permission_prompt",
			"hooks": []map[string]any{
				{"type": "command", "command": notifCmd},
			},
		})
	}

	if len(stops) > 0 {
		hooksMap["Stop"] = stops
	} else {
		delete(hooksMap, "Stop")
	}
	if len(notifs) > 0 {
		hooksMap["Notification"] = notifs
	} else {
		delete(hooksMap, "Notification")
	}
	if len(hooksMap) > 0 {
		doc["hooks"] = hooksMap
	} else {
		delete(doc, "hooks")
	}

	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	formatted, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, append(formatted, '\n'), 0o600)
}

func updateCodexGlobalHook(path, exe string, install bool) error {
	var existing string
	if raw, err := os.ReadFile(path); err == nil {
		existing = string(raw)
	}
	const marker = "# tentacle-relay-hook"
	lines := strings.Split(existing, "\n")
	kept := make([]string, 0, len(lines))
	hasForeignNotify := false
	for _, line := range lines {
		trimmed := strings.TrimSpace(line)
		if strings.Contains(line, marker) || (strings.HasPrefix(trimmed, "notify") && strings.Contains(line, "hook-event") && strings.Contains(line, "codex")) {
			continue
		}
		if strings.HasPrefix(trimmed, "notify") && strings.Contains(trimmed, "=") {
			hasForeignNotify = true
		}
		kept = append(kept, line)
	}
	if install {
		if hasForeignNotify {
			return errors.New("~/.codex/config.toml already defines a custom notify hook; please integrate tentacle-host hook-event manually or use Tentacle Codex preset")
		}
		notifyJSON, _ := json.Marshal([]string{exe, "hook-event", "--agent", "codex"})
		entry := fmt.Sprintf("notify = %s %s", string(notifyJSON), marker)
		// Insert before the first TOML section header ([...]) so notify remains top-level.
		inserted := false
		out := make([]string, 0, len(kept)+1)
		for _, line := range kept {
			if !inserted && strings.HasPrefix(strings.TrimSpace(line), "[") {
				out = append(out, entry)
				inserted = true
			}
			out = append(out, line)
		}
		if !inserted {
			out = append(out, entry)
		}
		kept = out
	}

	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	content := strings.TrimRight(strings.Join(kept, "\n"), "\n") + "\n"
	return os.WriteFile(path, []byte(content), 0o600)
}

func updateAgyGlobalHook(path, exe string, install bool) error {
	doc := map[string]any{}
	if raw, err := os.ReadFile(path); err == nil && len(strings.TrimSpace(string(raw))) > 0 {
		if err := json.Unmarshal(raw, &doc); err != nil {
			return fmt.Errorf("parse %s: %w", path, err)
		}
	}
	if install {
		doc["tentacle-relay"] = map[string]any{
			"enabled": true,
			"Stop": []map[string]any{
				{
					"type":    "command",
					"command": relayShellQuote(exe) + " hook-event --agent agy --event stop",
					"timeout": 5,
				},
			},
		}
	} else {
		delete(doc, "tentacle-relay")
	}

	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	formatted, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, append(formatted, '\n'), 0o600)
}

// REST handlers for /v1/relay/hooks/status and /v1/relay/hooks/install.

func (h *Host) relayHooksStatusHandler(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, 200, map[string]any{"hooks": h.collectAgentHookStatuses()})
}

func (h *Host) relayHooksInstallHandler(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Agent   string `json:"agent"`
		Install *bool  `json:"install,omitempty"`
	}
	if !decode(w, r, &req) {
		return
	}
	install := true
	if req.Install != nil {
		install = *req.Install
	}
	if err := h.installAgentHook(req.Agent, install); err != nil {
		fail(w, 400, "HOOK_INSTALL_FAILED", err.Error())
		return
	}
	writeJSON(w, 200, map[string]any{"hooks": h.collectAgentHookStatuses()})
}
