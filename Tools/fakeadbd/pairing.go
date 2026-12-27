package main

/*
#cgo CFLAGS: -I${SRCDIR}/../../Packages/ScrcpyKit/Sources/CSpake2 -I${SRCDIR}/../../Packages/ScrcpyKit/Sources/CSpake2/include
#include "CSpake2.h"
*/
import "C"

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/hkdf"
	"crypto/sha256"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"unsafe"
)

const peerInfoSize = 8192

func cbytes(b []byte) *C.uint8_t { return (*C.uint8_t)(unsafe.Pointer(&b[0])) }

// servePairing is the device side of pairing_connection.cpp.
func (d *device) servePairing(raw net.Conn) error {
	conn := tls.Server(raw, d.tlsConfig(false))
	if err := conn.Handshake(); err != nil {
		return err
	}
	state := conn.ConnectionState()
	material, err := state.ExportKeyingMaterial("adb-label\x00", nil, 64)
	if err != nil {
		return err
	}

	mine, theirs := []byte("adb pair server\x00"), []byte("adb pair client\x00")
	ctx := C.cspake2_ctx_new(C.spake2_role_bob, cbytes(mine), C.size_t(len(mine)), cbytes(theirs), C.size_t(len(theirs)))
	defer C.cspake2_ctx_free(ctx)
	password := append([]byte(d.code), material...)
	msg, key := make([]byte, 32), make([]byte, 64)
	var n C.size_t
	if C.cspake2_generate_msg(ctx, cbytes(msg), &n, 32, cbytes(password), C.size_t(len(password))) != 1 {
		return errors.New("spake2 generate")
	}
	if err := writePairing(conn, 0, msg); err != nil {
		return err
	}
	peer, err := readPairing(conn, 0)
	if err != nil {
		return err
	}
	if C.cspake2_process_msg(ctx, cbytes(key), &n, 64, cbytes(peer), C.size_t(len(peer))) != 1 {
		return errors.New("spake2 process")
	}
	gcmKey, err := hkdf.Key(sha256.New, key, nil, "adb pairing_auth aes-128-gcm key", 16)
	if err != nil {
		return err
	}
	block, _ := aes.NewCipher(gcmKey)
	gcm, _ := cipher.NewGCM(block)
	nonce := make([]byte, 12)

	sealed, err := readPairing(conn, 1)
	if err != nil {
		return err
	}
	info, err := gcm.Open(nil, nonce, sealed, nil)
	if err != nil {
		return errors.New("wrong pairing code")
	}
	if len(info) != peerInfoSize || info[0] != 0 {
		return fmt.Errorf("bad peer info: %d bytes, type %d", len(info), info[0])
	}
	pub, comment, err := parseAndroidKey(info[1:])
	if err != nil {
		return err
	}
	d.authorize(pub, "paired "+comment)

	reply := make([]byte, peerInfoSize)
	reply[0] = 1
	copy(reply[1:], d.guid)
	return writePairing(conn, 1, gcm.Seal(nil, nonce, reply, nil))
}

func writePairing(w io.Writer, kind byte, payload []byte) error {
	header := binary.BigEndian.AppendUint32([]byte{1, kind}, uint32(len(payload)))
	_, err := w.Write(append(header, payload...))
	return err
}

func readPairing(r io.Reader, kind byte) ([]byte, error) {
	header := make([]byte, 6)
	if _, err := io.ReadFull(r, header); err != nil {
		return nil, err
	}
	size := binary.BigEndian.Uint32(header[2:])
	if header[0] != 1 || header[1] != kind || size == 0 || size > peerInfoSize*2 {
		return nil, fmt.Errorf("bad pairing header % x", header)
	}
	payload := make([]byte, size)
	_, err := io.ReadFull(r, payload)
	return payload, err
}
