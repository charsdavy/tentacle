package main

import (
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func fetchPath(id, rawURL string) string {
	query := url.Values{}
	query.Set("url", rawURL)
	return "/v1/sessions/" + id + "/fetch?" + query.Encode()
}

func TestFetchRemoteURLReturnsImageBytes(t *testing.T) {
	h, srv, token := fixture(t)
	id := addPreviewSession(t, h, t.TempDir())

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/png")
		data, _ := base64.StdEncoding.DecodeString(onePixelPNG)
		_, _ = w.Write(data)
	}))
	defer upstream.Close()

	status, headers, body := rawRequest(t, srv, token, "GET", fetchPath(id, upstream.URL+"/shot.png"), nil)
	if status != 200 {
		t.Fatalf("fetch status %d: %s", status, body)
	}
	if got := headers.Get("Content-Type"); got != "image/png" {
		t.Fatalf("content type %q", got)
	}
	if got := headers.Get("X-Tentacle-File-Name"); got != "shot.png" {
		t.Fatalf("file name %q", got)
	}
	want, _ := base64.StdEncoding.DecodeString(onePixelPNG)
	if string(body) != string(want) {
		t.Fatalf("body mismatch: %d bytes", len(body))
	}
}

func TestFetchRemoteURLReachesLoopbackService(t *testing.T) {
	h, srv, token := fixture(t)
	id := addPreviewSession(t, h, t.TempDir())

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/png")
		_, _ = w.Write([]byte("local-image"))
	}))
	defer upstream.Close()

	parsed, err := url.Parse(upstream.URL)
	if err != nil {
		t.Fatal(err)
	}
	loopback := "http://127.0.0.1:" + parsed.Port() + "/local.png"
	status, _, body := rawRequest(t, srv, token, "GET", fetchPath(id, loopback), nil)
	if status != 200 {
		t.Fatalf("loopback fetch %d: %s", status, body)
	}
	if string(body) != "local-image" {
		t.Fatalf("body %q", body)
	}
}

func TestFetchRemoteURLFollowsRedirectAndKeepsFinalName(t *testing.T) {
	h, srv, token := fixture(t)
	id := addPreviewSession(t, h, t.TempDir())

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/start" {
			http.Redirect(w, r, "/final.png", http.StatusFound)
			return
		}
		w.Header().Set("Content-Type", "image/png")
		_, _ = w.Write([]byte("redirected"))
	}))
	defer upstream.Close()

	status, headers, body := rawRequest(t, srv, token, "GET", fetchPath(id, upstream.URL+"/start"), nil)
	if status != 200 {
		t.Fatalf("redirect fetch %d: %s", status, body)
	}
	if string(body) != "redirected" {
		t.Fatalf("body %q", body)
	}
	if got := headers.Get("X-Tentacle-File-Name"); got != "final.png" {
		t.Fatalf("file name %q", got)
	}
}

func TestFetchRemoteURLRejectsUnsupportedTargets(t *testing.T) {
	h, srv, token := fixture(t)
	id := addPreviewSession(t, h, t.TempDir())

	for _, raw := range []string{
		"",
		"file:///etc/passwd",
		"ftp://example.com/a.png",
		"http://user:secret@example.com/a.png",
		"http://example.invalid/a.png",
		"not a url",
	} {
		status, _, body := rawRequest(t, srv, token, "GET", fetchPath(id, raw), nil)
		if status != 400 {
			t.Fatalf("%q status %d: %s", raw, status, body)
		}
		if !strings.Contains(string(body), "INVALID_REQUEST") {
			t.Fatalf("%q body %s", raw, body)
		}
	}
}

func TestFetchRemoteURLReportsUpstreamFailure(t *testing.T) {
	h, srv, token := fixture(t)
	id := addPreviewSession(t, h, t.TempDir())

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.NotFound(w, r)
	}))
	defer upstream.Close()

	status, _, body := rawRequest(t, srv, token, "GET", fetchPath(id, upstream.URL+"/missing.png"), nil)
	if status != 502 {
		t.Fatalf("upstream 404 status %d: %s", status, body)
	}
	if !strings.Contains(string(body), "FETCH_FAILED") {
		t.Fatalf("body %s", body)
	}
}

func TestFetchRemoteURLRejectsOversizedResponse(t *testing.T) {
	h, srv, token := fixture(t)
	id := addPreviewSession(t, h, t.TempDir())

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/png")
		w.Header().Set("Content-Length", "26214401")
	}))
	defer upstream.Close()

	status, _, body := rawRequest(t, srv, token, "GET", fetchPath(id, upstream.URL+"/huge.png"), nil)
	if status != 413 {
		t.Fatalf("oversized status %d: %s", status, body)
	}
	if !strings.Contains(string(body), "FILE_TOO_LARGE") {
		t.Fatalf("body %s", body)
	}
}

func TestFetchRemoteURLRequiresKnownSession(t *testing.T) {
	_, srv, token := fixture(t)

	status, _, body := rawRequest(t, srv, token, "GET", fetchPath("missing", "http://127.0.0.1:1/a.png"), nil)
	if status != 404 {
		t.Fatalf("missing session status %d: %s", status, body)
	}
	if !strings.Contains(string(body), "SESSION_NOT_FOUND") {
		t.Fatalf("body %s", body)
	}
}

func TestInfoAdvertisesURLFetch(t *testing.T) {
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
		if cap == "urlFetch" {
			return
		}
	}
	t.Fatalf("urlFetch missing: %v", caps)
}
