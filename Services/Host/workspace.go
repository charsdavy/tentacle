package main

import (
	"net/http"
	"path/filepath"
	"strings"
)

type WorkspaceDocument struct {
	PaneLayouts map[string][]PaneNode `json:"paneLayouts,omitempty"`
	Revision    int                   `json:"revision"`
	Workspaces  []Workspace           `json:"workspaces"`
}
type Workspace struct {
	ID   string         `json:"id"`
	Name string         `json:"name"`
	Cwd  string         `json:"cwd"`
	Tabs []WorkspaceTab `json:"tabs"`
}
type WorkspaceTab struct {
	ID         string   `json:"id"`
	Name       string   `json:"name"`
	SessionIDs []string `json:"sessionIds"`
}

// Prefix traversal, bounded independently of the JSON decoder. A leaf refers
// to a session; a divider is followed by exactly two subtrees.
type PaneNode struct {
	ID    string  `json:"id"`
	Axis  string  `json:"axis,omitempty"`
	Ratio float64 `json:"ratio,omitempty"`
}

func pruneLayout(nodes []PaneNode, allowed map[string]bool) ([]PaneNode, bool) {
	if len(nodes) > 511 {
		return nil, false
	}
	if len(nodes) == 0 {
		return []PaneNode{}, true
	}
	index := 0
	seen := map[string]bool{}
	var read func(int) ([]PaneNode, bool)
	read = func(depth int) ([]PaneNode, bool) {
		if depth > 32 || index >= len(nodes) {
			return nil, false
		}
		n := nodes[index]
		index++
		if !safeAccessID(n.ID) || seen[n.ID] {
			return nil, false
		}
		seen[n.ID] = true
		if n.Axis == "" {
			if n.Ratio != 0 {
				return nil, false
			}
			if !allowed[n.ID] {
				return nil, true
			}
			return []PaneNode{n}, true
		}
		if n.Axis != "horizontal" && n.Axis != "vertical" || n.Ratio < 0.15 || n.Ratio > 0.85 {
			return nil, false
		}
		a, ok := read(depth + 1)
		if !ok {
			return nil, false
		}
		b, ok := read(depth + 1)
		if !ok {
			return nil, false
		}
		if len(a) == 0 {
			return b, true
		}
		if len(b) == 0 {
			return a, true
		}
		return append(append([]PaneNode{n}, a...), b...), true
	}
	tree, ok := read(0)
	if len(tree) < 3 {
		tree = []PaneNode{}
	}
	return tree, ok && index == len(nodes)
}

func (doc *WorkspaceDocument) normalizeLayouts(sessions map[string]*Session) bool {
	if doc.PaneLayouts == nil {
		return true
	}
	allowed := map[string]map[string]bool{"all": {}}
	for id := range sessions {
		allowed["all"][id] = true
	}
	for _, ws := range doc.Workspaces {
		for _, tab := range ws.Tabs {
			ids := map[string]bool{}
			for _, id := range tab.SessionIDs {
				ids[id] = true
			}
			allowed["tab/"+tab.ID] = ids
		}
	}
	normalized := map[string][]PaneNode{}
	for key, nodes := range doc.PaneLayouts {
		if ids, ok := allowed[key]; ok {
			tree, valid := pruneLayout(nodes, ids)
			if !valid {
				return false
			}
			normalized[key] = tree
		}
	}
	doc.PaneLayouts = normalized
	return true
}

func (h *Host) workspace(w http.ResponseWriter, r *http.Request) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.db.Workspace.Workspaces == nil {
		h.db.Workspace.Workspaces = []Workspace{}
	}
	if r.Method == "GET" {
		writeJSON(w, 200, h.db.Workspace)
		return
	}
	var next WorkspaceDocument
	if !decode(w, r, &next) {
		return
	}
	if next.Revision != h.db.Workspace.Revision {
		fail(w, 409, "REVISION_CONFLICT", "Workspace changed; refresh and retry")
		return
	}
	if len(next.Workspaces) > 100 {
		fail(w, 400, "INVALID_REQUEST", "Too many workspaces")
		return
	}
	ids := map[string]bool{}
	sessions := map[string]bool{}
	valid := func(id, name string) bool {
		if !safeAccessID(id) || name == "" || len(name) > 128 || ids[id] {
			return false
		}
		ids[id] = true
		return true
	}
	for _, ws := range next.Workspaces {
		if !valid(ws.ID, ws.Name) || len(ws.Tabs) > 100 || (ws.Cwd != "" && !filepath.IsAbs(ws.Cwd)) {
			fail(w, 400, "INVALID_REQUEST", "Invalid workspace")
			return
		}
		for _, tab := range ws.Tabs {
			if !valid(tab.ID, tab.Name) || len(tab.SessionIDs) > 256 {
				fail(w, 400, "INVALID_REQUEST", "Invalid tab")
				return
			}
			for _, id := range tab.SessionIDs {
				if h.db.Sessions[id] == nil || sessions[id] {
					fail(w, 400, "INVALID_REQUEST", "Invalid or duplicate terminal")
					return
				}
				sessions[id] = true
			}
		}
	}
	// Older clients omit paneLayouts when renaming/reordering tabs.
	if next.PaneLayouts == nil {
		next.PaneLayouts = h.db.Workspace.PaneLayouts
	}
	if !next.normalizeLayouts(h.db.Sessions) {
		fail(w, 400, "INVALID_REQUEST", "Invalid pane layout")
		return
	}
	previous := h.db.Workspace
	next.Revision++
	h.db.Workspace = next
	if e := h.saveLocked(); e != nil {
		h.db.Workspace = previous
		fail(w, 500, "PERSISTENCE_FAILED", "Workspace not saved")
		return
	}
	h.publishBusEvent(BusEvent{Type: "workspace.changed", Payload: map[string]int{"revision": next.Revision}})
	writeJSON(w, 200, next)
}
func (h *Host) renameSession(w http.ResponseWriter, r *http.Request, id string) {
	var req struct {
		RequestID string `json:"requestId"`
		Title     string `json:"title"`
	}
	if !decode(w, r, &req) {
		return
	}
	if !validRequestID(req.RequestID) || strings.TrimSpace(req.Title) == "" || len(req.Title) > 128 {
		fail(w, 400, "INVALID_REQUEST", "Invalid terminal title")
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	hash, done := h.replay(w, "rename:"+req.RequestID, struct {
		ID    string
		Title string
	}{id, req.Title})
	if done {
		return
	}
	session := h.db.Sessions[id]
	if session == nil {
		fail(w, 404, "SESSION_NOT_FOUND", "Terminal missing")
		return
	}
	old := session.Title
	session.Title = req.Title
	response := map[string]any{"session": session}
	if e := h.record("rename:"+req.RequestID, hash, 200, response); e != nil {
		session.Title = old
		delete(h.db.Receipts, "rename:"+req.RequestID)
		fail(w, 500, "PERSISTENCE_FAILED", "Title not saved")
		return
	}
	writeJSON(w, 200, response)
}
