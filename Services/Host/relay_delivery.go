package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

const (
	maxBootstrapPromptBytes = 1536
	maxPTYInjectBytes       = 2048
	ptySubmitDelay          = 100 * time.Millisecond
)

func (h *Host) deliverHandoff(handoffID string, forceDeliver bool, triggerSource string, override *HandoffTarget) (HandoffPacket, error) {
	if h.bus == nil {
		return HandoffPacket{}, errHandoffNotFound
	}
	settings := h.relaySettings()
	if settings.Policy == relayPolicyOff && !forceDeliver {
		return HandoffPacket{}, errors.New("cross-tab relay is disabled")
	}

	h.bus.mu.Lock()
	p, ok := h.bus.handoffs[handoffID]
	if !ok {
		h.bus.mu.Unlock()
		return HandoffPacket{}, errHandoffNotFound
	}
	if override != nil {
		if override.Mode != "" {
			p.Target.Mode = override.Mode
		}
		if override.SessionID != "" {
			p.Target.SessionID = override.SessionID
		}
		if override.Preset != "" {
			p.Target.Preset = override.Preset
		}
		if len(override.Command) > 0 {
			p.Target.Command = override.Command
		}
		if override.Title != "" {
			p.Target.Title = override.Title
		}
	}
	if p.Status == handoffStatusCompleted || p.Status == handoffStatusCancelled || p.Status == handoffStatusExpired {
		snap := *p
		h.bus.mu.Unlock()
		return snap, fmt.Errorf("handoff is already %s", snap.Status)
	}
	if p.Status == handoffStatusDraft || p.Status == handoffStatusPendingTrigger {
		p.Status = handoffStatusPublished
	}
	snap := *p
	h.bus.mu.Unlock()

	// Hard guardrail: anti-loop chain depth limit (unless explicitly forced by user).
	if !forceDeliver && snap.ChainDepth > settings.MaxChainDepth {
		return h.deferHandoffDelivery(handoffID, "depth_exceeded", triggerSource,
			fmt.Sprintf("relay chain depth %d exceeds limit %d", snap.ChainDepth, settings.MaxChainDepth)), nil
	}

	// Policy guardrail: confirm mode defers automatic delivery until user approves.
	if !forceDeliver && (settings.Policy == relayPolicyConfirm || snap.Target.DeliveryPolicy == "confirm") {
		return h.deferHandoffDelivery(handoffID, "confirm_required", triggerSource,
			"awaiting user confirmation before delivering to target tab"), nil
	}

	switch snap.Target.Mode {
	case "new_session":
		return h.deliverHandoffToNewSession(snap, triggerSource)
	case "existing_session":
		return h.deliverHandoffToExistingSession(snap, forceDeliver, triggerSource)
	case "any_waiter":
		// Published on bus; any IPC waiter will claim it directly.
		return snap, nil
	default:
		return snap, errors.New("unsupported handoff target mode")
	}
}

func (h *Host) deferHandoffDelivery(handoffID, reason, triggerSource, detail string) HandoffPacket {
	now := time.Now().UTC().Format(time.RFC3339Nano)
	h.bus.mu.Lock()
	p, ok := h.bus.handoffs[handoffID]
	if !ok {
		h.bus.mu.Unlock()
		return HandoffPacket{}
	}
	p.UpdatedAt = now
	p.Delivery.DeferredReason = reason
	p.Delivery.LastAttemptAt = now
	snap := *p
	h.bus.mu.Unlock()

	_ = h.persistHandoff(&snap)
	action := "deferred"
	if reason == "depth_exceeded" || reason == "rate_limited" {
		action = reason
	}
	h.recordAudit(RelayAuditEntry{
		Action:        action,
		HandoffID:     snap.ID,
		FromSessionID: snap.Source.SessionID,
		ToSessionID:   snap.Target.SessionID,
		TriggerSource: triggerSource,
		Detail:        detail,
	})
	if reason == "confirm_required" {
		_, _ = h.createAttentionItem(CreateAttentionRequest{
			Kind:        "approval",
			Priority:    "high",
			WorkspaceID: snap.Source.WorkspaceID,
			SessionID:   snap.Target.SessionID,
			HandoffID:   snap.ID,
			Title:       fmt.Sprintf("Approve handoff to %s", snap.Target.Title),
			Body:        snap.Task.Goal,
			DiffSummary: snap.Evidence.DiffSummary,
		})
	}
	h.publishBusEvent(BusEvent{
		Type:        "handoff.deferred",
		WorkspaceID: snap.Source.WorkspaceID,
		SessionID:   snap.Target.SessionID,
		HandoffID:   snap.ID,
		Payload:     snap,
	})
	return snap
}

