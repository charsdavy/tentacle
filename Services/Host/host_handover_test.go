package main

import (
	"encoding/base64"
	"fmt"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// TestHostRestartLiveHandoverPreservesHistoryAndLiveOutput verifies that
// stopping tentacle-host (Shutdown without quit) keeps tentacle-pty-host and
// its child PTY alive, exports an s2 checkpoint, buffers output during
// handover, and lets a fresh Host instance seamlessly resume with zero lost
// history or live output.
func TestHostRestartLiveHandoverPreservesHistoryAndLiveOutput(t *testing.T) {
	stateDir := t.TempDir()
	workDir := t.TempDir()
	ptyHostBin := testPtyHost(t)
	t.Cleanup(func() {
		_ = shutdownPrivatePtyHost(stateDir)
	})

	// 1. Start Host #1 and launch a shell producing history + periodic markers.
	h1, err := NewHost(stateDir, ptyHostBin, "/bin/sh")
	if err != nil {
		t.Fatalf("NewHost #1: %v", err)
	}
	pair1, err := h1.Pair("https://localhost", "")
	if err != nil {
		t.Fatalf("Pair #1: %v", err)
	}
	token := pair1["token"].(string)
	srv1 := httptest.NewTLSServer(h1)

	scriptPath := filepath.Join(workDir, "keep_alive.sh")
	script := `#!/bin/sh
echo HANDOVER_HISTORY_START
for i in $(seq 1 40); do
  echo "HIST_LINE_$i"
done
echo READY_FOR_HANDOVER
exec /bin/sh -i
`
	if err := os.WriteFile(scriptPath, []byte(script), 0o700); err != nil {
		t.Fatal(err)
	}

	status, created := request(t, srv1, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       workDir,
		Cols:      90,
		Rows:      24,
		Command:   []string{scriptPath},
	})
	if status != 201 {
		t.Fatalf("create %d: %v", status, created)
	}
	id := created["session"].(map[string]any)["id"].(string)

	// Wait until Host #1's stream has ingested READY_FOR_HANDOVER.
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		st, body := request(t, srv1, token, "GET", "/v1/sessions/"+id+"/history", nil)
		if st == 200 && strings.Contains(body["text"].(string), "READY_FOR_HANDOVER") {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}

	// 2. Gracefully stop Host #1 (calls PrepareHandover + exports s2 checkpoint,
	//    leaving tentacle-pty-host running).
	h1.Shutdown()
	srv1.Close()

	cpPath := filepath.Join(stateDir, "checkpoints", id+".s2")
	if _, err := os.Stat(cpPath); err != nil {
		t.Fatalf("expected s2 checkpoint at %s after Shutdown: %v", cpPath, err)
	}

	// 3. Start Host #2 against the same state directory.
	h2, err := NewHost(stateDir, ptyHostBin, "/bin/sh")
	if err != nil {
		t.Fatalf("NewHost #2: %v", err)
	}
	defer h2.Shutdown()
	srv2 := httptest.NewTLSServer(h2)
	defer srv2.Close()

	h2.mu.Lock()
	sess := h2.db.Sessions[id]
	h2.mu.Unlock()
	if sess == nil || sess.State != "running" {
		t.Fatalf("expected surviving running session after handover, got %+v", sess)
	}

	// Verify full pre-handover history survived in Host #2's snapshot and /history.
	conn, ctx := dialTerminalStream(t, srv2, token, id, "device=macos&cols=90&rows=24")
	receive(t, ctx, conn, "ready")
	snap := collectStreamScrollback(t, ctx, conn)
	for _, want := range []string{"HANDOVER_HISTORY_START", "HIST_LINE_1", "HIST_LINE_40", "READY_FOR_HANDOVER"} {
		if !strings.Contains(snap, want) {
			t.Fatalf("post-handover snapshot missing %q: %q", want, snap)
		}
	}

	// Verify live interactive input & output still work on the surviving PTY!
	send(t, ctx, conn, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]
	marker := fmt.Sprintf("AFTER_HANDOVER_%d", time.Now().UnixNano())
	send(t, ctx, conn, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("echo " + marker + "\n")),
	})
	var live strings.Builder
	for !strings.Contains(live.String(), marker) {
		m := receive(t, ctx, conn, "output")
		part, _ := base64.StdEncoding.DecodeString(m["data"].(string))
		live.Write(part)
	}
}

