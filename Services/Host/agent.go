package main

import (
	"context"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type processInfo struct {
	pid  int
	ppid int
	stat string
	args string
}

type processTable struct {
	byPID    map[int]processInfo
	children map[int][]int
}

func snapshotProcesses() *processTable {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "ps", "-eo", "pid=,ppid=,stat=,args=").Output()
	if err != nil {
		return nil
	}
	return parseProcessTable(string(out))
}

func parseProcessTable(raw string) *processTable {
	table := &processTable{
		byPID:    map[int]processInfo{},
		children: map[int][]int{},
	}
	for _, line := range strings.Split(raw, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			continue
		}
		pidStr, rest, ok := cutWhitespaceField(trimmed)
		if !ok {
			continue
		}
		ppidStr, rest, ok := cutWhitespaceField(rest)
		if !ok {
			continue
		}
		stat, args, ok := cutWhitespaceField(rest)
		if !ok {
			continue
		}
		pid, err1 := strconv.Atoi(pidStr)
		ppid, err2 := strconv.Atoi(ppidStr)
		if err1 != nil || err2 != nil || pid <= 0 {
			continue
		}
		info := processInfo{
			pid:  pid,
			ppid: ppid,
			stat: stat,
			args: strings.TrimSpace(args),
		}
		table.byPID[pid] = info
		table.children[ppid] = append(table.children[ppid], pid)
	}
	return table
}

func cutWhitespaceField(s string) (field, rest string, ok bool) {
	s = strings.TrimLeft(s, " \t")
	if s == "" {
		return "", "", false
	}
	i := strings.IndexAny(s, " \t")
	if i < 0 {
		return s, "", true
	}
	return s[:i], strings.TrimLeft(s[i:], " \t"), true
}

// resolvePaneAgent detects an active AI agent CLI running inside a tmux pane's
// process subtree. It walks BFS from panePID so the top-level interactive agent
// launched in the pane takes precedence over nested subcommands, while ignoring
// zombie (Z) and suspended/stopped (T) processes.
func resolvePaneAgent(table *processTable, panePID int, paneCurrentCommand string) string {
	if table != nil && panePID > 0 {
		type queueItem struct {
			pid   int
			depth int
		}
		visited := map[int]bool{panePID: true}
		queue := []queueItem{{pid: panePID, depth: 0}}

		foregroundAgent := ""
		runningAgent := ""

		for len(queue) > 0 {
			item := queue[0]
			queue = queue[1:]
			if item.depth > 32 {
				continue
			}

			if proc, ok := table.byPID[item.pid]; ok {
				if !isInactiveProcessState(proc.stat) {
					if agent := detectAgentFromArgs(proc.args); agent != "" {
						if strings.Contains(proc.stat, "+") {
							if foregroundAgent == "" {
								foregroundAgent = agent
							}
						} else if runningAgent == "" {
							runningAgent = agent
						}
					}
				}
			}

			for _, childPID := range table.children[item.pid] {
				if !visited[childPID] {
					visited[childPID] = true
					queue = append(queue, queueItem{pid: childPID, depth: item.depth + 1})
				}
			}
		}

		if foregroundAgent != "" {
			return foregroundAgent
		}
		if runningAgent != "" {
			return runningAgent
		}
		if _, hasRoot := table.byPID[panePID]; hasRoot {
			return ""
		}
	}

	return detectAgentFromCommandName(paneCurrentCommand)
}

func isInactiveProcessState(stat string) bool {
	// Z = zombie, T = stopped (e.g. suspended via Ctrl-Z).
	return strings.ContainsAny(stat, "ZT")
}

func detectAgentFromArgs(args string) string {
	tokens := strings.Fields(args)
	if len(tokens) == 0 {
		return ""
	}
	return detectAgentFromTokens(tokens, 0)
}

