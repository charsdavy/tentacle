package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLocalAuthorizationPreservesPairingAndOtherClients(t *testing.T) {
	h, _, token := fixture(t)
	before, err := os.ReadFile(filepath.Join(h.dir, "token.sha256"))
	if err != nil {
		t.Fatal(err)
	}
	runtime := runtimeInfo{PID: os.Getpid(), Start: processStart(os.Getpid()), BaseURL: "https://0.0.0.0:8443", HostID: h.db.HostID}
	if err := atomicJSON(filepath.Join(h.dir, "runtime.json"), runtime); err != nil {
		t.Fatal(err)
	}
	for _, credential := range []string{"first-local-client", "second-local-client"} {
		sum := sha256.Sum256([]byte(credential))
		input := `{"tokenSHA256":"` + hex.EncodeToString(sum[:]) + `"}`
		var output bytes.Buffer
		if err := authorizeLocal(h.dir, strings.NewReader(input), &output); err != nil {
			t.Fatal(err)
		}
		var result map[string]string
		if err := json.Unmarshal(output.Bytes(), &result); err != nil {
			t.Fatal(err)
		}
		if result["baseURL"] != "https://127.0.0.1:8443" || result["hostId"] != h.db.HostID || len(result["certificateSHA256"]) != 64 {
			t.Fatal("invalid local endpoint")
		}
		if !h.clientAuthorized(credential) {
			t.Fatal("local grant not usable")
		}
	}
	if !h.clientAuthorized("first-local-client") {
		t.Fatal("second client revoked first")
	}
	after, _ := os.ReadFile(filepath.Join(h.dir, "token.sha256"))
	if !bytes.Equal(before, after) || token == "" {
		t.Fatal("shared pairing changed")
	}
	if err := authorizeLocal(h.dir, strings.NewReader(`{"tokenSHA256":"invalid"}`), &bytes.Buffer{}); err == nil {
		t.Fatal("invalid credential accepted")
	}
}
