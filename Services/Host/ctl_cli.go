package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

type relayIPCClient struct {
	socketPath string
	token      string
	httpClient *http.Client
}

func newRelayIPCClientFromEnv() (*relayIPCClient, error) {
	sock := strings.TrimSpace(os.Getenv("TENTACLE_IPC_SOCKET"))
	token := strings.TrimSpace(os.Getenv("TENTACLE_IPC_TOKEN"))
	if sock == "" || token == "" {
		return nil, errors.New("not inside an active Tentacle relay session (missing TENTACLE_IPC_SOCKET / TENTACLE_IPC_TOKEN)")
	}
	return newRelayIPCClient(sock, token), nil
}

func newRelayIPCClient(sockPath, token string) *relayIPCClient {
	transport := &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "unix", sockPath)
		},
	}
	return &relayIPCClient{
		socketPath: sockPath,
		token:      token,
		httpClient: &http.Client{Transport: transport},
	}
}

func (c *relayIPCClient) doJSON(ctx context.Context, method, path string, body any, out any) error {
	var bodyReader io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		bodyReader = bytes.NewReader(b)
	}
	req, err := http.NewRequestWithContext(ctx, method, "http://tentacle.local"+path, bodyReader)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	if err != nil {
		return err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		var errResp struct {
			Error apiError `json:"error"`
		}
		if json.Unmarshal(raw, &errResp) == nil && errResp.Error.Message != "" {
			return fmt.Errorf("%s (%s)", errResp.Error.Message, errResp.Error.Code)
		}
		return fmt.Errorf("IPC request failed: HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(raw)))
	}
	if out != nil && len(raw) > 0 {
		return json.Unmarshal(raw, out)
	}
	return nil
}

func (c *relayIPCClient) streamEvents(ctx context.Context, query url.Values, onEvent func(BusEvent) (stop bool)) error {
	path := "/ipc/v1/events"
	if encoded := query.Encode(); encoded != "" {
		path += "?" + encoded
	}
	req, err := http.NewRequestWithContext(ctx, "GET", "http://tentacle.local"+path, nil)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	resp, err := c.httpClient.Do(req)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		b, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return fmt.Errorf("event stream failed: HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(b)))
	}

	scanner := bufio.NewScanner(resp.Body)
	scanner.Buffer(make([]byte, 64*1024), 4<<20)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		var ev BusEvent
		if err := json.Unmarshal([]byte(line), &ev); err != nil {
			continue
		}
		if ev.Type == "ping" {
			continue
		}
		if onEvent(ev) {
			return nil
		}
	}
	if err := scanner.Err(); err != nil && !errors.Is(err, context.Canceled) {
		return err
	}
	return nil
}

