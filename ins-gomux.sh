#!/bin/bash
. /usr/local/lib/amber-ghget.sh 2>/dev/null || { echo "[!] /usr/local/lib/amber-ghget.sh missing - run setup1.sh with GH_TOKEN first"; exit 1; }
###############################################################################
# gomux edge installer for aaa-main
#
#   :80   raw SSH -> 22 | raw OpenVPN -> 1194 | HTTP payload -> router
#   :8080 ALL-IN-ONE (extra port): raw SSH | raw OpenVPN | HTTP payload (any method, incl. CONNECT)
#         | TLS -> same as :80 + :443 together. Xray / SSH / OpenVPN all work on it.
#   :443  raw SSH -> 22 | raw OpenVPN -> 1194 | plain HTTP -> router | TLS(h2) -> xray paths
#         TLS(any SNI) -> SSH -> 22, raw OpenVPN -> 1194, else router
#   router: /vless /vmess /trojan-ws /xhttp-* /hu-* -> xray,
#           /api/lease /api/account-token -> trial portal (127.0.0.1:8090),
#           /dropbear-ws -> 2095,
#           everything else -> built-in WS tunnel (wala nang ws-stunnel)
#
# The Go source is embedded below and built on the VPS. The build happens
# BEFORE anything is stopped, so a failed build leaves the old edge untouched.
###############################################################################

set -e

red='\033[0;31m'; green='\033[0;32m'; blue='\033[0;34m'; NC='\033[0m'

echo -e "${blue}[*] Installing gomux edge layer${NC}"

if [ ! -f /etc/xray/xray.crt ] || [ ! -f /etc/xray/xray.key ]; then
    echo -e "${red}[-] Error: /etc/xray/xray.crt or xray.key not found${NC}"
    exit 1
fi

# ---- Go source embedded in this script (xray/gomux.go), built locally on the VPS ----
BUILD_DIR=/tmp/gomux-build
rm -rf "$BUILD_DIR"; mkdir -p "$BUILD_DIR"
cat > "$BUILD_DIR/gomux.go" <<'GOEOF'
// gomux - Go edge multiplexer for aaa-main (ports 80 and 443, plus the all-in-one extra port 8080).
//
//   :80   raw SSH            -> 22
//         raw OpenVPN (tcp)  -> 1194
//         HTTP payload       -> router (below)
//   :443  raw SSH            -> 22
//         raw OpenVPN (tcp)  -> 1194
//         plain HTTP         -> router
//         TLS (h2 offered)   -> TLS terminate -> HTTP path routing to xray
//         TLS (any SNI)      -> TLS terminate -> SSH- -> 22, else router
//
//   router:
//         " /vless" " /vmess" " /trojan-ws" " /xhttp-"           -> xray (by exact path)
//         /hu-vless /hu-vmess /hu-trojan (HTTPUpgrade)         -> lenient HU front (below)
//         " /dropbear-ws"                                -> ws-dropbear (2095)
//         everything else                                -> built-in WS tunnel
//
//   :8080 (-extra) all protocols on ONE port: raw SSH, raw OpenVPN, HTTP payload (GET / CONNECT / any
//         method) -> router, TLS -> terminate -> same as :443. Same applock rules as 80/443.
//         On the extra ports "CONNECT host:port HTTP/1.1" is a CONNECT proxy, local only (host ignored):
//         port 22/1194/... -> local SSH / OpenVPN; port 80/443/8080 -> routed by gomux again, so Xray
//         (ws / xhttp / HTTPUpgrade), SSH, OpenVPN and TLS all work through it. Not an open proxy.
//         A busy / failing extra port is only logged; 80/443 are never affected.
//
// applock: while /etc/vpnlock.d holds at least one *.key, the lock is ON:
//   - raw SSH (22) and raw OpenVPN (1194) without a payload are refused
//   - SSH / OpenVPN with a payload only work with a valid "X-Pass: <key>" header
//     (checked by the built-in WS tunnel / ws-dropbear)
//   - Xray HTTPUpgrade (/hu-*) needs the same "X-Pass: <key>" header, checked here
//     (400 WrongPass!); the header is stripped before it reaches xray
//   - connections that come from 127.0.0.1 (the DNS tunnels: slipstream / vaydns / soar)
//     are not locked, same as in sshonly
// Keys are re-read every 2s, no restart needed.
//
// Xray HTTPUpgrade (/hu-*) works with ANY payload, same as SSH / OpenVPN: the request line may
// be anywhere in the payload (fake first request, stacked requests, [split] / [delay_split]
// packets, absolute URL "GET http://bug.host/hu-vless", any method, any headers or none, any
// case). gomux does not parse it with net/http: it finds the /hu-* request, drops the rest,
// checks X-Pass (in any part of the payload), sends xray a clean upgrade request and relays the
// 101. Extra HTTP packets that follow the request are skipped, bytes glued to it are kept.
// A non-xray HTTP payload waits -hugrace (default 250ms) for a next packet, so a split payload
// whose /hu-* request comes in the 2nd packet is still recognised (use -hugrace 0 to disable).
//
// Xray WebSocket (/vless /vmess /trojan-ws) and XHTTP (/xhttp-*) take ANY payload too: the request may
// come after a fake / CONNECT / stacked request, after [split] / [delay_split] packets, with an absolute
// URL, any method, any case, and a WebSocket request without Sec-WebSocket-Key (a payload usually has none:
// gomux adds one). A normal client that starts with its own WS request (with key) is left alone, same as
// before. For XHTTP the leading fake requests are dropped and the rest goes to the normal http tier.
//
// Build:  go mod init gomux && go build -ldflags "-s -w" -o gomux .
// Test on other ports:  ./gomux -http :9080 -tls :9443
// Normal run uses the defaults (:80 / :443).

package main

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"crypto/tls"
	"encoding/base64"
	"errors"
	"flag"
	"io"
	"io/ioutil"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sync"
	"sync/atomic"
	"strings"
	"time"
)

var (
	sshAddr     = "127.0.0.1:22"
	ovpnAddr    = "127.0.0.1:1194"
	stunnelAddr = "internal" // WS tunnel sa loob ng gomux
	dbwsAddr    = "127.0.0.1:2095"

	vlessAddr  = "127.0.0.1:14016"
	vmessAddr  = "127.0.0.1:23456"
	trojanAddr = "127.0.0.1:25432"
	xhVlAddr   = "127.0.0.1:14017"
	xhVmAddr   = "127.0.0.1:23457"
	xhTrAddr   = "127.0.0.1:25433"
	huVlAddr   = "127.0.0.1:14018"
	huVmAddr   = "127.0.0.1:23458"
	huTrAddr   = "127.0.0.1:25434"
	portalAddr = "127.0.0.1:8090" // trial portal: /api/lease + /api/account-token (app "Lease bug host", works with no data)

	plainL *chanListener // cleartext HTTP (xray paths)  -> http.Server
	tlsL   *chanListener // TLS + h2                     -> http.Server
	tlsCfg *tls.Config

)

// ---------------------------------------------------------------- helpers

type chanListener struct{ ch chan net.Conn }

