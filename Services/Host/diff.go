package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

const (
	maxSessionDiffTotalBytes = 2 << 20
	maxSessionDiffFileBytes  = 512 << 10
	maxGitDiffTimeout        = 8 * time.Second
	maxUntrackedDiffFiles    = 8
	maxUntrackedFileBytes    = 64 << 10
	maxClaudeJSONLScanBytes  = 8 << 20
	maxClaudeJSONLLineBytes  = 4 << 20
	maxBaselineHashFileBytes = 2 << 20
	maxBaselineFiles         = 200
	maxClosedTouchedEntries  = 8192
)

type diffSummary struct {
	Files     int `json:"files"`
	Additions int `json:"additions"`
	Deletions int `json:"deletions"`
}

type sessionDiffFile struct {
	Path        string `json:"path"`
	Status      string `json:"status"`
	Additions   int    `json:"additions"`
	Deletions   int    `json:"deletions"`
	Source      string `json:"source"`
	UnifiedDiff string `json:"unifiedDiff"`
}

type sessionDiffResponse struct {
	Source             string            `json:"source"`
	Summary            diffSummary       `json:"summary"`
	Files              []sessionDiffFile `json:"files"`
	Truncated          bool              `json:"truncated"`
	HasPendingApproval bool              `json:"hasPendingApproval,omitempty"`
}

type sessionSnapshotInfo struct {
	id        string
	cwd       string
	agent     string
	lastAgent string
	createdAt time.Time
}

func (h *Host) sessionDiff(w http.ResponseWriter, r *http.Request, id string) {
	info, siblings, ok := h.snapshotSessionWithSiblings(id)
	if !ok {
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
		return
	}

	resp := h.collectSessionDiff(r.Context(), info, siblings)
	writeJSON(w, 200, resp)
}

func (h *Host) snapshotSessionWithSiblings(id string) (sessionSnapshotInfo, []sessionSnapshotInfo, bool) {
	h.mu.Lock()
	defer h.mu.Unlock()
	session := h.db.Sessions[id]
	if session == nil {
		return sessionSnapshotInfo{}, nil, false
	}
	target := sessionSnapshotInfo{
		id:        id,
		cwd:       session.Cwd,
		agent:     session.Agent,
		lastAgent: session.LastAgent,
		createdAt: parseSessionTimestamp(session.CreatedAt),
	}
	var siblings []sessionSnapshotInfo
	for otherID, other := range h.db.Sessions {
		if otherID == id || other == nil || other.State == "lost" || other.State == "dormant" {
			continue
		}
		siblings = append(siblings, sessionSnapshotInfo{
			id:        otherID,
			cwd:       other.Cwd,
			agent:     other.Agent,
			lastAgent: other.LastAgent,
			createdAt: parseSessionTimestamp(other.CreatedAt),
		})
	}
	return target, siblings, true
}

func parseSessionTimestamp(raw string) time.Time {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return time.Time{}
	}
	if ts, err := time.Parse(time.RFC3339Nano, raw); err == nil {
		return ts
	}
	if ts, err := time.Parse(time.RFC3339, raw); err == nil {
		return ts
	}
	return time.Time{}
}

func canonicalDirPath(p string) string {
	p = strings.TrimSpace(p)
	if p == "" {
		return ""
	}
	cleaned := filepath.Clean(p)
	if resolved, err := filepath.EvalSymlinks(cleaned); err == nil && resolved != "" {
		return filepath.Clean(resolved)
	}
	return cleaned
}

func canonicalFilePath(p string) string {
	p = strings.TrimSpace(p)
	if p == "" {
		return ""
	}
	cleaned := filepath.Clean(p)
	if resolved, err := filepath.EvalSymlinks(cleaned); err == nil && resolved != "" {
		return filepath.Clean(resolved)
	}
	return cleaned
}

// MARK: - Per-session Git Baseline & Ownership State

func (h *Host) ensureSessionGitBaseline(sessionID, cwd string) {
	if sessionID == "" || cwd == "" {
		return
	}
	// Create and revive pass resolved directories. Most local shells start
	// outside a repository, where even one git process delays the prompt.
	if os.Getenv("GIT_DIR") == "" && os.Getenv("GIT_WORK_TREE") == "" {
		if _, absent := findGitDir(cwd); absent {
			return
		}
	}
	repoRoot := resolveGitRepoRoot(context.Background(), cwd)
	if repoRoot == "" {
		return
	}
	canonRoot := canonicalDirPath(repoRoot)

	h.diffMu.Lock()
	if h.sessionGitBaselines != nil {
		if byRepo := h.sessionGitBaselines[sessionID]; byRepo != nil {
			if _, exists := byRepo[canonRoot]; exists {
				h.diffMu.Unlock()
				return
			}
		}
	}
	h.diffMu.Unlock()

	snapshot := snapshotRepoDirtyHashes(repoRoot)

	h.diffMu.Lock()
	if h.sessionGitBaselines == nil {
		h.sessionGitBaselines = map[string]map[string]map[string]string{}
	}
	if h.sessionGitBaselines[sessionID] == nil {
		h.sessionGitBaselines[sessionID] = map[string]map[string]string{}
	}
	if _, exists := h.sessionGitBaselines[sessionID][canonRoot]; !exists {
		h.sessionGitBaselines[sessionID][canonRoot] = snapshot
	}
	h.diffMu.Unlock()
}

func (h *Host) sessionBaselineForRepo(sessionID, repoRoot string) map[string]string {
	if sessionID == "" || repoRoot == "" {
		return nil
	}
	canonRoot := canonicalDirPath(repoRoot)
	h.diffMu.Lock()
	defer h.diffMu.Unlock()
	if h.sessionGitBaselines == nil {
		return nil
	}
	byRepo := h.sessionGitBaselines[sessionID]
	if byRepo == nil {
		return nil
	}
	src := byRepo[canonRoot]
	if src == nil {
		return nil
	}
	copyMap := make(map[string]string, len(src))
	for k, v := range src {
		copyMap[k] = v
	}
	return copyMap
}

func (h *Host) recordSessionTouchedFiles(sessionID, repoRoot string, keys map[string]bool) {
	if sessionID == "" || repoRoot == "" || len(keys) == 0 {
		return
	}
	canonRoot := canonicalDirPath(repoRoot)
	h.diffMu.Lock()
	defer h.diffMu.Unlock()
	if h.sessionTouchedFiles == nil {
		h.sessionTouchedFiles = map[string]map[string]map[string]bool{}
	}
	if h.sessionTouchedFiles[sessionID] == nil {
		h.sessionTouchedFiles[sessionID] = map[string]map[string]bool{}
	}
	if h.sessionTouchedFiles[sessionID][canonRoot] == nil {
		h.sessionTouchedFiles[sessionID][canonRoot] = map[string]bool{}
	}
	for k := range keys {
		if k != "" {
			h.sessionTouchedFiles[sessionID][canonRoot][k] = true
		}
	}
}

func (h *Host) sessionKnownTouchedFiles(sessionID, repoRoot string) map[string]bool {
	if sessionID == "" || repoRoot == "" {
		return nil
	}
	canonRoot := canonicalDirPath(repoRoot)
	h.diffMu.Lock()
	defer h.diffMu.Unlock()
	if h.sessionTouchedFiles == nil || h.sessionTouchedFiles[sessionID] == nil {
		return nil
	}
	src := h.sessionTouchedFiles[sessionID][canonRoot]
	if len(src) == 0 {
		return nil
	}
	out := make(map[string]bool, len(src))
	for k := range src {
		out[k] = true
	}
	return out
}

func (h *Host) closedTouchedHashesForRepo(repoRoot string) map[string]string {
	if repoRoot == "" {
		return nil
	}
	canonRoot := canonicalDirPath(repoRoot)
	h.diffMu.Lock()
	defer h.diffMu.Unlock()
	if h.closedTouchedHashes == nil {
		return nil
	}
	src := h.closedTouchedHashes[canonRoot]
	if len(src) == 0 {
		return nil
	}
	out := make(map[string]string, len(src))
	for k, v := range src {
		out[k] = v
	}
	return out
}

// recordClosedSessionAttribution captures the closing session's transcript ownership
// and touched-file fingerprints BEFORE the tmux pane is killed, so sibling sessions
// sharing the same repo never absorb the closed session's dirty files or transcript.
func (h *Host) recordClosedSessionAttribution(closing sessionSnapshotInfo) {
	if closing.id == "" || closing.cwd == "" {
		return
	}
	homeDir := h.homeDirOverride
	if homeDir == "" {
		homeDir, _ = os.UserHomeDir()
	}
	repoRoot := resolveGitRepoRoot(context.Background(), closing.cwd)
	baseDir := repoRoot
	if baseDir == "" {
		baseDir = closing.cwd
	}
	paneOutput := h.capturePaneTextForCorrelation(closing.id)

	// Lock transcript ownership if this session used Claude or Codex.
	touched := map[string]bool{}
	if existing := h.sessionKnownTouchedFiles(closing.id, repoRoot); len(existing) > 0 {
		for k := range existing {
			touched[k] = true
		}
	}
	agentLower := strings.ToLower(closing.agent)
	if agentLower == "claude" || agentLower == "codex" {
		if path := h.resolveSessionTranscript(closing, nil, homeDir, paneOutput, repoRoot); path != "" {
			var keys map[string]bool
			if agentLower == "claude" {
				_, _, keys = extractClaudeSessionDiffs(path, closing.cwd, baseDir, closing.createdAt)
			} else {
				_, _, keys = extractCodexSessionDiffs(path, closing.cwd, baseDir, closing.createdAt)
			}
			for k := range keys {
				touched[k] = true
			}
		}
	}
	if repoRoot == "" {
		return
	}
	for k := range extractPaneEditedPathKeys(paneOutput, closing.cwd, repoRoot) {
		touched[k] = true
	}
	// Also capture any dirty files that changed since THIS session's baseline
	// when no other session is active or when referenced by this session.
	baseline := h.sessionBaselineForRepo(closing.id, repoRoot)
	if len(touched) == 0 && baseline != nil {
		current := snapshotRepoDirtyHashes(repoRoot)
		for rel, fp := range current {
			if baseFP, had := baseline[rel]; !had || baseFP != fp {
				if paneReferencesPathStrict(paneOutput, rel) {
					touched[rel] = true
				}
			}
		}
	}
	if len(touched) == 0 {
		return
	}
	canonRoot := canonicalDirPath(repoRoot)
	h.diffMu.Lock()
	if h.closedTouchedHashes == nil {
		h.closedTouchedHashes = map[string]map[string]string{}
	}
	totalEntries := 0
	for _, files := range h.closedTouchedHashes {
		totalEntries += len(files)
	}
	if totalEntries+len(touched) > maxClosedTouchedEntries {
		h.closedTouchedHashes = map[string]map[string]string{}
	}
	if h.closedTouchedHashes[canonRoot] == nil {
		h.closedTouchedHashes[canonRoot] = map[string]string{}
	}
	for rel := range touched {
		h.closedTouchedHashes[canonRoot][rel] = workingTreeFileFingerprint(repoRoot, rel)
	}
	h.diffMu.Unlock()
}

func (h *Host) cleanupClosedSessionDiffState(id string) {
	h.diffMu.Lock()
	defer h.diffMu.Unlock()
	delete(h.sessionGitBaselines, id)
	delete(h.sessionTouchedFiles, id)
	transcriptPath := h.sessionTranscripts[id]
	delete(h.sessionTranscripts, id)
	h.evictTranscriptCacheForPath(transcriptPath)
	// Intentionally retain h.transcriptOwners so another session can NEVER steal
	// a closed session's historical transcript file. Cap growth gently.
	if len(h.transcriptOwners) > 512 {
		h.transcriptOwners = map[string]string{}
	}
}

func (h *Host) boundTranscriptForSession(sessionID string) string {
	h.diffMu.Lock()
	defer h.diffMu.Unlock()
	if h.sessionTranscripts == nil {
		return ""
	}
	return h.sessionTranscripts[sessionID]
}

