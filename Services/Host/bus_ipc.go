package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/coder/websocket"
)

type peerCredListener struct {
	net.Listener
}

func (l *peerCredListener) Accept() (net.Conn, error) {
	for {
		conn, err := l.Listener.Accept()
		if err != nil {
			return nil, err
		}
		if err := verifyIPCPeerUID(conn); err != nil {
			_ = conn.Close()
			continue
		}
		return conn, nil
	}
}

func (h *Host) startRelayIPC() error {
	if h.bus == nil {
		return nil
	}
	sockDir := privateSocketDirectory(h.dir)
	if err := os.MkdirAll(sockDir, 0o700); err != nil {
		return err
	}
	if err := os.Chmod(sockDir, 0o700); err != nil {
		return err
	}
	sockPath := filepath.Join(sockDir, "ipc.sock")
	_ = os.Remove(sockPath)

	rawLn, err := net.Listen("unix", sockPath)
	if err != nil {
		return fmt.Errorf("listen relay ipc socket: %w", err)
	}
	if err := os.Chmod(sockPath, 0o600); err != nil {
		_ = rawLn.Close()
		_ = os.Remove(sockPath)
		return err
	}

	binDir := h.ensureRelayBinDir()
	_ = h.ensureClaudeHookSettingsFile()
	_ = h.ensureClaudeMCPConfigFile()

	ln := &peerCredListener{Listener: rawLn}
	srv := &http.Server{
		Handler:           http.HandlerFunc(h.serveIPC),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       60 * time.Second,
		MaxHeaderBytes:    16 * 1024,
	}

	h.bus.mu.Lock()
	h.bus.ipcSocketPath = sockPath
	h.bus.ipcBinDir = binDir
	h.bus.ipcListener = ln
	h.bus.ipcServer = srv
	h.bus.mu.Unlock()

	go func() {
		_ = srv.Serve(ln)
	}()
	return nil
}

func (h *Host) stopRelayIPC() {
	if h.bus == nil {
		return
	}
	h.bus.mu.Lock()
	srv := h.bus.ipcServer
	ln := h.bus.ipcListener
	sockPath := h.bus.ipcSocketPath
	h.bus.ipcServer = nil
	h.bus.ipcListener = nil
	h.bus.ipcSocketPath = ""
	subs := make([]*busSubscriber, 0, len(h.bus.subscribers))
	for id, sub := range h.bus.subscribers {
		sub.closed.Store(true)
		subs = append(subs, sub)
		delete(h.bus.subscribers, id)
	}
	h.bus.mu.Unlock()

	for _, sub := range subs {
		close(sub.ch)
	}
	if srv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		_ = srv.Shutdown(ctx)
		cancel()
	}
	if ln != nil {
		_ = ln.Close()
	}
	if sockPath != "" {
		_ = os.Remove(sockPath)
	}
}

func (h *Host) ensureRelayBinDir() string {
	exe, err := os.Executable()
	if err != nil || exe == "" {
		return ""
	}
	binDir := filepath.Join(h.dir, "bin")
	if err := os.MkdirAll(binDir, 0o700); err != nil {
		return ""
	}
	cli := filepath.Join(binDir, "tentacle")
	if dest, err := os.Readlink(cli); err == nil && dest != exe && filepath.Base(dest) == "tentacle-host" {
		_ = os.Remove(cli)
	}
	_ = os.Symlink(exe, cli)
	linkPath := filepath.Join(binDir, "tt")
	_ = os.Remove(linkPath)
	if err := os.Symlink(exe, linkPath); err != nil {
		return ""
	}
	return binDir
}

