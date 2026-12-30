package main

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

func newPowerController(dir string, remote bool) *powerController {
	return &powerController{dir: dir, remote: remote, supported: true, onAC: externalPower, start: startSleepInhibitor, closedDisplay: requestClosedDisplay}
}

func requestClosedDisplay(mode string) (string, error) {
	connection, err := net.DialTimeout("unix", "/var/run/cn.charsdavy.tentacle.power/control.sock", time.Second)
	if err != nil {
		return "unavailable", errors.New("closed-display helper is not responding")
	}
	defer connection.Close()
	_ = connection.SetDeadline(time.Now().Add(3 * time.Second))
	if err = json.NewEncoder(connection).Encode(map[string]string{"mode": mode}); err != nil {
		return "error", err
	}
	var reply struct {
		State string `json:"state"`
		Error string `json:"error"`
	}
	if err = json.NewDecoder(connection).Decode(&reply); err != nil {
		return "error", err
	}
	if reply.Error != "" {
		return "error", errors.New(reply.Error)
	}
	if reply.State != "active" && reply.State != "off" && reply.State != "waitingForPower" && reply.State != "lowBattery" {
		return "error", errors.New("invalid closed-display helper response")
	}
	return reply.State, nil
}

func externalPower() (bool, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/pmset", "-g", "batt")
	cmd.Env = append(os.Environ(), "LC_ALL=C")
	b, err := cmd.Output()
	if err != nil {
		return false, errors.New("cannot determine Mac power source")
	}
	line, _, _ := strings.Cut(string(b), "\n")
	switch {
	case strings.Contains(line, "'AC Power'"):
		return true, nil
	case strings.Contains(line, "'Battery Power'"), strings.Contains(line, "'UPS Power'"):
		return false, nil
	default:
		return false, errors.New("unrecognized Mac power source")
	}
}

type caffeinateProcess struct {
	cmd  *exec.Cmd
	done chan struct{}
}

func startSleepInhibitor() (sleepInhibitor, error) {
	// -i allows the display to sleep. -w releases the assertion even if the Host
	// is killed without cleanup. This does NOT override lid-close or manual sleep.
	cmd := exec.Command("/usr/bin/caffeinate", "-i", "-w", strconv.Itoa(os.Getpid()))
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	p := &caffeinateProcess{cmd: cmd, done: make(chan struct{})}
	go func() { _ = cmd.Wait(); close(p.done) }()
	return p, nil
}

func (p *caffeinateProcess) exited() bool {
	select {
	case <-p.done:
		return true
	default:
		return false
	}
}

func (p *caffeinateProcess) stop() {
	if !p.exited() {
		_ = p.cmd.Process.Kill()
	}
	<-p.done
}
