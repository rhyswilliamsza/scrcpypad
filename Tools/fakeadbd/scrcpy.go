package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"log"
	"strconv"
	"strings"
	"time"
)

const (
	scrcpyVersion = "5.2"
	scrcpySHA256  = "24c077cb675b72adfa759e9d46a561585201a999fba172e196de85c71aae7e56"
)

type streamReader struct {
	read func() ([]byte, error)
	rest []byte
}

func (r *streamReader) Read(b []byte) (int, error) {
	if len(r.rest) == 0 {
		next, err := r.read()
		if err != nil {
			return 0, err
		}
		r.rest = next
	}
	n := copy(b, r.rest)
	r.rest = r.rest[n:]
	return n, nil
}

// serveSync is SEND in file_sync_service.cpp, for /data/local/tmp.
func (d *device) serveSync(read func() ([]byte, error), write func([]byte) error) {
	in := &streamReader{read: read}
	fail := func(message string) {
		write(append(binary.LittleEndian.AppendUint32([]byte("FAIL"), uint32(len(message))), message...))
	}
	var path string
	var contents []byte
	for {
		header := make([]byte, 8)
		if _, err := io.ReadFull(in, header); err != nil {
			return
		}
		size := binary.LittleEndian.Uint32(header[4:])
		switch id := string(header[:4]); id {
		case "SEND", "DATA":
			if size > 64*1024 {
				fail("oversized " + id)
				return
			}
			body := make([]byte, size)
			if _, err := io.ReadFull(in, body); err != nil {
				return
			}
			if id == "DATA" {
				contents = append(contents, body...)
				continue
			}
			target, mode, _ := strings.Cut(string(body), ",")
			if n, err := strconv.Atoi(mode); err != nil || n != 0100644 {
				fail("bad mode " + mode)
				return
			}
			if !strings.HasPrefix(target, "/data/local/tmp/") {
				fail("couldn't create file: Permission denied")
				return
			}
			path, contents = target, nil
		case "DONE":
			d.mu.Lock()
			d.files[path] = contents
			d.mu.Unlock()
			log.Printf("stored %s, %d bytes", path, len(contents))
			write([]byte("OKAY\x00\x00\x00\x00"))
		case "QUIT":
			return
		default:
			fail("unknown command " + id)
			return
		}
	}
}

type fakeSocket struct {
	read  func() ([]byte, error)
	write func([]byte) error
	done  chan struct{}
}

// openAbstract returns nil if no server listens.
func (d *device) openAbstract(name string) service {
	d.mu.Lock()
	listener := d.sockets[name]
	d.mu.Unlock()
	if listener == nil {
		return nil
	}
	return func(read func() ([]byte, error), write func([]byte) error) {
		s := &fakeSocket{read, write, make(chan struct{})}
		select {
		case listener <- s:
			<-s.done
		case <-time.After(2 * time.Second):
		}
	}
}

