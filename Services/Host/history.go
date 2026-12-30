package main

import (
	"bytes"

	"github.com/klauspost/compress/s2"
)

// Rows that leave the screen are immutable. Keep the recent suffix ready for
// previews and pack older rows in independent blocks. Offsets preserve blank
// rows and arbitrary ANSI bytes without relying on a text delimiter.
type scrollHistory struct {
	blocks []historyBlock
	tail   []string
	count  int
}

type historyBlock struct {
	ends    []int
	skip    int
	encoded []byte
}

func (h *scrollHistory) push(line string) {
	h.tail = append(h.tail, line)
	h.count++
	if len(h.tail) >= 1024+previewLookbackLines {
		h.pack(1024)
	}
	if h.count > maxScrollbackLines {
		h.count--
		first := &h.blocks[0]
		first.skip++
		if first.skip == len(first.ends) {
			h.blocks[0] = historyBlock{}
			h.blocks = h.blocks[1:]
		}
	}
}

func (h *scrollHistory) pack(n int) {
	for n > 0 {
		var block historyBlock
		var buf bytes.Buffer
		for n > 0 && buf.Len() < 256<<10 {
			buf.WriteString(h.tail[0])
			h.tail[0] = ""
			h.tail = h.tail[1:]
			n--
			block.ends = append(block.ends, buf.Len())
		}
		block.encoded = bytes.Clone(s2.Encode(nil, buf.Bytes()))
		h.blocks = append(h.blocks, block)
	}
}

func (h *scrollHistory) suffix(n int) []string {
	n = min(n, h.count)
	if n <= len(h.tail) {
		return h.tail[len(h.tail)-n:]
	}
	// Decode only touched blocks, starting at the most recent one.
	rows := make([]string, n)
	cursor := n - len(h.tail)
	copy(rows[cursor:], h.tail)
	var scratch []byte
	for i := len(h.blocks) - 1; i >= 0 && cursor > 0; i-- {
		block := &h.blocks[i]
		raw, err := s2.Decode(scratch, block.encoded)
		if err != nil {
			return rows[cursor:]
		}
		scratch = raw
		text := string(raw)
		for j := len(block.ends) - 1; j >= block.skip && cursor > 0; j-- {
			start := 0
			if j > 0 {
				start = block.ends[j-1]
			}
			cursor--
			rows[cursor] = text[start:block.ends[j]]
		}
	}
	return rows
}
