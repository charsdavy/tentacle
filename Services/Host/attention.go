package main

import (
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
	attentionStatusOpen      = "open"
	attentionStatusResolved  = "resolved"
	attentionStatusDismissed = "dismissed"

	maxAttentionItems = 256
)

type AttentionOption struct {
	ID          string `json:"id"`
	Label       string `json:"label"`
	Description string `json:"description,omitempty"`
	Recommended bool   `json:"recommended,omitempty"`
}

type AttentionItem struct {
	ID                string            `json:"id"`
	Kind              string            `json:"kind"`     // "question" | "approval" | "completed" | "review_ready" | "budget" | "stall" | "error"
	Status            string            `json:"status"`   // "open" | "resolved" | "dismissed"
	Priority          string            `json:"priority"` // "high" | "normal"
	WorkspaceID       string            `json:"workspaceId,omitempty"`
	RunID             string            `json:"runId,omitempty"`
	NodeID            string            `json:"nodeId,omitempty"`
	SessionID         string            `json:"sessionId,omitempty"`
	SessionTitle      string            `json:"sessionTitle,omitempty"`
	Agent             string            `json:"agent,omitempty"`
	HandoffID         string            `json:"handoffId,omitempty"`
	Title             string            `json:"title"`
	Body              string            `json:"body,omitempty"`
	Options           []AttentionOption `json:"options,omitempty"`
	RecommendedOption string            `json:"recommendedOption,omitempty"`
	DiffSummary       *diffSummary      `json:"diffSummary,omitempty"`
	CostUSD           float64           `json:"costUsd,omitempty"`
	ResponseText      string            `json:"responseText,omitempty"`
	SelectedOption    string            `json:"selectedOption,omitempty"`
	CreatedAt         string            `json:"createdAt"`
	ResolvedAt        string            `json:"resolvedAt,omitempty"`
}

type CreateAttentionRequest struct {
	Kind        string            `json:"kind,omitempty"`
	Priority    string            `json:"priority,omitempty"`
	WorkspaceID string            `json:"workspaceId,omitempty"`
	RunID       string            `json:"runId,omitempty"`
	NodeID      string            `json:"nodeId,omitempty"`
	SessionID   string            `json:"sessionId,omitempty"`
	HandoffID   string            `json:"handoffId,omitempty"`
	Title       string            `json:"title"`
	Body        string            `json:"body,omitempty"`
	Options     []AttentionOption `json:"options,omitempty"`
	DiffSummary *diffSummary      `json:"diffSummary,omitempty"`
	CostUSD     float64           `json:"costUsd,omitempty"`
}

type RespondAttentionRequest struct {
	Action         string `json:"action,omitempty"` // "respond" (default) | "approve" | "reject" | "dismiss"
	SelectedOption string `json:"selectedOption,omitempty"`
	ResponseText   string `json:"responseText,omitempty"`
}

func (b *sessionBus) loadPersistedAttention(stateDir string) {
	if stateDir == "" {
		return
	}
	raw, err := os.ReadFile(filepath.Join(stateDir, "attention", "index.json"))
	if err != nil {
		return
	}
	var list []*AttentionItem
	if err := json.Unmarshal(raw, &list); err != nil {
		return
	}
	for _, item := range list {
		if item != nil && item.ID != "" {
			b.attention[item.ID] = item
		}
	}
}

func (b *sessionBus) persistAttentionLocked() {
	if b.stateDir == "" {
		return
	}
	dir := filepath.Join(b.stateDir, "attention")
	if os.MkdirAll(dir, 0o700) != nil {
		return
	}
	list := make([]*AttentionItem, 0, len(b.attention))
	for _, item := range b.attention {
		list = append(list, item)
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].CreatedAt > list[j].CreatedAt
	})
	if len(list) > maxAttentionItems {
		for _, drop := range list[maxAttentionItems:] {
			delete(b.attention, drop.ID)
		}
		list = list[:maxAttentionItems]
	}
	_ = atomicJSON(filepath.Join(dir, "index.json"), list)
}

