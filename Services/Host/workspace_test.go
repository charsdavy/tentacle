package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestWorkspaceCASAndGrantIsolation(t *testing.T) {
	h, srv, token := fixture(t)
	invitation, err := h.PairInvite("https://localhost", "pin")
	if err != nil {
		t.Fatal(err)
	}
	session := newSession(t, srv, token)
	doc := WorkspaceDocument{Workspaces: []Workspace{{ID: "work", Name: "Project", Tabs: []WorkspaceTab{{ID: "tab", Name: "Dev", SessionIDs: []string{session}}}}}}
	status, body := request(t, srv, token, "PUT", "/v1/workspace", doc)
	if status != 200 || body["revision"] != float64(1) {
		t.Fatalf("%d %v", status, body)
	}
	status, _ = request(t, srv, token, "PUT", "/v1/workspace", doc)
	if status != 409 {
		t.Fatal("stale workspace accepted")
	}
	doc.Revision = 1
	doc.Workspaces[0].Tabs[0].SessionIDs = append(doc.Workspaces[0].Tabs[0].SessionIDs, session)
	status, _ = request(t, srv, token, "PUT", "/v1/workspace", doc)
	if status != 400 {
		t.Fatal("duplicate pane accepted")
	}
	data, _ := os.ReadFile(filepath.Join(h.dir, "state.json"))
	var saved database
	if json.Unmarshal(data, &saved) != nil || saved.Workspace.Revision != 1 {
		t.Fatal("workspace not persisted")
	}
	a, b := "client-secret-a", "client-secret-b"
	for i, value := range []string{a, b} {
		sum := sha256.Sum256([]byte(value))
		g := accessGrant{ID: []string{"req-a", "req-b"}[i], ClientID: []string{"a", "b"}[i], Name: "Phone", HostID: h.db.HostID, Expires: time.Now().Add(time.Minute), TokenSHA256: hex.EncodeToString(sum[:]), Status: "pending"}
		status, _ := request(t, srv, invitation["token"].(string), "POST", "/v1/pairing", map[string]string{"id": g.ID, "clientId": g.ClientID, "name": g.Name, "tokenSHA256": g.TokenSHA256})
		if status != 201 {
			t.Fatal("pairing request rejected")
		}
		if e := accessCLI(h.dir, "access-approve", g.ID, ""); e != nil {
			t.Fatal(e)
		}
		status, _ = request(t, srv, value, "GET", "/v1/info", nil)
		if status != 200 {
			t.Fatal("approved client rejected")
		}
	}
	if e := accessCLI(h.dir, "access-revoke", "", "a"); e != nil {
		t.Fatal(e)
	}
	if e := accessCLI(h.dir, "access-approve", "req-a", ""); e == nil {
		t.Fatal("replaying decided request resurrected revoked grant")
	}
	status, _ = request(t, srv, a, "GET", "/v1/info", nil)
	if status != 401 {
		t.Fatal("revoked client accepted")
	}
	status, _ = request(t, srv, b, "GET", "/v1/info", nil)
	if status != 200 {
		t.Fatal("other client revoked")
	}
}

func TestPaneLayoutCASCompatibilityAndPruning(t *testing.T) {
	_, srv, token := fixture(t)
	a, b, c := newSession(t, srv, token), newSession(t, srv, token), newSession(t, srv, token)
	key := "tab/dev"
	doc := WorkspaceDocument{Workspaces: []Workspace{{ID: "ws", Name: "Project", Tabs: []WorkspaceTab{{ID: "dev", Name: "Dev", SessionIDs: []string{a, b, c}}}}},
		PaneLayouts: map[string][]PaneNode{key: {{ID: "outer", Axis: "horizontal", Ratio: 0.4}, {ID: a}, {ID: "inner", Axis: "vertical", Ratio: 0.7}, {ID: b}, {ID: c}}}}
	put := func(want int) {
		status, body := request(t, srv, token, "PUT", "/v1/workspace", doc)
		if status != want {
			t.Fatal(status, body)
		}
	}
	put(200)
	put(409)
	doc.Revision = 1
	doc.PaneLayouts[key][0].Ratio = 2
	put(400)
	doc.PaneLayouts = nil
	put(200)
	status, _ := request(t, srv, token, "DELETE", "/v1/sessions/"+a, map[string]any{"requestId": newID()})
	if status != 200 {
		t.Fatal(status)
	}
	_, raw := request(t, srv, token, "GET", "/v1/workspace", nil)
	data, _ := json.Marshal(raw)
	if err := json.Unmarshal(data, &doc); err != nil {
		t.Fatal(err)
	}
	tree := doc.PaneLayouts[key]
	if len(tree) != 3 || tree[0].ID != "inner" || tree[0].Ratio != 0.7 || tree[1].ID != b || tree[2].ID != c {
		t.Fatal(tree)
	}
}
