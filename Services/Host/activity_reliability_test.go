package main

import (
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"github.com/coder/websocket"
	"net/http"
	"sort"
	"strings"
	"testing"
	"time"
)

func TestAttentionSingleResponderAndSubscriberOverflow(t *testing.T) {
	h := &Host{bus: newSessionBus(t.TempDir())}
	item, err := h.createAttentionItem(CreateAttentionRequest{Title: "confirm"})
	if err != nil {
		t.Fatal(err)
	}
	results := make(chan error, 2)
	for range 2 {
		go func() {
			_, err := h.respondAttentionItem(item.ID, RespondAttentionRequest{Action: "approve"})
			results <- err
		}()
	}
	a, b := <-results, <-results
	if !(a == nil && errors.Is(b, errAttentionClosed) || b == nil && errors.Is(a, errAttentionClosed)) {
		t.Fatal(a, b)
	}
	sub, stop, err := h.subscribeBusEvents("", "", "")
	if err != nil {
		t.Fatal(err)
	}
	defer stop()
	for range busSubscriberBufferSize + 1 {
		h.publishBusEvent(BusEvent{Type: "test"})
	}
	select {
	case <-sub.overflow:
	default:
		t.Fatal("missing overflow signal")
	}
	if (<-sub.ch).Seq != sub.cursor+1 {
		t.Fatal("wrong sequence")
	}
}

// Local TLS + PTY round trips, excluding the client's renderer. Report rather
// than assert timings so loaded CI runners do not turn this into a flaky gate.
func TestTerminalEchoBaseline(t *testing.T) {
	_, srv, token := fixture(t)
	status, result := request(t, srv, token, "POST", "/v1/sessions", createRequest{RequestID: newID(), Cwd: t.TempDir(), Cols: 120, Rows: 24, Command: []string{"/bin/sh", "-c", "stty -echo; printf 'READY\\n'; exec /bin/cat"}})
	if status != 201 {
		t.Fatal(result)
	}
	id := result["session"].(map[string]any)["id"].(string)
	for _, device := range []string{"macos", "ios"} {
		conn, ctx := dialTerminalStream(t, srv, token, id, "device="+device+"&cols=120&rows=24")
		receive(t, ctx, conn, "ready")
		collectStreamScrollback(t, ctx, conn)
		send(t, ctx, conn, map[string]any{"type": "writer.acquire", "takeover": true})
		epoch := receive(t, ctx, conn, "writer")["writer"].(map[string]any)["leaseEpoch"]
		var times []time.Duration
		for i := range 41 {
			marker := fmt.Sprintf("%s-%04d", device, i)
			start := time.Now()
			send(t, ctx, conn, map[string]any{"type": "input", "leaseEpoch": epoch, "data": base64.StdEncoding.EncodeToString([]byte(marker + "\n"))})
			var got string
			for !strings.Contains(got, marker) {
				m := receive(t, ctx, conn, "output")
				b, err := base64.StdEncoding.DecodeString(m["data"].(string))
				if err != nil {
					t.Fatal(err)
				}
				got += string(b)
			}
			if i > 0 {
				times = append(times, time.Since(start))
			}
		}
		sort.Slice(times, func(i, j int) bool { return times[i] < times[j] })
		t.Logf("echo %s n=40 p50=%s p95=%s", device, times[19], times[37])
		conn.CloseNow()
	}
}

func TestMissingProcessSamplePreservesLiveAgent(t *testing.T) {
	s := &Session{ID: "s", Agent: "claude", LastAgent: "claude", State: "running"}
	h := &Host{dir: t.TempDir(), db: database{Sessions: map[string]*Session{"s": s}}}
	for _, sample := range []map[string]sessionStateSnapshot{nil, {"s": {}}} {
		h.applySessionStatesLocked(sample)
		if s.Agent != "claude" || s.State != "running" {
			t.Fatalf("missing sample reset live agent: %+v", s)
		}
	}
	h.applySessionStatesLocked(map[string]sessionStateSnapshot{"s": {agentKnown: true}})
	if s.Agent != "" || s.LastAgent != "claude" {
		t.Fatalf("successful sample missed real shell return: %+v", s)
	}
}

func TestCompletedAgentRepaintDoesNotStartAnotherTurn(t *testing.T) {
	h := &Host{
		bus:          newSessionBus(t.TempDir()),
		db:           database{Sessions: map[string]*Session{"s": {ID: "s", Agent: "codex", State: "running"}}},
		lastOutputAt: map[string]time.Time{"s": time.Now()},
	}
	rec := h.bus.ensureActivityLocked("s")
	rec.hookActive = true
	rec.lastHookAt = time.Now().Add(-2 * hookActiveSuppressWindow)
	for _, initial := range []string{activityAgentWaitingInput, activityIdleShell} {
		for _, state := range []string{"done", "idle", "blocked", "error", "working"} {
			rec.state = initial
			h.updateProgram("s", "", ProgramActivity{State: state, App: "codex", Source: "osc7501"})
			h.pollRelayDetectors()
			want := initial
			if state == "working" {
				want = activityAgentBusy
			}
			if rec.state != want {
				t.Fatalf("after %s repaint: got %s, want %s", state, rec.state, want)
			}
		}
	}
}