func transcriptAgentFromPath(path string) string {
	slashPath := filepath.ToSlash(path)
	switch {
	case strings.Contains(slashPath, "/.claude/projects/"):
		return "claude"
	case strings.Contains(slashPath, "/.codex/sessions/"):
		return "codex"
	case strings.Contains(slashPath, "/.gemini/antigravity-cli/brain/"),
		strings.Contains(slashPath, "/antigravity-cli/brain/"):
		return "agy"
	default:
		return ""
	}
}

func (h *Host) transcriptOwner(canonicalPath string) string {
	h.diffMu.Lock()
	defer h.diffMu.Unlock()
	if h.transcriptOwners == nil {
		return ""
	}
	return h.transcriptOwners[canonicalPath]
}

// bindSessionTranscript enforces strict 1-to-1 exclusive ownership of a transcript
// file by a Tentacle session. Returns false if another session already owns it.
func (h *Host) bindSessionTranscript(sessionID, path string) bool {
	canon := canonicalFilePath(path)
	if sessionID == "" || canon == "" {
		return false
	}
	h.diffMu.Lock()
	defer h.diffMu.Unlock()
	if h.sessionTranscripts == nil {
		h.sessionTranscripts = map[string]string{}
	}
	if h.transcriptOwners == nil {
		h.transcriptOwners = map[string]string{}
	}
	if owner := h.transcriptOwners[canon]; owner != "" && owner != sessionID {
		return false
	}
	if previous := h.sessionTranscripts[sessionID]; previous != "" && previous != canon {
		if h.transcriptOwners[previous] == sessionID {
			delete(h.transcriptOwners, previous)
		}
	}
	h.sessionTranscripts[sessionID] = canon
	h.transcriptOwners[canon] = sessionID
	return true
}

func snapshotRepoDirtyHashes(repoRoot string) map[string]string {
	out := map[string]string{}
	ctx, cancel := context.WithTimeout(context.Background(), 1500*time.Millisecond)
	defer cancel()
	raw, err := exec.CommandContext(ctx, "git", "--no-optional-locks", "-C", repoRoot, "-c", "core.quotepath=false", "status", "--porcelain", "-z", "-uall").Output()
	if err != nil || len(raw) == 0 {
		return out
	}
	entries := bytes.Split(raw, []byte{0})
	count := 0
	for i := 0; i < len(entries) && count < maxBaselineFiles; i++ {
		entry := entries[i]
		if len(entry) < 4 {
			continue
		}
		xy := string(entry[:2])
		rel := filepath.ToSlash(strings.TrimSpace(string(entry[3:])))
		if rel == "" {
			continue
		}
		// Renamed/copied entries in porcelain -z emit an extra NUL-terminated source path.
		if xy[0] == 'R' || xy[0] == 'C' {
			i++
		}
		out[rel] = workingTreeFileFingerprint(repoRoot, rel)
		count++
	}
	return out
}

func workingTreeFileFingerprint(repoRoot, relPath string) string {
	full := filepath.Join(repoRoot, filepath.FromSlash(relPath))
	info, err := os.Lstat(full)
	if err != nil {
		return "deleted"
	}
	if info.IsDir() {
		return "dir"
	}
	if !info.Mode().IsRegular() {
		return fmt.Sprintf("mode:%o:%d", info.Mode(), info.ModTime().UnixNano())
	}
	if info.Size() > maxBaselineHashFileBytes {
		return fmt.Sprintf("stat:%d:%d", info.Size(), info.ModTime().UnixNano())
	}
	data, err := os.ReadFile(full)
	if err != nil {
		return fmt.Sprintf("stat:%d:%d", info.Size(), info.ModTime().UnixNano())
	}
	sum := sha256.Sum256(data)
	return "sha256:" + hex.EncodeToString(sum[:])
}

// MARK: - Session-Scoped Diff Collection

func (h *Host) collectSessionDiff(ctx context.Context, target sessionSnapshotInfo, siblings []sessionSnapshotInfo) sessionDiffResponse {
	var files []sessionDiffFile
	seenPaths := map[string]bool{}
	truncated := false
	source := "none"
	hasPendingApproval := false

	homeDir := h.homeDirOverride
	if homeDir == "" {
		homeDir, _ = os.UserHomeDir()
	}

	repoRoot := ""
	if target.cwd != "" {
		repoRoot = resolveGitRepoRoot(ctx, target.cwd)
	}
	baseDir := repoRoot
	if baseDir == "" {
		baseDir = target.cwd
	}

	// Determine whether any other live sessions share the same git repo.
	var repoSiblings []sessionSnapshotInfo
	if repoRoot != "" {
		canonRoot := canonicalDirPath(repoRoot)
		for _, sib := range siblings {
			if sib.cwd == "" {
				continue
			}
			sibRoot := resolveGitRepoRoot(ctx, sib.cwd)
			if sibRoot != "" && canonicalDirPath(sibRoot) == canonRoot {
				repoSiblings = append(repoSiblings, sib)
			}
		}
	}

	paneOutput := h.capturePaneTextForCorrelation(target.id)
	agentLower := strings.ToLower(target.agent)

	// 1. Resolve THIS session's own exclusive agent transcript (Claude or Codex).
	transcriptPath := ""
	if target.cwd != "" && (agentLower == "claude" || agentLower == "codex") {
		transcriptPath = h.resolveSessionTranscript(target, siblings, homeDir, paneOutput, repoRoot)
	}

	var agentPending []sessionDiffFile
	var agentApplied []sessionDiffFile
	agentTouchedKeys := map[string]bool{}
	if transcriptPath != "" {
		if agentLower == "claude" {
			agentPending, agentApplied, agentTouchedKeys = extractClaudeSessionDiffs(transcriptPath, target.cwd, baseDir, target.createdAt)
		} else if agentLower == "codex" {
			agentPending, agentApplied, agentTouchedKeys = extractCodexSessionDiffs(transcriptPath, target.cwd, baseDir, target.createdAt)
		}
		if len(agentPending) > 0 {
			hasPendingApproval = true
		}
	}

	// 2. Collect git working-tree & staged diffs, strictly attributed to THIS session.
	if repoRoot != "" {
		gitFiles, gitTruncated := collectGitDiffs(ctx, repoRoot)
		if gitTruncated {
			truncated = true
		}

		// Always show THIS session's pending (unapproved) agent edits first.
		for _, f := range agentPending {
			key := canonicalDiffPathKey(f.Path, target.cwd, baseDir)
			if seenPaths[key] {
				continue
			}
			seenPaths[key] = true
			files = append(files, f)
		}
		if len(files) > 0 {
			source = agentLower
		}

		filteredGitFiles := h.attributeGitDiffsToSession(
			gitFiles,
			target,
			repoSiblings,
			homeDir,
			repoRoot,
			paneOutput,
			transcriptPath,
			agentTouchedKeys,
		)

		attributedKeys := map[string]bool{}
		for k := range agentTouchedKeys {
			attributedKeys[k] = true
		}
		for _, f := range filteredGitFiles {
			key := canonicalDiffPathKey(f.Path, repoRoot, baseDir)
			if seenPaths[key] {
				continue
			}
			seenPaths[key] = true
			attributedKeys[key] = true
			files = append(files, f)
		}
		h.recordSessionTouchedFiles(target.id, repoRoot, attributedKeys)
		if len(filteredGitFiles) > 0 && source == "none" {
			source = "git"
		}
	} else if transcriptPath != "" {
		// Non-git directory: surface pending + applied edits from THIS session's transcript.
		for _, f := range agentPending {
			key := canonicalDiffPathKey(f.Path, target.cwd, baseDir)
			if seenPaths[key] {
				continue
			}
			seenPaths[key] = true
			files = append(files, f)
		}
		for _, f := range agentApplied {
			key := canonicalDiffPathKey(f.Path, target.cwd, baseDir)
			if seenPaths[key] {
				continue
			}
			seenPaths[key] = true
			files = append(files, f)
		}
		if len(files) > 0 {
			source = agentLower
		}
	}

	// 3. Fallback: scan THIS session's unwrapped terminal output for unified diff blocks.
	if len(files) == 0 && paneOutput != "" {
		termFiles := extractTerminalDiffs(paneOutput)
		if len(termFiles) > 0 {
			files = termFiles
			source = "terminal"
		}
	}

	// Enforce total byte budget across all files.
	totalBytes := 0
	bounded := make([]sessionDiffFile, 0, len(files))
	summary := diffSummary{}
	for _, f := range files {
		if len(f.UnifiedDiff) > maxSessionDiffFileBytes {
			f.UnifiedDiff = truncateUTF8Lines(f.UnifiedDiff, maxSessionDiffFileBytes)
			truncated = true
		}
		if totalBytes+len(f.UnifiedDiff) > maxSessionDiffTotalBytes && len(bounded) > 0 {
			truncated = true
			break
		}
		totalBytes += len(f.UnifiedDiff)
		summary.Files++
		summary.Additions += f.Additions
		summary.Deletions += f.Deletions
		bounded = append(bounded, f)
	}

	return sessionDiffResponse{
		Source:             source,
		Summary:            summary,
		Files:              bounded,
		Truncated:          truncated,
		HasPendingApproval: hasPendingApproval,
	}
}

