package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const (
	runStatusRunning      = "running"
	runStatusWaitingHuman = "waiting_human"
	runStatusReadyToMerge = "ready_to_merge"
	runStatusCompleted    = "completed"
	runStatusFailed       = "failed"
	runStatusCancelled    = "cancelled"

	nodeStatusPending      = "pending"
	nodeStatusRunning      = "running"
	nodeStatusWaitingHuman = "waiting_human"
	nodeStatusCompleted    = "completed"
	nodeStatusFailed       = "failed"
	nodeStatusCancelled    = "cancelled"

	defaultStallThreshold = 10 * time.Minute
)

type RunBudget struct {
	MaxCostUSD    float64 `json:"maxCostUsd,omitempty"`
	SpentCostUSD  float64 `json:"spentCostUsd,omitempty"`
	WarnedAt80    bool    `json:"warnedAt80,omitempty"`
	Exceeded      bool    `json:"exceeded,omitempty"`
	MaxTurnsTotal int     `json:"maxTurnsTotal,omitempty"`
}

type RunEdge struct {
	FromNodeID string `json:"fromNodeId"`
	ToNodeID   string `json:"toNodeId"`
	Kind       string `json:"kind"` // "spawn" | "depends_on" | "review" | "handoff"
	HandoffID  string `json:"handoffId,omitempty"`
}

type RunNode struct {
	ID                string       `json:"id"`
	Role              string       `json:"role"`        // "coordinator" | "worker" | "reviewer" | "tester" | "contender"
	Title             string       `json:"title,omitempty"`
	AgentPreset       string       `json:"agentPreset"` // "claude" | "codex" | "agy" | "grok" | "terminal"
	PermissionProfile string       `json:"permissionProfile"`
	SessionID         string       `json:"sessionId,omitempty"`
	WorktreeID        string       `json:"worktreeId,omitempty"`
	WorktreeBranch    string       `json:"worktreeBranch,omitempty"`
	WorktreePort      int          `json:"worktreePort,omitempty"`
	DependsOn         []string     `json:"dependsOn,omitempty"`
	Status            string       `json:"status"`
	Verdict           string       `json:"verdict,omitempty"` // "approve" | "request_changes" | "blocked"
	Summary           string       `json:"summary,omitempty"`
	DiffSummary       *diffSummary `json:"diffSummary,omitempty"`
	CostUSD           float64      `json:"costUsd,omitempty"`
	StallAlerted      bool         `json:"stallAlerted,omitempty"`
	UpdatedAt         string       `json:"updatedAt,omitempty"`
}

type AgentRun struct {
	ID           string     `json:"id"`
	WorkspaceID  string     `json:"workspaceId,omitempty"`
	Title        string     `json:"title"`
	Topology     string     `json:"topology"` // "fanout" | "review_loop" | "arena" | "pipeline" | "custom"
	PlaybookID   string     `json:"playbookId,omitempty"`
	Status       string     `json:"status"`
	Goal         string     `json:"goal"`
	Cwd          string     `json:"cwd"`
	BaseBranch   string     `json:"baseBranch,omitempty"`
	BaseCommit   string     `json:"baseCommit,omitempty"`
	Budget       *RunBudget `json:"budget,omitempty"`
	MaxRounds    int        `json:"maxRounds,omitempty"`
	CurrentRound int        `json:"currentRound,omitempty"`
	Nodes        []RunNode  `json:"nodes"`
	Edges        []RunEdge  `json:"edges"`
	CreatedAt    string     `json:"createdAt"`
	UpdatedAt    string     `json:"updatedAt"`
}

type CreateRunNodeSpec struct {
	ID                string   `json:"id,omitempty"`
	Role              string   `json:"role,omitempty"`
	Title             string   `json:"title,omitempty"`
	AgentPreset       string   `json:"agentPreset"`
	PermissionProfile string   `json:"permissionProfile,omitempty"`
	UseWorktree       bool     `json:"useWorktree,omitempty"`
	Prompt            string   `json:"prompt,omitempty"`
	DependsOn         []string `json:"dependsOn,omitempty"`
	ExistingSessionID string   `json:"existingSessionId,omitempty"`
}

type CreateRunRequest struct {
	WorkspaceID     string              `json:"workspaceId,omitempty"`
	SourceSessionID string              `json:"sourceSessionId,omitempty"`
	Title           string              `json:"title,omitempty"`
	Topology        string              `json:"topology,omitempty"`
	PlaybookID      string              `json:"playbookId,omitempty"`
	Goal            string              `json:"goal"`
	Cwd             string              `json:"cwd,omitempty"`
	MaxRounds       int                 `json:"maxRounds,omitempty"`
	MaxCostUSD      float64             `json:"maxCostUsd,omitempty"`
	Nodes           []CreateRunNodeSpec `json:"nodes,omitempty"`
}

type SpawnRunNodeRequest struct {
	ID                string   `json:"id,omitempty"`
	Role              string   `json:"role,omitempty"`
	Title             string   `json:"title,omitempty"`
	AgentPreset       string   `json:"agentPreset"`
	PermissionProfile string   `json:"permissionProfile,omitempty"`
	UseWorktree       bool     `json:"useWorktree,omitempty"`
	Prompt            string   `json:"prompt,omitempty"`
	DependsOn         []string `json:"dependsOn,omitempty"`
	ParentNodeID      string   `json:"parentNodeId,omitempty"`
}

