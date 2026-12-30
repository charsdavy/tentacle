package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/url"
	"os"
	"strings"
	"time"
)

type mcpRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

type mcpResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Result  any             `json:"result,omitempty"`
	Error   *mcpError       `json:"error,omitempty"`
}

type mcpError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

// runMCPStdio runs a zero-dependency JSON-RPC 2.0 MCP server over stdin/stdout
// exposing Tentacle's cross-tab communication and handoff relay tools to Agents.
func runMCPStdio(_ []string) error {
	client, err := newRelayIPCClientFromEnv()
	if err != nil {
		return err
	}
	return serveMCPStdio(client, os.Stdin, os.Stdout)
}

func serveMCPStdio(client *relayIPCClient, in io.Reader, out io.Writer) error {
	scanner := bufio.NewScanner(in)
	scanner.Buffer(make([]byte, 64*1024), 4<<20)
	enc := json.NewEncoder(out)

	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" {
			continue
		}
		var req mcpRequest
		if err := json.Unmarshal([]byte(line), &req); err != nil {
			_ = enc.Encode(mcpResponse{
				JSONRPC: "2.0",
				Error:   &mcpError{Code: -32700, Message: "parse error"},
			})
			continue
		}
		// Notifications have no ID and expect no response.
		if len(req.ID) == 0 || string(req.ID) == "null" {
			continue
		}
		resp := handleMCPRequest(client, req)
		if err := enc.Encode(resp); err != nil {
			return err
		}
	}
	return scanner.Err()
}

func handleMCPRequest(client *relayIPCClient, req mcpRequest) mcpResponse {
	switch req.Method {
	case "initialize":
		return mcpResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Result: map[string]any{
				"protocolVersion": "2024-11-05",
				"capabilities": map[string]any{
					"tools": map[string]any{},
				},
				"serverInfo": map[string]any{
					"name":    "tentacle-relay",
					"version": "1.0.0",
				},
			},
		}
	case "ping":
		return mcpResponse{JSONRPC: "2.0", ID: req.ID, Result: map[string]any{}}
	case "tools/list":
		return mcpResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Result:  map[string]any{"tools": mcpToolDefinitions()},
		}
	case "tools/call":
		var params struct {
			Name      string         `json:"name"`
			Arguments map[string]any `json:"arguments"`
		}
		if err := json.Unmarshal(req.Params, &params); err != nil {
			return mcpResponse{JSONRPC: "2.0", ID: req.ID, Error: &mcpError{Code: -32602, Message: "invalid tool call params"}}
		}
		text, isErr := executeMCPTool(client, params.Name, params.Arguments)
		return mcpResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Result: map[string]any{
				"content": []map[string]any{
					{"type": "text", "text": text},
				},
				"isError": isErr,
			},
		}
	default:
		return mcpResponse{
			JSONRPC: "2.0",
			ID:      req.ID,
			Error:   &mcpError{Code: -32601, Message: "method not found: " + req.Method},
		}
	}
}