func (h *Host) createAttentionItem(req CreateAttentionRequest) (AttentionItem, error) {
	if h.bus == nil {
		return AttentionItem{}, errors.New("session bus unavailable")
	}
	title := strings.TrimSpace(req.Title)
	if title == "" {
		return AttentionItem{}, errors.New("attention title is required")
	}
	kind := strings.TrimSpace(req.Kind)
	if kind == "" {
		kind = "question"
	}
	priority := strings.TrimSpace(req.Priority)
	if priority == "" {
		if kind == "question" || kind == "approval" || kind == "budget" || kind == "error" || kind == "stall" {
			priority = "high"
		} else {
			priority = "normal"
		}
	}

	wsID := req.WorkspaceID
	runID := req.RunID
	nodeID := req.NodeID
	var sessTitle, agent string
	if req.SessionID != "" {
		h.mu.Lock()
		if s := h.db.Sessions[req.SessionID]; s != nil {
			sessTitle = s.Title
			agent = s.Agent
			if agent == "" {
				agent = s.LastAgent
			}
			if runID == "" {
				runID = s.RunID
			}
			if nodeID == "" {
				nodeID = s.NodeID
			}
			if wsID == "" {
				wsID, _, _ = h.sessionLocationLocked(req.SessionID)
			}
		}
		h.mu.Unlock()
	}

	recommended := ""
	opts := make([]AttentionOption, 0, len(req.Options))
	for i, o := range req.Options {
		label := strings.TrimSpace(o.Label)
		if label == "" {
			continue
		}
		id := strings.TrimSpace(o.ID)
		if id == "" {
			id = fmt.Sprintf("opt_%d", i+1)
		}
		if o.Recommended && recommended == "" {
			recommended = id
		}
		opts = append(opts, AttentionOption{
			ID:          id,
			Label:       label,
			Description: strings.TrimSpace(o.Description),
			Recommended: o.Recommended,
		})
	}

	now := time.Now().UTC().Format(time.RFC3339Nano)
	item := &AttentionItem{
		ID:                "att_" + strings.ReplaceAll(newID(), "-", "")[:12],
		Kind:              kind,
		Status:            attentionStatusOpen,
		Priority:          priority,
		WorkspaceID:       wsID,
		RunID:             runID,
		NodeID:            nodeID,
		SessionID:         req.SessionID,
		SessionTitle:      sessTitle,
		Agent:             agent,
		HandoffID:         req.HandoffID,
		Title:             clampSnippet(title, 200),
		Body:              clampSnippet(req.Body, 4000),
		Options:           opts,
		RecommendedOption: recommended,
		DiffSummary:       req.DiffSummary,
		CostUSD:           req.CostUSD,
		CreatedAt:         now,
	}

	h.bus.mu.Lock()
	h.bus.attention[item.ID] = item
	h.bus.persistAttentionLocked()
	// If tied to a run node, mark the node/run waiting_human when it blocks progress.
	if runID != "" && (kind == "question" || kind == "approval" || kind == "budget") {
		if run := h.bus.runs[runID]; run != nil && run.Status == runStatusRunning {
			run.Status = runStatusWaitingHuman
			run.UpdatedAt = now
			for i := range run.Nodes {
				if (nodeID != "" && run.Nodes[i].ID == nodeID) || (req.SessionID != "" && run.Nodes[i].SessionID == req.SessionID) {
					run.Nodes[i].Status = nodeStatusWaitingHuman
				}
			}
			h.persistRunLocked(run)
		}
	}
	snap := *item
	h.bus.mu.Unlock()

	h.publishBusEvent(BusEvent{
		Type:        "attention.created",
		WorkspaceID: snap.WorkspaceID,
		SessionID:   snap.SessionID,
		HandoffID:   snap.HandoffID,
		Payload:     snap,
	})
	return snap, nil
}

func (h *Host) listAttentionItems(status, workspaceID, runID string) []AttentionItem {
	if h.bus == nil {
		return []AttentionItem{}
	}
	h.bus.mu.Lock()
	out := make([]AttentionItem, 0, len(h.bus.attention))
	for _, item := range h.bus.attention {
		if status != "" && item.Status != status {
			continue
		}
		if workspaceID != "" && item.WorkspaceID != workspaceID {
			continue
		}
		if runID != "" && item.RunID != runID {
			continue
		}
		out = append(out, *item)
	}
	h.bus.mu.Unlock()

	sort.Slice(out, func(i, j int) bool {
		if out[i].Status != out[j].Status {
			return out[i].Status == attentionStatusOpen
		}
		if out[i].Priority != out[j].Priority {
			return out[i].Priority == "high"
		}
		return out[i].CreatedAt > out[j].CreatedAt
	})
	return out
}