// runHookEventCLI handles `tentacle-host hook-event --agent <claude|codex|agy> [--event <stop|notification>]`.
// Outside a Tentacle terminal, it is strictly a zero-side-effect no-op printing `{}`.
func runHookEventCLI(args []string) error {
	fs := flag.NewFlagSet("hook-event", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	agent := fs.String("agent", "", "Agent identifier (claude, codex, agy)")
	event := fs.String("event", "stop", "Hook event name")
	_ = fs.Parse(args)

	// Always output valid JSON on stdout so Claude/Antigravity Stop hooks never fail parsing.
	defer fmt.Println("{}")

	sock := strings.TrimSpace(os.Getenv("TENTACLE_IPC_SOCKET"))
	token := strings.TrimSpace(os.Getenv("TENTACLE_IPC_TOKEN"))
	if sock == "" || token == "" {
		return nil
	}

	var rawPayload []byte
	// Codex passes JSON as a positional CLI argument; Claude/Antigravity pass JSON on stdin.
	if rest := fs.Args(); len(rest) > 0 && strings.HasPrefix(strings.TrimSpace(rest[0]), "{") {
		rawPayload = []byte(rest[0])
	} else {
		if info, err := os.Stdin.Stat(); err == nil && (info.Mode()&os.ModeCharDevice) == 0 {
			rawPayload, _ = io.ReadAll(io.LimitReader(os.Stdin, 256*1024))
		}
	}

	parsed := parseHookJSONPayload(rawPayload)
	req := ipcHookEventRequest{
		Agent:           normalizePresetName(*agent),
		AgentSessionKey: firstNonEmptyString(parsed, "thread-id", "thread_id", "session_id", "sessionId", "conversation_id", "conversationId"),
		Event:           strings.ToLower(strings.TrimSpace(*event)),
	}

	if v := firstNonEmptyString(parsed, "transcriptPath", "transcript_path"); v != "" {
		req.TranscriptPath = v
	}
	if v := firstNonEmptyString(parsed, "lastAssistantMessage", "last_assistant_message", "last-assistant-message"); v != "" {
		req.LastAssistantMessage = v
	}
	if v := firstNonEmptyString(parsed, "terminationReason", "termination_reason"); v != "" {
		req.TerminationReason = v
	}
	if v := firstNonEmptyString(parsed, "error"); v != "" {
		req.Error = v
	}
	if v, ok := parsed["fullyIdle"].(bool); ok {
		req.FullyIdle = &v
	}
	if req.Agent == "codex" {
		if t := firstNonEmptyString(parsed, "type"); t != "" {
			req.Event = t
		}
	}
	if req.Agent == "claude" && req.Event == "notification" {
		if nt := firstNonEmptyString(parsed, "notification_type"); nt != "" {
			req.Event = "notification"
		}
	}

	client := newRelayIPCClient(sock, token)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	_ = client.doJSON(ctx, "POST", "/ipc/v1/hooks/event", req, nil)
	return nil
}

func firstNonEmptyString(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if raw, ok := m[k]; ok {
			if s, ok := raw.(string); ok && strings.TrimSpace(s) != "" {
				return strings.TrimSpace(s)
			}
		}
	}
	return ""
}

// runHooksCLI handles `tentacle-host hooks status|install|uninstall [--agent claude|codex|agy|all]`.
func runHooksCLI(args []string) error {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" {
		fmt.Println("Usage: tentacle-host hooks <status|install|uninstall> [--agent claude|codex|agy|all]")
		return nil
	}
	action := args[0]
	fs := flag.NewFlagSet("hooks "+action, flag.ContinueOnError)
	agent := fs.String("agent", "all", "Agent: claude, codex, agy, or all")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	h := &Host{}
	switch action {
	case "status":
		return json.NewEncoder(os.Stdout).Encode(map[string]any{"hooks": h.collectAgentHookStatuses()})
	case "install":
		if err := h.installAgentHook(*agent, true); err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(map[string]any{"hooks": h.collectAgentHookStatuses()})
	case "uninstall":
		if err := h.installAgentHook(*agent, false); err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(map[string]any{"hooks": h.collectAgentHookStatuses()})
	default:
		return fmt.Errorf("unknown hooks action %q", action)
	}
}

// runCtlCLI implements `tt` / `tentacle-host ctl` for cross-tab communication inside any terminal tab.
func runCtlCLI(args []string) error {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		fmt.Println(`tt - Tentacle Cross-Tab Relay & Communication CLI

Usage:
  tt tabs [--json]
  tt alias set <name>
  tt signal <done|waiting_input|busy|progress> [--summary TEXT]
  tt handoff publish --goal TEXT [--summary TEXT] [--next TEXT] [--to TARGET | --spawn PRESET] [--when now|idle] [--no-diff] [--json]
  tt handoff wait [--from TARGET] [--claim] [--timeout SEC] [--format markdown|json]
  tt handoff list [--mine] [--status STATUS] [--json]
  tt handoff inspect <id> [--section brief|diff|transcript|tail|all]
  tt handoff claim <id>
  tt handoff complete <id> [--summary TEXT]
  tt handoff fail <id> [--reason TEXT]
  tt handoff cancel <id> [--reason TEXT]
  tt msg send <target> <text> [--kind text|question|reply] [--reply-to MSG_ID]
  tt msg inbox [--wait] [--ack] [--all] [--json]
  tt run <list|spawn|wait> ...
  tt board <get|set> ...
  tt ask --title TEXT [--body TEXT] [--option LABEL] [--wait]
  tt diff <target>
  tt verdict <approve|request_changes|blocked> [--summary TEXT] [--finding TEXT]`)
		return nil
	}

	client, err := newRelayIPCClientFromEnv()
	if err != nil {
		return err
	}

	switch args[0] {
	case "tabs":
		return runCtlTabs(client, args[1:])
	case "alias":
		return runCtlAlias(client, args[1:])
	case "signal":
		return runCtlSignal(client, args[1:])
	case "handoff":
		return runCtlHandoff(client, args[1:])
	case "msg":
		return runCtlMsg(client, args[1:])
	case "run":
		return runCtlRun(client, args[1:])
	case "board":
		return runCtlBoard(client, args[1:])
	case "ask":
		return runCtlAsk(client, args[1:])
	case "diff":
		return runCtlDiff(client, args[1:])
	case "verdict":
		return runCtlVerdict(client, args[1:])
	default:
		return fmt.Errorf("unknown tt subcommand %q (run `tt --help`)", args[0])
	}
}

