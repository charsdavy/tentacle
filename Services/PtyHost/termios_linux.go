//go:build linux

package main

import (
	"fmt"

	"golang.org/x/sys/unix"
)

func enableIUTF8(fd int) {
	t, err := unix.IoctlGetTermios(fd, unix.TCGETS)
	if err != nil {
		return
	}
	if t.Iflag&unix.IUTF8 != 0 {
		return
	}
	t.Iflag |= unix.IUTF8
	_ = unix.IoctlSetTermios(fd, unix.TCSETS, t)
}

func foregroundPgid(fd int) int {
	pgrp, err := unix.IoctlGetInt(fd, unix.TIOCGPGRP)
	if err != nil || pgrp < 0 {
		return 0
	}
	return pgrp
}

func ptsName(fd int) string {
	n, err := unix.IoctlGetUint32(fd, unix.TIOCGPTN)
	if err != nil {
		return ""
	}
	return fmt.Sprintf("/dev/pts/%d", n)
}
