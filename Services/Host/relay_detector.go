package main

import (
	"encoding/json"
	"net/http"
	"os"
	"strings"
	"time"
)

const (
	confidenceExplicit  = "explicit"
	confidenceHook      = "hook"
	confidenceObserved  = "observed"
	confidenceHeuristic = "heuristic"
)

func confidenceRank(c string) int {
	switch strings.ToLower(strings.TrimSpace(c)) {
	case confidenceExplicit:
		return 4
	case confidenceHook:
		return 3
	case confidenceObserved:
		return 2
	case confidenceHeuristic:
		return 1
	default:
		return 2
	}
}

type ipcHookEventRequest struct {
	AgentSessionKey      string `json:"agentSessionKey,omitempty"`
	Agent                string `json:"agent"`
	Event                string `json:"event"` // "stop" | "notification" | "turn_complete" | "turn_failed"
	TerminationReason    string `json:"terminationReason,omitempty"`
	FullyIdle            *bool  `json:"fullyIdle,omitempty"`
	TranscriptPath       string `json:"transcriptPath,omitempty"`
	LastAssistantMessage string `json:"lastAssistantMessage,omitempty"`
	Error                string `json:"error,omitempty"`
}

func (h *Host) handleIPCHookEvent(w http.ResponseWriter, r *http.Request, sessionID string) {
	var req ipcHookEventRequest
	if !decode(w, r, &req) {
		return
	}
	now := time.Now()
	agent := normalizePresetName(req.Agent)
	event := strings.ToLower(strings.TrimSpace(req.Event))

	key := req.AgentSessionKey
	if key == "" {
		key = transcriptKey(agent, req.TranscriptPath)
	}
	h.rememberHookResume(sessionID, agent, key)

	// Bind exact transcript path reported by Hook so diff/transcript/handoff immediately use it.
	if req.TranscriptPath != "" {
		if info, err := os.Stat(req.TranscriptPath); err == nil && !info.IsDir() {
			h.bindSessionTranscriptDirect(sessionID, req.TranscriptPath)
		}
	}

	shouldTriggerIdle := false
	nextActivity := activityAgentWaitingInput
	triggerLabel := "hook:" + agent + ":" + event

	switch event {
	case "stop", "turn_complete", "agent-turn-complete":
		// For Antigravity Stop hook, only fire relay when fullyIdle != false and termination is normal.
		if req.FullyIdle != nil && !*req.FullyIdle {
			nextActivity = activityAgentBusy
		} else if req.TerminationReason != "" && req.TerminationReason != "NO_TOOL_CALL" && req.TerminationReason != "TERMINAL_STEP_TYPE" {
			nextActivity = activityAgentWaitingInput
			if req.TerminationReason == "ERROR" {
				triggerLabel = "hook:" + agent + ":error"
			}
		} else {
			shouldTriggerIdle = true
			nextActivity = activityAgentWaitingInput
		}
	case "notification", "waiting_input":
		nextActivity = activityAgentWaitingInput
		shouldTriggerIdle = true
	case "turn_failed", "error":
		nextActivity = activityAgentWaitingInput
	default:
		nextActivity = activityAgentWaitingInput
	}

	h.bus.mu.Lock()
	rec := h.bus.ensureActivityLocked(sessionID)
	prevState := rec.state
	rec.hookActive = true
	rec.lastHookAt = now
	rec.lastHookEvent = event
	if req.LastAssistantMessage != "" {
		rec.lastTurnMessage = req.LastAssistantMessage
	}
	if req.TranscriptPath != "" {
		rec.lastTranscriptPath = req.TranscriptPath
	}
	rec.state = nextActivity
	h.bus.mu.Unlock()

	status := "idle"
	switch event {
	case "turn_failed", "error":
		status = "error"
	case "notification", "waiting_input":
		status = "blocked"
	case "stop", "turn_complete", "agent-turn-complete":
		status = "done"
		if nextActivity == activityAgentBusy {
			status = "working"
		} else if req.TerminationReason == "ERROR" {
			status = "error"
		}
	}
	h.updateProgram(sessionID, "", ProgramActivity{State: status, Source: "hook", App: agent})
	if prevState != nextActivity {
		h.emitActivityChanged(sessionID, nextActivity, true, triggerLabel)
	}

	firedCount := 0
	if shouldTriggerIdle {
		firedCount = h.firePendingHandoffsForSource(sessionID, confidenceHook, triggerLabel)
	}
	writeJSON(w, 200, map[string]any{
		"ok":            true,
		"activity":      nextActivity,
		"firedHandoffs": firedCount,
	})
}

