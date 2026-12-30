package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const (
	worktreeStatusActive    = "active"
	worktreeStatusMerged    = "merged"
	worktreeStatusDiscarded = "discarded"
	worktreeStatusHandedOff = "handed_off"

	defaultWorktreeBasePort = 3100
	worktreePortStride      = 10
)

type ManagedWorktree struct {
	ID              string   `json:"id"`
	RepoRoot        string   `json:"repoRoot"`
	RepoHash        string   `json:"repoHash"`
	BaseBranch      string   `json:"baseBranch,omitempty"`
	BaseCommit      string   `json:"baseCommit,omitempty"`
	Branch          string   `json:"branch"`
	Path            string   `json:"path"`
	Role            string   `json:"role,omitempty"`
	RunID           string   `json:"runId,omitempty"`
	NodeID          string   `json:"nodeId,omitempty"`
	SessionID       string   `json:"sessionId,omitempty"`
	SlotIndex       int      `json:"slotIndex"`
	Port            int      `json:"port"`
	Status          string   `json:"status"`
	BootstrapStatus string   `json:"bootstrapStatus,omitempty"` // "ready" | "running" | "failed"
	BootstrapError  string   `json:"bootstrapError,omitempty"`
	ConflictFiles   []string `json:"conflictFiles,omitempty"`
	CreatedAt       string   `json:"createdAt"`
	UpdatedAt       string   `json:"updatedAt"`
}

type worktreeProjectConfig struct {
	CopyFiles    []string `json:"copyFiles,omitempty"`
	SymlinkDirs  []string `json:"symlinkDirs,omitempty"`
	BasePort     int      `json:"basePort,omitempty"`
	SetupCommand string   `json:"setupCommand,omitempty"`
}

type CreateWorktreeRequest struct {
	Cwd        string `json:"cwd"`
	BaseRef    string `json:"baseRef,omitempty"`
	Role       string `json:"role,omitempty"`
	BranchName string `json:"branchName,omitempty"`
	RunID      string `json:"runId,omitempty"`
	NodeID     string `json:"nodeId,omitempty"`
}

type DetachWorktreeRequest struct {
	Cwd             string `json:"cwd"`
	Role            string `json:"role,omitempty"`
	SessionID       string `json:"sessionId,omitempty"`
	SpawnPreset     string `json:"spawnPreset,omitempty"`
	TargetTitle     string `json:"targetTitle,omitempty"`
	KeepMainChanges bool   `json:"keepMainChanges,omitempty"`
}

type MergeWorktreeRequest struct {
	Mode          string `json:"mode"` // "squash_apply" | "keep_branch" | "discard"
	CommitMessage string `json:"commitMessage,omitempty"`
	Cleanup       *bool  `json:"cleanup,omitempty"`
}

func (b *sessionBus) loadPersistedWorktrees(stateDir string) {
	if stateDir == "" {
		return
	}
	raw, err := os.ReadFile(filepath.Join(stateDir, "worktrees", "index.json"))
	if err != nil {
		return
	}
	var list []*ManagedWorktree
	if err := json.Unmarshal(raw, &list); err != nil {
		return
	}
	for _, wt := range list {
		if wt != nil && wt.ID != "" {
			b.worktrees[wt.ID] = wt
		}
	}
}

func (b *sessionBus) persistWorktreesLocked() {
	if b.stateDir == "" {
		return
	}
	dir := filepath.Join(b.stateDir, "worktrees")
	if os.MkdirAll(dir, 0o700) != nil {
		return
	}
	list := make([]*ManagedWorktree, 0, len(b.worktrees))
	for _, wt := range b.worktrees {
		list = append(list, wt)
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].CreatedAt > list[j].CreatedAt
	})
	_ = atomicJSON(filepath.Join(dir, "index.json"), list)
}

func (h *Host) worktreesBaseDir() string {
	// Production App layout: ~/Library/Application Support/Tentacle/Host -> sibling Worktrees/
	if filepath.Base(h.dir) == "Host" && filepath.Base(filepath.Dir(h.dir)) == "Tentacle" {
		return filepath.Join(filepath.Dir(h.dir), "Worktrees")
	}
	// Isolated / test state-dir stays hermetically contained inside h.dir.
	return filepath.Join(h.dir, "worktrees", "checkouts")
}

