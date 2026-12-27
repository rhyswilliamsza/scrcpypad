// fakeadbd simulates adbd for tests. It listens only on localhost and does not run commands. It
// closes the connection after a protocol error.
package main

import (
	"bytes"
	"crypto"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	cnxn = 0x4e584e43
	auth = 0x48545541
	open = 0x4e45504f
	okay = 0x59414b4f
	clse = 0x45534c43
	wrte = 0x45545257
	stls = 0x534c5453

	maxPayload = 1 << 20
)

type device struct {
	code, guid, banner string
	version            uint32
	deny               bool
	cert               tls.Certificate
	mu                 sync.Mutex
	keys               []*rsa.PublicKey
	files              map[string][]byte
	sockets            map[string]chan *fakeSocket
	overlay, owner     string
	overlayID          int
	control            []byte
}

func main() {
	log.SetFlags(log.Lmicroseconds)
	legacy := flag.String("legacy", "127.0.0.1:0", "address for legacy mode")
	secure := flag.String("tls", "127.0.0.1:0", "address for TLS mode")
	pair := flag.String("pair", "127.0.0.1:0", "address for pairing")
	code := flag.String("code", "123456", "pairing code")
	old := flag.Bool("old", false, "act like a device from before shell_v2 and checksum skipping")
	deny := flag.Bool("deny", false, "refuse unknown keys in legacy mode")
	flag.Parse()

	features, version := "shell_v2,cmd", uint32(0x01000001)
	if *old {
		features, version = "cmd", 0x01000000
	}
	d := &device{
		files: map[string][]byte{}, sockets: map[string]chan *fakeSocket{},
		code: *code, guid: "adb-FAKE0001-abcdef", version: version, deny: *deny, cert: newCertificate(),
		banner: "device::ro.product.name=fake;ro.product.model=Fake Phone;ro.product.device=fake;features=" + features,
	}
	d.listen("legacy", *legacy, d.serveLegacy)
	d.listen("tls", *secure, d.serveTLS)
	d.listen("pair", *pair, d.servePairing)
	fmt.Println("ready")
	select {}
}

func (d *device) listen(name, address string, serve func(net.Conn) error) {
	listener, err := net.Listen("tcp", address)
	if err != nil {
		log.Fatal(err)
	}
	fmt.Printf("%s %s\n", name, listener.Addr())
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				log.Fatal(err)
			}
			go func() {
				defer conn.Close()
				log.Printf("%s: ended: %v", name, serve(conn))
			}()
		}
	}()
}

// Keys

func (d *device) authorize(key *rsa.PublicKey, why string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	d.keys = append(d.keys, key)
	log.Printf("authorized key: %s", why)
}

func (d *device) knows(match func(*rsa.PublicKey) bool) bool {
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, key := range d.keys {
		if match(key) {
			return true
		}
	}
	return false
}

// parseAndroidKey reads "base64 comment\0" and examines each field.
func parseAndroidKey(line []byte) (*rsa.PublicKey, string, error) {
	line, _, found := bytes.Cut(line, []byte{0})
	if !found {
		return nil, "", errors.New("key isn't NUL-terminated")
	}
	encoded, comment, _ := strings.Cut(string(line), " ")
	raw, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil || len(raw) != 524 {
		return nil, "", fmt.Errorf("bad key encoding: %d bytes, %v", len(raw), err)
	}
	number := func(b []byte) *big.Int {
		reversed := make([]byte, len(b))
		for i := range b {
			reversed[len(b)-1-i] = b[i]
		}
		return new(big.Int).SetBytes(reversed)
	}
	n := number(raw[8:264])
	word := new(big.Int).Lsh(big.NewInt(1), 32)
	n0inv := new(big.Int).Sub(word, new(big.Int).ModInverse(n, word))
	rr := new(big.Int).Exp(big.NewInt(2), big.NewInt(4096), n)
	if binary.LittleEndian.Uint32(raw) != 64 || number(raw[4:8]).Cmp(n0inv) != 0 || number(raw[264:520]).Cmp(rr) != 0 {
		return nil, "", errors.New("wrong derived values in key")
	}
	return &rsa.PublicKey{N: n, E: int(binary.LittleEndian.Uint32(raw[520:]))}, comment, nil
}

func newCertificate() tls.Certificate {
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		log.Fatal(err)
	}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{Country: []string{"US"}, Organization: []string{"Android"}, CommonName: "Adb"},
		NotBefore: time.Now(), NotAfter: time.Now().AddDate(10, 0, 0), IsCA: true, BasicConstraintsValid: true,
	}
	der, err := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	if err != nil {
		log.Fatal(err)
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
}