type PlaybookTemplate struct {
	ID          string              `json:"id"`
	Name        string              `json:"name"`
	Description string              `json:"description"`
	Topology    string              `json:"topology"`
	MaxRounds   int                 `json:"maxRounds,omitempty"`
	Source      string              `json:"source"` // "builtin" | "user" | "project"
	Nodes       []CreateRunNodeSpec `json:"nodes"`
}

func (b *sessionBus) loadPersistedRuns(stateDir string) {
	if stateDir == "" {
		return
	}
	root := filepath.Join(stateDir, "runs")
	entries, err := os.ReadDir(root)
	if err != nil {
		return
	}
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		raw, err := os.ReadFile(filepath.Join(root, entry.Name(), "manifest.json"))
		if err != nil {
			continue
		}
		var run AgentRun
		if err := json.Unmarshal(raw, &run); err != nil || run.ID == "" {
			continue
		}
		b.runs[run.ID] = &run
	}
}

func (h *Host) persistRunLocked(run *AgentRun) {
	if run == nil || run.ID == "" || h.dir == "" {
		return
	}
	dir := filepath.Join(h.dir, "runs", run.ID)
	if os.MkdirAll(dir, 0o700) != nil {
		return
	}
	_ = atomicJSON(filepath.Join(dir, "manifest.json"), run)
}

func cloneAgentRun(r *AgentRun) AgentRun {
	if r == nil {
		return AgentRun{}
	}
	cp := *r
	cp.Nodes = append([]RunNode(nil), r.Nodes...)
	cp.Edges = append([]RunEdge(nil), r.Edges...)
	if r.Budget != nil {
		b := *r.Budget
		cp.Budget = &b
	}
	return cp
}

func builtInPlaybooks() []PlaybookTemplate {
	return []PlaybookTemplate{
		{
			ID:          "heterogeneous_review",
			Name:        "Cross-Model Code Review",
			Description: "Review current changes with a complementary read-only agent and loop fixes until approved.",
			Topology:    "review_loop",
			MaxRounds:   3,
			Source:      "builtin",
			Nodes: []CreateRunNodeSpec{
				{ID: "reviewer", Role: "reviewer", Title: "Reviewer (Codex)", AgentPreset: "codex", PermissionProfile: permissionProfileReadOnly},
			},
		},
		{
			ID:          "parallel_fanout",
			Name:        "Parallel Feature Squad",
			Description: "Coordinator breaks the goal into isolated worktree workers and aggregates diffs.",
			Topology:    "fanout",
			Source:      "builtin",
			Nodes: []CreateRunNodeSpec{
				{ID: "lead", Role: "coordinator", Title: "Lead (Claude)", AgentPreset: "claude", PermissionProfile: permissionProfileFullAccess},
			},
		},
		{
			ID:          "multi_model_arena",
			Name:        "Multi-Model Arena (Best-of-N)",
			Description: "Run Claude Code and Codex side-by-side in isolated Git worktrees on the same goal, then compare diffs and adopt the winner.",
			Topology:    "arena",
			Source:      "builtin",
			Nodes: []CreateRunNodeSpec{
				{ID: "claude-contender", Role: "contender", Title: "Arena · Claude", AgentPreset: "claude", PermissionProfile: permissionProfileWorktreeAuto, UseWorktree: true},
				{ID: "codex-contender", Role: "contender", Title: "Arena · Codex", AgentPreset: "codex", PermissionProfile: permissionProfileWorktreeAuto, UseWorktree: true},
			},
		},
		{
			ID:          "code_and_test",
			Name:        "Implement + Automated Test Loop",
			Description: "Coder implements changes in an isolated worktree, then a tester agent validates and reports failures back.",
			Topology:    "review_loop",
			MaxRounds:   3,
			Source:      "builtin",
			Nodes: []CreateRunNodeSpec{
				{ID: "coder", Role: "worker", Title: "Coder (Claude)", AgentPreset: "claude", PermissionProfile: permissionProfileWorktreeAuto, UseWorktree: true},
				{ID: "tester", Role: "tester", Title: "Tester (Codex)", AgentPreset: "codex", PermissionProfile: permissionProfileReadOnly, DependsOn: []string{"coder"}},
			},
		},
	}
}

func (h *Host) listPlaybooks(cwd string) []PlaybookTemplate {
	result := builtInPlaybooks()
	loadDir := func(dir, source string) {
		entries, err := os.ReadDir(dir)
		if err != nil {
			return
		}
		for _, e := range entries {
			if e.IsDir() || !strings.HasSuffix(e.Name(), ".json") {
				continue
			}
			raw, err := os.ReadFile(filepath.Join(dir, e.Name()))
			if err != nil {
				continue
			}
			var tpl PlaybookTemplate
			if json.Unmarshal(raw, &tpl) == nil && tpl.ID != "" && tpl.Name != "" {
				tpl.Source = source
				result = append(result, tpl)
			}
		}
	}
	if home := h.userHomeDir(); home != "" {
		loadDir(filepath.Join(home, ".tentacle", "playbooks"), "user")
	}
	if cwd != "" && filepath.IsAbs(cwd) {
		loadDir(filepath.Join(cwd, ".tentacle", "playbooks"), "project")
	}
	return result
}

