package main

import (
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
)

type BoardTask struct {
	ID             string `json:"id"`
	Title          string `json:"title"`
	Status         string `json:"status"` // "open" | "claimed" | "done" | "blocked"
	OwnerNodeID    string `json:"ownerNodeId,omitempty"`
	OwnerSessionID string `json:"ownerSessionId,omitempty"`
	Notes          string `json:"notes,omitempty"`
	UpdatedAt      string `json:"updatedAt"`
}

type BoardArtifact struct {
	Key         string `json:"key"`
	Path        string `json:"path,omitempty"`
	Description string `json:"description,omitempty"`
	CreatedBy   string `json:"createdBy,omitempty"`
	CreatedAt   string `json:"createdAt"`
}

type RunBlackboard struct {
	RunID     string            `json:"runId"`
	Revision  int               `json:"revision"`
	Tasks     []BoardTask       `json:"tasks"`
	Notes     map[string]string `json:"notes"`
	Artifacts []BoardArtifact   `json:"artifacts"`
	UpdatedAt string            `json:"updatedAt"`
}

type UpdateBlackboardRequest struct {
	ExpectedRevision *int              `json:"expectedRevision,omitempty"`
	UpsertTasks      []BoardTask       `json:"upsertTasks,omitempty"`
	SetNotes         map[string]string `json:"setNotes,omitempty"`
	DeleteNotes      []string          `json:"deleteNotes,omitempty"`
	AddArtifacts     []BoardArtifact   `json:"addArtifacts,omitempty"`
}

var errBoardRevisionConflict = errors.New("blackboard revision conflict; read latest and retry")

func (h *Host) boardFilePath(runID string) string {
	return filepath.Join(h.dir, "runs", runID, "board.json")
}

func (h *Host) ensureBoardLocked(runID string) *RunBlackboard {
	if b, ok := h.bus.boards[runID]; ok && b != nil {
		return b
	}
	b := &RunBlackboard{
		RunID:     runID,
		Revision:  1,
		Tasks:     []BoardTask{},
		Notes:     map[string]string{},
		Artifacts: []BoardArtifact{},
		UpdatedAt: time.Now().UTC().Format(time.RFC3339Nano),
	}
	if raw, err := os.ReadFile(h.boardFilePath(runID)); err == nil {
		var loaded RunBlackboard
		if json.Unmarshal(raw, &loaded) == nil && loaded.RunID != "" {
			if loaded.Tasks == nil {
				loaded.Tasks = []BoardTask{}
			}
			if loaded.Notes == nil {
				loaded.Notes = map[string]string{}
			}
			if loaded.Artifacts == nil {
				loaded.Artifacts = []BoardArtifact{}
			}
			b = &loaded
		}
	}
	h.bus.boards[runID] = b
	return b
}

func cloneBlackboard(b *RunBlackboard) RunBlackboard {
	if b == nil {
		return RunBlackboard{Tasks: []BoardTask{}, Notes: map[string]string{}, Artifacts: []BoardArtifact{}}
	}
	cp := *b
	cp.Tasks = append([]BoardTask(nil), b.Tasks...)
	cp.Artifacts = append([]BoardArtifact(nil), b.Artifacts...)
	cp.Notes = make(map[string]string, len(b.Notes))
	for k, v := range b.Notes {
		cp.Notes[k] = v
	}
	return cp
}