func runCtlTabs(client *relayIPCClient, args []string) error {
	fs := flag.NewFlagSet("tt tabs", flag.ContinueOnError)
	asJSON := fs.Bool("json", false, "JSON output")
	if err := fs.Parse(args); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var resp struct {
		SelfSessionID string       `json:"selfSessionId"`
		WorkspaceID   string       `json:"workspaceId"`
		Tabs          []TabSummary `json:"tabs"`
	}
	if err := client.doJSON(ctx, "GET", "/ipc/v1/tabs", nil, &resp); err != nil {
		return err
	}
	if *asJSON {
		return json.NewEncoder(os.Stdout).Encode(resp)
	}
	for _, t := range resp.Tabs {
		marker := " "
		if t.SessionID == resp.SelfSessionID {
			marker = "*"
		}
		alias := ""
		if t.Alias != "" {
			alias = " @" + t.Alias
		}
		agent := t.Agent
		if agent == "" {
			agent = "shell"
		}
		hookTag := ""
		if t.HookActive {
			hookTag = " [hook]"
		}
		shortID := t.SessionID
		if len(shortID) > 8 {
			shortID = shortID[:8]
		}
		fmt.Printf("%s %s%s  %-18s  %-10s  %-19s%s  %s\n", marker, shortID, alias, t.Title, agent, t.ActivityState, hookTag, t.Cwd)
	}
	return nil
}