func TestQuitDetachKeepsLivePtyHostAndStopsEmptyPtyHost(t *testing.T) {
	stateDir := t.TempDir()
	workDir := t.TempDir()
	ptyHostBin := testPtyHost(t)
	t.Cleanup(func() {
		_ = shutdownPrivatePtyHost(stateDir)
	})

	h1, err := NewHost(stateDir, ptyHostBin, "/bin/sh")
	if err != nil {
		t.Fatalf("NewHost #1: %v", err)
	}
	pair1, err := h1.Pair("https://localhost", "")
	if err != nil {
		t.Fatalf("Pair: %v", err)
	}
	token := pair1["token"].(string)
	srv1 := httptest.NewTLSServer(h1)

	status, created := request(t, srv1, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       workDir,
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "echo DETACH_ALIVE; exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create: %d %v", status, created)
	}
	id := created["session"].(map[string]any)["id"].(string)

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		st, body := request(t, srv1, token, "GET", "/v1/sessions/"+id+"/history", nil)
		if st == 200 && strings.Contains(body["text"].(string), "DETACH_ALIVE") {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}

	h1.Shutdown()
	srv1.Close()

	// Detach while a live PTY exists must keep pty-host alive and state.json intact.
	if err := quitHostWithMode(stateDir, 0, quitModeDetach); err != nil {
		t.Fatalf("quit detach (live): %v", err)
	}
	// A new probe can arrive before the previous connection's EOF is handled.
	for i := 0; i < 10; i++ {
		alive, running, err := probePrivatePtyHostAliveSessions(stateDir)
		if err != nil || !running || alive != 1 {
			t.Fatalf("probe %d after detach: running=%v alive=%d err=%v", i, running, alive, err)
		}
	}

	// Reopen, close the session, then detach again -> pty-host must shut down cleanly.
	h2, err := NewHost(stateDir, ptyHostBin, "/bin/sh")
	if err != nil {
		t.Fatalf("NewHost #2: %v", err)
	}
	srv2 := httptest.NewTLSServer(h2)
	st, _ := request(t, srv2, token, "DELETE", "/v1/sessions/"+id, map[string]any{"requestId": newID()})
	if st != 200 {
		t.Fatalf("close session: %d", st)
	}
	h2.Shutdown()
	srv2.Close()

	if err := quitHostWithMode(stateDir, 0, quitModeDetach); err != nil {
		t.Fatalf("quit detach (empty): %v", err)
	}
	_, runningAfterEmpty, _ := probePrivatePtyHostAliveSessions(stateDir)
	if runningAfterEmpty {
		t.Fatalf("expected pty-host to stop when 0 alive sessions remain on detach")
	}
}

func TestQuitPreserveMarksDormantAndRetainsCheckpoints(t *testing.T) {
	stateDir := t.TempDir()
	workDir := t.TempDir()
	ptyHostBin := testPtyHost(t)
	t.Cleanup(func() {
		_ = shutdownPrivatePtyHost(stateDir)
	})

	h1, err := NewHost(stateDir, ptyHostBin, "/bin/sh")
	if err != nil {
		t.Fatalf("NewHost #1: %v", err)
	}
	pair1, err := h1.Pair("https://localhost", "")
	if err != nil {
		t.Fatalf("Pair: %v", err)
	}
	token := pair1["token"].(string)
	srv1 := httptest.NewTLSServer(h1)

	status, created := request(t, srv1, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Title:     "Preserved Tab",
		Cwd:       workDir,
		Cols:      90,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "echo PRESERVED_HISTORY_LINE; exec /bin/sh -i"},
	})
	if status != 201 {
		t.Fatalf("create: %d %v", status, created)
	}
	id := created["session"].(map[string]any)["id"].(string)

	doc := WorkspaceDocument{
		Revision: 0,
		Workspaces: []Workspace{{
			ID:   "ws-preserve",
			Name: "main",
			Cwd:  workDir,
			Tabs: []WorkspaceTab{{
				ID:         "tab-1",
				Name:       "Tab 1",
				SessionIDs: []string{id},
			}},
		}},
	}
	if st, body := request(t, srv1, token, "PUT", "/v1/workspace", doc); st != 200 {
		t.Fatalf("save workspace: %d %v", st, body)
	}

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		st, body := request(t, srv1, token, "GET", "/v1/sessions/"+id+"/history", nil)
		if st == 200 && strings.Contains(body["text"].(string), "PRESERVED_HISTORY_LINE") {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}

	h1.Shutdown()
	srv1.Close()

	if err := quitHostWithMode(stateDir, 0, quitModePreserve); err != nil {
		t.Fatalf("quit preserve: %v", err)
	}

	// pty-host must be stopped, but checkpoint and workspace session binding must remain.
	if _, running, _ := probePrivatePtyHostAliveSessions(stateDir); running {
		t.Fatalf("expected pty-host stopped in preserve mode")
	}
	cpPath := filepath.Join(stateDir, "checkpoints", id+".s2")
	if _, err := os.Stat(cpPath); err != nil {
		t.Fatalf("expected checkpoint preserved at %s: %v", cpPath, err)
	}

	// Reopen Host -> session should be dormant with history readable and 0 PTYs spawned.
	h2, err := NewHost(stateDir, ptyHostBin, "/bin/sh")
	if err != nil {
		t.Fatalf("NewHost #2: %v", err)
	}
	defer h2.Shutdown()
	srv2 := httptest.NewTLSServer(h2)
	defer srv2.Close()

	h2.mu.Lock()
	sess := h2.db.Sessions[id]
	wsTabIDs := append([]string(nil), h2.db.Workspace.Workspaces[0].Tabs[0].SessionIDs...)
	h2.mu.Unlock()
	if sess == nil || sess.State != "dormant" {
		t.Fatalf("expected dormant session after preserve, got %+v", sess)
	}
	if len(wsTabIDs) != 1 || wsTabIDs[0] != id {
		t.Fatalf("expected workspace tab sessionId preserved, got %v", wsTabIDs)
	}
	list, err := h2.ptyClient.List()
	if err != nil || len(list) != 0 {
		t.Fatalf("expected 0 live PTYs before attach, got %+v (%v)", list, err)
	}
}

