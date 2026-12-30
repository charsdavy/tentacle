package main

import (
	"crypto/sha256"
	"encoding/hex"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestDirectPairingApprovalRejectionExpiryAndRevocation(t *testing.T) {
	h, srv, legacy := fixture(t)
	invite, err := h.PairInvite(srv.URL, "test-pin")
	if err != nil {
		t.Fatal(err)
	}
	token := invite["token"].(string)
	if status, _ := request(t, srv, token, "GET", "/v1/info", nil); status != 401 {
		t.Fatal("invitation granted terminal access")
	}
	if status, _ := request(t, srv, legacy, "POST", "/v1/pairing", nil); status != 401 {
		t.Fatal("regular token bypassed invitation")
	}
	secret := "a-separate-device-secret"
	hash := sha256.Sum256([]byte(secret))
	body := map[string]string{"id": "request-one", "clientId": "phone-one", "name": "Phone", "tokenSHA256": hex.EncodeToString(hash[:])}
	if status, _ := request(t, srv, token, "POST", "/v1/pairing", body); status != 201 {
		t.Fatal("request failed")
	}
	if status, _ := request(t, srv, secret, "GET", "/v1/info", nil); status != 401 {
		t.Fatal("unapproved device authorized")
	}
	if status, _ := request(t, srv, token, "POST", "/v1/pairing", body); status != 200 {
		t.Fatal("idempotent retry failed")
	}
	body["clientId"] = "hijacked"
	if status, _ := request(t, srv, token, "POST", "/v1/pairing", body); status != 409 {
		t.Fatal("request identity changed")
	}
	if err := accessCLI(h.dir, "access-approve", "request-one", ""); err != nil {
		t.Fatal(err)
	}
	if status, result := request(t, srv, token, "GET", "/v1/pairing/request-one", nil); status != 200 || result["status"] != "approved" || result["hostId"] != h.db.HostID {
		t.Fatal("approval not delivered")
	}
	if status, _ := request(t, srv, secret, "GET", "/v1/info", nil); status != 200 {
		t.Fatal("approved device rejected")
	}
	body["id"] = "request-two"
	body["clientId"] = "phone-one"
	if status, _ := request(t, srv, token, "POST", "/v1/pairing", body); status != 409 {
		t.Fatal("existing client identity overwritten")
	}
	if _, err := h.PairInvite(srv.URL, "test-pin"); err != nil {
		t.Fatal(err)
	}
	if status, _ := request(t, srv, token, "GET", "/v1/pairing/request-one", nil); status != 401 {
		t.Fatal("rotated invitation accepted")
	}
	if status, _ := request(t, srv, secret, "GET", "/v1/info", nil); status != 200 {
		t.Fatal("rotation revoked approved device")
	}
	if err := accessCLI(h.dir, "access-revoke", "", "phone-one"); err != nil {
		t.Fatal(err)
	}
	if err := accessCLI(h.dir, "access-approve", "request-one", ""); err == nil {
		t.Fatal("approval replay resurrected device")
	}
	if status, _ := request(t, srv, secret, "GET", "/v1/info", nil); status != 401 {
		t.Fatal("revoked device authorized")
	}
	invite, err = h.PairInvite(srv.URL, "test-pin")
	if err != nil {
		t.Fatal(err)
	}
	token = invite["token"].(string)
	body["clientId"] = "phone-two"
	if status, _ := request(t, srv, token, "POST", "/v1/pairing", body); status != 201 {
		t.Fatal("second request failed")
	}
	if err := accessCLI(h.dir, "access-reject", "request-two", ""); err != nil {
		t.Fatal(err)
	}
	if status, result := request(t, srv, token, "GET", "/v1/pairing/request-two", nil); status != 200 || result["status"] != "rejected" {
		t.Fatal("rejection not delivered")
	}
	body["id"] = "request-expired"
	body["clientId"] = "phone-expired"
	if status, _ := request(t, srv, token, "POST", "/v1/pairing", body); status != 201 {
		t.Fatal("expiry setup failed")
	}
	grant, err := accessRead(h.dir, "access-requests", body["id"])
	if err != nil {
		t.Fatal(err)
	}
	grant.Expires = time.Now().Add(-time.Second)
	if err := atomicJSON(filepath.Join(h.dir, "access-requests", grant.ID+".json"), grant); err != nil {
		t.Fatal(err)
	}
	if err := accessCLI(h.dir, "access-approve", grant.ID, ""); err == nil {
		t.Fatal("expired request approved")
	}
	if status, _ := request(t, srv, token, "GET", "/v1/pairing/"+grant.ID, nil); status != 404 {
		t.Fatal("expired request returned")
	}
	sum := sha256.Sum256([]byte(token))
	if err := atomicJSON(filepath.Join(h.dir, "pairing-invitation.json"), pairingInvitation{hex.EncodeToString(sum[:]), time.Now().Add(-time.Second)}); err != nil {
		t.Fatal(err)
	}
	if status, _ := request(t, srv, token, "POST", "/v1/pairing", body); status != 401 {
		t.Fatal("expired invitation accepted")
	}
}

type observingReader struct {
	*strings.Reader
	beforeRead func()
}

func (r *observingReader) Read(b []byte) (int, error) {
	r.beforeRead()
	return r.Reader.Read(b)
}

func TestPairingReadsBodyOutsideRevocationLock(t *testing.T) {
	dir := t.TempDir()
	h := &Host{dir: dir}
	invitation, err := h.PairInvite("https://localhost", "pin")
	if err != nil {
		t.Fatal(err)
	}
	lock, err := os.OpenFile(filepath.Join(dir, "access.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		t.Fatal(err)
	}
	defer lock.Close()
	observed := false
	body := &observingReader{strings.NewReader("{}"), func() {
		observed = true
		if err := syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
			t.Fatal("request body read under access.lock")
		}
		_ = syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	}}
	req := httptest.NewRequest("POST", "/v1/pairing", body)
	req.Header.Set("Authorization", "Bearer "+invitation["token"].(string))
	rec := httptest.NewRecorder()
	h.pairing(rec, req)
	if !observed || rec.Code != 400 {
		t.Fatalf("unexpected read=%t status=%d", observed, rec.Code)
	}
}
