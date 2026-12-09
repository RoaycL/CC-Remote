// MyDesk: an embedded Tailscale node (tsnet) as a C shared library
// (md_tailnet.dylib / md_tailnet.dll), loaded on demand by custom/tailnet_embedded.rs.
//
// The node runs in user space: no virtual network card, no admin rights. The
// app reaches the tailnet only through what this library exposes:
//
//   - serve: the tailnet's TCP/UDP ports of the LAN-by-ID path are forwarded
//     to the app's bridge on 127.0.0.1. Each connection and datagram starts
//     with the bridge's token (16 bytes) and the tailnet source (4 bytes), so
//     no other local program can pose as a tailnet peer; the controlled side's
//     existing, key-verified LAN session handles the rest;
//   - udp_exchange: one UDP request/reply over the tailnet (the LAN probe);
//   - dial: a one-shot 127.0.0.1 port that, when connected, is piped to a
//     tailnet address (the controlling side's session).
//
// All strings in and out are UTF-8 JSON or plain text; every returned string
// is freed with mdts_free.
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"time"
	"unsafe"

	"tailscale.com/ipn"
	"tailscale.com/tsnet"
)

type node struct {
	server *tsnet.Server
	cancel context.CancelFunc
	err    string
}

var (
	mu      sync.Mutex
	current *node
	serving []io.Closer
)

func init() {
	// No uploads of the node's logs to Tailscale's log service.
	os.Setenv("TS_NO_LOGS_NO_SUPPORT", "true")
}

// dnsLabel: the node's MagicDNS name (from tsnet's Hostname), first label.
func dnsLabel(dns, fallback string) string {
	if label, _, _ := strings.Cut(dns, "."); label != "" {
		return label
	}
	return fallback
}

func cstr(s string) *C.char { return C.CString(s) }
func gostr(p *C.char) string {
	if p == nil {
		return ""
	}
	return C.GoString(p)
}

//export mdts_free
func mdts_free(p *C.char) { C.free(unsafe.Pointer(p)) }

// mdts_start starts the node (stopping a previous one). dir holds its state;
// authKey may be empty (then the status carries a login URL); controlURL
// empty means Tailscale's own. Returns "" or an error.
//
//export mdts_start
func mdts_start(dir, hostname, controlURL, authKey *C.char) *C.char {
	mu.Lock()
	defer mu.Unlock()
	stopLocked()
	s := &tsnet.Server{
		Dir:        gostr(dir),
		Hostname:   gostr(hostname),
		ControlURL: gostr(controlURL),
		AuthKey:    gostr(authKey),
		Ephemeral:  false,
		Logf:       func(string, ...any) {},
		UserLogf:   log.Printf,
	}
	if err := os.MkdirAll(s.Dir, 0o700); err != nil {
		return cstr(err.Error())
	}
	ctx, cancel := context.WithCancel(context.Background())
	n := &node{server: s, cancel: cancel}
	current = n
	go func() {
		if _, err := s.Up(ctx); err != nil && ctx.Err() == nil {
			mu.Lock()
			n.err = err.Error()
			mu.Unlock()
		}
	}()
	return cstr("")
}

func stopLocked() {
	for _, c := range serving {
		c.Close()
	}
	serving = nil
	if current != nil {
		current.cancel()
		current.server.Close()
		current = nil
	}
}

//export mdts_stop
func mdts_stop() {
	mu.Lock()
	defer mu.Unlock()
	stopLocked()
}

// mdts_logout signs the node out and forgets it (the state directory stays
// but holds no usable key).
//
//export mdts_logout
func mdts_logout() *C.char {
	mu.Lock()
	n := current
	mu.Unlock()
	if n == nil {
		return cstr("")
	}
	lc, err := n.server.LocalClient()
	if err == nil {
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		err = lc.Logout(ctx)
	}
	mdts_stop()
	if err != nil {
		return cstr(err.Error())
	}
	return cstr("")
}

type peer struct {
	Name   string   `json:"name"`
	IPs    []string `json:"ips"`
	Online bool     `json:"online"`
}

