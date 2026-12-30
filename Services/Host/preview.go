package main

import (
	"errors"
	"io"
	"io/fs"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

const (
	maxPreviewPathBytes = 4096
	maxPreviewFileBytes = 50 << 20
	maxResolvePaths     = 100
	maxResolvePathBytes = 4096
	previewSniffBytes   = 512
)

var errInvalidPreviewPath = errors.New("invalid preview path")

// QuickLook selects a previewer from the filename extension; the Content-Type
// is for the client image viewer and diagnostics. Go's sniffer cannot detect
// HEIC/HEIF/AVIF, so map the image extensions it misses.
var previewContentTypes = map[string]string{
	".avif": "image/avif",
	".bmp":  "image/bmp",
	".gif":  "image/gif",
	".heic": "image/heic",
	".heif": "image/heif",
	".ico":  "image/x-icon",
	".jpeg": "image/jpeg",
	".jpg":  "image/jpeg",
	".png":  "image/png",
	".svg":  "image/svg+xml",
	".tif":  "image/tiff",
	".tiff": "image/tiff",
	".webp": "image/webp",
}

// SVG is an image but cannot be decoded by UIImage/NSImage directly. The
// output list routes it through QuickLook instead of the raster viewer.
var previewRasterImageExtensions = map[string]struct{}{
	".avif": {},
	".bmp":  {},
	".gif":  {},
	".heic": {},
	".heif": {},
	".ico":  {},
	".jpeg": {},
	".jpg":  {},
	".png":  {},
	".tif":  {},
	".tiff": {},
	".webp": {},
}

func hostCapabilities() []string {
	return []string{"terminal", "writerLease", "task", "workspace", "paneLayouts", "programActivity", "terminalReplies", "filePreview", "fileThumbnail", "urlFetch", "localhostProxy", "sessionDiff", "sessionTranscript", "agentSessionCatalog", "tokenUsage", "screenSharing", "sessionRelay", "mcpAutoWire", "gitWorktree", "multiAgentRuns", "attentionInbox", "diffComments", "fileUpload"}
}

func failPreviewOpen(w http.ResponseWriter, err error) {
	if errors.Is(err, fs.ErrPermission) {
		fail(w, 403, "FILE_UNREADABLE", "File is not readable")
		return
	}
	fail(w, 404, "FILE_NOT_FOUND", "File not found")
}

// previewFile streams a regular file from the session's working directory.
// It is deliberately read-only, size-capped, and free of directory listings;
// paired clients already hold shell access, so this adds no new privilege.
func (h *Host) previewFile(w http.ResponseWriter, r *http.Request, id string) {
	raw := r.URL.Query().Get("path")
	if raw == "" || len(raw) > maxPreviewPathBytes || strings.ContainsRune(raw, 0) {
		fail(w, 400, "INVALID_REQUEST", "Invalid preview path")
		return
	}

	h.mu.Lock()
	session := h.db.Sessions[id]
	cwd := ""
	if session != nil {
		cwd = session.Cwd
	}
	h.mu.Unlock()
	if session == nil {
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
		return
	}

	resolved, err := resolvePreviewPath(raw, cwd)
	if err != nil {
		fail(w, 400, "INVALID_REQUEST", "Invalid preview path")
		return
	}
	if h.isProtectedHostPath(resolved) {
		fail(w, 403, "FILE_UNREADABLE", "File is not readable")
		return
	}

	// Open with O_NONBLOCK so a FIFO swapped in via TOCTOU can never block this goroutine.
	f, err := os.OpenFile(resolved, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		failPreviewOpen(w, err)
		return
	}
	defer f.Close()

	info, err := f.Stat()
	if err != nil {
		fail(w, 500, "FILE_UNREADABLE", "Could not inspect file")
		return
	}
	if info.IsDir() || !info.Mode().IsRegular() {
		fail(w, 415, "UNSUPPORTED_FILE_TYPE", "Only regular files can be previewed")
		return
	}
	if info.Size() > maxPreviewFileBytes {
		fail(w, 413, "FILE_TOO_LARGE", "File is too large to preview")
		return
	}

	var head [previewSniffBytes]byte
	n, readErr := io.ReadFull(f, head[:])
	if readErr != nil && !errors.Is(readErr, io.EOF) && !errors.Is(readErr, io.ErrUnexpectedEOF) {
		if errors.Is(readErr, fs.ErrPermission) {
			fail(w, 403, "FILE_UNREADABLE", "File is not readable")
		} else {
			fail(w, 500, "FILE_UNREADABLE", "Could not read file")
		}
		return
	}

	// Bound http.ServeContent to the stat'd snapshot size so concurrent file
	// growth cannot stream past maxPreviewFileBytes.
	section := io.NewSectionReader(f, 0, info.Size())

	w.Header().Set("Content-Type", previewContentType(resolved, head[:n]))
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Tentacle-File-Name", url.PathEscape(filepath.Base(resolved)))
	http.ServeContent(w, r, filepath.Base(resolved), info.ModTime(), section)
}

type resolveFilesRequest struct {
	Paths []string `json:"paths"`
}

type resolvedPreviewFile struct {
	Path   string `json:"path"`
	Exists bool   `json:"exists"`
	Kind   string `json:"kind"`
	Size   int64  `json:"size"`
}

// resolveFiles resolves relative and ~ paths against the session working
// directory and reports metadata only. It never returns file content.
func (h *Host) resolveFiles(w http.ResponseWriter, r *http.Request, id string) {
	var req resolveFilesRequest
	if !decodeWithLimit(w, r, &req, 1<<20) {
		return
	}
	if len(req.Paths) == 0 || len(req.Paths) > maxResolvePaths {
		fail(w, 400, "INVALID_REQUEST", "paths must contain 1-100 entries")
		return
	}
	for _, raw := range req.Paths {
		if raw == "" || len(raw) > maxResolvePathBytes || strings.ContainsRune(raw, 0) {
			fail(w, 400, "INVALID_REQUEST", "Invalid preview path")
			return
		}
	}

	h.mu.Lock()
	session := h.db.Sessions[id]
	cwd := ""
	if session != nil {
		cwd = session.Cwd
	}
	h.mu.Unlock()
	if session == nil {
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
		return
	}

	files := make([]resolvedPreviewFile, 0, len(req.Paths))
	for _, raw := range req.Paths {
		item := resolvedPreviewFile{Path: raw}
		resolved, err := resolvePreviewPath(raw, cwd)
		if err != nil {
			item.Kind = "missing"
			files = append(files, item)
			continue
		}
		if h.isProtectedHostPath(resolved) {
			item.Kind = "unreadable"
			files = append(files, item)
			continue
		}
		info, err := os.Stat(resolved)
		if err != nil {
			if errors.Is(err, fs.ErrPermission) {
				item.Kind = "unreadable"
			} else {
				item.Kind = "missing"
			}
			files = append(files, item)
			continue
		}
		item.Exists = true
		if info.Mode().IsRegular() {
			f, openErr := os.OpenFile(resolved, os.O_RDONLY|syscall.O_NONBLOCK, 0)
			if openErr != nil {
				if errors.Is(openErr, fs.ErrPermission) {
					item.Kind = "unreadable"
				} else {
					item.Exists = false
					item.Kind = "missing"
				}
				files = append(files, item)
				continue
			}
			_ = f.Close()
			item.Size = info.Size()
		}
		item.Kind = previewFileKind(resolved, info)
		files = append(files, item)
	}
	writeJSON(w, 200, map[string]any{"files": files})
}

func resolvePreviewPath(raw, cwd string) (string, error) {
	if raw == "" || len(raw) > maxPreviewPathBytes || strings.ContainsRune(raw, 0) {
		return "", errInvalidPreviewPath
	}
	switch {
	case raw == "~":
		home, err := os.UserHomeDir()
		if err != nil {
			return "", errInvalidPreviewPath
		}
		raw = home
	case strings.HasPrefix(raw, "~/"):
		home, err := os.UserHomeDir()
		if err != nil {
			return "", errInvalidPreviewPath
		}
		raw = filepath.Join(home, raw[2:])
	case strings.HasPrefix(raw, "~"):
		return "", errInvalidPreviewPath
	}
	if !filepath.IsAbs(raw) {
		if cwd == "" || !filepath.IsAbs(cwd) {
			return "", errInvalidPreviewPath
		}
		raw = filepath.Join(cwd, raw)
	}
	return filepath.Clean(raw), nil
}

func previewFileKind(path string, info os.FileInfo) string {
	if info.IsDir() {
		return "directory"
	}
	if !info.Mode().IsRegular() {
		return "unsupported"
	}
	if isRasterImagePath(path) {
		return "image"
	}
	if filepath.Ext(path) == "" && sniffPreviewImage(path) {
		return "image"
	}
	return "file"
}

func isRasterImagePath(path string) bool {
	_, ok := previewRasterImageExtensions[strings.ToLower(filepath.Ext(path))]
	return ok
}

func (h *Host) isProtectedHostPath(resolved string) bool {
	if h == nil || h.dir == "" {
		return false
	}
	base := h.dir
	if evalBase, err := filepath.EvalSymlinks(base); err == nil && evalBase != "" {
		base = evalBase
	}
	target := resolved
	if evalTarget, err := filepath.EvalSymlinks(resolved); err == nil && evalTarget != "" {
		target = evalTarget
	}
	rel, err := filepath.Rel(base, target)
	if err != nil {
		return false
	}
	return rel == "." || (!strings.HasPrefix(rel, "..") && !filepath.IsAbs(rel))
}

func sniffPreviewImage(path string) bool {
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return false
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() {
		return false
	}
	var head [previewSniffBytes]byte
	n, err := io.ReadFull(f, head[:])
	if err != nil && !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrUnexpectedEOF) {
		return false
	}
	return strings.HasPrefix(http.DetectContentType(head[:n]), "image/")
}

func previewContentType(path string, head []byte) string {
	detected := http.DetectContentType(head)
	if strings.HasPrefix(detected, "image/") {
		return detected
	}
	ext := strings.ToLower(filepath.Ext(path))
	if mapped, ok := previewContentTypes[ext]; ok {
		if detected == "application/octet-stream" || (ext == ".svg" && strings.HasPrefix(detected, "text/")) {
			return mapped
		}
	}
	return detected
}
