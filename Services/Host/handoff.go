package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const (
	handoffStatusDraft          = "draft"
	handoffStatusPendingTrigger = "pending_trigger"
	handoffStatusPublished      = "published"
	handoffStatusClaimed        = "claimed"
	handoffStatusRunning        = "running"
	handoffStatusCompleted      = "completed"
	handoffStatusFailed         = "failed"
	handoffStatusCancelled      = "cancelled"
	handoffStatusExpired        = "expired"

	handoffMaxAgeDays       = 7
	handoffMaxDiskBytes     = 64 << 20
	handoffMaxBriefBytes    = 4096
	handoffMaxTerminalLines = 200
)

var (
	errHandoffNotFound = errors.New("handoff not found")
)

type HandoffSource struct {
	SessionID   string `json:"sessionId"`
	WorkspaceID string `json:"workspaceId,omitempty"`
	TabName     string `json:"tabName,omitempty"`
	Agent       string `json:"agent,omitempty"`
	Cwd         string `json:"cwd,omitempty"`
	GitBranch   string `json:"gitBranch,omitempty"`
	GitHead     string `json:"gitHead,omitempty"`
}

type HandoffTrigger struct {
	Mode           string `json:"mode"` // "immediate" | "on_source_idle"
	MinConfidence  string `json:"minConfidence,omitempty"` // "explicit" | "hook" | "observed" | "heuristic"
	TimeoutSeconds int    `json:"timeoutSeconds,omitempty"`
	FiredBy        string `json:"firedBy,omitempty"`
	FiredAt        string `json:"firedAt,omitempty"`
}

type HandoffTarget struct {
	Mode              string   `json:"mode"` // "new_session" | "existing_session" | "any_waiter"
	SessionID         string   `json:"sessionId,omitempty"`
	Preset            string   `json:"preset,omitempty"` // "claude" | "codex" | "agy" | "grok" | "terminal"
	PermissionProfile string   `json:"permissionProfile,omitempty"`
	WorktreeID        string   `json:"worktreeId,omitempty"`
	Command           []string `json:"command,omitempty"`
	Cwd               string   `json:"cwd,omitempty"`
	Title             string   `json:"title,omitempty"`
	DeliveryPolicy    string   `json:"deliveryPolicy,omitempty"` // "auto" | "confirm"
}

type HandoffTask struct {
	Goal            string   `json:"goal"`
	Summary         string   `json:"summary,omitempty"`
	Decisions       []string `json:"decisions,omitempty"`
	RemainingSteps  []string `json:"remainingSteps,omitempty"`
	NextInstruction string   `json:"nextInstruction,omitempty"`
	OpenQuestions   []string `json:"openQuestions,omitempty"`
}

type HandoffEvidence struct {
	AutoCollect          []string     `json:"autoCollect,omitempty"`
	TouchedFiles         []string     `json:"touchedFiles,omitempty"`
	DiffSummary          *diffSummary `json:"diffSummary,omitempty"`
	BriefPath            string       `json:"briefPath,omitempty"`
	DiffPath             string       `json:"diffPath,omitempty"`
	TranscriptDigestPath string       `json:"transcriptDigestPath,omitempty"`
	TerminalTailPath     string       `json:"terminalTailPath,omitempty"`
}

type HandoffDelivery struct {
	AttemptCount    int    `json:"attemptCount"`
	LastAttemptAt   string `json:"lastAttemptAt,omitempty"`
	DeliveredMethod string `json:"deliveredMethod,omitempty"` // "new_session" | "ipc_wait" | "pty_inject"
	DeferredReason  string `json:"deferredReason,omitempty"`
	ClaimedBy       string `json:"claimedBy,omitempty"`
	ClaimedAt       string `json:"claimedAt,omitempty"`
}

type HandoffPacket struct {
	ID                string          `json:"id"`
	Version           int             `json:"version"`
	ParentHandoffID   string          `json:"parentHandoffId,omitempty"`
	ChainDepth        int             `json:"chainDepth"`
	Status            string          `json:"status"`
	CreatedAt         string          `json:"createdAt"`
	UpdatedAt         string          `json:"updatedAt"`
	CreatedBy         string          `json:"createdBy,omitempty"`
	Source            HandoffSource   `json:"source"`
	Trigger           HandoffTrigger  `json:"trigger"`
	Target            HandoffTarget   `json:"target"`
	Task              HandoffTask     `json:"task"`
	Evidence          HandoffEvidence `json:"evidence"`
	Delivery          HandoffDelivery `json:"delivery"`
	CompletionSummary string          `json:"completionSummary,omitempty"`
	FailureReason     string          `json:"failureReason,omitempty"`
}

