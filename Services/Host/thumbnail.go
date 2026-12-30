package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"time"
)

const (
	defaultThumbnailDimension = 2048
	minThumbnailDimension     = 128
	maxThumbnailDimension     = 4096
	thumbnailCacheMaxAge      = 7 * 24 * time.Hour
	thumbnailCacheMaxBytes    = 128 << 20
	thumbnailCommandTimeout   = 20 * time.Second
)

// previewThumbnail generates and caches a downscaled raster image. The cache
// key includes the source mtime/size, so editing the source invalidates it.
func (h *Host) previewThumbnail(w http.ResponseWriter, r *http.Request, id string) {
	raw := r.URL.Query().Get("path")
	if raw == "" || len(raw) > maxPreviewPathBytes || strings.ContainsRune(raw, 0) {
		fail(w, 400, "INVALID_REQUEST", "Invalid preview path")
		return
	}
	maxDimension, ok := parseThumbnailDimension(r.URL.Query().Get("max"))
	if !ok {
		fail(w, 400, "INVALID_REQUEST", "Invalid thumbnail size")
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
	info, err := os.Stat(resolved)
	if err != nil {
		failPreviewOpen(w, err)
		return
	}
	if info.IsDir() || !info.Mode().IsRegular() {
		fail(w, 415, "UNSUPPORTED_FILE_TYPE", "Only images can be thumbnailed")
		return
	}
	if info.Size() > maxPreviewFileBytes {
		fail(w, 413, "FILE_TOO_LARGE", "File is too large to preview")
		return
	}
	if !isRasterImagePath(resolved) && !(filepath.Ext(resolved) == "" && sniffPreviewImage(resolved)) {
		fail(w, 415, "UNSUPPORTED_FILE_TYPE", "Only images can be thumbnailed")
		return
	}

	cachePath, err := h.thumbnailCachePath(resolved, info, maxDimension)
	if err != nil {
		fail(w, 500, "PERSISTENCE_FAILED", "Could not prepare thumbnail cache")
		return
	}
	if serveThumbnailIfPresent(w, r, cachePath, resolved) {
		return
	}

	// Hold thumbnailMu only during generation, never while streaming over the network.
	h.thumbnailMu.Lock()
	var genErr error
	if _, statErr := os.Stat(cachePath); statErr != nil {
		genErr = generateThumbnail(r.Context(), resolved, cachePath, maxDimension)
	}
	h.thumbnailMu.Unlock()
	if genErr != nil {
		fail(w, 503, "THUMBNAIL_FAILED", "Could not generate thumbnail")
		return
	}
	go cleanThumbnailCache(filepath.Dir(cachePath))
	if !serveThumbnailIfPresent(w, r, cachePath, resolved) {
		fail(w, 503, "THUMBNAIL_FAILED", "Could not read thumbnail")
	}
}

func parseThumbnailDimension(raw string) (int, bool) {
	if raw == "" {
		return defaultThumbnailDimension, true
	}
	value, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil || value <= 0 {
		return 0, false
	}
	if value < minThumbnailDimension {
		value = minThumbnailDimension
	}
	if value > maxThumbnailDimension {
		value = maxThumbnailDimension
	}
	return value, true
}

func (h *Host) thumbnailCachePath(resolved string, info os.FileInfo, maxDimension int) (string, error) {
	ext := thumbnailOutputExtension(resolved)
	sum := sha256.Sum256([]byte(fmt.Sprintf(
		"%s\x00%d\x00%d\x00%d\x00%s",
		resolved, info.ModTime().UnixNano(), info.Size(), maxDimension, ext,
	)))
	dir := filepath.Join(h.dir, "thumbnails")
	if err := os.MkdirAll(dir, 0700); err != nil {
		return "", err
	}
	return filepath.Join(dir, hex.EncodeToString(sum[:])+ext), nil
}

func thumbnailOutputExtension(resolved string) string {
	switch strings.ToLower(filepath.Ext(resolved)) {
	case ".jpg", ".jpeg":
		return ".jpg"
	default:
		return ".png"
	}
}

func serveThumbnailIfPresent(w http.ResponseWriter, r *http.Request, cachePath, sourcePath string) bool {
	f, err := os.Open(cachePath)
	if err != nil {
		return false
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || info.Size() == 0 {
		return false
	}
	ext := strings.ToLower(filepath.Ext(cachePath))
	contentType := previewContentTypes[ext]
	if contentType == "" {
		contentType = "application/octet-stream"
	}
	base := strings.TrimSuffix(filepath.Base(sourcePath), filepath.Ext(sourcePath))
	name := base + ".thumb" + ext
	etag := `"` + strings.TrimSuffix(filepath.Base(cachePath), ext) + `"`
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("ETag", etag)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Tentacle-File-Name", url.PathEscape(name))
	http.ServeContent(w, r, name, info.ModTime(), f)
	return true
}

func generateThumbnail(ctx context.Context, sourcePath, cachePath string, maxDimension int) error {
	ext := strings.ToLower(filepath.Ext(cachePath))
	sipsFormat := "png"
	if ext == ".jpg" || ext == ".jpeg" {
		sipsFormat = "jpeg"
	}
	tmp, err := os.CreateTemp(filepath.Dir(cachePath), ".thumb-*"+ext)
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	_ = tmp.Close()
	defer os.Remove(tmpName)

	commandCtx, cancel := context.WithTimeout(ctx, thumbnailCommandTimeout)
	defer cancel()
	var stderr bytes.Buffer
	cmd := exec.CommandContext(commandCtx, "/usr/bin/sips", "-s", "format", sipsFormat, "-Z", strconv.Itoa(maxDimension), "--out", tmpName, sourcePath)
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("sips: %w: %s", err, strings.TrimSpace(stderr.String()))
	}
	info, err := os.Stat(tmpName)
	if err != nil || info.Size() == 0 {
		return fmt.Errorf("sips produced no output")
	}
	if err := os.Rename(tmpName, cachePath); err != nil {
		if _, statErr := os.Stat(cachePath); statErr == nil {
			return nil
		}
		return err
	}
	return nil
}

func cleanThumbnailCache(dir string) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	cutoff := time.Now().Add(-thumbnailCacheMaxAge)
	type cachedFile struct {
		path    string
		size    int64
		modTime time.Time
	}
	var kept []cachedFile
	var totalBytes int64
	for _, entry := range entries {
		if entry.IsDir() || strings.HasPrefix(entry.Name(), ".thumb-") {
			continue
		}
		info, err := entry.Info()
		if err != nil {
			continue
		}
		fullPath := filepath.Join(dir, entry.Name())
		if info.ModTime().Before(cutoff) {
			_ = os.Remove(fullPath)
			continue
		}
		kept = append(kept, cachedFile{path: fullPath, size: info.Size(), modTime: info.ModTime()})
		totalBytes += info.Size()
	}
	if totalBytes <= thumbnailCacheMaxBytes {
		return
	}
	sort.Slice(kept, func(i, j int) bool {
		return kept[i].modTime.Before(kept[j].modTime)
	})
	for _, item := range kept {
		if totalBytes <= thumbnailCacheMaxBytes {
			break
		}
		if os.Remove(item.path) == nil {
			totalBytes -= item.size
		}
	}
}
