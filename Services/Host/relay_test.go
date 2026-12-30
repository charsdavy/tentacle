package main

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestRelayIPCAuthenticationAndWorkspaceIsolation(t *testing.T) {
	h, srv, token := fixture(t)

	sessA := newSession(t, srv, token)
	sessB := newSession(t, srv, token)
	sessC := newSession(t, srv, token)

	// Place A and B in ws-1, C in ws-2.
	h.mu.Lock()
	h.db.Workspace = WorkspaceDocument{
		Revision: 1,
		Workspaces: []Workspace{
			{
				ID:   "ws-1",
				Name: "Main",
				Tabs: []WorkspaceTab{
					{ID: "tab-a", Name: "Tab A", SessionIDs: []string{sessA}},
					{ID: "tab-b", Name: "Tab B", SessionIDs: []string{sessB}},
				},
			},
			{
				ID:   "ws-2",
				Name: "Other",
				Tabs: []WorkspaceTab{
					{ID: "tab-c", Name: "Tab C", SessionIDs: []string{sessC}},
				},
			},
		},
	}
	h.mu.Unlock()

	sock := h.bus.ipcSocketPath
	if sock == "" {
		t.Fatal("expected IPC socket path")
	}

	// Invalid token must fail with 401.
	badClient := newRelayIPCClient(sock, "not-a-valid-token")
	if err := badClient.doJSON(context.Background(), "GET", "/ipc/v1/tabs", nil, nil); err == nil {
		t.Fatal("expected unauthorized error for invalid IPC token")
	}

	tokA := h.mintSessionIPCToken(sessA)
	tokB := h.mintSessionIPCToken(sessB)
	clientA := newRelayIPCClient(sock, tokA)
	clientB := newRelayIPCClient(sock, tokB)

	// Session A only sees ws-1 tabs (A and B), NOT C.
	var tabsResp struct {
		SelfSessionID string       `json:"selfSessionId"`
		Tabs          []TabSummary `json:"tabs"`
	}
	if err := clientA.doJSON(context.Background(), "GET", "/ipc/v1/tabs", nil, &tabsResp); err != nil {
		t.Fatalf("list tabs: %v", err)
	}
	if tabsResp.SelfSessionID != sessA || len(tabsResp.Tabs) != 2 {
		t.Fatalf("unexpected tabs response: self=%s count=%d", tabsResp.SelfSessionID, len(tabsResp.Tabs))
	}
	for _, tab := range tabsResp.Tabs {
		if tab.SessionID == sessC {
			t.Fatal("session C from another workspace must not be visible")
		}
	}

	// Set alias on Tab B and send message from A -> @reviewer.
	if err := clientB.doJSON(context.Background(), "PUT", "/ipc/v1/alias", map[string]string{"alias": "reviewer"}, nil); err != nil {
		t.Fatalf("set alias: %v", err)
	}
	var sentResp struct {
		Message TabMessage `json:"message"`
	}
	if err := clientA.doJSON(context.Background(), "POST", "/ipc/v1/messages", map[string]string{
		"to":   "@reviewer",
		"kind": "question",
		"body": "Ready to review?",
	}, &sentResp); err != nil {
		t.Fatalf("send msg: %v", err)
	}
	if sentResp.Message.ToSessionID != sessB {
		t.Fatalf("expected toSession=%s got %s", sessB, sentResp.Message.ToSessionID)
	}

	// Cross-workspace message from A -> C must be rejected.
	if err := clientA.doJSON(context.Background(), "POST", "/ipc/v1/messages", map[string]string{
		"to":   sessC,
		"body": "should fail",
	}, nil); err == nil {
		t.Fatal("expected cross-workspace message to fail")
	}

	// B reads inbox and acks.
	var inboxResp struct {
		Messages []TabMessage `json:"messages"`
	}
	if err := clientB.doJSON(context.Background(), "GET", "/ipc/v1/messages", nil, &inboxResp); err != nil {
		t.Fatalf("read inbox: %v", err)
	}
	if len(inboxResp.Messages) != 1 || inboxResp.Messages[0].Body != "Ready to review?" {
		t.Fatalf("unexpected inbox: %+v", inboxResp.Messages)
	}
	if err := clientB.doJSON(context.Background(), "POST", "/ipc/v1/messages/"+inboxResp.Messages[0].ID+"/ack", nil, nil); err != nil {
		t.Fatalf("ack msg: %v", err)
	}
	if err := clientB.doJSON(context.Background(), "GET", "/ipc/v1/messages", nil, &inboxResp); err != nil {
		t.Fatalf("read inbox after ack: %v", err)
	}
	if len(inboxResp.Messages) != 0 {
		t.Fatalf("expected empty unacked inbox, got %d", len(inboxResp.Messages))
	}
}

