package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A 1x1 transparent PNG. The exact pixels do not matter here; the signature
// lets the handler exercise content-type detection and the client image path.
const onePixelPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="

func addPreviewSession(t *testing.T, h *Host, cwd string) string {
	t.Helper()
	id := newID()
	h.mu.Lock()
	h.db.Sessions[id] = &Session{ID: id, Title: "Preview", Cwd: cwd, State: "running", Cols: 80, Rows: 24}
	h.mu.Unlock()
	return id
}

func previewFilePath(id, rawPath string) string {
	query := url.Values{}
	query.Set("path", rawPath)
	return "/v1/sessions/" + id + "/file?" + query.Encode()
}

func rawRequest(t *testing.T, srv *httptest.Server, token, method, path string, body any) (int, http.Header, []byte) {
	t.Helper()
	var reader io.Reader
	if body != nil {
		b, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		reader = bytes.NewReader(b)
	}
	req, err := http.NewRequest(method, srv.URL+path, reader)
	if err != nil {
		t.Fatal(err)
	}
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := srv.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	data, err := io.ReadAll(res.Body)
	if err != nil {
		t.Fatal(err)
	}
	return res.StatusCode, res.Header, data
}

func errorCode(t *testing.T, body []byte) string {
	t.Helper()
	var envelope struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil {
		t.Fatalf("decode error envelope: %v (%s)", err, body)
	}
	return envelope.Error.Code
}

func writePreviewFile(t *testing.T, dir, name string, data []byte) string {
	t.Helper()
	path := filepath.Join(dir, name)
	if err := os.WriteFile(path, data, 0600); err != nil {
		t.Fatal(err)
	}
	return path
}

func TestPreviewFileServesRelativeAbsoluteAndEncodedPaths(t *testing.T) {
	h, srv, token := fixture(t)
	dir := t.TempDir()
	png, err := base64.StdEncoding.DecodeString(onePixelPNG)
	if err != nil {
		t.Fatal(err)
	}
	writePreviewFile(t, dir, "shot.png", png)
	writePreviewFile(t, dir, "a + b#c 中文.txt", []byte("hello"))
	id := addPreviewSession(t, h, dir)

	for _, raw := range []string{"shot.png", filepath.Join(dir, "shot.png")} {
		status, headers, body := rawRequest(t, srv, token, "GET", previewFilePath(id, raw), nil)
		if status != 200 {
			t.Fatalf("%s: status %d: %s", raw, status, body)
		}
		if got := headers.Get("Content-Type"); got != "image/png" {
			t.Fatalf("%s: content type %q", raw, got)
		}
		if !bytes.Equal(body, png) {
			t.Fatalf("%s: body mismatch", raw)
		}
		if headers.Get("Cache-Control") != "no-store" {
			t.Fatalf("%s: cache control %q", raw, headers.Get("Cache-Control"))
		}
		if headers.Get("X-Tentacle-File-Name") == "" {
			t.Fatalf("%s: missing file name header", raw)
		}
	}

	status, headers, body := rawRequest(t, srv, token, "GET", previewFilePath(id, "a + b#c 中文.txt"), nil)
	if status != 200 {
		t.Fatalf("encoded name: status %d: %s", status, body)
	}
	if string(body) != "hello" {
		t.Fatalf("encoded name: body %q", body)
	}
	if !strings.HasPrefix(headers.Get("Content-Type"), "text/plain") {
		t.Fatalf("encoded name: content type %q", headers.Get("Content-Type"))
	}

	status, headers, body = rawRequest(t, srv, token, "HEAD", previewFilePath(id, "shot.png"), nil)
	if status != 200 || len(body) != 0 {
		t.Fatalf("HEAD: status %d body %d", status, len(body))
	}
	if headers.Get("Content-Length") == "" {
		t.Fatal("HEAD: missing content length")
	}
}