// attributeGitDiffsToSession enforces strict session ownership on shared git
// working-tree diffs so Session B NEVER sees diffs created by Session C (whether
// C is the same agent, another agent, still running, or already closed).
func (h *Host) attributeGitDiffsToSession(
	gitFiles []sessionDiffFile,
	target sessionSnapshotInfo,
	repoSiblings []sessionSnapshotInfo,
	homeDir string,
	repoRoot string,
	paneOutput string,
	transcriptPath string,
	agentTouchedKeys map[string]bool,
) []sessionDiffFile {
	if len(gitFiles) == 0 {
		return nil
	}

	agentLower := strings.ToLower(target.agent)
	baseline := h.sessionBaselineForRepo(target.id, repoRoot)
	closedHashes := h.closedTouchedHashesForRepo(repoRoot)
	selfKnownTouched := h.sessionKnownTouchedFiles(target.id, repoRoot)
	selfPaneEdited := extractPaneEditedPathKeys(paneOutput, target.cwd, repoRoot)

	// Build sibling ownership and pane evidence maps.
	siblingOwnedKeys := map[string]bool{}
	siblingPaneOutputs := make([]string, 0, len(repoSiblings))
	allSessions := append([]sessionSnapshotInfo{target}, repoSiblings...)
	for _, sib := range repoSiblings {
		sibPane := h.capturePaneTextForCorrelation(sib.id)
		siblingPaneOutputs = append(siblingPaneOutputs, sibPane)

		for k := range h.sessionKnownTouchedFiles(sib.id, repoRoot) {
			siblingOwnedKeys[k] = true
		}
		for k := range extractPaneEditedPathKeys(sibPane, sib.cwd, repoRoot) {
			siblingOwnedKeys[k] = true
		}
		sibAgent := strings.ToLower(sib.agent)
		if (sibAgent == "claude" || sibAgent == "codex") && sib.cwd != "" {
			if sibTranscript := h.resolveSessionTranscript(sib, allSessions, homeDir, sibPane, repoRoot); sibTranscript != "" {
				var sibTouched map[string]bool
				if sibAgent == "claude" {
					_, _, sibTouched = extractClaudeSessionDiffs(sibTranscript, sib.cwd, repoRoot, sib.createdAt)
				} else {
					_, _, sibTouched = extractCodexSessionDiffs(sibTranscript, sib.cwd, repoRoot, sib.createdAt)
				}
				for k := range sibTouched {
					siblingOwnedKeys[k] = true
				}
			}
		}
	}

	isUnchangedFromBaseline := func(key string) bool {
		if baseline == nil {
			return false
		}
		baseFP, existed := baseline[key]
		if !existed {
			return false
		}
		return workingTreeFileFingerprint(repoRoot, key) == baseFP
	}

	isUnchangedFromClosedSession := func(key string) bool {
		if closedHashes == nil {
			return false
		}
		closedFP, existed := closedHashes[key]
		if !existed {
			return false
		}
		return workingTreeFileFingerprint(repoRoot, key) == closedFP
	}

	// 1. Transcript-backed agents (Claude / Codex): ALWAYS require strict session
	// ownership (bound transcript touched keys or explicit edit evidence in THIS
	// pane for a file changed after this session's baseline). Never dump arbitrary
	// pre-existing or sibling repo diffs.
	if agentLower == "claude" || agentLower == "codex" {
		var scoped []sessionDiffFile
		for _, f := range gitFiles {
			key := canonicalDiffPathKey(f.Path, repoRoot, repoRoot)
			if agentTouchedKeys[key] || selfKnownTouched[key] {
				scoped = append(scoped, f)
				continue
			}
			// If this session explicitly edited the file (e.g. via Bash) and it
			// changed since baseline & isn't owned by a sibling/closed session, keep it.
			if selfPaneEdited[key] && !isUnchangedFromBaseline(key) && !isUnchangedFromClosedSession(key) && !siblingOwnedKeys[key] {
				scoped = append(scoped, f)
			}
		}
		return scoped
	}

	// 2. Other agents (agy, gemini, aider, opencode, etc.) and plain shells:
	hasSiblings := len(repoSiblings) > 0
	var scoped []sessionDiffFile
	for _, f := range gitFiles {
		key := canonicalDiffPathKey(f.Path, repoRoot, repoRoot)

		// Any file whose content is identical to this session's baseline existed
		// BEFORE this session started (belongs to an earlier session, not this one).
		if isUnchangedFromBaseline(key) && !selfKnownTouched[key] && !selfPaneEdited[key] {
			continue
		}
		// Any file left dirty by a closed sibling session (and unchanged since)
		// must not bleed into this session unless this session explicitly touched it.
		if isUnchangedFromClosedSession(key) && !selfKnownTouched[key] && !selfPaneEdited[key] {
			continue
		}
		// Any file explicitly owned by an active sibling session cannot bleed here
		// unless this session also has explicit edit evidence for it.
		if siblingOwnedKeys[key] && !selfKnownTouched[key] && !selfPaneEdited[key] {
			continue
		}

		if hasSiblings {
			// Multiple active sessions in the same repo: fail-closed unless THIS
			// session has positive evidence it touched/worked on this file.
			if selfKnownTouched[key] || selfPaneEdited[key] {
				scoped = append(scoped, f)
				continue
			}
			if paneReferencesPathStrict(paneOutput, f.Path) {
				referencedBySibling := false
				for _, sibPane := range siblingPaneOutputs {
					if paneReferencesPathStrict(sibPane, f.Path) {
						referencedBySibling = true
						break
					}
				}
				if !referencedBySibling {
					scoped = append(scoped, f)
				}
			}
			continue
		}

		// Sole active session in the repo and file changed AFTER this session started.
		scoped = append(scoped, f)
	}
	return scoped
}

var (
	paneEditVerbPattern = regexp.MustCompile(`(?i)\b(?:edited|updated|wrote|written|created|modified|deleted|removed|patched|patching|applying patch to|update file:|add file:|delete file:|move to:|diff --git|---\s+a/|\+\+\+\s+b/)\s+([^\s"'` + "`" + `:,;()\[\]{}]+)`)
)

// extractPaneEditedPathKeys extracts canonical repo-relative path keys for files
// showing explicit edit/patch evidence in THIS session's terminal output.
func extractPaneEditedPathKeys(paneOutput, cwd, repoRoot string) map[string]bool {
	keys := map[string]bool{}
	if paneOutput == "" || repoRoot == "" {
		return keys
	}
	// 1. Any unified diff blocks printed inside THIS pane.
	for _, f := range extractTerminalDiffs(paneOutput) {
		if f.Path != "" && f.Path != "diff" {
			if key := canonicalDiffPathKey(f.Path, repoRoot, repoRoot); key != "" {
				keys[key] = true
			}
		}
	}
	// 2. Explicit Codex apply_patch headers (`*** Update File: ...`, etc.) and agent edit summaries.
	for _, line := range strings.Split(strings.ReplaceAll(paneOutput, "\r\n", "\n"), "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			continue
		}
		for _, prefix := range []string{"*** Update File:", "*** Add File:", "*** Delete File:", "*** Move to:"} {
			if strings.HasPrefix(trimmed, prefix) {
				p := strings.TrimSpace(strings.TrimPrefix(trimmed, prefix))
				if key := canonicalDiffPathKey(p, cwd, repoRoot); key != "" {
					keys[key] = true
				}
			}
		}
		for _, m := range paneEditVerbPattern.FindAllStringSubmatch(trimmed, -1) {
			if len(m) < 2 {
				continue
			}
			raw := strings.TrimPrefix(strings.TrimPrefix(m[1], "a/"), "b/")
			if raw == "" || raw == "/dev/null" {
				continue
			}
			if key := canonicalDiffPathKey(raw, cwd, repoRoot); key != "" {
				keys[key] = true
			}
			if cwd != repoRoot {
				if key := canonicalDiffPathKey(raw, repoRoot, repoRoot); key != "" {
					keys[key] = true
				}
			}
		}
	}
	return keys
}

func paneReferencesPathStrict(paneOutput, relPath string) bool {
	if paneOutput == "" || relPath == "" {
		return false
	}
	if strings.Contains(paneOutput, relPath) {
		return true
	}
	// Only match basename when it's a specific filename (with extension or >= 8 chars)
	// bounded by non-identifier characters, avoiding false positives on short words.
	base := filepath.Base(relPath)
	if len(base) < 6 || (!strings.Contains(base, ".") && len(base) < 10) {
		return false
	}
	idx := 0
	for {
		pos := strings.Index(paneOutput[idx:], base)
		if pos < 0 {
			return false
		}
		start := idx + pos
		end := start + len(base)
		leftOK := start == 0 || !isPathIdentByte(paneOutput[start-1])
		rightOK := end == len(paneOutput) || !isPathIdentByte(paneOutput[end])
		if leftOK && rightOK {
			return true
		}
		idx = start + 1
	}
}

func isPathIdentByte(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '-'
}

func (h *Host) capturePaneTextForCorrelation(id string) string {
	stream := h.terminalStream(id)
	if stream == nil {
		return ""
	}
	lines, _, _ := stream.plainTextLines(2000)
	if len(lines) == 0 {
		return ""
	}
	return strings.ToValidUTF8(strings.Join(lines, "\n"), "")
}

func canonicalDiffPathKey(path, cwd, baseDir string) string {
	trimmed := strings.TrimSpace(path)
	if trimmed == "" {
		return ""
	}
	abs := trimmed
	if !filepath.IsAbs(abs) {
		anchor := cwd
		if anchor == "" {
			anchor = baseDir
		}
		if anchor != "" {
			abs = filepath.Join(anchor, abs)
		}
	}
	abs = filepath.Clean(abs)
	if resolved, err := filepath.EvalSymlinks(abs); err == nil && resolved != "" {
		abs = filepath.Clean(resolved)
	}
	if baseDir != "" {
		canonBase := canonicalDirPath(baseDir)
		if rel, err := filepath.Rel(canonBase, abs); err == nil && !strings.HasPrefix(rel, "..") && !filepath.IsAbs(rel) {
			return filepath.ToSlash(rel)
		}
	}
	return filepath.ToSlash(abs)
}

func resolveGitRepoRoot(ctx context.Context, cwd string) string {
	gitCtx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	check := exec.CommandContext(gitCtx, "git", "-C", cwd, "rev-parse", "--is-inside-work-tree", "--show-toplevel")
	out, err := check.Output()
	inside, root, ok := strings.Cut(string(out), "\n")
	if err != nil || !ok || inside != "true" {
		return ""
	}
	return strings.TrimSuffix(root, "\n")
}

type limitedWriter struct {
	buf      bytes.Buffer
	limit    int
	exceeded bool
	cancel   context.CancelFunc
}

func (w *limitedWriter) Write(p []byte) (int, error) {
	remaining := w.limit - w.buf.Len()
	if remaining <= 0 {
		w.exceeded = true
		if w.cancel != nil {
			w.cancel()
		}
		return len(p), nil
	}
	if len(p) > remaining {
		_, _ = w.buf.Write(p[:remaining])
		w.exceeded = true
		if w.cancel != nil {
			w.cancel()
		}
		return len(p), nil
	}
	return w.buf.Write(p)
}

func runGitCapped(ctx context.Context, repoRoot string, limit int, args ...string) ([]byte, bool, error) {
	cmdCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	fullArgs := append([]string{"-C", repoRoot, "-c", "core.quotepath=false"}, args...)
	cmd := exec.CommandContext(cmdCtx, "git", fullArgs...)
	lw := &limitedWriter{limit: limit, cancel: cancel}
	cmd.Stdout = lw
	err := cmd.Run()
	if lw.exceeded {
		data := trimToCleanLineAndUTF8(lw.buf.Bytes())
		return data, true, nil
	}
	return lw.buf.Bytes(), false, err
}

func trimToCleanLineAndUTF8(b []byte) []byte {
	if nl := bytes.LastIndexByte(b, '\n'); nl > 0 {
		b = b[:nl]
	}
	for len(b) > 0 && !utf8.Valid(b) {
		b = b[:len(b)-1]
	}
	return b
}

func collectGitDiffs(ctx context.Context, repoRoot string) ([]sessionDiffFile, bool) {
	gitCtx, cancel := context.WithTimeout(ctx, maxGitDiffTimeout)
	defer cancel()

	maxRaw := maxSessionDiffTotalBytes * 2
	hasHead := exec.CommandContext(gitCtx, "git", "-C", repoRoot, "rev-parse", "--verify", "HEAD").Run() == nil

	var diffOutput []byte
	truncated := false
	if hasHead {
		out, capped, _ := runGitCapped(gitCtx, repoRoot, maxRaw, "diff", "HEAD", "--no-color", "--unified=3")
		diffOutput = out
		truncated = capped
	} else if gitCtx.Err() == nil {
		// Unborn repository (no commits yet): combine unstaged + staged diffs.
		unstaged, capped1, _ := runGitCapped(gitCtx, repoRoot, maxRaw, "diff", "--no-color", "--unified=3")
		remaining := maxRaw - len(unstaged)
		var staged []byte
		capped2 := false
		if remaining > 0 && gitCtx.Err() == nil {
			staged, capped2, _ = runGitCapped(gitCtx, repoRoot, remaining, "diff", "--cached", "--no-color", "--unified=3")
		}
		var buf bytes.Buffer
		buf.Write(unstaged)
		if buf.Len() > 0 && !bytes.HasSuffix(buf.Bytes(), []byte("\n")) {
			buf.WriteByte('\n')
		}
		buf.Write(staged)
		diffOutput = buf.Bytes()
		truncated = capped1 || capped2
	}

	files := parseUnifiedDiffFiles(string(diffOutput), "git", false)

	// Also include small untracked regular text files (using -z so non-ASCII &
	// spaces are never quoted, and Lstat so symlinks are never followed outside repo).
	if gitCtx.Err() == nil {
		untrackedOut, err := exec.CommandContext(gitCtx, "git", "-C", repoRoot, "-c", "core.quotepath=false", "ls-files", "-z", "--others", "--exclude-standard").Output()
		if err == nil && len(untrackedOut) > 0 {
			count := 0
			for _, rawRel := range bytes.Split(untrackedOut, []byte{0}) {
				rel := string(rawRel)
				if rel == "" {
					continue
				}
				full := filepath.Join(repoRoot, rel)
				info, statErr := os.Lstat(full)
				if statErr != nil || info.IsDir() || !info.Mode().IsRegular() || info.Size() == 0 || info.Size() > maxUntrackedFileBytes {
					continue
				}
				if count >= maxUntrackedDiffFiles {
					truncated = true
					break
				}
				data, readErr := os.ReadFile(full)
				if readErr != nil || !isLikelyText(data) {
					continue
				}
				unified, adds, dels := buildUnifiedDiff(rel, "", string(data))
				if unified == "" {
					continue
				}
				files = append(files, sessionDiffFile{
					Path:        rel,
					Status:      "added",
					Additions:   adds,
					Deletions:   dels,
					Source:      "git",
					UnifiedDiff: unified,
				})
				count++
			}
		}
	}

	return files, truncated
}

