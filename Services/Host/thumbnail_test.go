package main

import (
	"bytes"
	"image"
	"image/color"
	"image/png"
	"net/url"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func writeTestPNG(t *testing.T, path string, width, height int) {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, width, height))
	for y := 0; y < height; y++ {
		for x := 0; x < width; x++ {
			img.Set(x, y, color.RGBA{R: uint8(x % 255), G: uint8(y % 255), B: 128, A: 255})
		}
	}
	var buffer bytes.Buffer
	if err := png.Encode(&buffer, img); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, buffer.Bytes(), 0600); err != nil {
		t.Fatal(err)
	}
}

func thumbnailPath(id, rawPath string, max string) string {
	query := url.Values{}
	query.Set("path", rawPath)
	if max != "" {
		query.Set("max", max)
	}
	return "/v1/sessions/" + id + "/thumbnail?" + query.Encode()
}

func TestPreviewThumbnailGeneratesCachesAndInvalidates(t *testing.T) {
	if _, err := os.Stat("/usr/bin/sips"); err != nil {
		t.Skip("sips unavailable")
	}
	h, srv, token := fixture(t)
	dir := t.TempDir()
	source := filepath.Join(dir, "photo.png")
	writeTestPNG(t, source, 400, 300)
	id := addPreviewSession(t, h, dir)

	status, headers, body := rawRequest(t, srv, token, "GET", thumbnailPath(id, "photo.png", "128"), nil)
	if status != 200 {
		t.Fatalf("thumbnail: %d %s", status, body)
	}
	if headers.Get("Content-Type") != "image/png" {
		t.Fatalf("content type %q", headers.Get("Content-Type"))
	}
	decoded, err := png.Decode(bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if decoded.Bounds().Dx() != 128 || decoded.Bounds().Dy() != 96 {
		t.Fatalf("bounds %v", decoded.Bounds())
	}

	cacheDir := filepath.Join(h.dir, "thumbnails")
	entries, err := os.ReadDir(cacheDir)
	if err != nil || len(entries) != 1 {
		t.Fatalf("cache entries: %v %v", entries, err)
	}

	// The second request must hit the cache and keep the same dimensions.
	status, _, cachedBody := rawRequest(t, srv, token, "GET", thumbnailPath(id, "photo.png", "128"), nil)
	if status != 200 {
		t.Fatalf("cached thumbnail: %d", status)
	}
	cached, err := png.Decode(bytes.NewReader(cachedBody))
	if err != nil || cached.Bounds().Dx() != 128 {
		t.Fatalf("cached bounds: %v %v", cached.Bounds(), err)
	}

	// Change the source; the source mtime/size in the cache key must miss.
	time.Sleep(10 * time.Millisecond)
	writeTestPNG(t, source, 200, 100)
	status, _, body = rawRequest(t, srv, token, "GET", thumbnailPath(id, "photo.png", "128"), nil)
	if status != 200 {
		t.Fatalf("changed source: %d %s", status, body)
	}
	changed, err := png.Decode(bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if changed.Bounds().Dx() != 128 || changed.Bounds().Dy() != 64 {
		t.Fatalf("changed bounds %v", changed.Bounds())
	}
	entries, err = os.ReadDir(cacheDir)
	if err != nil || len(entries) != 2 {
		t.Fatalf("cache after change: %v %v", entries, err)
	}

	// HEAD is supported by ServeContent.
	status, headers, headBody := rawRequest(t, srv, token, "HEAD", thumbnailPath(id, "photo.png", "128"), nil)
	if status != 200 || len(headBody) != 0 || headers.Get("Content-Length") == "" {
		t.Fatalf("HEAD: %d body=%d length=%q", status, len(headBody), headers.Get("Content-Length"))
	}
}

func TestPreviewThumbnailRejectsNonImagesAndBadInput(t *testing.T) {
	h, srv, token := fixture(t)
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "notes.txt"), []byte("hello"), 0600); err != nil {
		t.Fatal(err)
	}
	id := addPreviewSession(t, h, dir)
	status, _, body := rawRequest(t, srv, token, "GET", thumbnailPath(id, "missing.png", "128"), nil)
	if status != 404 || errorCode(t, body) != "FILE_NOT_FOUND" {
		t.Fatalf("missing: %d %s", status, body)
	}
	status, _, body = rawRequest(t, srv, token, "GET", thumbnailPath(id, "notes.txt", "128"), nil)
	if status != 415 || errorCode(t, body) != "UNSUPPORTED_FILE_TYPE" {
		t.Fatalf("non-image: %d %s", status, body)
	}
	status, _, body = rawRequest(t, srv, token, "GET", thumbnailPath(id, "notes.txt", "abc"), nil)
	if status != 400 || errorCode(t, body) != "INVALID_REQUEST" {
		t.Fatalf("bad max: %d %s", status, body)
	}
	status, _, body = rawRequest(t, srv, token, "GET", thumbnailPath("missing-session", "notes.txt", "128"), nil)
	if status != 404 || errorCode(t, body) != "SESSION_NOT_FOUND" {
		t.Fatalf("missing session: %d %s", status, body)
	}
}