func (d *device) tlsConfig(mustKnow bool) *tls.Config {
	// As adbd: the CA names do not agree with the client certificate. The client must send it although
	// the names are different.
	pool := x509.NewCertPool()
	pool.AddCert(&x509.Certificate{
		Raw: []byte{0}, RawSubject: mustSubject(pkix.Name{Organization: []string{"AdbKey-0"}, CommonName: fmt.Sprintf("%X", sha256.Sum256(nil))}),
	})
	return &tls.Config{
		Certificates: []tls.Certificate{d.cert}, MinVersion: tls.VersionTLS13, ClientAuth: tls.RequireAnyClientCert, ClientCAs: pool,
		VerifyPeerCertificate: func(raw [][]byte, _ [][]*x509.Certificate) error {
			cert, err := x509.ParseCertificate(raw[0])
			if err != nil {
				return err
			}
			if err := cert.CheckSignature(cert.SignatureAlgorithm, cert.RawTBSCertificate, cert.Signature); err != nil {
				return err
			}
			key, ok := cert.PublicKey.(*rsa.PublicKey)
			if !ok || mustKnow && !d.knows(func(known *rsa.PublicKey) bool { return key.Equal(known) }) {
				return errors.New("unknown client key")
			}
			return nil
		},
	}
}

func mustSubject(name pkix.Name) []byte {
	der, err := marshalName(name)
	if err != nil {
		log.Fatal(err)
	}
	return der
}

// Transport

type packet struct {
	command, arg0, arg1 uint32
	payload             []byte
}

func readPacket(r io.Reader, checksum bool) (packet, error) {
	header := make([]byte, 24)
	if _, err := io.ReadFull(r, header); err != nil {
		return packet{}, err
	}
	field := func(i int) uint32 { return binary.LittleEndian.Uint32(header[i*4:]) }
	if field(5) != ^field(0) || field(3) > maxPayload {
		return packet{}, fmt.Errorf("bad header % x", header)
	}
	p := packet{field(0), field(1), field(2), make([]byte, field(3))}
	if _, err := io.ReadFull(r, p.payload); err != nil {
		return p, err
	}
	if checksum && sum(p.payload) != field(4) {
		return p, errors.New("bad checksum")
	}
	return p, nil
}

func sum(b []byte) (total uint32) {
	for _, c := range b {
		total += uint32(c)
	}
	return
}

func (p packet) bytes() []byte {
	out := make([]byte, 0, 24+len(p.payload))
	for _, v := range []uint32{p.command, p.arg0, p.arg1, uint32(len(p.payload)), sum(p.payload), ^p.command} {
		out = binary.LittleEndian.AppendUint32(out, v)
	}
	return append(out, p.payload...)
}

func (d *device) connectPacket() packet {
	return packet{cnxn, d.version, maxPayload, []byte(d.banner)}
}

func expect(r io.Reader, command uint32) (packet, error) {
	p, err := readPacket(r, true)
	if err == nil && p.command != command {
		err = fmt.Errorf("expected %x, got %x", command, p.command)
	}
	return p, err
}

func (d *device) serveTLS(raw net.Conn) error {
	if _, err := expect(raw, cnxn); err != nil {
		return err
	}
	if _, err := raw.Write(packet{stls, 0x01000000, 0, nil}.bytes()); err != nil {
		return err
	}
	if _, err := expect(raw, stls); err != nil {
		return err
	}
	conn := tls.Server(raw, d.tlsConfig(true))
	if err := conn.Handshake(); err != nil {
		return err
	}
	return d.serveStreams(conn)
}

func (d *device) serveLegacy(conn net.Conn) error {
	if _, err := expect(conn, cnxn); err != nil {
		return err
	}
	for {
		token := make([]byte, 20)
		rand.Read(token)
		if _, err := conn.Write(packet{auth, 1, 0, token}.bytes()); err != nil {
			return err
		}
		p, err := expect(conn, auth)
		if err != nil {
			return err
		}
		switch p.arg0 {
		case 2:
			if d.knows(func(key *rsa.PublicKey) bool {
				return rsa.VerifyPKCS1v15(key, crypto.SHA1, token, p.payload) == nil
			}) {
				return d.serveStreams(conn)
			}
		case 3:
			key, comment, err := parseAndroidKey(p.payload)
			if err != nil {
				return err
			}
			time.Sleep(300 * time.Millisecond) // The user reads the prompt.
			if d.deny {
				return errors.New("denied")
			}
			d.authorize(key, "approved "+comment)
			return d.serveStreams(conn)
		}
	}
}

type stream struct {
	acks   chan struct{}
	input  chan []byte
	closed chan struct{}
}