type status struct {
	State   string   `json:"state"` // stopped, starting, needs_login, running, error
	AuthURL string   `json:"auth_url,omitempty"`
	Error   string   `json:"error,omitempty"`
	Name    string   `json:"name,omitempty"`
	Tailnet string   `json:"tailnet,omitempty"`
	IPs     []string `json:"ips,omitempty"`
	Peers   []peer   `json:"peers,omitempty"`
}

//export mdts_status
func mdts_status() *C.char {
	mu.Lock()
	n := current
	failed := ""
	if n != nil {
		failed = n.err
	}
	mu.Unlock()
	out := status{State: "stopped"}
	if n != nil {
		out = read(n, failed)
	}
	b, _ := json.Marshal(out)
	return cstr(string(b))
}

func read(n *node, failed string) status {
	if failed != "" {
		return status{State: "error", Error: failed}
	}
	lc, err := n.server.LocalClient()
	if err != nil {
		return status{State: "starting"}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	st, err := lc.Status(ctx)
	if err != nil {
		return status{State: "starting"}
	}
	out := status{AuthURL: st.AuthURL}
	switch st.BackendState {
	case ipn.NeedsLogin.String(), ipn.NeedsMachineAuth.String():
		out.State = "needs_login"
	case ipn.Running.String():
		out.State = "running"
	default:
		out.State = "starting"
	}
	if st.CurrentTailnet != nil {
		out.Tailnet = st.CurrentTailnet.Name
	}
	if st.Self != nil {
		out.Name = dnsLabel(st.Self.DNSName, st.Self.HostName)
	}
	for _, ip := range st.TailscaleIPs {
		out.IPs = append(out.IPs, ip.String())
	}
	for _, p := range st.Peer {
		var ips []string
		for _, ip := range p.TailscaleIPs {
			ips = append(ips, ip.String())
		}
		out.Peers = append(out.Peers, peer{Name: dnsLabel(p.DNSName, p.HostName), IPs: ips, Online: p.Online})
	}
	return out
}

func running() (*tsnet.Server, error) {
	mu.Lock()
	defer mu.Unlock()
	if current == nil {
		return nil, errors.New("not running")
	}
	return current.server, nil
}

// mdts_serve forwards the tailnet's tcpPort to 127.0.0.1:localTCP and its
// udpPort to 127.0.0.1:localUDP (request/reply datagrams), each prefixed with
// token (16 bytes) and the source IPv4, until the node stops or mdts_serve is
// called again.
//
//export mdts_serve
func mdts_serve(tcpPort, localTCP, udpPort, localUDP C.int, token unsafe.Pointer) *C.char {
	s, err := running()
	if err != nil {
		return cstr(err.Error())
	}
	tok := C.GoBytes(token, 16)
	ln, err := s.Listen("tcp", fmt.Sprintf(":%d", int(tcpPort)))
	if err != nil {
		return cstr(err.Error())
	}
	pc, err := s.ListenPacket("udp", fmt.Sprintf(":%d", int(udpPort)))
	if err != nil {
		ln.Close()
		return cstr(err.Error())
	}
	mu.Lock()
	for _, c := range serving {
		c.Close()
	}
	serving = []io.Closer{ln, pc}
	mu.Unlock()
	go acceptLoop(ln, fmt.Sprintf("127.0.0.1:%d", int(localTCP)), tok)
	go packetLoop(pc, fmt.Sprintf("127.0.0.1:%d", int(localUDP)), tok)
	return cstr("")
}

// prefix: the token and the IPv4 source, or nil when the source is not one.
func prefix(token []byte, from net.Addr) []byte {
	ap, err := netip.ParseAddrPort(from.String())
	if err != nil || !ap.Addr().Unmap().Is4() {
		return nil
	}
	ip := ap.Addr().Unmap().As4()
	return append(append([]byte(nil), token...), ip[:]...)
}

func acceptLoop(ln net.Listener, local string, token []byte) {
	for {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		go func() {
			defer c.Close()
			head := prefix(token, c.RemoteAddr())
			if head == nil {
				return
			}
			l, err := net.DialTimeout("tcp", local, 5*time.Second)
			if err != nil {
				return
			}
			defer l.Close()
			if _, err := l.Write(head); err != nil {
				return
			}
			pipe(c, l)
		}()
	}
}

// Each tailnet datagram goes to the local responder from a fresh socket; its
// replies go back to the sender. Bounded: 64 in flight.
func packetLoop(pc net.PacketConn, local string, token []byte) {
	slots := make(chan struct{}, 64)
	buf := make([]byte, 2048)
	for {
		n, from, err := pc.ReadFrom(buf)
		if err != nil {
			return
		}
		select {
		case slots <- struct{}{}:
		default:
			continue
		}
		head := prefix(token, from)
		if head == nil {
			<-slots
			continue
		}
		payload := append(head, buf[:n]...)
		go func() {
			defer func() { <-slots }()
			l, err := net.Dial("udp", local)
			if err != nil {
				return
			}
			defer l.Close()
			l.Write(payload)
			l.SetReadDeadline(time.Now().Add(2 * time.Second))
			reply := make([]byte, 2048)
			for {
				m, err := l.Read(reply)
				if err != nil {
					return
				}
				pc.WriteTo(reply[:m], from)
			}
		}()
	}
}

func pipe(a, b net.Conn) {
	done := make(chan struct{}, 2)
	go func() { io.Copy(a, b); done <- struct{}{} }()
	go func() { io.Copy(b, a); done <- struct{}{} }()
	<-done
}

// mdts_udp_exchange sends payload (base64-free raw bytes, length n) to addr
// over the tailnet and returns the first reply, or NULL after timeoutMs.
// *outLen receives its length; free the result with mdts_free.
//
//export mdts_udp_exchange
func mdts_udp_exchange(addr *C.char, payload unsafe.Pointer, n C.int, timeoutMs C.int, outLen *C.int) *C.char {
	*outLen = 0
	s, err := running()
	if err != nil {
		return nil
	}
	ap, err := netip.ParseAddrPort(gostr(addr))
	if err != nil || !ap.Addr().Is4() {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutMs)*time.Millisecond)
	defer cancel()
	c, err := s.Dial(ctx, "udp", ap.String())
	if err != nil {
		return nil
	}
	defer c.Close()
	if dl, ok := ctx.Deadline(); ok {
		c.SetDeadline(dl)
	}
	if _, err := c.Write(C.GoBytes(payload, n)); err != nil {
		return nil
	}
	reply := make([]byte, 2048)
	m, err := c.Read(reply)
	if err != nil {
		return nil
	}
	*outLen = C.int(m)
	return (*C.char)(C.CBytes(reply[:m]))
}

// mdts_dial opens a one-shot listener on 127.0.0.1 and returns its port; the
// first connection to it within timeoutMs is piped to addr on the tailnet.
// Returns 0 on failure.
//
//export mdts_dial
func mdts_dial(addr *C.char, timeoutMs C.int) C.int {
	s, err := running()
	if err != nil {
		return 0
	}
	target := gostr(addr)
	if ap, err := netip.ParseAddrPort(target); err != nil || !ap.Addr().Is4() {
		return 0
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0
	}
	timeout := time.Duration(timeoutMs) * time.Millisecond
	ln.(*net.TCPListener).SetDeadline(time.Now().Add(timeout))
	go func() {
		defer ln.Close()
		local, err := ln.Accept()
		if err != nil {
			return
		}
		defer local.Close()
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		remote, err := s.Dial(ctx, "tcp", target)
		cancel()
		if err != nil {
			return
		}
		defer remote.Close()
		pipe(local, remote)
	}()
	return C.int(ln.Addr().(*net.TCPAddr).Port)
}

// mdts_version: the tsnet build, for logs.
//
//export mdts_version
func mdts_version() *C.char {
	return cstr(strings.TrimSpace(version))
}

const version = "md_tailnet 1"

func main() {}
