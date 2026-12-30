package main

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"
	"unicode"
	"unicode/utf8"

	"tailscale.com/tailcfg"
)

const (
	headerClientName     = "X-Tentacle-Client-Name"
	headerClientModel    = "X-Tentacle-Client-Model"
	headerClientPlatform = "X-Tentacle-Client-Platform"
)

type accessGrant struct {
	NodeUserID      tailcfg.UserID `json:"tailscaleUserId,omitempty"`
	NodeID          string         `json:"tailscaleNodeId,omitempty"`
	ID              string         `json:"id"`
	ClientID        string         `json:"clientId"`
	Name            string         `json:"name"`
	DeviceModel     string         `json:"deviceModel,omitempty"`
	Platform        string         `json:"platform,omitempty"`
	TokenSHA256     string         `json:"tokenSHA256"`
	HostID          string         `json:"hostId"`
	Expires         time.Time      `json:"expiresAt"`
	LastConnectedAt *time.Time     `json:"lastConnectedAt,omitempty"`
	Status          string         `json:"status"`
}

type clientMetadata struct {
	Name        string
	DeviceModel string
	Platform    string
}

type clientTouchState struct {
	lastWrite   time.Time
	name        string
	deviceModel string
	platform    string
}

func sanitizeClientField(raw string, maxBytes int) string {
	cleaned := strings.Map(func(r rune) rune {
		if r == '\n' || r == '\r' || r == '\t' || unicode.IsControl(r) {
			return ' '
		}
		return r
	}, raw)
	cleaned = strings.TrimSpace(cleaned)
	if cleaned == "" || maxBytes <= 0 {
		return ""
	}
	if len(cleaned) <= maxBytes {
		return cleaned
	}
	var b strings.Builder
	b.Grow(maxBytes)
	for _, r := range cleaned {
		rl := utf8.RuneLen(r)
		if rl < 0 || b.Len()+rl > maxBytes {
			break
		}
		b.WriteRune(r)
	}
	return strings.TrimSpace(b.String())
}

func sanitizePlatform(raw string) string {
	s := sanitizeClientField(raw, 32)
	switch strings.ToLower(s) {
	case "macos":
		return "macOS"
	case "ios":
		return "iOS"
	case "ipados":
		return "iPadOS"
	default:
		return s
	}
}

func decodeClientHeader(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	if decoded, err := url.PathUnescape(raw); err == nil {
		return decoded
	}
	return raw
}

func clientMetadataFromRequest(r *http.Request) clientMetadata {
	if r == nil {
		return clientMetadata{}
	}
	return clientMetadata{
		Name:        sanitizeClientField(decodeClientHeader(r.Header.Get(headerClientName)), 128),
		DeviceModel: sanitizeClientField(decodeClientHeader(r.Header.Get(headerClientModel)), 128),
		Platform:    sanitizePlatform(decodeClientHeader(r.Header.Get(headerClientPlatform))),
	}
}

func (m clientMetadata) mergeFallback(fallback clientMetadata) clientMetadata {
	out := m
	if out.Name == "" {
		out.Name = fallback.Name
	}
	if out.DeviceModel == "" {
		out.DeviceModel = fallback.DeviceModel
	}
	if out.Platform == "" {
		out.Platform = fallback.Platform
	}
	return out
}

func safeAccessID(id string) bool {
	if id == "" || len(id) > 128 {
		return false
	}
	for _, c := range id {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
			return false
		}
	}
	return true
}
func accessRead(dir, kind, id string) (accessGrant, error) {
	var v accessGrant
	if !safeAccessID(id) {
		return v, errors.New("invalid access ID")
	}
	b, e := os.ReadFile(filepath.Join(dir, kind, id+".json"))
	if e == nil {
		e = json.Unmarshal(b, &v)
	}
	return v, e
}
func accessList(dir, kind string) []accessGrant {
	out := []accessGrant{}
	entries, _ := os.ReadDir(filepath.Join(dir, kind))
	for _, entry := range entries {
		v, e := accessRead(dir, kind, strings.TrimSuffix(entry.Name(), ".json"))
		if e == nil {
			out = append(out, v)
		}
	}
	return out
}
func approvedClients(dir string) []accessGrant {
	clients := []accessGrant{}
	for _, grant := range accessList(dir, "access-clients") {
		if grant.Status == "approved" {
			clients = append(clients, grant)
		}
	}
	sort.Slice(clients, func(i, j int) bool {
		a, b := clients[i], clients[j]
		switch {
		case a.LastConnectedAt != nil && b.LastConnectedAt != nil:
			if !a.LastConnectedAt.Equal(*b.LastConnectedAt) {
				return a.LastConnectedAt.After(*b.LastConnectedAt)
			}
		case a.LastConnectedAt != nil:
			return true
		case b.LastConnectedAt != nil:
			return false
		}
		if a.Name != b.Name {
			return strings.ToLower(a.Name) < strings.ToLower(b.Name)
		}
		return a.ClientID < b.ClientID
	})
	return clients
}

