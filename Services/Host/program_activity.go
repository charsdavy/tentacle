package main

import (
	"encoding/base64"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// Display data only. A PTY status report must never authorize or trigger an action.
type ProgramActivity struct {
	State        string `json:"state"`
	Kind         string `json:"kind,omitempty"`
	Message      string `json:"message,omitempty"`
	Title        string `json:"title,omitempty"`
	App          string `json:"app,omitempty"`
	Progress     *int   `json:"progress,omitempty"`
	Source       string `json:"source"`
	UpdatedAt    string `json:"updatedAt"`
	Acknowledged bool   `json:"acknowledged"`
}

var statusSegment = regexp.MustCompile("^[A-Za-z0-9_.+-]{1,32}$")
var statusKey = regexp.MustCompile("^[a-z]+$")
var statusValue = regexp.MustCompile("^[A-Za-z0-9_.,+/=-]*$")
var statusPriority = map[string]int{"blocked": 5, "error": 4, "working": 3, "done": 2, "idle": 1}

func decodeStatusText(s string, max int) (string, bool) {
	if len(s) > base64.StdEncoding.EncodedLen(max) {
		return "", false
	}
	decoder := base64.StdEncoding
	if len(s)%4 != 0 {
		decoder = base64.RawStdEncoding
	}
	b, err := decoder.DecodeString(s)
	if err != nil || len(b) > max || !utf8.Valid(b) || strings.IndexFunc(string(b), unicode.IsControl) >= 0 {
		return "", false
	}
	return strings.Map(func(r rune) rune {
		if unicode.Is(unicode.Cf, r) {
			return -1
		}
		return r
	}, string(b)), true
}

func parseStatus(body string) (string, ProgramActivity, bool) {
	var a ProgramActivity
	if len(body) > 4087 {
		return "", a, false
	}
	values := map[string]string{}
	for _, pair := range strings.Split(body, ":") {
		k, v, ok := strings.Cut(pair, "=")
		k = strings.TrimSpace(k)
		v = strings.TrimSpace(v)
		if len(k) > 16 {
			return "", a, false
		}
		if !ok || !statusKey.MatchString(k) || !statusValue.MatchString(v) {
			continue
		}
		if k == "id" {
			parts := strings.Split(v, "/")
			if len(parts) > 8 || len(v) > 128 {
				return "", a, false
			}
			for _, part := range parts {
				if !statusSegment.MatchString(part) {
					return "", a, false
				}
			}
		}
		if k == "msg" || k == "title" {
			size := 2048
			if k == "title" {
				size = 192
			}
			v, ok = decodeStatusText(v, size)
			if !ok {
				return "", a, false
			}
		}
		if k == "app" && len(v) > 32 {
			return "", a, false
		}
		values[k] = v
	}
	a.State = values["state"]
	if statusPriority[a.State] == 0 && a.State != "clear" {
		return "", a, false
	}
	a.Source = "osc7501"
	a.Message = values["msg"]
	a.Title = values["title"]
	if statusSegment.MatchString(values["app"]) {
		a.App = values["app"]
	}
	if a.State == "blocked" {
		switch k := values["kind"]; k {
		case "permission", "auth", "question":
			a.Kind = k
		}
	}
	if a.State == "working" || a.State == "blocked" {
		if p, err := strconv.Atoi(values["progress"]); err == nil && p >= 0 && p <= 100 {
			a.Progress = &p
		}
	}
	return values["id"], a, true
}

func (rec *sessionActivityRecord) currentProgram() *ProgramActivity {
	var best *ProgramActivity
	var key string
	for id, a := range rec.programs {
		if best == nil || statusPriority[a.State] > statusPriority[best.State] || statusPriority[a.State] == statusPriority[best.State] && a.UpdatedAt > best.UpdatedAt {
			copy := a
			best = &copy
			key = id
		}
	}
	for best != nil && best.App == "" && key != "" {
		if i := strings.LastIndexByte(key, '/'); i >= 0 {
			key = key[:i]
		} else {
			key = ""
		}
		best.App = rec.programs[key].App
	}
	return best
}

func (h *Host) updateProgram(session, id string, a ProgramActivity) {
	if h.bus == nil {
		return
	}
	h.bus.programMu.Lock()
	defer h.bus.programMu.Unlock()
	h.bus.mu.Lock()
	rec := h.bus.ensureActivityLocked(session)
	if rec.programs == nil {
		rec.programs = map[string]ProgramActivity{}
	}
	records := rec.programs
	before := rec.currentProgram()
	if old, ok := records[id]; ok && old.Source == "osc7501" && a.Source == "hook" {
		h.bus.mu.Unlock()
		return
	}
	switch a.State {
	case "submit":
		if old, ok := records[""]; ok && old.Source == "hook" {
			records[""] = ProgramActivity{State: "working", Source: "hook", App: old.App, UpdatedAt: time.Now().UTC().Format(time.RFC3339Nano)}
		}
	case "ack":
		for k, v := range records {
			if v.UpdatedAt == a.UpdatedAt {
				v.Acknowledged = true
				records[k] = v
			}
		}
	case "prompt", "exit":
		for k, v := range records {
			if v.State != "done" && v.State != "error" {
				delete(records, k)
			}
		}
		if a.State == "exit" && len(records) == 0 {
			a.State = "done"
			if a.Kind == "failure" {
				a.State = "error"
			}
			a.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
			records[""] = a
		}
	case "clear":
		for k := range records {
			if id == "" || k == id || strings.HasPrefix(k, id+"/") {
				delete(records, k)
			}
		}
	default:
		if _, ok := records[id]; !ok && len(records) >= 64 {
			victim, oldest := "", ""
			for k, v := range records {
				if oldest == "" || v.UpdatedAt < oldest {
					victim, oldest = k, v.UpdatedAt
				}
			}
			delete(records, victim)
		}
		a.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
		records[id] = a
	}
	current := rec.currentProgram()
	h.bus.mu.Unlock()
	if before == nil && current == nil || before != nil && current != nil && *before == *current {
		return
	}
	h.publishBusEvent(BusEvent{Type: "program.changed", SessionID: session, Payload: map[string]any{"sessionId": session, "program": current}})
}

func (h *Host) acknowledgeProgram(w http.ResponseWriter, r *http.Request) {
	var req struct{ SessionID, UpdatedAt string }
	if !decode(w, r, &req) {
		return
	}
	h.mu.Lock()
	exists := h.db.Sessions[req.SessionID] != nil
	h.mu.Unlock()
	if !exists || req.UpdatedAt == "" {
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown activity")
		return
	}
	h.updateProgram(req.SessionID, "", ProgramActivity{State: "ack", UpdatedAt: req.UpdatedAt})
	writeJSON(w, 200, map[string]bool{"ok": true})
}

// Preserve the OSC parser across arbitrary read boundaries, including a split ST.
// An oversized string is ignored through its terminator, never buffered further.
type oscScanner struct {
	state     byte
	body      []byte
	oversized bool
}

func (p *oscScanner) feed(data []byte, report func(string)) *terminalAlert {
	var alert *terminalAlert
	for _, c := range data {
		switch p.state {
		case 0:
			if c == 27 {
				p.state = 1
			} else if c == 7 && alert == nil {
				alert = &terminalAlert{kind: "bell"}
			}
		case 1:
			if c == ']' {
				p.state = 2
				p.body = p.body[:0]
				p.oversized = false
			} else if c != 27 {
				if c == 'c' {
					report("reset")
				}
				p.state = 0
			}
		case 2, 3:
			if c == 7 || p.state == 3 && c == '\\' {
				if !p.oversized {
					if a := parseOscAlert(p.body); a != nil {
						alert = a
					}
					report(string(p.body))
				}
				p.state = 0
			} else if c == 27 {
				p.state = 3
			} else if p.state == 3 || c == 24 || c == 26 {
				p.state = 0
			} else if len(p.body) < 4092 {
				p.body = append(p.body, c)
			} else {
				p.oversized = true
			}
		}
	}
	return alert
}

func (s *terminalStream) observeOutput(chunk []byte) {
	s.oscMu.Lock()
	defer s.oscMu.Unlock()
	alert := s.osc.feed(chunk, func(osc string) {
		switch {
		case osc == "reset":
			s.h.updateProgram(s.sessionID, "", ProgramActivity{State: "clear"})
		case osc == "133;A" || strings.HasPrefix(osc, "133;A;"):
			s.h.updateProgram(s.sessionID, "", ProgramActivity{State: "prompt"})
		case osc == "7501;?":
			if time.Since(s.lastStatusReply) < time.Second {
				return
			}
			s.h.mu.Lock()
			var pid uint32
			if session := s.h.db.Sessions[s.sessionID]; session != nil {
				pid = session.PtyID
			}
			s.h.mu.Unlock()
			if pid != 0 && s.h.ptyClient != nil {
				s.lastStatusReply = time.Now()
				_ = s.h.ptyClient.Write(pid, []byte("\x1b]7501;?\x1b\\"))
			}
		case strings.HasPrefix(osc, "7501;"):
			if id, a, ok := parseStatus(osc[5:]); ok {
				s.h.updateProgram(s.sessionID, id, a)
			}
		}
	})
	s.maybeEmitAlert(alert)
}