func (h *Host) serveIPC(w http.ResponseWriter, r *http.Request) {
	if h.closed.Load() {
		fail(w, 503, "HOST_OFFLINE", "Host shutting down")
		return
	}
	settings := h.relaySettings()
	if settings.Policy == relayPolicyOff {
		fail(w, 403, "RELAY_DISABLED", "Cross-tab relay is disabled")
		return
	}
	header := r.Header.Get("Authorization")
	if !strings.HasPrefix(header, "Bearer ") {
		fail(w, 401, "UNAUTHORIZED", "Missing session IPC token")
		return
	}
	callerSessionID, ok := h.authenticateIPCToken(strings.TrimPrefix(header, "Bearer "))
	if !ok || callerSessionID == "" {
		fail(w, 401, "UNAUTHORIZED", "Invalid session IPC token")
		return
	}
	wsID := h.sessionWorkspaceID(callerSessionID)

	path := r.URL.Path
	switch {
	case r.Method == "GET" && path == "/ipc/v1/tabs":
		tabs := h.listWorkspaceTabs(wsID, false)
		writeJSON(w, 200, map[string]any{
			"selfSessionId": callerSessionID,
			"workspaceId":   wsID,
			"tabs":          tabs,
		})

	case r.Method == "PUT" && path == "/ipc/v1/alias":
		var req struct {
			Alias string `json:"alias"`
		}
		if !decode(w, r, &req) {
			return
		}
		alias, err := h.setSessionAlias(callerSessionID, req.Alias)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"sessionId": callerSessionID, "alias": alias})

	case r.Method == "POST" && path == "/ipc/v1/hooks/event":
		h.handleIPCHookEvent(w, r, callerSessionID)

	case r.Method == "POST" && path == "/ipc/v1/signal":
		h.handleIPCSignal(w, r, callerSessionID)

	case r.Method == "GET" && path == "/ipc/v1/handoffs":
		mine := r.URL.Query().Get("mine") == "1"
		status := strings.TrimSpace(r.URL.Query().Get("status"))
		filterSession := ""
		if mine {
			filterSession = callerSessionID
		}
		list := h.listHandoffs(wsID, filterSession, status)
		writeJSON(w, 200, map[string]any{"handoffs": list})

	case r.Method == "POST" && path == "/ipc/v1/handoffs":
		var req CreateHandoffRequest
		if !decode(w, r, &req) {
			return
		}
		req.SourceSessionID = callerSessionID
		if req.CreatedBy == "" {
			req.CreatedBy = "ipc"
		}
		// Resolve target alias/title if specified.
		if req.TargetMode != "new_session" && req.TargetSessionID != "" {
			resolved, err := h.resolveSessionTarget(wsID, req.TargetSessionID)
			if err != nil {
				fail(w, 404, "SESSION_NOT_FOUND", err.Error())
				return
			}
			req.TargetSessionID = resolved.SessionID
		}
		packet, err := h.createHandoff(req)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 201, map[string]any{"handoff": packet})

	case strings.HasPrefix(path, "/ipc/v1/handoffs/"):
		parts := strings.Split(strings.TrimPrefix(path, "/ipc/v1/handoffs/"), "/")
		handoffID := parts[0]
		if !h.handoffVisibleToWorkspace(handoffID, wsID) {
			fail(w, 404, "NOT_FOUND", "Handoff not found in workspace")
			return
		}
		if len(parts) == 1 && r.Method == "GET" {
			include := strings.TrimSpace(r.URL.Query().Get("include"))
			resp, err := h.getHandoffDetail(handoffID, include)
			if err != nil {
				fail(w, 404, "NOT_FOUND", err.Error())
				return
			}
			writeJSON(w, 200, resp)
			return
		}
		if len(parts) == 2 && r.Method == "POST" {
			switch parts[1] {
			case "claim":
				packet, err := h.claimHandoff(handoffID, callerSessionID)
				if err != nil {
					statusCode := 409
					if errors.Is(err, errHandoffNotFound) {
						statusCode = 404
					}
					fail(w, statusCode, "HANDOFF_CONFLICT", err.Error())
					return
				}
				writeJSON(w, 200, map[string]any{"handoff": packet})
				return
			case "complete", "fail", "cancel":
				var req struct {
					Summary string `json:"summary"`
					Reason  string `json:"reason"`
				}
				if r.ContentLength != 0 {
					if !decode(w, r, &req) {
						return
					}
				}
				packet, err := h.updateHandoffStatus(handoffID, parts[1], callerSessionID, req.Summary, req.Reason)
				if err != nil {
					fail(w, 409, "HANDOFF_CONFLICT", err.Error())
					return
				}
				writeJSON(w, 200, map[string]any{"handoff": packet})
				return
			}
		}
		fail(w, 404, "NOT_FOUND", "Unknown handoff IPC route")

	case r.Method == "GET" && path == "/ipc/v1/messages":
		unacked := r.URL.Query().Get("unacked") != "0"
		msgs := h.listTabMessages(callerSessionID, unacked)
		writeJSON(w, 200, map[string]any{"messages": msgs})

	case r.Method == "POST" && path == "/ipc/v1/messages":
		var req struct {
			To        string `json:"to"`
			Kind      string `json:"kind"`
			Body      string `json:"body"`
			HandoffID string `json:"handoffId"`
			ReplyTo   string `json:"replyTo"`
		}
		if !decode(w, r, &req) {
			return
		}
		resolved, err := h.resolveSessionTarget(wsID, req.To)
		if err != nil {
			fail(w, 404, "SESSION_NOT_FOUND", err.Error())
			return
		}
		msg, err := h.sendTabMessage(callerSessionID, resolved.SessionID, req.Kind, req.Body, req.HandoffID, req.ReplyTo)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 201, map[string]any{"message": msg})

	case strings.HasPrefix(path, "/ipc/v1/messages/") && strings.HasSuffix(path, "/ack") && r.Method == "POST":
		msgID := strings.TrimSuffix(strings.TrimPrefix(path, "/ipc/v1/messages/"), "/ack")
		msg, ok := h.ackTabMessage(callerSessionID, msgID)
		if !ok {
			fail(w, 404, "NOT_FOUND", "Message not found")
			return
		}
		writeJSON(w, 200, map[string]any{"message": msg})

	case r.Method == "GET" && path == "/ipc/v1/events":
		h.serveIPCEvents(w, r, wsID, callerSessionID)

	case r.Method == "GET" && path == "/ipc/v1/runs":
		runs := h.listAgentRuns(wsID, strings.TrimSpace(r.URL.Query().Get("status")))
		runID, nodeID := h.findRunForSession(callerSessionID)
		writeJSON(w, 200, map[string]any{"selfRunId": runID, "selfNodeId": nodeID, "runs": runs})

	case r.Method == "POST" && path == "/ipc/v1/runs/spawn":
		var req SpawnRunNodeRequest
		if !decode(w, r, &req) {
			return
		}
		runID, selfNodeID := h.findRunForSession(callerSessionID)
		if runID == "" {
			// Lazily create a fanout Run anchored on callerSessionID so any session can spawn workers seamlessly!
			h.mu.Lock()
			src := h.db.Sessions[callerSessionID]
			var cwd, title, agent string
			if src != nil {
				cwd = src.Cwd
				title = src.Title
				agent = src.Agent
				if agent == "" {
					agent = src.LastAgent
				}
			}
			h.mu.Unlock()
			now := time.Now().UTC().Format(time.RFC3339Nano)
			newRunID := "run_" + strings.ReplaceAll(newID(), "-", "")[:12]
			leadNode := RunNode{
				ID:                "lead",
				Role:              "coordinator",
				Title:             title,
				AgentPreset:       normalizePresetName(agent),
				PermissionProfile: permissionProfileFullAccess,
				SessionID:         callerSessionID,
				Status:            nodeStatusRunning,
				UpdatedAt:         now,
			}
			run := &AgentRun{
				ID:          newRunID,
				WorkspaceID: wsID,
				Title:       title,
				Topology:    "fanout",
				Status:      runStatusRunning,
				Goal:        req.Prompt,
				Cwd:         cwd,
				BaseBranch:  resolveGitBranch(cwd),
				BaseCommit:  resolveGitHeadShort(cwd),
				Nodes:       []RunNode{leadNode},
				Edges:       []RunEdge{},
				CreatedAt:   now,
				UpdatedAt:   now,
			}
			h.mu.Lock()
			if s := h.db.Sessions[callerSessionID]; s != nil {
				s.RunID = newRunID
				s.NodeID = "lead"
				s.Role = "coordinator"
				_ = h.saveLocked()
			}
			h.mu.Unlock()
			h.bus.mu.Lock()
			h.bus.runs[newRunID] = run
			h.ensureBoardLocked(newRunID)
			h.persistRunLocked(run)
			h.bus.mu.Unlock()
			runID = newRunID
			selfNodeID = "lead"
		}
		if req.ParentNodeID == "" {
			req.ParentNodeID = selfNodeID
		}
		run, node, err := h.spawnNodeInRun(r.Context(), runID, req)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 201, map[string]any{"run": run, "node": node})

	case strings.HasPrefix(path, "/ipc/v1/runs/") && r.Method == "GET":
		targetRunID := strings.TrimPrefix(path, "/ipc/v1/runs/")
		run, ok := h.getAgentRun(targetRunID)
		if !ok || (wsID != "" && run.WorkspaceID != "" && run.WorkspaceID != wsID) {
			fail(w, 404, "NOT_FOUND", "Run not found")
			return
		}
		board, _ := h.getRunBlackboard(targetRunID)
		writeJSON(w, 200, map[string]any{"run": run, "board": board})

	case path == "/ipc/v1/board" && (r.Method == "GET" || r.Method == "PUT"):
		runID := strings.TrimSpace(r.URL.Query().Get("runId"))
		selfRunID, selfNodeID := h.findRunForSession(callerSessionID)
		if runID == "" {
			runID = selfRunID
		}
		if runID == "" {
			fail(w, 404, "NOT_FOUND", "Current session is not attached to a multi-agent run")
			return
		}
		if r.Method == "GET" {
			board, err := h.getRunBlackboard(runID)
			if err != nil {
				fail(w, 404, "NOT_FOUND", err.Error())
				return
			}
			writeJSON(w, 200, map[string]any{"board": board})
			return
		}
		var req UpdateBlackboardRequest
		if !decode(w, r, &req) {
			return
		}
		board, err := h.updateRunBlackboard(runID, callerSessionID, selfNodeID, req)
		if err != nil {
			if errors.Is(err, errBoardRevisionConflict) {
				fail(w, 409, "REVISION_CONFLICT", err.Error())
				return
			}
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"board": board})

	case r.Method == "POST" && path == "/ipc/v1/ask":
		var req CreateAttentionRequest
		if !decode(w, r, &req) {
			return
		}
		req.SessionID = callerSessionID
		req.WorkspaceID = wsID
		if req.Kind == "" {
			req.Kind = "question"
		}
		item, err := h.createAttentionItem(req)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 201, map[string]any{"item": item})

	case strings.HasPrefix(path, "/ipc/v1/attention/") && r.Method == "GET":
		attID := strings.TrimPrefix(path, "/ipc/v1/attention/")
		item, ok := h.getAttentionItem(attID)
		if !ok {
			fail(w, 404, "NOT_FOUND", "Attention item not found")
			return
		}
		writeJSON(w, 200, map[string]any{"item": item})

	case strings.HasPrefix(path, "/ipc/v1/diff/") && r.Method == "GET":
		targetRef := strings.TrimPrefix(path, "/ipc/v1/diff/")
		resolved, err := h.resolveSessionTarget(wsID, targetRef)
		if err != nil {
			fail(w, 404, "SESSION_NOT_FOUND", err.Error())
			return
		}
		// Prefer worktree diff if target session is bound to an active worktree.
		h.mu.Lock()
		ts := h.db.Sessions[resolved.SessionID]
		wtID := ""
		if ts != nil {
			wtID = ts.WorktreeID
		}
		h.mu.Unlock()
		if wtID != "" {
			if wt := h.getWorktreeSnapshot(wtID); wt != nil {
				if diff, err := h.collectWorktreeDiff(r.Context(), *wt); err == nil {
					writeJSON(w, 200, diff)
					return
				}
			}
		}
		info, siblings, ok := h.snapshotSessionWithSiblings(resolved.SessionID)
		if !ok {
			fail(w, 404, "SESSION_NOT_FOUND", "Target session unavailable")
			return
		}
		writeJSON(w, 200, h.collectSessionDiff(r.Context(), info, siblings))

	case r.Method == "POST" && path == "/ipc/v1/verdict":
		var req struct {
			RunID    string   `json:"runId,omitempty"`
			Verdict  string   `json:"verdict"`
			Summary  string   `json:"summary,omitempty"`
			Findings []string `json:"findings,omitempty"`
		}
		if !decode(w, r, &req) {
			return
		}
		runID := strings.TrimSpace(req.RunID)
		if runID == "" {
			runID, _ = h.findRunForSession(callerSessionID)
		}
		if runID == "" {
			fail(w, 404, "NOT_FOUND", "Current session is not attached to a multi-agent run")
			return
		}
		run, err := h.submitNodeVerdict(runID, callerSessionID, req.Verdict, req.Summary, req.Findings)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"run": run})

	default:
		fail(w, 404, "NOT_FOUND", "Unknown IPC route")
	}
}