// Older automatically issued grants only recorded the client-supplied identity.
// Their node cannot be inferred from a new request. Require local approval when
// binding an unfamiliar node on a Host with such records.
func (g accessGrant) unboundGrant() bool {
	return g.NodeID == "" && g.ID == g.ClientID && !strings.HasPrefix(g.ClientID, "local-desktop-")
}

func pendingAccess(dir string) []accessGrant {
	pending := []accessGrant{}
	for _, request := range accessList(dir, "access-requests") {
		if request.Status == "pending" && time.Now().Before(request.Expires) {
			pending = append(pending, request)
		}
	}
	return pending
}
func accessCLI(dir, command, id, client string) error {
	lock, e := os.OpenFile(filepath.Join(dir, "access.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if e != nil {
		return e
	}
	defer lock.Close()
	if e = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); e != nil {
		return e
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)

	switch command {
	case "access-list":
		return json.NewEncoder(os.Stdout).Encode(map[string]any{"requests": pendingAccess(dir), "clients": approvedClients(dir)})
	case "access-approve", "access-reject":
		v, e := accessRead(dir, "access-requests", id)
		if e != nil {
			return e
		}
		if v.Status != "pending" {
			return errors.New("request already decided")
		}
		if time.Now().After(v.Expires) {
			return errors.New("request expired")
		}
		if command == "access-approve" && len(approvedClients(dir)) >= 100 {
			if old, e := accessRead(dir, "access-clients", v.ClientID); e != nil || old.Status != "approved" {
				return errors.New("client limit reached")
			}
		}
		v.Status = "approved"
		if command == "access-reject" {
			v.Status = "rejected"
		}
		if e = os.MkdirAll(filepath.Join(dir, "access-clients"), 0700); e != nil {
			return e
		}
		if v.Status == "approved" {
			if e = atomicJSON(filepath.Join(dir, "access-clients", v.ClientID+".json"), v); e != nil {
				return e
			}
		}
		return atomicJSON(filepath.Join(dir, "access-requests", v.ID+".json"), v)
	case "access-revoke":
		if !safeAccessID(client) {
			return errors.New("invalid client ID")
		}
		grant, err := accessRead(dir, "access-clients", client)
		if os.IsNotExist(err) {
			return nil
		}
		if err != nil {
			return err
		}
		path := filepath.Join(dir, "access-clients", client+".json")
		if grant.NodeID != "" || grant.unboundGrant() {
			grant.Status = "revoked"
			grant.TokenSHA256 = ""
			return atomicJSON(path, grant)
		}
		return os.Remove(path)
	}
	return errors.New("unknown access command")
}

var errApprovalRequired = errors.New("approve this device on the Mac, then reconnect")

// writeApprovedAccessGrant atomically saves or updates an approved client grant under access.lock.
func writeApprovedAccessGrant(dir, id, clientID, name, tokenSHA256, hostID, nodeID string) error {
	return writeApprovedAccessGrantWithMetadata(dir, id, clientID, name, tokenSHA256, hostID, tailscalePeerIdentity{NodeID: nodeID}, clientMetadata{})
}