func (l *chanListener) Accept() (net.Conn, error) {
	c, ok := <-l.ch
	if !ok {
		return nil, errors.New("listener closed")
	}
	return c, nil
}
func (l *chanListener) Close() error   { return nil }
func (l *chanListener) Addr() net.Addr { return &net.TCPAddr{} }

// bconn: a connection whose first bytes can be peeked without being lost.
type bconn struct {
	net.Conn
	r *bufio.Reader
}

func newB(c net.Conn) *bconn { return &bconn{Conn: c, r: bufio.NewReaderSize(c, 16384)} }

func (b *bconn) Read(p []byte) (int, error) { return b.r.Read(p) }

func isTimeout(err error) bool {
	var ne net.Error
	return errors.As(err, &ne) && ne.Timeout()
}

type kind int

const (
	kUnknown kind = iota // nothing arrived within 2s
	kTLS
	kSSH
	kOVPN // raw OpenVPN-over-TCP handshake (no HTTP payload)
	kHTTP // anything else (first line / first packet in data)
)

// classify peeks at the first bytes (waits up to 2s for the client).
func classify(b *bconn, allowTLS bool) (kind, []byte, error) {
	b.SetReadDeadline(time.Now().Add(2 * time.Second))
	defer b.SetReadDeadline(time.Time{})

	first, err := b.r.Peek(1)
	if err != nil {
		if isTimeout(err) {
			return kUnknown, nil, nil
		}
		return kUnknown, nil, err
	}
	if allowTLS && first[0] == 0x16 {
		return kTLS, nil, nil
	}
	head, _ := b.r.Peek(7)
	if string(head) == "SSH-2.0" {
		return kSSH, nil, nil
	}
	// OpenVPN over TCP starts with a 2-byte length (< 256 -> first byte 0x00) followed by the
	// opcode byte of P_CONTROL_HARD_RESET_CLIENT_V2 (0x38) / _V1 (0x08) / _V3 (0x50). Text protocols
	// (HTTP) never start with a control byte.
	// Any 2-byte length (< 1280) and a hard-reset opcode (1 = V1, 7 = V2, 10 = V3 / tls-crypt-v2).
	if len(head) >= 3 && head[0] <= 0x04 && !(head[0] == 0 && head[1] == 0) {
		if op := head[2] >> 3; op == 1 || op == 7 || op == 10 {
			return kOVPN, nil, nil
		}
	}
	// wait for the end of the first line (or timeout / 8 KB)
	for {
		n := b.r.Buffered()
		data, _ := b.r.Peek(n)
		if bytes.IndexByte(data, '\n') >= 0 || n >= 8192 {
			return kHTTP, data, nil
		}
		if _, err := b.r.Peek(n + 1); err != nil {
			return kHTTP, data, nil
		}
	}
}

// ---------------------------------------------------------------- certificate
// gomux is the only component that touches the certificate:
//  - it hot-reloads the certificate files (self-signed on the VPS IP), so a new
//    cert from m-ssl needs no restart

type certStore struct {
	mu        sync.Mutex
	crt, key  string
	cert      *tls.Certificate
	mtime     time.Time
	lastCheck time.Time
}

func (s *certStore) load() error {
	st, err := os.Stat(s.crt)
	if err != nil {
		return err
	}
	c, err := tls.LoadX509KeyPair(s.crt, s.key)
	if err != nil {
		return err
	}
	s.cert, s.mtime = &c, st.ModTime()
	return nil
}

// get is used as tls.Config.GetCertificate; it re-checks the file at most every 30s.
func (s *certStore) get(*tls.ClientHelloInfo) (*tls.Certificate, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if time.Since(s.lastCheck) > 30*time.Second {
		s.lastCheck = time.Now()
		if st, err := os.Stat(s.crt); err == nil && !st.ModTime().Equal(s.mtime) {
			if err := s.load(); err != nil {
				log.Println("cert reload:", err) // keep serving the old one
			} else {
				log.Println("cert reloaded")
			}
		}
	}
	return s.cert, nil
}

// ---------------------------------------------------------------- applock keys

const lockDir = "/etc/vpnlock.d"

var (
	keyMu   sync.Mutex
	keyAt   time.Time
	keyMap  map[string]string // key -> account name
	useSeen = map[string]time.Time{}
)

// lockKeys returns key -> account name, re-read from lockDir at most every 2s.
// An empty map means the lock is OFF.
func lockKeys() map[string]string {
	keyMu.Lock()
	defer keyMu.Unlock()
	if keyMap != nil && time.Since(keyAt) < 2*time.Second {
		return keyMap
	}
	m := map[string]string{}
	files, _ := filepath.Glob(filepath.Join(lockDir, "*.key"))
	for _, f := range files {
		b, err := os.ReadFile(f)
		if err != nil {
			continue
		}
		k := strings.TrimSpace(string(b))
		if k == "" {
			continue
		}
		m[k] = strings.TrimSuffix(filepath.Base(f), ".key")
	}
	keyMap, keyAt = m, time.Now()
	return m
}

func isLocked() bool { return len(lockKeys()) > 0 }

func hostOf(addr string) string {
	if h, _, err := net.SplitHostPort(addr); err == nil {
		return h
	}
	return addr
}

// isLoopbackAddr: true for 127.0.0.0/8 and ::1 (the DNS tunnels connect from there).
func isLoopbackAddr(addr string) bool {
	ip := net.ParseIP(hostOf(addr))
	return ip != nil && ip.IsLoopback()
}

// logUse notes which account's key was used (once per account+IP every 10 minutes).
func logUse(name, ip string) {
	id := name + "|" + ip
	keyMu.Lock()
	defer keyMu.Unlock()
	if t, ok := useSeen[id]; ok && time.Since(t) < 10*time.Minute {
		return
	}
	if len(useSeen) > 5000 {
		useSeen = map[string]time.Time{}
	}
	useSeen[id] = time.Now()
	log.Printf("applock: key=%s ip=%s", name, ip)
}

// huAllowed: Xray HTTPUpgrade (/hu-*) needs "X-Pass: <key>" while the lock is ON.
func huAllowed(w http.ResponseWriter, r *http.Request) bool {
	keys := lockKeys()
	if len(keys) == 0 || isLoopbackAddr(r.RemoteAddr) {
		return true
	}
	ip := hostOf(r.RemoteAddr)
	name, ok := keys[strings.TrimSpace(r.Header.Get("X-Pass"))]
	if !ok {
		logUse("WRONGKEY", ip)
		http.Error(w, "WrongPass!", http.StatusBadRequest)
		return false
	}
	logUse(name, ip)
	r.Header.Del("X-Pass") // the key never reaches xray
	return true
}

func relay(c net.Conn, addr string) {
	if addr == wsInternal {
		wsHandle(c) // walang dial sa 127.0.0.1:700
		return
	}
	// applock: raw SSH / raw OpenVPN (no payload, no key) is refused for outside clients
	if (addr == sshAddr || addr == ovpnAddr) && isLocked() && !isLoopbackAddr(c.RemoteAddr().String()) {
		c.Close()
		return
	}
	d, err := net.DialTimeout("tcp", addr, 5*time.Second)
	if err != nil {
		log.Println("dial", addr, err)
		c.Close()
		return
	}
	done := make(chan struct{}, 2)
	go func() { io.Copy(d, c); done <- struct{}{} }()
	go func() { io.Copy(c, d); done <- struct{}{} }()
	<-done
	c.Close()
	d.Close()
}

