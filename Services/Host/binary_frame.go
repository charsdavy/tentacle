package main

import (
	"bytes"
	"compress/zlib"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"regexp"
	"sync"
)

const (
	binaryFrameVersion         byte = 1
	binaryFrameHeaderBytes          = 12
	binFlagZlib                byte = 0x01
	binaryCompressMinBytes          = 1024
	maxBinaryDecompressedBytes      = 4 * 1024 * 1024

	binOpOutput        byte = 1
	binOpSnapshotChunk byte = 2
	binOpInput         byte = 3
	binOpProtocolReply byte = 4
	binOpAck           byte = 5
)

type wsOutboundFrame struct {
	binary bool
	data   []byte
}

type binarySnapshotMeta struct {
	More         bool   `json:"more"`
	Generation   uint64 `json:"generation"`
	Truncated    bool   `json:"truncated,omitempty"`
	Alternate    bool   `json:"alternate,omitempty"`
	SnapshotCols int    `json:"snapshotCols,omitempty"`
	SnapshotRows int    `json:"snapshotRows,omitempty"`
}

// Creating a fresh DEFLATE workspace for each 48 KiB replay frame can
// allocate tens of MiB per reconnect. Each writer has one borrower and a
// fresh compression stream per frame. GC can reclaim idle workspaces.
var binaryWriters sync.Pool

func encodeBinaryFrame(opcode byte, seq uint64, payload []byte, allowCompress bool) []byte {
	flags := byte(0)
	body := payload
	if allowCompress && len(payload) >= binaryCompressMinBytes {
		var compressed bytes.Buffer
		w, _ := binaryWriters.Get().(*zlib.Writer)
		if w == nil {
			w, _ = zlib.NewWriterLevel(&compressed, zlib.BestSpeed)
		} else {
			w.Reset(&compressed)
		}
		if w != nil {
			_, writeErr := w.Write(payload)
			closeErr := w.Close()
			w.Reset(io.Discard)
			binaryWriters.Put(w)
			if writeErr == nil && closeErr == nil && compressed.Len() < len(payload)*9/10 {
				body = compressed.Bytes()
				flags |= binFlagZlib
			}
		}
	}
	frame := make([]byte, binaryFrameHeaderBytes+len(body))
	frame[0] = binaryFrameVersion
	frame[1] = opcode
	frame[2] = flags
	frame[3] = 0
	binary.BigEndian.PutUint64(frame[4:12], seq)
	copy(frame[12:], body)
	return frame
}

func decodeBinaryFrame(raw []byte) (opcode byte, seq uint64, payload []byte, err error) {
	if len(raw) < binaryFrameHeaderBytes {
		return 0, 0, nil, errors.New("binary frame too short")
	}
	if raw[0] != binaryFrameVersion {
		return 0, 0, nil, errors.New("unsupported binary frame version")
	}
	opcode = raw[1]
	flags := raw[2]
	seq = binary.BigEndian.Uint64(raw[4:12])
	body := raw[12:]
	if flags&binFlagZlib != 0 {
		zr, err := zlib.NewReader(bytes.NewReader(body))
		if err != nil {
			return 0, 0, nil, err
		}
		defer zr.Close()
		limited := io.LimitReader(zr, maxBinaryDecompressedBytes+1)
		out, err := io.ReadAll(limited)
		if err != nil {
			return 0, 0, nil, err
		}
		if len(out) > maxBinaryDecompressedBytes {
			return 0, 0, nil, errors.New("compressed payload exceeds limit")
		}
		body = out
	}
	return opcode, seq, body, nil
}

func encodeBinarySnapshotChunkFrame(meta binarySnapshotMeta, chunk []byte) ([]byte, error) {
	metaBytes, err := json.Marshal(meta)
	if err != nil {
		return nil, err
	}
	payload := make([]byte, 4+len(metaBytes)+len(chunk))
	binary.BigEndian.PutUint32(payload[0:4], uint32(len(metaBytes)))
	copy(payload[4:4+len(metaBytes)], metaBytes)
	copy(payload[4+len(metaBytes):], chunk)
	return encodeBinaryFrame(binOpSnapshotChunk, meta.Generation, payload, true), nil
}

// terminalQueryPattern extracts terminal probe sequences (DA1/DA2, DSR/CPR,
// DECRQM, XTVERSION, OSC 10/11/12 color queries) from skipped flood chunks so
// TUIs awaiting a probe response never stall during overflow recovery.
var terminalQueryPattern = regexp.MustCompile(
	`\x1b\[(?:0?c|>0?c|[56]n|\?[0-9;]*\$p|>0?q)|\x1b\]1[012];\?(?:\x07|\x1b\\)`,
)

const maxRescuedQueryBytes = 16 * 1024

func appendRescuedQueries(dst []byte, chunk []byte) []byte {
	if len(dst) >= maxRescuedQueryBytes || !bytes.ContainsRune(chunk, '\x1b') {
		return dst
	}
	matches := terminalQueryPattern.FindAll(chunk, -1)
	for _, m := range matches {
		if len(dst)+len(m) > maxRescuedQueryBytes {
			break
		}
		dst = append(dst, m...)
	}
	return dst
}