func TestColdRestoreDormantLazyReviveAltScreenAndCwdFallback(t *testing.T) {
	stateDir := t.TempDir()
	wsDir := t.TempDir()
	ephemeralDir := filepath.Join(wsDir, "gone-subdir")
	if err := os.MkdirAll(ephemeralDir, 0o755); err != nil {
		t.Fatal(err)
	}
	ptyHostBin := testPtyHost(t)
	t.Cleanup(func() {
		_ = shutdownPrivatePtyHost(stateDir)
	})

	// 1. Create three sessions: normal running, alt-screen running, and exited.
	h1, err := NewHost(stateDir, ptyHostBin, "/bin/sh")
	if err != nil {
		t.Fatalf("NewHost #1: %v", err)
	}
	pair1, err := h1.Pair("https://localhost", "")
	if err != nil {
		t.Fatalf("Pair: %v", err)
	}
	token := pair1["token"].(string)
	srv1 := httptest.NewTLSServer(h1)

	st, c1 := request(t, srv1, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Title:     "Primary",
		Cwd:       ephemeralDir,
		Cols:      90,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "echo COLD_PRIMARY_LINE; exec /bin/sh -i"},
	})
	if st != 201 {
		t.Fatalf("create primary: %d %v", st, c1)
	}
	primaryID := c1["session"].(map[string]any)["id"].(string)

	st, c2 := request(t, srv1, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Title:     "AltScreen",
		Cwd:       wsDir,
		Cols:      90,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "echo NORMAL_BEFORE_ALT; printf '\\033[?1049h\\033[?1000hALT_TUI_BODY'; exec /bin/sh -i"},
	})
	if st != 201 {
		t.Fatalf("create alt: %d %v", st, c2)
	}
	altID := c2["session"].(map[string]any)["id"].(string)

	st, c3 := request(t, srv1, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Title:     "Exited",
		Cwd:       wsDir,
		Cols:      90,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "echo EXITED_SAVED_LINE; exit 3"},
	})
	if st != 201 {
		t.Fatalf("create exited: %d %v", st, c3)
	}
	exitedID := c3["session"].(map[string]any)["id"].(string)

	// Bind primaryID to workspace so cwd fallback resolves to wsDir after ephemeralDir is removed.
	doc := WorkspaceDocument{
		Revision: 0,
		Workspaces: []Workspace{{
			ID:   "ws-1",
			Name: "ws",
			Cwd:  wsDir,
			Tabs: []WorkspaceTab{{
				ID:         "tab-1",
				Name:       "t1",
				SessionIDs: []string{primaryID, altID, exitedID},
			}},
		}},
	}
	if st, body := request(t, srv1, token, "PUT", "/v1/workspace", doc); st != 200 {
		t.Fatalf("save workspace: %d %v", st, body)
	}

	waitHistory := func(id, needle string) {
		t.Helper()
		deadline := time.Now().Add(4 * time.Second)
		for time.Now().Before(deadline) {
			code, body := request(t, srv1, token, "GET", "/v1/sessions/"+id+"/history", nil)
			if code == 200 && strings.Contains(body["text"].(string), needle) {
				return
			}
			time.Sleep(25 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for %q in session %s", needle, id)
	}
	waitHistory(primaryID, "COLD_PRIMARY_LINE")
	waitHistory(altID, "ALT_TUI_BODY")
	waitHistory(exitedID, "EXITED_SAVED_LINE")

	// Wait for exitedID to reach exited state.
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		h1.mu.Lock()
		exState := h1.db.Sessions[exitedID].State
		h1.mu.Unlock()
		if exState == "exited" {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}

	// Simulate graceful shutdown followed by machine reboot (pty-host gone, checkpoints intact).
	h1.Shutdown()
	srv1.Close()
	if err := shutdownPrivatePtyHostWithOptions(stateDir, false); err != nil {
		t.Fatalf("stop pty-host: %v", err)
	}
	// Remove ephemeralDir before reopen to test cwd fallback to wsDir.
	_ = os.RemoveAll(ephemeralDir)

	// 2. Start fresh Host after simulated reboot.
	h2, err := NewHost(stateDir, ptyHostBin, "/bin/sh")
	if err != nil {
		t.Fatalf("NewHost #2: %v", err)
	}
	defer h2.Shutdown()
	srv2 := httptest.NewTLSServer(h2)
	defer srv2.Close()

	// Polling must NOT flip dormant sessions to lost.
	h2.pollSessions()

	h2.mu.Lock()
	sPrimary := *h2.db.Sessions[primaryID]
	sAlt := *h2.db.Sessions[altID]
	sExited := *h2.db.Sessions[exitedID]
	h2.mu.Unlock()

	if sPrimary.State != "dormant" || sAlt.State != "dormant" {
		t.Fatalf("expected primary & alt dormant, got primary=%q alt=%q", sPrimary.State, sAlt.State)
	}
	if sExited.State != "exited" || sExited.ExitCode == nil || *sExited.ExitCode != 3 {
		t.Fatalf("expected exited session with exitCode 3 preserved, got %+v", sExited)
	}

	// /history works on dormant & exited sessions WITHOUT spawning any OS PTY.
	st, hBody := request(t, srv2, token, "GET", "/v1/sessions/"+primaryID+"/history", nil)
	if st != 200 || !strings.Contains(hBody["text"].(string), "COLD_PRIMARY_LINE") {
		t.Fatalf("dormant history failed: %d %v", st, hBody)
	}
	st, exBody := request(t, srv2, token, "GET", "/v1/sessions/"+exitedID+"/history", nil)
	if st != 200 || !strings.Contains(exBody["text"].(string), "EXITED_SAVED_LINE") {
		t.Fatalf("exited history failed: %d %v", st, exBody)
	}
	if ptys, err := h2.ptyClient.List(); err != nil || len(ptys) != 0 {
		t.Fatalf("expected 0 PTYs after /history reads, got %+v (%v)", ptys, err)
	}

	// Concurrent WS attaches on primaryID must revive it ONCE and fall back cwd to wsDir.
	var wg sync.WaitGroup
	errs := make(chan error, 2)
	for i := 0; i < 2; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			conn, ctx := dialTerminalStream(t, srv2, token, primaryID, "device=macos&cols=90&rows=24")
			ready := receive(t, ctx, conn, "ready")
			if ready["state"] != "running" {
				errs <- fmt.Errorf("expected ready.state=running, got %v", ready["state"])
				return
			}
			snap := collectStreamScrollback(t, ctx, conn)
			if !strings.Contains(snap, "COLD_PRIMARY_LINE") || !strings.Contains(snap, "Session restored") {
				errs <- fmt.Errorf("revived snapshot missing history or divider: %q", snap)
			}
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatal(err)
	}

	// Exactly 1 PTY spawned (altID is still dormant!).
	if ptys, err := h2.ptyClient.List(); err != nil || len(ptys) != 1 {
		t.Fatalf("expected exactly 1 revived PTY, got %+v (%v)", ptys, err)
	}
	evalWsDir, _ := filepath.EvalSymlinks(wsDir)
	h2.mu.Lock()
	revivedPrimary := *h2.db.Sessions[primaryID]
	stillDormantAlt := h2.db.Sessions[altID].State
	h2.mu.Unlock()
	if revivedPrimary.State != "running" || revivedPrimary.Cwd != evalWsDir {
		t.Fatalf("unexpected revived primary state/cwd: got state=%q cwd=%q want cwd=%q", revivedPrimary.State, revivedPrimary.Cwd, evalWsDir)
	}
	if stillDormantAlt != "dormant" {
		t.Fatalf("expected untouched alt session to remain dormant, got %q", stillDormantAlt)
	}

	// Verify alt-screen dormant session exits alt-screen and clears mouse tracking on revive.
	altConn, altCtx := dialTerminalStream(t, srv2, token, altID, "device=macos&cols=90&rows=24")
	altReady := receive(t, altCtx, altConn, "ready")
	if altReady["alternate"] == true || altReady["mouseTracking"] == true {
		t.Fatalf("expected alt-screen and mouseTracking cleared on cold revive, got ready=%v", altReady)
	}
	altSnap := collectStreamScrollback(t, altCtx, altConn)
	if !strings.Contains(altSnap, "NORMAL_BEFORE_ALT") || !strings.Contains(altSnap, "Session restored") {
		t.Fatalf("expected normal screen history + divider on alt cold revive, got %q", altSnap)
	}

	// Verify revived shell actually accepts interactive commands.
	send(t, altCtx, altConn, map[string]any{"type": "writer.acquire"})
	epoch := receive(t, altCtx, altConn, "writer")["writer"].(map[string]any)["leaseEpoch"]
	marker := fmt.Sprintf("REVIVED_OK_%d", time.Now().UnixNano())
	send(t, altCtx, altConn, map[string]any{
		"type":       "input",
		"leaseEpoch": epoch,
		"data":       base64.StdEncoding.EncodeToString([]byte("echo " + marker + "\n")),
	})
	var live strings.Builder
	for !strings.Contains(live.String(), marker) {
		m := receive(t, altCtx, altConn, "output")
		part, _ := base64.StdEncoding.DecodeString(m["data"].(string))
		live.Write(part)
	}
}