type CreateHandoffRequest struct {
	RequestID       string   `json:"requestId,omitempty"`
	SourceSessionID string   `json:"sourceSessionId"`
	ParentHandoffID string   `json:"parentHandoffId,omitempty"`
	CreatedBy       string   `json:"createdBy,omitempty"`
	TriggerMode     string   `json:"triggerMode,omitempty"` // "immediate" (default) | "on_source_idle"
	MinConfidence   string   `json:"minConfidence,omitempty"`
	TimeoutSeconds  int      `json:"timeoutSeconds,omitempty"`
	TargetMode              string   `json:"targetMode,omitempty"` // "new_session" | "existing_session" | "any_waiter"
	TargetSessionID         string   `json:"targetSessionId,omitempty"`
	TargetPreset            string   `json:"targetPreset,omitempty"`
	TargetPermissionProfile string   `json:"targetPermissionProfile,omitempty"`
	TargetWorktreeID        string   `json:"targetWorktreeId,omitempty"`
	TargetCommand           []string `json:"targetCommand,omitempty"`
	TargetCwd       string   `json:"targetCwd,omitempty"`
	TargetTitle     string   `json:"targetTitle,omitempty"`
	DeliveryPolicy  string   `json:"deliveryPolicy,omitempty"`
	Goal            string   `json:"goal"`
	Summary         string   `json:"summary,omitempty"`
	Decisions       []string `json:"decisions,omitempty"`
	RemainingSteps  []string `json:"remainingSteps,omitempty"`
	NextInstruction string   `json:"nextInstruction,omitempty"`
	OpenQuestions   []string `json:"openQuestions,omitempty"`
	AutoCollect     []string `json:"autoCollect,omitempty"`
	PublishNow      *bool    `json:"publishNow,omitempty"`
}

type HandoffDetailResponse struct {
	Handoff          HandoffPacket `json:"handoff"`
	Brief            string        `json:"brief,omitempty"`
	Diff             string        `json:"diff,omitempty"`
	TranscriptDigest string        `json:"transcriptDigest,omitempty"`
	TerminalTail     string        `json:"terminalTail,omitempty"`
}

func (b *sessionBus) loadPersistedHandoffs(stateDir string) {
	root := filepath.Join(stateDir, "handoffs")
	entries, err := os.ReadDir(root)
	if err != nil {
		return
	}
	cutoff := time.Now().Add(-handoffMaxAgeDays * 24 * time.Hour)
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		dir := filepath.Join(root, entry.Name())
		raw, err := os.ReadFile(filepath.Join(dir, "manifest.json"))
		if err != nil {
			continue
		}
		var packet HandoffPacket
		if err := json.Unmarshal(raw, &packet); err != nil || packet.ID == "" {
			continue
		}
		if created, err := time.Parse(time.RFC3339Nano, packet.CreatedAt); err == nil && created.Before(cutoff) {
			_ = os.RemoveAll(dir)
			continue
		}
		b.handoffs[packet.ID] = &packet
	}
}

func (h *Host) handoffDir(id string) string {
	return filepath.Join(h.dir, "handoffs", id)
}

func (h *Host) persistHandoff(packet *HandoffPacket) error {
	if packet == nil || packet.ID == "" {
		return nil
	}
	dir := h.handoffDir(packet.ID)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	return atomicJSON(filepath.Join(dir, "manifest.json"), packet)
}

func (h *Host) pruneHandoffStorage() {
	root := filepath.Join(h.dir, "handoffs")
	entries, err := os.ReadDir(root)
	if err != nil {
		return
	}
	type dirStat struct {
		id      string
		path    string
		modTime time.Time
		size    int64
	}
	var list []dirStat
	var total int64
	cutoff := time.Now().Add(-handoffMaxAgeDays * 24 * time.Hour)
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		p := filepath.Join(root, e.Name())
		var sz int64
		var latest time.Time
		_ = filepath.WalkDir(p, func(_ string, d os.DirEntry, walkErr error) error {
			if walkErr != nil || d.IsDir() {
				return nil
			}
			if info, err := d.Info(); err == nil {
				sz += info.Size()
				if info.ModTime().After(latest) {
					latest = info.ModTime()
				}
			}
			return nil
		})
		if !latest.IsZero() && latest.Before(cutoff) {
			_ = os.RemoveAll(p)
			h.bus.mu.Lock()
			delete(h.bus.handoffs, e.Name())
			h.bus.mu.Unlock()
			continue
		}
		total += sz
		list = append(list, dirStat{id: e.Name(), path: p, modTime: latest, size: sz})
	}
	if total <= handoffMaxDiskBytes {
		return
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].modTime.Before(list[j].modTime)
	})
	for _, item := range list {
		if total <= handoffMaxDiskBytes {
			break
		}
		_ = os.RemoveAll(item.path)
		total -= item.size
		h.bus.mu.Lock()
		delete(h.bus.handoffs, item.id)
		h.bus.mu.Unlock()
	}
}