func TestPreviewFileRejectsMissingDirectoryAndOversize(t *testing.T) {
	h, srv, token := fixture(t)
	dir := t.TempDir()
	writePreviewFile(t, dir, "shot.png", []byte("\x89PNG\r\n\x1a\n"))
	id := addPreviewSession(t, h, dir)

	status, headers, body := rawRequest(t, srv, token, "GET", previewFilePath(id, "missing.png"), nil)
	if status != 404 || errorCode(t, body) != "FILE_NOT_FOUND" {
		t.Fatalf("missing: %d %s %s", status, headers.Get("Content-Type"), body)
	}

	status, _, body = rawRequest(t, srv, token, "GET", previewFilePath(id, "."), nil)
	if status != 415 || errorCode(t, body) != "UNSUPPORTED_FILE_TYPE" {
		t.Fatalf("directory: %d %s", status, body)
	}

	large := filepath.Join(dir, "large.bin")
	if err := os.WriteFile(large, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(large, maxPreviewFileBytes+1); err != nil {
		t.Fatal(err)
	}
	status, _, body = rawRequest(t, srv, token, "GET", previewFilePath(id, "large.bin"), nil)
	if status != 413 || errorCode(t, body) != "FILE_TOO_LARGE" {
		t.Fatalf("oversized: %d %s", status, body)
	}

	status, _, body = rawRequest(t, srv, token, "GET", "/v1/sessions/"+id+"/file", nil)
	if status != 400 || errorCode(t, body) != "INVALID_REQUEST" {
		t.Fatalf("empty path: %d %s", status, body)
	}

	status, _, body = rawRequest(t, srv, token, "GET", previewFilePath(id, "a\x00b"), nil)
	if status != 400 || errorCode(t, body) != "INVALID_REQUEST" {
		t.Fatalf("nul path: %d %s", status, body)
	}

	status, _, body = rawRequest(t, srv, token, "GET", previewFilePath("missing-session", "shot.png"), nil)
	if status != 404 || errorCode(t, body) != "SESSION_NOT_FOUND" {
		t.Fatalf("missing session: %d %s", status, body)
	}

	status, _, _ = rawRequest(t, srv, "", "GET", previewFilePath(id, "shot.png"), nil)
	if status != 401 {
		t.Fatalf("unauthenticated: %d", status)
	}
}

func TestResolveFilesReportsKindsAndSizes(t *testing.T) {
	h, srv, token := fixture(t)
	dir := t.TempDir()
	png, err := base64.StdEncoding.DecodeString(onePixelPNG)
	if err != nil {
		t.Fatal(err)
	}
	writePreviewFile(t, dir, "shot.png", png)
	writePreviewFile(t, dir, "notes.txt", []byte("notes"))
	writePreviewFile(t, dir, "rawimage", png)
	if err := os.Mkdir(filepath.Join(dir, "sub"), 0700); err != nil {
		t.Fatal(err)
	}
	id := addPreviewSession(t, h, dir)

	requested := []string{"shot.png", "notes.txt", "rawimage", "sub", "missing.txt", filepath.Join(dir, "shot.png")}
	status, body := request(t, srv, token, "POST", "/v1/sessions/"+id+"/files/resolve", map[string]any{"paths": requested})
	if status != 200 {
		t.Fatalf("resolve: %d %v", status, body)
	}
	files, ok := body["files"].([]any)
	if !ok || len(files) != len(requested) {
		t.Fatalf("resolve files: %v", body)
	}
	byPath := map[string]map[string]any{}
	for _, raw := range files {
		item, ok := raw.(map[string]any)
		if !ok {
			t.Fatalf("item: %v", raw)
		}
		byPath[item["path"].(string)] = item
	}

	assertResolved := func(path, kind string, exists bool) map[string]any {
		t.Helper()
		item := byPath[path]
		if item == nil {
			t.Fatalf("missing result for %q: %v", path, byPath)
		}
		if item["kind"] != kind || item["exists"] != exists {
			t.Fatalf("%q: %v", path, item)
		}
		return item
	}
	assertResolved("shot.png", "image", true)
	assertResolved("notes.txt", "file", true)
	assertResolved("rawimage", "image", true)
	assertResolved("sub", "directory", true)
	assertResolved("missing.txt", "missing", false)
	assertResolved(filepath.Join(dir, "shot.png"), "image", true)
	if byPath["shot.png"]["size"].(float64) <= 0 {
		t.Fatalf("size: %v", byPath["shot.png"])
	}

	t.Setenv("HOME", dir)
	writePreviewFile(t, dir, "home.png", png)
	status, body = request(t, srv, token, "POST", "/v1/sessions/"+id+"/files/resolve", map[string]any{"paths": []string{"~/home.png"}})
	if status != 200 {
		t.Fatalf("resolve ~: %d %v", status, body)
	}
	homeFiles := body["files"].([]any)
	if homeFiles[0].(map[string]any)["kind"] != "image" {
		t.Fatalf("resolve ~: %v", homeFiles)
	}
}

func TestResolveFilesLimits(t *testing.T) {
	h, srv, token := fixture(t)
	id := addPreviewSession(t, h, t.TempDir())

	for _, paths := range [][]string{nil, make([]string, 101)} {
		status, _ := request(t, srv, token, "POST", "/v1/sessions/"+id+"/files/resolve", map[string]any{"paths": paths})
		if status != 400 {
			t.Fatalf("paths %d: %d", len(paths), status)
		}
	}
	status, _ := request(t, srv, token, "POST", "/v1/sessions/"+id+"/files/resolve", map[string]any{"paths": []string{strings.Repeat("a", maxResolvePathBytes+1)}})
	if status != 400 {
		t.Fatalf("long path: %d", status)
	}
	status, _ = request(t, srv, token, "POST", "/v1/sessions/missing-session/files/resolve", map[string]any{"paths": []string{"a"}})
	if status != 404 {
		t.Fatalf("missing session: %d", status)
	}
}

func TestResolvePreviewPathRules(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	if got, err := resolvePreviewPath("~/a.png", "/work"); err != nil || got != filepath.Join(home, "a.png") {
		t.Fatalf("~: %q %v", got, err)
	}
	if got, err := resolvePreviewPath("a.png", "/work"); err != nil || got != "/work/a.png" {
		t.Fatalf("relative: %q %v", got, err)
	}
	if got, err := resolvePreviewPath("../a.png", "/work/sub"); err != nil || got != "/work/a.png" {
		t.Fatalf("parent: %q %v", got, err)
	}
	if _, err := resolvePreviewPath("~root/a", "/work"); err == nil {
		t.Fatal("~user accepted")
	}
	if _, err := resolvePreviewPath("a", ""); err == nil {
		t.Fatal("relative path without cwd accepted")
	}
	if got, err := resolvePreviewPath("/a/../b.png", "/work"); err != nil || got != "/b.png" {
		t.Fatalf("absolute clean: %q %v", got, err)
	}
}

func TestInfoAdvertisesFilePreview(t *testing.T) {
	_, srv, token := fixture(t)
	status, info := request(t, srv, token, "GET", "/v1/info", nil)
	if status != 200 {
		t.Fatal(status)
	}
	caps, ok := info["capabilities"].([]any)
	if !ok {
		t.Fatalf("capabilities: %v", info["capabilities"])
	}
	for _, cap := range caps {
		if cap == "filePreview" {
			return
		}
	}
	t.Fatalf("filePreview missing: %v", caps)
}