func detectAgentFromTokens(tokens []string, depth int) string {
	if len(tokens) == 0 || depth > 6 {
		return ""
	}

	cmd := tokens[0]
	base := normalizeCommandBase(cmd)
	if base == "" {
		return ""
	}
	if isInteractiveShell(base) {
		if script := shellScriptTarget(tokens[1:]); script != "" {
			return matchAgentTarget(script)
		}
		return ""
	}

	// Direct executable or known versioned/package path.
	if agent := matchAgentExecutable(cmd, base); agent != "" {
		return agent
	}

	// Special subcommand: `gh copilot ...`
	if base == "gh" {
		for _, arg := range tokens[1:] {
			if strings.HasPrefix(arg, "-") {
				continue
			}
			if strings.ToLower(arg) == "copilot" {
				return "copilot"
			}
			return ""
		}
		return ""
	}

	// Command-prefix wrappers (env, caffeinate, nice, nohup, timeout, sudo, etc.).
	if isCommandPrefixWrapper(base) {
		next := skipWrapperArgs(base, tokens[1:])
		return detectAgentFromTokens(next, depth+1)
	}

	// Package runners (npx, pnpx, bunx, uvx).
	if isPackageRunner(base) {
		target := firstPackageRunnerTarget(tokens[1:])
		if target == "" {
			return ""
		}
		return matchAgentTarget(target)
	}

	// Package manager dlx/exec invocations (pnpm dlx, yarn dlx, npm exec, bun x, uv run).
	if base == "pnpm" || base == "yarn" || base == "npm" || base == "uv" {
		next := skipPackageManagerSubcommand(base, tokens[1:])
		if len(next) == 0 {
			return ""
		}
		if agent := matchAgentTarget(next[0]); agent != "" {
			return agent
		}
		return detectAgentFromTokens(next, depth+1)
	}

	// Script runtimes (node, bun, deno, python, python3, tsx, ts-node).
	if isScriptRuntime(base) {
		target := firstRuntimeTarget(base, tokens[1:])
		if target == "" {
			return ""
		}
		return matchAgentTarget(target)
	}

	return ""
}

func detectAgentFromCommandName(command string) string {
	base := normalizeCommandBase(command)
	if base == "" || isInteractiveShell(base) {
		return ""
	}
	return matchAgentCommandBase(base)
}

func normalizeCommandBase(token string) string {
	trimmed := strings.TrimSpace(token)
	if trimmed == "" {
		return ""
	}
	trimmed = strings.TrimLeft(trimmed, "-")
	base := filepath.Base(trimmed)
	base = strings.TrimLeft(base, "-")
	return strings.ToLower(base)
}

func isInteractiveShell(base string) bool {
	switch base {
	case "sh", "bash", "zsh", "fish", "tcsh", "csh", "ksh", "dash", "ash", "nu", "nushell", "pwsh", "elvish", "xonsh":
		return true
	default:
		return false
	}
}

// shellScriptTarget returns the script file path when a shell executes a script
// directly (e.g. `#!/bin/sh` wrapper `/bin/sh /usr/local/bin/agy`), while
// rejecting interactive shells and `-c` inline command strings.
func shellScriptTarget(args []string) string {
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			if i+1 < len(args) {
				return args[i+1]
			}
			return ""
		}
		if strings.HasPrefix(arg, "--") {
			if arg == "--command" || arg == "--interactive" {
				return ""
			}
			continue
		}
		if strings.HasPrefix(arg, "-") && len(arg) > 1 {
			flags := arg[1:]
			if strings.ContainsAny(flags, "ci") {
				return ""
			}
			if arg == "-o" || arg == "+o" {
				i++
			}
			continue
		}
		return arg
	}
	return ""
}

func isCommandPrefixWrapper(base string) bool {
	switch base {
	case "env", "caffeinate", "nice", "nohup", "timeout", "gtimeout", "stdbuf", "gstdbuf", "time", "sudo", "doas":
		return true
	default:
		return false
	}
}

func isPackageRunner(base string) bool {
	switch base {
	case "npx", "pnpx", "bunx", "uvx":
		return true
	default:
		return false
	}
}

func isScriptRuntime(base string) bool {
	switch base {
	case "node", "nodejs", "bun", "deno", "tsx", "ts-node", "python", "python3":
		return true
	}
	if strings.HasPrefix(base, "python3.") {
		return true
	}
	return false
}