func buildRunSystemPrompt(runID, nodeID, role, topology string) string {
	var b strings.Builder
	b.WriteString(fmt.Sprintf("You are participating in Tentacle multi-agent run `%s` (node `%s`, role `%s`, topology `%s`). ", runID, nodeID, role, topology))
	b.WriteString("Use the Tentacle MCP tools (`tentacle_*`) or `tt` CLI to coordinate: ")
	switch role {
	case "coordinator":
		b.WriteString("break the task into independent subtasks, spawn isolated workers via `tentacle_spawn_worker` (with `useWorktree: true`), wait via `tentacle_wait_nodes`, share decisions via `tentacle_board_write`, and ask the user via `tentacle_ask_human` if blocked.")
	case "reviewer", "tester":
		b.WriteString("inspect changes via `tentacle_get_sibling_diff` and submit a structured verdict via `tentacle_submit_verdict` (`approve` or `request_changes`).")
	default:
		b.WriteString("check `tentacle_board_read` for shared conventions, report key findings via `tentacle_board_write`, and ask the user via `tentacle_ask_human` only if you hit a critical decision.")
	}
	return b.String()
}

func (h *Host) createAgentRun(ctx context.Context, req CreateRunRequest) (AgentRun, error) {
	if h.bus == nil {
		return AgentRun{}, errors.New("session bus unavailable")
	}
	goal := strings.TrimSpace(req.Goal)
	if goal == "" {
		return AgentRun{}, errors.New("goal is required")
	}

	wsID := strings.TrimSpace(req.WorkspaceID)
	cwd := strings.TrimSpace(req.Cwd)
	if req.SourceSessionID != "" {
		h.mu.Lock()
		if s := h.db.Sessions[req.SourceSessionID]; s != nil {
			if cwd == "" {
				cwd = s.Cwd
			}
			if wsID == "" {
				wsID, _, _ = h.sessionLocationLocked(req.SourceSessionID)
			}
		}
		h.mu.Unlock()
	}
	if cwd == "" {
		cwd, _ = os.UserHomeDir()
	}
	if !filepath.IsAbs(cwd) {
		return AgentRun{}, errors.New("cwd must be absolute")
	}

	// Expand playbook if requested and explicit nodes are empty.
	nodesSpec := req.Nodes
	topology := strings.TrimSpace(req.Topology)
	maxRounds := req.MaxRounds
	title := strings.TrimSpace(req.Title)
	if req.PlaybookID != "" {
		for _, pb := range h.listPlaybooks(cwd) {
			if pb.ID == req.PlaybookID {
				if len(nodesSpec) == 0 {
					nodesSpec = pb.Nodes
				}
				if topology == "" {
					topology = pb.Topology
				}
				if maxRounds == 0 {
					maxRounds = pb.MaxRounds
				}
				if title == "" {
					title = pb.Name
				}
				break
			}
		}
	}
	if topology == "" {
		topology = "custom"
	}
	if maxRounds <= 0 && topology == "review_loop" {
		maxRounds = 3
	}
	if title == "" {
		title = clampSnippet(goal, 48)
	}
	if len(nodesSpec) == 0 {
		return AgentRun{}, errors.New("at least one node or valid playbookId is required")
	}

	now := time.Now().UTC().Format(time.RFC3339Nano)
	runID := "run_" + strings.ReplaceAll(newID(), "-", "")[:12]
	run := &AgentRun{
		ID:           runID,
		WorkspaceID:  wsID,
		Title:        title,
		Topology:     topology,
		PlaybookID:   req.PlaybookID,
		Status:       runStatusRunning,
		Goal:         goal,
		Cwd:          cwd,
		BaseBranch:   resolveGitBranch(cwd),
		BaseCommit:   resolveGitHeadShort(cwd),
		MaxRounds:    maxRounds,
		CurrentRound: 1,
		Nodes:        make([]RunNode, 0, len(nodesSpec)),
		Edges:        []RunEdge{},
		CreatedAt:    now,
		UpdatedAt:    now,
	}
	if req.MaxCostUSD > 0 {
		run.Budget = &RunBudget{MaxCostUSD: req.MaxCostUSD}
	}

	// If sourceSessionID is provided for review_loop without an explicit coder node, attach it as the coder node.
	if topology == "review_loop" && req.SourceSessionID != "" {
		hasCoder := false
		for _, spec := range nodesSpec {
			if spec.Role == "worker" || spec.Role == "coder" || spec.ExistingSessionID == req.SourceSessionID {
				hasCoder = true
				break
			}
		}
		if !hasCoder {
			h.mu.Lock()
			srcSess := h.db.Sessions[req.SourceSessionID]
			var srcTitle, srcAgent, srcWT string
			if srcSess != nil {
				srcTitle = srcSess.Title
				srcAgent = srcSess.Agent
				if srcAgent == "" {
					srcAgent = srcSess.LastAgent
				}
				srcWT = srcSess.WorktreeID
				srcSess.RunID = runID
				srcSess.NodeID = "coder"
				srcSess.Role = "worker"
				_ = h.saveLocked()
			}
			h.mu.Unlock()
			run.Nodes = append(run.Nodes, RunNode{
				ID:                "coder",
				Role:              "worker",
				Title:             srcTitle,
				AgentPreset:       normalizePresetName(srcAgent),
				PermissionProfile: permissionProfileFullAccess,
				SessionID:         req.SourceSessionID,
				WorktreeID:        srcWT,
				Status:            nodeStatusCompleted,
				UpdatedAt:         now,
			})
		}
	}

	// Register run first so child sessions can reference it in env/IPC.
	h.bus.mu.Lock()
	h.bus.runs[runID] = run
	h.ensureBoardLocked(runID)
	h.persistRunLocked(run)
	h.bus.mu.Unlock()

	for i, spec := range nodesSpec {
		nodeID := strings.TrimSpace(spec.ID)
		if nodeID == "" {
			nodeID = fmt.Sprintf("node-%d", i+1)
		}
		role := strings.TrimSpace(spec.Role)
		if role == "" {
			role = "worker"
		}
		preset := normalizePresetName(spec.AgentPreset)
		if preset == "" {
			preset = "claude"
		}
		profile := normalizePermissionProfile(spec.PermissionProfile, spec.UseWorktree)
		if role == "reviewer" && spec.PermissionProfile == "" {
			profile = permissionProfileReadOnly
		}

		node := RunNode{
			ID:                nodeID,
			Role:              role,
			Title:             strings.TrimSpace(spec.Title),
			AgentPreset:       preset,
			PermissionProfile: profile,
			DependsOn:         spec.DependsOn,
			Status:            nodeStatusPending,
			UpdatedAt:         now,
		}
		if node.Title == "" {
			node.Title = fmt.Sprintf("%s (%s)", role, preset)
		}

		for _, dep := range spec.DependsOn {
			run.Edges = append(run.Edges, RunEdge{FromNodeID: dep, ToNodeID: nodeID, Kind: "depends_on"})
		}
		if topology == "review_loop" && role == "reviewer" && len(run.Nodes) > 0 && run.Nodes[0].ID == "coder" {
			run.Edges = append(run.Edges, RunEdge{FromNodeID: "coder", ToNodeID: nodeID, Kind: "review"})
		}

		// Launch immediately if no pending dependencies.
		if len(spec.DependsOn) == 0 {
			if err := h.launchRunNode(ctx, run, &node, spec.UseWorktree, spec.Prompt); err != nil {
				node.Status = nodeStatusFailed
				node.Summary = err.Error()
			}
		}

		h.bus.mu.Lock()
		run.Nodes = append(run.Nodes, node)
		run.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
		h.persistRunLocked(run)
		h.bus.mu.Unlock()
	}

	h.bus.mu.Lock()
	snap := cloneAgentRun(run)
	h.bus.mu.Unlock()

	h.publishBusEvent(BusEvent{
		Type:        "run.updated",
		WorkspaceID: snap.WorkspaceID,
		Payload:     snap,
	})
	return snap, nil
}

