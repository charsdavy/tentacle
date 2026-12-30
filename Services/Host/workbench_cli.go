package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"
	"unicode"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

const workbenchUsage = `tentacle connect|hosts|ls|activity|run|wait|capture|send|resume|focus|upload|events|skill
  connect [--host local] [--state-dir PATH]
  --connection private.json or --host profile (default local)
  ls [--json]   activity [--pending] [--json]
  run [--label title] [--cwd /absolute] [--split below|right --target id] [--wait] -- command args...
  wait --target id   capture --target id [--lines 120]
  send --target id --text text [--enter]   resume --target id   focus --target id
  upload --target id file   events [--type name] [--after seq] [--json]
  skill status|install|update|uninstall [--agent codex|claude]`

type workbenchProfile struct {
	HostID  string `json:"hostId"`
	BaseURL string `json:"baseURL"`
	Token   string `json:"token"`
	Pin     string `json:"certificateSHA256"`
}
type workbenchClient struct {
	workbenchProfile
	http *http.Client
}

func openWorkbench(path string) (*workbenchClient, error) {
	st, err := os.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !st.Mode().IsRegular() || st.Mode().Perm()&0077 != 0 {
		return nil, errors.New("expected a private regular connection file (0600)")
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	var p workbenchProfile
	if json.Unmarshal(b, &p) != nil || p.HostID == "" || p.Token == "" || len(p.Pin) != 64 {
		return nil, errors.New("invalid connection profile")
	}
	u, err := url.Parse(p.BaseURL)
	if err != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.Fragment != "" || (u.Path != "" && u.Path != "/") {
		return nil, errors.New("expected HTTPS Host endpoint")
	}
	p.BaseURL = strings.TrimRight(p.BaseURL, "/")
	// Tentacle uses self-signed certificates. The pairing pin is the trust
	// anchor, including for LAN addresses not in the certificate SAN.
	cfg := &tls.Config{MinVersion: tls.VersionTLS12, InsecureSkipVerify: true, VerifyConnection: func(s tls.ConnectionState) error {
		if len(s.PeerCertificates) == 0 {
			return errors.New("missing certificate")
		}
		cert := s.PeerCertificates[0]
		sum := sha256.Sum256(cert.Raw)
		now := time.Now()
		if !strings.EqualFold(hex.EncodeToString(sum[:]), p.Pin) || now.Before(cert.NotBefore) || now.After(cert.NotAfter) {
			return errors.New("host certificate mismatch")
		}
		return nil
	}}
	c := &workbenchClient{p, &http.Client{Transport: &http.Transport{TLSClientConfig: cfg}, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}
	var info struct {
		HostID string `json:"hostId"`
	}
	if err = c.call("GET", "info", nil, &info); err != nil {
		return nil, err
	}
	if info.HostID != p.HostID {
		return nil, errors.New("host identity changed")
	}
	return c, nil
}
func (c *workbenchClient) call(method, path string, body, dest any) error {
	var reader io.Reader
	timeout := 20 * time.Second
	file, isFile := body.(*os.File)
	if isFile {
		reader = file
		timeout = 10 * time.Minute
	} else if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			return err
		}
		reader = bytes.NewReader(b)
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, method, c.BaseURL+"/v1/"+path, reader)
	if err != nil {
		return err
	}
	req.Header.Set("Authorization", "Bearer "+c.Token)
	if isFile {
		req.Header.Set("Content-Type", "application/octet-stream")
	} else {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := c.http.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	dec := json.NewDecoder(io.LimitReader(res.Body, 64<<20))
	if res.StatusCode/100 != 2 {
		var e struct{ Error apiError }
		_ = dec.Decode(&e)
		return fmt.Errorf("%s %s: %d %s", method, path, res.StatusCode, e.Error.Code)
	}
	if dest == nil {
		return nil
	}
	return dec.Decode(dest)
}
func (c *workbenchClient) sessions() ([]Session, error) {
	var reply struct {
		Sessions []Session `json:"sessions"`
	}
	err := c.call("GET", "sessions?view=snapshot", nil, &reply)
	return reply.Sessions, err
}
func workbenchTarget(list []Session, key string) (Session, error) {
	var matches []Session
	for _, s := range list {
		if s.ID == key {
			return s, nil
		}
		if key != "" && (strings.HasPrefix(s.ID, key) || s.Title == key) {
			matches = append(matches, s)
		}
	}
	if len(matches) != 1 {
		return Session{}, fmt.Errorf("expected one session for %q, matched %d", key, len(matches))
	}
	return matches[0], nil
}
func (c *workbenchClient) socket(ctx context.Context, path string) (*websocket.Conn, error) {
	conn, _, err := websocket.Dial(ctx, "wss"+strings.TrimPrefix(c.BaseURL, "https")+"/v1/"+path, &websocket.DialOptions{HTTPClient: c.http, HTTPHeader: http.Header{"Authorization": []string{"Bearer " + c.Token}}})
	if err == nil {
		conn.SetReadLimit(16 << 20)
	}
	return conn, err
}
func (c *workbenchClient) writeInput(id, text string, resume bool) error {
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	conn, err := c.socket(ctx, "sessions/"+id+"/terminal?device=cli")
	if err != nil {
		return err
	}
	defer conn.CloseNow()
	var epoch uint64
	var attachment, nonce string
	barrier := newID()
	for {
		var m struct {
			Type, Code, Nonce, ResumeNonce, AttachmentID string
			Writer                                       *struct {
				AttachmentID string
				LeaseEpoch   uint64
			}
		}
		if err := wsjson.Read(ctx, conn, &m); err != nil {
			return err
		}
		switch m.Type {
		case "error":
			return fmt.Errorf("terminal refused input: %s", m.Code)
		case "exit":
			return errors.New("session exited")
		case "ready":
			if m.Writer != nil {
				return errors.New("another device controls input")
			}
			attachment = m.AttachmentID
			nonce = m.ResumeNonce
			if resume && nonce == "" {
				return errors.New("no pending resume offer")
			}
			if err := wsjson.Write(ctx, conn, map[string]any{"type": "writer.acquire"}); err != nil {
				return err
			}
		case "writer":
			if m.Writer == nil || m.Writer.AttachmentID != attachment {
				return errors.New("writer conflict")
			}
			if epoch != 0 {
				continue
			}
			epoch = m.Writer.LeaseEpoch
			cmd := map[string]any{"type": "input", "leaseEpoch": epoch, "data": base64.StdEncoding.EncodeToString([]byte(text))}
			if resume {
				cmd = map[string]any{"type": "agent.resume", "leaseEpoch": epoch, "nonce": nonce}
			}
			if err := wsjson.Write(ctx, conn, cmd); err != nil {
				return err
			}
			if err := wsjson.Write(ctx, conn, map[string]string{"type": "ping", "nonce": barrier}); err != nil {
				return err
			}
		case "pong":
			if m.Nonce == barrier {
				return nil
			}
		}
	}
}
func (c *workbenchClient) events(kind string, after uint64, asJSON bool) error {
	ctx := context.Background()
	conn, err := c.socket(ctx, "bus/events")
	if err != nil {
		return err
	}
	defer conn.CloseNow()
	for {
		var data json.RawMessage
		if err := wsjson.Read(ctx, conn, &data); err != nil {
			return err
		}
		var ev BusEvent
		if err := json.Unmarshal(data, &ev); err != nil {
			return err
		}
		if after != 0 && ((ev.Type == "bus.ready" && ev.Seq != after) || (ev.Type != "bus.ready" && ev.Seq != after+1)) {
			return errors.New("event cursor gap: refresh activity before subscribing again")
		}
		after = ev.Seq
		if kind != "" && ev.Type != kind && ev.Type != "bus.ready" {
			continue
		}
		if asJSON {
			if err := json.NewEncoder(os.Stdout).Encode(data); err != nil {
				return err
			}
		} else {
			fmt.Printf("%d\t%s\t%s\n", ev.Seq, ev.Type, ev.SessionID)
		}
	}
}
func (c *workbenchClient) split(target, id, axis string) error {
	var doc WorkspaceDocument
	if err := c.call("GET", "workspace", nil, &doc); err != nil {
		return err
	}
	if doc.PaneLayouts == nil {
		doc.PaneLayouts = map[string][]PaneNode{}
	}
	key := "all"
	for i, w := range doc.Workspaces {
		for j, t := range w.Tabs {
			if slices.Contains(t.SessionIDs, target) {
				key = "tab/" + t.ID
				doc.Workspaces[i].Tabs[j].SessionIDs = append(t.SessionIDs, id)
			}
		}
	}
	nodes := doc.PaneLayouts[key]
	if len(nodes) == 0 {
		nodes = []PaneNode{{ID: target}}
	}
	index := slices.IndexFunc(nodes, func(n PaneNode) bool { return n.ID == target && n.Axis == "" })
	if index < 0 {
		return errors.New("target not in active split")
	}
	doc.PaneLayouts[key] = slices.Replace(nodes, index, index+1, PaneNode{ID: newID(), Axis: axis, Ratio: .5}, PaneNode{ID: target}, PaneNode{ID: id})
	return c.call("PUT", "workspace", doc, nil)
}
func (c *workbenchClient) upload(id, name string) (string, error) {
	st, err := os.Lstat(name)
	if err != nil || !st.Mode().IsRegular() || st.Size() > maxAttachmentSize {
		return "", errors.New("expected a regular file up to 100 MiB")
	}
	f, err := os.Open(name)
	if err != nil {
		return "", err
	}
	defer f.Close()
	root := "sessions/" + id + "/attachments"
	var ticket struct{ ID, Path string }
	if err := c.call("POST", root, map[string]any{"name": filepath.Base(name), "size": st.Size(), "requestId": newID()}, &ticket); err != nil {
		return "", err
	}
	if !attachmentUUID.MatchString(ticket.ID) {
		return "", errors.New("invalid ticket")
	}
	route := root + "/" + ticket.ID
	if err := c.call("PUT", route, f, &ticket); err != nil {
		_ = c.call("DELETE", route, nil, nil)
		return "", err
	}
	if !filepath.IsAbs(ticket.Path) || strings.IndexFunc(ticket.Path, unicode.IsControl) >= 0 {
		return "", errors.New("invalid path")
	}
	return ticket.Path, nil
}
func runWorkbench(args []string) (int, error) {
	if len(args) == 0 || args[0] == "help" || args[0] == "--help" {
		fmt.Println(workbenchUsage)
		return 0, nil
	}
	op := args[0]
	if op == "skill" {
		return 0, workbenchSkill(args[1:])
	}
	flags := flag.NewFlagSet(op, flag.ContinueOnError)
	home, err := os.UserHomeDir()
	if err != nil {
		return 1, err
	}
	profiles := filepath.Join(home, ".config", "tentacle", "hosts")
	host := flags.String("host", "local", "profile name")
	stateDir := flags.String("state-dir", filepath.Join(home, "Library", "Application Support", "Tentacle", "Host"), "local Host directory")
	file := flags.String("connection", "", "private connection file")
	asJSON := flags.Bool("json", false, "JSON output")
	pending := flags.Bool("pending", false, "needs attention")
	target := flags.String("target", "", "session ID, unique prefix or title")
	lines := flags.Int("lines", 120, "history lines")
	label := flags.String("label", "", "session title")
	cwd := flags.String("cwd", "", "directory on host")
	split := flags.String("split", "", "right or below")
	wait := flags.Bool("wait", false, "wait for exit")
	text := flags.String("text", "", "single line of text")
	enter := flags.Bool("enter", false, "send Return")
	kind := flags.String("type", "", "event type")
	after := flags.Uint64("after", 0, "last observed cursor")
	if err := flags.Parse(args[1:]); err != nil {
		return 1, err
	}
	if op == "hosts" {
		names := []string{}
		entries, e := os.ReadDir(profiles)
		if e != nil && !os.IsNotExist(e) {
			return 1, e
		}
		for _, v := range entries {
			if v.Type().IsRegular() && strings.HasSuffix(v.Name(), ".json") {
				names = append(names, strings.TrimSuffix(v.Name(), ".json"))
			}
		}
		if *asJSON {
			return 0, json.NewEncoder(os.Stdout).Encode(names)
		}
		for _, name := range names {
			fmt.Println(name)
		}
		return 0, nil
	}
	if !safeAccessID(*host) {
		return 1, errors.New("invalid host name")
	}
	if op == "connect" {
		if os.Getenv("TENTACLE_IPC_TOKEN") != "" || *file != "" {
			return 1, errors.New("connect from a local shell outside Relay")
		}
		return 0, registerLocalCLI(*stateDir, profiles, *host)
	}
	explicit := false
	flags.Visit(func(f *flag.Flag) {
		if f.Name == "host" {
			explicit = true
		}
	})
	if !explicit && *file == "" {
		*file = os.Getenv("TENTACLE_CONNECTION_FILE")
	}
	if *file == "" {
		*file = filepath.Join(profiles, *host+".json")
	} else if explicit {
		return 1, errors.New("choose --host or --connection")
	}
	if op != "run" && op != "upload" && flags.NArg() != 0 {
		return 1, errors.New("use --target for session selection")
	}
	c, err := openWorkbench(*file)
	if err != nil {
		return 1, err
	}
	defer c.http.CloseIdleConnections()
	output := func(v any) error { return json.NewEncoder(os.Stdout).Encode(v) }
	if op == "events" {
		return 0, c.events(*kind, *after, *asJSON)
	}
	if op == "activity" {
		var results struct{ Tabs []TabSummary }
		if err := c.call("GET", "relay/tabs", nil, &results); err != nil {
			return 1, err
		}
		rows := []TabSummary{}
		for _, t := range results.Tabs {
			p := t.Program
			if *pending && (p == nil || p.Acknowledged || p.State != "blocked" && p.State != "error") {
				continue
			}
			rows = append(rows, t)
			if !*asJSON {
				state := t.ActivityState
				if p != nil {
					state = p.State
				}
				fmt.Printf("%s\t%s\t%q\n", t.SessionID, state, t.Title)
			}
		}
		if *asJSON {
			return 0, output(rows)
		}
		return 0, nil
	}
	list, err := c.sessions()
	if err != nil {
		return 1, err
	}
	if op == "ls" {
		if *asJSON {
			return 0, output(list)
		}
		for _, s := range list {
			fmt.Printf("%s\t%s\t%q\t%q\n", s.ID, s.State, s.Title, s.Cwd)
		}
		return 0, nil
	}
	var session Session
	if op == "run" && *split != "" && *target == "" {
		*target = os.Getenv("TENTACLE_SESSION_ID")
		if *target == "" && len(list) == 1 {
			*target = list[0].ID
		}
	}
	if op != "run" || *split != "" {
		session, err = workbenchTarget(list, *target)
		if err != nil {
			return 1, err
		}
	}
	switch op {
	case "capture":
		var r struct{ Text string }
		if err := c.call("GET", fmt.Sprintf("sessions/%s/history?lines=%d", session.ID, *lines), nil, &r); err != nil {
			return 1, err
		}
		if *asJSON {
			return 0, output(map[string]string{"text": r.Text})
		}
		fmt.Println(r.Text)
		return 0, nil
	case "focus":
		err := c.call("POST", "sessions/"+session.ID+"/focus", nil, nil)
		if err == nil && *asJSON {
			return 0, output(map[string]string{"requested": session.ID})
		}
		return 0, err
	case "upload":
		if flags.NArg() != 1 {
			return 1, errors.New("expected one file")
		}
		path, e := c.upload(session.ID, flags.Arg(0))
		if e != nil {
			return 1, e
		}
		if *asJSON {
			return 0, output(map[string]string{"path": path})
		}
		fmt.Println(path)
		return 0, nil
	case "send", "resume":
		if *text == "" && !*enter && op == "send" || len(*text) >= 64*1024 || strings.IndexFunc(*text, unicode.IsControl) >= 0 {
			return 1, errors.New("expected plain text under 64 KiB")
		}
		if *enter {
			*text += "\r"
		}
		err := c.writeInput(session.ID, *text, op == "resume")
		if err == nil && *asJSON {
			return 0, output(map[string]string{"accepted": session.ID})
		}
		return 0, err
	case "run":
		axis := map[string]string{"below": "vertical", "right": "horizontal"}[*split]
		if flags.NArg() == 0 || *split != "" && axis == "" {
			return 1, errors.New(workbenchUsage)
		}
		if *cwd == "" && *split != "" {
			*cwd = session.Cwd
		}
		var result struct{ Session Session }
		req := createRequest{RequestID: newID(), Title: *label, Cwd: *cwd, Command: flags.Args()}
		if err := c.call("POST", "sessions", req, &result); err != nil {
			return 1, err
		}
		if *split != "" {
			if err := c.split(session.ID, result.Session.ID, axis); err != nil {
				return 1, fmt.Errorf("created %s but split failed: %w", result.Session.ID, err)
			}
		}
		session = result.Session
		if !*wait {
			if *asJSON {
				return 0, output(session)
			}
			fmt.Println(session.ID)
			return 0, nil
		}
	case "wait":
	default:
		return 1, errors.New(workbenchUsage)
	}
	for {
		if session.ExitCode != nil {
			if *asJSON {
				if err := output(session); err != nil {
					return 1, err
				}
			} else {
				fmt.Printf("%s\t%d\n", session.ID, *session.ExitCode)
			}
			return *session.ExitCode, nil
		}
		if session.State != "running" && session.State != "starting" {
			return 1, fmt.Errorf("session %s", session.State)
		}
		time.Sleep(250 * time.Millisecond)
		list, err = c.sessions()
		if err != nil {
			return 1, err
		}
		session, err = workbenchTarget(list, session.ID)
		if err != nil {
			return 1, err
		}
	}
}

// Explicit local enrollment uses the Desktop authorization mechanism without
// rotating the Host pairing secret. A profile is never silently replaced.
func registerLocalCLI(stateDir, profiles, host string) error {
	if !filepath.IsAbs(stateDir) {
		return errors.New("expected absolute state directory")
	}
	if err := os.MkdirAll(profiles, 0700); err != nil {
		return err
	}
	path := filepath.Join(profiles, host+".json")
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
	if err != nil {
		return err
	}
	success := false
	defer func() {
		f.Close()
		if !success {
			os.Remove(path)
		}
	}()
	token := newID() + newID()
	hash := sha256.Sum256([]byte(token))
	b, _ := json.Marshal(map[string]string{"tokenSHA256": hex.EncodeToString(hash[:]), "name": "Tentacle CLI", "platform": "macos"})
	var out bytes.Buffer
	if err := authorizeLocal(stateDir, bytes.NewReader(b), &out); err != nil {
		return err
	}
	var p workbenchProfile
	if err := json.Unmarshal(out.Bytes(), &p); err != nil {
		return err
	}
	p.Token = token
	if err := json.NewEncoder(f).Encode(p); err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		return err
	}
	success = true
	return nil
}