func skipWrapperArgs(wrapper string, args []string) []string {
	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "--" {
			return args[i+1:]
		}
		if wrapper == "env" {
			if strings.HasPrefix(arg, "-") {
				if arg == "-u" || arg == "-C" || arg == "-S" {
					i += 2
					continue
				}
				i++
				continue
			}
			if strings.Contains(arg, "=") && !strings.HasPrefix(arg, "/") && !strings.HasPrefix(arg, ".") {
				i++
				continue
			}
			return args[i:]
		}
		if strings.HasPrefix(arg, "-") {
			if wrapperTakesFlagValue(wrapper, arg) {
				i += 2
				continue
			}
			i++
			continue
		}
		if (wrapper == "timeout" || wrapper == "gtimeout") && i == 0 {
			// Skip duration positional argument.
			i++
			continue
		}
		return args[i:]
	}
	return nil
}

func wrapperTakesFlagValue(wrapper, flag string) bool {
	switch wrapper {
	case "nice":
		return flag == "-n"
	case "timeout", "gtimeout":
		return flag == "-k" || flag == "-s" || flag == "--kill-after" || flag == "--signal"
	case "caffeinate":
		return flag == "-t" || flag == "-w"
	case "sudo":
		return flag == "-u" || flag == "-g" || flag == "-C" || flag == "-p"
	case "doas":
		return flag == "-u" || flag == "-C"
	case "stdbuf", "gstdbuf":
		return flag == "-i" || flag == "-o" || flag == "-e"
	default:
		return false
	}
}

func firstPackageRunnerTarget(args []string) string {
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			if i+1 < len(args) {
				return args[i+1]
			}
			return ""
		}
		if strings.HasPrefix(arg, "-") {
			if arg == "-p" || arg == "--package" || arg == "-c" || arg == "--call" || arg == "--from" || arg == "--with" {
				i++
			}
			continue
		}
		return arg
	}
	return ""
}

func skipPackageManagerSubcommand(pm string, args []string) []string {
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if strings.HasPrefix(arg, "-") {
			continue
		}
		switch pm {
		case "pnpm", "yarn":
			if arg == "dlx" || arg == "exec" {
				return args[i+1:]
			}
			return nil
		case "npm":
			if arg == "exec" {
				return args[i+1:]
			}
			return nil
		case "uv":
			if arg == "run" || arg == "tool" {
				rest := args[i+1:]
				if arg == "tool" && len(rest) > 0 && rest[0] == "run" {
					rest = rest[1:]
				}
				return skipUVRunFlags(rest)
			}
			return nil
		}
		return nil
	}
	return nil
}

func skipUVRunFlags(args []string) []string {
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			return args[i+1:]
		}
		if strings.HasPrefix(arg, "-") {
			if arg == "--with" || arg == "--from" || arg == "--python" || arg == "-p" || arg == "--directory" {
				i++
			}
			continue
		}
		return args[i:]
	}
	return nil
}

func firstRuntimeTarget(runtime string, args []string) string {
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if arg == "--" {
			if i+1 < len(args) {
				return args[i+1]
			}
			return ""
		}
		if strings.HasPrefix(arg, "-") {
			switch runtime {
			case "python", "python3":
				if arg == "-m" {
					if i+1 < len(args) {
						return args[i+1]
					}
					return ""
				}
				if arg == "-c" {
					return ""
				}
				if arg == "-W" || arg == "-X" {
					i++
				}
			case "node", "nodejs":
				if arg == "-e" || arg == "--eval" || arg == "-p" || arg == "--print" {
					return ""
				}
				if arg == "-r" || arg == "--require" || arg == "--import" || arg == "--loader" || arg == "--conditions" || arg == "-C" {
					i++
				}
			case "bun":
				if arg == "-e" || arg == "--eval" || arg == "-p" || arg == "--print" {
					return ""
				}
				if arg == "--preload" || arg == "-r" || arg == "--cwd" {
					i++
				}
			case "deno":
				if arg == "eval" {
					return ""
				}
				if arg == "--config" || arg == "-c" || arg == "--import-map" {
					i++
				}
			default:
				if strings.HasPrefix(runtime, "python3.") {
					if arg == "-m" {
						if i+1 < len(args) {
							return args[i+1]
						}
						return ""
					}
					if arg == "-c" {
						return ""
					}
					if arg == "-W" || arg == "-X" {
						i++
					}
				}
			}
			continue
		}
		if runtime == "bun" && (arg == "run" || arg == "x") {
			continue
		}
		if runtime == "deno" && arg == "run" {
			continue
		}
		return arg
	}
	return ""
}