func (h *Host) deliverHandoffToNewSession(snap HandoffPacket, triggerSource string) (HandoffPacket, error) {
	cwd := snap.Target.Cwd
	if cwd == "" {
		cwd = snap.Source.Cwd
	}
	if cwd == "" {
		cwd, _ = os.UserHomeDir()
	}
	if resolved, err := filepath.EvalSymlinks(cwd); err == nil {
		cwd = resolved
	}

	preset := normalizePresetName(snap.Target.Preset)
	if preset == "" {
		preset = "terminal"
	}
	title := strings.TrimSpace(snap.Target.Title)
	if title == "" {
		title = defaultRelayTabTitle(preset, snap.Source.TabName)
	}

	bootstrapPrompt := buildBootstrapPrompt(&snap, maxBootstrapPromptBytes)
	cmd := snap.Target.Command
	if len(cmd) == 0 {
		cmd = h.buildPresetLaunchCommandWithOptions(PresetLaunchOptions{
			Preset:            preset,
			PermissionProfile: normalizePermissionProfile(snap.Target.PermissionProfile, snap.Target.WorktreeID != ""),
			BootstrapPrompt:   bootstrapPrompt,
			EnableMCP:         h.relaySettings().Policy != relayPolicyOff,
		})
	}

	session, err := h.spawnManagedSession(managedSessionSpec{
		WorkspaceID:       snap.Source.WorkspaceID,
		Title:             title,
		Cwd:               cwd,
		Command:           cmd,
		IncomingHandoffID: snap.ID,
		WorktreeID:        snap.Target.WorktreeID,
		PermissionProfile: normalizePermissionProfile(snap.Target.PermissionProfile, snap.Target.WorktreeID != ""),
	})
	if err != nil {
		return snap, err
	}

	now := time.Now().UTC().Format(time.RFC3339Nano)
	h.bus.mu.Lock()
	if p := h.bus.handoffs[snap.ID]; p != nil {
		p.Status = handoffStatusRunning
		p.UpdatedAt = now
		p.Target.SessionID = session.ID
		p.Delivery.AttemptCount++
		p.Delivery.LastAttemptAt = now
		p.Delivery.DeliveredMethod = "new_session"
		p.Delivery.DeferredReason = ""
		p.Delivery.ClaimedBy = session.ID
		p.Delivery.ClaimedAt = now
		snap = *p
	}
	h.bus.mu.Unlock()

	_ = h.persistHandoff(&snap)
	h.recordAudit(RelayAuditEntry{
		Action:        "deliver_new_session",
		HandoffID:     snap.ID,
		FromSessionID: snap.Source.SessionID,
		ToSessionID:   session.ID,
		TriggerSource: triggerSource,
		Detail:        fmt.Sprintf("spawned %s tab %q", preset, title),
	})
	h.publishBusEvent(BusEvent{
		Type:        "handoff.running",
		WorkspaceID: snap.Source.WorkspaceID,
		SessionID:   session.ID,
		HandoffID:   snap.ID,
		Payload:     snap,
	})
	return snap, nil
}