func (h *Host) getRunBlackboard(runID string) (RunBlackboard, error) {
	if h.bus == nil {
		return RunBlackboard{}, errors.New("session bus unavailable")
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	if h.bus.runs[runID] == nil {
		return RunBlackboard{}, errors.New("run not found")
	}
	return cloneBlackboard(h.ensureBoardLocked(runID)), nil
}

func (h *Host) updateRunBlackboard(runID, actorSessionID, actorNodeID string, req UpdateBlackboardRequest) (RunBlackboard, error) {
	if h.bus == nil {
		return RunBlackboard{}, errors.New("session bus unavailable")
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	h.bus.mu.Lock()
	run := h.bus.runs[runID]
	if run == nil {
		h.bus.mu.Unlock()
		return RunBlackboard{}, errors.New("run not found")
	}
	wsID := run.WorkspaceID
	board := h.ensureBoardLocked(runID)
	if req.ExpectedRevision != nil && *req.ExpectedRevision != board.Revision {
		h.bus.mu.Unlock()
		return RunBlackboard{}, errBoardRevisionConflict
	}

	for _, incoming := range req.UpsertTasks {
		incoming.Title = strings.TrimSpace(incoming.Title)
		if incoming.ID == "" {
			incoming.ID = "tsk_" + strings.ReplaceAll(newID(), "-", "")[:8]
		}
		if incoming.Status == "" {
			incoming.Status = "open"
		}
		switch incoming.Status {
		case "open", "claimed", "done", "blocked":
		default:
			h.bus.mu.Unlock()
			return RunBlackboard{}, errors.New("task status must be open, claimed, done, or blocked")
		}
		if incoming.Status == "claimed" && incoming.OwnerSessionID == "" {
			incoming.OwnerSessionID = actorSessionID
			if incoming.OwnerNodeID == "" {
				incoming.OwnerNodeID = actorNodeID
			}
		}
		incoming.UpdatedAt = now
		replaced := false
		for i := range board.Tasks {
			if board.Tasks[i].ID == incoming.ID {
				if incoming.Title == "" {
					incoming.Title = board.Tasks[i].Title
				}
				board.Tasks[i] = incoming
				replaced = true
				break
			}
		}
		if !replaced {
			if incoming.Title == "" {
				h.bus.mu.Unlock()
				return RunBlackboard{}, errors.New("new task requires title")
			}
			board.Tasks = append(board.Tasks, incoming)
		}
	}

	for k, v := range req.SetNotes {
		key := strings.TrimSpace(k)
		if key == "" || len(key) > 128 {
			continue
		}
		board.Notes[key] = clampSnippet(v, 8192)
	}
	for _, k := range req.DeleteNotes {
		delete(board.Notes, strings.TrimSpace(k))
	}
	for _, art := range req.AddArtifacts {
		art.Key = strings.TrimSpace(art.Key)
		if art.Key == "" {
			continue
		}
		if art.CreatedBy == "" {
			art.CreatedBy = actorNodeID
			if art.CreatedBy == "" {
				art.CreatedBy = actorSessionID
			}
		}
		art.CreatedAt = now
		replaced := false
		for i := range board.Artifacts {
			if board.Artifacts[i].Key == art.Key {
				board.Artifacts[i] = art
				replaced = true
				break
			}
		}
		if !replaced {
			board.Artifacts = append(board.Artifacts, art)
		}
	}

	board.Revision++
	board.UpdatedAt = now
	snap := cloneBlackboard(board)
	dir := filepath.Dir(h.boardFilePath(runID))
	_ = os.MkdirAll(dir, 0o700)
	_ = atomicJSON(h.boardFilePath(runID), snap)
	h.bus.mu.Unlock()

	h.publishBusEvent(BusEvent{
		Type:        "board.updated",
		WorkspaceID: wsID,
		Payload:     snap,
	})
	return snap, nil
}

func (h *Host) runBoardHandler(w http.ResponseWriter, r *http.Request, runID string) {
	if r.Method == "GET" {
		board, err := h.getRunBlackboard(runID)
		if err != nil {
			fail(w, 404, "NOT_FOUND", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"board": board})
		return
	}
	if r.Method == "PUT" {
		var req UpdateBlackboardRequest
		if !decode(w, r, &req) {
			return
		}
		board, err := h.updateRunBlackboard(runID, "user", "user", req)
		if err != nil {
			if errors.Is(err, errBoardRevisionConflict) {
				fail(w, 409, "REVISION_CONFLICT", err.Error())
				return
			}
			fail(w, 400, "INVALID_REQUEST", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"board": board})
		return
	}
	fail(w, 405, "INVALID_REQUEST", "Method not allowed")
}
