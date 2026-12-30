//go:build darwin

package main

import (
	"unsafe"

	"golang.org/x/sys/unix"
)

func enableIUTF8(fd int) {
	t, err := unix.IoctlGetTermios(fd, unix.TIOCGETA)
	if err != nil {
		return
	}
	if t.Iflag&unix.IUTF8 != 0 {
		return
	}
	t.Iflag |= unix.IUTF8
	_ = unix.IoctlSetTermios(fd, unix.TIOCSETA, t)
}

func foregroundPgid(fd int) int {
	pgrp, err := unix.IoctlGetInt(fd, unix.TIOCGPGRP)
	if err != nil || pgrp < 0 {
		return 0
	}
	return pgrp
}

func ptsName(fd int) string {
	var buf [128]byte
	_, _, errno := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), uintptr(unix.TIOCPTYGNAME), uintptr(unsafe.Pointer(&buf[0])))
	if errno != 0 {
		return ""
	}
	n := 0
	for n < len(buf) && buf[n] != 0 {
		n++
	}
	return string(buf[:n])
}