func (h *Host) deliverHandoffToExistingSession(snap HandoffPacket, forceDeliver bool, triggerSource string) (HandoffPacket, error) {
	targetID := snap.Target.SessionID
	if targetID == "" {
		return snap, errors.New("targetSessionId is required")
	}

	// Path 2: If target has an active IPC waiter (e.g., `tt handoff wait` or MCP wait),
	// let IPC claim handle it cleanly without injecting into PTY stdin.
	if !forceDeliver && h.hasActiveIPCWaiter(targetID) {
		now := time.Now().UTC().Format(time.RFC3339Nano)
		h.bus.mu.Lock()
		if p := h.bus.handoffs[snap.ID]; p != nil {
			p.UpdatedAt = now
			p.Delivery.AttemptCount++
			p.Delivery.LastAttemptAt = now
			p.Delivery.DeliveredMethod = "ipc_wait"
			p.Delivery.DeferredReason = ""
			snap = *p
		}
		h.bus.mu.Unlock()
		_ = h.persistHandoff(&snap)
		h.recordAudit(RelayAuditEntry{
			Action:        "deliver_ipc",
			HandoffID:     snap.ID,
			FromSessionID: snap.Source.SessionID,
			ToSessionID:   targetID,
			TriggerSource: triggerSource,
			Detail:        "delivered over active IPC event stream",
		})
		return snap, nil
	}

	// Rate limit check for automatic PTY injection.
	if !forceDeliver && !h.checkAutoDeliveryRateLimit(snap.Source.SessionID, targetID) {
		return h.deferHandoffDelivery(snap.ID, "rate_limited", triggerSource,
			"auto-injection rate limit exceeded between source and target tabs"), nil
	}

	// Inspect target session liveness, agent, alternate screen, and recent human typing.
	h.mu.Lock()
	target := h.db.Sessions[targetID]
	if target == nil || target.State != "running" || target.PtyID == 0 {
		h.mu.Unlock()
		return snap, errors.New("target session is not running")
	}
	ptyID := target.PtyID
	h.clearResumeLocked(target)
	targetAgent := target.Agent
	altScreen := h.alternates[targetID]
	inputLock := h.sessionInputLockLocked(targetID)
	h.mu.Unlock()

	stream := h.terminalStream(targetID)
	if stream != nil && stream.alternate.Load() {
		altScreen = true
	}

	// Protect fullscreen editors (vim/less/htop): defer if alternate screen is active
	// and no known AI agent TUI is detected in that pane.
	if !forceDeliver && altScreen && targetAgent == "" {
		return h.deferHandoffDelivery(snap.ID, "alternate_screen", triggerSource,
			"target tab is in alternate screen (e.g. editor/pager); deferred to inbox"), nil
	}

	// Protect active human keyboard input.
	if !forceDeliver && h.bus != nil {
		h.bus.mu.Lock()
		rec := h.bus.activity[targetID]
		typing := rec != nil && !rec.lastHumanInputAt.IsZero() && time.Since(rec.lastHumanInputAt) < humanTypingGuardDuration
		h.bus.mu.Unlock()
		if typing {
			return h.deferHandoffDelivery(snap.ID, "human_typing", triggerSource,
				"user typed in target tab within last 3s; deferred and will retry when idle"), nil
		}
	}

	if h.ptyClient == nil {
		return snap, errors.New("pty-host unavailable")
	}

	payload := buildPTYDeliveryPrompt(&snap, targetAgent, maxPTYInjectBytes)
	useBracketed := stream != nil && stream.hasBracketedPaste()
	var bytesToWrite []byte
	if useBracketed {
		bytesToWrite = append([]byte("\x1b[200~"), []byte(payload)...)
		bytesToWrite = append(bytesToWrite, []byte("\x1b[201~")...)
	} else {
		bytesToWrite = []byte(payload)
	}

	inputLock.Lock()
	writeErr := h.ptyClient.Write(ptyID, bytesToWrite)
	if writeErr == nil {
		time.Sleep(ptySubmitDelay)
		writeErr = h.ptyClient.Write(ptyID, []byte("\r"))
	}
	inputLock.Unlock()
	if writeErr != nil {
		return snap, fmt.Errorf("pty write failed: %w", writeErr)
	}
	h.notifyMetadataCheck()

	now := time.Now().UTC().Format(time.RFC3339Nano)
	h.bus.mu.Lock()
	if p := h.bus.handoffs[snap.ID]; p != nil {
		p.Status = handoffStatusRunning
		p.UpdatedAt = now
		p.Delivery.AttemptCount++
		p.Delivery.LastAttemptAt = now
		p.Delivery.DeliveredMethod = "pty_inject"
		p.Delivery.DeferredReason = ""
		p.Delivery.ClaimedBy = targetID
		p.Delivery.ClaimedAt = now
		snap = *p
	}
	h.bus.mu.Unlock()

	_ = h.persistHandoff(&snap)
	h.recordAudit(RelayAuditEntry{
		Action:        "deliver_pty",
		HandoffID:     snap.ID,
		FromSessionID: snap.Source.SessionID,
		ToSessionID:   targetID,
		TriggerSource: triggerSource,
		Detail:        fmt.Sprintf("injected %d bytes (bracketed=%v)", len(payload), useBracketed),
	})
	h.publishBusEvent(BusEvent{
		Type:        "handoff.running",
		WorkspaceID: snap.Source.WorkspaceID,
		SessionID:   targetID,
		HandoffID:   snap.ID,
		Payload:     snap,
	})
	return snap, nil
}

type managedSessionSpec struct {
	WorkspaceID       string
	Title             string
	Cwd               string
	Command           []string
	IncomingHandoffID string
	RunID             string
	NodeID            string
	Role              string
	WorktreeID        string
	PermissionProfile string
}