func (h *Host) createHandoff(req CreateHandoffRequest) (HandoffPacket, error) {
	if h.bus == nil {
		return HandoffPacket{}, errors.New("session bus unavailable")
	}
	if strings.TrimSpace(req.SourceSessionID) == "" {
		return HandoffPacket{}, errors.New("sourceSessionId is required")
	}

	h.mu.Lock()
	src, ok := h.db.Sessions[req.SourceSessionID]
	var srcCopy Session
	var wsID, tabName string
	if ok && src != nil {
		srcCopy = *src
		wsID, _, tabName = h.sessionLocationLocked(req.SourceSessionID)
	}
	h.mu.Unlock()
	if !ok {
		return HandoffPacket{}, errors.New("source session not found")
	}

	// Determine chain depth from parent handoff or any handoff already running on source session.
	chainDepth := 1
	parentID := strings.TrimSpace(req.ParentHandoffID)
	h.bus.mu.Lock()
	if parentID != "" {
		if parent, exists := h.bus.handoffs[parentID]; exists {
			chainDepth = parent.ChainDepth + 1
		}
	} else {
		// Automatically link to the latest active/claimed handoff owned by sourceSessionID.
		var latest *HandoffPacket
		for _, candidate := range h.bus.handoffs {
			if candidate.Target.SessionID == req.SourceSessionID &&
				(candidate.Status == handoffStatusRunning || candidate.Status == handoffStatusClaimed) {
				if latest == nil || candidate.UpdatedAt > latest.UpdatedAt {
					latest = candidate
				}
			}
		}
		if latest != nil {
			parentID = latest.ID
			chainDepth = latest.ChainDepth + 1
		}
	}
	h.bus.mu.Unlock()

	triggerMode := strings.TrimSpace(req.TriggerMode)
	if triggerMode == "" {
		triggerMode = "immediate"
	}
	if triggerMode != "immediate" && triggerMode != "on_source_idle" {
		return HandoffPacket{}, errors.New("triggerMode must be immediate or on_source_idle")
	}

	minConfidence := strings.TrimSpace(req.MinConfidence)
	if minConfidence == "" {
		minConfidence = "observed"
	}
	timeoutSec := req.TimeoutSeconds
	if timeoutSec <= 0 {
		timeoutSec = 3600
	}

	targetMode := strings.TrimSpace(req.TargetMode)
	if targetMode == "" {
		switch {
		case req.TargetSessionID != "":
			targetMode = "existing_session"
		case req.TargetPreset != "" || len(req.TargetCommand) > 0:
			targetMode = "new_session"
		default:
			targetMode = "any_waiter"
		}
	}
	switch targetMode {
	case "new_session", "existing_session", "any_waiter":
	default:
		return HandoffPacket{}, errors.New("invalid targetMode")
	}

	if targetMode == "existing_session" {
		if strings.TrimSpace(req.TargetSessionID) == "" {
			return HandoffPacket{}, errors.New("targetSessionId is required for existing_session")
		}
		if !h.sessionsShareWorkspace(req.SourceSessionID, req.TargetSessionID) {
			return HandoffPacket{}, errors.New("target session not found in the same workspace")
		}
	}

	targetCwd := strings.TrimSpace(req.TargetCwd)
	if targetCwd == "" {
		targetCwd = srcCopy.Cwd
	}

	autoCollect := req.AutoCollect
	if len(autoCollect) == 0 {
		autoCollect = []string{"diff", "transcript", "terminalTail"}
	}

	deliveryPolicy := strings.TrimSpace(req.DeliveryPolicy)
	if deliveryPolicy == "" {
		if h.relaySettings().Policy == relayPolicyConfirm {
			deliveryPolicy = "confirm"
		} else {
			deliveryPolicy = "auto"
		}
	}

	now := time.Now().UTC().Format(time.RFC3339Nano)
	agentName := srcCopy.Agent
	if agentName == "" {
		agentName = srcCopy.LastAgent
	}
	if tabName == "" {
		tabName = srcCopy.Title
	}
	goal := strings.TrimSpace(req.Goal)
	if goal == "" {
		goal = strings.TrimSpace(req.NextInstruction)
	}
	if goal == "" {
		goal = fmt.Sprintf("Relay task from %s", tabName)
	}

	publishNow := true
	if req.PublishNow != nil {
		publishNow = *req.PublishNow
	}

	initialStatus := handoffStatusPublished
	if !publishNow {
		initialStatus = handoffStatusDraft
	} else if triggerMode == "on_source_idle" {
		initialStatus = handoffStatusPendingTrigger
	}

	packet := &HandoffPacket{
		ID:              "ho_" + strings.ReplaceAll(newID(), "-", "")[:12],
		Version:         1,
		ParentHandoffID: parentID,
		ChainDepth:      chainDepth,
		Status:          initialStatus,
		CreatedAt:       now,
		UpdatedAt:       now,
		CreatedBy:       req.CreatedBy,
		Source: HandoffSource{
			SessionID:   req.SourceSessionID,
			WorkspaceID: wsID,
			TabName:     tabName,
			Agent:       agentName,
			Cwd:         srcCopy.Cwd,
			GitBranch:   srcCopy.GitBranch,
			GitHead:     resolveGitHeadShort(srcCopy.Cwd),
		},
		Trigger: HandoffTrigger{
			Mode:           triggerMode,
			MinConfidence:  minConfidence,
			TimeoutSeconds: timeoutSec,
		},
		Target: HandoffTarget{
			Mode:              targetMode,
			SessionID:         req.TargetSessionID,
			Preset:            normalizePresetName(req.TargetPreset),
			PermissionProfile: req.TargetPermissionProfile,
			WorktreeID:        req.TargetWorktreeID,
			Command:           req.TargetCommand,
			Cwd:               targetCwd,
			Title:             strings.TrimSpace(req.TargetTitle),
			DeliveryPolicy:    deliveryPolicy,
		},
		Task: HandoffTask{
			Goal:            goal,
			Summary:         strings.TrimSpace(req.Summary),
			Decisions:       req.Decisions,
			RemainingSteps:  req.RemainingSteps,
			NextInstruction: strings.TrimSpace(req.NextInstruction),
			OpenQuestions:   req.OpenQuestions,
		},
		Evidence: HandoffEvidence{
			AutoCollect: autoCollect,
		},
	}

	// Collect evidence immediately when published now (or for draft preview); for
	// pending_trigger we also collect an initial snapshot and refresh it when fired.
	h.assembleHandoffEvidence(packet)
	if err := h.persistHandoff(packet); err != nil {
		return HandoffPacket{}, err
	}

	h.bus.mu.Lock()
	h.bus.handoffs[packet.ID] = packet
	snapshot := *packet
	h.bus.mu.Unlock()

	h.publishBusEvent(BusEvent{
		Type:        "handoff.created",
		WorkspaceID: snapshot.Source.WorkspaceID,
		SessionID:   snapshot.Source.SessionID,
		HandoffID:   snapshot.ID,
		Payload:     snapshot,
	})

	if initialStatus == handoffStatusPublished {
		h.publishBusEvent(BusEvent{
			Type:        "handoff.published",
			WorkspaceID: snapshot.Source.WorkspaceID,
			SessionID:   snapshot.Target.SessionID,
			HandoffID:   snapshot.ID,
			Payload:     snapshot,
		})
		// Auto-deliver immediately when a concrete target (new_session or existing_session) is specified.
		if snapshot.Target.Mode == "new_session" || snapshot.Target.Mode == "existing_session" {
			updated, _ := h.deliverHandoff(snapshot.ID, false, "immediate", nil)
			snapshot = updated
		}
	}

	go h.pruneHandoffStorage()
	return snapshot, nil
}

