package main

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"testing"
)

func TestDetectAgentFromArgs(t *testing.T) {
	cases := []struct {
		name string
		args string
		want string
	}{
		{name: "agy direct", args: "agy --dangerously-skip-permissions", want: "agy"},
		{name: "agy absolute path", args: "/Users/alice/.local/bin/agy", want: "agy"},
		{name: "agy shell script wrapper", args: "/bin/sh /usr/local/bin/agy --yolo", want: "agy"},
		{name: "codex direct", args: "codex --dangerously-bypass-approvals-and-sandbox", want: "codex"},
		{name: "codex absolute path", args: "/opt/homebrew/bin/codex --no-daemon", want: "codex"},
		{name: "claude direct", args: "claude --resume", want: "claude"},
		{name: "claude versioned symlink target", args: "/Users/alice/.local/share/claude/versions/2.1.319 --verbose", want: "claude"},
		{name: "gemini via node script", args: "/opt/homebrew/opt/node/bin/node /opt/homebrew/bin/gemini", want: "gemini"},
		{name: "gemini via node_modules", args: "node --no-warnings /usr/local/lib/node_modules/@google/gemini-cli/dist/index.js", want: "gemini"},
		{name: "codex via npx", args: "npx -y @openai/codex@latest", want: "codex"},
		{name: "claude via npx", args: "npx @anthropic-ai/claude-code", want: "claude"},
		{name: "opencode direct", args: "opencode .", want: "opencode"},
		{name: "aider via python3", args: "python3 /opt/homebrew/bin/aider --model sonnet", want: "aider"},
		{name: "aider via python -m", args: "python3.12 -m aider", want: "aider"},
		{name: "aider via uvx", args: "uvx aider-chat==0.82.0", want: "aider"},
		{name: "cursor-agent direct", args: "/Users/alice/.local/bin/cursor-agent", want: "cursor"},
		{name: "gh copilot", args: "gh copilot suggest -t shell", want: "copilot"},
		{name: "env wrapper launching agy", args: "env FOO=1 BAR=2 agy --yolo", want: "agy"},
		{name: "caffeinate wrapper launching codex", args: "caffeinate -i codex", want: "codex"},
		{name: "amp via pnpm dlx", args: "pnpm dlx @sourcegraph/amp", want: "amp"},
		{name: "goose direct", args: "goose session", want: "goose"},
		{name: "kiro cli", args: "kiro-cli chat", want: "kiro"},
		{name: "qwen cli", args: "qwen", want: "qwen"},
		{name: "droid cli", args: "droid", want: "droid"},
		{name: "grok direct", args: "grok", want: "grok"},
		{name: "grok cli alias", args: "grok-cli --resume 01a27250-d0f4-72c2-9fc1-354f32b6515a", want: "grok"},
		{name: "grok gork alias", args: "gork", want: "grok"},
		{name: "grok absolute bin path", args: "/Users/alice/.grok/bin/grok --model grok-4.7", want: "grok"},
		{name: "grok download binary", args: "/Users/alice/.grok/downloads/grok-1.0.112-macos-aarch64", want: "grok"},
		{name: "grok via npx", args: "npx @xai/grok", want: "grok"},

		// Negative cases: never false-match shells, editors, search tools, or unrelated scripts.
		{name: "login zsh", args: "-zsh", want: ""},
		{name: "zsh -lic wrapper referencing codex", args: `/bin/zsh -lic "$@"; exec "$0" -li /bin/zsh codex --no-daemon`, want: ""},
		{name: "sh -c echo agy", args: "/bin/sh -c echo agy", want: ""},
		{name: "sh running unrelated script with agy arg", args: "/bin/sh /tmp/build.sh agy", want: ""},
		{name: "vim editing codex file", args: "vim codex.md", want: ""},
		{name: "vim editing grok file", args: "vim grok.md", want: ""},
		{name: "rg searching claude", args: "rg claude Packages/", want: ""},
		{name: "rg searching grok", args: "rg grok Packages/", want: ""},
		{name: "git commit mentioning agy", args: "git commit -m agy", want: ""},
		{name: "codex helper daemon", args: "/opt/homebrew/Caskroom/codex/0.172.0/bin/codex-code-mode-host --listen grpc+stdio://", want: ""},
		{name: "node running unrelated script mentioning codex", args: "node /Users/alice/server.js --target codex", want: ""},
		{name: "python running script inside repo named aider", args: "python3 /Users/alice/codes/aider/train.py", want: ""},
		{name: "gh pr status", args: "gh pr status", want: ""},
		{name: "ssh remote host running claude", args: "ssh user@remote-mac claude --resume", want: ""},
		{name: "env wrapper ssh remote host running agy", args: "env TERM=xterm ssh -t remote-mac agy", want: ""},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := detectAgentFromArgs(tc.args); got != tc.want {
				t.Fatalf("detectAgentFromArgs(%q) = %q, want %q", tc.args, got, tc.want)
			}
		})
	}
}