func (h *Host) spawnRelaySession(workspaceID, title, cwd string, command []string, incomingHandoffID string) (Session, error) {
	return h.spawnManagedSession(managedSessionSpec{
		WorkspaceID:       workspaceID,
		Title:             title,
		Cwd:               cwd,
		Command:           command,
		IncomingHandoffID: incomingHandoffID,
	})
}

func (h *Host) spawnManagedSession(spec managedSessionSpec) (Session, error) {
	command := spec.Command
	if len(command) == 0 {
		command = []string{h.shell, "-l"}
	}
	cwd := spec.Cwd
	var wtPort int
	if spec.WorktreeID != "" {
		if wt := h.getWorktreeSnapshot(spec.WorktreeID); wt != nil {
			cwd = wt.Path
			wtPort = wt.Port
		}
	}
	h.mu.Lock()
	if len(h.db.Sessions) >= 128 {
		h.mu.Unlock()
		return Session{}, errors.New("session limit reached")
	}
	s := &Session{
		ID:                newID(),
		Title:             spec.Title,
		Cwd:               cwd,
		GitBranch:         resolveGitBranch(cwd),
		State:             "starting",
		CreatedAt:         time.Now().UTC().Format(time.RFC3339Nano),
		Cols:              120,
		Rows:              36,
		RunID:             spec.RunID,
		NodeID:            spec.NodeID,
		Role:              spec.Role,
		WorktreeID:        spec.WorktreeID,
		WorktreePort:      wtPort,
		PermissionProfile: spec.PermissionProfile,
	}
	h.db.Sessions[s.ID] = s
	// Attach the new relay tab to the same workspace if present.
	if spec.WorkspaceID != "" {
		for wi := range h.db.Workspace.Workspaces {
			if h.db.Workspace.Workspaces[wi].ID == spec.WorkspaceID {
				tabID := "tab-" + strings.ReplaceAll(newID(), "-", "")[:8]
				h.db.Workspace.Workspaces[wi].Tabs = append(h.db.Workspace.Workspaces[wi].Tabs, WorkspaceTab{
					ID:         tabID,
					Name:       spec.Title,
					SessionIDs: []string{s.ID},
				})
				h.db.Workspace.Revision++
				break
			}
		}
	}
	stream := newTerminalStream(h, s.ID, s.Cols, s.Rows, nil)
	h.registerTerminalStream(s.ID, stream)
	_ = h.saveLocked()
	h.mu.Unlock()

	env := h.buildPTYRelayEnv(s.ID, spec.IncomingHandoffID)
	var sum ptySessionSummary
	var launchErr error
	if h.ptyClient == nil {
		launchErr = errors.New("pty-host unavailable")
	} else {
		sum, launchErr = h.ptyClient.Spawn(s.ID, command, cwd, env, s.Cols, s.Rows)
	}
	if launchErr == nil {
		h.ensureSessionGitBaseline(s.ID, cwd)
	}

	h.mu.Lock()
	if launchErr != nil {
		s.State = "lost"
		_ = h.saveLocked()
		if dropped := h.takeTerminalStream(s.ID); dropped != nil {
			h.mu.Unlock()
			dropped.stop()
			dropped.wait()
			return Session{}, launchErr
		}
		h.mu.Unlock()
		return Session{}, launchErr
	}
	s.PtyID = sum.PtyID
	if s.State != "exited" {
		s.State = "running"
	}
	_ = h.saveLocked()
	result := *s
	h.mu.Unlock()
	if spec.WorktreeID != "" {
		h.attachSessionToWorktree(spec.WorktreeID, result.ID)
	}
	h.notifyMetadataCheck()
	return result, nil
}

