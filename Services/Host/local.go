package main

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// Only the local OS account can invoke this command against its private state
// directory. It never rotates the shared pairing token or authorizes a cloud user.
func authorizeLocal(dir string, input io.Reader, output io.Writer) error {
	var request struct {
		TokenSHA256 string `json:"tokenSHA256"`
		Name        string `json:"name,omitempty"`
		DeviceModel string `json:"deviceModel,omitempty"`
		Platform    string `json:"platform,omitempty"`
	}
	if err := json.NewDecoder(io.LimitReader(input, 2048)).Decode(&request); err != nil {
		return err
	}
	hash, err := hex.DecodeString(request.TokenSHA256)
	if err != nil || len(hash) != 32 {
		return errors.New("invalid local credential digest")
	}
	runtime, err := readRuntime(dir)
	if err != nil || runtime.Start == "" || processStart(runtime.PID) != runtime.Start {
		return errors.New("local host is not running")
	}
	endpoint, err := url.Parse(runtime.BaseURL)
	if err != nil || endpoint.Scheme != "https" {
		return errors.New("local host requires TLS")
	}
	endpoint.Host = net.JoinHostPort("127.0.0.1", endpoint.Port())
	b, err := os.ReadFile(filepath.Join(dir, "state.json"))
	if err != nil {
		return err
	}
	var db database
	if err = json.Unmarshal(b, &db); err != nil {
		return err
	}
	_, pin, err := ensureTLS(dir)
	if err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(dir, "access.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX); err != nil {
		return err
	}
	defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	if err = os.MkdirAll(filepath.Join(dir, "access-clients"), 0700); err != nil {
		return err
	}
	clientID := "local-desktop-" + request.TokenSHA256[:24]
	existing, _ := accessRead(dir, "access-clients", clientID)
	name := sanitizeClientField(request.Name, 128)
	if name == "" {
		if existing.Name != "" {
			name = existing.Name
		} else {
			name = "本机终端"
		}
	}
	deviceModel := sanitizeClientField(request.DeviceModel, 128)
	if deviceModel == "" {
		deviceModel = existing.DeviceModel
	}
	platform := sanitizePlatform(request.Platform)
	if platform == "" {
		platform = existing.Platform
	}
	now := time.Now().UTC().Truncate(time.Second)
	grant := accessGrant{
		ID: clientID, ClientID: clientID, Name: name,
		DeviceModel: deviceModel, Platform: platform,
		TokenSHA256: request.TokenSHA256, HostID: db.HostID,
		LastConnectedAt: &now, Status: "approved",
	}
	if err = atomicJSON(filepath.Join(dir, "access-clients", grant.ClientID+".json"), grant); err != nil {
		return err
	}
	return json.NewEncoder(output).Encode(map[string]string{"hostId": db.HostID, "baseURL": endpoint.String(), "certificateSHA256": pin})
}