func hasXrayPath(data []byte) bool {
	l := bytes.ToLower(data)
	for _, p := range []string{" /vless", " /vmess", " /trojan-ws", " /xhttp-", " /hu-", " /api/lease", " /api/account-token"} {
		if bytes.Contains(l, []byte(p)) {
			return true
		}
	}
	return false
}


// ---------------------------------------------------------------- lenient Xray HTTPUpgrade (any payload)

var (
	// how long a non-xray HTTP payload waits for the next packet (split payloads)
	huGrace = 250 * time.Millisecond
	// a request line for /hu-vless | /hu-vmess | /hu-trojan anywhere in the payload (line start, any method,
	// optional absolute URL, any case). Group 1 = the base path.
	huRe = regexp.MustCompile(`(?im)^[ \t\r]*[a-z]+[ \t]+(?:https?://[^/ \t\r\n]*)?(/hu-(?:vless|vmess|trojan))`)
)

func huFind(data []byte) ([]int, string) {
	m := huRe.FindSubmatchIndex(data)
	if m == nil {
		return nil, ""
	}
	return m, strings.ToLower(string(data[m[2]:m[3]]))
}

func huAddrFor(base string) string {
	switch base {
	case "/hu-vless":
		return huVlAddr
	case "/hu-vmess":
		return huVmAddr
	}
	return huTrAddr
}

func asciiLower(b []byte) []byte {
	o := make([]byte, len(b))
	for i, c := range b {
		if c >= 'A' && c <= 'Z' {
			c += 32
		}
		o[i] = c
	}
	return o
}

// findHeader: value of "Name: value" (name case-insensitive, space after the colon optional,
// line ends in CRLF / LF / end of data), or "".
func findHeader(head []byte, name string) string {
	key := strings.ToLower(name) + ":"
	i := bytes.Index(asciiLower(head), []byte(key))
	if i == -1 {
		return ""
	}
	v := string(head[i+len(key):])
	if j := strings.IndexAny(v, "\r\n"); j != -1 {
		v = v[:j]
	}
	return strings.TrimSpace(v)
}

// huBlockEnd: index just after the header block (blank line) that contains/follows 'from', or -1.
func huBlockEnd(data []byte, from int) int {
	end := -1
	if i := bytes.Index(data[from:], []byte("\r\n\r\n")); i >= 0 {
		end = from + i + 4
	}
	if i := bytes.Index(data[from:], []byte("\n\n")); i >= 0 && (end == -1 || from+i+2 < end) {
		end = from + i + 2
	}
	return end
}

var httpStarts = []string{"get ", "post ", "head ", "put ", "delete ", "options ", "patch ", "connect ", "trace ", "propfind ", "http/"}

func startsHTTP(b []byte) bool {
	n := len(b)
	if n > 9 {
		n = 9
	}
	l := strings.ToLower(string(b[:n]))
	for _, p := range httpStarts {
		if strings.HasPrefix(l, p) {
			return true
		}
	}
	return false
}

// moreData waits up to d for client bytes beyond what is already buffered and returns everything
// buffered (nothing is consumed). ok=false when the connection is closed / broken.
func moreData(b *bconn, d time.Duration) ([]byte, bool) {
	n := b.r.Buffered()
	b.SetReadDeadline(time.Now().Add(d))
	_, err := b.r.Peek(n + 1)
	b.SetReadDeadline(time.Time{})
	data, _ := b.r.Peek(b.r.Buffered())
	return data, err == nil || isTimeout(err) || errors.Is(err, bufio.ErrBufferFull)
}

// huServe handles one HTTPUpgrade connection with any payload (see the header comment).
func huServe(b *bconn, data []byte) {
	defer b.Close()

	// 1. wait (max 4s) until the header block of the /hu-* request is complete
	deadline := time.Now().Add(4 * time.Second)
	var base string
	var start, end int
	for {
		m, bs := huFind(data)
		if m != nil {
			if e := huBlockEnd(data, m[0]); e >= 0 {
				base, start, end = bs, m[0], e
				break
			}
		}
		if time.Now().After(deadline) || len(data) >= 12000 {
			return
		}
		more, ok := moreData(b, 400*time.Millisecond)
		if !ok && len(more) == len(data) {
			return
		}
		data = more
	}
	head := data[:end]
	remote := b.RemoteAddr().String()

	// 2. applock: X-Pass may be in any part of the payload (fake request, split packet, ...)
	if keys := lockKeys(); len(keys) > 0 && !isLoopbackAddr(remote) {
		name, ok := keys[findHeader(head, "X-Pass")]
		if !ok {
			logUse("WRONGKEY", hostOf(remote))
			b.Write([]byte("HTTP/1.1 400 WrongPass!\r\n\r\n"))
			return
		}
		logUse(name, hostOf(remote))
	}
	host := findHeader(data[start:end], "Host")
	if host == "" {
		host = "localhost"
	}

	// 3. drop everything up to the end of the /hu-* request, then any extra HTTP packets that follow
	//    (split / stacked payloads); real tunnel bytes glued to the payload stay in the buffer
	b.r.Discard(end)
	for i := 0; i < 4; i++ {
		buf, _ := b.r.Peek(b.r.Buffered())
		if !startsHTTP(bytes.TrimLeft(buf, "\r\n")) {
			break
		}
		e := huBlockEnd(buf, 0)
		if e < 0 {
			more, ok := moreData(b, 300*time.Millisecond)
			if !ok || len(more) == len(buf) {
				break
			}
			continue
		}
		b.r.Discard(e)
	}

	// 4. clean upgrade request to the xray inbound, relay its answer
	d, err := net.DialTimeout("tcp", huAddrFor(base), 5*time.Second)
	if err != nil {
		log.Println("dial", base, err)
		return
	}
	defer d.Close()
	req := "GET " + base + " HTTP/1.1\r\nHost: " + host + "\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n"
	if _, err := d.Write([]byte(req)); err != nil {
		return
	}
	dr := bufio.NewReaderSize(d, 16384)
	d.SetReadDeadline(time.Now().Add(8 * time.Second))
	var resp []byte
	for len(resp) < 8192 {
		line, err := dr.ReadBytes('\n')
		resp = append(resp, line...)
		if err != nil {
			return
		}
		if len(bytes.TrimSpace(line)) == 0 {
			break
		}
	}
	d.SetReadDeadline(time.Time{})
	b.Write(resp)
	if !bytes.HasPrefix(resp, []byte("HTTP/1.1 101")) && !bytes.HasPrefix(resp, []byte("HTTP/1.0 101")) {
		return
	}

	// 5. tunnel
	done := make(chan struct{}, 2)
	go func() { io.Copy(d, b); done <- struct{}{} }()
	go func() { io.Copy(b, dr); done <- struct{}{} }()
	<-done
}

