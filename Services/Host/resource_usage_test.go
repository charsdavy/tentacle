package main

import (
	"bytes"
	"slices"
	"testing"
	"time"
)

func BenchmarkStreamIngest(b *testing.B) {
	for _, n := range []int{1, 48 * 1024} {
		name := "single-byte"
		if n > 1 {
			name = "48KiB"
		}
		b.Run(name, func(b *testing.B) {
			s := newTerminalStream(&Host{}, "bench", 80, 24, nil)
			defer s.stop()
			data := bytes.Repeat([]byte{'\r'}, n)
			s.h.noteSessionOutputByID(s.sessionID, nil, make([]byte, maxOutputTailBytes))
			b.ReportAllocs()
			b.ResetTimer()
			for range b.N {
				s.ingest(data)
			}
			b.ReportMetric(float64(len(s.journal)), "retained-frames")
		})
	}
}

func BenchmarkResumeLatest(b *testing.B) {
	s := newTerminalStream(&Host{}, "bench", 80, 24, nil)
	defer s.stop()
	for range 8192 {
		s.ingest([]byte{'\r'})
	}
	v := &viewer{}
	b.ReportAllocs()
	b.ResetTimer()
	for range b.N {
		a := s.prepare(v, s.token, s.seq, 1, 80, 24, true)
		if !a.resumed || len(a.replay) != 0 {
			b.Fatal("invalid resume")
		}
	}
}

func TestOutputTailWrapAndOwnership(t *testing.T) {
	var tail outputTail
	var want []byte
	for i, n := range []int{1, 0, 125, maxOutputTailBytes - 100, 27, maxOutputTailBytes - 5, maxOutputTailBytes, maxOutputTailBytes + 9, 3} {
		data := bytes.Repeat([]byte{byte(i + 1)}, n)
		want = append(want, data...)
		want = want[max(0, len(want)-maxOutputTailBytes):]
		tail.append(data)
		clear(data)
		got := tail.snapshot()
		if !bytes.Equal(got, want) || cap(tail.buf) > maxOutputTailBytes {
			t.Fatalf("invalid preview after write %d", i)
		}
		clear(got)
	}
}

func TestTinyOutputBoundsJournalAndPreservesReplay(t *testing.T) {
	s := newTerminalStream(&Host{}, "bounds", 80, 24, nil)
	defer s.stop()
	data := []byte{'\r'}
	for range maxStreamJournalChunks + 1 {
		s.ingest(data)
	}
	data[0] = 'x'
	if len(s.journal) != maxStreamJournalChunks || s.journalMinSeq != 2 || s.journalAt != maxStreamJournalChunks {
		t.Fatal("unbounded or inconsistent journal")
	}
	prepare := func(seq uint64) *streamAttachment { return s.prepare(&viewer{}, s.token, seq, 1, 80, 24, true) }
	if prepare(0).resumed {
		t.Fatal("evicted sequence must receive a full snapshot")
	}
	a := prepare(1)
	if !a.resumed || len(a.replay) != maxStreamJournalChunks {
		t.Fatal("missing replay at boundary")
	}
	s.ingest(data)
	if first := a.replay[0]; first.seq != 2 || string(first.data) != "\r" {
		t.Fatal("replay changed after buffer reuse or eviction")
	}
	if latest := prepare(s.seq - 1); !latest.resumed || len(latest.replay) != 1 || string(latest.replay[0].data) != "x" {
		t.Fatal("incorrect incremental replay")
	}
	if current := prepare(s.seq); !current.resumed || cap(current.replay) != 0 {
		t.Fatal("unnecessary replay allocation")
	}
}

func TestQuietMetadataProbes(t *testing.T) {
	var probe metadataProbe
	now := time.Now()
	jobs := []liveSessionEntry{{id: "s", ptyID: 1, pid: 42, fgPgid: 42, alive: true}}
	if !probe.due(now, jobs, nil) {
		t.Fatal("initial probe skipped")
	}
	probe.record(now, jobs)
	if probe.due(now.Add(4*time.Second), jobs, nil) || !probe.due(now.Add(5*time.Second), jobs, nil) {
		t.Fatal("incorrect quiet probe interval")
	}
	if !probe.due(now.Add(time.Second), jobs, map[string]time.Time{"s": now.Add(time.Millisecond)}) {
		t.Fatal("output did not trigger probe")
	}
	for _, change := range []liveSessionEntry{
		{id: "s", ptyID: 1, pid: 42, fgPgid: 56, alive: true},
		{id: "s", ptyID: 1, pid: 43, fgPgid: 42, alive: true},
		{id: "new", ptyID: 2, pid: 42, fgPgid: 42, alive: true},
	} {
		if !probe.due(now.Add(time.Second), []liveSessionEntry{change}, nil) {
			t.Fatalf("missed change: %+v", change)
		}
	}
}

