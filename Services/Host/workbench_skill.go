package main

import (
	"crypto/sha256"
	"embed"
	"errors"
	"flag"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

//go:embed skill
var skillFiles embed.FS

func workbenchSkill(args []string) error {
	if len(args) == 0 {
		return errors.New("skill status|install|update|uninstall --agent codex|claude")
	}
	flags := flag.NewFlagSet("skill", flag.ContinueOnError)
	agent := flags.String("agent", "codex", "codex or claude")
	if err := flags.Parse(args[1:]); err != nil {
		return err
	}
	if *agent != "codex" && *agent != "claude" {
		return errors.New("unsupported agent")
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	return manageWorkbenchSkill(filepath.Join(home, "."+*agent, "skills", "tentacle"), args[0])
}

func skillDigest(root string) (string, error) {
	h := sha256.New()
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || path == filepath.Join(root, ".tentacle-managed") {
			return nil
		}
		if !d.Type().IsRegular() {
			return errors.New("unexpected link or special file")
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		fmt.Fprintf(h, "%q %x\n", strings.TrimPrefix(path, root), sha256.Sum256(data))
		return nil
	})
	return fmt.Sprintf("%x", h.Sum(nil)), err
}

func manageWorkbenchSkill(dir, op string) error {
	st, err := os.Lstat(dir)
	exists := err == nil
	if !exists && !os.IsNotExist(err) {
		return err
	}
	if op == "status" {
		fmt.Printf("%s installed=%t\n", dir, exists)
		return nil
	}
	switch op {
	case "install":
		if exists {
			return errors.New("skill directory already exists")
		}
	case "update", "uninstall":
		if !exists || !st.IsDir() {
			return errors.New("no managed installation")
		}
		manifest, e := os.ReadFile(filepath.Join(dir, ".tentacle-managed"))
		sum, err := skillDigest(dir)
		if e != nil || err != nil || sum != string(manifest) {
			return errors.New("unmanaged or modified skill; preserve local changes")
		}
		if op == "uninstall" {
			return os.RemoveAll(dir)
		}
	default:
		return errors.New("unknown skill action")
	}
	parent := filepath.Dir(dir)
	if err := os.MkdirAll(parent, 0700); err != nil {
		return err
	}
	stage, err := os.MkdirTemp(parent, ".stage-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	dist, err := fs.Sub(skillFiles, "skill")
	if err != nil {
		return err
	}
	if err := os.CopyFS(stage, dist); err != nil {
		return err
	}
	sum, err := skillDigest(stage)
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(stage, ".tentacle-managed"), []byte(sum), 0600); err != nil {
		return err
	}
	if !exists {
		return os.Rename(stage, dir)
	}
	backup := stage + ".old"
	if err := os.Rename(dir, backup); err != nil {
		return err
	}
	if err := os.Rename(stage, dir); err != nil {
		if restore := os.Rename(backup, dir); restore != nil {
			return fmt.Errorf("restore %s: %w", backup, restore)
		}
		return err
	}
	return os.RemoveAll(backup)
}
