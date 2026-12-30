//go:build darwin

package main

import (
	"fmt"
	"net"
	"os"

	"golang.org/x/sys/unix"
)

func verifyIPCPeerUID(conn net.Conn) error {
	uc, ok := conn.(*net.UnixConn)
	if !ok {
		return fmt.Errorf("expected unix socket connection")
	}
	raw, err := uc.SyscallConn()
	if err != nil {
		return fmt.Errorf("syscall conn: %w", err)
	}
	var cred *unix.Xucred
	var sockErr error
	if err := raw.Control(func(fd uintptr) {
		cred, sockErr = unix.GetsockoptXucred(int(fd), unix.SOL_LOCAL, unix.LOCAL_PEERCRED)
	}); err != nil {
		return fmt.Errorf("control: %w", err)
	}
	if sockErr != nil {
		return fmt.Errorf("LOCAL_PEERCRED: %w", sockErr)
	}
	expected := uint32(os.Getuid())
	if cred.Uid != expected {
		return fmt.Errorf("peer uid %d does not match host uid %d", cred.Uid, expected)
	}
	return nil
}