func mcpToolDefinitions() []map[string]any {
	return []map[string]any{
		{
			"name":        "tentacle_list_tabs",
			"description": "List sibling terminal tabs in the current Tentacle workspace along with their running agent, activity state, and alias.",
			"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
		},
		{
			"name":        "tentacle_publish_handoff",
			"description": "Publish a structured task handoff packet from the current tab (auto-collecting git diff and transcript digest) and deliver it to an existing tab or spawn a new agent tab.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"goal":            map[string]any{"type": "string", "description": "Overall task goal"},
					"summary":         map[string]any{"type": "string", "description": "Summary of completed work"},
					"nextInstruction": map[string]any{"type": "string", "description": "Concrete next steps for the receiving tab"},
					"decisions":       map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
					"remainingSteps":  map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
					"targetTab":       map[string]any{"type": "string", "description": "Existing target tab session ID, @alias, or title"},
					"spawnPreset":     map[string]any{"type": "string", "description": "Spawn a new tab with preset: claude, codex, agy, grok, or terminal"},
					"targetTitle":     map[string]any{"type": "string", "description": "Optional title for spawned tab"},
					"triggerMode":     map[string]any{"type": "string", "enum": []string{"immediate", "on_source_idle"}},
				},
				"required": []string{"goal"},
			},
		},
		{
			"name":        "tentacle_wait_for_handoff",
			"description": "Wait for a published handoff packet in the current workspace (optionally filtered by source tab), claim it atomically, and return its brief.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"fromTab":        map[string]any{"type": "string", "description": "Optional source tab ID, @alias, or title"},
					"timeoutSeconds": map[string]any{"type": "integer", "description": "Wait timeout in seconds (default 600)"},
				},
			},
		},
		{
			"name":        "tentacle_inspect_handoff",
			"description": "Inspect evidence artifacts of a handoff packet on demand (brief, diff, transcript, tail, or all).",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"handoffId": map[string]any{"type": "string"},
					"section":   map[string]any{"type": "string", "enum": []string{"brief", "diff", "transcript", "tail", "all"}},
				},
				"required": []string{"handoffId"},
			},
		},
		{
			"name":        "tentacle_complete_handoff",
			"description": "Mark a claimed/running handoff packet as completed with a summary.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"handoffId": map[string]any{"type": "string"},
					"summary":   map[string]any{"type": "string"},
				},
				"required": []string{"handoffId"},
			},
		},
		{
			"name":        "tentacle_send_message",
			"description": "Send a message to another terminal tab in the same workspace.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"to":      map[string]any{"type": "string", "description": "Target tab ID, @alias, or title"},
					"body":    map[string]any{"type": "string"},
					"kind":    map[string]any{"type": "string", "enum": []string{"text", "question", "reply", "signal"}},
					"replyTo": map[string]any{"type": "string"},
				},
				"required": []string{"to", "body"},
			},
		},
		{
			"name":        "tentacle_read_messages",
			"description": "Read unread messages from the current tab's mailbox (optionally waiting for one to arrive).",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"wait":           map[string]any{"type": "boolean"},
					"ack":            map[string]any{"type": "boolean"},
					"timeoutSeconds": map[string]any{"type": "integer"},
				},
			},
		},
		{
			"name":        "tentacle_spawn_worker",
			"description": "Spawn a collaborating agent worker node in the current multi-agent run (optionally isolated in its own Git worktree with auto-allocated port).",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"id":                map[string]any{"type": "string", "description": "Optional node ID (e.g. backend-worker, reviewer)"},
					"role":              map[string]any{"type": "string", "enum": []string{"worker", "reviewer", "tester", "contender"}},
					"title":             map[string]any{"type": "string"},
					"agentPreset":       map[string]any{"type": "string", "enum": []string{"claude", "codex", "agy", "grok", "terminal"}},
					"permissionProfile": map[string]any{"type": "string", "enum": []string{"readonly", "worktree_auto", "full_access"}},
					"useWorktree":       map[string]any{"type": "boolean", "description": "Isolate this worker in a dedicated Git worktree and branch"},
					"prompt":            map[string]any{"type": "string", "description": "Initial task instruction for the spawned agent"},
				},
				"required": []string{"agentPreset", "prompt"},
			},
		},
		{
			"name":        "tentacle_wait_nodes",
			"description": "Wait for one or more nodes in the current run to finish (mode: all or any) and return their summaries and worktree info.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"nodeIds":        map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
					"mode":           map[string]any{"type": "string", "enum": []string{"all", "any"}},
					"timeoutSeconds": map[string]any{"type": "integer"},
				},
			},
		},
		{
			"name":        "tentacle_board_read",
			"description": "Read the shared blackboard (tasks, notes, artifacts, and revision) of the current multi-agent run.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"runId": map[string]any{"type": "string"},
				},
			},
		},
		{
			"name":        "tentacle_board_write",
			"description": "Atomically update tasks, shared notes, or artifacts on the current run's shared blackboard (supports expectedRevision CAS).",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"runId":            map[string]any{"type": "string"},
					"expectedRevision": map[string]any{"type": "integer"},
					"upsertTasks":      map[string]any{"type": "array", "items": map[string]any{"type": "object"}},
					"setNotes":         map[string]any{"type": "object"},
					"deleteNotes":      map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
					"addArtifacts":     map[string]any{"type": "array", "items": map[string]any{"type": "object"}},
				},
			},
		},
		{
			"name":        "tentacle_ask_human",
			"description": "Ask the human user a structured decision question (surfaced immediately in Mac & iOS Attention Inbox) and optionally wait for their reply.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"title":          map[string]any{"type": "string"},
					"body":           map[string]any{"type": "string"},
					"options":        map[string]any{"type": "array", "items": map[string]any{"type": "object"}},
					"wait":           map[string]any{"type": "boolean"},
					"timeoutSeconds": map[string]any{"type": "integer"},
				},
				"required": []string{"title"},
			},
		},
		{
			"name":        "tentacle_get_sibling_diff",
			"description": "Inspect the git diff (session-attributed or worktree diff) of a sibling tab in the same workspace.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"targetTab": map[string]any{"type": "string", "description": "Sibling tab session ID, @alias, or title"},
				},
				"required": []string{"targetTab"},
			},
		},
		{
			"name":        "tentacle_submit_verdict",
			"description": "Submit a structured code review verdict (approve, request_changes, or blocked) to drive the Review Loop state machine.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"runId":    map[string]any{"type": "string"},
					"verdict":  map[string]any{"type": "string", "enum": []string{"approve", "request_changes", "blocked"}},
					"summary":  map[string]any{"type": "string"},
					"findings": map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
				},
				"required": []string{"verdict"},
			},
		},
	}
}