// ---------------------------------------------------------------- lenient Xray WS / XHTTP (any payload)

var (
	// request line for an Xray WebSocket path anywhere in the payload (line start, any method, optional
	// absolute URL, any case). Group 1 = request target (path + optional query).
	wsRe = regexp.MustCompile(`(?im)^[ \t\r]*[a-z]+[ \t]+(?:https?://[^/ \t\r\n]*)?(/(?:vless|vmess|trojan-ws)(?:\?[^ \t\r\n]*)?)(?:[ \t\r\n]|$)`)
	// request line for an Xray XHTTP path anywhere in the payload
	xhRe = regexp.MustCompile(`(?im)^[ \t\r]*[a-z]+[ \t]+(?:https?://[^/ \t\r\n]*)?/xhttp-(?:vless|vmess|trojan)`)
)

// bufAll returns everything buffered so far (nothing is consumed), or fallback if that is not more.
func bufAll(b *bconn, fallback []byte) []byte {
	if d, err := b.r.Peek(b.r.Buffered()); err == nil && len(d) >= len(fallback) {
		return d
	}
	return fallback
}

type wsReq struct {
	start, end int
	target     string
	key        string
}

// wsFind picks the WebSocket request to forward: the first complete one that already has a
// Sec-WebSocket-Key (so the client's own handshake still validates), else the first complete one.
// pending = a matching request line exists but its header block is not complete yet.
func wsFind(data []byte) (r *wsReq, pending bool) {
	for _, m := range wsRe.FindAllSubmatchIndex(data, -1) {
		e := huBlockEnd(data, m[0])
		if e < 0 {
			pending = true
			continue
		}
		cand := &wsReq{
			start:  m[0],
			end:    e,
			target: string(data[m[2]:m[3]]),
			key:    findHeader(data[m[0]:e], "Sec-WebSocket-Key"),
		}
		if cand.key != "" {
			return cand, false
		}
		if r == nil {
			r = cand
		}
	}
	return r, pending && r == nil
}

func wsAddrFor(target string) string {
	p := strings.ToLower(target)
	if i := strings.IndexByte(p, '?'); i >= 0 {
		p = p[:i]
	}
	switch p {
	case "/vless":
		return vlessAddr
	case "/vmess":
		return vmessAddr
	}
	return trojanAddr
}

// skipHTTP drops extra HTTP request packets that follow a request we already handled (split / stacked
// payloads); real tunnel bytes glued to the payload stay in the buffer.
func skipHTTP(b *bconn) {
	for i := 0; i < 4; i++ {
		buf, _ := b.r.Peek(b.r.Buffered())
		if !startsHTTP(bytes.TrimLeft(buf, "\r\n")) {
			break
		}
		e := huBlockEnd(buf, 0)
		if e < 0 {
			more, ok := moreData(b, 300*time.Millisecond)
			if !ok || len(more) == len(buf) {
				break
			}
			continue
		}
		b.r.Discard(e)
	}
}

// upgradeTunnel sends a clean upgrade request to an xray inbound, relays its answer and, on 101, tunnels.
func upgradeTunnel(b *bconn, addr, req string) {
	d, err := net.DialTimeout("tcp", addr, 5*time.Second)
	if err != nil {
		log.Println("dial", addr, err)
		return
	}
	defer d.Close()
	if _, err := d.Write([]byte(req)); err != nil {
		return
	}
	dr := bufio.NewReaderSize(d, 16384)
	d.SetReadDeadline(time.Now().Add(8 * time.Second))
	var resp []byte
	for len(resp) < 8192 {
		line, err := dr.ReadBytes('\n')
		resp = append(resp, line...)
		if err != nil {
			return
		}
		if len(bytes.TrimSpace(line)) == 0 {
			break
		}
	}
	d.SetReadDeadline(time.Time{})
	b.Write(resp)
	if !bytes.HasPrefix(resp, []byte("HTTP/1.1 101")) && !bytes.HasPrefix(resp, []byte("HTTP/1.0 101")) {
		return
	}
	done := make(chan struct{}, 2)
	go func() { io.Copy(d, b); done <- struct{}{} }()
	go func() { io.Copy(b, dr); done <- struct{}{} }()
	<-done
}

// wsLenient serves an Xray WebSocket request that comes with a payload. It returns false (nothing
// consumed) when there is none, or when the connection starts with a normal WS request that already has
// its key: that one stays on the plain net/http path.
func wsLenient(b *bconn, data []byte) bool {
	if !wsRe.Match(data) {
		return false
	}
	deadline := time.Now().Add(2 * time.Second)
	for {
		r, pending := wsFind(data)
		if r != nil {
			if r.key != "" && len(bytes.TrimSpace(data[:r.start])) == 0 {
				return false
			}
			wsServe(b, data, r)
			return true
		}
		if !pending || time.Now().After(deadline) || len(data) >= 12000 {
			return false
		}
		more, ok := moreData(b, 300*time.Millisecond)
		if !ok && len(more) == len(data) {
			return false
		}
		data = more
	}
}

func wsServe(b *bconn, data []byte, r *wsReq) {
	defer b.Close()
	block := data[r.start:r.end]
	host := findHeader(block, "Host")
	if host == "" {
		host = "localhost"
	}
	key := r.key
	if key == "" {
		raw := make([]byte, 16)
		if _, err := rand.Read(raw); err != nil {
			return
		}
		key = base64.StdEncoding.EncodeToString(raw)
	}
	proto := findHeader(block, "Sec-WebSocket-Protocol")
	b.r.Discard(r.end)
	skipHTTP(b)
	req := "GET " + r.target + " HTTP/1.1\r\nHost: " + host + "\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n" +
		"Sec-WebSocket-Key: " + key + "\r\nSec-WebSocket-Version: 13\r\nX-Real-IP: " + hostOf(b.RemoteAddr().String()) + "\r\n"
	if proto != "" {
		req += "Sec-WebSocket-Protocol: " + proto + "\r\n"
	}
	req += "\r\n"
	upgradeTunnel(b, wsAddrFor(r.target), req)
}

// xhPrelude drops fake / stacked HTTP request blocks that come BEFORE the real /xhttp-* request.
// What stays in the buffer (the real request onward) is served by the normal http tier.
func xhPrelude(b *bconn, data []byte) {
	if !xhRe.Match(data) {
		return
	}
	deadline := time.Now().Add(2 * time.Second)
	for i := 0; i < 4; i++ {
		buf, _ := b.r.Peek(b.r.Buffered())
		t := bytes.TrimLeft(buf, "\r\n")
		if !startsHTTP(t) {
			return
		}
		if loc := xhRe.FindIndex(t); loc != nil && len(bytes.TrimSpace(t[:loc[0]])) == 0 {
			return
		}
		e := huBlockEnd(buf, 0)
		if e < 0 {
			if time.Now().After(deadline) {
				return
			}
			more, ok := moreData(b, 300*time.Millisecond)
			if !ok || len(more) == len(buf) {
				return
			}
			continue
		}
		b.r.Discard(e)
	}
}