func (h *Host) assembleHandoffEvidence(packet *HandoffPacket) {
	if packet == nil {
		return
	}
	dir := h.handoffDir(packet.ID)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return
	}

	wants := map[string]bool{}
	for _, k := range packet.Evidence.AutoCollect {
		wants[strings.ToLower(strings.TrimSpace(k))] = true
	}

	// 1. Session-attributed git diff.
	if wants["diff"] {
		if target, siblings, ok := h.snapshotSessionWithSiblings(packet.Source.SessionID); ok {
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			diffResp := h.collectSessionDiff(ctx, target, siblings)
			cancel()
			sum := diffResp.Summary
			packet.Evidence.DiffSummary = &sum
			var touched []string
			var patchBuilder strings.Builder
			for _, f := range diffResp.Files {
				touched = append(touched, f.Path)
				if f.UnifiedDiff != "" {
					patchBuilder.WriteString(f.UnifiedDiff)
					if !strings.HasSuffix(f.UnifiedDiff, "\n") {
						patchBuilder.WriteByte('\n')
					}
				}
			}
			packet.Evidence.TouchedFiles = touched
			if patchBuilder.Len() > 0 {
				p := filepath.Join(dir, "changes.patch")
				if os.WriteFile(p, []byte(patchBuilder.String()), 0o600) == nil {
					packet.Evidence.DiffPath = p
				}
			}
		}
	}

	// 2. Transcript digest (prefer Hook's lastTurnMessage + parsed transcript turns).
	var hookLastMsg string
	var hookTranscriptPath string
	if h.bus != nil {
		h.bus.mu.Lock()
		if rec := h.bus.activity[packet.Source.SessionID]; rec != nil {
			hookLastMsg = rec.lastTurnMessage
			hookTranscriptPath = rec.lastTranscriptPath
		}
		h.bus.mu.Unlock()
	}

	if wants["transcript"] {
		digest := h.buildTranscriptDigest(packet.Source.SessionID, hookTranscriptPath, hookLastMsg)
		if digest != "" {
			p := filepath.Join(dir, "transcript-digest.md")
			if os.WriteFile(p, []byte(digest), 0o600) == nil {
				packet.Evidence.TranscriptDigestPath = p
			}
			if packet.Task.Summary == "" && hookLastMsg != "" {
				packet.Task.Summary = clampSnippet(hookLastMsg, 600)
			}
		}
	}

	// 3. Plain-text terminal tail fallback.
	if wants["terminaltail"] || wants["terminal_tail"] || wants["tail"] {
		tailText, _, _ := h.captureSessionHistoryText(packet.Source.SessionID, handoffMaxTerminalLines)
		trimmedTail := strings.TrimSpace(tailText)
		if trimmedTail != "" {
			p := filepath.Join(dir, "terminal-tail.txt")
			if os.WriteFile(p, []byte(trimmedTail+"\n"), 0o600) == nil {
				packet.Evidence.TerminalTailPath = p
			}
		}
	}

	// 4. Compact Markdown brief.
	brief := renderHandoffBrief(packet)
	briefPath := filepath.Join(dir, "brief.md")
	if os.WriteFile(briefPath, []byte(brief), 0o600) == nil {
		packet.Evidence.BriefPath = briefPath
	}
}