func TestCompactHistoryKeepsStylesAndHandlesSplitErase(t *testing.T) {
	s := newTerminalStream(&Host{}, "history", 40, 3, nil)
	defer s.stop()
	s.ingest(bytes.Repeat([]byte("\x1b[31m历史\x1b[0m line\r\n"), 2000))
	if s.history.count != 1998 || s.emu.ScrollbackLen() != 0 {
		t.Fatalf("retained %d rendered lines and %d cell rows", s.history.count, s.emu.ScrollbackLen())
	}
	snap, _ := s.snapshotLocked()
	if bytes.Count(snap, []byte("历史")) != 2000 || !bytes.Contains(snap, []byte("\x1b[31m")) {
		t.Fatal("missing styled history in snapshot")
	}
	s.ingest([]byte("\x1b[?1049h\x1b[3Jalt\x1b[?1049l"))
	lines, truncated, _ := s.plainTextLines(4)
	if !truncated || len(lines) != 4 || lines[0] != "历史 line" {
		t.Fatalf("primary history changed on alternate erase: %q", lines)
	}
	s.ingest([]byte("\x1b[3"))
	s.ingest([]byte("J\x1b[Hnew"))
	lines, _, _ = s.plainTextLines(10)
	if len(lines) != 1 || lines[0] != "new" || s.history.count != 0 {
		t.Fatalf("split ED 3 left old scrollback: %q", lines)
	}
}

func TestCompactHistoryWindowAndBackgroundViewer(t *testing.T) {
	v := &viewer{}
	other := &viewer{}
	h := &Host{viewers: map[string]map[string]*viewer{"tab": {"mac": v, "other": other}}}
	data := append([]byte("old\r\n"), bytes.Repeat([]byte("row\r\n"), maxScrollbackLines+2)...)
	s := newTerminalStream(h, "tab", 40, 3, data)
	defer s.stop()
	h.streams = map[string]*terminalStream{"tab": s}
	if s.history.count != maxScrollbackLines || s.history.suffix(maxScrollbackLines)[0] == "old" {
		t.Fatal("history failed to evict the oldest row")
	}
	s.lastActivityAt = time.Now().Add(-streamIdleSuspendRunning - time.Second)
	v.backgroundCadence.Store(true)
	h.sweepIdleStreams()
	if s.suspended {
		t.Fatal("another foreground viewer must keep the stream awake")
	}
	other.backgroundCadence.Store(true)
	h.sweepIdleStreams()
	if s.suspended {
		t.Fatal("background viewers still need the live parser")
	}
	delete(h.viewers, "tab")
	h.sweepIdleStreams()
	if !s.suspended || s.emu != nil || s.history.count != 0 {
		t.Fatal("idle session without viewers retained the emulator or rendered rows")
	}
	if preview := h.capturePanePreview("tab"); !s.suspended || !bytes.Contains([]byte(preview), []byte("row")) {
		t.Fatal("preview woke the suspended stream or lost its content")
	}
	snap, truncated := s.snapshotLocked()
	if !s.suspended || !truncated || bytes.Count(snap, []byte("row")) != maxScrollbackLines+2 {
		t.Fatal("background replay must preserve the snapshot without waking")
	}
	s.wakeLocked()
	if s.history.count != maxScrollbackLines {
		t.Fatalf("wake restored %d history rows", s.history.count)
	}
}

func TestIdleSuspensionDoesNotTruncateDenseHistory(t *testing.T) {
	s := newTerminalStream(&Host{}, "dense", 80, 24, nil)
	defer s.stop()
	s.ingest([]byte("live prompt"))
	row := string(bytes.Repeat([]byte("x"), 200))
	for _, line := range []string{"oldest marker", "", "\x1b[31m历史\x1b[0m"} {
		s.history.push(line)
	}
	for range maxScrollbackBytes / len(row) {
		s.history.push(row)
	}
	s.history.push("newest marker")
	want := s.history.suffix(maxScrollbackLines)
	before, _ := s.snapshotLocked()
	if !s.suspendIfIdle(time.Now().Add(time.Minute), false, false) ||
		!s.suspended || s.emu != nil || s.history.count != 0 || s.suspendedHistory.count == 0 {
		t.Fatal("large history kept an idle emulator alive")
	}
	wire, truncated := s.snapshotLocked()
	if !truncated || !s.suspended || !bytes.Equal(wire, before) || bytes.Contains(wire, []byte("oldest marker")) {
		t.Fatal("private history changed the bounded snapshot")
	}
	s.ingest([]byte(" after wake"))
	if !slices.Equal(s.history.suffix(maxScrollbackLines), want) || s.suspendedHistory.count != 0 {
		t.Fatalf("wake changed %d rows into %d", len(want), s.history.count)
	}
	lines, _, _ := s.plainTextLines(2)
	if !slices.Equal(lines, []string{"newest marker", "live prompt after wake"}) {
		t.Fatalf("unexpected prompt after wake: %q", lines)
	}
}