func isLikelyText(data []byte) bool {
	if len(data) == 0 {
		return true
	}
	sample := data
	if len(sample) > 8192 {
		sample = sample[:8192]
	}
	if bytes.IndexByte(sample, 0) >= 0 {
		return false
	}
	return utf8.Valid(sample)
}

var hunkHeaderLinePattern = regexp.MustCompile(`^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@`)

func parseHunkCounts(line string) (oldCount, newCount int, ok bool) {
	m := hunkHeaderLinePattern.FindStringSubmatch(line)
	if len(m) < 5 {
		return 0, 0, false
	}
	oldCount = 1
	if m[2] != "" {
		oldCount, _ = strconv.Atoi(m[2])
	}
	newCount = 1
	if m[4] != "" {
		newCount, _ = strconv.Atoi(m[4])
	}
	return oldCount, newCount, true
}

func parseUnifiedDiffFiles(raw, source string, strictTerminalBoundaries bool) []sessionDiffFile {
	raw = strings.ReplaceAll(raw, "\r\n", "\n")
	lines := strings.Split(raw, "\n")

	var result []sessionDiffFile
	var currentLines []string
	inHunk := false
	remOld, remNew := 0, 0

	flush := func() {
		if len(currentLines) == 0 {
			return
		}
		if f, ok := finalizeDiffSection(currentLines, source); ok {
			result = append(result, f)
		}
		currentLines = nil
		inHunk = false
		remOld, remNew = 0, 0
	}

	for _, line := range lines {
		if strings.HasPrefix(line, "diff --git ") {
			flush()
			currentLines = append(currentLines, line)
			continue
		}
		if len(currentLines) == 0 {
			continue
		}
		if strictTerminalBoundaries {
			if oldC, newC, ok := parseHunkCounts(line); ok {
				inHunk = true
				remOld, remNew = oldC, newC
				currentLines = append(currentLines, line)
				continue
			}
			if inHunk {
				if remOld == 0 && remNew == 0 {
					if strings.HasPrefix(line, `\ No newline`) {
						currentLines = append(currentLines, line)
						continue
					}
					flush()
					continue
				}
				switch {
				case strings.HasPrefix(line, "+"):
					if remNew > 0 {
						remNew--
					}
					currentLines = append(currentLines, line)
				case strings.HasPrefix(line, "-"):
					if remOld > 0 {
						remOld--
					}
					currentLines = append(currentLines, line)
				case strings.HasPrefix(line, " ") || line == "":
					if remOld > 0 {
						remOld--
					}
					if remNew > 0 {
						remNew--
					}
					currentLines = append(currentLines, line)
				case strings.HasPrefix(line, `\ No newline`):
					currentLines = append(currentLines, line)
				default:
					flush()
				}
				continue
			}
			if isDiffHeaderLine(line) {
				currentLines = append(currentLines, line)
			} else {
				flush()
			}
			continue
		}
		currentLines = append(currentLines, line)
	}
	flush()

	if len(result) > 0 {
		return result
	}

	// Fallback for non-git unified diffs starting directly with "--- " / "+++ ".
	var block []string
	inBlock := false
	inHunk = false
	remOld, remNew = 0, 0
	flushBlock := func() {
		if inBlock && len(block) > 0 {
			if f, ok := finalizeDiffSection(block, source); ok {
				result = append(result, f)
			}
		}
		block = nil
		inBlock = false
		inHunk = false
		remOld, remNew = 0, 0
	}

	for i := 0; i < len(lines); i++ {
		line := lines[i]
		if !inHunk && strings.HasPrefix(line, "--- ") && i+1 < len(lines) && strings.HasPrefix(lines[i+1], "+++ ") {
			flushBlock()
			block = []string{line, lines[i+1]}
			inBlock = true
			i++
			continue
		}
		if !inBlock {
			continue
		}
		if oldC, newC, ok := parseHunkCounts(line); ok {
			inHunk = true
			remOld, remNew = oldC, newC
			block = append(block, line)
			continue
		}
		if strictTerminalBoundaries {
			if inHunk {
				if remOld == 0 && remNew == 0 {
					if strings.HasPrefix(line, `\ No newline`) {
						block = append(block, line)
						continue
					}
					flushBlock()
					continue
				}
				switch {
				case strings.HasPrefix(line, "+"):
					if remNew > 0 {
						remNew--
					}
					block = append(block, line)
				case strings.HasPrefix(line, "-"):
					if remOld > 0 {
						remOld--
					}
					block = append(block, line)
				case strings.HasPrefix(line, " ") || line == "":
					if remOld > 0 {
						remOld--
					}
					if remNew > 0 {
						remNew--
					}
					block = append(block, line)
				case strings.HasPrefix(line, `\ No newline`):
					block = append(block, line)
				default:
					flushBlock()
				}
				continue
			}
			flushBlock()
			continue
		}
		block = append(block, line)
	}
	flushBlock()
	return result
}

func isDiffHeaderLine(line string) bool {
	return strings.HasPrefix(line, "index ") ||
		strings.HasPrefix(line, "old mode ") ||
		strings.HasPrefix(line, "new mode ") ||
		strings.HasPrefix(line, "new file mode") ||
		strings.HasPrefix(line, "deleted file mode") ||
		strings.HasPrefix(line, "similarity index ") ||
		strings.HasPrefix(line, "dissimilarity index ") ||
		strings.HasPrefix(line, "rename from ") ||
		strings.HasPrefix(line, "rename to ") ||
		strings.HasPrefix(line, "copy from ") ||
		strings.HasPrefix(line, "copy to ") ||
		strings.HasPrefix(line, "--- ") ||
		strings.HasPrefix(line, "+++ ") ||
		strings.HasPrefix(line, "Binary files ") ||
		strings.HasPrefix(line, "GIT binary patch")
}

func finalizeDiffSection(lines []string, source string) (sessionDiffFile, bool) {
	for len(lines) > 0 && lines[len(lines)-1] == "" {
		lines = lines[:len(lines)-1]
	}
	if len(lines) == 0 {
		return sessionDiffFile{}, false
	}

	path := ""
	oldPath := ""
	newPath := ""
	status := "modified"
	additions := 0
	deletions := 0
	hasHunkOrBinaryOrRename := false
	inHunk := false

	for _, line := range lines {
		if strings.HasPrefix(line, "@@ ") {
			inHunk = true
			hasHunkOrBinaryOrRename = true
			continue
		}
		if inHunk {
			switch {
			case strings.HasPrefix(line, "+"):
				additions++
			case strings.HasPrefix(line, "-"):
				deletions++
			}
			continue
		}
		switch {
		case strings.HasPrefix(line, "diff --git "):
			rest := strings.TrimPrefix(line, "diff --git ")
			if parts := splitDiffGitHeader(rest); len(parts) == 2 {
				oldPath = strings.TrimPrefix(unquoteGitPath(parts[0]), "a/")
				newPath = strings.TrimPrefix(unquoteGitPath(parts[1]), "b/")
			}
		case strings.HasPrefix(line, "new file mode"):
			status = "added"
		case strings.HasPrefix(line, "deleted file mode"):
			status = "deleted"
		case strings.HasPrefix(line, "rename from "):
			status = "renamed"
			hasHunkOrBinaryOrRename = true
			oldPath = unquoteGitPath(strings.TrimSpace(strings.TrimPrefix(line, "rename from ")))
		case strings.HasPrefix(line, "rename to "):
			status = "renamed"
			hasHunkOrBinaryOrRename = true
			newPath = unquoteGitPath(strings.TrimSpace(strings.TrimPrefix(line, "rename to ")))
		case strings.HasPrefix(line, "--- "):
			p := unquoteGitPath(strings.TrimSpace(strings.TrimPrefix(line, "--- ")))
			if p == "/dev/null" {
				status = "added"
			} else if oldPath == "" {
				oldPath = strings.TrimPrefix(p, "a/")
			}
		case strings.HasPrefix(line, "+++ "):
			p := unquoteGitPath(strings.TrimSpace(strings.TrimPrefix(line, "+++ ")))
			if p == "/dev/null" {
				status = "deleted"
			} else {
				newPath = strings.TrimPrefix(p, "b/")
			}
		case strings.HasPrefix(line, "Binary files "):
			hasHunkOrBinaryOrRename = true
		}
	}

	if !hasHunkOrBinaryOrRename && additions == 0 && deletions == 0 {
		return sessionDiffFile{}, false
	}

	path = newPath
	if path == "" || path == "/dev/null" {
		path = oldPath
	}
	if path == "" {
		path = "diff"
	}

	return sessionDiffFile{
		Path:        path,
		Status:      status,
		Additions:   additions,
		Deletions:   deletions,
		Source:      source,
		UnifiedDiff: strings.Join(lines, "\n"),
	}, true
}

func unquoteGitPath(p string) string {
	if len(p) >= 2 && p[0] == '"' && p[len(p)-1] == '"' {
		if unquoted, err := strconv.Unquote(p); err == nil {
			return unquoted
		}
	}
	return p
}

func splitDiffGitHeader(rest string) []string {
	rest = strings.TrimSpace(rest)
	if rest == "" {
		return nil
	}
	if rest[0] == '"' {
		var parts []string
		i := 0
		for len(parts) < 2 && i < len(rest) {
			for i < len(rest) && rest[i] == ' ' {
				i++
			}
			if i >= len(rest) {
				break
			}
			if rest[i] == '"' {
				j := i + 1
				for j < len(rest) {
					if rest[j] == '\\' && j+1 < len(rest) {
						j += 2
						continue
					}
					if rest[j] == '"' {
						j++
						break
					}
					j++
				}
				parts = append(parts, rest[i:j])
				i = j
			} else {
				j := strings.IndexByte(rest[i:], ' ')
				if j < 0 {
					parts = append(parts, rest[i:])
					i = len(rest)
				} else {
					parts = append(parts, rest[i:i+j])
					i += j
				}
			}
		}
		if len(parts) == 2 {
			return parts
		}
	}
	for offset := 0; offset < len(rest); {
		idx := strings.Index(rest[offset:], " b/")
		if idx < 0 {
			break
		}
		pos := offset + idx
		left := rest[:pos]
		right := rest[pos+1:]
		if strings.HasPrefix(left, "a/") && strings.TrimPrefix(left, "a/") == strings.TrimPrefix(right, "b/") {
			return []string{left, right}
		}
		offset = pos + 3
	}
	if idx := strings.LastIndex(rest, " b/"); idx > 0 {
		return []string{rest[:idx], rest[idx+1:]}
	}
	fields := strings.Fields(rest)
	if len(fields) >= 2 {
		return []string{fields[0], fields[1]}
	}
	return nil
}

func extractTerminalDiffs(raw string) []sessionDiffFile {
	return parseUnifiedDiffFiles(raw, "terminal", true)
}

// MARK: - Exclusive Session-to-Transcript Resolution (Claude + Codex)

var claudeDirSanitizePattern = regexp.MustCompile(`[^a-zA-Z0-9-]`)

func claudeProjectDirCandidates(cwd string) []string {
	var paths []string
	addPath := func(p string) {
		p = filepath.Clean(p)
		for _, existing := range paths {
			if existing == p {
				return
			}
		}
		paths = append(paths, p)
	}
	addPath(cwd)
	if resolved, err := filepath.EvalSymlinks(cwd); err == nil && resolved != "" {
		addPath(resolved)
	}
	if strings.HasPrefix(cwd, "/private/") {
		addPath(strings.TrimPrefix(cwd, "/private"))
	}

	var out []string
	addCandidate := func(c string) {
		for _, existing := range out {
			if existing == c {
				return
			}
		}
		out = append(out, c)
	}
	for _, p := range paths {
		addCandidate(claudeDirSanitizePattern.ReplaceAllString(p, "-"))
		addCandidate(strings.ReplaceAll(p, "/", "-"))
	}
	return out
}

