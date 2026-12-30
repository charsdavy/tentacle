package main

import (
	"fmt"
	"os"
	"slices"
	"strings"
	"testing"
	"time"
)

// Run explicitly on a quiet machine. Report timings instead of asserting them
// so host load and process-table size do not make correctness CI flaky.
func TestWorkbenchProfile(t *testing.T) {
	if os.Getenv("TENTACLE_PROFILE") != "1" {
		t.Skip("opt-in PTY and scrollback timings")
	}
	measure := func(name string, n int, f func()) {
		f()
		samples := make([]time.Duration, n)
		for i := range samples {
			start := time.Now()
			f()
			samples[i] = time.Since(start)
		}
		slices.Sort(samples)
		t.Logf("%s n=%d p50=%v p95=%v", name, n, samples[(n-1)/2], samples[(95*n+99)/100-1])
	}
	s := &terminalStream{cols: 80, rows: 24}
	s.emu = s.buildEmulatorLocked(s.cols, s.rows)
	defer s.emu.Close()
	if _, err := s.emu.Write([]byte(strings.Repeat("测试 🐙 run tests\r\n", maxScrollbackLines+50))); err != nil {
		t.Fatal(err)
	}
	if s.emu.ScrollbackLen() != maxScrollbackLines {
		t.Fatal(s.emu.ScrollbackLen())
	}
	measure("scrollback-50k-tail80", 40, func() {
		lines, truncated, _ := s.plainTextLines(80)
		if !truncated || len(lines) != 80 || lines[79] != "测试 🐙 run tests" {
			t.Fatal(lines)
		}
	})
	h, srv, token := fixtureWithMonitor(t, false)
	for range 20 {
		newSession(t, srv, token)
	}
	measure("querySessions", 20, func() {
		if len(h.querySessions()) != 20 {
			t.Fatal("missing PTY")
		}
	})
	measure("usage", 20, func() { h.refreshLiveSessionTokenUsage(false) })
	h.mu.Lock()
	list := orderedSessions(h.db.Sessions)
	h.mu.Unlock()
	measure("summaries", 40, func() { h.sessionSummaries(list) })
}

func TestWorkbenchTailMatchesFullHistory(t *testing.T) {
	s := &terminalStream{cols: 48, rows: 6}
	s.emu = s.buildEmulatorLocked(s.cols, s.rows)
	defer s.emu.Close()
	for i := range 120 {
		if _, err := fmt.Fprintf(s.emu, "\x1b[32mline %03d 测试 🐙\x1b[0m\r\n", i); err != nil {
			t.Fatal(err)
		}
	}
	for _, sequence := range []string{"", "\x1b[?1049hALT\r\n", "\x1b[?1049l"} {
		if _, err := s.emu.Write([]byte(sequence)); err != nil {
			t.Fatal(err)
		}
		if s.alternate.Load() {
			s.normalScreen = []string{"normal", "", "tail", ""}
		}
		full, cut, alt := s.plainTextLines(0)
		if cut || len(full) < 110 {
			t.Fatal(cut, len(full))
		}
		for _, n := range []int{1, 4, 6, 8, 80, len(full), len(full) + 1} {
			tail, truncated, inAlt := s.plainTextLines(n)
			if !slices.Equal(tail, full[max(0, len(full)-n):]) || truncated != (len(full) > n) || alt != inAlt {
				t.Fatalf("tail mismatch alt=%v n=%d length=%d", alt, n, len(tail))
			}
		}
	}
}
