package main

import (
	"strings"
	"testing"
)

func TestSessionSummariesIncludeLivePreviewAndLastOutput(t *testing.T) {
	h := &Host{}
	v := &viewer{session: "s-1"}
	h.noteSessionOutput(v, []byte("\x1b[31mfirst\x1b[0m\r\nsecond line\n"))

	summaries := h.sessionSummaries([]Session{{ID: "s-1", Title: "Terminal", State: "running"}})
	if len(summaries) != 1 {
		t.Fatalf("summaries = %d, want 1", len(summaries))
	}
	if summaries[0].Preview != "second line" {
		t.Fatalf("preview = %q", summaries[0].Preview)
	}
	if summaries[0].LastOutputAt == "" {
		t.Fatal("lastOutputAt is empty")
	}
}

func TestSessionPreviewPrefersCommitAndSkipsTerminalChrome(t *testing.T) {
	sample := strings.Join([]string{
		"• 已提交并推送到 origin/develop。",
		"",
		"  • Commit：937d2ab fix(memory): bound transcript history and release terminal state",
		"  • 远端：5db4d08..937d2ab develop -> develop",
		"  • 工作区已干净。",
		"  └ Tip: Use /theme to choose a syntax highlighting theme。",
		"",
		"› Ask Codex to do anything",
		"",
		"  DeepSeek-V4.1-Flash high · ~/projects/tentacle · 审查内存相关问题 · Context 43% used · 996K window",
		"  ← for agents · ? for shortcuts                              ⚠ 2 warnings · f2 to view",
	}, "\n")

	got := formatSessionPreview([]byte(sample))
	want := "Commit：937d2ab fix(memory): bound transcript history and release terminal state"
	if got != want {
		t.Fatalf("preview = %q, want %q", got, want)
	}
}

func TestSessionPreviewSkipsPromptOnlyTail(t *testing.T) {
	for _, prompt := range []string{"sh-3.2$", "bash-5.2#"} {
		if got := formatSessionPreview([]byte("tests passed\r\n" + prompt + " ")); got != "tests passed" {
			t.Fatalf("prompt %s masked output: %q", prompt, got)
		}
	}
	got := formatSessionPreview([]byte("tests passed\n\nalice@Mac tentacle % "))
	if got != "tests passed" {
		t.Fatalf("preview = %q, want %q", got, "tests passed")
	}
	got = formatSessionPreview([]byte("tests passed\n\n~/repo % git status"))
	if got != "tests passed" {
		t.Fatalf("preview with typed command = %q, want %q", got, "tests passed")
	}
}

func TestSessionPreviewDoesNotReviveAnOldCommit(t *testing.T) {
	lines := []string{"Commit：1111111 old commit message"}
	for index := 0; index < previewCommitLookahead+2; index++ {
		lines = append(lines, "step output")
	}
	lines = append(lines, "latest command output")

	if got := formatSessionPreview([]byte(strings.Join(lines, "\n"))); got != "latest command output" {
		t.Fatalf("preview = %q, want latest output", got)
	}
}

func TestSessionPreviewStaysEmptyForChromeOnlyOutput(t *testing.T) {
	sample := strings.Join([]string{
		"────────────────────────",
		"› Ask Codex to do anything",
		"← for agents · ? for shortcuts · f2 to view",
	}, "\n")
	if got := formatSessionPreview([]byte(sample)); got != "" {
		t.Fatalf("preview = %q, want empty", got)
	}
}

func TestSessionPreviewStaysBounded(t *testing.T) {
	preview := formatSessionPreview([]byte(strings.Repeat("x", maxOutputTailBytes)))
	if len([]rune(preview)) > maxPreviewRunes+1 {
		t.Fatalf("preview runes = %d", len([]rune(preview)))
	}
}

func TestSessionPreviewRecordsOneAttachedViewer(t *testing.T) {
	h := &Host{}
	first := &viewer{session: "s-1"}
	second := &viewer{session: "s-1"}
	h.noteSessionOutput(first, []byte("first\n"))
	h.noteSessionOutput(second, []byte("first\n"))
	if got := h.sessionSummaries([]Session{{ID: "s-1"}})[0].Preview; got != "first" {
		t.Fatalf("duplicate viewer preview = %q", got)
	}

	first.ended.Store(true)
	h.noteSessionOutput(second, []byte("second\n"))
	if got := h.sessionSummaries([]Session{{ID: "s-1"}})[0].Preview; got != "second" {
		t.Fatalf("replacement viewer preview = %q, want %q", got, "second")
	}
}

func TestClearSessionOutputStateDropsClosedSession(t *testing.T) {
	h := &Host{}
	v := &viewer{session: "s-1"}
	h.noteSessionOutput(v, []byte("output\n"))
	if h.outputTails["s-1"] == nil || h.previewOwner["s-1"] == nil {
		t.Fatal("expected output state")
	}

	h.clearSessionOutputState("s-1")
	_, hasLastOutput := h.lastOutputAt["s-1"]
	if h.outputTails["s-1"] != nil || hasLastOutput || h.previewOwner["s-1"] != nil {
		t.Fatal("closed session output state was not cleared")
	}
}