func (h *Host) serveIPCEvents(w http.ResponseWriter, r *http.Request, workspaceID, callerSessionID string) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		fail(w, 500, "UNKNOWN_RESULT", "Streaming unsupported")
		return
	}
	scopeSession := ""
	if r.URL.Query().Get("scope") == "self" {
		scopeSession = callerSessionID
	}
	fromRef := strings.TrimSpace(r.URL.Query().Get("from"))
	fromSessionID := ""
	if fromRef != "" {
		if resolved, err := h.resolveSessionTarget(workspaceID, fromRef); err == nil {
			fromSessionID = resolved.SessionID
		} else {
			fromSessionID = fromRef
		}
	}

	sub, unsub, err := h.subscribeBusEvents(workspaceID, scopeSession, fromSessionID)
	if err != nil {
		fail(w, 429, "RESOURCE_EXHAUSTED", err.Error())
		return
	}
	defer unsub()

	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(200)
	flusher.Flush()

	enc := json.NewEncoder(w)
	keepalive := time.NewTicker(15 * time.Second)
	defer keepalive.Stop()

	for {
		select {
		case <-r.Context().Done():
			return
		case <-keepalive.C:
			if err := enc.Encode(BusEvent{Type: "ping", Timestamp: time.Now().UTC().Format(time.RFC3339Nano)}); err != nil {
				return
			}
			flusher.Flush()
		case ev, open := <-sub.ch:
			if !open {
				return
			}
			if fromSessionID != "" && ev.SessionID != "" && ev.SessionID != fromSessionID {
				// Also allow handoff events whose payload source matches fromSessionID.
				if !eventMatchesSource(ev, fromSessionID) {
					continue
				}
			}
			if err := enc.Encode(ev); err != nil {
				return
			}
			flusher.Flush()
		}
	}
}

