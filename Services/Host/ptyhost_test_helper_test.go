package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"testing"
)

var (
	testPtyHostOnce sync.Once
	testPtyHostPath string
	testPtyHostErr  error
)

func testPtyHost(t *testing.T) string {
	t.Helper()
	if envPath := os.Getenv("TENTACLE_TEST_PTY_HOST"); envPath != "" {
		return envPath
	}
	testPtyHostOnce.Do(func() {
		dir, err := os.MkdirTemp("", "tentacle-test-ptyhost-*")
		if err != nil {
			testPtyHostErr = err
			return
		}
		outPath := filepath.Join(dir, "tentacle-pty-host")
		cmd := exec.Command("go", "build", "-o", outPath, ".")
		cmd.Dir = filepath.Join("..", "PtyHost")
		cmd.Env = append(os.Environ(), "CGO_ENABLED=0")
		if out, err := cmd.CombinedOutput(); err != nil {
			testPtyHostErr = errors.New("build tentacle-pty-host for tests: " + err.Error() + ": " + string(out))
			return
		}
		testPtyHostPath = outPath
	})
	if testPtyHostErr != nil {
		t.Fatal(testPtyHostErr)
	}
	return testPtyHostPath
}

func newTestHost(t *testing.T, dir, shell string) *Host {
	t.Helper()
	h, err := NewHost(dir, testPtyHost(t), shell)
	if err != nil {
		t.Fatalf("NewHost failed: %v", err)
	}
	t.Cleanup(func() {
		h.Shutdown()
		_ = shutdownPrivatePtyHost(dir)
	})
	return h
}

func (h *Host) testWriteSession(id string, data []byte) error {
	h.mu.Lock()
	s := h.db.Sessions[id]
	var ptyID uint32
	if s != nil {
		ptyID = s.PtyID
	}
	h.mu.Unlock()
	if ptyID == 0 || h.ptyClient == nil {
		return errors.New("session pty unavailable")
	}
	return h.ptyClient.Write(ptyID, data)
}

func (h *Host) testSessionSize(id string) (int, int, error) {
	h.mu.Lock()
	s := h.db.Sessions[id]
	var ptyID uint32
	if s != nil {
		ptyID = s.PtyID
	}
	h.mu.Unlock()
	if ptyID == 0 || h.ptyClient == nil {
		return 0, 0, errors.New("session pty unavailable")
	}
	sum, err := h.ptyClient.Inspect(ptyID)
	if err != nil {
		return 0, 0, err
	}
	return sum.Cols, sum.Rows, nil
}