func (h *Host) getWorktreeSnapshot(id string) *ManagedWorktree {
	if h.bus == nil || id == "" {
		return nil
	}
	h.bus.mu.Lock()
	defer h.bus.mu.Unlock()
	wt := h.bus.worktrees[id]
	if wt == nil {
		return nil
	}
	cp := *wt
	cp.ConflictFiles = append([]string(nil), wt.ConflictFiles...)
	return &cp
}

func (h *Host) attachSessionToWorktree(worktreeID, sessionID string) {
	if h.bus == nil || worktreeID == "" || sessionID == "" {
		return
	}
	h.bus.mu.Lock()
	if wt := h.bus.worktrees[worktreeID]; wt != nil {
		wt.SessionID = sessionID
		wt.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
		h.bus.persistWorktreesLocked()
	}
	h.bus.mu.Unlock()
}

func sanitizeSlug(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' {
			b.WriteRune(r)
		} else if r == '_' || r == ' ' || r == '/' {
			b.WriteByte('-')
		}
		if b.Len() >= 24 {
			break
		}
	}
	out := strings.Trim(b.String(), "-")
	if out == "" {
		return "agent"
	}
	return out
}

func readWorktreeProjectConfig(repoRoot string) worktreeProjectConfig {
	cfg := worktreeProjectConfig{
		CopyFiles: []string{".env.local"},
		BasePort:  defaultWorktreeBasePort,
	}
	raw, err := os.ReadFile(filepath.Join(repoRoot, ".tentacle", "worktree.json"))
	if err != nil {
		return cfg
	}
	var parsed worktreeProjectConfig
	if json.Unmarshal(raw, &parsed) != nil {
		return cfg
	}
	if parsed.BasePort >= 1024 && parsed.BasePort <= 60000 {
		cfg.BasePort = parsed.BasePort
	}
	if len(parsed.CopyFiles) > 0 {
		cfg.CopyFiles = parsed.CopyFiles
	}
	cfg.SymlinkDirs = parsed.SymlinkDirs
	cfg.SetupCommand = strings.TrimSpace(parsed.SetupCommand)
	return cfg
}

func (h *Host) allocateWorktreeSlotAndPort(basePort int) (int, int) {
	if basePort < 1024 || basePort > 60000 {
		basePort = defaultWorktreeBasePort
	}
	usedSlots := map[int]bool{}
	usedPorts := map[int]bool{}
	if h.bus != nil {
		h.bus.mu.Lock()
		for _, wt := range h.bus.worktrees {
			if wt.Status == worktreeStatusActive {
				usedSlots[wt.SlotIndex] = true
				usedPorts[wt.Port] = true
			}
		}
		h.bus.mu.Unlock()
	}
	slot := 1
	for usedSlots[slot] {
		slot++
	}
	port := basePort + (slot-1)*worktreePortStride
	for tries := 0; tries < 100; tries++ {
		if !usedPorts[port] && isTCPPortAvailable(port) {
			return slot, port
		}
		port += worktreePortStride
		if port > 65000 {
			port = basePort + tries + 1
		}
	}
	return slot, basePort + (slot-1)*worktreePortStride
}

func isTCPPortAvailable(port int) bool {
	ln, err := net.Listen("tcp", fmt.Sprintf("127.0.0.1:%d", port))
	if err != nil {
		return false
	}
	_ = ln.Close()
	return true
}

func isSafeRelativePath(repoRoot, rel string) (string, bool) {
	cleaned := filepath.Clean(strings.TrimSpace(rel))
	if cleaned == "" || cleaned == "." || filepath.IsAbs(cleaned) || strings.HasPrefix(cleaned, "..") {
		return "", false
	}
	full := filepath.Join(repoRoot, cleaned)
	relCheck, err := filepath.Rel(repoRoot, full)
	if err != nil || strings.HasPrefix(relCheck, "..") {
		return "", false
	}
	return cleaned, true
}

func copyFileSafe(src, dst string) error {
	info, err := os.Stat(src)
	if err != nil || info.IsDir() {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(dst), 0o755); err != nil {
		return err
	}
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, info.Mode()&0o777)
	if err != nil {
		return err
	}
	defer out.Close()
	_, err = io.Copy(out, io.LimitReader(in, 32<<20))
	return err
}

