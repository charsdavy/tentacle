package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"net/url"
	"path"
	"strings"
	"time"
)

const (
	maxFetchURLBytes  = 8 << 10
	maxFetchBytes     = 25 << 20
	maxFetchRedirects = 5
	fetchTimeout      = 25 * time.Second
	fetchDialTimeout  = 5 * time.Second
)

var errInvalidFetchURL = errors.New("invalid fetch URL")

// fetchRemoteURL streams an http(s) resource through the Host. Terminal output
// often references addresses that only resolve on the Mac (localhost, private
// DNS, container names); a paired client already holds shell access, so this
// convenience adds no new privilege. Only image-sized GET responses are allowed.
func (h *Host) fetchRemoteURL(w http.ResponseWriter, r *http.Request, id string) {
	raw := r.URL.Query().Get("url")
	if raw == "" || len(raw) > maxFetchURLBytes || strings.ContainsRune(raw, 0) {
		fail(w, 400, "INVALID_REQUEST", "Invalid preview URL")
		return
	}

	h.mu.Lock()
	_, exists := h.db.Sessions[id]
	h.mu.Unlock()
	if !exists {
		fail(w, 404, "SESSION_NOT_FOUND", "Unknown session")
		return
	}

	target, err := validatedFetchURL(raw)
	if err != nil {
		fail(w, 400, "INVALID_REQUEST", "Only HTTPS or loopback HTTP URLs can be fetched")
		return
	}

	if h.fetchSem != nil {
		select {
		case h.fetchSem <- struct{}{}:
			defer func() { <-h.fetchSem }()
		case <-r.Context().Done():
			fail(w, 503, "FETCH_FAILED", "Request cancelled")
			return
		}
	}

	ctx, cancel := context.WithTimeout(r.Context(), fetchTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, target.String(), nil)
	if err != nil {
		fail(w, 400, "INVALID_REQUEST", "Invalid preview URL")
		return
	}
	req.Header.Set("Accept", "image/*,*/*;q=0.8")
	req.Header.Set("User-Agent", "Tentacle/1.0")

	dialer := &net.Dialer{Timeout: fetchDialTimeout}
	client := &http.Client{
		Transport: &http.Transport{
			Proxy: nil,
			DialContext: func(dialCtx context.Context, network, addr string) (net.Conn, error) {
				host, port, splitErr := net.SplitHostPort(addr)
				if splitErr != nil {
					return nil, errInvalidFetchURL
				}
				ips, lookupErr := net.DefaultResolver.LookupIPAddr(dialCtx, host)
				if lookupErr != nil || len(ips) == 0 {
					return nil, lookupErr
				}
				for _, ip := range ips {
					if isBlockedMetadataIP(ip.IP) || (strings.EqualFold(host, "localhost") && !ip.IP.IsLoopback()) {
						return nil, errInvalidFetchURL
					}
				}
				var lastErr error
				for _, ip := range ips {
					conn, dialErr := dialer.DialContext(dialCtx, network, net.JoinHostPort(ip.IP.String(), port))
					if dialErr == nil {
						return conn, nil
					}
					lastErr = dialErr
				}
				return nil, lastErr
			},
			DisableKeepAlives: true,
		},
		Timeout: fetchTimeout,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if len(via) > maxFetchRedirects {
				return fmt.Errorf("stopped after %d redirects", maxFetchRedirects)
			}
			if req.URL.User != nil || req.URL.Hostname() == "" {
				return errInvalidFetchURL
			}
			scheme := strings.ToLower(req.URL.Scheme)
			if _, err := validatedFetchURL(req.URL.String()); err != nil {
				return errInvalidFetchURL
			}
			for _, prev := range via {
				if strings.EqualFold(prev.URL.Scheme, "https") && scheme != "https" {
					return errInvalidFetchURL
				}
			}
			return nil
		},
	}
	resp, err := client.Do(req)
	if err != nil {
		if errors.Is(err, errInvalidFetchURL) {
			fail(w, 400, "INVALID_REQUEST", "The URL redirected to an unsupported address")
			return
		}
		fail(w, 502, "FETCH_FAILED", "Could not fetch the URL")
		return
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		fail(w, 502, "FETCH_FAILED", "The URL did not return a successful response")
		return
	}
	if resp.ContentLength > maxFetchBytes {
		fail(w, 413, "FILE_TOO_LARGE", "The URL response is too large to preview")
		return
	}
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxFetchBytes+1))
	if err != nil {
		fail(w, 502, "FETCH_FAILED", "Could not read the URL response")
		return
	}
	if len(data) > maxFetchBytes {
		fail(w, 413, "FILE_TOO_LARGE", "The URL response is too large to preview")
		return
	}

	contentType := ""
	if rawCT := resp.Header.Get("Content-Type"); rawCT != "" {
		if mediaType, params, parseErr := mime.ParseMediaType(rawCT); parseErr == nil && mediaType != "" {
			contentType = mime.FormatMediaType(mediaType, params)
		}
	}
	if contentType == "" {
		contentType = http.DetectContentType(data)
	}
	fileName := ""
	if final := resp.Request; final != nil && final.URL != nil {
		base := path.Base(final.URL.Path)
		if base != "/" && base != "." && base != ".." {
			fileName = url.PathEscape(base)
		}
	}
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	if fileName != "" {
		w.Header().Set("X-Tentacle-File-Name", fileName)
	}
	w.Header().Set("Content-Length", fmt.Sprintf("%d", len(data)))
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

func validatedFetchURL(raw string) (*url.URL, error) {
	parsed, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || parsed.Host == "" || parsed.User != nil {
		return nil, errInvalidFetchURL
	}
	switch strings.ToLower(parsed.Scheme) {
	case "http":
		if !strings.EqualFold(parsed.Hostname(), "localhost") && !net.ParseIP(parsed.Hostname()).IsLoopback() {
			return nil, errInvalidFetchURL
		}
	case "https":
	default:
		return nil, errInvalidFetchURL
	}
	if parsed.Hostname() == "" {
		return nil, errInvalidFetchURL
	}
	if ip := net.ParseIP(parsed.Hostname()); ip != nil && isBlockedMetadataIP(ip) {
		return nil, errInvalidFetchURL
	}
	return parsed, nil
}

func isBlockedMetadataIP(ip net.IP) bool {
	if ip == nil {
		return false
	}
	if v4 := ip.To4(); v4 != nil {
		// Block cloud instance metadata service (169.254.169.254).
		return v4[0] == 169 && v4[1] == 254 && v4[2] == 169 && v4[3] == 254
	}
	return ip.Equal(net.ParseIP("fd00:ec2::254"))
}
