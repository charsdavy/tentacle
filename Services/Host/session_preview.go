package main

import (
	"regexp"
	"strings"
	"unicode"
)

const (
	maxPreviewRunes        = 180
	previewLookbackLines   = 80
	previewCommitLookahead = 8
)

var (
	previewContextPattern       = regexp.MustCompile(`\bcontext\s+\d+%\s+used\b`)
	previewWindowPattern        = regexp.MustCompile(`\b\d+(?:\.\d+)?\s*[kmgt]?\s+window\b`)
	previewWorkedForPattern     = regexp.MustCompile(`^worked for \d`)
	previewPromptPattern        = regexp.MustCompile(`(?:^|\s)[%$#❯›>]\s*$`)
	previewPromptCommandPattern = regexp.MustCompile(`(?:^|\s)[%$#]\s+\S`)
	previewVersionedShellPrompt = regexp.MustCompile(`^(?:ba|z|k|da)?sh-\d+(?:\.\d+)+[$#]$`)
	previewShellPromptPattern   = regexp.MustCompile(`^[\w.-]+@[\w.-]+(?::[^\s]*)?\s*[%$#]\s*$`)
	previewWindowsPromptPattern = regexp.MustCompile(`^(?:PS\s+)?[A-Za-z]:\\.*>\s*$`)
	previewTimestampPattern     = regexp.MustCompile(`^\d{1,2}:\d{2}(?::\d{2})?$`)
	previewHashOnlyPattern      = regexp.MustCompile(`(?i)^(?:commit\s*)?[0-9a-f]{7,64}[。.]?$`)
	previewDiffHeaderPattern    = regexp.MustCompile(`^(?:diff --git|index [0-9a-f]{7,}\.\.[0-9a-f]{7,}|@@\s|[-+]{3}\s|Binary files .* differ|\\ No newline at end of file)`)
	previewRemoteSyncPattern    = regexp.MustCompile(`^(?:远端|remote)\s*[：:]\s*[0-9a-f]{7,64}\.\.[0-9a-f]{7,64}`)
	previewNoCommitPattern      = regexp.MustCompile(`(?i)(?:nothing to commit|no commits?|not committed|未创建.*commit|没有提交|暂无提交|无提交)`)
	previewCommitPattern        = regexp.MustCompile(`(?i)\bcommit(?:ted|s|ting)?\b|提交`)
)

var previewChromeMarkers = []string{
	"for shortcuts",
	"for agents",
	"f2 to view",
	"ask codex to do anything",
	"esc to interrupt",
	"to choose a syntax highlighting theme",
}

// capturePanePreview reads the rendered in-memory emulator text instead of
// raw escape sequences so alternate-screen redraws remain readable.
func (h *Host) capturePanePreview(id string) string {
	stream := h.terminalStream(id)
	if stream == nil {
		return ""
	}
	stream.mu.Lock()
	defer stream.mu.Unlock()
	if stream.suspendedPreview != nil {
		return *stream.suspendedPreview
	}
	// Cold checkpoints have no cached preview. Preserve their original
	// rendering path, including cursor moves and alternate-screen redraws.
	if stream.ended.Load() && stream.emu == nil && len(stream.suspendedSnapshot) == 0 {
		return ""
	}
	stream.wakeLocked()
	lines, _, _ := stream.plainTextLinesLocked(previewLookbackLines)
	if len(lines) == 0 {
		return ""
	}
	return strings.ToValidUTF8(strings.Join(lines, "\n"), "")
}

func formatSessionPreview(raw []byte) string {
	if len(raw) == 0 {
		return ""
	}
	text := strings.ToValidUTF8(string(raw), "\uFFFD")
	text = ansiEscapePattern.ReplaceAllString(text, "")
	return formatSessionPreviewText(text)
}

func formatSessionPreviewText(text string) string {
	text = strings.ReplaceAll(text, "\r\n", "\n")
	text = strings.ReplaceAll(text, "\r", "\n")
	lines := strings.Split(text, "\n")

	valid := make([]string, 0, previewCommitLookahead)
	for index := len(lines) - 1; index >= 0 && len(valid) < previewCommitLookahead; index-- {
		raw := strings.TrimSpace(lines[index])
		if raw == "" || isPreviewChromePrefix(raw) {
			continue
		}
		line := cleanPreviewLine(raw)
		if line == "" || isPreviewNoiseLine(line) {
			continue
		}
		valid = append(valid, line)
	}
	if len(valid) == 0 {
		return ""
	}

	// Commit reports are the most useful recent activity when the agent just
	// finished a task. Only look at the newest few valid lines so an old commit
	// from earlier in a long session does not replace the latest activity.
	for _, line := range valid {
		if isPreviewCommitLine(line) {
			return clipPreview(line)
		}
	}
	return clipPreview(valid[0])
}

func isPreviewChromePrefix(line string) bool {
	for _, prefix := range []string{"←", "➜", "❯", "›", ">"} {
		if strings.HasPrefix(line, prefix) {
			return true
		}
	}
	for _, prefix := range []string{"$", "%", "#"} {
		if line == prefix || strings.HasPrefix(line, prefix+" ") {
			return true
		}
	}
	return previewPromptCommandPattern.MatchString(line)
}

func cleanPreviewLine(raw string) string {
	line := strings.TrimSpace(raw)
	line = strings.TrimLeftFunc(line, func(r rune) bool {
		if unicode.IsSpace(r) {
			return true
		}
		return strings.ContainsRune("•·▸▪◦●○|│┃├└┌┐┘╭╮╰╯─═━>›❯»➜←", r)
	})
	return strings.Join(strings.Fields(line), " ")
}

func isPreviewNoiseLine(line string) bool {
	lower := strings.ToLower(line)
	for _, marker := range previewChromeMarkers {
		if strings.Contains(lower, marker) {
			return true
		}
	}
	if previewContextPattern.MatchString(lower) ||
		previewWindowPattern.MatchString(lower) ||
		previewWorkedForPattern.MatchString(lower) ||
		previewTimestampPattern.MatchString(line) ||
		previewHashOnlyPattern.MatchString(line) ||
		previewDiffHeaderPattern.MatchString(line) ||
		previewRemoteSyncPattern.MatchString(line) {
		return true
	}
	if previewPromptPattern.MatchString(line) ||
		previewShellPromptPattern.MatchString(line) ||
		previewVersionedShellPrompt.MatchString(line) ||
		previewWindowsPromptPattern.MatchString(line) {
		return true
	}
	return !hasMeaningfulPreviewText(line)
}

func hasMeaningfulPreviewText(line string) bool {
	letters := 0
	for _, r := range line {
		if unicode.IsLetter(r) {
			letters++
		}
	}
	return letters >= 2
}

func isPreviewCommitLine(line string) bool {
	if previewNoCommitPattern.MatchString(line) {
		return false
	}
	return previewCommitPattern.MatchString(line)
}

func clipPreview(text string) string {
	runes := []rune(text)
	if len(runes) > maxPreviewRunes {
		text = strings.TrimSpace(string(runes[:maxPreviewRunes])) + "…"
	}
	return text
}