func (h *Host) createWorktree(ctx context.Context, req CreateWorktreeRequest) (ManagedWorktree, error) {
	if h.bus == nil {
		return ManagedWorktree{}, errors.New("session bus unavailable")
	}
	cwd := strings.TrimSpace(req.Cwd)
	if cwd == "" || !filepath.IsAbs(cwd) {
		return ManagedWorktree{}, errors.New("absolute cwd is required")
	}
	repoRoot := resolveGitRepoRoot(ctx, cwd)
	if repoRoot == "" {
		return ManagedWorktree{}, errors.New("cwd is not inside a git repository")
	}
	if resolved, err := filepath.EvalSymlinks(repoRoot); err == nil {
		repoRoot = resolved
	}

	baseBranch := resolveGitBranch(repoRoot)
	baseRef := strings.TrimSpace(req.BaseRef)
	if baseRef == "" {
		baseRef = "HEAD"
	}
	commitOut, err := exec.CommandContext(ctx, "git", "-C", repoRoot, "rev-parse", baseRef).Output()
	if err != nil {
		return ManagedWorktree{}, fmt.Errorf("resolve git baseRef %q: %w", baseRef, err)
	}
	baseCommit := strings.TrimSpace(string(commitOut))

	id := "wt_" + strings.ReplaceAll(newID(), "-", "")[:12]
	shortID := id[len(id)-6:]
	roleSlug := sanitizeSlug(req.Role)
	branch := strings.TrimSpace(req.BranchName)
	if branch == "" {
		branch = fmt.Sprintf("tentacle/%s-%s", roleSlug, shortID)
	}

	sum := sha256.Sum256([]byte(repoRoot))
	repoHash := hex.EncodeToString(sum[:])[:12]
	repoBase := sanitizeSlug(filepath.Base(repoRoot))
	wtPath := filepath.Join(h.worktreesBaseDir(), fmt.Sprintf("%s-%s", repoBase, repoHash), fmt.Sprintf("%s-%s", roleSlug, shortID))
	if err := os.MkdirAll(filepath.Dir(wtPath), 0o700); err != nil {
		return ManagedWorktree{}, err
	}

	cmd := exec.CommandContext(ctx, "git", "-C", repoRoot, "worktree", "add", "-b", branch, wtPath, baseCommit)
	if out, err := cmd.CombinedOutput(); err != nil {
		return ManagedWorktree{}, fmt.Errorf("git worktree add failed: %s (%w)", strings.TrimSpace(string(out)), err)
	}

	cfg := readWorktreeProjectConfig(repoRoot)
	slot, port := h.allocateWorktreeSlotAndPort(cfg.BasePort)
	now := time.Now().UTC().Format(time.RFC3339Nano)

	wt := &ManagedWorktree{
		ID:              id,
		RepoRoot:        repoRoot,
		RepoHash:        repoHash,
		BaseBranch:      baseBranch,
		BaseCommit:      baseCommit,
		Branch:          branch,
		Path:            wtPath,
		Role:            roleSlug,
		RunID:           req.RunID,
		NodeID:          req.NodeID,
		SlotIndex:       slot,
		Port:            port,
		Status:          worktreeStatusActive,
		BootstrapStatus: "ready",
		CreatedAt:       now,
		UpdatedAt:       now,
	}

	// Copy configured ignored files & create symlinks safely.
	for _, rel := range cfg.CopyFiles {
		safeRel, ok := isSafeRelativePath(repoRoot, rel)
		if !ok {
			continue
		}
		src := filepath.Join(repoRoot, safeRel)
		dst := filepath.Join(wtPath, safeRel)
		if _, err := os.Stat(src); err == nil {
			_ = copyFileSafe(src, dst)
		}
	}
	for _, rel := range cfg.SymlinkDirs {
		safeRel, ok := isSafeRelativePath(repoRoot, rel)
		if !ok {
			continue
		}
		src := filepath.Join(repoRoot, safeRel)
		dst := filepath.Join(wtPath, safeRel)
		if info, err := os.Stat(src); err == nil && info.IsDir() {
			_ = os.MkdirAll(filepath.Dir(dst), 0o755)
			_ = os.Remove(dst)
			_ = os.Symlink(src, dst)
		}
	}

	if cfg.SetupCommand != "" {
		wt.BootstrapStatus = "running"
	}

	h.bus.mu.Lock()
	h.bus.worktrees[wt.ID] = wt
	h.bus.persistWorktreesLocked()
	snap := *wt
	h.bus.mu.Unlock()

	if cfg.SetupCommand != "" {
		go h.runWorktreeBootstrapSetup(snap.ID, snap.Path, snap.SlotIndex, snap.Port, cfg.SetupCommand)
	}

	h.publishBusEvent(BusEvent{
		Type:    "worktree.created",
		Payload: snap,
	})
	return snap, nil
}