type paneAgentProcInfo struct {
	pids              []int
	explicitSessionID string
	earliestStart     time.Time
}

func (h *Host) inspectPaneAgentProcesses(sessionID, expectedAgent string) paneAgentProcInfo {
	result := paneAgentProcInfo{}
	panePID := h.sessionPID(sessionID)
	if panePID <= 0 {
		return result
	}
	table := snapshotProcesses()
	if table == nil {
		return result
	}
	visited := map[int]bool{panePID: true}
	queue := []int{panePID}
	for len(queue) > 0 {
		pid := queue[0]
		queue = queue[1:]
		if proc, ok := table.byPID[pid]; ok && !isInactiveProcessState(proc.stat) {
			if strings.EqualFold(detectAgentFromArgs(proc.args), expectedAgent) {
				result.pids = append(result.pids, pid)
				if result.explicitSessionID == "" {
					if sid := extractAgentSessionIDFromArgs(expectedAgent, proc.args); sid != "" {
						result.explicitSessionID = sid
					}
				}
			}
		}
		for _, child := range table.children[pid] {
			if !visited[child] {
				visited[child] = true
				queue = append(queue, child)
			}
		}
	}
	for _, pid := range result.pids {
		if st := lookupProcessStartTime(pid); !st.IsZero() {
			if result.earliestStart.IsZero() || st.Before(result.earliestStart) {
				result.earliestStart = st
			}
		}
	}
	return result
}

func lookupProcessStartTime(pid int) time.Time {
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "ps", "-o", "lstart=", "-p", strconv.Itoa(pid)).Output()
	if err != nil {
		return time.Time{}
	}
	trimmed := strings.TrimSpace(string(out))
	if trimmed == "" {
		return time.Time{}
	}
	if ts, err := time.ParseInLocation("Mon Jan _2 15:04:05 2006", trimmed, time.Local); err == nil {
		return ts
	}
	return time.Time{}
}

func openJSONLFilesForPIDs(pids []int, dirPrefix string) []string {
	if len(pids) == 0 || dirPrefix == "" {
		return nil
	}
	pidStrs := make([]string, 0, len(pids))
	for _, pid := range pids {
		pidStrs = append(pidStrs, strconv.Itoa(pid))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "lsof", "-Fn", "-p", strings.Join(pidStrs, ",")).Output()
	if err != nil && len(out) == 0 {
		return nil
	}
	canonPrefix := canonicalDirPath(dirPrefix)
	var files []string
	seen := map[string]bool{}
	for _, line := range strings.Split(string(out), "\n") {
		if !strings.HasPrefix(line, "n/") || !strings.HasSuffix(line, ".jsonl") {
			continue
		}
		p := canonicalFilePath(line[1:])
		if !strings.HasPrefix(p, canonPrefix) || seen[p] {
			continue
		}
		seen[p] = true
		files = append(files, p)
	}
	return files
}

func extractAgentSessionIDFromArgs(agent, args string) string {
	fields := strings.Fields(args)
	for i := 0; i < len(fields); i++ {
		tok := fields[i]
		switch {
		case (tok == "--resume" || tok == "-r" || tok == "--session-id" || tok == "--conversation-id" || tok == "--conversation") && i+1 < len(fields):
			candidate := strings.TrimSpace(fields[i+1])
			if isValidAgentSessionID(candidate) {
				return candidate
			}
		case strings.EqualFold(agent, "codex") && tok == "resume" && i+1 < len(fields):
			candidate := strings.TrimSpace(fields[i+1])
			if isValidAgentSessionID(candidate) {
				return candidate
			}
		case strings.HasPrefix(tok, "--resume="):
			candidate := strings.TrimSpace(strings.TrimPrefix(tok, "--resume="))
			if isValidAgentSessionID(candidate) {
				return candidate
			}
		case strings.HasPrefix(tok, "--session-id="):
			candidate := strings.TrimSpace(strings.TrimPrefix(tok, "--session-id="))
			if isValidAgentSessionID(candidate) {
				return candidate
			}
		case strings.HasPrefix(tok, "--conversation="):
			if candidate := strings.TrimPrefix(tok, "--conversation="); isValidAgentSessionID(candidate) {
				return candidate
			}
		case strings.HasPrefix(tok, "--conversation-id="):
			candidate := strings.TrimSpace(strings.TrimPrefix(tok, "--conversation-id="))
			if isValidAgentSessionID(candidate) {
				return candidate
			}
		}
	}
	return ""
}

func isValidAgentSessionID(s string) bool {
	if len(s) < 8 || len(s) > 128 || strings.HasPrefix(s, "-") {
		return false
	}
	for _, r := range s {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_') {
			return false
		}
	}
	return true
}

func newestTranscriptPaths(paths []string) []string {
	type entry struct {
		path    string
		modTime time.Time
	}
	entries := make([]entry, 0, len(paths))
	for _, path := range paths {
		info, err := os.Stat(path)
		if err != nil || info.IsDir() || info.Size() == 0 {
			continue
		}
		entries = append(entries, entry{path: path, modTime: info.ModTime()})
	}
	sort.SliceStable(entries, func(i, j int) bool {
		return entries[i].modTime.After(entries[j].modTime)
	})
	out := make([]string, len(entries))
	for index, entry := range entries {
		out[index] = entry.path
	}
	return out
}

// preferredOpenTranscriptPath keeps the existing binding only when it is still
// the newest JSONL held open by the agent process. Codex and Claude can switch
// conversations without restarting, leaving the previous binding stale.
func preferredOpenTranscriptPath(bound string, openPaths []string) (string, bool) {
	if len(openPaths) == 0 {
		return "", false
	}
	if openPaths[0] == bound {
		return bound, true
	}
	return openPaths[0], true
}

func (h *Host) resolveSessionTranscript(
	target sessionSnapshotInfo,
	siblings []sessionSnapshotInfo,
	homeDir string,
	paneOutput string,
	repoRoot string,
) string {
	switch strings.ToLower(target.agent) {
	case "claude":
		return h.resolveSessionClaudeTranscript(target, siblings, homeDir, paneOutput)
	case "codex":
		return h.resolveSessionCodexTranscript(target, siblings, homeDir, paneOutput, repoRoot)
	case "agy":
		return h.resolveSessionAgyTranscript(target, siblings, homeDir, paneOutput)
	default:
		return ""
	}
}

func (h *Host) resolveSessionClaudeTranscript(
	target sessionSnapshotInfo,
	siblings []sessionSnapshotInfo,
	homeDir string,
	paneOutput string,
) string {
	if target.cwd == "" || homeDir == "" || !strings.EqualFold(target.agent, "claude") {
		return ""
	}
	projectsRoot := filepath.Join(homeDir, ".claude", "projects")
	var candidateDirs []string
	for _, candidate := range claudeProjectDirCandidates(target.cwd) {
		dir := filepath.Join(projectsRoot, candidate)
		if info, err := os.Stat(dir); err == nil && info.IsDir() {
			candidateDirs = append(candidateDirs, canonicalDirPath(dir))
		}
	}
	if len(candidateDirs) == 0 {
		return ""
	}

	procInfo := h.inspectPaneAgentProcesses(target.id, "claude")
	bound := h.boundTranscriptForSession(target.id)

	// 1. Exact match via explicit Claude CLI --resume / --session-id.
	if procInfo.explicitSessionID != "" {
		fileName := procInfo.explicitSessionID
		if !strings.HasSuffix(fileName, ".jsonl") {
			fileName += ".jsonl"
		}
		for _, dir := range candidateDirs {
			candidate := canonicalFilePath(filepath.Join(dir, fileName))
			if info, err := os.Stat(candidate); err == nil && !info.IsDir() && info.Size() > 0 {
				if h.bindSessionTranscript(target.id, candidate) {
					return candidate
				}
			}
		}
	}

	// 2. Prefer the JSONL currently held open by this pane's Claude process.
	// Claude /clear can switch conversations without changing the executable,
	// so a stale in-memory binding must never win over a live file descriptor.
	var openPaths []string
	for _, openPath := range openJSONLFilesForPIDs(procInfo.pids, projectsRoot) {
		if strings.HasPrefix(filepath.Base(openPath), "agent-") {
			continue
		}
		for _, dir := range candidateDirs {
			if strings.HasPrefix(openPath, dir+string(filepath.Separator)) {
				openPaths = append(openPaths, openPath)
				break
			}
		}
	}
	openPaths = newestTranscriptPaths(openPaths)
	if path, ok := preferredOpenTranscriptPath(bound, openPaths); ok {
		if path == bound || h.bindSessionTranscript(target.id, path) {
			if len(openPaths) == 1 {
				h.rememberResume(target.id, "claude", transcriptKey("claude", path))
			}
			return path
		}
	}

	// 3. Reuse existing 1-to-1 binding only when the live process has no
	// conflicting open transcript.
	if bound != "" {
		if info, err := os.Stat(bound); err == nil && !info.IsDir() && info.Size() > 0 {
			for _, dir := range candidateDirs {
				if strings.HasPrefix(bound, dir+string(filepath.Separator)) {
					return bound
				}
			}
		}
	}

	// 4. Gather ONLY unclaimed .jsonl files whose session actually STARTED during
	// this Tentacle session / live Claude process lifetime.
	minCreatedTime := target.createdAt
	if !procInfo.earliestStart.IsZero() && procInfo.earliestStart.After(minCreatedTime) {
		minCreatedTime = procInfo.earliestStart
	}
	if !minCreatedTime.IsZero() {
		minCreatedTime = minCreatedTime.Add(-2 * time.Second)
	}

	type candidateFile struct {
		path      string
		modTime   time.Time
		startTime time.Time
		isAgent   bool
	}
	var candidates []candidateFile
	seenFiles := map[string]bool{}
	for _, dir := range candidateDirs {
		entries, err := os.ReadDir(dir)
		if err != nil {
			continue
		}
		for _, entry := range entries {
			if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".jsonl") {
				continue
			}
			info, err := entry.Info()
			if err != nil || info.Size() == 0 {
				continue
			}
			fullPath := canonicalFilePath(filepath.Join(dir, entry.Name()))
			if seenFiles[fullPath] {
				continue
			}
			seenFiles[fullPath] = true
			// Never steal a transcript already bound to another session (active or closed).
			if owner := h.transcriptOwner(fullPath); owner != "" && owner != target.id {
				continue
			}
			firstTS := firstClaudeRecordTimestamp(fullPath)
			effectiveStart := firstTS
			if effectiveStart.IsZero() {
				effectiveStart = info.ModTime()
			}
			if !minCreatedTime.IsZero() && effectiveStart.Before(minCreatedTime) {
				continue
			}
			candidates = append(candidates, candidateFile{
				path:      fullPath,
				modTime:   info.ModTime(),
				startTime: effectiveStart,
				isAgent:   strings.HasPrefix(entry.Name(), "agent-"),
			})
		}
	}
	if len(candidates) == 0 {
		return ""
	}

	sort.Slice(candidates, func(i, j int) bool {
		if candidates[i].isAgent != candidates[j].isAgent {
			return !candidates[i].isAgent
		}
		return candidates[i].modTime.After(candidates[j].modTime)
	})

	// Collect sibling Claude panes in the same cwd so we can reject any candidate
	// that matches a sibling pane as well or better than ours.
	canonCwd := canonicalDirPath(target.cwd)
	var siblingPanes []string
	for _, sib := range siblings {
		if sib.id == target.id || !strings.EqualFold(sib.agent, "claude") {
			continue
		}
		if canonicalDirPath(sib.cwd) == canonCwd {
			siblingPanes = append(siblingPanes, h.capturePaneTextForCorrelation(sib.id))
		}
	}

	// 4. Strict cross-pane content correlation.
	if paneOutput != "" {
		bestIdx := -1
		bestScore := 0
		tied := false
		maxCheck := min(len(candidates), 8)
		for i := 0; i < maxCheck; i++ {
			if candidates[i].isAgent {
				continue
			}
			score := scoreClaudeTranscriptAgainstPane(candidates[i].path, target.cwd, paneOutput)
			if score <= 0 {
				continue
			}
			// Reject if any sibling pane scores >= ours on this same transcript.
			contested := false
			for _, sibPane := range siblingPanes {
				if sibPane != "" && scoreClaudeTranscriptAgainstPane(candidates[i].path, target.cwd, sibPane) >= score {
					contested = true
					break
				}
			}
			if contested {
				continue
			}
			if score > bestScore {
				bestScore = score
				bestIdx = i
				tied = false
			} else if score == bestScore {
				tied = true
			}
		}
		if bestIdx >= 0 && bestScore > 0 && !tied {
			if h.bindSessionTranscript(target.id, candidates[bestIdx].path) {
				return candidates[bestIdx].path
			}
		}
	}

	// 5. Fallback ONLY when zero Claude siblings share this cwd AND there is
	// strictly ONE newly-created unclaimed main transcript created during this session.
	if len(siblingPanes) > 0 {
		return ""
	}
	var mainCandidates []candidateFile
	for _, c := range candidates {
		if !c.isAgent {
			mainCandidates = append(mainCandidates, c)
		}
	}
	if len(mainCandidates) == 1 {
		if h.bindSessionTranscript(target.id, mainCandidates[0].path) {
			return mainCandidates[0].path
		}
	}
	return ""
}

