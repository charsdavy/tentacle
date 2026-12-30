package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	maxProxyPayloadBytes = 8 << 20
	proxyRequestTimeout  = 20 * time.Second
	proxyDialTimeout     = 5 * time.Second
)

var errInvalidProxyURL = errors.New("invalid proxy URL")

type proxyRequest struct {
	URL     string              `json:"url"`
	Method  string              `json:"method"`
	Headers map[string][]string `json:"headers"`
	Body    string              `json:"body"`
}

type proxyResponse struct {
	Status  int                 `json:"status"`
	Headers map[string][]string `json:"headers"`
	Body    string              `json:"body"`
}

// proxyLoopback performs one HTTP request against a loopback-only upstream.
// Redirects are returned to the client instead of followed; WebKit then follows
// them through the same local proxy, preserving the localhost origin.
func (h *Host) proxyLoopback(w http.ResponseWriter, r *http.Request, id string) {
	var input proxyRequest
	if !decodeWithLimit(w, r, &input, 16<<20) {
		return
	}
	h.mu.Lock()
	_, exists := h.db.Sessions[id]
	h.mu.Unlock()
	if !exists {
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
		return
	}
	method := strings.ToUpper(strings.TrimSpace(input.Method))
	switch method {
	case "GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS":
	default:
		fail(w, 400, "INVALID_REQUEST", "Unsupported proxy method")
		return
	}

	target, hostHeader, dialHosts, port, err := resolveLoopbackTarget(input.URL)
	if err != nil {
		fail(w, 400, "INVALID_REQUEST", "Only http loopback URLs can be proxied")
		return
	}

	var body []byte
	if method != "GET" && method != "HEAD" && input.Body != "" {
		body, err = base64.StdEncoding.DecodeString(input.Body)
		if err != nil {
			fail(w, 400, "INVALID_REQUEST", "Invalid proxy body")
			return
		}
		if len(body) > maxProxyPayloadBytes {
			fail(w, 413, "FILE_TOO_LARGE", "Proxy request body is too large")
			return
		}
	}

	ctx, cancel := context.WithTimeout(r.Context(), proxyRequestTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, method, target.String(), bytes.NewReader(body))
	if err != nil {
		fail(w, 400, "INVALID_REQUEST", "Invalid proxy request")
		return
	}
	if hostHeader != "" {
		req.Host = hostHeader
	}
	req.Header = filterProxyHeaders(input.Headers)

	dialer := &net.Dialer{Timeout: proxyDialTimeout}
	transport := &http.Transport{
		Proxy: nil,
		DialContext: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
			var lastErr error
			for _, host := range dialHosts {
				conn, dialErr := dialer.DialContext(dialCtx, "tcp", net.JoinHostPort(host, port))
				if dialErr == nil {
					return conn, nil
				}
				lastErr = dialErr
			}
			return nil, lastErr
		},
		DisableKeepAlives:  true,
		ForceAttemptHTTP2:  false,
		DisableCompression: false,
	}
	client := &http.Client{
		Transport: transport,
		Timeout:   proxyRequestTimeout,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	resp, err := client.Do(req)
	if err != nil {
		fail(w, 502, "PROXY_FAILED", "Could not reach the loopback service")
		return
	}
	defer resp.Body.Close()

	if resp.ContentLength > maxProxyPayloadBytes {
		fail(w, 502, "PROXY_RESPONSE_TOO_LARGE", "Loopback response is too large")
		return
	}

	data, err := io.ReadAll(io.LimitReader(resp.Body, maxProxyPayloadBytes+1))
	if err != nil {
		fail(w, 502, "PROXY_FAILED", "Could not read the loopback response")
		return
	}
	if len(data) > maxProxyPayloadBytes {
		fail(w, 502, "PROXY_RESPONSE_TOO_LARGE", "Loopback response is too large")
		return
	}

	nominatedResp := connectionNominatedHeaders(resp.Header)
	headers := make(map[string][]string)
	for name, values := range resp.Header {
		lower := strings.ToLower(name)
		if isHopByHopProxyHeader(name) || nominatedResp[lower] {
			continue
		}
		if lower == "content-length" && method != "HEAD" {
			continue
		}
		headers[name] = append([]string(nil), values...)
	}
	writeJSON(w, 200, proxyResponse{
		Status:  resp.StatusCode,
		Headers: headers,
		Body:    base64.StdEncoding.EncodeToString(data),
	})
}

func resolveLoopbackTarget(raw string) (*url.URL, string, []string, string, error) {
	original, err := url.Parse(strings.TrimSpace(raw))
	if err != nil {
		return nil, "", nil, "", errInvalidProxyURL
	}
	origHost := strings.ToLower(original.Hostname())
	origPort := original.Port()

	target, err := validatedLoopbackURL(raw)
	if err != nil {
		return nil, "", nil, "", err
	}
	port := target.Port()
	var dialHosts []string
	var hostHeader string
	switch origHost {
	case "localhost":
		dialHosts = []string{"127.0.0.1", "::1"}
		if origPort == "" || origPort == "80" {
			hostHeader = "localhost"
		} else {
			hostHeader = net.JoinHostPort("localhost", origPort)
		}
	case "127.0.0.1", "0.0.0.0":
		dialHosts = []string{"127.0.0.1"}
	case "::1":
		dialHosts = []string{"::1"}
	default:
		return nil, "", nil, "", errInvalidProxyURL
	}
	return target, hostHeader, dialHosts, port, nil
}

func validatedLoopbackURL(raw string) (*url.URL, error) {
	parsed, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || parsed.Host == "" || parsed.User != nil {
		return nil, errInvalidProxyURL
	}
	if !strings.EqualFold(parsed.Scheme, "http") {
		return nil, errInvalidProxyURL
	}
	host := strings.ToLower(parsed.Hostname())
	var dialHost string
	switch host {
	case "localhost", "127.0.0.1", "0.0.0.0":
		dialHost = "127.0.0.1"
	case "::1":
		dialHost = "::1"
	default:
		return nil, errInvalidProxyURL
	}
	port := parsed.Port()
	if port == "" {
		port = "80"
	}
	portNumber, err := strconv.Atoi(port)
	if err != nil || portNumber < 1 || portNumber > 65535 {
		return nil, errInvalidProxyURL
	}
	parsed.Host = net.JoinHostPort(dialHost, port)
	parsed.Fragment = ""
	parsed.RawFragment = ""
	return parsed, nil
}

func connectionNominatedHeaders(headers map[string][]string) map[string]bool {
	nominated := map[string]bool{}
	for name, values := range headers {
		if !strings.EqualFold(name, "Connection") {
			continue
		}
		for _, v := range values {
			for _, part := range strings.Split(v, ",") {
				token := strings.ToLower(strings.TrimSpace(part))
				if token != "" {
					nominated[token] = true
				}
			}
		}
	}
	return nominated
}

func filterProxyHeaders(headers map[string][]string) http.Header {
	nominated := connectionNominatedHeaders(headers)
	filtered := make(http.Header)
	for name, values := range headers {
		lower := strings.ToLower(name)
		if isHopByHopProxyHeader(name) || nominated[lower] {
			continue
		}
		if lower == "host" || lower == "content-length" ||
			lower == "accept-encoding" || lower == "expect" {
			continue
		}
		for _, value := range values {
			filtered.Add(name, value)
		}
	}
	return filtered
}

func isHopByHopProxyHeader(name string) bool {
	switch strings.ToLower(name) {
	case "connection", "proxy-connection", "keep-alive", "transfer-encoding",
		"te", "trailer", "upgrade", "proxy-authenticate", "proxy-authorization":
		return true
	default:
		return false
	}
}