func (h *Host) runWorktreeBootstrapSetup(wtID, wtPath string, slot, port int, setupCmd string) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, h.shell, "-l", "-c", setupCmd)
	cmd.Dir = wtPath
	cmd.Env = append(os.Environ(),
		fmt.Sprintf("TENTACLE_WORKTREE_ID=%s", wtID),
		fmt.Sprintf("TENTACLE_WORKTREE_INDEX=%d", slot),
		fmt.Sprintf("TENTACLE_PORT=%d", port),
	)
	out, err := cmd.CombinedOutput()

	h.bus.mu.Lock()
	wt := h.bus.worktrees[wtID]
	var snap ManagedWorktree
	if wt != nil {
		if err != nil {
			wt.BootstrapStatus = "failed"
			wt.BootstrapError = clampSnippet(string(out)+" ("+err.Error()+")", 500)
		} else {
			wt.BootstrapStatus = "ready"
			wt.BootstrapError = ""
		}
		wt.UpdatedAt = time.Now().UTC().Format(time.RFC3339Nano)
		h.bus.persistWorktreesLocked()
		snap = *wt
	}
	h.bus.mu.Unlock()
	if snap.ID != "" {
		h.publishBusEvent(BusEvent{Type: "worktree.updated", Payload: snap})
	}
}

func listDirtyFilesInDir(ctx context.Context, dir string) []string {
	out, err := exec.CommandContext(ctx, "git", "-C", dir, "status", "--porcelain").Output()
	if err != nil {
		return nil
	}
	var files []string
	for _, line := range strings.Split(string(out), "\n") {
		if len(line) < 4 {
			continue
		}
		p := strings.TrimSpace(line[3:])
		if idx := strings.Index(p, " -> "); idx >= 0 {
			p = strings.TrimSpace(p[idx+4:])
		}
		p = strings.Trim(p, `"`)
		if p != "" {
			files = append(files, p)
		}
	}
	return files
}

func (h *Host) listWorktrees(ctx context.Context, repoRoot, runID string, activeOnly bool) []ManagedWorktree {
	if h.bus == nil {
		return []ManagedWorktree{}
	}
	h.bus.mu.Lock()
	all := make([]ManagedWorktree, 0, len(h.bus.worktrees))
	for _, wt := range h.bus.worktrees {
		if activeOnly && wt.Status != worktreeStatusActive {
			continue
		}
		if repoRoot != "" && wt.RepoRoot != repoRoot {
			continue
		}
		if runID != "" && wt.RunID != runID {
			continue
		}
		cp := *wt
		all = append(all, cp)
	}
	h.bus.mu.Unlock()

	// Detect potential file-level merge conflicts across active worktrees sharing a repo.
	byRepo := map[string][]int{}
	for i := range all {
		if all[i].Status == worktreeStatusActive {
			byRepo[all[i].RepoRoot] = append(byRepo[all[i].RepoRoot], i)
		}
	}
	for _, indices := range byRepo {
		if len(indices) < 2 {
			continue
		}
		fileOwners := map[string][]int{}
		for _, idx := range indices {
			files := listDirtyFilesInDir(ctx, all[idx].Path)
			for _, f := range files {
				fileOwners[f] = append(fileOwners[f], idx)
			}
		}
		for f, owners := range fileOwners {
			if len(owners) > 1 {
				for _, idx := range owners {
					all[idx].ConflictFiles = append(all[idx].ConflictFiles, f)
				}
			}
		}
		for _, idx := range indices {
			sort.Strings(all[idx].ConflictFiles)
		}
	}

	sort.Slice(all, func(i, j int) bool {
		return all[i].CreatedAt > all[j].CreatedAt
	})
	return all
}