func (h *Host) buildTranscriptDigest(sessionID, hookTranscriptPath, hookLastMsg string) string {
	target, siblings, ok := h.snapshotSessionWithSiblings(sessionID)
	if !ok {
		return hookLastMsg
	}
	if target.agent == "" {
		target.agent = target.lastAgent
	}
	agentLower := strings.ToLower(target.agent)
	transcriptPath := hookTranscriptPath
	if transcriptPath != "" {
		if info, err := os.Stat(transcriptPath); err != nil || info.IsDir() || info.Size() == 0 {
			transcriptPath = ""
		} else if detected := transcriptAgentFromPath(transcriptPath); detected != "" {
			agentLower = detected
		}
	}
	if transcriptPath == "" && target.cwd != "" && isTranscriptAgent(agentLower) {
		homeDir := h.homeDirOverride
		if homeDir == "" {
			homeDir, _ = os.UserHomeDir()
		}
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		repoRoot := resolveGitRepoRoot(ctx, target.cwd)
		cancel()
		transcriptPath = h.resolveSessionTranscript(target, siblings, homeDir, "", repoRoot)
	}
	if transcriptPath == "" {
		if bound := h.boundTranscriptForSession(sessionID); bound != "" {
			if boundAgent := transcriptAgentFromPath(bound); boundAgent != "" {
				agentLower = boundAgent
				transcriptPath = bound
			}
		}
	}

	var b strings.Builder
	if hookLastMsg != "" {
		b.WriteString("## Latest Agent Response (Hook)\n\n")
		b.WriteString(clampSnippet(hookLastMsg, 4000))
		b.WriteString("\n\n")
	}

	if transcriptPath != "" && agentLower != "" {
		turns, _ := h.cachedSessionTranscript(agentLower, transcriptPath, target.cwd)
		if len(turns) > 0 {
			b.WriteString("## Transcript Excerpt\n\n")
			// Include first user turn (original goal) + last 6 turns.
			indices := []int{}
			for i, t := range turns {
				if t.Role == "user" && strings.TrimSpace(t.Text) != "" {
					indices = append(indices, i)
					break
				}
			}
			start := len(turns) - 6
			if start < 0 {
				start = 0
			}
			for i := start; i < len(turns); i++ {
				if len(indices) == 0 || indices[len(indices)-1] < i {
					indices = append(indices, i)
				}
			}
			for _, idx := range indices {
				t := turns[idx]
				b.WriteString(fmt.Sprintf("### %s\n", strings.ToUpper(t.Role)))
				if txt := strings.TrimSpace(t.Text); txt != "" {
					b.WriteString(clampSnippet(txt, 1500))
					b.WriteString("\n")
				}
				for _, tool := range t.Tools {
					if tool.Summary != "" {
						b.WriteString(fmt.Sprintf("- Tool `%s`: %s\n", tool.Name, clampSnippet(tool.Summary, 200)))
					}
				}
				b.WriteString("\n")
			}
		}
	}
	return strings.TrimSpace(b.String())
}

