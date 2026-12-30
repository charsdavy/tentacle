package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const (
	quitModeKill     = "kill"
	quitModeDetach   = "detach"
	quitModePreserve = "preserve"
)

// quitHost preserves backwards compatibility for existing callers and tests,
// defaulting to full session termination (kill mode).
func quitHost(dir string, parentPID int) error {
	return quitHostWithMode(dir, parentPID, quitModeKill)
}

// quitHostWithMode stops the local tentacle-host gracefully (flushing VT
// checkpoints via Host.Shutdown) and then handles tentacle-pty-host + state.json
// according to mode:
//   - "detach": keep tentacle-pty-host running if any PTY is alive; shut it down if 0 alive.
//   - "preserve": stop tentacle-pty-host but retain checkpoints and mark active sessions dormant.
//   - "kill": stop tentacle-pty-host, remove checkpoints, and clear all session records.
func quitHostWithMode(dir string, parentPID int, mode string) error {
	mode = strings.ToLower(strings.TrimSpace(mode))
	if mode == "" {
		mode = quitModeKill
	}
	switch mode {
	case quitModeKill, quitModeDetach, quitModePreserve:
	default:
		return fmt.Errorf("invalid quit mode %q (expected detach, preserve, or kill)", mode)
	}

	lock, err := os.OpenFile(filepath.Join(dir, "service.lock"), os.O_RDWR, 0)
	if errors.Is(err, os.ErrNotExist) {
		return finalizeQuitMode(dir, mode)
	}
	if err != nil {
		return err
	}
	defer lock.Close()

	signalled := false
	deadline := time.Now().Add(15 * time.Second)
	for {
		err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
		if err == nil {
			break
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) {
			return err
		}
		if time.Now().After(deadline) {
			return errors.New("timed out waiting for the local host to stop")
		}
		if !signalled {
			r, err := readRuntime(dir)
			if err == nil && r.PID > 0 && r.Start != "" && processStart(r.PID) == r.Start {
				if parentPID != 0 && r.ParentPID != 0 && parentPID != r.ParentPID {
					return nil
				}
				if err := syscall.Kill(r.PID, syscall.SIGTERM); err != nil && !errors.Is(err, syscall.ESRCH) {
					return err
				}
				signalled = true
			}
		}
		time.Sleep(50 * time.Millisecond)
	}
	return finalizeQuitMode(dir, mode)
}

func finalizeQuitMode(dir, mode string) error {
	switch mode {
	case quitModeDetach:
		alive, running, err := probePrivatePtyHostAliveSessions(dir)
		if err != nil {
			// Do not kill live terminals on a transient probe error.
			return nil
		}
		if running && alive == 0 {
			hasSavedSessions := stateHasSessions(dir)
			return shutdownPrivatePtyHostWithOptions(dir, !hasSavedSessions)
		}
		return nil
	case quitModePreserve:
		if err := shutdownPrivatePtyHostWithOptions(dir, false); err != nil {
			return err
		}
		return markSessionsDormant(dir)
	default:
		if err := shutdownPrivatePtyHostWithOptions(dir, true); err != nil {
			return err
		}
		return clearTerminatedSessions(dir)
	}
}

func stateHasSessions(dir string) bool {
	b, err := os.ReadFile(filepath.Join(dir, "state.json"))
	if err != nil {
		return false
	}
	var db database
	if err := json.Unmarshal(b, &db); err != nil {
		return false
	}
	return len(db.Sessions) > 0
}

func markSessionsDormantInDatabase(db *database) bool {
	changed := false
	for _, s := range db.Sessions {
		if s == nil {
			continue
		}
		if s.PtyID != 0 {
			s.PtyID = 0
			changed = true
		}
		if s.Agent != "" {
			s.Agent = ""
			changed = true
		}
		if s.State == "running" || s.State == "starting" {
			s.State = "dormant"
			s.ExitCode = nil
			changed = true
		}
	}
	return changed
}

func markSessionsDormant(dir string) error {
	path := filepath.Join(dir, "state.json")
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	var db database
	if err := json.Unmarshal(b, &db); err != nil {
		return err
	}
	if !markSessionsDormantInDatabase(&db) {
		return nil
	}
	return atomicJSON(path, db)
}

func clearSessionsInDatabase(db *database) bool {
	changed := len(db.Sessions) > 0 || len(db.Receipts) > 0
	if db.Sessions == nil || len(db.Sessions) > 0 {
		db.Sessions = map[string]*Session{}
	}
	if db.Receipts == nil || len(db.Receipts) > 0 {
		db.Receipts = map[string]receipt{}
	}
	workspaceChanged := false
	for wi := range db.Workspace.Workspaces {
		for ti := range db.Workspace.Workspaces[wi].Tabs {
			if len(db.Workspace.Workspaces[wi].Tabs[ti].SessionIDs) > 0 {
				db.Workspace.Workspaces[wi].Tabs[ti].SessionIDs = []string{}
				workspaceChanged = true
			}
		}
	}
	if workspaceChanged {
		db.Workspace.Revision++
		changed = true
	}
	return changed
}

func clearTerminatedSessions(dir string) error {
	path := filepath.Join(dir, "state.json")
	b, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	var db database
	if err := json.Unmarshal(b, &db); err != nil {
		return err
	}
	if !clearSessionsInDatabase(&db) {
		return nil
	}
	return atomicJSON(path, db)
}
