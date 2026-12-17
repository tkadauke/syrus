// Package frame is the broker's run stream: one byte of type, a big-endian
// uint32 length, then the payload. Output is binary-safe, and the last frame
// says how the run ended.
package frame

import (
	"encoding/binary"
	"encoding/json"
	"io"
)

const (
	Stdout byte = 1
	Stderr byte = 2
	// Exit carries {"exit_code": n}.
	Exit byte = 3
	// Error carries {"error": "..."}: the run could not start or was lost.
	Error byte = 4
)

// MaxPayload bounds one frame. Output is split to fit.
const MaxPayload = 64 << 10

// Write writes payload as one or more frames of kind.
func Write(w io.Writer, kind byte, payload []byte) error {
	for {
		chunk := payload
		if len(chunk) > MaxPayload {
			chunk = chunk[:MaxPayload]
		}
		header := [5]byte{kind}
		binary.BigEndian.PutUint32(header[1:], uint32(len(chunk)))
		if _, err := w.Write(header[:]); err != nil {
			return err
		}
		if _, err := w.Write(chunk); err != nil {
			return err
		}
		payload = payload[len(chunk):]
		if len(payload) == 0 {
			return nil
		}
	}
}

// WriteJSON writes value as one frame of kind.
func WriteJSON(w io.Writer, kind byte, value any) error {
	raw, err := json.Marshal(value)
	if err != nil {
		return err
	}
	return Write(w, kind, raw)
}

// Read reads one frame.
func Read(r io.Reader) (byte, []byte, error) {
	var header [5]byte
	if _, err := io.ReadFull(r, header[:]); err != nil {
		return 0, nil, err
	}
	size := binary.BigEndian.Uint32(header[1:])
	if size > MaxPayload {
		return 0, nil, io.ErrUnexpectedEOF
	}
	payload := make([]byte, size)
	_, err := io.ReadFull(r, payload)
	return header[0], payload, err
}
