package main

import (
	"crypto/sha256"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

// Reservations count against quota even while their body is in flight.
// A client-supplied name never participates in filesystem lookup.
const maxAttachmentSize = 100 << 20

var attachmentExtension = regexp.MustCompile("^[.][a-zA-Z0-9]{1,12}$")
var attachmentUUID = regexp.MustCompile("^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$")

type attachmentRecord struct {
	ID        string    `json:"id"`
	Session   string    `json:"session"`
	Owner     [32]byte  `json:"owner"`
	RequestID string    `json:"requestId"`
	Size      int64     `json:"size"`
	Ext       string    `json:"ext"`
	Pty       uint32    `json:"pty"`
	Alias     string    `json:"alias,omitempty"`
	Ready     bool      `json:"ready"`
	Until     time.Time `json:"until"`
	busy      bool
}
type attachmentStore struct {
	sync.Mutex
	records map[string]*attachmentRecord
}

func (h *Host) uploadDir(id string) string { return filepath.Join(h.dir, "attachments", id) }

// A long state directory can wrap a readline prompt across three phone rows.
// Keep the original in private storage and expose a shorter, equally private
// hard link where supported. Never follow a replaced directory on cleanup.
func (h *Host) attachmentPath(a *attachmentRecord) string {
	original := filepath.Join(h.uploadDir(a.ID), "file"+a.Ext)
	if !strings.HasPrefix(a.Alias, "/tmp/tn-") || filepath.Dir(a.Alias) != "/tmp" {
		return original
	}
	st, err := os.Lstat(a.Alias)
	if err != nil || !st.IsDir() || st.Mode().Perm() != 0700 {
		return original
	}
	short := filepath.Join(a.Alias, "a"+a.Ext)
	first, e1 := os.Lstat(original)
	second, e2 := os.Lstat(short)
	if e1 == nil && e2 == nil && first.Mode().IsRegular() && os.SameFile(first, second) {
		return short
	}
	return original
}
func (h *Host) removeAlias(a *attachmentRecord) {
	if a.Alias == "" {
		return
	}
	short := h.attachmentPath(a)
	if filepath.Dir(short) == a.Alias {
		if os.Remove(short) == nil {
			os.Remove(a.Alias)
		}
	}
	a.Alias = ""
}
func (h *Host) removeUpload(a *attachmentRecord) error {
	h.removeAlias(a)
	return os.RemoveAll(h.uploadDir(a.ID))
}
func (h *Host) saveUpload(a *attachmentRecord) error {
	b, err := json.Marshal(a)
	if err != nil {
		return err
	}
	return writeFileAtomic(filepath.Join(h.uploadDir(a.ID), "meta.json"), b, 0600)
}
func (h *Host) sweepUploadsLocked(now time.Time) {
	s := &h.uploads
	if s.records == nil {
		s.records = map[string]*attachmentRecord{}
		dirs, _ := os.ReadDir(h.uploadDir(""))
		for _, d := range dirs {
			if !d.IsDir() || !attachmentUUID.MatchString(d.Name()) {
				continue
			}
			dir := h.uploadDir(d.Name())
			b, err := os.ReadFile(filepath.Join(dir, "meta.json"))
			var a attachmentRecord
			if err != nil || json.Unmarshal(b, &a) != nil || a.ID != d.Name() || !attachmentExtension.MatchString(a.Ext) || a.Size < 0 || a.Size > maxAttachmentSize {
				continue
			}
			s.records[a.ID] = &a
		}
	}
	for id, a := range s.records {
		if !a.busy && !now.Before(a.Until) && h.removeUpload(a) == nil {
			delete(s.records, id)
		}
	}
}
func (h *Host) expireAttachments(now time.Time) {
	h.uploads.Lock()
	defer h.uploads.Unlock()
	h.sweepUploadsLocked(now)
}
func (h *Host) attachment(w http.ResponseWriter, r *http.Request, parts []string) {
	id := parts[0]
	owner := sha256.Sum256([]byte(r.Header.Get("Authorization")))
	h.mu.Lock()
	sess := h.db.Sessions[id]
	var pty uint32
	if sess != nil && sess.State == "running" {
		pty = sess.PtyID
	}
	h.mu.Unlock()
	if pty == 0 {
		fail(w, 409, "SESSION_CHANGED", "Session no longer running")
		return
	}
	var q struct {
		RequestID string `json:"requestId"`
		Name      string `json:"name"`
		Size      int64  `json:"size"`
	}
	if len(parts) == 2 {
		if r.Method != "POST" || json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&q) != nil || !attachmentUUID.MatchString(strings.ToLower(q.RequestID)) || q.Size < 0 {
			fail(w, 400, "INVALID_REQUEST", "Invalid attachment")
			return
		}
		if q.Size > maxAttachmentSize {
			fail(w, 413, "FILE_TOO_LARGE", "Maximum 100 MiB")
			return
		}
	}
	s := &h.uploads
	s.Lock()
	defer s.Unlock()
	now := time.Now()
	h.sweepUploadsLocked(now)
	storageError := func() { fail(w, 507, "STORAGE_FULL", "Attachment storage unavailable") }
	respond := func(a *attachmentRecord) {
		path := ""
		if a.Ready {
			path = h.attachmentPath(a)
		}
		writeJSON(w, 200, map[string]any{"id": a.ID, "size": a.Size, "path": path, "expiresAt": a.Until})
	}
	if len(parts) == 2 {
		ext := filepath.Ext(q.Name)
		if !attachmentExtension.MatchString(ext) {
			ext = ".bin"
		}
		total := q.Size
		for _, a := range s.records {
			if a.Owner == owner && a.RequestID == q.RequestID {
				if a.Session != id || a.Pty != pty || a.Size != q.Size || a.Ext != ext {
					fail(w, 409, "CONFLICT", "Request changed")
					return
				}
				respond(a)
				return
			}
			total += a.Size
		}
		if total > 1<<30 || len(s.records) >= 1024 {
			storageError()
			return
		}
		a := &attachmentRecord{ID: newID(), RequestID: q.RequestID, Session: id, Owner: owner, Size: q.Size, Ext: ext, Pty: pty, Until: now.Add(time.Hour)}
		if os.MkdirAll(h.uploadDir(""), 0700) != nil || os.Mkdir(h.uploadDir(a.ID), 0700) != nil {
			storageError()
			return
		}
		if h.saveUpload(a) != nil {
			os.RemoveAll(h.uploadDir(a.ID))
			storageError()
			return
		}
		s.records[a.ID] = a
		respond(a)
		return
	}
	a := s.records[parts[2]]
	if a == nil || a.Owner != owner || a.Session != id || a.Pty != pty {
		fail(w, 404, "FILE_NOT_FOUND", "Attachment expired")
		return
	}
	dir := h.uploadDir(a.ID)
	if a.busy {
		fail(w, 409, "BUSY", "Upload in progress")
		return
	}
	switch r.Method {
	case "GET":
		respond(a)
	case "DELETE":
		if h.removeUpload(a) != nil {
			storageError()
			return
		}
		delete(s.records, a.ID)
		writeJSON(w, 200, map[string]bool{"removed": true})
	case "PATCH":
		if !a.Ready {
			fail(w, 409, "INCOMPLETE", "Upload incomplete")
			return
		}
		a.Until = now.Add(24 * time.Hour)
		if h.saveUpload(a) != nil {
			storageError()
			return
		}
		respond(a)
	case "PUT":
		if a.Ready {
			respond(a)
			return
		}
		if r.ContentLength >= 0 && r.ContentLength != a.Size {
			fail(w, 400, "SIZE_MISMATCH", "File size changed")
			return
		}
		busy := 0
		for _, v := range s.records {
			if v.busy {
				busy++
			}
		}
		if busy >= 2 {
			fail(w, 429, "BUSY", "Retry later")
			return
		}
		a.busy = true
		s.Unlock()
		_ = http.NewResponseController(w).SetReadDeadline(now.Add(10 * time.Minute))
		path := filepath.Join(dir, "partial")
		os.Remove(path)
		f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		var n int64
		if err == nil {
			n, err = io.Copy(f, io.LimitReader(r.Body, a.Size+1))
			if e := f.Close(); err == nil {
				err = e
			}
		}
		ok := h.authenticated(r)
		h.mu.Lock()
		live := h.db.Sessions[id] == sess && sess.PtyID == pty && sess.State == "running"
		h.mu.Unlock()
		s.Lock()
		a.busy = false
		defer os.Remove(path)
		if !ok {
			fail(w, 401, "UNAUTHORIZED", "Pairing required")
			return
		}
		if !live {
			fail(w, 409, "SESSION_CHANGED", "Session changed")
			return
		}
		if err != nil {
			storageError()
			return
		}
		if n != a.Size || r.Context().Err() != nil {
			fail(w, 400, "SIZE_MISMATCH", "Incomplete upload")
			return
		}
		dest := filepath.Join(dir, "file"+a.Ext)
		if os.Rename(path, dest) != nil {
			storageError()
			return
		}
		if alias, e := os.MkdirTemp("/tmp", "tn-"); e == nil {
			if os.Link(dest, filepath.Join(alias, "a"+a.Ext)) == nil {
				a.Alias = alias
			} else {
				os.Remove(alias)
			}
		}
		a.Ready = true
		a.Until = time.Now().Add(24 * time.Hour)
		if h.saveUpload(a) != nil {
			h.removeAlias(a)
			a.Ready = false
			os.Remove(dest)
			storageError()
			return
		}
		respond(a)
	default:
		fail(w, 405, "INVALID_REQUEST", "Unsupported method")
	}
}