func (h *Host) getAttentionItem(id string) (AttentionItem, bool) {
	if h.bus == nil {
		return AttentionItem{}, false
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	item := h.bus.attention[id]
	if item == nil {
		return AttentionItem{}, false
	}
	return *item, true
}

var errAttentionClosed = errors.New("attention item already handled")

func (h *Host) respondAttentionItem(id string, req RespondAttentionRequest) (AttentionItem, error) {
	if h.bus == nil {
		return AttentionItem{}, errors.New("session bus unavailable")
	}
	action := strings.ToLower(strings.TrimSpace(req.Action))
	if action == "" {
		action = "respond"
	}

	now := time.Now().UTC().Format(time.RFC3339Nano)
	h.bus.mu.Lock()
	item := h.bus.attention[id]
	if item == nil {
		h.bus.mu.Unlock()
		return AttentionItem{}, errors.New("attention item not found")
	}
	if item.Status != attentionStatusOpen {
		h.bus.mu.Unlock()
		return AttentionItem{}, errAttentionClosed
	}
	if action == "dismiss" {
		item.Status = attentionStatusDismissed
	} else {
		item.Status = attentionStatusResolved
	}
	item.SelectedOption = strings.TrimSpace(req.SelectedOption)
	item.ResponseText = strings.TrimSpace(req.ResponseText)
	item.ResolvedAt = now
	h.bus.persistAttentionLocked()
	snap := *item
	h.bus.mu.Unlock()

	// Resume run status if no other open blocking attention items exist for the run.
	if snap.RunID != "" {
		h.maybeResumeRunAfterAttention(snap.RunID, snap.NodeID, snap.SessionID)
	}

	// If tied to a confirm-deferred handoff, approve or cancel it directly.
	if snap.HandoffID != "" {
		switch action {
		case "approve":
			_, _ = h.deliverHandoff(snap.HandoffID, true, "attention_approve", nil)
		case "reject":
			_, _ = h.updateHandoffStatus(snap.HandoffID, "cancel", "user", "", snap.ResponseText)
		}
	}

	// Deliver answer text to the waiting session (IPC waiter wakes via attention.resolved event;
	// if no IPC waiter is listening, deliver directly into session mailbox + PTY).
	replyLine := formatAttentionAnswerText(snap)
	if action != "dismiss" && snap.SessionID != "" && replyLine != "" {
		_, _ = h.sendTabMessage("", snap.SessionID, "reply", replyLine, snap.HandoffID, "")
		if !h.hasActiveIPCWaiter(snap.SessionID) {
			_, _, _ = h.injectPromptToSession(snap.SessionID, replyLine, false)
		}
	}

	h.publishBusEvent(BusEvent{
		Type:        "attention.resolved",
		WorkspaceID: snap.WorkspaceID,
		SessionID:   snap.SessionID,
		HandoffID:   snap.HandoffID,
		Payload:     snap,
	})
	return snap, nil
}

func formatAttentionAnswerText(item AttentionItem) string {
	var parts []string
	if item.SelectedOption != "" {
		label := item.SelectedOption
		for _, opt := range item.Options {
			if opt.ID == item.SelectedOption {
				label = opt.Label
				break
			}
		}
		parts = append(parts, fmt.Sprintf("Selected option: %s (%s)", label, item.SelectedOption))
	}
	if item.ResponseText != "" {
		parts = append(parts, item.ResponseText)
	}
	if len(parts) == 0 {
		return ""
	}
	return fmt.Sprintf("[User reply to %s] %s", item.ID, strings.Join(parts, " — "))
}

func (h *Host) attentionHandler(w http.ResponseWriter, r *http.Request) {
	if r.Method == "GET" {
		status := strings.TrimSpace(r.URL.Query().Get("status"))
		wsID := strings.TrimSpace(r.URL.Query().Get("workspaceId"))
		runID := strings.TrimSpace(r.URL.Query().Get("runId"))
		items := h.listAttentionItems(status, wsID, runID)
		writeJSON(w, 200, map[string]any{"items": items})
		return
	}
	if r.Method == "POST" {
		var req CreateAttentionRequest
		if !decode(w, r, &req) {
			return
		}
		item, err := h.createAttentionItem(req)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 201, map[string]any{"item": item})
		return
	}
	fail(w, 405, "INVALID_REQUEST", "Method not allowed")
}

func (h *Host) attentionByIDHandler(w http.ResponseWriter, r *http.Request, parts []string) {
	if len(parts) == 0 || parts[0] == "" {
		fail(w, 404, "NOT_FOUND", "Unknown attention route")
		return
	}
	id := parts[0]
	if len(parts) == 1 && r.Method == "GET" {
		item, ok := h.getAttentionItem(id)
		if !ok {
			fail(w, 404, "NOT_FOUND", "Attention item not found")
			return
		}
		writeJSON(w, 200, map[string]any{"item": item})
		return
	}
	if len(parts) == 2 && parts[1] == "respond" && r.Method == "POST" {
		var req RespondAttentionRequest
		if r.ContentLength != 0 {
			if !decode(w, r, &req) {
				return
			}
		}
		item, err := h.respondAttentionItem(id, req)
		if errors.Is(err, errAttentionClosed) {
			fail(w, 409, "ATTENTION_CLOSED", err.Error())
			return
		}
		if err != nil {
			fail(w, 404, "NOT_FOUND", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"item": item})
		return
	}
	fail(w, 404, "NOT_FOUND", "Unknown attention route")
}