func renderHandoffBrief(p *HandoffPacket) string {
	var b strings.Builder
	b.WriteString(fmt.Sprintf("# Task Handoff `%s`\n\n", p.ID))
	b.WriteString(fmt.Sprintf("- **From**: %s (session `%s`", p.Source.TabName, p.Source.SessionID))
	if p.Source.Agent != "" {
		b.WriteString(", agent `" + p.Source.Agent + "`")
	}
	b.WriteString(")\n")
	if p.Source.Cwd != "" {
		b.WriteString(fmt.Sprintf("- **Workspace**: `%s`", p.Source.Cwd))
		if p.Source.GitBranch != "" {
			b.WriteString(fmt.Sprintf(" (branch `%s`", p.Source.GitBranch))
			if p.Source.GitHead != "" {
				b.WriteString(" @ `" + p.Source.GitHead + "`")
			}
			b.WriteString(")")
		}
		b.WriteString("\n")
	}
	if p.ParentHandoffID != "" {
		b.WriteString(fmt.Sprintf("- **Relay Chain**: depth %d (parent `%s`)\n", p.ChainDepth, p.ParentHandoffID))
	}
	b.WriteString("\n## Goal\n")
	b.WriteString(p.Task.Goal + "\n")

	if p.Task.Summary != "" {
		b.WriteString("\n## Progress Summary\n")
		b.WriteString(p.Task.Summary + "\n")
	}
	if len(p.Task.Decisions) > 0 {
		b.WriteString("\n## Key Decisions\n")
		for _, d := range p.Task.Decisions {
			b.WriteString("- " + d + "\n")
		}
	}
	if len(p.Task.RemainingSteps) > 0 {
		b.WriteString("\n## Remaining Steps\n")
		for _, step := range p.Task.RemainingSteps {
			b.WriteString("- [ ] " + step + "\n")
		}
	}
	if p.Task.NextInstruction != "" {
		b.WriteString("\n## Next Instruction\n")
		b.WriteString(p.Task.NextInstruction + "\n")
	}
	if len(p.Task.OpenQuestions) > 0 {
		b.WriteString("\n## Open Questions\n")
		for _, q := range p.Task.OpenQuestions {
			b.WriteString("- " + q + "\n")
		}
	}
	if len(p.Evidence.TouchedFiles) > 0 {
		b.WriteString("\n## Touched Files\n")
		maxFiles := 20
		for i, f := range p.Evidence.TouchedFiles {
			if i >= maxFiles {
				b.WriteString(fmt.Sprintf("- ... and %d more files\n", len(p.Evidence.TouchedFiles)-maxFiles))
				break
			}
			b.WriteString("- `" + f + "`\n")
		}
	}

	b.WriteString("\n## Evidence Artifacts (Inspect On Demand)\n")
	if p.Evidence.DiffPath != "" {
		b.WriteString(fmt.Sprintf("- Git patch: `%s` (`tt handoff inspect %s --section diff`)\n", p.Evidence.DiffPath, p.ID))
	}
	if p.Evidence.TranscriptDigestPath != "" {
		b.WriteString(fmt.Sprintf("- Transcript digest: `%s` (`tt handoff inspect %s --section transcript`)\n", p.Evidence.TranscriptDigestPath, p.ID))
	}
	if p.Evidence.TerminalTailPath != "" {
		b.WriteString(fmt.Sprintf("- Terminal tail: `%s` (`tt handoff inspect %s --section tail`)\n", p.Evidence.TerminalTailPath, p.ID))
	}
	b.WriteString(fmt.Sprintf("\nWhen done, run `tt handoff complete %s --summary \"...\"` (or hand off to another tab with `tt handoff publish`).\n", p.ID))

	out := b.String()
	if len(out) > handoffMaxBriefBytes {
		out = out[:handoffMaxBriefBytes-24] + "\n\n... [truncated]\n"
	}
	return out
}

func clampSnippet(s string, maxBytes int) string {
	trimmed := strings.TrimSpace(s)
	if len(trimmed) <= maxBytes {
		return trimmed
	}
	return strings.TrimSpace(trimmed[:maxBytes]) + " ..."
}

