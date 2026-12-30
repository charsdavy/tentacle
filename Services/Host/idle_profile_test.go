package main

import (
	"os"
	"syscall"
	"testing"
	"time"
)

func TestIdlePollProfile(t *testing.T) {
	if os.Getenv("TENTACLE_PROFILE") != "1" {
		t.Skip("opt-in local CPU profile")
	}
	h, srv, token := fixtureWithMonitor(t, false)
	for range 5 {
		newSession(t, srv, token)
	}
	time.Sleep(time.Second)
	h.pollSessions()
	cpu := func(who int) time.Duration {
		var usage syscall.Rusage
		if err := syscall.Getrusage(who, &usage); err != nil {
			t.Fatal(err)
		}
		return time.Duration(usage.Utime.Nano() + usage.Stime.Nano())
	}
	self, children := cpu(syscall.RUSAGE_SELF), cpu(syscall.RUSAGE_CHILDREN)
	for range 10 {
		time.Sleep(time.Second)
		h.pollSessions()
	}
	t.Logf("five idle PTYs, ten polls: host CPU %v, child CPU %v", cpu(syscall.RUSAGE_SELF)-self, cpu(syscall.RUSAGE_CHILDREN)-children)
}