// router decides where an HTTP payload goes (xray HTTPUpgrade, xray paths, ws-dropbear, ws-stunnel).
func router(c net.Conn, k kind, data []byte) {
	if k == kHTTP {
		if b, ok := c.(*bconn); ok {
			data = bufAll(b, data)
			if m, _ := huFind(data); m == nil && huGrace > 0 && !hasXrayPath(data) &&
				!bytes.Contains(bytes.ToLower(data), []byte(" /dropbear-ws")) {
				// maybe a split payload: fake request first, the real /hu-* request in the next packet
				if more, good := moreData(b, huGrace); good {
					data = more
				}
			}
			if m, _ := huFind(data); m != nil {
				huServe(b, data)
				return
			}
			// Xray WebSocket / XHTTP with a payload in front (fake request, CONNECT, split, no key, ...)
			if wsLenient(b, bufAll(b, data)) {
				return
			}
			xhPrelude(b, bufAll(b, data))
		}
	}
	switch {
	case k == kSSH:
		relay(c, sshAddr)
	case k == kOVPN:
		relay(c, ovpnAddr)
	case k == kHTTP && hasXrayPath(data):
		plainL.ch <- c
	case k == kHTTP && bytes.Contains(bytes.ToLower(data), []byte(" /dropbear-ws")):
		relay(c, dbwsAddr)
	default:
		relay(c, stunnelAddr)
	}
}

// ---------------------------------------------------------------- built-in WS tunnel (dating ws-stunnel :700)

const (
	bufLen          = 4096 * 4
	idleTimeout     = 180 * time.Second
	response        = "HTTP/1.1 101 Switching Protocols\r\nContent-Length: 104857600000\r\n\r\n"
	sniffMaxPackets = 8
	sniffWait       = 1500 * time.Millisecond
	wsInternal      = "internal"
)

// wsLooksOVPN: first bytes of an OpenVPN-over-TCP client: 2-byte length + opcode byte
// (opcode<<3|keyid, opcode 1..10 covers the hard resets). Text never starts like this.
func wsLooksOVPN(b []byte) bool {
	if len(b) < 3 || b[0] > 0x04 || (b[0] == 0 && b[1] == 0) {
		return false
	}
	op := b[2] >> 3
	return op >= 1 && op <= 10
}

func isTextStart(c byte) bool {
	return c == '\r' || c == '\n' || c == '\t' || (c >= 0x20 && c < 0x7f)
}

// stripHTTP drops leading HTTP text (header blocks ending in a blank line) and returns what
// follows. Text without the blank line yet is dropped completely (its tail comes later).
// "SSH-" is NOT http text: it is returned untouched.
func stripHTTP(b []byte) []byte {
	for len(b) > 0 && isTextStart(b[0]) {
		if bytes.HasPrefix(b, []byte("SSH-")) || bytes.HasPrefix([]byte("SSH-"), b) {
			return b
		}
		end := -1
		if i := bytes.Index(b, []byte("\r\n\r\n")); i != -1 {
			end = i + 4
		}
		if i := bytes.Index(b, []byte("\n\n")); i != -1 && (end == -1 || i+2 < end) {
			end = i + 2
		}
		if end == -1 {
			return nil
		}
		b = b[end:]
	}
	return b
}

// sniffStart is called after the 101 was sent. It returns the first real tunnel bytes the
// client sends (OpenVPN handshake / "SSH-..." banner / anything binary), skipping extra
// HTTP packets of split payloads. Empty result = client stayed quiet (SSH waits for the
// server banner).
func sniffStart(c net.Conn, buf []byte) ([]byte, error) {
	pk := make([]byte, bufLen)
	for i := 0; i <= sniffMaxPackets; i++ {
		buf = stripHTTP(buf)
		if len(buf) >= 3 {
			return buf, nil
		}
		wait := sniffWait
		if len(buf) > 0 {
			wait = 400 * time.Millisecond // 1-2 bytes so far: just need a few more
		}
		c.SetReadDeadline(time.Now().Add(wait))
		m, err := c.Read(pk)
		if m > 0 {
			buf = append(buf, pk[:m]...)
		}
		if err != nil {
			if isTimeout(err) {
				return buf, nil
			}
			if len(buf) == 0 {
				return nil, err
			}
			return buf, nil
		}
	}
	return buf, nil
}

