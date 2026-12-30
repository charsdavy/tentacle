package main

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

const (
	protocolVersion = "pty-bridge-v1"
	maxFramePayload = 16 << 20 // 16 MiB hard cap per frame

	kindCmdJSON  byte = 0x01
	kindCmdWrite byte = 0x02
	kindEvtJSON  byte = 0x81
	kindEvtData  byte = 0x82
)

var (
	errFrameTooLarge = errors.New("ptyhost frame exceeds 16 MiB limit")
	errInvalidFrame  = errors.New("invalid ptyhost frame")
)

type cmdRequest struct {
	ID              uint64            `json:"id"`
	Op              string            `json:"op"`
	Token           string            `json:"token,omitempty"`
	ClaimController bool              `json:"claimController,omitempty"`
	StartBuffered   bool              `json:"startBuffered,omitempty"`
	PtyID           uint32            `json:"ptyId,omitempty"`
	SessionKey      string            `json:"sessionKey,omitempty"`
	Argv            []string          `json:"argv,omitempty"`
	Cwd             string            `json:"cwd,omitempty"`
	Env             map[string]string `json:"env,omitempty"`
	Cols            int               `json:"cols,omitempty"`
	Rows            int               `json:"rows,omitempty"`
	Signal          string            `json:"signal,omitempty"`
	GraceMs         int               `json:"graceMs,omitempty"`
}

type sessionSummary struct {
	PtyID      uint32 `json:"ptyId"`
	SessionKey string `json:"sessionKey,omitempty"`
	Pid        int    `json:"pid"`
	FgPgid     int    `json:"fgPgid"`
	TTYName    string `json:"ttyName,omitempty"`
	Cols       int    `json:"cols"`
	Rows       int    `json:"rows"`
	Alive      bool   `json:"alive"`
	ExitCode   int    `json:"exitCode,omitempty"`
	ExitSignal string `json:"exitSignal,omitempty"`
}

type cmdResponse struct {
	ID          uint64           `json:"id"`
	OK          bool             `json:"ok"`
	Error       string           `json:"error,omitempty"`
	Protocol    string           `json:"protocol,omitempty"`
	Pid         int              `json:"pid,omitempty"`
	PtyID       uint32           `json:"ptyId,omitempty"`
	ChildPid    int              `json:"childPid,omitempty"`
	FgPgid      int              `json:"fgPgid,omitempty"`
	TTYName     string           `json:"ttyName,omitempty"`
	Sessions    []sessionSummary `json:"sessions,omitempty"`
	Session     *sessionSummary  `json:"session,omitempty"`
	CrashReplay     []byte           `json:"crashReplay,omitempty"`
	Truncated       bool             `json:"truncated,omitempty"`
	TruncatedPtyIDs []uint32         `json:"truncatedPtyIds,omitempty"`
}

type asyncEvent struct {
	Event      string `json:"event"`
	PtyID      uint32 `json:"ptyId"`
	SessionKey string `json:"sessionKey,omitempty"`
	ExitCode   int    `json:"exitCode,omitempty"`
	Signal     string `json:"signal,omitempty"`
	Reason     string `json:"reason,omitempty"`
}

func readFrame(r io.Reader) (byte, []byte, error) {
	var header [5]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return 0, nil, err
	}
	length := binary.BigEndian.Uint32(header[0:4])
	kind := header[4]
	if length > maxFramePayload {
		return 0, nil, fmt.Errorf("%w: %d bytes", errFrameTooLarge, length)
	}
	payload := make([]byte, length)
	if length > 0 {
		if _, err := io.ReadFull(r, payload); err != nil {
			return 0, nil, err
		}
	}
	return kind, payload, nil
}

func writeFrame(w io.Writer, kind byte, payload []byte) error {
	if len(payload) > maxFramePayload {
		return fmt.Errorf("%w: %d bytes", errFrameTooLarge, len(payload))
	}
	var header [5]byte
	binary.BigEndian.PutUint32(header[0:4], uint32(len(payload)))
	header[4] = kind
	if err := writeAll(w, header[:]); err != nil {
		return err
	}
	if len(payload) > 0 {
		if err := writeAll(w, payload); err != nil {
			return err
		}
	}
	return nil
}

func writeAll(w io.Writer, data []byte) error {
	for len(data) > 0 {
		n, err := w.Write(data)
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
		data = data[n:]
	}
	return nil
}

func encodeJSONFrame(v any) ([]byte, error) {
	return json.Marshal(v)
}

func encodeEvtData(ptyID uint32, fgPgid int, data []byte) []byte {
	payload := make([]byte, 8+len(data))
	binary.BigEndian.PutUint32(payload[0:4], ptyID)
	binary.BigEndian.PutUint32(payload[4:8], uint32(int32(fgPgid)))
	copy(payload[8:], data)
	return payload
}

func decodeCmdWrite(payload []byte) (uint32, []byte, error) {
	if len(payload) < 4 {
		return 0, nil, fmt.Errorf("%w: CMD_WRITE payload too short (%d)", errInvalidFrame, len(payload))
	}
	ptyID := binary.BigEndian.Uint32(payload[0:4])
	return ptyID, payload[4:], nil
}
