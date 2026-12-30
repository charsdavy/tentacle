package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestAttachmentLifecycle(t *testing.T) {
	h, srv, token := fixture(t)
	root := "/v1/sessions/" + newSession(t, srv, token) + "/attachments"
	other := "/v1/sessions/" + newSession(t, srv, token) + "/attachments"
	q := map[string]any{"requestId": newID(), "size": 5, "name": "../../\n'$()你好.png"}
	call := func(method, path string, body any, want int) map[string]any {
		t.Helper()
		status, v := request(t, srv, token, method, path, body)
		if status != want {
			t.Fatalf("%s %d %v", method, status, v)
		}
		return v
	}
	id := call("POST", root, q, 200)["id"].(string)
	if call("POST", root, q, 200)["id"] != id {
		t.Fatal("duplicate")
	}
	p := root + "/" + id
	call("GET", other+"/"+id, nil, 404)
	call("PUT", p, "a", 400)
	path := call("PUT", p, "abc", 200)["path"].(string)
	original := filepath.Join(h.uploadDir(id), "file.png")
	// The state directory and /tmp may reside on different volumes.
	if path != original && (filepath.Base(path) != "a.png" || len(path) > 36) {
		t.Fatal(path)
	}
	data, e := os.ReadFile(path)
	if e != nil || string(data) != "\"abc\"" {
		t.Fatal(e, string(data))
	}
	for file, mode := range map[string]os.FileMode{path: 0600, filepath.Dir(path): 0700} {
		if st, e := os.Stat(file); e != nil || st.Mode().Perm() != mode {
			t.Fatal(file)
		}
	}
	if path != original {
		if err := os.Remove(path); err != nil {
			t.Fatal(err)
		}
		if err := os.Remove(filepath.Dir(path)); err != nil {
			t.Fatal(err)
		}
		if retry := call("POST", root, q, 200); retry["path"] != original || retry["id"] != id {
			t.Fatal(retry)
		}
	}
	call("PATCH", p, nil, 200)
	h.expireAttachments(time.Now().Add(2 * time.Hour))
	call("GET", p, nil, 200)
	h.expireAttachments(time.Now().Add(25 * time.Hour))
	call("GET", p, nil, 404)
	if _, err := os.Stat(original); !os.IsNotExist(err) {
		t.Fatal("expired file")
	}
	q["size"] = maxAttachmentSize + 1
	call("POST", root, q, 413)
	q["size"] = maxAttachmentSize
	for range 10 {
		q["requestId"] = newID()
		call("POST", root, q, 200)
	}
	q["requestId"] = newID()
	call("POST", root, q, 507)
	h.expireAttachments(time.Now().Add(2 * time.Hour))
	id = call("POST", root, q, 200)["id"].(string)
	call("DELETE", root+"/"+id, nil, 200)
	call("GET", root+"/"+id, nil, 404)
	q["size"] = 5
	id = call("POST", root, q, 200)["id"].(string)
	path = call("PUT", root+"/"+id, "abc", 200)["path"].(string)
	if retry := call("PUT", root+"/"+id, "xyz", 200); retry["path"] != path {
		t.Fatal(retry)
	}
	if b, err := os.ReadFile(path); err != nil || string(b) != "\"abc\"" {
		t.Fatal("retry overwrote a completed file")
	}
	call("DELETE", root+"/"+id, nil, 200)
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("retained path after delete")
	}
}