func runCtlAlias(client *relayIPCClient, args []string) error {
	if len(args) < 2 || args[0] != "set" {
		return errors.New("usage: tt alias set <name>")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var resp map[string]any
	if err := client.doJSON(ctx, "PUT", "/ipc/v1/alias", map[string]string{"alias": args[1]}, &resp); err != nil {
		return err
	}
	fmt.Printf("Alias set to @%s\n", resp["alias"])
	return nil
}

func runCtlSignal(client *relayIPCClient, args []string) error {
	if len(args) == 0 {
		return errors.New("usage: tt signal <done|waiting_input|busy|progress> [--summary TEXT]")
	}
	sig := args[0]
	fs := flag.NewFlagSet("tt signal", flag.ContinueOnError)
	summary := fs.String("summary", "", "Optional stage summary")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	var resp map[string]any
	if err := client.doJSON(ctx, "POST", "/ipc/v1/signal", map[string]string{
		"signal":  sig,
		"summary": *summary,
	}, &resp); err != nil {
		return err
	}
	fmt.Printf("Signal %s recorded (activity=%v, firedHandoffs=%v)\n", sig, resp["activity"], resp["firedHandoffs"])
	return nil
}

type multiStringFlag []string

func (m *multiStringFlag) String() string { return strings.Join(*m, ", ") }
func (m *multiStringFlag) Set(v string) error {
	*m = append(*m, v)
	return nil
}

func runCtlHandoff(client *relayIPCClient, args []string) error {
	if len(args) == 0 {
		return errors.New("usage: tt handoff <publish|wait|list|inspect|claim|complete|fail|cancel>")
	}
	sub := args[0]
	rest := args[1:]

	switch sub {
	case "publish":
		fs := flag.NewFlagSet("tt handoff publish", flag.ContinueOnError)
		goal := fs.String("goal", "", "Task goal")
		summary := fs.String("summary", "", "Progress summary")
		next := fs.String("next", "", "Next instruction for Tab B")
		to := fs.String("to", "", "Existing target tab (ID, @alias, or title)")
		spawn := fs.String("spawn", "", "Spawn new tab with preset (claude, codex, agy, grok, terminal)")
		title := fs.String("title", "", "Optional title for spawned tab")
		when := fs.String("when", "now", "Trigger timing: now | idle")
		noDiff := fs.Bool("no-diff", false, "Skip auto git diff collection")
		asJSON := fs.Bool("json", false, "JSON output")
		var decisions, steps multiStringFlag
		fs.Var(&decisions, "decision", "Key decision (repeatable)")
		fs.Var(&steps, "step", "Remaining step (repeatable)")
		if err := fs.Parse(rest); err != nil {
			return err
		}
		req := CreateHandoffRequest{
			CreatedBy:       "cli",
			Goal:            *goal,
			Summary:         *summary,
			NextInstruction: *next,
			Decisions:       decisions,
			RemainingSteps:  steps,
			TargetTitle:     *title,
		}
		if *when == "idle" || *when == "on_source_idle" {
			req.TriggerMode = "on_source_idle"
		} else {
			req.TriggerMode = "immediate"
		}
		if *spawn != "" {
			req.TargetMode = "new_session"
			req.TargetPreset = *spawn
		} else if *to != "" {
			req.TargetMode = "existing_session"
			req.TargetSessionID = *to
		} else {
			req.TargetMode = "any_waiter"
		}
		if *noDiff {
			req.AutoCollect = []string{"transcript", "terminalTail"}
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		var resp struct {
			Handoff HandoffPacket `json:"handoff"`
		}
		if err := client.doJSON(ctx, "POST", "/ipc/v1/handoffs", req, &resp); err != nil {
			return err
		}
		if *asJSON {
			return json.NewEncoder(os.Stdout).Encode(resp.Handoff)
		}
		fmt.Printf("Handoff %s [%s] -> target=%s (%s)\n", resp.Handoff.ID, resp.Handoff.Status, resp.Handoff.Target.Mode, resp.Handoff.Target.SessionID)
		if resp.Handoff.Delivery.DeferredReason != "" {
			fmt.Printf("Deferred: %s\n", resp.Handoff.Delivery.DeferredReason)
		}
		if resp.Handoff.Evidence.BriefPath != "" {
			fmt.Printf("Brief: %s\n", resp.Handoff.Evidence.BriefPath)
		}
		return nil

	case "list":
		fs := flag.NewFlagSet("tt handoff list", flag.ContinueOnError)
		mine := fs.Bool("mine", false, "Only handoffs involving current tab")
		status := fs.String("status", "", "Filter by status")
		asJSON := fs.Bool("json", false, "JSON output")
		if err := fs.Parse(rest); err != nil {
			return err
		}
		q := url.Values{}
		if *mine {
			q.Set("mine", "1")
		}
		if *status != "" {
			q.Set("status", *status)
		}
		path := "/ipc/v1/handoffs"
		if enc := q.Encode(); enc != "" {
			path += "?" + enc
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		var resp struct {
			Handoffs []HandoffPacket `json:"handoffs"`
		}
		if err := client.doJSON(ctx, "GET", path, nil, &resp); err != nil {
			return err
		}
		if *asJSON {
			return json.NewEncoder(os.Stdout).Encode(resp)
		}
		for _, ho := range resp.Handoffs {
			fmt.Printf("%s  %-15s  depth=%d  from=%s  goal=%s\n", ho.ID, ho.Status, ho.ChainDepth, ho.Source.TabName, clampSnippet(ho.Task.Goal, 60))
		}
		return nil

	case "inspect":
		if len(rest) == 0 {
			return errors.New("usage: tt handoff inspect <id> [--section brief|diff|transcript|tail|all]")
		}
		id := rest[0]
		fs := flag.NewFlagSet("tt handoff inspect", flag.ContinueOnError)
		section := fs.String("section", "brief", "Section: brief, diff, transcript, tail, all, json")
		if err := fs.Parse(rest[1:]); err != nil {
			return err
		}
		include := *section
		if include == "json" {
			include = "all"
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		var detail HandoffDetailResponse
		if err := client.doJSON(ctx, "GET", "/ipc/v1/handoffs/"+url.PathEscape(id)+"?include="+url.QueryEscape(include), nil, &detail); err != nil {
			return err
		}
		switch strings.ToLower(*section) {
		case "brief":
			fmt.Print(detail.Brief)
		case "diff":
			fmt.Print(detail.Diff)
		case "transcript":
			fmt.Print(detail.TranscriptDigest)
		case "tail":
			fmt.Print(detail.TerminalTail)
		default:
			return json.NewEncoder(os.Stdout).Encode(detail)
		}
		return nil

	case "claim":
		if len(rest) == 0 {
			return errors.New("usage: tt handoff claim <id>")
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		var resp struct {
			Handoff HandoffPacket `json:"handoff"`
		}
		if err := client.doJSON(ctx, "POST", "/ipc/v1/handoffs/"+url.PathEscape(rest[0])+"/claim", nil, &resp); err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(resp.Handoff)

	case "complete", "fail", "cancel":
		if len(rest) == 0 {
			return fmt.Errorf("usage: tt handoff %s <id> [--summary|--reason TEXT]", sub)
		}
		id := rest[0]
		fs := flag.NewFlagSet("tt handoff "+sub, flag.ContinueOnError)
		summary := fs.String("summary", "", "Completion summary")
		reason := fs.String("reason", "", "Failure or cancellation reason")
		if err := fs.Parse(rest[1:]); err != nil {
			return err
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		var resp struct {
			Handoff HandoffPacket `json:"handoff"`
		}
		if err := client.doJSON(ctx, "POST", "/ipc/v1/handoffs/"+url.PathEscape(id)+"/"+sub, map[string]string{
			"summary": *summary,
			"reason":  *reason,
		}, &resp); err != nil {
			return err
		}
		fmt.Printf("Handoff %s -> %s\n", resp.Handoff.ID, resp.Handoff.Status)
		return nil

	case "wait":
		fs := flag.NewFlagSet("tt handoff wait", flag.ContinueOnError)
		from := fs.String("from", "", "Only wait for handoffs from this tab")
		claim := fs.Bool("claim", true, "Automatically claim the handoff")
		timeoutSec := fs.Int("timeout", 3600, "Wait timeout in seconds")
		format := fs.String("format", "markdown", "Output format: markdown | json")
		if err := fs.Parse(rest); err != nil {
			return err
		}
		return waitForHandoff(client, *from, *claim, time.Duration(*timeoutSec)*time.Second, *format, os.Stdout)

	default:
		return fmt.Errorf("unknown handoff subcommand %q", sub)
	}
}

func waitForHandoff(client *relayIPCClient, from string, claim bool, timeout time.Duration, format string, out io.Writer) error {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	// Check if there is already a published handoff waiting for us.
	var existing struct {
		Handoffs []HandoffPacket `json:"handoffs"`
	}
	if err := client.doJSON(ctx, "GET", "/ipc/v1/handoffs?status=published", nil, &existing); err == nil {
		for _, ho := range existing.Handoffs {
			if from != "" && !matchesFromRef(ho.Source, from) {
				continue
			}
			return emitWaitedHandoff(ctx, client, ho.ID, claim, format, out)
		}
	}

	q := url.Values{}
	if from != "" {
		q.Set("from", from)
	}
	var matchedID string
	err := client.streamEvents(ctx, q, func(ev BusEvent) bool {
		if ev.Type == "handoff.published" && ev.HandoffID != "" {
			matchedID = ev.HandoffID
			return true
		}
		return false
	})
	if err != nil {
		return err
	}
	if matchedID == "" {
		return errors.New("timed out waiting for handoff")
	}
	return emitWaitedHandoff(ctx, client, matchedID, claim, format, out)
}

func matchesFromRef(src HandoffSource, from string) bool {
	clean := strings.ToLower(strings.TrimPrefix(strings.TrimSpace(from), "@"))
	return strings.ToLower(src.SessionID) == clean ||
		strings.HasPrefix(strings.ToLower(src.SessionID), clean) ||
		strings.ToLower(src.TabName) == clean
}

func emitWaitedHandoff(ctx context.Context, client *relayIPCClient, handoffID string, claim bool, format string, out io.Writer) error {
	if claim {
		if err := client.doJSON(ctx, "POST", "/ipc/v1/handoffs/"+url.PathEscape(handoffID)+"/claim", nil, nil); err != nil {
			return err
		}
	}
	var detail HandoffDetailResponse
	if err := client.doJSON(ctx, "GET", "/ipc/v1/handoffs/"+url.PathEscape(handoffID)+"?include=brief", nil, &detail); err != nil {
		return err
	}
	if format == "json" {
		return json.NewEncoder(out).Encode(detail)
	}
	_, err := io.WriteString(out, detail.Brief)
	return err
}

func runCtlMsg(client *relayIPCClient, args []string) error {
	if len(args) == 0 {
		return errors.New("usage: tt msg <send|inbox>")
	}
	switch args[0] {
	case "send":
		if len(args) < 3 {
			return errors.New("usage: tt msg send <target> <text> [--kind text|question|reply] [--reply-to MSG_ID]")
		}
		target := args[1]
		// Allow flags after positional args by separating known flags.
		var textParts []string
		kind := "text"
		replyTo := ""
		for i := 2; i < len(args); i++ {
			switch args[i] {
			case "--kind":
				if i+1 < len(args) {
					kind = args[i+1]
					i++
				}
			case "--reply-to":
				if i+1 < len(args) {
					replyTo = args[i+1]
					i++
				}
			default:
				textParts = append(textParts, args[i])
			}
		}
		body := strings.TrimSpace(strings.Join(textParts, " "))
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		var resp struct {
			Message TabMessage `json:"message"`
		}
		if err := client.doJSON(ctx, "POST", "/ipc/v1/messages", map[string]string{
			"to":      target,
			"kind":    kind,
			"body":    body,
			"replyTo": replyTo,
		}, &resp); err != nil {
			return err
		}
		fmt.Printf("Sent %s to %s\n", resp.Message.ID, resp.Message.ToSessionID)
		return nil

	case "inbox":
		fs := flag.NewFlagSet("tt msg inbox", flag.ContinueOnError)
		wait := fs.Bool("wait", false, "Wait until a message arrives")
		ack := fs.Bool("ack", false, "Acknowledge returned messages")
		all := fs.Bool("all", false, "Include acknowledged messages")
		asJSON := fs.Bool("json", false, "JSON output")
		timeoutSec := fs.Int("timeout", 300, "Wait timeout in seconds")
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		ctx, cancel := context.WithTimeout(context.Background(), time.Duration(*timeoutSec)*time.Second)
		defer cancel()
		path := "/ipc/v1/messages"
		if *all {
			path += "?unacked=0"
		}
		var resp struct {
			Messages []TabMessage `json:"messages"`
		}
		if err := client.doJSON(ctx, "GET", path, nil, &resp); err != nil {
			return err
		}
		if len(resp.Messages) == 0 && *wait {
			q := url.Values{"scope": {"self"}}
			_ = client.streamEvents(ctx, q, func(ev BusEvent) bool {
				return ev.Type == "message.received"
			})
			_ = client.doJSON(ctx, "GET", path, nil, &resp)
		}
		if *ack {
			for _, m := range resp.Messages {
				if m.AckedAt == "" {
					_ = client.doJSON(ctx, "POST", "/ipc/v1/messages/"+url.PathEscape(m.ID)+"/ack", nil, nil)
				}
			}
		}
		if *asJSON {
			return json.NewEncoder(os.Stdout).Encode(resp)
		}
		for _, m := range resp.Messages {
			fmt.Printf("[%s] %s (%s): %s\n", m.ID, m.FromTitle, m.Kind, m.Body)
		}
		return nil

	default:
		return fmt.Errorf("unknown msg subcommand %q", args[0])
	}
}

func waitForRunNodes(client *relayIPCClient, nodeIDs []string, mode string, timeout time.Duration) (AgentRun, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	var runsResp struct {
		SelfRunID string     `json:"selfRunId"`
		Runs      []AgentRun `json:"runs"`
	}
	if err := client.doJSON(ctx, "GET", "/ipc/v1/runs", nil, &runsResp); err != nil {
		return AgentRun{}, err
	}
	runID := runsResp.SelfRunID
	if runID == "" && len(runsResp.Runs) > 0 {
		runID = runsResp.Runs[0].ID
	}
	if runID == "" {
		return AgentRun{}, errors.New("no active multi-agent run found")
	}

	targetSet := map[string]bool{}
	for _, id := range nodeIDs {
		targetSet[strings.TrimSpace(id)] = true
	}
	checkSatisfied := func(run AgentRun) bool {
		matched := 0
		doneCount := 0
		for _, n := range run.Nodes {
			if len(targetSet) > 0 && !targetSet[n.ID] {
				continue
			}
			if len(targetSet) == 0 && n.Role == "coordinator" {
				continue
			}
			matched++
			if n.Status == nodeStatusCompleted || n.Status == nodeStatusFailed || n.Status == nodeStatusCancelled {
				doneCount++
			}
		}
		if matched == 0 {
			return false
		}
		if mode == "any" {
			return doneCount > 0
		}
		return doneCount == matched
	}

	var cur struct {
		Run AgentRun `json:"run"`
	}
	if err := client.doJSON(ctx, "GET", "/ipc/v1/runs/"+url.PathEscape(runID), nil, &cur); err != nil {
		return AgentRun{}, err
	}
	if checkSatisfied(cur.Run) {
		return cur.Run, nil
	}

	err := client.streamEvents(ctx, url.Values{}, func(ev BusEvent) bool {
		if ev.Type != "run.updated" && ev.Type != "node.updated" && ev.Type != "session.activity_changed" {
			return false
		}
		if client.doJSON(ctx, "GET", "/ipc/v1/runs/"+url.PathEscape(runID), nil, &cur) == nil {
			return checkSatisfied(cur.Run)
		}
		return false
	})
	if err != nil {
		return cur.Run, err
	}
	return cur.Run, nil
}

func runCtlRun(client *relayIPCClient, args []string) error {
	if len(args) == 0 {
		return errors.New("usage: tt run <list|spawn|wait>")
	}
	switch args[0] {
	case "list":
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		var resp map[string]any
		if err := client.doJSON(ctx, "GET", "/ipc/v1/runs", nil, &resp); err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(resp)
	case "spawn":
		fs := flag.NewFlagSet("tt run spawn", flag.ContinueOnError)
		id := fs.String("id", "", "Node ID")
		role := fs.String("role", "worker", "Role: worker|reviewer|tester|contender")
		preset := fs.String("preset", "claude", "Agent preset")
		profile := fs.String("profile", "", "Permission profile: readonly|worktree_auto|full_access")
		worktree := fs.Bool("worktree", true, "Isolate in dedicated Git worktree")
		title := fs.String("title", "", "Tab title")
		prompt := fs.String("prompt", "", "Task prompt")
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		var resp map[string]any
		if err := client.doJSON(ctx, "POST", "/ipc/v1/runs/spawn", SpawnRunNodeRequest{
			ID:                *id,
			Role:              *role,
			Title:             *title,
			AgentPreset:       *preset,
			PermissionProfile: *profile,
			UseWorktree:       *worktree,
			Prompt:            *prompt,
		}, &resp); err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(resp)
	case "wait":
		fs := flag.NewFlagSet("tt run wait", flag.ContinueOnError)
		mode := fs.String("mode", "all", "Wait mode: all | any")
		timeoutSec := fs.Int("timeout", 600, "Timeout in seconds")
		var nodes multiStringFlag
		fs.Var(&nodes, "node", "Node ID to wait for (repeatable)")
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		run, err := waitForRunNodes(client, nodes, *mode, time.Duration(*timeoutSec)*time.Second)
		if err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(run)
	default:
		return fmt.Errorf("unknown run subcommand %q", args[0])
	}
}

func runCtlBoard(client *relayIPCClient, args []string) error {
	if len(args) == 0 || args[0] == "get" {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		var resp map[string]any
		if err := client.doJSON(ctx, "GET", "/ipc/v1/board", nil, &resp); err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(resp)
	}
	if args[0] == "set" {
		fs := flag.NewFlagSet("tt board set", flag.ContinueOnError)
		noteKey := fs.String("note-key", "", "Shared note key")
		noteVal := fs.String("note-val", "", "Shared note value")
		taskTitle := fs.String("task", "", "Task title to upsert")
		taskStatus := fs.String("status", "open", "Task status")
		if err := fs.Parse(args[1:]); err != nil {
			return err
		}
		req := UpdateBlackboardRequest{}
		if *noteKey != "" {
			req.SetNotes = map[string]string{*noteKey: *noteVal}
		}
		if *taskTitle != "" {
			req.UpsertTasks = []BoardTask{{Title: *taskTitle, Status: *taskStatus}}
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		var resp map[string]any
		if err := client.doJSON(ctx, "PUT", "/ipc/v1/board", req, &resp); err != nil {
			return err
		}
		return json.NewEncoder(os.Stdout).Encode(resp)
	}
	return fmt.Errorf("unknown board subcommand %q", args[0])
}

func runCtlAsk(client *relayIPCClient, args []string) error {
	fs := flag.NewFlagSet("tt ask", flag.ContinueOnError)
	title := fs.String("title", "", "Question title")
	body := fs.String("body", "", "Context details")
	wait := fs.Bool("wait", true, "Wait for human reply")
	timeoutSec := fs.Int("timeout", 600, "Wait timeout in seconds")
	var options multiStringFlag
	fs.Var(&options, "option", "Selectable option label (repeatable)")
	if err := fs.Parse(args); err != nil {
		return err
	}
	req := CreateAttentionRequest{Kind: "question", Title: *title, Body: *body}
	for i, lbl := range options {
		req.Options = append(req.Options, AttentionOption{ID: fmt.Sprintf("opt_%d", i+1), Label: lbl, Recommended: i == 0})
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(*timeoutSec)*time.Second)
	defer cancel()
	var created struct {
		Item AttentionItem `json:"item"`
	}
	if err := client.doJSON(ctx, "POST", "/ipc/v1/ask", req, &created); err != nil {
		return err
	}
	if *wait {
		_ = client.streamEvents(ctx, url.Values{"scope": {"self"}}, func(ev BusEvent) bool {
			if ev.Type != "attention.resolved" {
				return false
			}
			b, _ := json.Marshal(ev.Payload)
			var resolved AttentionItem
			if json.Unmarshal(b, &resolved) == nil && resolved.ID == created.Item.ID {
				created.Item = resolved
				return true
			}
			return false
		})
	}
	return json.NewEncoder(os.Stdout).Encode(created.Item)
}

func runCtlDiff(client *relayIPCClient, args []string) error {
	if len(args) == 0 {
		return errors.New("usage: tt diff <target>")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	var resp sessionDiffResponse
	if err := client.doJSON(ctx, "GET", "/ipc/v1/diff/"+url.PathEscape(args[0]), nil, &resp); err != nil {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(resp)
}

func runCtlVerdict(client *relayIPCClient, args []string) error {
	if len(args) == 0 {
		return errors.New("usage: tt verdict <approve|request_changes|blocked> [--summary TEXT] [--finding TEXT]")
	}
	verdict := args[0]
	fs := flag.NewFlagSet("tt verdict", flag.ContinueOnError)
	summary := fs.String("summary", "", "Verdict summary")
	var findings multiStringFlag
	fs.Var(&findings, "finding", "Review finding (repeatable)")
	if err := fs.Parse(args[1:]); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	var resp map[string]any
	if err := client.doJSON(ctx, "POST", "/ipc/v1/verdict", map[string]any{
		"verdict":  verdict,
		"summary":  *summary,
		"findings": findings,
	}, &resp); err != nil {
		return err
	}
	return json.NewEncoder(os.Stdout).Encode(resp)
}