// injectPromptToSession safely delivers an instruction string to an active
// session via its PTY (using bracketed paste when supported) while respecting
// alternate-screen and human-typing guards unless forced.
func (h *Host) injectPromptToSession(sessionID, prompt string, force bool) (string, string, error) {
	if strings.TrimSpace(prompt) == "" {
		return "", "", errors.New("prompt is required")
	}
	h.mu.Lock()
	target := h.db.Sessions[sessionID]
	if target == nil || target.State != "running" || target.PtyID == 0 {
		h.mu.Unlock()
		return "", "", errors.New("target session is not running")
	}
	ptyID := target.PtyID
	h.clearResumeLocked(target)
	targetAgent := target.Agent
	altScreen := h.alternates[sessionID]
	inputLock := h.sessionInputLockLocked(sessionID)
	h.mu.Unlock()

	stream := h.terminalStream(sessionID)
	if stream != nil && stream.alternate.Load() {
		altScreen = true
	}
	if !force && altScreen && targetAgent == "" {
		return "deferred", "alternate_screen", nil
	}
	if !force && h.bus != nil {
		h.bus.mu.Lock()
		rec := h.bus.activity[sessionID]
		typing := rec != nil && !rec.lastHumanInputAt.IsZero() && time.Since(rec.lastHumanInputAt) < humanTypingGuardDuration
		h.bus.mu.Unlock()
		if typing {
			return "deferred", "human_typing", nil
		}
	}
	if h.ptyClient == nil {
		return "", "", errors.New("pty-host unavailable")
	}

	payload := prompt
	if len(payload) > maxPTYInjectBytes {
		payload = payload[:maxPTYInjectBytes-16] + "\n... [truncated]"
	}
	useBracketed := stream != nil && stream.hasBracketedPaste()
	var bytesToWrite []byte
	if useBracketed {
		bytesToWrite = append([]byte("\x1b[200~"), []byte(payload)...)
		bytesToWrite = append(bytesToWrite, []byte("\x1b[201~")...)
	} else {
		bytesToWrite = []byte(payload)
	}

	inputLock.Lock()
	writeErr := h.ptyClient.Write(ptyID, bytesToWrite)
	if writeErr == nil {
		time.Sleep(ptySubmitDelay)
		writeErr = h.ptyClient.Write(ptyID, []byte("\r"))
	}
	inputLock.Unlock()
	if writeErr != nil {
		return "", "", fmt.Errorf("pty write failed: %w", writeErr)
	}
	h.notifyMetadataCheck()
	return "pty_inject", "", nil
}

func buildBootstrapPrompt(p *HandoffPacket, maxBytes int) string {
	var parts []string
	parts = append(parts, fmt.Sprintf("[Tentacle Handoff %s from %s]", p.ID, p.Source.TabName))
	if p.Task.Goal != "" {
		parts = append(parts, "Goal: "+p.Task.Goal)
	}
	if p.Task.Summary != "" {
		parts = append(parts, "Progress: "+clampSnippet(p.Task.Summary, 400))
	}
	if p.Task.NextInstruction != "" {
		parts = append(parts, "Next task: "+p.Task.NextInstruction)
	}
	if len(p.Task.RemainingSteps) > 0 {
		parts = append(parts, "Remaining: "+strings.Join(p.Task.RemainingSteps, "; "))
	}
	if len(p.Evidence.TouchedFiles) > 0 {
		limit := len(p.Evidence.TouchedFiles)
		if limit > 8 {
			limit = 8
		}
		parts = append(parts, "Touched files: "+strings.Join(p.Evidence.TouchedFiles[:limit], ", "))
	}
	if p.Evidence.BriefPath != "" {
		parts = append(parts, fmt.Sprintf("Read full handoff brief at %s (or run `tt handoff inspect %s --section diff`). When finished, run `tt handoff complete %s`.", p.Evidence.BriefPath, p.ID, p.ID))
	}
	out := strings.Join(parts, "\n")
	if len(out) > maxBytes {
		out = out[:maxBytes-16] + "\n... [truncated]"
	}
	return out
}

func buildPTYDeliveryPrompt(p *HandoffPacket, targetAgent string, maxBytes int) string {
	// For interactive shell (no running agent), emit a clean command/echo instead of raw prose.
	if targetAgent == "" {
		if p.Evidence.BriefPath != "" {
			return fmt.Sprintf("tt handoff inspect %s --section brief", p.ID)
		}
		return fmt.Sprintf("echo %s", relayShellQuote(buildBootstrapPrompt(p, 512)))
	}
	// Collapse newlines lightly if needed so single-line or bracketed-paste TUIs accept cleanly.
	return buildBootstrapPrompt(p, maxBytes)
}

func defaultRelayTabTitle(preset, fromTab string) string {
	label := "Relay"
	switch preset {
	case "claude":
		label = "Claude"
	case "codex":
		label = "Codex"
	case "agy":
		label = "Antigravity"
	case "grok":
		label = "Grok"
	case "terminal":
		label = "Terminal"
	}
	if fromTab != "" {
		return fmt.Sprintf("%s ← %s", label, clampSnippet(fromTab, 32))
	}
	return label + " Relay"
}