// isLocalTarget: true only if the host part is exactly "localhost" or a
// loopback IP (127.0.0.0/8, ::1). Prefix matching let hosts like
// "127.0.0.1.1.2.3.4.nip.io" through (open proxy).
func isLocalTarget(hostPort string) bool {
	host := hostPort
	if h, _, err := net.SplitHostPort(hostPort); err == nil {
		host = h
	} else {
		host = strings.Trim(hostPort, "[]")
	}
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// pipe copies src -> dst. Idle time is tracked across BOTH directions
// (shared "last"), so a download with a quiet upload is not cut.
func pipe(dst, src net.Conn, last *int64, done chan<- struct{}) {
	defer func() { done <- struct{}{} }()
	buf := make([]byte, bufLen)
	for {
		src.SetReadDeadline(time.Now().Add(5 * time.Second))
		n, err := src.Read(buf)
		if n > 0 {
			atomic.StoreInt64(last, time.Now().UnixNano())
			if _, werr := dst.Write(buf[:n]); werr != nil {
				return
			}
		}
		if err != nil {
			if isTimeout(err) {
				idle := time.Since(time.Unix(0, atomic.LoadInt64(last)))
				if idle < idleTimeout {
					continue
				}
			}
			return
		}
	}
}

func wsHandle(c net.Conn) {
	ip := hostOf(c.RemoteAddr().String())
	defer c.Close()

	c.SetReadDeadline(time.Now().Add(15 * time.Second))
	buf := make([]byte, bufLen)
	n, err := c.Read(buf)
	if err != nil {
		return
	}
	first := buf[:n]

	// raw OpenVPN straight on this port (no HTTP payload, no 101)
	if wsLooksOVPN(first) {
		if len(lockKeys()) > 0 {
			return // applock: OpenVPN needs a payload with a valid X-Pass key
		}
		d, err := net.DialTimeout("tcp", ovpnAddr, 10*time.Second)
		if err != nil {
			log.Println("dial", ovpnAddr, err)
			return
		}
		defer d.Close()
		d.Write(first)
		c.SetReadDeadline(time.Time{})
		var last int64
		atomic.StoreInt64(&last, time.Now().UnixNano())
		done := make(chan struct{}, 2)
		go pipe(d, c, &last, done)
		go pipe(c, d, &last, done)
		<-done
		return
	}

	hostPort := findHeader(first, "X-Real-Host")
	explicit := hostPort != ""
	if !explicit {
		hostPort = sshAddr
	}
	rawSSH := bytes.HasPrefix(first, []byte("SSH-"))

	// Sniff the client when the target is not pinned to something other than SSH:
	// no X-Real-Host, or X-Real-Host pointing at :22 (an SSH payload reused for OpenVPN).
	sniff := false
	if !rawSSH {
		if !explicit {
			sniff = true
		} else if _, p, err := net.SplitHostPort(hostPort); err == nil && (p == "22" || hostPort == sshAddr) {
			sniff = true
		}
	}

	// client bytes that arrived glued to the payload (after the blank line)
	var rest []byte
	if !rawSSH && len(first) > 0 && isTextStart(first[0]) {
		rest = stripHTTP(first)
	}

	if findHeader(first, "X-Split") != "" {
		c.Read(make([]byte, bufLen)) // discard the second packet (own buffer: first/rest alias buf)
	}

	if keys := lockKeys(); len(keys) > 0 {
		name, ok := keys[findHeader(first, "X-Pass")]
		if !ok {
			logUse("WRONGKEY", ip)
			c.Write([]byte("HTTP/1.1 400 WrongPass!\r\n\r\n"))
			return
		}
		logUse(name, ip)
	}
	if !isLocalTarget(hostPort) {
		c.Write([]byte("HTTP/1.1 403 Forbidden!\r\n\r\n"))
		return
	}

	if !strings.Contains(hostPort, ":") {
		hostPort += ":443" // Python default
	}

	var early []byte // client bytes read before the target was known
	if sniff {
		// Answer 101 first, then look at what the client sends next.
		// OpenVPN (tcp) client speaks first: 2-byte length + opcode.
		// SSH clients send "SSH-..." or stay quiet until the server banner.
		if _, err := c.Write([]byte(response)); err != nil {
			return
		}
		var serr error
		early, serr = sniffStart(c, rest)
		if serr != nil {
			return
		}
		if wsLooksOVPN(early) {
			hostPort = ovpnAddr
		}
	}

	d, err := net.DialTimeout("tcp", hostPort, 10*time.Second)
	if err != nil {
		log.Println("dial", hostPort, err)
		return
	}
	defer d.Close()

	if sniff {
		if len(early) > 0 {
			d.Write(early)
		}
	} else if rawSSH {
		// Client sent SSH directly (no HTTP payload): pass it through.
		d.Write(first)
	} else {
		if _, err := c.Write([]byte(response)); err != nil {
			return
		}
		if len(rest) > 0 { // tunnel bytes glued to the payload
			d.Write(rest)
		}
	}
	c.SetReadDeadline(time.Time{})

	var last int64
	atomic.StoreInt64(&last, time.Now().UnixNano())
	done := make(chan struct{}, 2)
	go pipe(d, c, &last, done)
	go pipe(c, d, &last, done)
	<-done // either side ended -> defers close both
}

// ---------------------------------------------------------------- entry points

func handle80(c net.Conn) {
	b := newB(c)
	k, data, err := classify(b, false)
	if err != nil {
		c.Close()
		return
	}
	router(b, k, data)
}

// handleAny: all-in-one handler for the extra ports (default :8080). Raw SSH, raw OpenVPN and any
// HTTP payload behave exactly like :80 (router -> xray / ws-dropbear / ws-stunnel, incl. /hu-* with
// any payload); a TLS ClientHello is terminated like on :443; "CONNECT host:port" is a CONNECT proxy.
func handleAny(c net.Conn) { handleAnyConn(c, true) }

const selfTarget = "self" // CONNECT to 80/443/8080: the tunnel is routed by gomux itself (xray, ssh, ovpn, tls)

func handleAnyConn(c net.Conn, allowConnect bool) {
	b, ok := c.(*bconn)
	if !ok {
		b = newB(c)
	}
	k, data, err := classify(b, true)
	if err != nil {
		b.Close()
		return
	}
	if k == kTLS {
		handleTLS(b)
		return
	}
	if k == kHTTP && allowConnect {
		if t, ok := connectTarget(data); ok {
			connectProxy(b, data, t)
			return
		}
	}
	router(b, k, data)
}

// connectTarget: is this a plain "CONNECT host:port" proxy request?
// The host part is ignored (any name or IP the client uses). Where the tunnel goes depends on the
// PORT only, and only local things are possible, so this is NOT an open proxy:
//   22 / 1194 / 200 / 500 / 666 / 40000 / 51443 / 58080 -> local SSH / OpenVPN (127.0.0.1)
//   80 / 443 / 8080 -> back into gomux itself: what the client sends after the "200" is routed
//                      like on 80/443 (Xray ws / xhttp / HTTPUpgrade, ws-stunnel, dropbear-ws,
//                      raw SSH / OpenVPN, TLS)
// Left to the normal router (old behaviour): a CONNECT line that already carries Upgrade /
// X-Real-Host in its own request block (ws-stunnel style payload) and anything with a /hu-*
// request in the same packet (the lenient HTTPUpgrade front handles that), and any Xray ws / xhttp
// request in the same packet (the lenient ws / xhttp front handles that).
func connectTarget(data []byte) (string, bool) {
	t := bytes.TrimLeft(data, " \t\r\n")
	if len(t) < 8 || !strings.EqualFold(string(t[:8]), "connect ") {
		return "", false
	}
	if m, _ := huFind(data); m != nil || wsRe.Match(data) || xhRe.Match(data) {
		return "", false
	}
	block := t
	if e := huBlockEnd(t, 0); e >= 0 {
		block = t[:e]
	}
	low := bytes.ToLower(block)
	if bytes.Contains(low, []byte("upgrade:")) || bytes.Contains(low, []byte("x-real-host:")) {
		return "", false
	}
	line := t
	if i := bytes.IndexByte(line, '\n'); i >= 0 {
		line = line[:i]
	}
	f := strings.Fields(string(line))
	if len(f) < 2 {
		return "", false
	}
	_, port, err := net.SplitHostPort(f[1])
	if err != nil {
		return "", false
	}
	switch port {
	case "22":
		return sshAddr, true
	case "1194":
		return ovpnAddr, true
	case "200", "500", "666", "40000", "51443", "58080":
		return "127.0.0.1:" + port, true
	case "80", "443", "8080":
		return selfTarget, true
	}
	return "", false
}

// connectProxy answers a CONNECT request with "200 Connection Established", then either tunnels to
// the local SSH / OpenVPN port or (selfTarget) routes what follows through gomux again.
// applock applies (X-Pass header needed while a key exists). A second CONNECT inside is not honoured.
func connectProxy(b *bconn, data []byte, target string) {
	keepOpen := false
	defer func() {
		if !keepOpen {
			b.Close()
		}
	}()

	// wait (max 4s) for the end of the header block
	deadline := time.Now().Add(4 * time.Second)
	end := huBlockEnd(data, 0)
	for end < 0 {
		if time.Now().After(deadline) || len(data) >= 12000 {
			return
		}
		more, ok := moreData(b, 400*time.Millisecond)
		if !ok && len(more) == len(data) {
			return
		}
		data = more
		end = huBlockEnd(data, 0)
	}
	head := data[:end]
	remote := b.RemoteAddr().String()

	if keys := lockKeys(); len(keys) > 0 && !isLoopbackAddr(remote) {
		name, ok := keys[findHeader(head, "X-Pass")]
		if !ok {
			logUse("WRONGKEY", hostOf(remote))
			b.Write([]byte("HTTP/1.1 400 WrongPass!\r\n\r\n"))
			return
		}
		logUse(name, hostOf(remote))
	}

	b.r.Discard(end) // bytes glued to the request (payload, SSH banner, ...) stay in the buffer

	if target == selfTarget {
		if _, err := b.Write([]byte("HTTP/1.1 200 Connection Established\r\n\r\n")); err != nil {
			return
		}
		keepOpen = true // handleAnyConn / router / relay close it from here on
		handleAnyConn(b, false)
		return
	}

	d, err := net.DialTimeout("tcp", target, 5*time.Second)
	if err != nil {
		log.Println("dial", target, err)
		b.Write([]byte("HTTP/1.1 502 Bad Gateway\r\n\r\n"))
		return
	}
	defer d.Close()
	if _, err := b.Write([]byte("HTTP/1.1 200 Connection Established\r\n\r\n")); err != nil {
		return
	}
	done := make(chan struct{}, 2)
	go func() { io.Copy(d, b); done <- struct{}{} }()
	go func() { io.Copy(b, d); done <- struct{}{} }()
	<-done
}

func handle443(c net.Conn) {
	b := newB(c)
	k, data, err := classify(b, true)
	if err != nil {
		c.Close()
		return
	}
	switch k {
	case kSSH:
		relay(b, sshAddr)
	case kOVPN:
		relay(b, ovpnAddr)
	case kHTTP:
		router(b, k, data)
	case kTLS:
		handleTLS(b)
	default:
		c.Close()
	}
}

// handleTLS terminates TLS: h2 clients go to the xray HTTP tier, others are classified again.
func handleTLS(b *bconn) {
	tc := tls.Server(b, tlsCfg)
	tc.SetDeadline(time.Now().Add(10 * time.Second))
	if err := tc.Handshake(); err != nil {
		tc.Close()
		return
	}
	tc.SetDeadline(time.Time{})

	if tc.ConnectionState().NegotiatedProtocol == "h2" {
		tlsL.ch <- tc // http.Server speaks h2 and routes by path
		return
	}
	nb := newB(tc)
	k, data, err := classify(nb, false)
	if err != nil {
		tc.Close()
		return
	}
	router(nb, k, data)
}

// ---------------------------------------------------------------- xray http tier

func newXrayHandler() http.Handler {
	mk := func(addr string) *httputil.ReverseProxy {
		p := httputil.NewSingleHostReverseProxy(&url.URL{Scheme: "http", Host: addr})
		p.FlushInterval = -1
		p.Transport = &http.Transport{
			DialContext:        (&net.Dialer{Timeout: 5 * time.Second}).DialContext,
			DisableCompression: true,
			MaxIdleConnsPerHost: 64,
			IdleConnTimeout:    90 * time.Second,
		}
		orig := p.Director
		p.Director = func(r *http.Request) {
			orig(r)
			if h, _, err := net.SplitHostPort(r.RemoteAddr); err == nil {
				r.Header.Set("X-Real-IP", h)
			}
		}
		p.ErrorLog = log.New(ioutil.Discard, "", 0)
		return p
	}
	vless, vmess, trojan := mk(vlessAddr), mk(vmessAddr), mk(trojanAddr)
	xhVl, xhVm, xhTr := mk(xhVlAddr), mk(xhVmAddr), mk(xhTrAddr)
	huVl, huVm, huTr := mk(huVlAddr), mk(huVmAddr), mk(huTrAddr)
	portal := mk(portalAddr)

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p := r.URL.Path
		if strings.HasPrefix(p, "/hu-") && !huAllowed(w, r) {
			return
		}
		switch lp := strings.ToLower(p); {
		case lp == "/vless":
			vless.ServeHTTP(w, r)
		case lp == "/vmess":
			vmess.ServeHTTP(w, r)
		case lp == "/trojan-ws":
			trojan.ServeHTTP(w, r)
		case lp == "/api/lease" || lp == "/api/account-token":
			portal.ServeHTTP(w, r)
		case strings.HasPrefix(p, "/xhttp-vless"):
			xhVl.ServeHTTP(w, r)
		case strings.HasPrefix(p, "/xhttp-vmess"):
			xhVm.ServeHTTP(w, r)
		case strings.HasPrefix(p, "/xhttp-trojan"):
			xhTr.ServeHTTP(w, r)
		case strings.HasPrefix(p, "/hu-vless"):
			huVl.ServeHTTP(w, r)
		case strings.HasPrefix(p, "/hu-vmess"):
			huVm.ServeHTTP(w, r)
		case strings.HasPrefix(p, "/hu-trojan"):
			huTr.ServeHTTP(w, r)
		default:
			http.Error(w, "503 Service Unavailable", http.StatusServiceUnavailable)
		}
	})
}