func executeMCPTool(client *relayIPCClient, name string, args map[string]any) (string, bool) {
	strArg := func(k string) string {
		if v, ok := args[k].(string); ok {
			return strings.TrimSpace(v)
		}
		return ""
	}
	boolArg := func(k string) bool {
		if v, ok := args[k].(bool); ok {
			return v
		}
		return false
	}
	intArg := func(k string, def int) int {
		if v, ok := args[k].(float64); ok && int(v) > 0 {
			return int(v)
		}
		return def
	}
	strSliceArg := func(k string) []string {
		raw, ok := args[k].([]any)
		if !ok {
			return nil
		}
		out := make([]string, 0, len(raw))
		for _, item := range raw {
			if s, ok := item.(string); ok && strings.TrimSpace(s) != "" {
				out = append(out, strings.TrimSpace(s))
			}
		}
		return out
	}

	switch name {
	case "tentacle_list_tabs":
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		var resp map[string]any
		if err := client.doJSON(ctx, "GET", "/ipc/v1/tabs", nil, &resp); err != nil {
			return err.Error(), true
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		return string(b), false

	case "tentacle_publish_handoff":
		req := CreateHandoffRequest{
			CreatedBy:       "mcp",
			Goal:            strArg("goal"),
			Summary:         strArg("summary"),
			NextInstruction: strArg("nextInstruction"),
			Decisions:       strSliceArg("decisions"),
			RemainingSteps:  strSliceArg("remainingSteps"),
			TargetTitle:     strArg("targetTitle"),
			TriggerMode:     strArg("triggerMode"),
		}
		if preset := strArg("spawnPreset"); preset != "" {
			req.TargetMode = "new_session"
			req.TargetPreset = preset
		} else if target := strArg("targetTab"); target != "" {
			req.TargetMode = "existing_session"
			req.TargetSessionID = target
		} else {
			req.TargetMode = "any_waiter"
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		var resp map[string]any
		if err := client.doJSON(ctx, "POST", "/ipc/v1/handoffs", req, &resp); err != nil {
			return err.Error(), true
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		return string(b), false

	case "tentacle_wait_for_handoff":
		timeout := time.Duration(intArg("timeoutSeconds", 600)) * time.Second
		var buf bytes.Buffer
		if err := waitForHandoff(client, strArg("fromTab"), true, timeout, "markdown", &buf); err != nil {
			return err.Error(), true
		}
		return buf.String(), false

	case "tentacle_inspect_handoff":
		id := strArg("handoffId")
		section := strArg("section")
		if section == "" {
			section = "brief"
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		var detail HandoffDetailResponse
		if err := client.doJSON(ctx, "GET", "/ipc/v1/handoffs/"+url.PathEscape(id)+"?include="+url.QueryEscape(section), nil, &detail); err != nil {
			return err.Error(), true
		}
		switch section {
		case "brief":
			return detail.Brief, false
		case "diff":
			return detail.Diff, false
		case "transcript":
			return detail.TranscriptDigest, false
		case "tail":
			return detail.TerminalTail, false
		default:
			b, _ := json.MarshalIndent(detail, "", "  ")
			return string(b), false
		}

	case "tentacle_complete_handoff":
		id := strArg("handoffId")
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		var resp map[string]any
		if err := client.doJSON(ctx, "POST", "/ipc/v1/handoffs/"+url.PathEscape(id)+"/complete", map[string]string{
			"summary": strArg("summary"),
		}, &resp); err != nil {
			return err.Error(), true
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		return string(b), false

	case "tentacle_send_message":
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		var resp map[string]any
		if err := client.doJSON(ctx, "POST", "/ipc/v1/messages", map[string]string{
			"to":      strArg("to"),
			"body":    strArg("body"),
			"kind":    strArg("kind"),
			"replyTo": strArg("replyTo"),
		}, &resp); err != nil {
			return err.Error(), true
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		return string(b), false

	case "tentacle_read_messages":
		timeout := time.Duration(intArg("timeoutSeconds", 60)) * time.Second
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		var resp struct {
			Messages []TabMessage `json:"messages"`
		}
		if err := client.doJSON(ctx, "GET", "/ipc/v1/messages", nil, &resp); err != nil {
			return err.Error(), true
		}
		if len(resp.Messages) == 0 && boolArg("wait") {
			_ = client.streamEvents(ctx, url.Values{"scope": {"self"}}, func(ev BusEvent) bool {
				return ev.Type == "message.received"
			})
			_ = client.doJSON(ctx, "GET", "/ipc/v1/messages", nil, &resp)
		}
		if boolArg("ack") {
			for _, m := range resp.Messages {
				if m.AckedAt == "" {
					_ = client.doJSON(ctx, "POST", "/ipc/v1/messages/"+url.PathEscape(m.ID)+"/ack", nil, nil)
				}
			}
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		return string(b), false

	case "tentacle_spawn_worker":
		req := SpawnRunNodeRequest{
			ID:                strArg("id"),
			Role:              strArg("role"),
			Title:             strArg("title"),
			AgentPreset:       strArg("agentPreset"),
			PermissionProfile: strArg("permissionProfile"),
			UseWorktree:       boolArg("useWorktree"),
			Prompt:            strArg("prompt"),
		}
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		var resp map[string]any
		if err := client.doJSON(ctx, "POST", "/ipc/v1/runs/spawn", req, &resp); err != nil {
			return err.Error(), true
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		return string(b), false

	case "tentacle_wait_nodes":
		timeout := time.Duration(intArg("timeoutSeconds", 600)) * time.Second
		mode := strArg("mode")
		if mode == "" {
			mode = "all"
		}
		nodeIDs := strSliceArg("nodeIds")
		out, err := waitForRunNodes(client, nodeIDs, mode, timeout)
		if err != nil {
			return err.Error(), true
		}
		b, _ := json.MarshalIndent(out, "", "  ")
		return string(b), false

	case "tentacle_board_read":
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		path := "/ipc/v1/board"
		if rid := strArg("runId"); rid != "" {
			path += "?runId=" + url.QueryEscape(rid)
		}
		var resp map[string]any
		if err := client.doJSON(ctx, "GET", path, nil, &resp); err != nil {
			return err.Error(), true
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		return string(b), false

	case "tentacle_board_write":
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		path := "/ipc/v1/board"
		if rid := strArg("runId"); rid != "" {
			path += "?runId=" + url.QueryEscape(rid)
		}
		payloadBytes, _ := json.Marshal(args)
		var req UpdateBlackboardRequest
		_ = json.Unmarshal(payloadBytes, &req)
		var resp map[string]any
		if err := client.doJSON(ctx, "PUT", path, req, &resp); err != nil {
			return err.Error(), true
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		return string(b), false

	case "tentacle_ask_human":
		timeout := time.Duration(intArg("timeoutSeconds", 600)) * time.Second
		waitForReply := true
		if rawWait, exists := args["wait"]; exists {
			if bVal, ok := rawWait.(bool); ok {
				waitForReply = bVal
			}
		}
		payloadBytes, _ := json.Marshal(args)
		var req CreateAttentionRequest
		_ = json.Unmarshal(payloadBytes, &req)
		req.Kind = "question"
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		var created struct {
			Item AttentionItem `json:"item"`
		}
		if err := client.doJSON(ctx, "POST", "/ipc/v1/ask", req, &created); err != nil {
			return err.Error(), true
		}
		if waitForReply {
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
		b, _ := json.MarshalIndent(created, "", "  ")
		return string(b), false

	case "tentacle_get_sibling_diff":
		target := strArg("targetTab")
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		defer cancel()
		var resp sessionDiffResponse
		if err := client.doJSON(ctx, "GET", "/ipc/v1/diff/"+url.PathEscape(target), nil, &resp); err != nil {
			return err.Error(), true
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		return string(b), false

	case "tentacle_submit_verdict":
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		var resp map[string]any
		if err := client.doJSON(ctx, "POST", "/ipc/v1/verdict", map[string]any{
			"runId":    strArg("runId"),
			"verdict":  strArg("verdict"),
			"summary":  strArg("summary"),
			"findings": strSliceArg("findings"),
		}, &resp); err != nil {
			return err.Error(), true
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		return string(b), false

	default:
		return fmt.Sprintf("unknown tool: %s", name), true
	}
}
