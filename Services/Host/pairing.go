package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

type pairingInvitation struct {
	TokenSHA256 string    `json:"tokenSHA256"`
	Expires     time.Time `json:"expiresAt"`
}

// An invitation can only request pairing; it cannot access terminals.
func (h *Host) PairInvite(baseURL, pin string) (map[string]any, error) {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return nil, err
	}
	token := "pair_" + base64.RawURLEncoding.EncodeToString(raw)
	hash := sha256.Sum256([]byte(token))
	invitation := pairingInvitation{hex.EncodeToString(hash[:]), time.Now().Add(10 * time.Minute)}
	if err := atomicJSON(filepath.Join(h.dir, "pairing-invitation.json"), invitation); err != nil {
		return nil, err
	}
	return map[string]any{"baseURL": baseURL, "hostId": h.db.HostID, "certificateSHA256": pin, "token": token}, nil
}

func (h *Host) invitationAuthorized(r *http.Request) bool {
	header := r.Header.Get("Authorization")
	if !strings.HasPrefix(header, "Bearer pair_") {
		return false
	}
	data, err := os.ReadFile(filepath.Join(h.dir, "pairing-invitation.json"))
	var invitation pairingInvitation
	if err != nil || json.Unmarshal(data, &invitation) != nil || !time.Now().Before(invitation.Expires) {
		return false
	}
	hash := sha256.Sum256([]byte(strings.TrimPrefix(header, "Bearer ")))
	return subtle.ConstantTimeCompare([]byte(hex.EncodeToString(hash[:])), []byte(invitation.TokenSHA256)) == 1
}

func (h *Host) pairing(w http.ResponseWriter, r *http.Request) {
	// No client I/O under the same file lock used by approval and revocation.
	post := r.URL.Path == "/v1/pairing" && r.Method == "POST"
	var meta clientMetadata
	var input struct {
		ID          string `json:"id"`
		ClientID    string `json:"clientId"`
		Name        string `json:"name"`
		DeviceModel string `json:"deviceModel,omitempty"`
		Platform    string `json:"platform,omitempty"`
		TokenSHA256 string `json:"tokenSHA256"`
	}
	if post {
		if !decode(w, r, &input) {
			return
		}
		headerMeta := clientMetadataFromRequest(r)
		meta = clientMetadata{
			Name:        sanitizeClientField(input.Name, 128),
			DeviceModel: sanitizeClientField(input.DeviceModel, 128),
			Platform:    sanitizePlatform(input.Platform),
		}.mergeFallback(headerMeta)
		input.Name = sanitizeClientField(input.Name, 128)
		rawHash, err := hex.DecodeString(input.TokenSHA256)
		if strings.HasPrefix(input.ID, "tsnode-") || strings.HasPrefix(input.ClientID, "tsnode-") || !safeAccessID(input.ID) || !safeAccessID(input.ClientID) || input.Name == "" || len(input.Name) > 128 || err != nil || len(rawHash) != 32 {
			fail(w, 400, "INVALID_REQUEST", "Invalid pairing request")
			return
		}
	}
	lock, err := os.OpenFile(filepath.Join(h.dir, "access.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		fail(w, 500, "UNKNOWN_RESULT", "Cannot open pairing state")
		return
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		fail(w, 500, "UNKNOWN_RESULT", "Cannot lock pairing state")
		return
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	if !h.invitationAuthorized(r) {
		fail(w, 401, "UNAUTHORIZED", "Pairing invitation expired; generate a new QR code on the Mac")
		return
	}

	if post {
		for _, request := range accessList(h.dir, "access-requests") {
			if time.Now().After(request.Expires) {
				_ = os.Remove(filepath.Join(h.dir, "access-requests", request.ID+".json"))
			}
		}
		if existing, err := accessRead(h.dir, "access-requests", input.ID); err == nil {
			if existing.ClientID != input.ClientID || existing.TokenSHA256 != input.TokenSHA256 || existing.Name != input.Name {
				fail(w, 409, "INVALID_REQUEST", "Pairing request identity changed")
				return
			}
			writeJSON(w, 200, map[string]string{"id": existing.ID, "status": existing.Status, "hostId": h.db.HostID})
			return
		}
		if _, err := accessRead(h.dir, "access-clients", input.ClientID); !errors.Is(err, os.ErrNotExist) {
			fail(w, 409, "INVALID_REQUEST", "Client identity already exists")
			return
		}
		if len(accessList(h.dir, "access-requests")) >= 100 {
			fail(w, 429, "RESOURCE_EXHAUSTED", "Too many pairing requests")
			return
		}
		grant := accessGrant{
			ID: input.ID, ClientID: input.ClientID, Name: input.Name,
			DeviceModel: meta.DeviceModel, Platform: meta.Platform,
			TokenSHA256: strings.ToLower(input.TokenSHA256), HostID: h.db.HostID,
			Expires: time.Now().Add(10 * time.Minute), Status: "pending",
		}
		if err := os.MkdirAll(filepath.Join(h.dir, "access-requests"), 0700); err != nil {
			fail(w, 500, "UNKNOWN_RESULT", "Cannot save pairing request")
			return
		}
		if err := atomicJSON(filepath.Join(h.dir, "access-requests", input.ID+".json"), grant); err != nil {
			fail(w, 500, "UNKNOWN_RESULT", "Cannot save pairing request")
			return
		}
		writeJSON(w, 201, map[string]string{"id": grant.ID, "status": grant.Status, "hostId": h.db.HostID})
		return
	}
	if r.Method == "GET" && strings.HasPrefix(r.URL.Path, "/v1/pairing/") {
		id := strings.TrimPrefix(r.URL.Path, "/v1/pairing/")
		grant, err := accessRead(h.dir, "access-requests", id)
		if err != nil || time.Now().After(grant.Expires) {
			fail(w, 404, "INVALID_REQUEST", "Pairing request expired")
			return
		}
		writeJSON(w, 200, map[string]string{"id": grant.ID, "status": grant.Status, "hostId": h.db.HostID})
		return
	}
	fail(w, 404, "INVALID_REQUEST", "Unknown pairing route")
}