func (h *Host) collectWorktreeDiff(ctx context.Context, wt ManagedWorktree) (sessionDiffResponse, error) {
	if _, err := os.Stat(wt.Path); err != nil {
		return sessionDiffResponse{}, fmt.Errorf("worktree directory unavailable: %w", err)
	}
	base := wt.BaseCommit
	if base == "" {
		base = "HEAD"
	}
	// Diff tracked changes from baseCommit to current working tree.
	diffOut, err := exec.CommandContext(ctx, "git", "-C", wt.Path, "diff", base).Output()
	if err != nil {
		return sessionDiffResponse{}, fmt.Errorf("git diff failed: %w", err)
	}
	numstatOut, _ := exec.CommandContext(ctx, "git", "-C", wt.Path, "diff", "--numstat", base).Output()
	nameStatusOut, _ := exec.CommandContext(ctx, "git", "-C", wt.Path, "diff", "--name-status", base).Output()

	statusByPath := map[string]string{}
	for _, line := range strings.Split(strings.TrimSpace(string(nameStatusOut)), "\n") {
		fields := strings.Split(line, "\t")
		if len(fields) >= 2 {
			statusByPath[fields[len(fields)-1]] = fields[0]
		}
	}
	statsByPath := map[string][2]int{}
	for _, line := range strings.Split(strings.TrimSpace(string(numstatOut)), "\n") {
		fields := strings.Split(line, "\t")
		if len(fields) >= 3 {
			var add, del int
			fmt.Sscanf(fields[0], "%d", &add)
			fmt.Sscanf(fields[1], "%d", &del)
			statsByPath[fields[2]] = [2]int{add, del}
		}
	}

	patchByPath := splitUnifiedDiffByFile(string(diffOut))
	var files []sessionDiffFile
	var totalAdd, totalDel int

	seen := map[string]bool{}
	for p, st := range statsByPath {
		seen[p] = true
		totalAdd += st[0]
		totalDel += st[1]
		kind := statusByPath[p]
		if kind == "" {
			kind = "M"
		}
		files = append(files, sessionDiffFile{
			Path:        p,
			Status:      kind,
			Additions:   st[0],
			Deletions:   st[1],
			Source:      "worktree",
			UnifiedDiff: patchByPath[p],
		})
	}

	// Include untracked files up to safety limit.
	untrackedOut, _ := exec.CommandContext(ctx, "git", "-C", wt.Path, "ls-files", "--others", "--exclude-standard").Output()
	untrackedCount := 0
	for _, p := range strings.Split(strings.TrimSpace(string(untrackedOut)), "\n") {
		p = strings.TrimSpace(p)
		if p == "" || seen[p] {
			continue
		}
		untrackedCount++
		if untrackedCount > maxUntrackedDiffFiles {
			break
		}
		full := filepath.Join(wt.Path, p)
		raw, err := os.ReadFile(full)
		if err != nil || len(raw) > maxUntrackedFileBytes || bytes.IndexByte(raw, 0) >= 0 {
			continue
		}
		lines := strings.Split(string(raw), "\n")
		var ub strings.Builder
		ub.WriteString(fmt.Sprintf("diff --git a/%s b/%s\nnew file mode 100644\n--- /dev/null\n+++ b/%s\n@@ -0,0 +1,%d @@\n", p, p, p, len(lines)))
		for _, l := range lines {
			ub.WriteString("+" + l + "\n")
		}
		totalAdd += len(lines)
		files = append(files, sessionDiffFile{
			Path:        p,
			Status:      "A",
			Additions:   len(lines),
			Deletions:   0,
			Source:      "worktree",
			UnifiedDiff: ub.String(),
		})
	}

	sort.Slice(files, func(i, j int) bool { return files[i].Path < files[j].Path })
	return sessionDiffResponse{
		Source: "worktree",
		Summary: diffSummary{
			Files:     len(files),
			Additions: totalAdd,
			Deletions: totalDel,
		},
		Files: files,
	}, nil
}

func splitUnifiedDiffByFile(raw string) map[string]string {
	out := map[string]string{}
	if strings.TrimSpace(raw) == "" {
		return out
	}
	parts := strings.Split(raw, "\ndiff --git ")
	for i, part := range parts {
		chunk := part
		if i > 0 {
			chunk = "diff --git " + chunk
		}
		if !strings.HasPrefix(chunk, "diff --git ") {
			continue
		}
		firstLine := strings.SplitN(chunk, "\n", 2)[0]
		fields := strings.Fields(firstLine)
		if len(fields) >= 4 {
			p := strings.TrimPrefix(fields[3], "b/")
			out[p] = chunk
		}
	}
	return out
}

func (h *Host) exportDirFullPatch(ctx context.Context, dir, baseCommit string) ([]byte, []string, error) {
	if baseCommit == "" {
		baseCommit = "HEAD"
	}
	patch, err := exec.CommandContext(ctx, "git", "-C", dir, "diff", "--binary", baseCommit).Output()
	if err != nil {
		return nil, nil, err
	}
	untrackedOut, _ := exec.CommandContext(ctx, "git", "-C", dir, "ls-files", "--others", "--exclude-standard").Output()
	var untracked []string
	for _, line := range strings.Split(strings.TrimSpace(string(untrackedOut)), "\n") {
		if trimmed := strings.TrimSpace(line); trimmed != "" {
			untracked = append(untracked, trimmed)
		}
	}
	return patch, untracked, nil
}