// runScrcpy simulates com.genymobile.scrcpy.Server.
func (d *device) runScrcpy(command string, emit func(byte, []byte) error) {
	exit := func(code byte, message string) {
		emit(1, []byte(message+"\n"))
		emit(3, []byte{code})
	}
	fields := strings.Fields(command)
	path := strings.TrimPrefix(fields[0], "CLASSPATH=")
	d.mu.Lock()
	jar, found := d.files[path]
	if !strings.HasSuffix(command, "cleanup=false") {
		delete(d.files, path) // As the real server.
	}
	d.mu.Unlock()
	if !found || fmt.Sprintf("%x", sha256.Sum256(jar)) != scrcpySHA256 {
		exit(1, "Error: could not find or load main class com.genymobile.scrcpy.Server")
		return
	}
	if len(fields) < 5 || strings.Join(fields[1:4], " ") != "app_process / com.genymobile.scrcpy.Server" || fields[4] != scrcpyVersion {
		exit(1, "[server] ERROR: The server version does not match the client")
		return
	}
	options := map[string]string{"audio": "true", "control": "true", "video_codec": "h264", "audio_codec": "opus"}
	for _, field := range fields[5:] {
		key, value, ok := strings.Cut(field, "=")
		if !ok {
			exit(1, "[server] ERROR: Invalid key=value pair")
			return
		}
		options[key] = value
	}
	if options["list_displays"] == "true" {
		exit(0, "[server] INFO: "+d.displayList())
		return
	}
	d.mu.Lock()
	displayExists := options["display_id"] == "" || options["display_id"] == "5" || d.overlay != "" && options["display_id"] == strconv.Itoa(d.overlayID)
	size := d.overlay
	d.mu.Unlock()
	if !displayExists {
		exit(1, "[server] ERROR: Display not found")
		return
	}
	if scid, err := strconv.ParseInt(options["scid"], 16, 32); err != nil || scid < 0 || options["tunnel_forward"] != "true" {
		exit(1, "[server] ERROR: bad scid or tunnel")
		return
	}
	// Lets a test cause a failure.
	if options["max_size"] == "13" {
		exit(1, "[server] ERROR: Could not create encoder")
		return
	}
	emit(1, []byte("[server] INFO: Device: [Fake] Fake Phone (Android 16)\n"))

	time.Sleep(200 * time.Millisecond) // Java starts slowly.
	name := "scrcpy_" + options["scid"]
	listener := make(chan *fakeSocket)
	d.mu.Lock()
	d.sockets[name] = listener
	d.mu.Unlock()
	accept := func() (*fakeSocket, error) {
		select {
		case s := <-listener:
			return s, nil
		case <-time.After(3 * time.Second):
			return nil, errors.New("nobody connected")
		}
	}
	var all []*fakeSocket
	defer func() {
		for _, s := range all {
			close(s.done)
		}
		exit(0, "[server] INFO: bye")
	}()
	open := func(wanted bool) *fakeSocket {
		if !wanted {
			return nil
		}
		s, err := accept()
		if err != nil {
			log.Print(err)
			return nil
		}
		if len(all) == 0 {
			s.write([]byte{0})
		}
		all = append(all, s)
		return s
	}
	video, audio, control := open(true), open(options["audio"] == "true"), open(options["control"] == "true")
	d.mu.Lock()
	delete(d.sockets, name)
	d.mu.Unlock()
	if video == nil {
		return
	}
	video.write(append([]byte("Fake Phone"), make([]byte, 54)...))

	if audio != nil {
		if options["audio_codec"] == "aac" { // Simulates a device without audio.
			audio.write([]byte{0, 0, 0, 0})
		} else {
			go func() {
				audio.write([]byte("opus"))
				audio.write(media(1<<62, []byte("OpusHead")))
				for pts := uint64(0); audio.write(media(pts, bytes.Repeat([]byte{7}, 160))) == nil; pts += 20000 {
					time.Sleep(20 * time.Millisecond)
				}
			}()
		}
	}
	if control != nil {
		control.write([]byte("\x01\x00\x00\x00\x00\x00\x00\x00\x07\x02\x00\x01\x00\x01\x02"))
		if options["clipboard_autosync"] != "false" {
			// Large texts arrive in pieces.
			control.write([]byte("\x00\x00\x00\x00\x0bcaf"))
			control.write([]byte("\u00e9 \u20ac5\x00"))
		}
		go func() {
			for {
				message, err := control.read()
				if err != nil {
					return
				}
				log.Printf("control % x", message)
				d.mu.Lock()
				d.control = append(d.control, message...)
				d.mu.Unlock()
			}
		}()
	}

	video.write([]byte(options["video_codec"]))
	width, height := uint32(1080), uint32(2340)
	if options["display_id"] != "" {
		fmt.Sscanf(size, "%dx%d/", &width, &height)
	}
	pts := uint64(0)
	for frame := 0; ; frame++ {
		if frame%30 == 0 { // Turns after each 30 frames.
			session := binary.BigEndian.AppendUint32([]byte{0x80, 0, 0, 0}, width)
			if video.write(binary.BigEndian.AppendUint32(session, height)) != nil {
				return
			}
			width, height = height, width
			video.write(media(1<<62, []byte{0, 0, 0, 1, 0x67}))
			video.write(media(pts|1<<61, bytes.Repeat([]byte{1}, 200_000)))
		} else if video.write(media(pts, bytes.Repeat([]byte{byte(frame)}, 1000+frame*7))) != nil {
			return
		}
		pts += 16667
		time.Sleep(5 * time.Millisecond)
	}
}

func media(flagsAndPTS uint64, payload []byte) []byte {
	header := binary.BigEndian.AppendUint64(nil, flagsAndPTS)
	return append(binary.BigEndian.AppendUint32(header, uint32(len(payload))), payload...)
}
