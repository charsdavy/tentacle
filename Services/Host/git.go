package main

import (
	"io"
	"os"
	"path/filepath"
	"strings"
)

const (
	maxGitSearchDepth = 64
	maxGitFileBytes   = 4096
	maxGitBranchBytes = 128
)

// resolveGitBranch inspects .git/HEAD starting from dir and walking parent directories.
// It returns "" when dir is not inside a git work tree or when HEAD cannot be determined.
func resolveGitBranch(dir string) string {
	gitDir, _ := findGitDir(dir)
	if gitDir == "" {
		return ""
	}
	return readGitHeadBranch(filepath.Join(gitDir, "HEAD"))
}

// A complete negative walk lets plain terminal directories skip launching
// Git. On access errors, unusual worktrees or deep paths defer to Git.
func findGitDir(dir string) (gitDir string, definitelyAbsent bool) {
	if !filepath.IsAbs(dir) {
		return "", false
	}
	current := filepath.Clean(dir)
	complete := true
	for depth := 0; depth < maxGitSearchDepth; depth++ {
		dotGit := filepath.Join(current, ".git")
		info, err := os.Stat(dotGit)
		if err == nil {
			return resolveGitDir(current, dotGit, info), false
		}
		if !os.IsNotExist(err) {
			complete = false
		}
		parent := filepath.Dir(current)
		if parent == current {
			return "", complete
		}
		current = parent
	}
	return "", false
}

func resolveGitDir(workTree, dotGit string, info os.FileInfo) string {
	if info.IsDir() {
		return dotGit
	}
	content, ok := readSmallFile(dotGit)
	if !ok {
		return ""
	}
	for _, line := range strings.Split(content, "\n") {
		trimmed := strings.TrimSpace(line)
		if !strings.HasPrefix(trimmed, "gitdir:") {
			continue
		}
		target := strings.TrimSpace(strings.TrimPrefix(trimmed, "gitdir:"))
		if target == "" {
			return ""
		}
		if !filepath.IsAbs(target) {
			target = filepath.Join(workTree, target)
		}
		return filepath.Clean(target)
	}
	return ""
}

func readGitHeadBranch(headPath string) string {
	content, ok := readSmallFile(headPath)
	if !ok {
		return ""
	}
	line := strings.TrimSpace(strings.SplitN(content, "\n", 2)[0])
	if line == "" {
		return ""
	}
	if strings.HasPrefix(line, "ref:") {
		ref := strings.TrimSpace(strings.TrimPrefix(line, "ref:"))
		if ref == "" {
			return ""
		}
		switch {
		case strings.HasPrefix(ref, "refs/heads/"):
			ref = strings.TrimPrefix(ref, "refs/heads/")
		case strings.HasPrefix(ref, "refs/tags/"):
			ref = strings.TrimPrefix(ref, "refs/tags/")
		}
		return truncateBranch(ref)
	}
	if isGitCommitHash(line) {
		return line[:7]
	}
	return ""
}

func readSmallFile(path string) (string, bool) {
	f, err := os.Open(path)
	if err != nil {
		return "", false
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxGitFileBytes))
	if err != nil {
		return "", false
	}
	return string(data), true
}

func isGitCommitHash(s string) bool {
	if len(s) != 40 && len(s) != 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		isHex := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
		if !isHex {
			return false
		}
	}
	return true
}

func truncateBranch(branch string) string {
	branch = strings.TrimSpace(branch)
	if len(branch) <= maxGitBranchBytes {
		return branch
	}
	// Avoid splitting a multi-byte UTF-8 sequence.
	var b strings.Builder
	for _, r := range branch {
		if b.Len()+len(string(r)) > maxGitBranchBytes {
			break
		}
		b.WriteRune(r)
	}
	return b.String()
}
