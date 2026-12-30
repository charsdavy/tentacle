package main

import (
	"encoding/base64"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestValidatedLoopbackURL(t *testing.T) {
	tests := []struct {
		raw     string
		want    string
		wantErr bool
	}{
		{"http://localhost:3000/path?q=1", "http://127.0.0.1:3000/path?q=1", false},
		{"http://127.0.0.1:8080/", "http://127.0.0.1:8080/", false},
		{"http://[::1]:3000/x", "http://[::1]:3000/x", false},
		{"http://localhost", "http://127.0.0.1:80", false},
		{"https://localhost:3000", "", true},
		{"http://example.com:3000", "", true},
		{"http://localhost.evil.com:3000", "", true},
		{"http://user:pass@localhost:3000", "", true},
		{"http://127.0.0.2:3000", "", true},
		{"http://localhost:99999", "", true},
	}
	for _, test := range tests {
		got, err := validatedLoopbackURL(test.raw)
		if test.wantErr {
			if err == nil {
				t.Fatalf("%q: expected error, got %v", test.raw, got)
			}
			continue
		}
		if err != nil {
			t.Fatalf("%q: %v", test.raw, err)
		}
		if got.String() != test.want {
			t.Fatalf("%q: got %q want %q", test.raw, got.String(), test.want)
		}
	}
}

func TestProxyLoopbackForwardsRequestsAndRedirects(t *testing.T) {
	h, srv, token := fixture(t)
	id := addPreviewSession(t, h, t.TempDir())

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/hello":
			w.Header().Set("X-Test", "ok")
			w.Header().Add("Set-Cookie", "a=1; Path=/")
			w.Header().Add("Set-Cookie", "b=2; Path=/")
			_, _ = io.WriteString(w, "hello")
		case "/echo":
			body, _ := io.ReadAll(r.Body)
			w.Header().Set("X-Seen-Cookie", r.Header.Get("Cookie"))
			_, _ = io.WriteString(w, r.Method+":"+string(body))
		case "/redirect":
			http.Redirect(w, r, "/hello", http.StatusFound)
		case "/big":
			_, _ = w.Write(make([]byte, maxProxyPayloadBytes+16))
		default:
			http.NotFound(w, r)
		}
	}))
	defer upstream.Close()

	proxy := func(url, method, body string, headers map[string][]string) (int, map[string]any) {
		return request(t, srv, token, "POST", "/v1/sessions/"+id+"/proxy", map[string]any{
			"url":     url,
			"method":  method,
			"headers": headers,
			"body":    body,
		})
	}

	status, response := proxy(upstream.URL+"/hello", "GET", "", map[string][]string{
		"Cookie": {"a=1; b=2"},
		"Accept": {"text/plain"},
	})
	if status != 200 || response["status"] != float64(200) {
		t.Fatalf("hello: %d %v", status, response)
	}
	headers, ok := response["headers"].(map[string]any)
	if !ok || headers["X-Test"].([]any)[0] != "ok" {
		t.Fatalf("headers: %v", headers)
	}
	cookies, ok := headers["Set-Cookie"].([]any)
	if !ok || len(cookies) != 2 || cookies[0] != "a=1; Path=/" || cookies[1] != "b=2; Path=/" {
		t.Fatalf("cookies: %v", headers["Set-Cookie"])
	}
	body, err := base64.StdEncoding.DecodeString(response["body"].(string))
	if err != nil || string(body) != "hello" {
		t.Fatalf("body: %q %v", body, err)
	}

	status, response = proxy(upstream.URL+"/echo", "POST", base64.StdEncoding.EncodeToString([]byte("payload")), map[string][]string{
		"Cookie": {"session=abc"},
	})
	body, _ = base64.StdEncoding.DecodeString(response["body"].(string))
	if status != 200 || string(body) != "POST:payload" {
		t.Fatalf("echo: %d %q", status, body)
	}
	headers = response["headers"].(map[string]any)
	if headers["X-Seen-Cookie"].([]any)[0] != "session=abc" {
		t.Fatalf("forwarded cookie: %v", headers)
	}

	status, response = proxy(upstream.URL+"/redirect", "GET", "", nil)
	if status != 200 || response["status"] != float64(http.StatusFound) {
		t.Fatalf("redirect: %d %v", status, response)
	}
	headers = response["headers"].(map[string]any)
	if headers["Location"].([]any)[0] != "/hello" {
		t.Fatalf("redirect location: %v", headers)
	}

	status, response = proxy(upstream.URL+"/big", "GET", "", nil)
	if status != 502 || errorCodeFromResponse(response) != "PROXY_RESPONSE_TOO_LARGE" {
		t.Fatalf("big: %d %v", status, response)
	}

	status, response = proxy("http://example.com/", "GET", "", nil)
	if status != 400 || errorCodeFromResponse(response) != "INVALID_REQUEST" {
		t.Fatalf("external: %d %v", status, response)
	}

	status, response = proxy(upstream.URL+"/hello", "TRACE", "", nil)
	if status != 400 || errorCodeFromResponse(response) != "INVALID_REQUEST" {
		t.Fatalf("method: %d %v", status, response)
	}
}

func errorCodeFromResponse(response map[string]any) string {
	detail, ok := response["error"].(map[string]any)
	if !ok {
		return ""
	}
	code, _ := detail["code"].(string)
	return strings.ToUpper(code)
}