func TestIncrementalReplayBeyondSmallSnapshot(t *testing.T) {
	s := newTerminalStream(&Host{}, "replay", 80, 24, nil)
	defer s.stop()
	data := bytes.Repeat([]byte{'\r'}, 2<<20)
	s.ingest(data)
	a := s.prepare(&viewer{}, s.token, 0, 1, 80, 24, true)
	if !a.resumed || len(a.snapshot) != 0 || maxStreamJournalBytes != 24<<20 {
		t.Fatal("valid 2 MiB resume fell back to a snapshot or replay budget changed")
	}
	v := &viewer{binaryMode: true, queue: make(chan wsOutboundFrame, len(a.replay)+1)}
	s.ingest([]byte("catch-up"))
	s.finishAttach(s.h, v, a)
	var replay []byte
	for index := range len(a.replay) + 1 {
		if len(v.queue) == 0 {
			t.Fatalf("missing replay frame %d", index)
		}
		frame := <-v.queue
		op, seq, decoded, err := decodeBinaryFrame(frame.data)
		if err != nil || !frame.binary || op != binOpOutput || seq != uint64(index+1) {
			t.Fatalf("unexpected replay frame %d: op=%d seq=%d err=%v", index, op, seq, err)
		}
		replay = append(replay, decoded...)
	}
	data = append(data, "catch-up"...)
	if len(a.replay) == 0 || a.replay[0].rawSize == 0 || s.journalAt != int64(len(data)) {
		t.Fatal("compressed journal must count the full original size")
	}
	if !bytes.Equal(data, replay) {
		t.Fatal("incremental replay bytes changed")
	}
}

func TestColdAndSuspendedPreviewMatchLiveScreen(t *testing.T) {
	h := &Host{}
	live := newTerminalStream(h, "preview", 80, 24, []byte("old text\r\x1b[2Kcurrent text"))
	defer live.stop()
	h.streams = map[string]*terminalStream{"preview": live}
	want := h.capturePanePreview("preview")
	cold := newSuspendedTerminalStream(h, "preview", 80, 24, live.exportCheckpoint(), time.Time{})
	defer cold.stop()
	h.streams["preview"] = cold
	if got := h.capturePanePreview("preview"); got != want || want != "current text" {
		t.Fatalf("cold preview %q, live preview %q", got, want)
	}
	if !cold.suspendIfIdle(time.Now().Add(streamIdleSuspendRunning), false, false) {
		t.Fatal("could not suspend restored terminal")
	}
	if got := h.capturePanePreview("preview"); got != want || !cold.suspended {
		t.Fatalf("cached preview %q, live preview %q", got, want)
	}
}

func TestCompactHistoryMatchesUncompactedEmulator(t *testing.T) {
	s := newTerminalStream(&Host{}, "compact", 37, 7, nil)
	defer s.stop()
	reference := newTerminalStream(&Host{}, "reference", 37, 7, nil)
	defer reference.stop()
	for step, chunk := range [][]byte{
		bytes.Repeat([]byte("\x1b[38;5;123m🇨🇳 e\u0301\x1b[0m\x1b]8;;https://example.org\a链接\x1b]8;;\a\r\n"), 300),
		[]byte("\x1b[2J\x1b[Hredraw\r\nnext"),
		[]byte("\x1b[?1049halternate\x1b[3J\x1b[?1049l"),
		[]byte("\x1b[3"),
		[]byte("Jafter clear\r\n"),
		bytes.Repeat([]byte("wrapped prompt 历史 "), 1700),
	} {
		s.writeEmulatorLocked(chunk)
		if _, err := reference.emu.Write(chunk); err != nil {
			t.Fatal(err)
		}
		lines := reference.emu.Scrollback().Lines()
		if s.history.count != len(lines) {
			t.Fatalf("step %d: %d history rows, want %d", step, s.history.count, len(lines))
		}
		history := s.history.suffix(maxScrollbackLines)
		for row, line := range lines {
			if history[row] != line.Render() {
				t.Fatalf("step %d: ANSI mismatch at row %d", step, row)
			}
		}
		if s.emu.CursorPosition() != reference.emu.CursorPosition() ||
			!slices.Equal(s.captureVisibleScreenLocked(), reference.captureVisibleScreenLocked()) {
			t.Fatalf("step %d: visible grid or cursor changed", step)
		}
	}
}