func firstClaudeRecordTimestamp(path string) time.Time {
	f, err := os.Open(path)
	if err != nil {
		return time.Time{}
	}
	defer f.Close()
	buf := make([]byte, 64*1024)
	n, _ := f.Read(buf)
	if n <= 0 {
		return time.Time{}
	}
	for _, rawLine := range bytes.Split(buf[:n], []byte("\n")) {
		rawLine = bytes.TrimSpace(rawLine)
		if len(rawLine) == 0 {
			continue
		}
		var rec struct {
			Timestamp string `json:"timestamp"`
		}
		if json.Unmarshal(rawLine, &rec) == nil && rec.Timestamp != "" {
			if ts := parseSessionTimestamp(rec.Timestamp); !ts.IsZero() {
				return ts
			}
		}
	}
	return time.Time{}
}

// MARK: - Codex Session Resolution & Parsing (~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl)

type codexSessionMeta struct {
	SessionID string
	Cwd       string
	Timestamp time.Time
}

func readCodexSessionMeta(path string) (codexSessionMeta, bool) {
	f, err := os.Open(path)
	if err != nil {
		return codexSessionMeta{}, false
	}
	defer f.Close()
	buf := make([]byte, 32*1024)
	n, _ := f.Read(buf)
	if n <= 0 {
		return codexSessionMeta{}, false
	}
	for _, rawLine := range bytes.Split(buf[:n], []byte("\n")) {
		rawLine = bytes.TrimSpace(rawLine)
		if len(rawLine) == 0 {
			continue
		}
		var rec struct {
			Type      string `json:"type"`
			Timestamp string `json:"timestamp"`
			Payload   struct {
				ID        string `json:"id"`
				SessionID string `json:"session_id"`
				Cwd       string `json:"cwd"`
				Timestamp string `json:"timestamp"`
			} `json:"payload"`
		}
		if json.Unmarshal(rawLine, &rec) != nil {
			continue
		}
		if rec.Type != "session_meta" {
			continue
		}
		sid := rec.Payload.SessionID
		if sid == "" {
			sid = rec.Payload.ID
		}
		ts := parseSessionTimestamp(rec.Payload.Timestamp)
		if ts.IsZero() {
			ts = parseSessionTimestamp(rec.Timestamp)
		}
		return codexSessionMeta{
			SessionID: sid,
			Cwd:       rec.Payload.Cwd,
			Timestamp: ts,
		}, true
	}
	return codexSessionMeta{}, false
}

func (h *Host) resolveSessionCodexTranscript(
	target sessionSnapshotInfo,
	siblings []sessionSnapshotInfo,
	homeDir string,
	paneOutput string,
	repoRoot string,
) string {
	if target.cwd == "" || homeDir == "" || !strings.EqualFold(target.agent, "codex") {
		return ""
	}
	sessionsRoot := filepath.Join(homeDir, ".codex", "sessions")
	if info, err := os.Stat(sessionsRoot); err != nil || !info.IsDir() {
		return ""
	}
	canonSessionsRoot := canonicalDirPath(sessionsRoot)

	procInfo := h.inspectPaneAgentProcesses(target.id, "codex")
	bound := h.boundTranscriptForSession(target.id)

	// 1. Prefer the rollout currently held open by this pane's Codex process.
	// Codex can open a new thread/rollout without restarting the process, so
	// reusing the old in-memory binding would keep serving the previous thread.
	openPaths := newestTranscriptPaths(openJSONLFilesForPIDs(procInfo.pids, sessionsRoot))
	if path, ok := preferredOpenTranscriptPath(bound, openPaths); ok {
		if path == bound || h.bindSessionTranscript(target.id, path) {
			if meta, valid := readCodexSessionMeta(path); valid && len(openPaths) == 1 && canonicalDirPath(meta.Cwd) == canonicalDirPath(target.cwd) {
				h.rememberResume(target.id, "codex", meta.SessionID)
			}
			return path
		}
	}

	// 2. Reuse existing 1-to-1 binding only when the live process has no
	// conflicting open rollout.
	if bound != "" {
		if info, err := os.Stat(bound); err == nil && !info.IsDir() && info.Size() > 0 && strings.HasPrefix(bound, canonSessionsRoot+string(filepath.Separator)) {
			return bound
		}
	}

	// Gather recent rollout files (today + yesterday, or matching explicitSessionID).
	minCreatedTime := target.createdAt
	if !procInfo.earliestStart.IsZero() && procInfo.earliestStart.After(minCreatedTime) {
		minCreatedTime = procInfo.earliestStart
	}
	if !minCreatedTime.IsZero() {
		minCreatedTime = minCreatedTime.Add(-2 * time.Second)
	}

	canonCwd := canonicalDirPath(target.cwd)
	canonRoot := canonicalDirPath(repoRoot)

	type candidateFile struct {
		path    string
		modTime time.Time
		meta    codexSessionMeta
	}
	var candidates []candidateFile

	_ = filepath.WalkDir(sessionsRoot, func(path string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() {
			return nil
		}
		if !strings.HasSuffix(d.Name(), ".jsonl") {
			return nil
		}
		fullPath := canonicalFilePath(path)
		if owner := h.transcriptOwner(fullPath); owner != "" && owner != target.id {
			return nil
		}
		info, err := d.Info()
		if err != nil || info.Size() == 0 {
			return nil
		}
		// Exact match via explicit `codex resume <id>` CLI argument.
		if procInfo.explicitSessionID != "" && strings.Contains(d.Name(), procInfo.explicitSessionID) {
			meta, _ := readCodexSessionMeta(fullPath)
			candidates = append([]candidateFile{{path: fullPath, modTime: info.ModTime(), meta: meta}}, candidates...)
			return nil
		}
		// Quick mtime filter before opening file.
		if !minCreatedTime.IsZero() && info.ModTime().Before(minCreatedTime) {
			return nil
		}
		meta, ok := readCodexSessionMeta(fullPath)
		if !ok {
			return nil
		}
		metaCwd := canonicalDirPath(meta.Cwd)
		if metaCwd != canonCwd && (canonRoot == "" || !strings.HasPrefix(metaCwd, canonRoot)) {
			return nil
		}
		startTime := meta.Timestamp
		if startTime.IsZero() {
			startTime = info.ModTime()
		}
		// A resumed thread keeps the rollout's original creation timestamp while
		// the file is appended during this Tentacle terminal. The quick mtime
		// check above already proves the rollout was written during the session;
		// filtering on the original timestamp drops exactly those resumed threads.
		if !codexRolloutInSessionWindow(startTime, info.ModTime(), minCreatedTime) {
			return nil
		}
		candidates = append(candidates, candidateFile{path: fullPath, modTime: info.ModTime(), meta: meta})
		return nil
	})

	if len(candidates) == 0 {
		return ""
	}
	if procInfo.explicitSessionID != "" && strings.Contains(filepath.Base(candidates[0].path), procInfo.explicitSessionID) {
		if h.bindSessionTranscript(target.id, candidates[0].path) {
			return candidates[0].path
		}
	}

	sort.Slice(candidates, func(i, j int) bool {
		return candidates[i].modTime.After(candidates[j].modTime)
	})

	var siblingPanes []string
	for _, sib := range siblings {
		if sib.id == target.id || !strings.EqualFold(sib.agent, "codex") {
			continue
		}
		sibCwd := canonicalDirPath(sib.cwd)
		if sibCwd == canonCwd || (canonRoot != "" && strings.HasPrefix(sibCwd, canonRoot)) {
			siblingPanes = append(siblingPanes, h.capturePaneTextForCorrelation(sib.id))
		}
	}

	if paneOutput != "" {
		bestIdx := -1
		bestScore := 0
		tied := false
		maxCheck := min(len(candidates), 8)
		for i := 0; i < maxCheck; i++ {
			score := scoreCodexTranscriptAgainstPane(candidates[i].path, paneOutput)
			if score <= 0 {
				continue
			}
			contested := false
			for _, sibPane := range siblingPanes {
				if sibPane != "" && scoreCodexTranscriptAgainstPane(candidates[i].path, sibPane) >= score {
					contested = true
					break
				}
			}
			if contested {
				continue
			}
			if score > bestScore {
				bestScore = score
				bestIdx = i
				tied = false
			} else if score == bestScore {
				tied = true
			}
		}
		if bestIdx >= 0 && bestScore > 0 && !tied {
			if h.bindSessionTranscript(target.id, candidates[bestIdx].path) {
				return candidates[bestIdx].path
			}
		}
	}

	if len(siblingPanes) > 0 {
		return ""
	}
	if len(candidates) == 1 {
		if h.bindSessionTranscript(target.id, candidates[0].path) {
			return candidates[0].path
		}
	}
	return ""
}

func codexRolloutInSessionWindow(startTime, modTime, minCreatedTime time.Time) bool {
	if minCreatedTime.IsZero() {
		return true
	}
	return !modTime.Before(minCreatedTime) || !startTime.Before(minCreatedTime)
}

type codexRawRecord struct {
	Timestamp string          `json:"timestamp"`
	Type      string          `json:"type"`
	Payload   json.RawMessage `json:"payload"`
}

type codexResponseItem struct {
	Type      string          `json:"type"`
	Role      string          `json:"role"`
	CallID    string          `json:"call_id"`
	Name      string          `json:"name"`
	Input     string          `json:"input"`
	Arguments string          `json:"arguments"`
	Output    json.RawMessage `json:"output"`
	Content   json.RawMessage `json:"content"`
}

func extractCodexMessageText(rawContent json.RawMessage) string {
	var plain string
	if json.Unmarshal(rawContent, &plain) == nil {
		return strings.TrimSpace(plain)
	}
	var parts []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(rawContent, &parts) != nil {
		return ""
	}
	var out []string
	for _, p := range parts {
		if t := strings.TrimSpace(p.Text); t != "" {
			out = append(out, t)
		}
	}
	return strings.TrimSpace(strings.Join(out, "\n\n"))
}

func scoreCodexTranscriptAgainstPane(jsonlPath, paneOutput string) int {
	lines, _, err := readJSONLTailLines(jsonlPath, 512<<10)
	if err != nil || len(lines) == 0 {
		return 0
	}
	score := 0
	checked := 0
	seenTokens := map[string]bool{}
	for i := len(lines) - 1; i >= 0 && checked < 40; i-- {
		var rec codexRawRecord
		if json.Unmarshal([]byte(lines[i]), &rec) != nil || rec.Type != "response_item" {
			continue
		}
		var item codexResponseItem
		if json.Unmarshal(rec.Payload, &item) != nil {
			continue
		}
		if item.Type == "message" && (item.Role == "user" || item.Role == "assistant") {
			text := extractCodexMessageText(item.Content)
			anchor := transcriptAnchorSnippet(text)
			if anchor == "" {
				continue
			}
			checked++
			if strings.Contains(paneOutput, anchor) {
				if item.Role == "user" {
					score += 6
				} else {
					score += 4
				}
			} else {
				for _, tok := range distinctiveAnchorTokens(anchor) {
					if seenTokens[tok] {
						continue
					}
					seenTokens[tok] = true
					if strings.Contains(paneOutput, tok) {
						score += 2
					}
				}
			}
		}
	}
	return score
}