func TestResolvePaneAgentProcessTree(t *testing.T) {
	raw := `
  100    1 Ss   -zsh
  101  100 S+   agy --dangerously-skip-permissions
  200    1 Ss   -zsh
  201  200 S    codex --no-daemon
  202  201 S+   /bin/zsh -c git status
  300    1 Ss   -zsh
  301  300 T    claude
  400    1 Ss   -zsh
  401  400 S    codex
  402  400 S+   agy
  500    1 Ss   -zsh
  501  500 S+   vim codex.md
`
	table := parseProcessTable(raw)

	if got := resolvePaneAgent(table, 100, "agy"); got != "agy" {
		t.Fatalf("pane 100 = %q, want agy", got)
	}
	// Agent running a foreground shell tool subcommand still resolves to codex.
	if got := resolvePaneAgent(table, 200, "zsh"); got != "codex" {
		t.Fatalf("pane 200 = %q, want codex", got)
	}
	// Suspended (Ctrl-Z, stat=T) agent must not be treated as active.
	if got := resolvePaneAgent(table, 300, "zsh"); got != "" {
		t.Fatalf("pane 300 (stopped) = %q, want empty", got)
	}
	// Foreground agent takes precedence over background agent.
	if got := resolvePaneAgent(table, 400, "agy"); got != "agy" {
		t.Fatalf("pane 400 (fg vs bg) = %q, want agy", got)
	}
	// Non-agent foreground process returns empty.
	if got := resolvePaneAgent(table, 500, "vim"); got != "" {
		t.Fatalf("pane 500 (vim) = %q, want empty", got)
	}
	// Fallback to paneCurrentCommand when process table unavailable.
	if got := resolvePaneAgent(nil, 999, "codex"); got != "codex" {
		t.Fatalf("nil table fallback = %q, want codex", got)
	}
}

func TestSessionMetadataLiveAgentDetection(t *testing.T) {
	_, srv, token := fixture(t)

	binDir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	fakeAgy := filepath.Join(binDir, "agy")
	script := "#!/bin/sh\nread dummy\n"
	if err := os.WriteFile(fakeAgy, []byte(script), 0755); err != nil {
		t.Fatal(err)
	}

	status, out := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       binDir,
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-i"},
	})
	if status != 201 {
		t.Fatalf("create failed: %d %v", status, out)
	}
	session := out["session"].(map[string]any)
	id := session["id"].(string)
	if agent, ok := session["agent"]; ok && agent != "" {
		t.Fatalf("expected empty initial agent, got %v", agent)
	}

	c, ctx := dialTerminal(t, srv, token, id)
	ready := receive(t, ctx, c, "ready")
	if ready["agent"] != "" {
		t.Fatalf("ready agent = %v, want empty", ready["agent"])
	}

	send(t, ctx, c, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, ctx, c, "writer")["writer"].(map[string]any)["leaseEpoch"]

	// 1. Launch fake agy -> agent updates live to "agy"
	send(t, ctx, c, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte(fakeAgy + "\r")),
	})
	for {
		meta := receive(t, ctx, c, "session.metadata")
		if meta["agent"] == "agy" {
			break
		}
	}

	// 2. GET /v1/sessions also includes agent = "agy"
	status, listed := request(t, srv, token, "GET", "/v1/sessions", nil)
	if status != 200 {
		t.Fatalf("list sessions failed: %d", status)
	}
	found := false
	for _, raw := range listed["sessions"].([]any) {
		item := raw.(map[string]any)
		if item["id"] == id {
			found = true
			if item["agent"] != "agy" {
				t.Fatalf("listed session agent = %v, want agy", item["agent"])
			}
		}
	}
	if !found {
		t.Fatalf("session %s missing from list", id)
	}

	// 3. Exit fake agy -> agent clears back to ""
	send(t, ctx, c, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("\r")),
	})
	for {
		meta := receive(t, ctx, c, "session.metadata")
		if meta["agent"] == "" {
			break
		}
	}
}