func applyPatchAndUntracked(ctx context.Context, srcDir, dstDir string, patch []byte, untracked []string) error {
	if len(bytes.TrimSpace(patch)) > 0 {
		check := exec.CommandContext(ctx, "git", "-C", dstDir, "apply", "--check", "--3way")
		check.Stdin = bytes.NewReader(patch)
		if out, err := check.CombinedOutput(); err != nil {
			return fmt.Errorf("patch conflict on target repo: %s", strings.TrimSpace(string(out)))
		}
		apply := exec.CommandContext(ctx, "git", "-C", dstDir, "apply", "--3way")
		apply.Stdin = bytes.NewReader(patch)
		if out, err := apply.CombinedOutput(); err != nil {
			return fmt.Errorf("git apply failed: %s", strings.TrimSpace(string(out)))
		}
	}
	for _, rel := range untracked {
		safeRel, ok := isSafeRelativePath(srcDir, rel)
		if !ok {
			continue
		}
		if err := copyFileSafe(filepath.Join(srcDir, safeRel), filepath.Join(dstDir, safeRel)); err != nil {
			return fmt.Errorf("copy untracked %s: %w", safeRel, err)
		}
	}
	return nil
}

func (h *Host) mergeWorktree(ctx context.Context, id string, req MergeWorktreeRequest) (ManagedWorktree, error) {
	wt := h.getWorktreeSnapshot(id)
	if wt == nil {
		return ManagedWorktree{}, errors.New("worktree not found")
	}
	mode := strings.ToLower(strings.TrimSpace(req.Mode))
	if mode == "" {
		mode = "squash_apply"
	}
	cleanup := true
	if req.Cleanup != nil {
		cleanup = *req.Cleanup
	}

	switch mode {
	case "squash_apply":
		patch, untracked, err := h.exportDirFullPatch(ctx, wt.Path, wt.BaseCommit)
		if err != nil {
			return ManagedWorktree{}, err
		}
		if err := applyPatchAndUntracked(ctx, wt.Path, wt.RepoRoot, patch, untracked); err != nil {
			return ManagedWorktree{}, err
		}
		if cleanup {
			_ = h.removeWorktreeCheckout(ctx, wt.RepoRoot, wt.Path, wt.Branch, true)
		}
		return h.setWorktreeStatus(id, worktreeStatusMerged), nil

	case "keep_branch":
		// Stage and commit any uncommitted work inside the worktree branch so it is preserved cleanly.
		if dirty := listDirtyFilesInDir(ctx, wt.Path); len(dirty) > 0 {
			_ = exec.CommandContext(ctx, "git", "-C", wt.Path, "add", "-A").Run()
			msg := strings.TrimSpace(req.CommitMessage)
			if msg == "" {
				msg = fmt.Sprintf("Tentacle worktree snapshot (%s)", wt.Branch)
			}
			_ = exec.CommandContext(ctx, "git", "-C", wt.Path, "commit", "-m", msg).Run()
		}
		if cleanup {
			_ = h.removeWorktreeCheckout(ctx, wt.RepoRoot, wt.Path, wt.Branch, false)
		}
		return h.setWorktreeStatus(id, worktreeStatusMerged), nil

	case "discard":
		_ = h.removeWorktreeCheckout(ctx, wt.RepoRoot, wt.Path, wt.Branch, true)
		return h.setWorktreeStatus(id, worktreeStatusDiscarded), nil

	default:
		return ManagedWorktree{}, errors.New("mode must be squash_apply, keep_branch, or discard")
	}
}