func extractCodexSessionDiffs(jsonlPath, cwd, baseDir string, sessionCreatedAt time.Time) (pending []sessionDiffFile, applied []sessionDiffFile, touchedKeys map[string]bool) {
	touchedKeys = map[string]bool{}
	lines, _, err := readJSONLTailLines(jsonlPath, maxClaudeJSONLScanBytes)
	if err != nil {
		return nil, nil, touchedKeys
	}

	completedCalls := map[string]bool{}
	type callEntry struct {
		ts   time.Time
		item codexResponseItem
	}
	var calls []callEntry
	for _, line := range lines {
		var rec codexRawRecord
		if json.Unmarshal([]byte(line), &rec) != nil || rec.Type != "response_item" {
			continue
		}
		var item codexResponseItem
		if json.Unmarshal(rec.Payload, &item) != nil {
			continue
		}
		switch item.Type {
		case "custom_tool_call_output", "function_call_output":
			if item.CallID != "" {
				completedCalls[item.CallID] = true
			}
		case "custom_tool_call", "function_call":
			calls = append(calls, callEntry{
				ts:   parseSessionTimestamp(rec.Timestamp),
				item: item,
			})
		}
	}

	minRecordTime := time.Time{}
	if !sessionCreatedAt.IsZero() {
		minRecordTime = sessionCreatedAt.Add(-5 * time.Second)
	}

	seenPending := map[string]bool{}
	seenApplied := map[string]bool{}
	for i := len(calls) - 1; i >= 0; i-- {
		c := calls[i]
		if !minRecordTime.IsZero() && !c.ts.IsZero() && c.ts.Before(minRecordTime) {
			continue
		}
		payloadText := c.item.Input
		if payloadText == "" {
			payloadText = c.item.Arguments
		}
		if payloadText == "" {
			continue
		}
		isPending := c.item.CallID != "" && !completedCalls[c.item.CallID]
		// 1. Structured apply_patch blocks (both dedicated apply_patch and exec heredocs).
		if strings.Contains(payloadText, "*** Begin Patch") || strings.EqualFold(c.item.Name, "apply_patch") {
			patchFiles := parseCodexApplyPatchFiles(payloadText, cwd)
			for _, f := range patchFiles {
				key := canonicalDiffPathKey(f.Path, cwd, baseDir)
				if key != "" {
					touchedKeys[key] = true
				}
				if isPending {
					if !seenPending[key] && len(pending) < 20 {
						seenPending[key] = true
						pending = append(pending, f)
					}
				} else if !seenApplied[key] && len(applied) < 20 {
					seenApplied[key] = true
					applied = append(applied, f)
				}
			}
		}
		// 2. Explicit file_path / path JSON arguments for write/edit tools.
		var fileArg struct {
			FilePath string `json:"file_path"`
			Path     string `json:"path"`
			Command  string `json:"command"`
			Cmd      string `json:"cmd"`
		}
		if json.Unmarshal([]byte(payloadText), &fileArg) == nil {
			for _, p := range []string{fileArg.FilePath, fileArg.Path} {
				if p != "" {
					if key := canonicalDiffPathKey(p, cwd, baseDir); key != "" {
						touchedKeys[key] = true
					}
				}
			}
			cmdText := fileArg.Command
			if cmdText == "" {
				cmdText = fileArg.Cmd
			}
			if cmdText != "" {
				for key := range extractPathsMentionedInShellCommand(cmdText, cwd, baseDir) {
					touchedKeys[key] = true
				}
			}
		} else if strings.EqualFold(c.item.Name, "exec") {
			for key := range extractPathsMentionedInShellCommand(payloadText, cwd, baseDir) {
				touchedKeys[key] = true
			}
		}
	}
	return pending, applied, touchedKeys
}

func parseCodexApplyPatchFiles(raw, cwd string) []sessionDiffFile {
	var files []sessionDiffFile
	lines := strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n")
	var currentPath string
	var currentStatus string
	var body []string

	flush := func() {
		if currentPath == "" {
			return
		}
		display := displayRelativePath(currentPath, cwd)
		adds, dels := 0, 0
		var diffLines []string
		oldH := "a/" + display
		newH := "b/" + display
		if currentStatus == "added" {
			oldH = "/dev/null"
		} else if currentStatus == "deleted" {
			newH = "/dev/null"
		}
		diffLines = append(diffLines, "--- "+oldH, "+++ "+newH)
		for _, bl := range body {
			switch {
			case strings.HasPrefix(bl, "@@"):
				diffLines = append(diffLines, bl)
			case strings.HasPrefix(bl, "+"):
				adds++
				diffLines = append(diffLines, bl)
			case strings.HasPrefix(bl, "-"):
				dels++
				diffLines = append(diffLines, bl)
			case strings.HasPrefix(bl, " "):
				diffLines = append(diffLines, bl)
			}
		}
		if adds > 0 || dels > 0 || currentStatus == "deleted" {
			files = append(files, sessionDiffFile{
				Path:        display,
				Status:      currentStatus,
				Additions:   adds,
				Deletions:   dels,
				Source:      "codex",
				UnifiedDiff: strings.Join(diffLines, "\n"),
			})
		}
		currentPath = ""
		currentStatus = ""
		body = nil
	}

	for _, line := range lines {
		switch {
		case strings.HasPrefix(line, "*** Update File:"):
			flush()
			currentPath = strings.TrimSpace(strings.TrimPrefix(line, "*** Update File:"))
			currentStatus = "modified"
		case strings.HasPrefix(line, "*** Add File:"):
			flush()
			currentPath = strings.TrimSpace(strings.TrimPrefix(line, "*** Add File:"))
			currentStatus = "added"
		case strings.HasPrefix(line, "*** Delete File:"):
			flush()
			currentPath = strings.TrimSpace(strings.TrimPrefix(line, "*** Delete File:"))
			currentStatus = "deleted"
		case strings.HasPrefix(line, "*** Move to:"):
			if moved := strings.TrimSpace(strings.TrimPrefix(line, "*** Move to:")); moved != "" {
				currentPath = moved
			}
		case strings.HasPrefix(line, "*** End Patch"):
			flush()
		default:
			if currentPath != "" {
				body = append(body, line)
			}
		}
	}
	flush()
	return files
}

var shellPathTokenPattern = regexp.MustCompile(`(?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]+|/[A-Za-z0-9._/\-]+`)

func extractPathsMentionedInShellCommand(cmd, cwd, baseDir string) map[string]bool {
	out := map[string]bool{}
	if cmd == "" || baseDir == "" {
		return out
	}
	for _, tok := range shellPathTokenPattern.FindAllString(cmd, -1) {
		tok = strings.Trim(tok, "\"'`.,;:()[]{}<>")
		if tok == "" || strings.HasPrefix(tok, "http://") || strings.HasPrefix(tok, "https://") {
			continue
		}
		// Only record paths that actually resolve inside baseDir (repoRoot).
		if key := canonicalDiffPathKey(tok, cwd, baseDir); key != "" && !filepath.IsAbs(key) {
			out[key] = true
		}
	}
	return out
}

func scoreClaudeTranscriptAgainstPane(jsonlPath, cwd, paneOutput string) int {
	lines, _, err := readJSONLTailLines(jsonlPath, 512<<10)
	if err != nil || len(lines) == 0 {
		return 0
	}
	score := 0
	checked := 0
	seenTokens := map[string]bool{}
	for i := len(lines) - 1; i >= 0 && checked < 40; i-- {
		var rec claudeRawRecord
		if json.Unmarshal([]byte(lines[i]), &rec) != nil || rec.IsMeta || len(rec.Message) == 0 {
			continue
		}
		if rec.Type != "user" && rec.Type != "assistant" {
			continue
		}
		var msg claudeRawMessage
		if json.Unmarshal(rec.Message, &msg) != nil || len(msg.Content) == 0 {
			continue
		}
		texts, tools := extractClaudeMessageContent(msg.Content, cwd)
		for _, text := range texts {
			anchor := transcriptAnchorSnippet(text)
			if anchor != "" {
				checked++
				if strings.Contains(paneOutput, anchor) {
					if rec.Type == "user" {
						score += 6
					} else {
						score += 4
					}
				} else {
					for _, tok := range distinctiveAnchorTokens(anchor) {
						if seenTokens[tok] {
							continue
						}
						seenTokens[tok] = true
						if strings.Contains(paneOutput, tok) {
							score += 2
						}
					}
				}
			}
		}
		for _, tool := range tools {
			if len(tool.Summary) >= 5 && strings.Contains(paneOutput, tool.Summary) {
				checked++
				score += 3
			}
		}
	}
	return score
}

func distinctiveAnchorTokens(s string) []string {
	var out []string
	for _, field := range strings.Fields(s) {
		trimmed := strings.Trim(field, "\"'`.,;:()[]{}<>")
		if len(trimmed) >= 8 {
			out = append(out, trimmed)
		}
		if len(out) >= 6 {
			break
		}
	}
	return out
}

func transcriptAnchorSnippet(text string) string {
	for _, line := range strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n") {
		line = strings.TrimSpace(line)
		if len(line) < 10 || strings.HasPrefix(line, "<") {
			continue
		}
		runes := 0
		for index := range line {
			if runes == 48 {
				return line[:index]
			}
			runes++
		}
		return line
	}
	return ""
}

func readJSONLTailLines(path string, maxBytes int64) ([]string, bool, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, false, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, false, err
	}
	truncated := false
	if info.Size() > maxBytes {
		if _, err := f.Seek(info.Size()-maxBytes, io.SeekStart); err != nil {
			return nil, false, err
		}
		truncated = true
	}
	data, err := io.ReadAll(io.LimitReader(f, maxBytes+1))
	if err != nil {
		return nil, false, err
	}
	if truncated {
		if nl := bytes.IndexByte(data, '\n'); nl >= 0 {
			data = data[nl+1:]
		}
	}
	var lines []string
	start := 0
	for start < len(data) {
		nl := bytes.IndexByte(data[start:], '\n')
		var rawLine []byte
		if nl < 0 {
			rawLine = data[start:]
			start = len(data)
		} else {
			rawLine = data[start : start+nl]
			start += nl + 1
		}
		rawLine = bytes.TrimSpace(rawLine)
		if len(rawLine) == 0 {
			continue
		}
		if len(rawLine) > maxClaudeJSONLLineBytes {
			truncated = true
			continue
		}
		lines = append(lines, string(rawLine))
	}
	return lines, truncated, nil
}

type claudeRawRecord struct {
	Type      string          `json:"type"`
	UUID      string          `json:"uuid"`
	Timestamp string          `json:"timestamp"`
	IsMeta    bool            `json:"isMeta"`
	Message   json.RawMessage `json:"message"`
}

type claudeRawMessage struct {
	ID      string          `json:"id"`
	Role    string          `json:"role"`
	Content json.RawMessage `json:"content"`
}

type claudeContentBlock struct {
	Type      string          `json:"type"`
	ID        string          `json:"id"`
	ToolUseID string          `json:"tool_use_id"`
	IsError   bool            `json:"is_error"`
	Text      string          `json:"text"`
	Name      string          `json:"name"`
	Input     json.RawMessage `json:"input"`
	Content   json.RawMessage `json:"content"`
}