func (h *Host) handleIPCSignal(w http.ResponseWriter, r *http.Request, sessionID string) {
	var req struct {
		Signal  string `json:"signal"` // "done" | "waiting_input" | "busy" | "progress"
		Summary string `json:"summary,omitempty"`
	}
	if !decode(w, r, &req) {
		return
	}
	sig := strings.ToLower(strings.TrimSpace(req.Signal))
	nextState := activityAgentWaitingInput
	fire := false
	switch sig {
	case "done", "idle", "complete":
		nextState = activityAgentWaitingInput
		fire = true
	case "waiting_input":
		nextState = activityAgentWaitingInput
		fire = true
	case "busy", "progress":
		nextState = activityAgentBusy
	default:
		fail(w, 400, "INVALID_REQUEST", "signal must be done, waiting_input, busy, or progress")
		return
	}

	h.bus.mu.Lock()
	rec := h.bus.ensureActivityLocked(sessionID)
	prev := rec.state
	rec.state = nextState
	if req.Summary != "" {
		rec.lastTurnMessage = req.Summary
	}
	if nextState == activityAgentBusy {
		rec.lastBusyAt = time.Now()
	}
	h.bus.mu.Unlock()

	status := "done"
	switch sig {
	case "waiting_input":
		status = "blocked"
	case "idle":
		status = "idle"
	case "busy", "progress":
		status = "working"
	}
	h.updateProgram(sessionID, "", ProgramActivity{State: status, Source: "signal", Message: clampAlertText(req.Summary)})
	if prev != nextState {
		h.emitActivityChanged(sessionID, nextState, false, "signal:"+sig)
	}

	fired := 0
	if fire {
		fired = h.firePendingHandoffsForSource(sessionID, confidenceExplicit, "signal:"+sig)
	}
	writeJSON(w, 200, map[string]any{"ok": true, "activity": nextState, "firedHandoffs": fired})
}

func (h *Host) bindSessionTranscriptDirect(sessionID, path string) {
	if sessionID == "" || path == "" {
		return
	}
	h.diffMu.Lock()
	if h.sessionTranscripts == nil {
		h.sessionTranscripts = map[string]string{}
	}
	if h.transcriptOwners == nil {
		h.transcriptOwners = map[string]string{}
	}
	if prev := h.sessionTranscripts[sessionID]; prev != "" && prev != path {
		delete(h.transcriptOwners, prev)
	}
	h.sessionTranscripts[sessionID] = path
	h.transcriptOwners[path] = sessionID
	h.diffMu.Unlock()
}

func (h *Host) emitActivityChanged(sessionID, state string, hookActive bool, source string) {
	wsID := h.sessionWorkspaceID(sessionID)
	h.publishBusEvent(BusEvent{
		Type:        "session.activity_changed",
		WorkspaceID: wsID,
		SessionID:   sessionID,
		Payload: map[string]any{
			"sessionId":     sessionID,
			"activityState": state,
			"hookActive":    hookActive,
			"source":        source,
		},
	})
}