func matchAgentExecutable(fullToken, base string) string {
	if agent := matchAgentCommandBase(base); agent != "" {
		return agent
	}
	return matchAgentPath(fullToken)
}

func matchAgentTarget(target string) string {
	cleaned := stripPackageVersion(target)
	if agent := matchAgentPath(cleaned); agent != "" {
		return agent
	}
	base := normalizeCommandBase(cleaned)
	return matchAgentCommandBase(base)
}

func stripPackageVersion(target string) string {
	// Handle npm/uvx specs like `@openai/codex@latest`, `@google/gemini-cli@0.46.0`, `aider-chat==0.80`.
	if idx := strings.IndexAny(target, "=!<>~"); idx > 0 {
		target = target[:idx]
	}
	if strings.HasPrefix(target, "@") {
		if slash := strings.Index(target, "/"); slash > 0 {
			if at := strings.LastIndex(target[slash+1:], "@"); at > 0 {
				return target[:slash+1+at]
			}
		}
		return target
	}
	if at := strings.Index(target, "@"); at > 0 && !strings.Contains(target, "/") {
		return target[:at]
	}
	return target
}

func matchAgentCommandBase(base string) string {
	switch base {
	case "agy", "antigravity", "antigravity-cli":
		return "agy"
	case "codex", "codex.js", "codex-cli":
		return "codex"
	case "claude", "claude.js", "claude-code":
		return "claude"
	case "gemini", "gemini.js", "gemini-cli":
		return "gemini"
	case "opencode", "opencode.js", "opencode-ai":
		return "opencode"
	case "aider", "aider-chat":
		return "aider"
	case "cursor-agent":
		return "cursor"
	case "copilot", "github-copilot-cli":
		return "copilot"
	case "amp", "amp.js":
		return "amp"
	case "goose", "goose-cli":
		return "goose"
	case "kiro", "kiro-cli":
		return "kiro"
	case "qwen", "qwen-code":
		return "qwen"
	case "droid":
		return "droid"
	case "grok", "grok-cli", "gork":
		return "grok"
	default:
		return ""
	}
}

func matchAgentPath(raw string) string {
	lower := strings.ToLower(strings.ReplaceAll(raw, "\\", "/"))
	switch {
	case strings.Contains(lower, "/antigravity-cli/") || strings.Contains(lower, "@google/antigravity"):
		return "agy"
	case strings.Contains(lower, "@openai/codex"):
		return "codex"
	case strings.Contains(lower, "/claude/versions/") || strings.Contains(lower, "@anthropic-ai/claude-code"):
		return "claude"
	case strings.Contains(lower, "@google/gemini-cli") || strings.Contains(lower, "/cellar/gemini-cli/"):
		return "gemini"
	case strings.Contains(lower, "/node_modules/opencode-ai/") || strings.Contains(lower, "/node_modules/opencode/") || strings.Contains(lower, "@opencode-ai/"):
		return "opencode"
	case strings.Contains(lower, "/site-packages/aider/") || strings.Contains(lower, "/aider-chat/"):
		return "aider"
	case strings.Contains(lower, "/cursor-agent/"):
		return "cursor"
	case strings.Contains(lower, "@github/copilot") || strings.Contains(lower, "github-copilot-cli"):
		return "copilot"
	case strings.Contains(lower, "@sourcegraph/amp"):
		return "amp"
	case strings.Contains(lower, "@qwen-code/qwen-code"):
		return "qwen"
	case strings.Contains(lower, "@factory-ai/droid"):
		return "droid"
	case strings.Contains(lower, "/.grok/bin/") || strings.Contains(lower, "/.grok/downloads/grok") || strings.Contains(lower, "@xai/grok") || strings.Contains(lower, "@vibe-kit/grok-cli"):
		return "grok"
	default:
		return ""
	}
}