func TestProgramStatusStream(t *testing.T) {
	h := &Host{bus: newSessionBus(t.TempDir())}
	s := terminalStream{h: h, sessionID: "one"}
	feed := func(data string) {
		for _, b := range []byte(data) {
			s.observeOutput([]byte{b})
		}
	}
	feed("\x1b]7501;state=working:progress=20:app=test\x1b\\")
	feed("\x1b]7501;state=blocked:kind=permission:id=test/child:msg=SGk\x07")
	rec := h.bus.activity["one"]
	a := rec.currentProgram()
	if a == nil || a.State != "blocked" || a.Message != "Hi" || a.Kind != "permission" || a.App != "test" {
		t.Fatalf("bad child: %+v", a)
	}
	h.updateProgram("one", "", ProgramActivity{State: "done", Source: "hook"})
	feed("\x1b]7501;state=clear:id=test\x07")
	if rec.currentProgram().State != "working" || *rec.currentProgram().Progress != 20 {
		t.Fatal("priority or subtree clear")
	}
	feed("\x1b]133;A\x07")
	if rec.currentProgram() != nil {
		t.Fatal("prompt must drop working")
	}
	feed("\x1b]7501;state=error\x07\x1b]133;A\x07")
	h.updateProgram("one", "", ProgramActivity{State: "ack", UpdatedAt: "stale"})
	if rec.currentProgram().Acknowledged {
		t.Fatal("stale ack")
	}
	h.updateProgram("one", "", ProgramActivity{State: "ack", UpdatedAt: rec.currentProgram().UpdatedAt})
	if !rec.currentProgram().Acknowledged {
		t.Fatal("ack")
	}
	for _, bad := range []string{"state=oops", "state=done:id=/", "state=error:msg=Cg==", "state=working:title=invalid=", strings.Repeat("x", 5000)} {
		if _, _, ok := parseStatus(bad); ok {
			t.Fatal("accepted invalid report")
		}
	}
	feed("\x1bc")
	if rec.currentProgram() != nil {
		t.Fatal("reset")
	}
}

func TestLiveProgramActivityAndAcknowledgement(t *testing.T) {
	h, srv, token := fixture(t)
	id := newSession(t, srv, token)
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	dial := func() *websocket.Conn {
		c, _, err := websocket.Dial(ctx, "wss"+strings.TrimPrefix(srv.URL, "https")+"/v1/bus/events", &websocket.DialOptions{
			HTTPClient: srv.Client(), HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}},
		})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.CloseNow() })
		receive(t, ctx, c, "bus.ready")
		return c
	}
	a, b := dial(), dial()
	if err := h.testWriteSession(id, []byte("printf '\\033]7501;state=blocked:kind=question:msg=SGk=\\007'\n")); err != nil {
		t.Fatal(err)
	}
	read := func(c *websocket.Conn) map[string]any {
		ev := receive(t, ctx, c, "program.changed")
		return ev["payload"].(map[string]any)["program"].(map[string]any)
	}
	report := read(a)
	if report["message"] != "Hi" || report["state"] != "blocked" || read(b)["updatedAt"] != report["updatedAt"] {
		t.Fatal(report)
	}
	status, body := request(t, srv, token, "POST", "/v1/relay/activity/ack", map[string]any{"sessionId": id, "updatedAt": report["updatedAt"]})
	if status != 200 || read(a)["acknowledged"] != true || read(b)["acknowledged"] != true {
		t.Fatal(status, body)
	}
}

func TestPollCannotLoseSessionCreatedAfterPtyList(t *testing.T) {
	h, srv, token := fixtureWithMonitor(t, false)
	oldID := newSession(t, srv, token)
	snapshot := h.querySessions()
	if _, ok := snapshot[oldID]; !ok {
		t.Fatal("initial PTY missing")
	}
	newID := newSession(t, srv, token)
	h.mu.Lock()
	h.applySessionStatesLocked(snapshot)
	h.mu.Unlock()
	status, body := request(t, srv, token, "GET", "/v1/sessions/"+newID+"/history?lines=10", nil)
	if status != 200 {
		t.Fatalf("stale poll invalidated new PTY: %d %v", status, body)
	}
}

func TestPollOnlyMarksMissingOriginalPtyLost(t *testing.T) {
	h, _, _ := fixtureWithMonitor(t, false)
	missing := &Session{ID: "missing", State: "running", PtyID: 1}
	replaced := &Session{ID: "replaced", State: "running", PtyID: 2}
	starting := &Session{ID: "starting", State: "starting"}
	h.mu.Lock()
	for _, s := range []*Session{missing, replaced, starting} {
		h.db.Sessions[s.ID] = s
	}
	h.mu.Unlock()
	snapshot := h.querySessions()
	h.mu.Lock()
	defer h.mu.Unlock()
	replaced.PtyID = 3
	starting.State, starting.PtyID = "running", 4
	h.applySessionStatesLocked(snapshot)
	if missing.State != "lost" || replaced.State != "running" || starting.State != "running" {
		t.Fatalf("missing=%s replaced=%s starting=%s", missing.State, replaced.State, starting.State)
	}
}