func TestPeriodicCheckpointDirtyTrackingAndOrphanGC(t *testing.T) {
	stateDir := t.TempDir()
	workDir := t.TempDir()
	ptyHostBin := testPtyHost(t)
	t.Cleanup(func() {
		_ = shutdownPrivatePtyHost(stateDir)
	})

	// Plant an orphan checkpoint before starting Host.
	cpDir := filepath.Join(stateDir, "checkpoints")
	if err := os.MkdirAll(cpDir, 0o700); err != nil {
		t.Fatal(err)
	}
	orphanPath := filepath.Join(cpDir, "orphan-session-id.s2")
	if err := os.WriteFile(orphanPath, []byte("orphan"), 0o600); err != nil {
		t.Fatal(err)
	}

	h, err := NewHost(stateDir, ptyHostBin, "/bin/sh")
	if err != nil {
		t.Fatalf("NewHost: %v", err)
	}
	defer h.Shutdown()
	pair, err := h.Pair("https://localhost", "")
	if err != nil {
		t.Fatalf("Pair: %v", err)
	}
	token := pair["token"].(string)
	srv := httptest.NewTLSServer(h)
	defer srv.Close()

	// Orphan checkpoint must be removed during NewHost startup GC.
	if _, err := os.Stat(orphanPath); !os.IsNotExist(err) {
		t.Fatalf("expected orphan checkpoint removed on startup, err=%v", err)
	}

	st, created := request(t, srv, token, "POST", "/v1/sessions", createRequest{
		RequestID: newID(),
		Cwd:       workDir,
		Cols:      80,
		Rows:      24,
		Command:   []string{"/bin/sh", "-c", "echo PERIODIC_CP_OK; exec /bin/cat"},
	})
	if st != 201 {
		t.Fatalf("create: %d %v", st, created)
	}
	id := created["session"].(map[string]any)["id"].(string)

	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		code, body := request(t, srv, token, "GET", "/v1/sessions/"+id+"/history", nil)
		if code == 200 && strings.Contains(body["text"].(string), "PERIODIC_CP_OK") {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}

	h.checkpointDirtyStreams()
	cpPath := filepath.Join(cpDir, id+".s2")
	info1, err := os.Stat(cpPath)
	if err != nil || info1.Size() == 0 {
		t.Fatalf("expected periodic checkpoint written at %s: err=%v", cpPath, err)
	}

	// cat is silent until it receives input. An interactive shell can emit
	// its first prompt after the marker and legitimately dirty the stream.
	// A second call with no new output must skip rewriting.
	stream := h.terminalStream(id)
	if _, _, dirty := stream.exportCheckpointIfDirty(); dirty {
		t.Fatalf("expected clean stream after checkpointDirtyStreams")
	}
}