func resolveGitHeadShort(cwd string) string {
	if cwd == "" {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "git", "-C", cwd, "rev-parse", "--short", "HEAD").Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func (h *Host) handoffVisibleToWorkspace(handoffID, workspaceID string) bool {
	if h.bus == nil {
		return false
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	p, ok := h.bus.handoffs[handoffID]
	if !ok {
		return false
	}
	if workspaceID == "" {
		return true
	}
	return p.Source.WorkspaceID == workspaceID
}

func (h *Host) listHandoffs(workspaceID, sessionID, status string) []HandoffPacket {
	if h.bus == nil {
		return []HandoffPacket{}
	}
	h.bus.mu.Lock()
	out := make([]HandoffPacket, 0, len(h.bus.handoffs))
	for _, p := range h.bus.handoffs {
		if workspaceID != "" && p.Source.WorkspaceID != workspaceID {
			continue
		}
		if sessionID != "" && p.Source.SessionID != sessionID && p.Target.SessionID != sessionID && p.Delivery.ClaimedBy != sessionID {
			continue
		}
		if status != "" && p.Status != status {
			continue
		}
		out = append(out, *p)
	}
	h.bus.mu.Unlock()

	sort.Slice(out, func(i, j int) bool {
		if out[i].CreatedAt != out[j].CreatedAt {
			return out[i].CreatedAt > out[j].CreatedAt
		}
		return out[i].ID > out[j].ID
	})
	return out
}

func (h *Host) getHandoffDetail(handoffID, includeCSV string) (HandoffDetailResponse, error) {
	if h.bus == nil {
		return HandoffDetailResponse{}, errHandoffNotFound
	}
	h.bus.mu.Lock()
	p, ok := h.bus.handoffs[handoffID]
	if !ok {
		h.bus.mu.Unlock()
		return HandoffDetailResponse{}, errHandoffNotFound
	}
	snap := *p
	h.bus.mu.Unlock()

	resp := HandoffDetailResponse{Handoff: snap}
	if includeCSV == "" {
		return resp, nil
	}
	want := map[string]bool{}
	for _, item := range strings.Split(includeCSV, ",") {
		k := strings.ToLower(strings.TrimSpace(item))
		if k == "all" {
			want["brief"] = true
			want["diff"] = true
			want["transcript"] = true
			want["tail"] = true
		} else if k != "" {
			want[k] = true
		}
	}
	if want["brief"] && snap.Evidence.BriefPath != "" {
		if b, err := os.ReadFile(snap.Evidence.BriefPath); err == nil {
			resp.Brief = string(b)
		}
	}
	if want["diff"] && snap.Evidence.DiffPath != "" {
		if b, err := os.ReadFile(snap.Evidence.DiffPath); err == nil {
			resp.Diff = string(b)
		}
	}
	if want["transcript"] && snap.Evidence.TranscriptDigestPath != "" {
		if b, err := os.ReadFile(snap.Evidence.TranscriptDigestPath); err == nil {
			resp.TranscriptDigest = string(b)
		}
	}
	if (want["tail"] || want["terminaltail"]) && snap.Evidence.TerminalTailPath != "" {
		if b, err := os.ReadFile(snap.Evidence.TerminalTailPath); err == nil {
			resp.TerminalTail = string(b)
		}
	}
	return resp, nil
}

func (h *Host) claimHandoff(handoffID, claimerSessionID string) (HandoffPacket, error) {
	if h.bus == nil {
		return HandoffPacket{}, errHandoffNotFound
	}
	h.bus.mu.Lock()
	p, ok := h.bus.handoffs[handoffID]
	if !ok {
		h.bus.mu.Unlock()
		return HandoffPacket{}, errHandoffNotFound
	}
	if p.Status == handoffStatusClaimed || p.Status == handoffStatusRunning {
		if p.Delivery.ClaimedBy == claimerSessionID || p.Target.SessionID == claimerSessionID {
			snap := *p
			h.bus.mu.Unlock()
			return snap, nil
		}
		h.bus.mu.Unlock()
		return HandoffPacket{}, fmt.Errorf("handoff already claimed by %s", p.Delivery.ClaimedBy)
	}
	if p.Status != handoffStatusPublished {
		status := p.Status
		h.bus.mu.Unlock()
		return HandoffPacket{}, fmt.Errorf("cannot claim handoff in status %q", status)
	}
	if p.Target.SessionID != "" && p.Target.SessionID != claimerSessionID {
		h.bus.mu.Unlock()
		return HandoffPacket{}, errors.New("handoff is addressed to a different tab")
	}

	now := time.Now().UTC().Format(time.RFC3339Nano)
	p.Status = handoffStatusClaimed
	p.UpdatedAt = now
	p.Target.SessionID = claimerSessionID
	p.Delivery.ClaimedBy = claimerSessionID
	p.Delivery.ClaimedAt = now
	p.Delivery.DeferredReason = ""
	if p.Delivery.DeliveredMethod == "" {
		p.Delivery.DeliveredMethod = "ipc_wait"
	}
	snap := *p
	h.bus.mu.Unlock()

	_ = h.persistHandoff(&snap)
	h.publishBusEvent(BusEvent{
		Type:        "handoff.claimed",
		WorkspaceID: snap.Source.WorkspaceID,
		SessionID:   claimerSessionID,
		HandoffID:   snap.ID,
		Payload:     snap,
	})
	return snap, nil
}

func (h *Host) updateHandoffStatus(handoffID, action, actorSessionID, summary, reason string) (HandoffPacket, error) {
	if h.bus == nil {
		return HandoffPacket{}, errHandoffNotFound
	}
	h.bus.mu.Lock()
	p, ok := h.bus.handoffs[handoffID]
	if !ok {
		h.bus.mu.Unlock()
		return HandoffPacket{}, errHandoffNotFound
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	var eventType string
	switch action {
	case "complete", "completed":
		if p.Status == handoffStatusCancelled || p.Status == handoffStatusExpired {
			h.bus.mu.Unlock()
			return HandoffPacket{}, fmt.Errorf("cannot complete handoff in status %q", p.Status)
		}
		p.Status = handoffStatusCompleted
		if summary != "" {
			p.CompletionSummary = strings.TrimSpace(summary)
		}
		p.Delivery.DeferredReason = ""
		eventType = "handoff.completed"
	case "fail", "failed":
		p.Status = handoffStatusFailed
		if reason != "" {
			p.FailureReason = strings.TrimSpace(reason)
		}
		eventType = "handoff.failed"
	case "cancel", "cancelled":
		if p.Status == handoffStatusCompleted {
			h.bus.mu.Unlock()
			return HandoffPacket{}, errors.New("cannot cancel completed handoff")
		}
		p.Status = handoffStatusCancelled
		if reason != "" {
			p.FailureReason = strings.TrimSpace(reason)
		}
		eventType = "handoff.cancelled"
	default:
		h.bus.mu.Unlock()
		return HandoffPacket{}, errors.New("unsupported status action")
	}
	p.UpdatedAt = now
	snap := *p
	h.bus.mu.Unlock()

	_ = h.persistHandoff(&snap)
	h.publishBusEvent(BusEvent{
		Type:        eventType,
		WorkspaceID: snap.Source.WorkspaceID,
		SessionID:   actorSessionID,
		HandoffID:   snap.ID,
		Payload:     snap,
	})
	return snap, nil
}

// REST handlers for /v1/handoffs and /v1/handoffs/{id}/...

func (h *Host) handoffsHandler(w http.ResponseWriter, r *http.Request) {
	if r.Method == "GET" {
		wsID := strings.TrimSpace(r.URL.Query().Get("workspaceId"))
		sessionID := strings.TrimSpace(r.URL.Query().Get("sessionId"))
		status := strings.TrimSpace(r.URL.Query().Get("status"))
		writeJSON(w, 200, map[string]any{"handoffs": h.listHandoffs(wsID, sessionID, status)})
		return
	}
	if r.Method == "POST" {
		var req CreateHandoffRequest
		if !decode(w, r, &req) {
			return
		}
		if req.CreatedBy == "" {
			req.CreatedBy = "ui"
		}
		if req.RequestID != "" {
			if !validRequestID(req.RequestID) {
				fail(w, 400, "INVALID_REQUEST", "Invalid requestId")
				return
			}
			h.mu.Lock()
			hash, done := h.replay(w, "handoff:"+req.RequestID, req)
			h.mu.Unlock()
			if done {
				return
			}
			packet, err := h.createHandoff(req)
			if err != nil {
				fail(w, 400, "INVALID_REQUEST", err.Error())
				return
			}
			resp := map[string]any{"handoff": packet}
			h.mu.Lock()
			_ = h.record("handoff:"+req.RequestID, hash, 201, resp)
			h.mu.Unlock()
			writeJSON(w, 201, resp)
			return
		}
		packet, err := h.createHandoff(req)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 201, map[string]any{"handoff": packet})
		return
	}
	fail(w, 405, "INVALID_REQUEST", "Method not allowed")
}

func (h *Host) handoffByIDHandler(w http.ResponseWriter, r *http.Request, parts []string) {
	handoffID := parts[0]
	if len(parts) == 1 && r.Method == "GET" {
		include := strings.TrimSpace(r.URL.Query().Get("include"))
		detail, err := h.getHandoffDetail(handoffID, include)
		if err != nil {
			fail(w, 404, "NOT_FOUND", err.Error())
			return
		}
		writeJSON(w, 200, detail)
		return
	}
	if len(parts) == 2 && parts[1] == "deliver" && r.Method == "POST" {
		var req struct {
			RequestID       string   `json:"requestId,omitempty"`
			Force           bool     `json:"force,omitempty"`
			TargetMode      string   `json:"targetMode,omitempty"`
			TargetSessionID string   `json:"targetSessionId,omitempty"`
			TargetPreset    string   `json:"targetPreset,omitempty"`
			TargetCommand   []string `json:"targetCommand,omitempty"`
			TargetTitle     string   `json:"targetTitle,omitempty"`
		}
		if r.ContentLength != 0 {
			if !decode(w, r, &req) {
				return
			}
		}
		var override *HandoffTarget
		if req.TargetMode != "" || req.TargetSessionID != "" || req.TargetPreset != "" || len(req.TargetCommand) > 0 || req.TargetTitle != "" {
			override = &HandoffTarget{
				Mode:      req.TargetMode,
				SessionID: req.TargetSessionID,
				Preset:    normalizePresetName(req.TargetPreset),
				Command:   req.TargetCommand,
				Title:     req.TargetTitle,
			}
		}
		packet, err := h.deliverHandoff(handoffID, req.Force, "ui_deliver", override)
		if err != nil {
			status := 400
			if errors.Is(err, errHandoffNotFound) {
				status = 404
			}
			fail(w, status, "DELIVERY_FAILED", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"handoff": packet})
		return
	}
	if len(parts) == 2 && parts[1] == "status" && r.Method == "POST" {
		var req struct {
			Action    string `json:"action"` // "claim" | "complete" | "fail" | "cancel"
			SessionID string `json:"sessionId,omitempty"`
			Summary   string `json:"summary,omitempty"`
			Reason    string `json:"reason,omitempty"`
		}
		if !decode(w, r, &req) {
			return
		}
		if req.Action == "claim" {
			packet, err := h.claimHandoff(handoffID, req.SessionID)
			if err != nil {
				fail(w, 409, "HANDOFF_CONFLICT", err.Error())
				return
			}
			writeJSON(w, 200, map[string]any{"handoff": packet})
			return
		}
		packet, err := h.updateHandoffStatus(handoffID, req.Action, req.SessionID, req.Summary, req.Reason)
		if err != nil {
			fail(w, 409, "HANDOFF_CONFLICT", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"handoff": packet})
		return
	}
	fail(w, 404, "NOT_FOUND", "Unknown handoff route")
}