func TestRelayHandoffSpawnNewTabAndEvidence(t *testing.T) {
	h, srv, token := fixture(t)
	sessA := newSession(t, srv, token)

	h.mu.Lock()
	h.db.Workspace = WorkspaceDocument{
		Revision: 1,
		Workspaces: []Workspace{
			{
				ID:   "ws-1",
				Name: "Main",
				Tabs: []WorkspaceTab{
					{ID: "tab-a", Name: "Tab A", SessionIDs: []string{sessA}},
				},
			},
		},
	}
	h.mu.Unlock()

	// Create handoff via REST API that spawns a new Tab B running a custom command.
	status, resp := request(t, srv, token, "POST", "/v1/handoffs", CreateHandoffRequest{
		RequestID:       newID(),
		SourceSessionID: sessA,
		TargetMode:      "new_session",
		TargetCommand:   []string{"/bin/sh", "-c", "printf 'HANDOFF=%s\\n' \"$TENTACLE_INCOMING_HANDOFF\"; sleep 2"},
		TargetTitle:     "Tab B Relay",
		Goal:            "Continue implementation in Tab B",
		Summary:         "Tab A finished backend bus",
		NextInstruction: "Write tests and verify",
	})
	if status != 201 {
		t.Fatalf("create handoff status %d: %v", status, resp)
	}
	hoMap := resp["handoff"].(map[string]any)
	hoID := hoMap["id"].(string)
	if hoMap["status"] != handoffStatusRunning {
		t.Fatalf("expected handoff running, got %v", hoMap["status"])
	}
	targetMap := hoMap["target"].(map[string]any)
	sessB := targetMap["sessionId"].(string)
	if sessB == "" || sessB == sessA {
		t.Fatalf("expected new spawned target sessionId, got %q", sessB)
	}

	// Verify Tab B was attached to ws-1.
	h.mu.Lock()
	tabCount := len(h.db.Workspace.Workspaces[0].Tabs)
	h.mu.Unlock()
	if tabCount != 2 {
		t.Fatalf("expected 2 tabs in ws-1, got %d", tabCount)
	}

	// Verify brief artifact exists and contains goal.
	detailStatus, detailResp := request(t, srv, token, "GET", "/v1/handoffs/"+hoID+"?include=brief", nil)
	if detailStatus != 200 {
		t.Fatalf("detail status %d: %v", detailStatus, detailResp)
	}
	brief, _ := detailResp["brief"].(string)
	if !strings.Contains(brief, "Continue implementation in Tab B") {
		t.Fatalf("brief missing goal: %s", brief)
	}

	// Verify Tab B received TENTACLE_INCOMING_HANDOFF in its PTY output.
	deadline := time.Now().Add(3 * time.Second)
	found := false
	for time.Now().Before(deadline) {
		text, _, _ := h.captureSessionHistoryText(sessB, 50)
		if strings.Contains(text, "HANDOFF="+hoID) {
			found = true
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if !found {
		text, _, _ := h.captureSessionHistoryText(sessB, 50)
		t.Fatalf("expected Tab B output to contain HANDOFF=%s, got %q", hoID, text)
	}

	// Complete handoff from Tab B via IPC.
	clientB := newRelayIPCClient(h.bus.ipcSocketPath, h.mintSessionIPCToken(sessB))
	if err := clientB.doJSON(context.Background(), "POST", "/ipc/v1/handoffs/"+hoID+"/complete", map[string]string{
		"summary": "All tests green",
	}, nil); err != nil {
		t.Fatalf("complete handoff: %v", err)
	}
	_, after := request(t, srv, token, "GET", "/v1/handoffs/"+hoID, nil)
	if after["handoff"].(map[string]any)["status"] != handoffStatusCompleted {
		t.Fatalf("expected completed status, got %v", after)
	}
}

func TestRelayHandoffHookTriggerAndDeduplication(t *testing.T) {
	h, srv, token := fixture(t)
	sessA := newSession(t, srv, token)
	sessB := newSession(t, srv, token)

	// Schedule a pending_trigger handoff on Tab A -> Tab B (any_waiter so we inspect publish cleanly).
	status, resp := request(t, srv, token, "POST", "/v1/handoffs", CreateHandoffRequest{
		SourceSessionID: sessA,
		TriggerMode:     "on_source_idle",
		MinConfidence:   confidenceHook,
		TargetMode:      "any_waiter",
		Goal:            "Wait for Agent A hook stop",
	})
	if status != 201 {
		t.Fatalf("create pending handoff %d: %v", status, resp)
	}
	hoID := resp["handoff"].(map[string]any)["id"].(string)
	if resp["handoff"].(map[string]any)["status"] != handoffStatusPendingTrigger {
		t.Fatalf("expected pending_trigger, got %v", resp["handoff"].(map[string]any)["status"])
	}

	// Priority 2 OSC alert must NOT fire a minConfidence=hook handoff.
	h.onSessionAlertForRelay(sessA, "bell", "", "")
	_, check1 := request(t, srv, token, "GET", "/v1/handoffs/"+hoID, nil)
	if check1["handoff"].(map[string]any)["status"] != handoffStatusPendingTrigger {
		t.Fatalf("expected still pending_trigger after bell alert")
	}

	clientA := newRelayIPCClient(h.bus.ipcSocketPath, h.mintSessionIPCToken(sessA))

	// Antigravity Stop hook with fullyIdle=false must NOT fire yet.
	notIdle := false
	if err := clientA.doJSON(context.Background(), "POST", "/ipc/v1/hooks/event", ipcHookEventRequest{
		Agent:             "agy",
		Event:             "stop",
		TerminationReason: "NO_TOOL_CALL",
		FullyIdle:         &notIdle,
	}, nil); err != nil {
		t.Fatalf("hook event notIdle: %v", err)
	}
	_, check2 := request(t, srv, token, "GET", "/v1/handoffs/"+hoID, nil)
	if check2["handoff"].(map[string]any)["status"] != handoffStatusPendingTrigger {
		t.Fatalf("expected still pending_trigger when fullyIdle=false")
	}

	// Claude/Agy Stop hook with fullyIdle=true fires the handoff and hydrates summary!
	isIdle := true
	var hookResp map[string]any
	if err := clientA.doJSON(context.Background(), "POST", "/ipc/v1/hooks/event", ipcHookEventRequest{
		Agent:                "claude",
		Event:                "stop",
		TerminationReason:    "NO_TOOL_CALL",
		FullyIdle:            &isIdle,
		LastAssistantMessage: "Implemented bus.go and all checks pass.",
	}, &hookResp); err != nil {
		t.Fatalf("hook event stop: %v", err)
	}
	if hookResp["firedHandoffs"].(float64) != 1 {
		t.Fatalf("expected firedHandoffs=1, got %v", hookResp)
	}

	_, check3 := request(t, srv, token, "GET", "/v1/handoffs/"+hoID, nil)
	ho3 := check3["handoff"].(map[string]any)
	if ho3["status"] != handoffStatusPublished {
		t.Fatalf("expected published after hook stop, got %v", ho3["status"])
	}
	if !strings.Contains(ho3["task"].(map[string]any)["summary"].(string), "Implemented bus.go") {
		t.Fatalf("expected hook lastAssistantMessage in summary, got %v", ho3["task"])
	}

	// Hook suppression window must now suppress redundant observation alerts for 30s.
	if !h.isHookSuppressingObservation(sessA) {
		t.Fatal("expected hook observation suppression to be active")
	}

	// CAS claim: Tab B claims first, second claim from Tab A fails.
	clientB := newRelayIPCClient(h.bus.ipcSocketPath, h.mintSessionIPCToken(sessB))
	if err := clientB.doJSON(context.Background(), "POST", "/ipc/v1/handoffs/"+hoID+"/claim", nil, nil); err != nil {
		t.Fatalf("Tab B claim failed: %v", err)
	}
	if err := clientA.doJSON(context.Background(), "POST", "/ipc/v1/handoffs/"+hoID+"/claim", nil, nil); err == nil {
		t.Fatal("expected second claimer to receive conflict error")
	}
}

func TestRelaySafetyGuardsAlternateScreenHumanTypingAndDepthLimit(t *testing.T) {
	h, srv, token := fixture(t)
	sessA := newSession(t, srv, token)
	sessB := newSession(t, srv, token)

	// 1. Alternate screen without detected AI agent must defer.
	h.mu.Lock()
	h.alternates[sessB] = true
	h.db.Sessions[sessB].Agent = ""
	h.mu.Unlock()

	_, resp1 := request(t, srv, token, "POST", "/v1/handoffs", CreateHandoffRequest{
		SourceSessionID: sessA,
		TargetMode:      "existing_session",
		TargetSessionID: sessB,
		Goal:            "Guard alt screen",
	})
	ho1 := resp1["handoff"].(map[string]any)
	if ho1["delivery"].(map[string]any)["deferredReason"] != "alternate_screen" {
		t.Fatalf("expected deferredReason=alternate_screen, got %v", ho1["delivery"])
	}

	// Clear alt screen, trigger human typing guard.
	h.mu.Lock()
	h.alternates[sessB] = false
	h.mu.Unlock()
	h.noteHumanInput(sessB)

	_, resp2 := request(t, srv, token, "POST", "/v1/handoffs", CreateHandoffRequest{
		SourceSessionID: sessA,
		TargetMode:      "existing_session",
		TargetSessionID: sessB,
		Goal:            "Guard human typing",
	})
	ho2 := resp2["handoff"].(map[string]any)
	if ho2["delivery"].(map[string]any)["deferredReason"] != "human_typing" {
		t.Fatalf("expected deferredReason=human_typing, got %v", ho2["delivery"])
	}

	// 3. Max chain depth guard.
	if _, err := h.setRelaySettings(RelaySettings{Policy: relayPolicyAuto, MaxChainDepth: 1}); err != nil {
		t.Fatalf("set relay settings: %v", err)
	}
	_, resp3 := request(t, srv, token, "POST", "/v1/handoffs", CreateHandoffRequest{
		SourceSessionID: sessA,
		ParentHandoffID: ho1["id"].(string),
		TargetMode:      "existing_session",
		TargetSessionID: sessB,
		Goal:            "Depth 2 exceeds limit 1",
	})
	ho3 := resp3["handoff"].(map[string]any)
	if ho3["delivery"].(map[string]any)["deferredReason"] != "depth_exceeded" {
		t.Fatalf("expected deferredReason=depth_exceeded, got %v", ho3["delivery"])
	}

	// 4. Confirm policy defers automatic delivery until forced.
	if _, err := h.setRelaySettings(RelaySettings{Policy: relayPolicyConfirm, MaxChainDepth: 8}); err != nil {
		t.Fatalf("set confirm settings: %v", err)
	}
	_, resp4 := request(t, srv, token, "POST", "/v1/handoffs", CreateHandoffRequest{
		SourceSessionID: sessA,
		TargetMode:      "existing_session",
		TargetSessionID: sessB,
		Goal:            "Confirm required",
	})
	ho4 := resp4["handoff"].(map[string]any)
	if ho4["delivery"].(map[string]any)["deferredReason"] != "confirm_required" {
		t.Fatalf("expected deferredReason=confirm_required, got %v", ho4["delivery"])
	}
}

func TestRelayHookInstallAndUninstallIdempotent(t *testing.T) {
	h, _, _ := fixture(t)
	fakeHome := t.TempDir()
	h.homeDirOverride = fakeHome

	// Pre-populate existing user configs to verify merge preserves them.
	claudePath := filepath.Join(fakeHome, ".claude", "settings.json")
	_ = os.MkdirAll(filepath.Dir(claudePath), 0o700)
	_ = os.WriteFile(claudePath, []byte(`{"theme":"dark","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo user"}]}]}}`), 0o600)

	agyPath := filepath.Join(fakeHome, ".gemini", "antigravity-cli", "hooks.json")
	_ = os.MkdirAll(filepath.Dir(agyPath), 0o700)
	_ = os.WriteFile(agyPath, []byte(`{"user-lint":{"enabled":true}}`), 0o600)

	if err := h.installAgentHook("all", true); err != nil {
		t.Fatalf("install all hooks: %v", err)
	}
	statuses := h.collectAgentHookStatuses()
	for _, st := range statuses {
		if st.SupportsHook && !st.GlobalInstalled {
			t.Fatalf("expected %s hook installed, got %+v", st.Agent, st)
		}
	}

	// Verify existing user keys survived merge.
	claudeRaw, _ := os.ReadFile(claudePath)
	if !strings.Contains(string(claudeRaw), `"theme": "dark"`) || !strings.Contains(string(claudeRaw), "echo user") {
		t.Fatalf("claude settings lost user config: %s", string(claudeRaw))
	}
	agyRaw, _ := os.ReadFile(agyPath)
	if !strings.Contains(string(agyRaw), "user-lint") || !strings.Contains(string(agyRaw), "tentacle-relay") {
		t.Fatalf("agy hooks.json unexpected: %s", string(agyRaw))
	}

	// Uninstall all and verify clean removal while keeping user config.
	if err := h.installAgentHook("all", false); err != nil {
		t.Fatalf("uninstall all hooks: %v", err)
	}
	statuses = h.collectAgentHookStatuses()
	for _, st := range statuses {
		if st.GlobalInstalled {
			t.Fatalf("expected %s hook uninstalled, got %+v", st.Agent, st)
		}
	}
	agyAfter, _ := os.ReadFile(agyPath)
	if !strings.Contains(string(agyAfter), "user-lint") || strings.Contains(string(agyAfter), "tentacle-relay") {
		t.Fatalf("agy hooks.json after uninstall unexpected: %s", string(agyAfter))
	}
}

func TestRelayMCPStdioServer(t *testing.T) {
	h, srv, token := fixture(t)
	sessA := newSession(t, srv, token)
	sessB := newSession(t, srv, token)

	clientA := newRelayIPCClient(h.bus.ipcSocketPath, h.mintSessionIPCToken(sessA))

	// Build a batch of JSON-RPC requests over stdin.
	reqs := []map[string]any{
		{"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": map[string]any{}},
		{"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
		{"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": map[string]any{
			"name":      "tentacle_list_tabs",
			"arguments": map[string]any{},
		}},
		{"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": map[string]any{
			"name": "tentacle_send_message",
			"arguments": map[string]any{
				"to":   sessB,
				"body": "Hello from MCP",
			},
		}},
		{"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": map[string]any{
			"name": "tentacle_publish_handoff",
			"arguments": map[string]any{
				"goal":            "MCP Handoff",
				"nextInstruction": "Continue via MCP",
			},
		}},
	}
	var inBuf bytes.Buffer
	for _, r := range reqs {
		b, _ := json.Marshal(r)
		inBuf.Write(b)
		inBuf.WriteByte('\n')
	}
	var outBuf bytes.Buffer
	if err := serveMCPStdio(clientA, &inBuf, &outBuf); err != nil {
		t.Fatalf("serveMCPStdio: %v", err)
	}

	lines := strings.Split(strings.TrimSpace(outBuf.String()), "\n")
	if len(lines) != 5 {
		t.Fatalf("expected 5 MCP responses, got %d: %s", len(lines), outBuf.String())
	}

	var listResp mcpResponse
	if err := json.Unmarshal([]byte(lines[1]), &listResp); err != nil {
		t.Fatalf("parse tools/list: %v", err)
	}
	tools := listResp.Result.(map[string]any)["tools"].([]any)
	if len(tools) != 14 {
		t.Fatalf("expected 14 MCP tools, got %d", len(tools))
	}

	// Verify Tab B received the MCP message.
	msgs := h.listTabMessages(sessB, true)
	if len(msgs) != 1 || msgs[0].Body != "Hello from MCP" {
		t.Fatalf("expected Tab B to have MCP message, got %+v", msgs)
	}
}
