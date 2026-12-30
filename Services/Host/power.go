package main

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
)

type powerSettings struct {
	Mode          string `json:"mode"`
	ClosedDisplay bool   `json:"closedDisplay"`
}

type powerStatus struct {
	Mode               string `json:"mode"`
	State              string `json:"state"`
	Error              string `json:"error,omitempty"`
	ClosedDisplayState string `json:"closedDisplayState"`
	ClosedDisplayError string `json:"closedDisplayError,omitempty"`
}

func readPowerSettings(dir string) (powerSettings, error) {
	s := powerSettings{Mode: "ac"}
	b, err := os.ReadFile(filepath.Join(dir, "power-settings.json"))
	if os.IsNotExist(err) {
		return s, nil
	}
	if err != nil {
		return s, err
	}
	if err = json.Unmarshal(b, &s); err != nil {
		return s, err
	}
	return s, validatePowerMode(s.Mode)
}

func validatePowerMode(mode string) error {
	switch mode {
	case "off", "ac", "always":
		return nil
	default:
		return errors.New("invalid keep-awake mode; expected off, ac, or always")
	}
}

type sleepInhibitor interface {
	exited() bool
	stop()
}

// Owned by the serve loop, not the App or an individual connection. An idle
// remote Host must remain reachable before the next client connects, too.
type powerController struct {
	dir             string
	remote          bool
	supported       bool
	onAC            func() (bool, error)
	start           func() (sleepInhibitor, error)
	child           sleepInhibitor
	closedDisplay   func(string) (string, error)
	closedRequested bool
}

func (p *powerController) close() {
	if p.child != nil {
		p.child.stop()
		p.child = nil
	}
	if p.closedRequested && p.closedDisplay != nil {
		_, _ = p.closedDisplay("off")
		p.closedRequested = false
	}
}

func (p *powerController) update() powerStatus {
	status := p.updateIdle()
	status.ClosedDisplayState = "off"
	s, err := readPowerSettings(p.dir)
	if err != nil || !s.ClosedDisplay || status.State != "active" {
		if p.closedRequested && p.closedDisplay != nil {
			_, releaseErr := p.closedDisplay("off")
			if releaseErr != nil {
				status.ClosedDisplayError = releaseErr.Error()
				status.ClosedDisplayState = "error"
			}
			p.closedRequested = false
		}
		if s.ClosedDisplay && status.State != "active" {
			status.ClosedDisplayState = "inactive"
		}
		return status
	}
	if p.closedDisplay == nil {
		status.ClosedDisplayState = "unsupported"
		return status
	}
	p.closedRequested = true
	state, err := p.closedDisplay(s.Mode)
	status.ClosedDisplayState = state
	if err != nil {
		status.ClosedDisplayError = err.Error()
	}
	return status
}

func (p *powerController) updateIdle() powerStatus {
	s, err := readPowerSettings(p.dir)
	status := powerStatus{Mode: s.Mode}
	fail := func(err error) powerStatus {
		p.close()
		status.State, status.Error = "error", err.Error()
		return status
	}
	if err != nil {
		return fail(err)
	}
	switch {
	case s.Mode == "off":
		status.State = "off"
	case !p.remote:
		status.State = "localOnly"
	case !p.supported:
		status.State = "unsupported"
	default:
		status.State = "active"
		if s.Mode == "ac" {
			ac, err := p.onAC()
			if err != nil {
				return fail(err)
			}
			if !ac {
				status.State = "waitingForPower"
			}
		}
	}
	if status.State != "active" {
		p.close()
		return status
	}
	if p.child != nil && p.child.exited() {
		return fail(errors.New("keep-awake process exited; retrying automatically"))
	}
	if p.child == nil {
		p.child, err = p.start()
		if err != nil {
			return fail(err)
		}
	}
	return status
}
