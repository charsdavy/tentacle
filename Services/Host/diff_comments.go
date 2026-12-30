package main

import (
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type DiffInlineComment struct {
	Path        string `json:"path"`
	LineStart   int    `json:"lineStart,omitempty"`
	LineEnd     int    `json:"lineEnd,omitempty"`
	Side        string `json:"side,omitempty"` // "new" | "old"
	CodeSnippet string `json:"codeSnippet,omitempty"`
	Body        string `json:"body"`
}

type DiffCommentsRequest struct {
	RequestID         string              `json:"requestId,omitempty"`
	Comments          []DiffInlineComment `json:"comments"`
	Summary           string              `json:"summary,omitempty"`
	TargetSessionID   string              `json:"targetSessionId,omitempty"`
	SpawnPreset       string              `json:"spawnPreset,omitempty"`
	PermissionProfile string              `json:"permissionProfile,omitempty"`
	Force             bool                `json:"force,omitempty"`
}

type DiffCommentsResponse struct {
	ID              string         `json:"id"`
	DeliveredMethod string         `json:"deliveredMethod"`
	DeferredReason  string         `json:"deferredReason,omitempty"`
	FilePath        string         `json:"filePath,omitempty"`
	MessageID       string         `json:"messageId,omitempty"`
	Handoff         *HandoffPacket `json:"handoff,omitempty"`
}

func formatDiffCommentsDocument(sourceTitle string, req DiffCommentsRequest) string {
	var b strings.Builder
	b.WriteString("# Inline Diff Review Comments\n\n")
	if sourceTitle != "" {
		b.WriteString(fmt.Sprintf("Source session: %s\n\n", sourceTitle))
	}
	if s := strings.TrimSpace(req.Summary); s != "" {
		b.WriteString("Overall note: " + s + "\n\n")
	}
	for i, c := range req.Comments {
		loc := strings.TrimSpace(c.Path)
		if c.LineStart > 0 {
			if c.LineEnd > c.LineStart {
				loc = fmt.Sprintf("%s:%d-%d", loc, c.LineStart, c.LineEnd)
			} else {
				loc = fmt.Sprintf("%s:%d", loc, c.LineStart)
			}
		}
		b.WriteString(fmt.Sprintf("## %d. `%s`\n", i+1, loc))
		if snippet := strings.TrimSpace(c.CodeSnippet); snippet != "" {
			b.WriteString("```\n")
			b.WriteString(clampSnippet(snippet, 400))
			b.WriteString("\n```\n")
		}
		b.WriteString(strings.TrimSpace(c.Body) + "\n\n")
	}
	b.WriteString("Please address each inline diff comment carefully, keep unrelated code untouched, and summarize what you changed.\n")
	return b.String()
}

func (h *Host) sessionDiffCommentsHandler(w http.ResponseWriter, r *http.Request, sessionID string) {
	if r.Method != "POST" {
		fail(w, 405, "INVALID_REQUEST", "Method not allowed")
		return
	}
	var req DiffCommentsRequest
	if !decode(w, r, &req) {
		return
	}
	if len(req.Comments) == 0 {
		fail(w, 400, "INVALID_REQUEST", "at least one diff comment is required")
		return
	}
	if len(req.Comments) > 50 {
		fail(w, 400, "INVALID_REQUEST", "too many diff comments (max 50)")
		return
	}
	for i := range req.Comments {
		req.Comments[i].Path = strings.TrimSpace(req.Comments[i].Path)
		req.Comments[i].Body = strings.TrimSpace(req.Comments[i].Body)
		if req.Comments[i].Path == "" || req.Comments[i].Body == "" {
			fail(w, 400, "INVALID_REQUEST", "each diff comment requires path and body")
			return
		}
	}

	h.mu.Lock()
	src, exists := h.db.Sessions[sessionID]
	var srcTitle string
	var wsID string
	if exists && src != nil {
		srcTitle = src.Title
		wsID, _, _ = h.sessionLocationLocked(sessionID)
	}
	h.mu.Unlock()
	if !exists {
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
		return
	}

	commentID := "dc_" + strings.ReplaceAll(newID(), "-", "")[:12]
	doc := formatDiffCommentsDocument(srcTitle, req)

	// Persist full comment bundle on disk so even long review sets remain inspectable.
	commentsDir := filepath.Join(h.dir, "diff-comments")
	filePath := ""
	if os.MkdirAll(commentsDir, 0o700) == nil {
		p := filepath.Join(commentsDir, commentID+".md")
		if os.WriteFile(p, []byte(doc), 0o600) == nil {
			filePath = p
		}
	}

	// Route 1: Spawn a new agent preset or hand off to a different sibling session.
	if strings.TrimSpace(req.SpawnPreset) != "" || (strings.TrimSpace(req.TargetSessionID) != "" && req.TargetSessionID != sessionID) {
		hoReq := CreateHandoffRequest{
			SourceSessionID:         sessionID,
			CreatedBy:               "diff_comments",
			TriggerMode:             "immediate",
			Goal:                    fmt.Sprintf("Address %d inline diff review comment(s)", len(req.Comments)),
			Summary:                 strings.TrimSpace(req.Summary),
			NextInstruction:         doc,
			TargetPermissionProfile: req.PermissionProfile,
		}
		if strings.TrimSpace(req.SpawnPreset) != "" {
			hoReq.TargetMode = "new_session"
			hoReq.TargetPreset = req.SpawnPreset
		} else {
			hoReq.TargetMode = "existing_session"
			hoReq.TargetSessionID = req.TargetSessionID
		}
		packet, err := h.createHandoff(hoReq)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		h.publishBusEvent(BusEvent{
			Type:        "diff.comments_sent",
			WorkspaceID: wsID,
			SessionID:   sessionID,
			HandoffID:   packet.ID,
			Payload: map[string]any{
				"id":        commentID,
				"count":     len(req.Comments),
				"handoffId": packet.ID,
			},
		})
		writeJSON(w, 201, DiffCommentsResponse{
			ID:              commentID,
			DeliveredMethod: "handoff",
			FilePath:        filePath,
			Handoff:         &packet,
		})
		return
	}

	// Route 2: Deliver directly back to the same session.
	prompt := doc
	if len(prompt) > maxPTYInjectBytes-128 && filePath != "" {
		prompt = fmt.Sprintf("[Tentacle Inline Diff Review %s] Please read and address all %d inline diff review comments in %s.", commentID, len(req.Comments), filePath)
	}

	msg, _ := h.sendTabMessage(sessionID, sessionID, "text", prompt, "", "")
	method := "mailbox"
	deferred := ""
	if !h.hasActiveIPCWaiter(sessionID) {
		m, def, err := h.injectPromptToSession(sessionID, prompt, req.Force)
		if err == nil {
			method = m
			deferred = def
		}
	} else {
		method = "ipc_wait"
	}

	h.recordAudit(RelayAuditEntry{
		Action:        "diff_comments_sent",
		FromSessionID: sessionID,
		ToSessionID:   sessionID,
		TriggerSource: "user_diff_review",
		Detail:        fmt.Sprintf("%d inline comments (%s)", len(req.Comments), method),
	})
	h.publishBusEvent(BusEvent{
		Type:        "diff.comments_sent",
		WorkspaceID: wsID,
		SessionID:   sessionID,
		Payload: map[string]any{
			"id":              commentID,
			"count":           len(req.Comments),
			"deliveredMethod": method,
			"deferredReason":  deferred,
			"timestamp":       time.Now().UTC().Format(time.RFC3339Nano),
		},
	})
	writeJSON(w, 201, DiffCommentsResponse{
		ID:              commentID,
		DeliveredMethod: method,
		DeferredReason:  deferred,
		FilePath:        filePath,
		MessageID:       msg.ID,
	})
}