func eventMatchesSource(ev BusEvent, sourceSessionID string) bool {
	if hp, ok := ev.Payload.(HandoffPacket); ok {
		return hp.Source.SessionID == sourceSessionID
	}
	if hp, ok := ev.Payload.(*HandoffPacket); ok && hp != nil {
		return hp.Source.SessionID == sourceSessionID
	}
	if msg, ok := ev.Payload.(TabMessage); ok {
		return msg.FromSessionID == sourceSessionID
	}
	return false
}

// busEventsWS streams Host-level relay/bus events to macOS/iOS clients over WebSocket.
func (h *Host) busEventsWS(w http.ResponseWriter, r *http.Request) {
	conn, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer conn.CloseNow()

	wsID := strings.TrimSpace(r.URL.Query().Get("workspaceId"))
	sub, unsub, err := h.subscribeBusEvents(wsID, "", "")
	if err != nil {
		_ = conn.Close(websocket.StatusTryAgainLater, err.Error())
		return
	}
	defer unsub()

	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()

	// Drain client frames so close/pong are handled cleanly.
	go func() {
		defer cancel()
		for {
			if _, _, err := conn.Read(ctx); err != nil {
				return
			}
		}
	}()

	// Send an initial ready snapshot frame with current handoffs, tabs, runs, attention, and worktrees.
	ready := map[string]any{
		"type":      "bus.ready",
		"timestamp": time.Now().UTC().Format(time.RFC3339Nano),
		"settings":  h.relaySettings(),
		"tabs":      h.listWorkspaceTabs(wsID, wsID == ""),
		"handoffs":  h.listHandoffs(wsID, "", ""),
		"runs":      h.listAgentRuns(wsID, ""),
		"attention": h.listAttentionItems("", wsID, ""),
		"worktrees": h.listWorktrees(r.Context(), "", "", true),
	}
	if wsID == "" {
		ready["seq"] = sub.cursor
	}
	if data, err := json.Marshal(ready); err == nil {
		wctx, wcancel := context.WithTimeout(ctx, 5*time.Second)
		err = conn.Write(wctx, websocket.MessageText, data)
		wcancel()
		if err != nil {
			return
		}
	}

	pingTicker := time.NewTicker(20 * time.Second)
	defer pingTicker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-sub.overflow:
			// Force a fresh ready snapshot, even if the dropped event was the last one.
			_ = conn.Close(websocket.StatusTryAgainLater, "snapshot required")
			return
		case <-pingTicker.C:
			pctx, pcancel := context.WithTimeout(ctx, 5*time.Second)
			err := conn.Ping(pctx)
			pcancel()
			if err != nil {
				return
			}
		case ev, open := <-sub.ch:
			if !open {
				return
			}
			data, err := json.Marshal(ev)
			if err != nil {
				continue
			}
			wctx, wcancel := context.WithTimeout(ctx, 5*time.Second)
			err = conn.Write(wctx, websocket.MessageText, data)
			wcancel()
			if err != nil {
				return
			}
		}
	}
}