// extractClaudeSessionDiffs splits a session's Claude edits into:
//   - pending: Edit/MultiEdit/Write tool calls with no tool_result yet (awaiting approval)
//   - applied: Edit/MultiEdit/Write tool calls whose tool_result succeeded
//   - touchedKeys: canonical path keys for every file edited in this session (including Bash)
func extractClaudeSessionDiffs(jsonlPath, cwd, baseDir string, sessionCreatedAt time.Time) (pending []sessionDiffFile, applied []sessionDiffFile, touchedKeys map[string]bool) {
	touchedKeys = map[string]bool{}
	lines, _, err := readJSONLTailLines(jsonlPath, maxClaudeJSONLScanBytes)
	if err != nil {
		return nil, nil, touchedKeys
	}

	type toolResultState struct {
		hasResult bool
		isError   bool
	}
	resultsByID := map[string]toolResultState{}

	type parsedLine struct {
		rec    claudeRawRecord
		blocks []claudeContentBlock
	}
	parsed := make([]parsedLine, 0, len(lines))
	for _, line := range lines {
		var rec claudeRawRecord
		if json.Unmarshal([]byte(line), &rec) != nil || len(rec.Message) == 0 {
			continue
		}
		if rec.Type != "user" && rec.Type != "assistant" {
			continue
		}
		var msg claudeRawMessage
		if json.Unmarshal(rec.Message, &msg) != nil || len(msg.Content) == 0 {
			continue
		}
		var blocks []claudeContentBlock
		if json.Unmarshal(msg.Content, &blocks) != nil {
			continue
		}
		if rec.Type == "user" {
			for _, b := range blocks {
				if b.Type == "tool_result" && b.ToolUseID != "" {
					resultsByID[b.ToolUseID] = toolResultState{hasResult: true, isError: b.IsError}
				}
			}
			continue
		}
		parsed = append(parsed, parsedLine{rec: rec, blocks: blocks})
	}

	minRecordTime := time.Time{}
	if !sessionCreatedAt.IsZero() {
		minRecordTime = sessionCreatedAt.Add(-5 * time.Second)
	}

	seenPending := map[string]bool{}
	seenApplied := map[string]bool{}

	for i := len(parsed) - 1; i >= 0; i-- {
		item := parsed[i]
		if !minRecordTime.IsZero() && item.rec.Timestamp != "" {
			if recTime := parseSessionTimestamp(item.rec.Timestamp); !recTime.IsZero() && recTime.Before(minRecordTime) {
				continue
			}
		}
		for j := len(item.blocks) - 1; j >= 0; j-- {
			b := item.blocks[j]
			if b.Type != "tool_use" {
				continue
			}
			res := resultsByID[b.ID]
			if res.hasResult && res.isError {
				continue
			}
			if b.Name == "Bash" {
				var bashInput struct {
					Command string `json:"command"`
				}
				if json.Unmarshal(b.Input, &bashInput) == nil && bashInput.Command != "" {
					for key := range extractPathsMentionedInShellCommand(bashInput.Command, cwd, baseDir) {
						touchedKeys[key] = true
					}
				}
				continue
			}
			diffs := diffFilesFromClaudeTool(b.Name, b.Input, cwd)
			if len(diffs) == 0 {
				continue
			}
			isPending := b.ID != "" && !res.hasResult
			for _, d := range diffs {
				key := canonicalDiffPathKey(d.Path, cwd, baseDir)
				touchedKeys[key] = true
				if isPending {
					if !seenPending[key] && len(pending) < 20 {
						seenPending[key] = true
						pending = append(pending, d)
					}
				} else {
					if !seenApplied[key] && len(applied) < 20 {
						seenApplied[key] = true
						applied = append(applied, d)
					}
				}
			}
		}
	}
	return pending, applied, touchedKeys
}

func diffFilesFromClaudeTool(name string, rawInput json.RawMessage, cwd string) []sessionDiffFile {
	switch name {
	case "Edit":
		var input struct {
			FilePath  string `json:"file_path"`
			OldString string `json:"old_string"`
			NewString string `json:"new_string"`
		}
		if json.Unmarshal(rawInput, &input) != nil || input.FilePath == "" {
			return nil
		}
		displayPath := displayRelativePath(input.FilePath, cwd)
		unified, adds, dels := buildUnifiedDiff(displayPath, input.OldString, input.NewString)
		if unified == "" {
			return nil
		}
		return []sessionDiffFile{{
			Path:        displayPath,
			Status:      "modified",
			Additions:   adds,
			Deletions:   dels,
			Source:      "claude",
			UnifiedDiff: unified,
		}}
	case "MultiEdit":
		var input struct {
			FilePath string `json:"file_path"`
			Edits    []struct {
				OldString string `json:"old_string"`
				NewString string `json:"new_string"`
			} `json:"edits"`
		}
		if json.Unmarshal(rawInput, &input) != nil || input.FilePath == "" || len(input.Edits) == 0 {
			return nil
		}
		displayPath := displayRelativePath(input.FilePath, cwd)
		var chunks []string
		totalAdds, totalDels := 0, 0
		chunks = append(chunks, fmt.Sprintf("--- a/%s\n+++ b/%s", displayPath, displayPath))
		for _, edit := range input.Edits {
			hunk, adds, dels := buildUnifiedHunk(edit.OldString, edit.NewString)
			if hunk != "" {
				chunks = append(chunks, hunk)
				totalAdds += adds
				totalDels += dels
			}
		}
		if totalAdds == 0 && totalDels == 0 {
			return nil
		}
		return []sessionDiffFile{{
			Path:        displayPath,
			Status:      "modified",
			Additions:   totalAdds,
			Deletions:   totalDels,
			Source:      "claude",
			UnifiedDiff: strings.Join(chunks, "\n"),
		}}
	case "Write":
		var input struct {
			FilePath string `json:"file_path"`
			Content  string `json:"content"`
		}
		if json.Unmarshal(rawInput, &input) != nil || input.FilePath == "" {
			return nil
		}
		displayPath := displayRelativePath(input.FilePath, cwd)
		unified, adds, dels := buildUnifiedDiff(displayPath, "", input.Content)
		if unified == "" {
			return nil
		}
		return []sessionDiffFile{{
			Path:        displayPath,
			Status:      "added",
			Additions:   adds,
			Deletions:   dels,
			Source:      "claude",
			UnifiedDiff: unified,
		}}
	default:
		return nil
	}
}

func displayRelativePath(path, cwd string) string {
	if cwd == "" || !filepath.IsAbs(path) {
		return path
	}
	if rel, err := filepath.Rel(cwd, path); err == nil && !strings.HasPrefix(rel, "..") {
		return rel
	}
	if strings.HasPrefix(cwd, "/private/") {
		unprefixedCwd := strings.TrimPrefix(cwd, "/private")
		if rel, err := filepath.Rel(unprefixedCwd, path); err == nil && !strings.HasPrefix(rel, "..") {
			return rel
		}
	}
	if resolvedPath, err := filepath.EvalSymlinks(path); err == nil {
		if rel, err := filepath.Rel(cwd, resolvedPath); err == nil && !strings.HasPrefix(rel, "..") {
			return rel
		}
	}
	return path
}

func buildUnifiedDiff(path, oldText, newText string) (string, int, int) {
	hunk, adds, dels := buildUnifiedHunk(oldText, newText)
	if hunk == "" {
		return "", 0, 0
	}
	oldHeader := "a/" + path
	newHeader := "b/" + path
	if oldText == "" {
		oldHeader = "/dev/null"
	}
	if newText == "" {
		newHeader = "/dev/null"
	}
	return fmt.Sprintf("--- %s\n+++ %s\n%s", oldHeader, newHeader, hunk), adds, dels
}

func splitDiffLines(text string) []string {
	if text == "" {
		return nil
	}
	normalized := strings.ReplaceAll(text, "\r\n", "\n")
	lines := strings.Split(normalized, "\n")
	if len(lines) > 0 && lines[len(lines)-1] == "" {
		lines = lines[:len(lines)-1]
	}
	return lines
}

func buildUnifiedHunk(oldText, newText string) (string, int, int) {
	oldLines := splitDiffLines(oldText)
	newLines := splitDiffLines(newText)
	if len(oldLines) == 0 && len(newLines) == 0 {
		return "", 0, 0
	}

	prefix := 0
	for prefix < len(oldLines) && prefix < len(newLines) && oldLines[prefix] == newLines[prefix] {
		prefix++
	}
	suffix := 0
	for suffix < len(oldLines)-prefix && suffix < len(newLines)-prefix &&
		oldLines[len(oldLines)-1-suffix] == newLines[len(newLines)-1-suffix] {
		suffix++
	}
	if prefix == len(oldLines) && prefix == len(newLines) {
		return "", 0, 0
	}

	const contextLines = 3
	ctxBefore := min(prefix, contextLines)
	ctxAfter := min(suffix, contextLines)

	oldMid := oldLines[prefix : len(oldLines)-suffix]
	newMid := newLines[prefix : len(newLines)-suffix]

	type diffOp struct {
		kind byte // ' ', '-', '+'
		line string
	}
	var ops []diffOp
	for _, l := range oldLines[prefix-ctxBefore : prefix] {
		ops = append(ops, diffOp{' ', l})
	}

	additions := 0
	deletions := 0
	m, n := len(oldMid), len(newMid)
	if m > 0 && n > 0 && m <= 120_000 && n <= 120_000 && m*n <= 120_000 {
		dp := make([][]int, m+1)
		for i := range dp {
			dp[i] = make([]int, n+1)
		}
		for i := m - 1; i >= 0; i-- {
			for j := n - 1; j >= 0; j-- {
				if oldMid[i] == newMid[j] {
					dp[i][j] = dp[i+1][j+1] + 1
				} else if dp[i+1][j] >= dp[i][j+1] {
					dp[i][j] = dp[i+1][j]
				} else {
					dp[i][j] = dp[i][j+1]
				}
			}
		}
		i, j := 0, 0
		for i < m && j < n {
			if oldMid[i] == newMid[j] {
				ops = append(ops, diffOp{' ', oldMid[i]})
				i++
				j++
			} else if dp[i+1][j] >= dp[i][j+1] {
				ops = append(ops, diffOp{'-', oldMid[i]})
				deletions++
				i++
			} else {
				ops = append(ops, diffOp{'+', newMid[j]})
				additions++
				j++
			}
		}
		for ; i < m; i++ {
			ops = append(ops, diffOp{'-', oldMid[i]})
			deletions++
		}
		for ; j < n; j++ {
			ops = append(ops, diffOp{'+', newMid[j]})
			additions++
		}
	} else {
		for _, l := range oldMid {
			ops = append(ops, diffOp{'-', l})
			deletions++
		}
		for _, l := range newMid {
			ops = append(ops, diffOp{'+', l})
			additions++
		}
	}

	for _, l := range oldLines[len(oldLines)-suffix : len(oldLines)-suffix+ctxAfter] {
		ops = append(ops, diffOp{' ', l})
	}

	oldStart := prefix - ctxBefore + 1
	newStart := prefix - ctxBefore + 1
	oldCount := ctxBefore + len(oldMid) + ctxAfter
	newCount := ctxBefore + len(newMid) + ctxAfter
	if oldCount == 0 {
		oldStart = 0
	}
	if newCount == 0 {
		newStart = 0
	}

	var b strings.Builder
	fmt.Fprintf(&b, "@@ -%d,%d +%d,%d @@", oldStart, oldCount, newStart, newCount)
	for _, op := range ops {
		b.WriteByte('\n')
		b.WriteByte(op.kind)
		b.WriteString(op.line)
	}
	return b.String(), additions, deletions
}

func truncateUTF8LinesWithSuffix(s string, maxBytes int, suffix string) string {
	if len(s) <= maxBytes {
		return s
	}
	cut := s[:maxBytes]
	if nl := strings.LastIndexByte(cut, '\n'); nl > 0 {
		cut = cut[:nl]
	}
	return strings.ToValidUTF8(cut, "") + suffix
}

func truncateUTF8Lines(s string, maxBytes int) string {
	return truncateUTF8LinesWithSuffix(s, maxBytes, "\n... [diff truncated]")
}