func (h *Host) isHookSuppressingObservation(sessionID string) bool {
	if h.bus == nil {
		return false
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	rec := h.bus.activity[sessionID]
	return rec != nil && rec.hookActive && !rec.lastHookAt.IsZero() && time.Since(rec.lastHookAt) < hookActiveSuppressWindow
}

// onSessionAlertForRelay handles OSC 9 / OSC 777 / BEL notifications observed by
// terminalStream (Priority 2 Host observation fallback when Hook is not active).
func (h *Host) onSessionAlertForRelay(sessionID, kind, title, body string) {
	if h.bus == nil || sessionID == "" {
		return
	}
	if h.isHookSuppressingObservation(sessionID) {
		return
	}
	now := time.Now()
	h.bus.mu.Lock()
	rec := h.bus.ensureActivityLocked(sessionID)
	prev := rec.state
	rec.lastAlertAt = now
	rec.state = activityAgentWaitingInput
	rec.lastObservedDoneAt = now
	h.bus.mu.Unlock()

	if prev != activityAgentWaitingInput {
		h.emitActivityChanged(sessionID, activityAgentWaitingInput, false, "osc:"+kind)
	}
	go h.firePendingHandoffsForSource(sessionID, confidenceObserved, "osc:"+kind)
}

// onSessionExitedForRelay handles Priority 2 deterministic process exit.
func (h *Host) onSessionExitedForRelay(sessionID string) {
	if h.bus == nil || sessionID == "" {
		return
	}
	h.bus.mu.Lock()
	rec := h.bus.ensureActivityLocked(sessionID)
	prev := rec.state
	rec.state = activityExited
	h.bus.mu.Unlock()

	if prev != activityExited {
		h.emitActivityChanged(sessionID, activityExited, false, "process_exit")
	}
	go h.firePendingHandoffsForSource(sessionID, confidenceObserved, "process_exit")
}

// pollRelayDetectors runs inside Host.pollSessions():
//  1. Updates observed activity state (FgPgid returning to login shell, agent exiting, output quiescence)
//  2. Fires pending_trigger handoffs when observed conditions match
//  3. Retries deferred deliveries (e.g. deferred due to human_typing or alternate_screen)
//  4. Expires timed-out pending_trigger handoffs
func (h *Host) pollRelayDetectors() {
	if h.bus == nil || h.closed.Load() {
		return
	}
	now := time.Now()

	// Snapshot sessions + pids/fgPgids.
	h.mu.Lock()
	sessions := make([]Session, 0, len(h.db.Sessions))
	for _, s := range h.db.Sessions {
		sessions = append(sessions, *s)
	}
	h.mu.Unlock()

	h.ptyMapMu.RLock()
	pids := make(map[string]int, len(sessions))
	fgPgids := make(map[string]int, len(sessions))
	for _, s := range sessions {
		pids[s.ID] = h.sessionPIDs[s.ID]
		fgPgids[s.ID] = h.sessionFgPgids[s.ID]
	}
	h.ptyMapMu.RUnlock()

	h.outputMu.Lock()
	lastOut := make(map[string]time.Time, len(sessions))
	for _, s := range sessions {
		lastOut[s.ID] = h.lastOutputAt[s.ID]
	}
	h.outputMu.Unlock()

	for _, s := range sessions {
		if s.State == "exited" || s.State == "lost" || s.State == "dormant" {
			continue
		}
		if h.isHookSuppressingObservation(s.ID) {
			continue
		}

		pid := pids[s.ID]
		fg := fgPgids[s.ID]
		outAt := lastOut[s.ID]

		var nextState string
		var fireConfidence string
		var fireSource string

		h.bus.mu.Lock()
		rec := h.bus.ensureActivityLocked(s.ID)
		prevState := rec.state
		wasBusy := prevState == activityAgentBusy

		switch {
		case s.Agent == "" && pid > 0 && fg == pid:
			// Foreground process group is back at the login shell.
			nextState = activityIdleShell
			if wasBusy {
				fireConfidence = confidenceObserved
				fireSource = "fg_returned_to_shell"
			}
		case s.Agent != "" && !outAt.IsZero() && now.Sub(outAt) < 4*time.Second:
			// Codex periodically repaints the idle UI after the hook suppression
			// window. A repaint is not a new turn. Only use OSC to veto this
			// heuristic, never to authorize delivery or trigger a handoff.
			if prevState == activityAgentWaitingInput || prevState == activityIdleShell {
				if program := rec.currentProgram(); program != nil && program.Source == "osc7501" && program.State != "working" {
					nextState = prevState
					break
				}
			}
			nextState = activityAgentBusy
			rec.lastBusyAt = now
			// Silence is not proof of a request for input or permission to deliver a handoff.
		case prevState == "":
			nextState = deriveDefaultActivityState(s)
		default:
			nextState = prevState
		}

		if nextState != "" && nextState != prevState {
			rec.state = nextState
		}
		h.bus.mu.Unlock()

		if nextState != "" && nextState != prevState {
			h.emitActivityChanged(s.ID, nextState, false, fireSource)
		}
		if fireConfidence != "" {
			h.firePendingHandoffsForSource(s.ID, fireConfidence, fireSource)
		}
	}

	// Expire timed-out pending_trigger handoffs & retry recoverable deferred deliveries.
	type retryItem struct {
		id     string
		reason string
	}
	var toRetry []retryItem
	var toExpire []string

	h.bus.mu.Lock()
	for _, p := range h.bus.handoffs {
		if p.Status == handoffStatusPendingTrigger && p.Trigger.TimeoutSeconds > 0 {
			if created, err := time.Parse(time.RFC3339Nano, p.CreatedAt); err == nil {
				if now.Sub(created) > time.Duration(p.Trigger.TimeoutSeconds)*time.Second {
					toExpire = append(toExpire, p.ID)
				}
			}
		}
		if p.Status == handoffStatusPublished &&
			(p.Delivery.DeferredReason == "human_typing" || p.Delivery.DeferredReason == "alternate_screen") {
			toRetry = append(toRetry, retryItem{id: p.ID, reason: p.Delivery.DeferredReason})
		}
	}
	h.bus.mu.Unlock()

	for _, id := range toExpire {
		h.expireHandoff(id)
	}
	for _, item := range toRetry {
		_, _ = h.deliverHandoff(item.id, false, "retry:"+item.reason, nil)
	}
	h.checkRunBudgetsAndStalls()
}

func (h *Host) expireHandoff(handoffID string) {
	now := time.Now().UTC().Format(time.RFC3339Nano)
	h.bus.mu.Lock()
	p, ok := h.bus.handoffs[handoffID]
	if !ok || p.Status != handoffStatusPendingTrigger {
		h.bus.mu.Unlock()
		return
	}
	p.Status = handoffStatusExpired
	p.UpdatedAt = now
	snap := *p
	h.bus.mu.Unlock()

	_ = h.persistHandoff(&snap)
	h.publishBusEvent(BusEvent{
		Type:        "handoff.expired",
		WorkspaceID: snap.Source.WorkspaceID,
		SessionID:   snap.Source.SessionID,
		HandoffID:   snap.ID,
		Payload:     snap,
	})
}

func (h *Host) firePendingHandoffsForSource(sourceSessionID, confidence, firedBy string) int {
	if h.bus == nil {
		return 0
	}
	rank := confidenceRank(confidence)
	var readyIDs []string

	h.bus.mu.Lock()
	for _, p := range h.bus.handoffs {
		if p.Status != handoffStatusPendingTrigger || p.Source.SessionID != sourceSessionID {
			continue
		}
		if rank < confidenceRank(p.Trigger.MinConfidence) {
			continue
		}
		now := time.Now().UTC().Format(time.RFC3339Nano)
		p.Status = handoffStatusPublished
		p.UpdatedAt = now
		p.Trigger.FiredBy = firedBy
		p.Trigger.FiredAt = now
		readyIDs = append(readyIDs, p.ID)
	}
	h.bus.mu.Unlock()

	for _, id := range readyIDs {
		h.bus.mu.Lock()
		p := h.bus.handoffs[id]
		var copyPacket HandoffPacket
		if p != nil {
			copyPacket = *p
		}
		h.bus.mu.Unlock()
		if copyPacket.ID == "" {
			continue
		}
		// Refresh evidence right at trigger time so latest diff + latest Hook message are included!
		h.assembleHandoffEvidence(&copyPacket)
		h.bus.mu.Lock()
		if cur := h.bus.handoffs[id]; cur != nil {
			cur.Evidence = copyPacket.Evidence
			cur.Task = copyPacket.Task
			copyPacket = *cur
		}
		h.bus.mu.Unlock()
		_ = h.persistHandoff(&copyPacket)

		h.publishBusEvent(BusEvent{
			Type:        "handoff.published",
			WorkspaceID: copyPacket.Source.WorkspaceID,
			SessionID:   copyPacket.Target.SessionID,
			HandoffID:   copyPacket.ID,
			Payload:     copyPacket,
		})
		if copyPacket.Target.Mode == "new_session" || copyPacket.Target.Mode == "existing_session" {
			_, _ = h.deliverHandoff(copyPacket.ID, false, firedBy, nil)
		}
	}
	return len(readyIDs)
}

// Helper for decoding arbitrary JSON from Hook stdin/argv safely.
func parseHookJSONPayload(raw []byte) map[string]any {
	var out map[string]any
	if len(raw) == 0 {
		return out
	}
	_ = json.Unmarshal(raw, &out)
	return out
}