func (h *Host) launchRunNode(ctx context.Context, run *AgentRun, node *RunNode, useWorktree bool, customPrompt string) error {
	launchCwd := run.Cwd
	if useWorktree {
		wt, err := h.createWorktree(ctx, CreateWorktreeRequest{
			Cwd:    run.Cwd,
			Role:   node.ID,
			RunID:  run.ID,
			NodeID: node.ID,
		})
		if err != nil {
			return err
		}
		node.WorktreeID = wt.ID
		node.WorktreeBranch = wt.Branch
		node.WorktreePort = wt.Port
		launchCwd = wt.Path
	}

	prompt := strings.TrimSpace(customPrompt)
	if prompt == "" {
		prompt = fmt.Sprintf("[Tentacle Run %s · %s] Goal: %s", run.ID, node.Role, run.Goal)
	}
	sysAppend := buildRunSystemPrompt(run.ID, node.ID, node.Role, run.Topology)

	cmd := h.buildPresetLaunchCommandWithOptions(PresetLaunchOptions{
		Preset:             node.AgentPreset,
		PermissionProfile:  node.PermissionProfile,
		BootstrapPrompt:    prompt,
		SystemPromptAppend: sysAppend,
		EnableMCP:          h.relaySettings().Policy != relayPolicyOff,
	})

	sess, err := h.spawnManagedSession(managedSessionSpec{
		WorkspaceID:       run.WorkspaceID,
		Title:             node.Title,
		Cwd:               launchCwd,
		Command:           cmd,
		RunID:             run.ID,
		NodeID:            node.ID,
		Role:              node.Role,
		WorktreeID:        node.WorktreeID,
		PermissionProfile: node.PermissionProfile,
	})
	if err != nil {
		return err
	}
	node.SessionID = sess.ID
	node.Status = nodeStatusRunning
	node.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
	_, _ = h.setSessionAlias(sess.ID, sanitizeSlug(node.ID))
	return nil
}

