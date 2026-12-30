package main

// outputTail is a lazy circular preview buffer protected by Host.outputMu.
type outputTail struct {
	buf []byte
	pos int // Oldest byte once full, zero while growing.
}

func (r *outputTail) append(p []byte) {
	if len(p) == 0 {
		return
	}
	if len(p) >= maxOutputTailBytes {
		if len(r.buf) != maxOutputTailBytes {
			r.buf = make([]byte, maxOutputTailBytes)
		}
		copy(r.buf, p[len(p)-maxOutputTailBytes:])
		r.pos = 0
		return
	}
	if len(r.buf) < maxOutputTailBytes {
		n := min(len(p), maxOutputTailBytes-len(r.buf))
		if need := len(r.buf) + n; need > cap(r.buf) {
			buf := make([]byte, len(r.buf), min(maxOutputTailBytes, max(need, 2*cap(r.buf))))
			copy(buf, r.buf)
			r.buf = buf
		}
		r.buf = append(r.buf, p[:n]...)
		p = p[n:]
		if len(p) == 0 {
			return
		}
	}
	n := copy(r.buf[r.pos:], p)
	copy(r.buf, p[n:])
	r.pos = (r.pos + len(p)) % maxOutputTailBytes
}

func (r *outputTail) snapshot() []byte {
	if len(r.buf) == 0 {
		return nil
	}
	out := make([]byte, len(r.buf))
	n := copy(out, r.buf[r.pos:])
	copy(out[n:], r.buf[:r.pos])
	return out
}