func (h *Host) detachToWorktree(ctx context.Context, req DetachWorktreeRequest) (ManagedWorktree, *Session, error) {
	cwd := strings.TrimSpace(req.Cwd)
	if cwd == "" && req.SessionID != "" {
		h.mu.Lock()
		if s := h.db.Sessions[req.SessionID]; s != nil {
			cwd = s.Cwd
		}
		h.mu.Unlock()
	}
	if cwd == "" || !filepath.IsAbs(cwd) {
		return ManagedWorktree{}, nil, errors.New("absolute cwd or valid sessionId required")
	}
	repoRoot := resolveGitRepoRoot(ctx, cwd)
	if repoRoot == "" {
		return ManagedWorktree{}, nil, errors.New("cwd is not inside a git repository")
	}

	// Capture main working tree dirty state before creating the worktree.
	patch, untracked, err := h.exportDirFullPatch(ctx, repoRoot, "HEAD")
	if err != nil {
		return ManagedWorktree{}, nil, err
	}

	wt, err := h.createWorktree(ctx, CreateWorktreeRequest{
		Cwd:  repoRoot,
		Role: req.Role,
	})
	if err != nil {
		return ManagedWorktree{}, nil, err
	}

	if err := applyPatchAndUntracked(ctx, repoRoot, wt.Path, patch, untracked); err != nil {
		_ = h.removeWorktreeCheckout(ctx, wt.RepoRoot, wt.Path, wt.Branch, true)
		h.setWorktreeStatus(wt.ID, worktreeStatusDiscarded)
		return ManagedWorktree{}, nil, err
	}

	// Clean main working tree only after the patch is safely applied to the worktree.
	if !req.KeepMainChanges {
		if len(bytes.TrimSpace(patch)) > 0 {
			_ = exec.CommandContext(ctx, "git", "-C", repoRoot, "reset", "--hard", "HEAD").Run()
		}
		for _, rel := range untracked {
			if safeRel, ok := isSafeRelativePath(repoRoot, rel); ok {
				_ = os.Remove(filepath.Join(repoRoot, safeRel))
			}
		}
	}

	var spawned *Session
	if strings.TrimSpace(req.SpawnPreset) != "" {
		wsID := ""
		if req.SessionID != "" {
			wsID = h.sessionWorkspaceID(req.SessionID)
		}
		title := strings.TrimSpace(req.TargetTitle)
		if title == "" {
			title = fmt.Sprintf("%s · %s", normalizePresetName(req.SpawnPreset), wt.Branch)
		}
		cmd := h.buildPresetLaunchCommandWithOptions(PresetLaunchOptions{
			Preset:            req.SpawnPreset,
			PermissionProfile: permissionProfileWorktreeAuto,
			EnableMCP:         h.relaySettings().Policy != relayPolicyOff,
		})
		sess, spawnErr := h.spawnManagedSession(managedSessionSpec{
			WorkspaceID:       wsID,
			Title:             title,
			Cwd:               wt.Path,
			Command:           cmd,
			WorktreeID:        wt.ID,
			PermissionProfile: permissionProfileWorktreeAuto,
		})
		if spawnErr == nil {
			spawned = &sess
			wt = *h.getWorktreeSnapshot(wt.ID)
		}
	}
	return wt, spawned, nil
}

func (h *Host) handoffWorktreeToMain(ctx context.Context, id string, cleanup bool) (ManagedWorktree, error) {
	wt := h.getWorktreeSnapshot(id)
	if wt == nil {
		return ManagedWorktree{}, errors.New("worktree not found")
	}
	if mainDirty := listDirtyFilesInDir(ctx, wt.RepoRoot); len(mainDirty) > 0 {
		return ManagedWorktree{}, fmt.Errorf("main working tree has uncommitted changes (%d files); commit or stash first", len(mainDirty))
	}
	patch, untracked, err := h.exportDirFullPatch(ctx, wt.Path, wt.BaseCommit)
	if err != nil {
		return ManagedWorktree{}, err
	}
	if err := applyPatchAndUntracked(ctx, wt.Path, wt.RepoRoot, patch, untracked); err != nil {
		return ManagedWorktree{}, err
	}
	if cleanup {
		_ = h.removeWorktreeCheckout(ctx, wt.RepoRoot, wt.Path, wt.Branch, true)
	}
	return h.setWorktreeStatus(id, worktreeStatusHandedOff), nil
}

func (h *Host) removeWorktreeCheckout(ctx context.Context, repoRoot, wtPath, branch string, deleteBranch bool) error {
	_ = exec.CommandContext(ctx, "git", "-C", repoRoot, "worktree", "remove", "--force", wtPath).Run()
	_ = os.RemoveAll(wtPath)
	_ = exec.CommandContext(ctx, "git", "-C", repoRoot, "worktree", "prune").Run()
	if deleteBranch && branch != "" {
		_ = exec.CommandContext(ctx, "git", "-C", repoRoot, "branch", "-D", branch).Run()
	}
	return nil
}

func (h *Host) setWorktreeStatus(id, status string) ManagedWorktree {
	if h.bus == nil {
		return ManagedWorktree{}
	}
	now := time.Now().UTC().Format(time.RFC3339Nano)
	h.bus.mu.Lock()
	var snap ManagedWorktree
	if wt := h.bus.worktrees[id]; wt != nil {
		wt.Status = status
		wt.UpdatedAt = now
		h.bus.persistWorktreesLocked()
		snap = *wt
	}
	h.bus.mu.Unlock()
	if snap.ID != "" {
		h.publishBusEvent(BusEvent{Type: "worktree.updated", Payload: snap})
	}
	return snap
}