func (h *Host) spawnNodeInRun(ctx context.Context, runID string, req SpawnRunNodeRequest) (AgentRun, RunNode, error) {
	if h.bus == nil {
		return AgentRun{}, RunNode{}, errors.New("session bus unavailable")
	}
	h.bus.mu.Lock()
	run := h.bus.runs[runID]
	if run == nil {
		h.bus.mu.Unlock()
		return AgentRun{}, RunNode{}, errors.New("run not found")
	}
	if run.Status == runStatusCancelled || run.Status == runStatusCompleted {
		h.bus.mu.Unlock()
		return AgentRun{}, RunNode{}, fmt.Errorf("run is already %s", run.Status)
	}
	if run.Budget != nil && run.Budget.Exceeded {
		h.bus.mu.Unlock()
		return AgentRun{}, RunNode{}, errors.New("run budget exceeded; user approval required to spawn more nodes")
	}
	nextIndex := len(run.Nodes) + 1
	runCopy := cloneAgentRun(run)
	h.bus.mu.Unlock()

	nodeID := strings.TrimSpace(req.ID)
	if nodeID == "" {
		nodeID = fmt.Sprintf("worker-%d", nextIndex)
	}
	role := strings.TrimSpace(req.Role)
	if role == "" {
		role = "worker"
	}
	preset := normalizePresetName(req.AgentPreset)
	if preset == "" {
		preset = "claude"
	}
	profile := normalizePermissionProfile(req.PermissionProfile, req.UseWorktree)
	if role == "reviewer" && req.PermissionProfile == "" {
		profile = permissionProfileReadOnly
	}
	title := strings.TrimSpace(req.Title)
	if title == "" {
		title = fmt.Sprintf("%s (%s)", nodeID, preset)
	}
	node := RunNode{
		ID:                nodeID,
		Role:              role,
		Title:             title,
		AgentPreset:       preset,
		PermissionProfile: profile,
		DependsOn:         req.DependsOn,
		Status:            nodeStatusPending,
		UpdatedAt:         time.Now().UTC().Format(time.RFC3339Nano),
	}

	if err := h.launchRunNode(ctx, &runCopy, &node, req.UseWorktree, req.Prompt); err != nil {
		return AgentRun{}, RunNode{}, err
	}

	h.bus.mu.Lock()
	liveRun := h.bus.runs[runID]
	if liveRun == nil {
		h.bus.mu.Unlock()
		return AgentRun{}, RunNode{}, errors.New("run disappeared")
	}
	liveRun.Nodes = append(liveRun.Nodes, node)
	if req.ParentNodeID != "" {
		liveRun.Edges = append(liveRun.Edges, RunEdge{
			FromNodeID: req.ParentNodeID,
			ToNodeID:   node.ID,
			Kind:       "spawn",
		})
	}
	liveRun.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
	h.persistRunLocked(liveRun)
	snap := cloneAgentRun(liveRun)
	h.bus.mu.Unlock()

	h.publishBusEvent(BusEvent{
		Type:        "node.updated",
		WorkspaceID: snap.WorkspaceID,
		SessionID:   node.SessionID,
		Payload:     map[string]any{"runId": snap.ID, "node": node},
	})
	h.publishBusEvent(BusEvent{
		Type:        "run.updated",
		WorkspaceID: snap.WorkspaceID,
		Payload:     snap,
	})
	return snap, node, nil
}

func (h *Host) submitNodeVerdict(runID, callerSessionID, verdict, summary string, findings []string) (AgentRun, error) {
	if h.bus == nil {
		return AgentRun{}, errors.New("session bus unavailable")
	}
	v := strings.ToLower(strings.TrimSpace(verdict))
	switch v {
	case "approve", "request_changes", "blocked":
	default:
		return AgentRun{}, errors.New("verdict must be approve, request_changes, or blocked")
	}

	now := time.Now().UTC().Format(time.RFC3339Nano)
	var coderSessionID string
	var shouldLoop bool
	var shouldNotifyReady bool
	var runSnap AgentRun

	h.bus.mu.Lock()
	run := h.bus.runs[runID]
	if run == nil {
		h.bus.mu.Unlock()
		return AgentRun{}, errors.New("run not found")
	}
	for i := range run.Nodes {
		if run.Nodes[i].SessionID == callerSessionID || (callerSessionID == "" && run.Nodes[i].Role == "reviewer") {
			run.Nodes[i].Verdict = v
			run.Nodes[i].Summary = clampSnippet(summary, 2000)
			run.Nodes[i].Status = nodeStatusCompleted
			run.Nodes[i].UpdatedAt = now
		}
		if run.Nodes[i].Role == "worker" || run.Nodes[i].ID == "coder" {
			coderSessionID = run.Nodes[i].SessionID
		}
	}

	switch v {
	case "approve":
		run.Status = runStatusReadyToMerge
		shouldNotifyReady = true
	case "request_changes":
		if run.Topology == "review_loop" && coderSessionID != "" && (run.MaxRounds == 0 || run.CurrentRound < run.MaxRounds) {
			run.CurrentRound++
			run.Status = runStatusRunning
			shouldLoop = true
			for i := range run.Nodes {
				if run.Nodes[i].SessionID == coderSessionID {
					run.Nodes[i].Status = nodeStatusRunning
					run.Nodes[i].UpdatedAt = now
				}
			}
		} else {
			run.Status = runStatusWaitingHuman
			shouldNotifyReady = true
		}
	case "blocked":
		run.Status = runStatusWaitingHuman
		shouldNotifyReady = true
	}

	run.UpdatedAt = now
	h.persistRunLocked(run)
	runSnap = cloneAgentRun(run)
	h.bus.mu.Unlock()

	if shouldLoop && coderSessionID != "" {
		var fb strings.Builder
		fb.WriteString(fmt.Sprintf("[Tentacle Review Round %d/%d — Changes Requested]\n", runSnap.CurrentRound-1, runSnap.MaxRounds))
		if summary != "" {
			fb.WriteString("Summary: " + summary + "\n")
		}
		for i, f := range findings {
			fb.WriteString(fmt.Sprintf("%d. %s\n", i+1, f))
		}
		fb.WriteString("Please fix the review findings above.")
		_, _ = h.sendTabMessage(callerSessionID, coderSessionID, "text", fb.String(), "", "")
		_, _, _ = h.injectPromptToSession(coderSessionID, fb.String(), false)
	}

	if shouldNotifyReady {
		title := fmt.Sprintf("Review verdict: %s (%s)", v, runSnap.Title)
		_, _ = h.createAttentionItem(CreateAttentionRequest{
			Kind:        "review_ready",
			Priority:    "high",
			WorkspaceID: runSnap.WorkspaceID,
			RunID:       runSnap.ID,
			SessionID:   callerSessionID,
			Title:       title,
			Body:        summary,
		})
	}

	h.publishBusEvent(BusEvent{
		Type:        "run.updated",
		WorkspaceID: runSnap.WorkspaceID,
		Payload:     runSnap,
	})
	return runSnap, nil
}