func writeApprovedAccessGrantWithMetadata(dir, id, clientID, name, tokenSHA256, hostID string, peer tailscalePeerIdentity, meta clientMetadata) error {
	nodeID := peer.NodeID
	if id == "" {
		id = clientID
	}
	name = sanitizeClientField(name, 128)
	deviceModel := sanitizeClientField(meta.DeviceModel, 128)
	platform := sanitizePlatform(meta.Platform)
	tokenSHA256 = strings.ToLower(strings.TrimSpace(tokenSHA256))
	rawHash, e := hex.DecodeString(tokenSHA256)
	if !safeAccessID(id) || !safeAccessID(clientID) || name == "" || len(name) > 128 || e != nil || len(rawHash) != 32 || hostID == "" {
		return errors.New("invalid access grant parameters")
	}

	lock, e := os.OpenFile(filepath.Join(dir, "access.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if e != nil {
		return e
	}
	defer lock.Close()
	if e = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); e != nil {
		return e
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)

	existing, err := accessRead(dir, "access-clients", clientID)
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	if deviceModel == "" {
		deviceModel = existing.DeviceModel
	}
	if platform == "" {
		platform = existing.Platform
	}
	now := time.Now().UTC().Truncate(time.Second)
	grant := accessGrant{
		ID: id, ClientID: clientID, Name: name, DeviceModel: deviceModel, Platform: platform,
		TokenSHA256: tokenSHA256, HostID: hostID, NodeID: nodeID, NodeUserID: peer.UserID, LastConnectedAt: &now, Status: "approved",
	}
	if nodeID != "" && (existing.NodeID != nodeID || existing.Status != "approved") {
		needsApproval := existing.Status == "revoked"
		for _, previous := range accessList(dir, "access-clients") {
			if previous.unboundGrant() {
				needsApproval = true
				break
			}
		}
		if needsApproval {
			// The verified node has one pending decision, regardless of how many
			// installations or client-supplied IDs it presents.
			if len(pendingAccess(dir)) >= 100 {
				if _, err := accessRead(dir, "access-requests", clientID); err != nil {
					return errors.New("pending request limit reached")
				}
			}
			grant.Status = "pending"
			grant.LastConnectedAt = nil
			grant.Expires = time.Now().Add(10 * time.Minute)
			if err := os.MkdirAll(filepath.Join(dir, "access-requests"), 0700); err != nil {
				return err
			}
			if err := atomicJSON(filepath.Join(dir, "access-requests", clientID+".json"), grant); err != nil {
				return err
			}
			return errApprovalRequired
		}
	}
	if existing.Status != "approved" && len(approvedClients(dir)) >= 100 {
		return errors.New("client limit reached")
	}
	if e = os.MkdirAll(filepath.Join(dir, "access-clients"), 0700); e != nil {
		return e
	}
	return atomicJSON(filepath.Join(dir, "access-clients", grant.ClientID+".json"), grant)
}

// accessGrantCLI approves a remote device token hash directly without requiring a relay server.
func accessGrantCLI(dir string, in io.Reader, out io.Writer) error {
	var input struct {
		ID          string `json:"id"`
		ClientID    string `json:"clientId"`
		Name        string `json:"name"`
		DeviceModel string `json:"deviceModel,omitempty"`
		Platform    string `json:"platform,omitempty"`
		TokenSHA256 string `json:"tokenSHA256"`
	}
	d := json.NewDecoder(io.LimitReader(in, 8*1024))
	d.DisallowUnknownFields()
	if e := d.Decode(&input); e != nil {
		return errors.New("invalid access grant input")
	}

	b, e := os.ReadFile(filepath.Join(dir, "state.json"))
	if e != nil {
		return errors.New("start host before granting device access")
	}
	var db database
	if e = json.Unmarshal(b, &db); e != nil || db.HostID == "" {
		return errors.New("invalid host state")
	}
	_, pin, e := ensureTLS(dir)
	if e != nil {
		return e
	}
	meta := clientMetadata{DeviceModel: input.DeviceModel, Platform: input.Platform}
	if e = writeApprovedAccessGrantWithMetadata(dir, input.ID, input.ClientID, input.Name, input.TokenSHA256, db.HostID, tailscalePeerIdentity{}, meta); e != nil {
		return e
	}
	return json.NewEncoder(out).Encode(map[string]string{
		"hostId":            db.HostID,
		"certificateSHA256": pin,
	})
}

// Legacy automatic IDs predate the verified node field. They need a fresh
// authorization. Local desktop, SSH and ordinary invitation grants stay independent.
func (g accessGrant) tailscaleOnly() bool {
	return g.NodeID != "" || g.NodeUserID != 0 || strings.HasPrefix(g.ClientID, "tsnode-") ||
		(g.unboundGrant() && strings.HasPrefix(g.ClientID, "ts-"))
}

