package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestWorkbenchLifecycle(t *testing.T) {
	h, srv, token := fixture(t)
	dir := t.TempDir()
	path := filepath.Join(dir, "host.json")
	p := workbenchProfile{h.db.HostID, srv.URL, token, fmt.Sprintf("%x", sha256.Sum256(srv.Certificate().Raw))}
	data, _ := json.Marshal(p)
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	c, e := openWorkbench(path)
	if e != nil {
		t.Fatal(e)
	}
	defer c.http.CloseIdleConnections()
	id := newSession(t, srv, token)
	id2 := newSession(t, srv, token)
	if err := c.split(id, id2, "vertical"); err != nil {
		t.Fatal(err)
	}
	if err := c.writeInput(id, "echo TEST_CLI\r", false); err != nil {
		t.Fatal(err)
	}
	time.Sleep(100 * time.Millisecond)
	var history struct{ Text string }
	if e := c.call("GET", "sessions/"+id+"/history", nil, &history); e != nil || !strings.Contains(history.Text, "TEST_CLI") {
		t.Fatal(e, history)
	}
	code, err := runWorkbench([]string{"run", "--connection", path, "--cwd", dir, "--wait", "--", "/bin/sh", "-c", "exit 7"})
	if code != 7 || err != nil {
		t.Fatal(code, err)
	}
	if _, e := workbenchTarget([]Session{{ID: "ab1"}, {ID: "ab2"}}, "ab"); e == nil {
		t.Fatal("ambiguous id")
	}
	p.Pin = strings.Repeat("1", 64)
	data, _ = json.Marshal(p)
	os.WriteFile(path, data, 0600)
	if _, err := openWorkbench(path); err == nil {
		t.Fatal("wrong pin")
	}
}
func TestWorkbenchSkill(t *testing.T) {
	d := filepath.Join(t.TempDir(), "tentacle")
	for _, op := range []string{"install", "update", "uninstall", "install"} {
		if err := manageWorkbenchSkill(d, op); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(d, "SKILL.md"), []byte("mine"), 0600); err != nil {
		t.Fatal(err)
	}
	for _, op := range []string{"install", "update", "uninstall"} {
		if err := manageWorkbenchSkill(d, op); err == nil {
			t.Fatal(op)
		}
	}
}