func (h *Host) broadcastToRun(runID, body string) (int, error) {
	if h.bus == nil {
		return 0, errors.New("session bus unavailable")
	}
	body = strings.TrimSpace(body)
	if body == "" {
		return 0, errors.New("broadcast body is required")
	}
	h.bus.mu.Lock()
	run := h.bus.runs[runID]
	if run == nil {
		h.bus.mu.Unlock()
		return 0, errors.New("run not found")
	}
	var targetSessions []string
	for _, n := range run.Nodes {
		if n.SessionID != "" && (n.Status == nodeStatusRunning || n.Status == nodeStatusWaitingHuman) {
			targetSessions = append(targetSessions, n.SessionID)
		}
	}
	h.bus.mu.Unlock()

	delivered := 0
	tagged := fmt.Sprintf("[Broadcast to Run %s] %s", runID, body)
	for _, sid := range targetSessions {
		if _, err := h.sendTabMessage("", sid, "signal", tagged, "", ""); err == nil {
			delivered++
		}
		_, _, _ = h.injectPromptToSession(sid, tagged, false)
	}
	return delivered, nil
}

func (h *Host) abortAgentRun(ctx context.Context, runID string, cleanupWorktrees bool) (AgentRun, error) {
	if h.bus == nil {
		return AgentRun{}, errors.New("session bus unavailable")
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	h.bus.mu.Lock()
	run := h.bus.runs[runID]
	if run == nil {
		h.bus.mu.Unlock()
		return AgentRun{}, errors.New("run not found")
	}
	var sessionIDs []string
	var worktreeIDs []string
	run.Status = runStatusCancelled
	run.UpdatedAt = now
	for i := range run.Nodes {
		if run.Nodes[i].Status == nodeStatusRunning || run.Nodes[i].Status == nodeStatusPending || run.Nodes[i].Status == nodeStatusWaitingHuman {
			run.Nodes[i].Status = nodeStatusCancelled
			run.Nodes[i].UpdatedAt = now
		}
		if run.Nodes[i].SessionID != "" {
			sessionIDs = append(sessionIDs, run.Nodes[i].SessionID)
		}
		if run.Nodes[i].WorktreeID != "" {
			worktreeIDs = append(worktreeIDs, run.Nodes[i].WorktreeID)
		}
	}
	h.persistRunLocked(run)
	snap := cloneAgentRun(run)
	h.bus.mu.Unlock()

	for _, sid := range sessionIDs {
		h.revokeSessionBusState(sid)
		h.mu.Lock()
		s := h.db.Sessions[sid]
		ptyID := uint32(0)
		if s != nil && s.State == "running" {
			ptyID = s.PtyID
		}
		h.mu.Unlock()
		if ptyID != 0 && h.ptyClient != nil {
			_ = h.ptyClient.Dispose(ptyID, 500)
		}
	}
	if cleanupWorktrees {
		for _, wtID := range worktreeIDs {
			_, _ = h.mergeWorktree(ctx, wtID, MergeWorktreeRequest{Mode: "discard"})
		}
	}

	h.publishBusEvent(BusEvent{
		Type:        "run.updated",
		WorkspaceID: snap.WorkspaceID,
		Payload:     snap,
	})
	return snap, nil
}

func (h *Host) maybeResumeRunAfterAttention(runID, nodeID, sessionID string) {
	if h.bus == nil {
		return
	}
	h.bus.mu.Lock()
	run := h.bus.runs[runID]
	if run == nil || run.Status != runStatusWaitingHuman {
		h.bus.mu.Unlock()
		return
	}
	hasOtherOpen := false
	for _, att := range h.bus.attention {
		if att.RunID == runID && att.Status == attentionStatusOpen &&
			(att.Kind == "question" || att.Kind == "approval" || att.Kind == "budget") {
			hasOtherOpen = true
			break
		}
	}
	if hasOtherOpen {
		h.bus.mu.Unlock()
		return
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	run.Status = runStatusRunning
	run.UpdatedAt = now
	for i := range run.Nodes {
		if run.Nodes[i].Status == nodeStatusWaitingHuman &&
			((nodeID != "" && run.Nodes[i].ID == nodeID) || (sessionID != "" && run.Nodes[i].SessionID == sessionID)) {
			run.Nodes[i].Status = nodeStatusRunning
			run.Nodes[i].UpdatedAt = now
		}
	}
	h.persistRunLocked(run)
	snap := cloneAgentRun(run)
	h.bus.mu.Unlock()

	h.publishBusEvent(BusEvent{
		Type:        "run.updated",
		WorkspaceID: snap.WorkspaceID,
		Payload:     snap,
	})
}

func (h *Host) listAgentRuns(workspaceID, status string) []AgentRun {
	if h.bus == nil {
		return []AgentRun{}
	}
	h.bus.mu.Lock()
	out := make([]AgentRun, 0, len(h.bus.runs))
	for _, r := range h.bus.runs {
		if workspaceID != "" && r.WorkspaceID != workspaceID {
			continue
		}
		if status != "" && r.Status != status {
			continue
		}
		out = append(out, cloneAgentRun(r))
	}
	h.bus.mu.Unlock()
	sort.Slice(out, func(i, j int) bool {
		return out[i].CreatedAt > out[j].CreatedAt
	})
	return out
}

func (h *Host) getAgentRun(runID string) (AgentRun, bool) {
	if h.bus == nil {
		return AgentRun{}, false
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	r := h.bus.runs[runID]
	if r == nil {
		return AgentRun{}, false
	}
	return cloneAgentRun(r), true
}

func (h *Host) findRunForSession(sessionID string) (string, string) {
	if h.bus == nil || sessionID == "" {
		return "", ""
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	for _, r := range h.bus.runs {
		for _, n := range r.Nodes {
			if n.SessionID == sessionID {
				return r.ID, n.ID
			}
		}
	}
	return "", ""
}

// syncRunNodeActivity updates RunNode status on session completion/idle and
// enforces Run-level budget & stall guardrails.
func (h *Host) checkRunBudgetsAndStalls() {
	if h.bus == nil || h.closed.Load() {
		return
	}
	h.mu.Lock()
	sessionCosts := make(map[string]float64, len(h.db.Sessions))
	sessionStates := make(map[string]string, len(h.db.Sessions))
	for sid, s := range h.db.Sessions {
		if s == nil {
			continue
		}
		sessionStates[sid] = s.State
		if s.TokenUsage != nil {
			sessionCosts[sid] = s.TokenUsage.EstimatedCostUSD
		}
	}
	h.mu.Unlock()

	h.outputMu.Lock()
	lastOutputs := make(map[string]time.Time, len(h.lastOutputAt))
	for sid, t := range h.lastOutputAt {
		lastOutputs[sid] = t
	}
	h.outputMu.Unlock()

	now := time.Now()
	var budgetWarnings []AgentRun
	var budgetExceeded []AgentRun
	var stallAlerts []struct {
		run  AgentRun
		node RunNode
	}
	var updatedRuns []AgentRun

	h.bus.mu.Lock()
	for _, run := range h.bus.runs {
		if run.Status == runStatusCompleted || run.Status == runStatusCancelled || run.Status == runStatusFailed {
			continue
		}
		changed := false
		var totalCost float64
		allDone := len(run.Nodes) > 0
		for i := range run.Nodes {
			n := &run.Nodes[i]
			if n.SessionID != "" {
				if c := sessionCosts[n.SessionID]; c > 0 && c != n.CostUSD {
					n.CostUSD = c
					changed = true
				}
				if st := sessionStates[n.SessionID]; st == "exited" && n.Status == nodeStatusRunning {
					n.Status = nodeStatusCompleted
					n.UpdatedAt = now.UTC().Format(time.RFC3339Nano)
					changed = true
				}
				// Stall detection for long-running silent nodes.
				if n.Status == nodeStatusRunning && !n.StallAlerted {
					lastOut := lastOutputs[n.SessionID]
					if !lastOut.IsZero() && now.Sub(lastOut) > defaultStallThreshold {
						n.StallAlerted = true
						changed = true
						stallAlerts = append(stallAlerts, struct {
							run  AgentRun
							node RunNode
						}{run: cloneAgentRun(run), node: *n})
					}
				}
			}
			totalCost += n.CostUSD
			if n.Status != nodeStatusCompleted {
				allDone = false
			}
		}

		if run.Budget != nil && run.Budget.MaxCostUSD > 0 {
			if totalCost != run.Budget.SpentCostUSD {
				run.Budget.SpentCostUSD = totalCost
				changed = true
			}
			if !run.Budget.WarnedAt80 && totalCost >= run.Budget.MaxCostUSD*0.8 {
				run.Budget.WarnedAt80 = true
				changed = true
				budgetWarnings = append(budgetWarnings, cloneAgentRun(run))
			}
			if !run.Budget.Exceeded && totalCost >= run.Budget.MaxCostUSD {
				run.Budget.Exceeded = true
				run.Status = runStatusWaitingHuman
				changed = true
				budgetExceeded = append(budgetExceeded, cloneAgentRun(run))
			}
		}

		if allDone && run.Status == runStatusRunning && (run.Topology == "arena" || run.Topology == "fanout") {
			run.Status = runStatusReadyToMerge
			run.UpdatedAt = now.UTC().Format(time.RFC3339Nano)
			changed = true
		}

		if changed {
			h.persistRunLocked(run)
			updatedRuns = append(updatedRuns, cloneAgentRun(run))
		}
	}
	h.bus.mu.Unlock()

	for _, r := range budgetWarnings {
		h.publishBusEvent(BusEvent{Type: "budget.warning", WorkspaceID: r.WorkspaceID, Payload: r})
	}
	for _, r := range budgetExceeded {
		_, _ = h.createAttentionItem(CreateAttentionRequest{
			Kind:        "budget",
			Priority:    "high",
			WorkspaceID: r.WorkspaceID,
			RunID:       r.ID,
			Title:       fmt.Sprintf("Budget reached for %s ($%.2f / $%.2f)", r.Title, r.Budget.SpentCostUSD, r.Budget.MaxCostUSD),
			Body:        "Automatic spawning has been paused. Increase the budget or abort the run.",
			CostUSD:     r.Budget.SpentCostUSD,
		})
	}
	for _, st := range stallAlerts {
		_, _ = h.createAttentionItem(CreateAttentionRequest{
			Kind:        "stall",
			Priority:    "high",
			WorkspaceID: st.run.WorkspaceID,
			RunID:       st.run.ID,
			NodeID:      st.node.ID,
			SessionID:   st.node.SessionID,
			Title:       fmt.Sprintf("Node %s may be stalled", st.node.Title),
			Body:        "No output received for over 10 minutes while running.",
		})
	}
	for _, r := range updatedRuns {
		h.publishBusEvent(BusEvent{Type: "run.updated", WorkspaceID: r.WorkspaceID, Payload: r})
	}
}

// REST handlers for /v1/runs, /v1/runs/{id}/..., and /v1/playbooks

func (h *Host) playbooksHandler(w http.ResponseWriter, r *http.Request) {
	cwd := strings.TrimSpace(r.URL.Query().Get("cwd"))
	writeJSON(w, 200, map[string]any{"playbooks": h.listPlaybooks(cwd)})
}

func (h *Host) runsHandler(w http.ResponseWriter, r *http.Request) {
	if r.Method == "GET" {
		wsID := strings.TrimSpace(r.URL.Query().Get("workspaceId"))
		status := strings.TrimSpace(r.URL.Query().Get("status"))
		writeJSON(w, 200, map[string]any{"runs": h.listAgentRuns(wsID, status)})
		return
	}
	if r.Method == "POST" {
		var req CreateRunRequest
		if !decode(w, r, &req) {
			return
		}
		run, err := h.createAgentRun(r.Context(), req)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 201, map[string]any{"run": run})
		return
	}
	fail(w, 405, "INVALID_REQUEST", "Method not allowed")
}

func (h *Host) runByIDHandler(w http.ResponseWriter, r *http.Request, parts []string) {
	if len(parts) == 0 || parts[0] == "" {
		fail(w, 404, "NOT_FOUND", "Unknown run route")
		return
	}
	runID := parts[0]
	if len(parts) == 1 && r.Method == "GET" {
		run, ok := h.getAgentRun(runID)
		if !ok {
			fail(w, 404, "NOT_FOUND", "Run not found")
			return
		}
		board, _ := h.getRunBlackboard(runID)
		writeJSON(w, 200, map[string]any{"run": run, "board": board})
		return
	}
	if len(parts) == 2 {
		switch parts[1] {
		case "board":
			h.runBoardHandler(w, r, runID)
			return
		case "nodes":
			if r.Method != "POST" {
				fail(w, 405, "INVALID_REQUEST", "Method not allowed")
				return
			}
			var req SpawnRunNodeRequest
			if !decode(w, r, &req) {
				return
			}
			run, node, err := h.spawnNodeInRun(r.Context(), runID, req)
			if err != nil {
				fail(w, 400, "INVALID_REQUEST", err.Error())
				return
			}
			writeJSON(w, 201, map[string]any{"run": run, "node": node})
			return
		case "broadcast":
			if r.Method != "POST" {
				fail(w, 405, "INVALID_REQUEST", "Method not allowed")
				return
			}
			var req struct {
				Body string `json:"body"`
			}
			if !decode(w, r, &req) {
				return
			}
			count, err := h.broadcastToRun(runID, req.Body)
			if err != nil {
				fail(w, 400, "INVALID_REQUEST", err.Error())
				return
			}
			writeJSON(w, 200, map[string]any{"delivered": count})
			return
		case "abort":
			if r.Method != "POST" {
				fail(w, 405, "INVALID_REQUEST", "Method not allowed")
				return
			}
			cleanup := r.URL.Query().Get("cleanupWorktrees") == "1" || r.URL.Query().Get("cleanupWorktrees") == "true"
			run, err := h.abortAgentRun(r.Context(), runID, cleanup)
			if err != nil {
				fail(w, 404, "NOT_FOUND", err.Error())
				return
			}
			writeJSON(w, 200, map[string]any{"run": run})
			return
		case "verdict":
			if r.Method != "POST" {
				fail(w, 405, "INVALID_REQUEST", "Method not allowed")
				return
			}
			var req struct {
				SessionID string   `json:"sessionId,omitempty"`
				Verdict   string   `json:"verdict"`
				Summary   string   `json:"summary,omitempty"`
				Findings  []string `json:"findings,omitempty"`
			}
			if !decode(w, r, &req) {
				return
			}
			run, err := h.submitNodeVerdict(runID, req.SessionID, req.Verdict, req.Summary, req.Findings)
			if err != nil {
				fail(w, 400, "INVALID_REQUEST", err.Error())
				return
			}
			writeJSON(w, 200, map[string]any{"run": run})
			return
		}
	}
	fail(w, 404, "NOT_FOUND", "Unknown run route")
}