func listen(addr string, h func(net.Conn)) {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		log.Fatal(err)
	}
	log.Println("listening on", addr)
	for {
		c, err := ln.Accept()
		if err != nil {
			log.Println(err)
			time.Sleep(100 * time.Millisecond)
			continue
		}
		go h(c)
	}
}

// listenSoft: like listen, but a port that cannot be opened (already in use, ...) is only logged,
// so an extra port can never take the 80/443 edge down.
func listenSoft(addr string, h func(net.Conn)) {
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		log.Println("extra port", addr, "skipped:", err)
		return
	}
	log.Println("listening on", addr, "(all protocols)")
	for {
		c, err := ln.Accept()
		if err != nil {
			log.Println(err)
			time.Sleep(100 * time.Millisecond)
			continue
		}
		go h(c)
	}
}

func main() {
	httpAddr := flag.String("http", ":80", "cleartext listen address")
	tlsAddr := flag.String("tls", ":443", "TLS listen address")
	extraAddrs := flag.String("extra", ":8080", "extra all-protocol listen addresses (SSH / OpenVPN / HTTP payload / TLS), comma separated, \"\" = none")
	certFile := flag.String("cert", "/etc/xray/xray.crt", "TLS certificate")
	keyFile := flag.String("key", "/etc/xray/xray.key", "TLS private key")
	flag.StringVar(&sshAddr, "ssh", sshAddr, "OpenSSH target")
	flag.StringVar(&ovpnAddr, "ovpn", ovpnAddr, "OpenVPN target (raw OpenVPN handshake)")
	flag.StringVar(&stunnelAddr, "stunnel", stunnelAddr, "default route: internal = built-in WS tunnel, o host:port")
	flag.StringVar(&dbwsAddr, "dbws", dbwsAddr, "ws-dropbear target (/dropbear-ws)")
	flag.DurationVar(&huGrace, "hugrace", huGrace, "wait for the next packet of a split payload before routing a non-xray HTTP payload (0 = off)")
	flag.Parse()

	store := &certStore{crt: *certFile, key: *keyFile}
	if err := store.load(); err != nil {
		log.Fatal("cert: ", err)
	}
	store.lastCheck = time.Now()
	cfgH2 := &tls.Config{
		GetCertificate: store.get,
		MinVersion:   tls.VersionTLS10,
		NextProtos:   []string{"h2", "http/1.1"},
	}
	tlsCfg = &tls.Config{
		GetCertificate: store.get,
		MinVersion:   tls.VersionTLS10,
		// clients that offer h2 get the h2-capable config,
		// everyone else gets no ALPN
		GetConfigForClient: func(h *tls.ClientHelloInfo) (*tls.Config, error) {
			for _, p := range h.SupportedProtos {
				if p == "h2" {
					return cfgH2, nil
				}
			}
			return nil, nil
		},
	}

	plainL = &chanListener{ch: make(chan net.Conn, 64)}
	tlsL = &chanListener{ch: make(chan net.Conn, 64)}
	handler := newXrayHandler()
	quiet := log.New(ioutil.Discard, "", 0)
	go (&http.Server{Handler: handler, IdleTimeout: 24 * time.Hour, ErrorLog: quiet}).Serve(plainL)
	go (&http.Server{Handler: handler, IdleTimeout: 24 * time.Hour, ErrorLog: quiet}).Serve(tlsL)

	for _, a := range strings.Split(*extraAddrs, ",") {
		if a = strings.TrimSpace(a); a != "" {
			go listenSoft(a, handleAny)
		}
	}

	go listen(*httpAddr, handle80)
	listen(*tlsAddr, handle443)
}
GOEOF