func (g accessGrant) acceptsPeer(peer tailscalePeerIdentity) bool {
	return !g.tailscaleOnly() || (peer.NodeID != "" && peer.UserID != 0 &&
		peer.NodeID == g.NodeID && peer.UserID == g.NodeUserID)
}

// Retain revocation tombstones so logout cannot silently undo an explicit revoke.
func invalidateTailscaleGrants(dir string) error {
	lock, err := os.OpenFile(filepath.Join(dir, "access.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	for _, kind := range []string{"access-requests", "access-clients"} {
		entries, err := os.ReadDir(filepath.Join(dir, kind))
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return err
		}
		for _, entry := range entries {
			if !strings.HasSuffix(entry.Name(), ".json") {
				continue
			}
			grant, err := accessRead(dir, kind, strings.TrimSuffix(entry.Name(), ".json"))
			if err != nil {
				return err
			}
			if grant.tailscaleOnly() && grant.Status != "revoked" {
				if err = os.Remove(filepath.Join(dir, kind, entry.Name())); err != nil {
					return err
				}
			}
		}
	}
	return nil
}

func (h *Host) findAuthorizedClient(token string, peer tailscalePeerIdentity) (*accessGrant, bool) {
	sum := sha256.Sum256([]byte(token))
	hash := hex.EncodeToString(sum[:])
	for _, v := range accessList(h.dir, "access-clients") {
		if v.HostID == h.db.HostID && v.Status == "approved" && v.acceptsPeer(peer) && subtle.ConstantTimeCompare([]byte(v.TokenSHA256), []byte(hash)) == 1 {
			grant := v
			return &grant, true
		}
	}
	return nil, false
}

func (h *Host) clientAuthorized(token string) bool {
	_, ok := h.findAuthorizedClient(token, tailscalePeerIdentity{})
	return ok
}

func (h *Host) touchClientGrant(grant *accessGrant, meta clientMetadata) {
	if grant == nil || !safeAccessID(grant.ClientID) {
		return
	}
	now := time.Now().UTC().Truncate(time.Second)
	interval := h.touchInterval
	if interval <= 0 {
		interval = 30 * time.Second
	}

	effectiveName := grant.Name
	if meta.Name != "" {
		effectiveName = meta.Name
	}
	effectiveModel := grant.DeviceModel
	if meta.DeviceModel != "" {
		effectiveModel = meta.DeviceModel
	}
	effectivePlatform := grant.Platform
	if meta.Platform != "" {
		effectivePlatform = meta.Platform
	}

	metadataChanged := effectiveName != grant.Name || effectiveModel != grant.DeviceModel || effectivePlatform != grant.Platform

	h.touchMu.Lock()
	if h.clientTouch == nil {
		h.clientTouch = map[string]clientTouchState{}
	}
	prev, seen := h.clientTouch[grant.ClientID]
	needsWrite := grant.LastConnectedAt == nil || metadataChanged || !seen || now.Sub(prev.lastWrite) >= interval ||
		prev.name != effectiveName || prev.deviceModel != effectiveModel || prev.platform != effectivePlatform
	h.touchMu.Unlock()
	if !needsWrite {
		return
	}

	lock, err := os.OpenFile(filepath.Join(h.dir, "access.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)

	current, err := accessRead(h.dir, "access-clients", grant.ClientID)
	if err != nil || current.Status != "approved" || current.HostID != h.db.HostID || subtle.ConstantTimeCompare([]byte(current.TokenSHA256), []byte(grant.TokenSHA256)) != 1 {
		return
	}
	if meta.Name != "" {
		current.Name = meta.Name
	}
	if meta.DeviceModel != "" {
		current.DeviceModel = meta.DeviceModel
	}
	if meta.Platform != "" {
		current.Platform = meta.Platform
	}
	current.LastConnectedAt = &now
	if err = atomicJSON(filepath.Join(h.dir, "access-clients", current.ClientID+".json"), current); err != nil {
		return
	}

	h.touchMu.Lock()
	h.clientTouch[current.ClientID] = clientTouchState{
		lastWrite:   now,
		name:        current.Name,
		deviceModel: current.DeviceModel,
		platform:    current.Platform,
	}
	h.touchMu.Unlock()
}