// REST handlers for /v1/worktrees and /v1/worktrees/{id}/...

func (h *Host) worktreesHandler(w http.ResponseWriter, r *http.Request) {
	if r.Method == "GET" {
		repoRoot := strings.TrimSpace(r.URL.Query().Get("repoRoot"))
		runID := strings.TrimSpace(r.URL.Query().Get("runId"))
		activeOnly := r.URL.Query().Get("all") != "1"
		list := h.listWorktrees(r.Context(), repoRoot, runID, activeOnly)
		writeJSON(w, 200, map[string]any{"worktrees": list})
		return
	}
	if r.Method == "POST" {
		var req CreateWorktreeRequest
		if !decode(w, r, &req) {
			return
		}
		wt, err := h.createWorktree(r.Context(), req)
		if err != nil {
			fail(w, 400, "WORKTREE_FAILED", err.Error())
			return
		}
		writeJSON(w, 201, map[string]any{"worktree": wt})
		return
	}
	fail(w, 405, "INVALID_REQUEST", "Method not allowed")
}

func (h *Host) worktreeDetachHandler(w http.ResponseWriter, r *http.Request) {
	if r.Method != "POST" {
		fail(w, 405, "INVALID_REQUEST", "Method not allowed")
		return
	}
	var req DetachWorktreeRequest
	if !decode(w, r, &req) {
		return
	}
	wt, sess, err := h.detachToWorktree(r.Context(), req)
	if err != nil {
		fail(w, 400, "WORKTREE_FAILED", err.Error())
		return
	}
	resp := map[string]any{"worktree": wt}
	if sess != nil {
		resp["session"] = sess
	}
	writeJSON(w, 201, resp)
}

func (h *Host) worktreeByIDHandler(w http.ResponseWriter, r *http.Request, parts []string) {
	if len(parts) == 0 || parts[0] == "" {
		fail(w, 404, "NOT_FOUND", "Unknown worktree route")
		return
	}
	if parts[0] == "detach" && len(parts) == 1 {
		h.worktreeDetachHandler(w, r)
		return
	}
	id := parts[0]
	if len(parts) == 1 && r.Method == "DELETE" {
		wt := h.getWorktreeSnapshot(id)
		if wt == nil {
			fail(w, 404, "NOT_FOUND", "Worktree not found")
			return
		}
		_ = h.removeWorktreeCheckout(r.Context(), wt.RepoRoot, wt.Path, wt.Branch, true)
		updated := h.setWorktreeStatus(id, worktreeStatusDiscarded)
		writeJSON(w, 200, map[string]any{"worktree": updated})
		return
	}
	if len(parts) == 2 && parts[1] == "diff" && r.Method == "GET" {
		wt := h.getWorktreeSnapshot(id)
		if wt == nil {
			fail(w, 404, "NOT_FOUND", "Worktree not found")
			return
		}
		diff, err := h.collectWorktreeDiff(r.Context(), *wt)
		if err != nil {
			fail(w, 400, "WORKTREE_FAILED", err.Error())
			return
		}
		writeJSON(w, 200, diff)
		return
	}
	if len(parts) == 2 && parts[1] == "merge" && r.Method == "POST" {
		var req MergeWorktreeRequest
		if r.ContentLength != 0 {
			if !decode(w, r, &req) {
				return
			}
		}
		updated, err := h.mergeWorktree(r.Context(), id, req)
		if err != nil {
			fail(w, 409, "WORKTREE_MERGE_CONFLICT", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"worktree": updated})
		return
	}
	if len(parts) == 2 && parts[1] == "handoff-main" && r.Method == "POST" {
		var req struct {
			Cleanup *bool `json:"cleanup,omitempty"`
		}
		if r.ContentLength != 0 {
			if !decode(w, r, &req) {
				return
			}
		}
		cleanup := true
		if req.Cleanup != nil {
			cleanup = *req.Cleanup
		}
		updated, err := h.handoffWorktreeToMain(r.Context(), id, cleanup)
		if err != nil {
			fail(w, 409, "WORKTREE_MERGE_CONFLICT", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"worktree": updated})
		return
	}
	fail(w, 404, "NOT_FOUND", "Unknown worktree route")
}