GO_OK=0

# ---- Go compiler: tarball hosted in the GitHub release assets (no apt, no fallback) ----
# Intel/AMD (x86_64)
GO_TGZ_URL_AMD64="https://go.dev/dl/go1.27.2.linux-amd64.tar.gz"
GO_TGZ_SHA256_AMD64="ecbadb99091a3f46e31f5f934b068b1864eafa7995211b39eaddf76996045fe5"   # sha256 of go1.27.2.linux-amd64.tar.gz (https://go.dev/dl/) - REQUIRED
# ARM (aarch64)
GO_TGZ_URL_ARM64="https://go.dev/dl/go1.27.2.linux-arm64.tar.gz"
GO_TGZ_SHA256_ARM64="94f3e30b8e374bc285e7dadc11e0865726b9bc6e85b841ccceaabc0214c6b7c8"   # sha256 of go1.27.2.linux-arm64.tar.gz - REQUIRED for ARM
GO_TMP=/tmp/go-toolchain

go_fail() {
    echo -e "${red}[x] $1 Nothing was changed.${NC}"
    rm -rf "$GO_TMP" "$BUILD_DIR" /tmp/gocache /tmp/gopath
    exit 1
}

case "$(uname -m)" in
    x86_64)        GO_TGZ_URL="$GO_TGZ_URL_AMD64"; GO_TGZ_SHA256="$GO_TGZ_SHA256_AMD64" ;;
    aarch64|arm64) GO_TGZ_URL="$GO_TGZ_URL_ARM64"; GO_TGZ_SHA256="$GO_TGZ_SHA256_ARM64" ;;
    *) go_fail "Unsupported CPU: $(uname -m) (only x86_64 and aarch64)." ;;
esac
[ -n "$GO_TGZ_URL" ] || go_fail "Go tarball URL is empty for $(uname -m) - set it in this script."
[ -n "$GO_TGZ_SHA256" ] || go_fail "Go tarball sha256 is empty for $(uname -m) - set it in this script."

rm -rf "$GO_TMP"; mkdir -p "$GO_TMP"
gh_get "$GO_TGZ_URL" "$GO_TMP/go.tgz" || go_fail "Cannot download the Go tarball from GitHub."
echo "$GO_TGZ_SHA256  $GO_TMP/go.tgz" | sha256sum -c - >/dev/null 2>&1 || go_fail "Go tarball sha256 mismatch - refusing to use it."
tar -C "$GO_TMP" -xzf "$GO_TMP/go.tgz" || go_fail "Cannot extract the Go tarball."
GO_BIN="$GO_TMP/go/bin/go"
[ -x "$GO_BIN" ] || go_fail "go binary not found inside the tarball."

# go.mod build (works on every Go version; GOPATH mode is not needed)
export HOME=/root GOCACHE=/tmp/gocache GOPATH=/tmp/gopath GOTOOLCHAIN=local GOPROXY=off GO111MODULE=on CGO_ENABLED=0
if (cd "$BUILD_DIR" && "$GO_BIN" mod init wsgo >/dev/null 2>&1 \
    && "$GO_BIN" build -ldflags "-s -w" -o gomux .); then
    GO_OK=1
fi
# the toolchain is only needed for the build
rm -rf "$GO_TMP" /tmp/gocache /tmp/gopath

if [ "$GO_OK" != "1" ]; then
    echo -e "${red}[-] gomux build failed. Old edge layer (if any) was NOT touched.${NC}"
    rm -rf "$BUILD_DIR" /tmp/gocache /tmp/gopath
    exit 1
fi
echo -e "${green}[+] gomux built${NC}"

systemctl stop gomux 2>/dev/null || true

install -m 755 "$BUILD_DIR/gomux" /usr/local/bin/gomux
rm -rf "$BUILD_DIR" /tmp/gocache /tmp/gopath

cat > /etc/systemd/system/gomux.service <<'EOF'
[Unit]
Description=gomux edge layer (80/443/8080 multiplexer)
After=network.target nss-lookup.target

[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/gomux
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
LimitNOFILE=1048576
Restart=always
RestartSec=2
OOMScoreAdjust=-500

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now gomux >/dev/null 2>&1 || true
sleep 1

if systemctl is-active --quiet gomux; then
    echo -e "${green}[+] gomux is running${NC}"
    # tanggalin ang lumang ws-stunnel pagkatapos lang gumana ang bagong gomux
    systemctl disable --now ws-stunnel >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/ws-stunnel.service /usr/local/bin/ws-stunnel
    systemctl daemon-reload
else
    echo -e "${red}[-] gomux failed to start - check: journalctl -u gomux -e${NC}"
    systemctl status gomux --no-pager || true
    exit 1
fi

echo -e "${blue}[*] Architecture Summary:${NC}"
echo -e "    Port 80/443 + 8080 all-in-one (gomux)"
echo -e "      ├─ SSH detection  -> OpenSSH (22)"
echo -e "      ├─ 8080: SSH / OpenVPN / HTTP payload / TLS -> same routes as 80+443"
echo -e "      ├─ 8080: CONNECT host:22|1194 -> local SSH / OpenVPN; CONNECT host:80|443 -> routed again (xray, ssh, ovpn, tls)"
echo -e "      ├─ raw OpenVPN    -> openvpn (1194)"
echo -e "      ├─ /vless /vmess /trojan-ws /xhttp-*  -> xray"
echo -e "      ├─ /hu-* (HTTPUpgrade, ANY payload: split / stacked / fake request) -> xray"
echo -e "      ├─ /vless /vmess /trojan-ws /xhttp-* also take ANY payload (fake request / CONNECT / split)"
echo -e "      │    (applock: raw SSH/OVPN and /hu-* need X-Pass key while /etc/vpnlock.d has a key)"
echo -e "      ├─ /dropbear-ws   -> ws-dropbear (2095)"
echo -e "      └─ everything else -> built-in WS tunnel (wala nang ws-stunnel)"