func (d *device) serveStreams(conn net.Conn) error {
	var writing sync.Mutex
	send := func(p packet) error {
		writing.Lock()
		defer writing.Unlock()
		_, err := conn.Write(p.bytes())
		return err
	}
	if err := send(d.connectPacket()); err != nil {
		return err
	}

	var mu sync.Mutex
	streams := map[uint32]*stream{} // By our ID.
	next := uint32(100)
	defer func() {
		mu.Lock()
		defer mu.Unlock()
		for _, s := range streams {
			close(s.closed)
		}
	}()
	for {
		p, err := readPacket(conn, d.version < 0x01000001)
		if err != nil {
			return err
		}
		mu.Lock()
		s := streams[p.arg1]
		mu.Unlock()
		switch p.command {
		case open:
			service, terminated := strings.CutSuffix(string(p.payload), "\x00")
			if !terminated || p.arg0 == 0 {
				return errors.New("malformed OPEN")
			}
			log.Printf("open %q", service)
			run := d.serviceFor(service)
			if run == nil {
				send(packet{clse, 0, p.arg0, nil})
				continue
			}
			next++
			local, remote := next, p.arg0
			s := &stream{make(chan struct{}, 1), make(chan []byte, 1), make(chan struct{})}
			mu.Lock()
			streams[local] = s
			mu.Unlock()
			send(packet{okay, local, remote, nil})
			go func() {
				s.acks <- struct{}{} // OPEN is the first READY.
				write := func(b []byte) error {
					for len(b) > 0 {
						n := min(len(b), maxPayload)
						select {
						case <-s.acks:
						case <-s.closed:
							return io.ErrClosedPipe
						case <-time.After(20 * time.Second):
							log.Print("no ack")
							return io.ErrClosedPipe
						}
						if err := send(packet{wrte, local, remote, b[:n]}); err != nil {
							return err
						}
						b = b[n:]
					}
					return nil
				}
				read := func() ([]byte, error) {
					select {
					case b := <-s.input:
						return b, send(packet{okay, local, remote, nil})
					case <-s.closed:
						return nil, io.EOF
					}
				}
				run(read, write)
				mu.Lock()
				_, stillOpen := streams[local]
				delete(streams, local)
				mu.Unlock()
				if stillOpen {
					send(packet{clse, local, remote, nil})
				}
			}()
		case okay:
			if s == nil {
				continue
			}
			select {
			case s.acks <- struct{}{}:
			default:
				return errors.New("OKAY without a WRTE")
			}
		case wrte:
			if s == nil {
				continue
			}
			select {
			case s.input <- p.payload:
			default:
				return errors.New("WRTE before the last one was acknowledged")
			}
		case clse:
			mu.Lock()
			if s, ok := streams[p.arg1]; ok {
				close(s.closed)
				delete(streams, p.arg1)
				log.Printf("client closed stream %d", p.arg1)
			}
			mu.Unlock()
		default:
			return fmt.Errorf("unexpected packet %x", p.command)
		}
	}
}

// Services

type service func(read func() ([]byte, error), write func([]byte) error)

func (d *device) serviceFor(name string) service {
	if name == "sync:" {
		return d.serveSync
	}
	if socket, ok := strings.CutPrefix(name, "localabstract:"); ok {
		return d.openAbstract(socket)
	}
	if name == "echo:" {
		return func(read func() ([]byte, error), write func([]byte) error) {
			for {
				b, err := read()
				if err != nil || write(b) != nil {
					return
				}
			}
		}
	}
	kind, command, _ := strings.Cut(name, ":")
	switch {
	case kind == "shell":
		return func(_ func() ([]byte, error), write func([]byte) error) {
			d.fakeCommand(command, func(id byte, b []byte) error {
				if id == 3 {
					return nil
				}
				return write(b)
			})
		}
	case strings.HasPrefix(kind, "shell,v2"):
		return func(read func() ([]byte, error), write func([]byte) error) {
			if strings.HasPrefix(command, "trap") {
				d.runRemover(command, read)
			}
			d.fakeCommand(command, func(id byte, b []byte) error {
				header := binary.LittleEndian.AppendUint32([]byte{id}, uint32(len(b)))
				return write(append(header, b...))
			})
		}
	}
	return nil
}

func (d *device) fakeCommand(command string, emit func(id byte, b []byte) error) {
	if strings.HasPrefix(command, "CLASSPATH=") {
		d.runScrcpy(command, emit)
		return
	}
	if d.displayCommand(command, emit) {
		return
	}
	name, argument, _ := strings.Cut(command, " ")
	code := byte(0)
	switch name {
	case "echo":
		emit(1, []byte(argument+"\n"))
	case "flood": // flood <bytes>: repeats 0 to 250, to show an incorrect sequence.
		size, _ := strconv.Atoi(argument)
		block := make([]byte, 251*1024)
		for i := range block {
			block[i] = byte(i % 251)
		}
		for size > 0 {
			n := min(size, len(block))
			if emit(1, block[:n]) != nil {
				return
			}
			size -= n
		}
	case "tick": // Until the client closes the stream.
		for emit(1, []byte("tick\n")) == nil {
			time.Sleep(20 * time.Millisecond)
		}
		return
	case "fail":
		n, _ := strconv.Atoi(argument)
		emit(2, []byte("failed\n"))
		code = byte(n)
	default:
		emit(2, []byte(name+": not found\n"))
		code = 127
	}
	emit(3, []byte{code})
}
