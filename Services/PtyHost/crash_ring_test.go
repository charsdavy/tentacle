package main

import "testing"

func BenchmarkCrashRingPrompt(b *testing.B) {
	b.ReportAllocs()
	for range b.N {
		r := newCrashRing(crashRingCapacity)
		r.Append([]byte("shell $ "))
	}
}

func TestCrashRingGrowsOnDemandAndWraps(t *testing.T) {
	for _, capacity := range []int{0, 1, 13, 256 * 1024} {
		r := newCrashRing(capacity)
		if cap(r.buf) != 0 || r.Snapshot() != nil {
			t.Fatal("empty ring allocated storage")
		}
		var want string
		for _, text := range []string{"a", "", "bc", "defghijklmn", "op", "qrstuvwxyz123456", "78", "9"} {
			data := []byte(text)
			r.Append(data)
			clear(data)
			want += text
			want = want[max(0, len(want)-capacity):]
			snapshot := r.Snapshot()
			if string(snapshot) != want || cap(r.buf) > capacity {
				t.Fatalf("capacity %d got %q, want %q", capacity, snapshot, want)
			}
			clear(snapshot)
		}
	}
}
