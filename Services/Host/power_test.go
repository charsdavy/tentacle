package main

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

type testInhibitor struct {
	dead  bool
	stops int
}

func (p *testInhibitor) exited() bool { return p.dead }
func (p *testInhibitor) stop()        { p.dead = true; p.stops++ }

func TestPowerLifecycle(t *testing.T) {
	dir := t.TempDir()
	ac := false
	starts := 0
	var child *testInhibitor
	p := &powerController{dir: dir, remote: true, supported: true,
		onAC:  func() (bool, error) { return ac, nil },
		start: func() (sleepInhibitor, error) { starts++; child = &testInhibitor{}; return child, nil }}
	defer p.close()
	check := func(want string) {
		t.Helper()
		if got := p.update(); got.State != want {
			t.Fatalf("got %+v, want %s", got, want)
		}
	}
	check("waitingForPower")
	if starts != 0 {
		t.Fatal("started on battery by default")
	}
	ac = true
	check("active")
	check("active")
	if starts != 1 {
		t.Fatal("duplicate assertion")
	}
	ac = false
	check("waitingForPower")
	if child.stops != 1 {
		t.Fatal("unplugging did not release assertion")
	}
	if err := atomicJSON(filepath.Join(dir, "power-settings.json"), powerSettings{Mode: "always"}); err != nil {
		t.Fatal(err)
	}
	check("active")
	child.dead = true
	check("error")
	check("active")
	if starts != 3 {
		t.Fatal("did not recover after helper exit")
	}
	if err := atomicJSON(filepath.Join(dir, "power-settings.json"), powerSettings{Mode: "off"}); err != nil {
		t.Fatal(err)
	}
	check("off")
	if child.stops != 1 {
		t.Fatal("disabling did not release assertion")
	}
}

func TestPowerFailsClosed(t *testing.T) {
	dir := t.TempDir()
	child := &testInhibitor{}
	p := &powerController{dir: dir, remote: true, supported: true, child: child,
		onAC: func() (bool, error) { return false, errors.New("power unavailable") }}
	if s := p.update(); s.State != "error" || s.Error == "" {
		t.Fatalf("%+v", s)
	}
	if child.stops != 1 {
		t.Fatal("source error left assertion held")
	}
	if err := os.WriteFile(filepath.Join(dir, "power-settings.json"), []byte(`{"mode":"invalid"}`), 0600); err != nil {
		t.Fatal(err)
	}
	if s := p.update(); s.State != "error" {
		t.Fatalf("%+v", s)
	}
	if err := os.WriteFile(filepath.Join(dir, "power-settings.json"), []byte(`{`), 0600); err != nil {
		t.Fatal(err)
	}
	if s := p.update(); s.State != "error" {
		t.Fatalf("%+v", s)
	}
}

func TestPowerNeverStartsForLocalOrUnsupportedHost(t *testing.T) {
	for _, tc := range []struct {
		remote, supported bool
		want              string
	}{
		{false, true, "localOnly"}, {true, false, "unsupported"},
	} {
		p := &powerController{dir: t.TempDir(), remote: tc.remote, supported: tc.supported}
		if s := p.update(); s.State != tc.want {
			t.Fatalf("%+v", s)
		}
	}
}

func TestPowerStartFailureAndShutdown(t *testing.T) {
	p := &powerController{dir: t.TempDir(), remote: true, supported: true,
		onAC:  func() (bool, error) { return true, nil },
		start: func() (sleepInhibitor, error) { return nil, errors.New("cannot launch") }}
	if s := p.update(); s.State != "error" || s.Error != "cannot launch" {
		t.Fatalf("%+v", s)
	}
	child := &testInhibitor{}
	p.start = func() (sleepInhibitor, error) { return child, nil }
	if s := p.update(); s.State != "active" {
		t.Fatalf("%+v", s)
	}
	p.close()
	p.close()
	if child.stops != 1 {
		t.Fatal("shutdown must release exactly once")
	}
}

func TestClosedDisplayLeaseFollowsPolicy(t *testing.T) {
	dir := t.TempDir()
	if err := atomicJSON(filepath.Join(dir, "power-settings.json"), powerSettings{Mode: "ac", ClosedDisplay: true}); err != nil {
		t.Fatal(err)
	}
	ac := true
	var requests []string
	p := &powerController{dir: dir, remote: true, supported: true,
		onAC:          func() (bool, error) { return ac, nil },
		start:         func() (sleepInhibitor, error) { return &testInhibitor{}, nil },
		closedDisplay: func(mode string) (string, error) { requests = append(requests, mode); return "active", nil }}
	if s := p.update(); s.ClosedDisplayState != "active" {
		t.Fatalf("%+v", s)
	}
	p.update() // Renew while no UI or terminal client is connected.
	ac = false
	if s := p.update(); s.ClosedDisplayState != "inactive" {
		t.Fatalf("%+v", s)
	}
	if len(requests) != 3 || requests[0] != "ac" || requests[1] != "ac" || requests[2] != "off" {
		t.Fatalf("%v", requests)
	}
	ac = true
	p.closedDisplay = func(mode string) (string, error) { return "needsApproval", errors.New("not approved") }
	if s := p.update(); s.State != "active" || s.ClosedDisplayState != "needsApproval" {
		t.Fatalf("idle protection must survive missing authorization: %+v", s)
	}
	p.close()
}
