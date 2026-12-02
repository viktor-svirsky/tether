package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// SOCKS5 on the proxy's port (#263). The tests listen on loopback as proxy_test.go's do, and the
// far ends are at remote, see viaLoopback.

// socksHello connects to the proxy and does the greeting, offering no login.
func socksHello(t *testing.T, proxy string) net.Conn {
	t.Helper()
	conn, err := net.Dial("tcp", proxy)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	conn.SetDeadline(time.Now().Add(fetchTimeout()))
	conn.Write([]byte{5, 1, 0})
	b := make([]byte, 2)
	if _, err := io.ReadFull(conn, b); err != nil || b[0] != 5 || b[1] != 0 {
		t.Fatalf("greeting got %v %v, want 5 0", b, err)
	}
	return conn
}

// socksTarget is target, host:port, as a request carries it: an IPv4 or IPv6 address, or a name.
func socksTarget(target string) []byte {
	host, p, _ := net.SplitHostPort(target)
	n, _ := strconv.Atoi(p)
	var b []byte
	if a, err := netip.ParseAddr(host); err == nil && a.Is4() {
		b = append([]byte{socksIPv4}, a.AsSlice()...)
	} else if err == nil {
		b = append([]byte{socksIPv6}, a.AsSlice()...)
	} else {
		b = append([]byte{socksName, byte(len(host))}, host...)
	}
	return append(b, byte(n>>8), byte(n))
}

// socksAsk sends a request on a greeted connection and reads the reply: its code and the address
// it gives. ok is false when the proxy closed the connection without one.
func socksAsk(conn net.Conn, cmd byte, target string) (rep byte, bound netip.AddrPort, ok bool) {
	return socksSend(conn, append([]byte{5, cmd, 0}, socksTarget(target)...))
}

// socksSend sends a request as raw bytes, and reads the reply as socksAsk does.
func socksSend(conn net.Conn, raw []byte) (rep byte, bound netip.AddrPort, ok bool) {
	conn.Write(raw)
	h := make([]byte, 4)
	if _, err := io.ReadFull(conn, h); err != nil || h[0] != 5 {
		return 0, bound, false
	}
	host, port, r, err := readSocksAddr(conn, h[3])
	if err != nil || r != 0 {
		return 0, bound, false
	}
	a, _ := netip.ParseAddr(host)
	return h[1], netip.AddrPortFrom(a, port), true
}

// socksConnectTo opens a SOCKS5 CONNECT to target, and returns the connection and the reply code.
func socksConnectTo(t *testing.T, proxy, target string) (net.Conn, byte) {
	t.Helper()
	conn := socksHello(t, proxy)
	rep, _, ok := socksAsk(conn, socksConnect, target)
	if !ok {
		t.Fatalf("CONNECT %s got no reply", target)
	}
	return conn, rep
}

// association asks the proxy for a UDP association, and returns its control connection, the
// client's socket and where the proxy takes its datagrams.
func association(t *testing.T, proxy string) (net.Conn, *net.UDPConn, netip.AddrPort) {
	t.Helper()
	conn := socksHello(t, proxy)
	rep, relay, ok := socksAsk(conn, socksAssociate, "0.0.0.0:0")
	if !ok || rep != socksOK {
		t.Fatalf("UDP ASSOCIATE got %d, %v", rep, ok)
	}
	return conn, udpClient(t), relay
}

func udpClient(t *testing.T) *net.UDPConn {
	t.Helper()
	c, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

// sendVia sends payload to target through the association's socket at relay.
func sendVia(c *net.UDPConn, relay netip.AddrPort, target string, payload string) {
	c.WriteToUDPAddrPort(append(append([]byte{0, 0, 0}, socksTarget(target)...), payload...), relay)
}

// recvVia reads one reply within d, and where the header says it came from.
func recvVia(c *net.UDPConn, d time.Duration) (from string, payload string, ok bool) {
	c.SetReadDeadline(time.Now().Add(d))
	buf := make([]byte, 65535)
	n, _, err := c.ReadFromUDPAddrPort(buf)
	if err != nil {
		return "", "", false
	}
	host, port, p, ok := parseSocksUDP(buf[:n])
	if !ok {
		return "", "", false
	}
	return net.JoinHostPort(host, strconv.Itoa(int(port))), string(p), true
}

// echoVia sends msg to an echoing target and says whether it came back from target.
func echoVia(c *net.UDPConn, relay netip.AddrPort, target, msg string) bool {
	sendVia(c, relay, target, msg)
	from, got, ok := recvVia(c, fetchTimeout())
	return ok && got == msg && from == target
}

// onLoopback is where the server sends a datagram for addr at remote, see viaLoopback.
func onLoopback(addr string) string {
	return netip.AddrPortFrom(loopback, netip.MustParseAddrPort(addr).Port()).String()
}

// sentTo records the payloads the server sends out of a cone, by destination.
func sentTo(s *Server) func() map[string][]string {
	var mu sync.Mutex
	sent := map[string][]string{}
	s.mu.Lock()
	send := s.sendTo
	s.sendTo = func(c *net.UDPConn, payload []byte, to netip.AddrPort) error {
		mu.Lock()
		sent[to.String()] = append(sent[to.String()], string(payload))
		mu.Unlock()
		return send(c, payload, to)
	}
	s.mu.Unlock()
	return func() map[string][]string {
		mu.Lock()
		defer mu.Unlock()
		out := map[string][]string{}
		for k, v := range sent {
			out[k] = slices.Clone(v)
		}
		return out
	}
}

// assocsLeft is how many associations the proxy holds.
func (s *Server) assocsLeft() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.proxy.assocs)
}

func TestTheSocksHandshakeRefusesWhatItCantTake(t *testing.T) {
	_, proxy := proxyOn(t)
	// Only a login offered: no acceptable method, and closed.
	conn, err := net.Dial("tcp", proxy)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(fetchTimeout()))
	conn.Write([]byte{5, 1, 2})
	b := make([]byte, 2)
	if _, err := io.ReadFull(conn, b); err != nil || b[1] != 0xff {
		t.Fatalf("a login-only greeting got %v %v, want 5 255", b, err)
	}
	if !ended(conn, bufio.NewReader(conn)) {
		t.Fatal("a login-only greeting left the connection open")
	}
	// A request whose version isn't 5 is closed without a reply.
	conn = socksHello(t, proxy)
	conn.Write([]byte{4, 1, 0, 1, 1, 2, 3, 4, 0, 80})
	if !ended(conn, bufio.NewReader(conn)) {
		t.Fatal("a version 4 request left the connection open")
	}
	// BIND isn't taken, nor an address type that doesn't exist.
	if rep, _, _ := socksAsk(socksHello(t, proxy), 2, echoFarEnd(t)); rep != socksCommandNotOK {
		t.Fatalf("BIND got %d, want %d", rep, socksCommandNotOK)
	}
	if rep, _, _ := socksSend(socksHello(t, proxy), []byte{5, 1, 0, 9, 1, 2, 3, 4, 0, 80}); rep != socksAddressTypeNotOK {
		t.Fatalf("address type 9 got %d, want %d", rep, socksAddressTypeNotOK)
	}
}

// A CONNECT goes out as the HTTP proxy's does, its bytes counted to the proxy once each way.
func TestASocksConnectMovesBytesCountedToTheProxy(t *testing.T) {
	s, proxy := proxyOn(t)
	conn, rep := socksConnectTo(t, proxy, echoFarEnd(t))
	if rep != socksOK || !echoes(conn, bufio.NewReader(conn)) {
		t.Fatalf("CONNECT got %d", rep)
	}
	var m statsMessage
	if !waitFor(5*time.Second, func() bool { m = s.statsMessage(); return m.Proxy.Up == 5 && m.Proxy.Down == 5 }) {
		t.Fatalf("after the tunnel %+v, want 5 up and 5 down", m.Proxy)
	}
	if !slices.Contains(m.Proxy.Served, "127.0.0.1") {
		t.Fatalf("served %q, want the client", m.Proxy.Served)
	}
}

// IPv6 addresses and names work too, a name through Tether's DNS.
func TestASocksConnectTakesIPv6AndNames(t *testing.T) {
	s, proxy := proxyOn(t)
	d := newNamesDoH(t, map[string][]string{"far.example": {remote}})
	viaNames(s, d)
	echo := port(echoFarEnd(t))
	for _, target := range []string{"[2001:db8::7]:" + echo, "far.example:" + echo} {
		conn, rep := socksConnectTo(t, proxy, target)
		if rep != socksOK || !echoes(conn, bufio.NewReader(conn)) {
			t.Fatalf("CONNECT %s got %d", target, rep)
		}
	}
	if d.asked.Load() == 0 {
		t.Fatal("the DoH server was never asked")
	}
	if _, rep := socksConnectTo(t, proxy, "nowhere.example:443"); rep != socksHostUnreachable {
		t.Fatalf("a name with no address got %d, want %d", rep, socksHostUnreachable)
	}
}

// CONNECT follows the HTTP proxy's rules: no iPhone-own address or loopback, no local network with
// Block, and a far end that refuses is said so.
func TestASocksConnectFollowsTheRules(t *testing.T) {
	s, proxy := proxyOn(t)
	ownAre(s, "172.20.10.1/28")
	s.refreshLocal()
	echo := port(echoFarEnd(t))
	for _, target := range []string{"127.0.0.1:" + echo, "172.20.10.1:8118", "[::ffff:127.0.0.1]:" + echo} {
		if _, rep := socksConnectTo(t, proxy, target); rep != socksNotAllowed {
			t.Errorf("%s got %d, want %d", target, rep, socksNotAllowed)
		}
	}
	conn, rep := socksConnectTo(t, proxy, "192.168.1.50:"+echo)
	if rep != socksOK || !echoes(conn, bufio.NewReader(conn)) {
		t.Fatalf("a local network with Allow got %d", rep)
	}
	blockLocal(s, true)
	if !ended(conn, bufio.NewReader(conn)) {
		t.Fatal("Block left an open connection to a local network")
	}
	if _, rep := socksConnectTo(t, proxy, "192.168.1.50:"+echo); rep != socksNotAllowed {
		t.Fatalf("a local network with Block got %d", rep)
	}
	if _, rep := socksConnectTo(t, proxy, refusedPort(t)); rep != socksConnRefused {
		t.Fatalf("a far end that refuses got %d, want %d", rep, socksConnRefused)
	}
}

// One port speaks both: an HTTP CONNECT and a SOCKS5 one open at the same time each carry their bytes.
func TestHTTPAndSocksShareThePort(t *testing.T) {
	_, proxy := proxyOn(t)
	echo := echoFarEnd(t)
	h, hr, status := tunnel(t, proxy, echo)
	sc, rep := socksConnectTo(t, proxy, echo)
	if status != http.StatusOK || rep != socksOK {
		t.Fatalf("HTTP got %d, SOCKS got %d", status, rep)
	}
	if !echoes(sc, bufio.NewReader(sc)) || !echoes(h, hr) {
		t.Fatal("one of the two carries nothing")
	}
}

// A client that connects and says nothing, or stops in the middle of its greeting, is closed after
// the handshake time. One that sends its first byte alone and the rest later is served.
func TestSlowSocksClients(t *testing.T) {
	s := proxyReady(t)
	s.mu.Lock()
	s.proxy.handshake = 300 * time.Millisecond
	s.mu.Unlock()
	s.SetProxy(true, false)
	proxy := proxyListening(t, s)
	for _, sent := range []string{"", "\x05\x02\x00"} {
		conn, err := net.Dial("tcp", proxy)
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		io.WriteString(conn, sent)
		if !ended(conn, bufio.NewReader(conn)) {
			t.Fatalf("a client that sent %q is still connected", sent)
		}
	}
	conn, err := net.Dial("tcp", proxy)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(fetchTimeout()))
	conn.Write([]byte{5})
	time.Sleep(100 * time.Millisecond)
	conn.Write([]byte{1, 0})
	b := make([]byte, 2)
	if _, err := io.ReadFull(conn, b); err != nil || b[1] != 0 {
		t.Fatalf("a greeting sent a byte at a time got %v %v", b, err)
	}
	if rep, _, ok := socksAsk(conn, socksConnect, echoFarEnd(t)); !ok || rep != socksOK || !echoes(conn, bufio.NewReader(conn)) {
		t.Fatalf("then CONNECT got %d %v", rep, ok)
	}
}

// A datagram goes out with the header taken off, and the reply comes back behind a header that says
// where it came from. Both count to the proxy, the payload only.
func TestAUDPAssociationCarriesDatagramsBothWays(t *testing.T) {
	s, proxy := proxyOn(t)
	_, c, relay := association(t, proxy)
	if !relay.Addr().IsLoopback() || relay.Port() == 0 {
		t.Fatalf("the association's socket is at %v, want the address the client reached", relay)
	}
	echo := udpEcho(t)
	if !echoVia(c, relay, echo, "hello") {
		t.Fatal("no echo")
	}
	var m statsMessage
	if !waitFor(5*time.Second, func() bool { m = s.statsMessage(); return m.Proxy.Up == 5 && m.Proxy.Down == 5 }) {
		t.Fatalf("%+v, want 5 up and 5 down", m.Proxy)
	}
	if m.Up != 5 || m.Down != 5 || !slices.Contains(m.Proxy.Served, "127.0.0.1") {
		t.Fatalf("totals %d up %d down, served %q", m.Up, m.Down, m.Proxy.Served)
	}
	big := string(bytes.Repeat([]byte("u"), 2000))
	if !echoVia(c, relay, echo, big) {
		t.Fatal("a 2000 byte datagram didn't come back whole")
	}
}

// A datagram to a name goes to its IPv4 address, looked up once through Tether's DNS for many
// datagrams.
func TestAUDPDatagramToANameIsLookedUpOnce(t *testing.T) {
	s, proxy := proxyOn(t)
	d := newNamesDoH(t, map[string][]string{"far.example": {"2001:db8::7", remote}})
	viaNames(s, d)
	_, c, relay := association(t, proxy)
	echo := port(udpEcho(t))
	var asked int32
	for i := range 3 {
		sendVia(c, relay, "far.example:"+echo, fmt.Sprint(i))
		if from, got, ok := recvVia(c, fetchTimeout()); !ok || got != fmt.Sprint(i) || from != remote+":"+echo {
			t.Fatalf("datagram %d came back as %q from %s, %v", i, got, from, ok)
		}
		if i == 0 {
			asked = d.asked.Load()
		}
	}
	if n := d.asked.Load(); asked == 0 || n != asked {
		t.Fatalf("asked the DNS %d times for the first datagram and %d in all, want none after the first", asked, n)
	}
	// A name with no IPv4 address is asked about once, not for every datagram.
	before := d.asked.Load()
	for range 3 {
		sendVia(c, relay, "nowhere.example:"+echo, "lost")
	}
	if !echoVia(c, relay, remote+":"+echo, "after") || d.asked.Load()-before != 1 {
		t.Fatalf("asked %d times for a name with no address, want once", d.asked.Load()-before)
	}
}

// A reply from any address reaches the client, as through a full cone: a game's peers answer from
// ports the client never sent to.
func TestAUDPAssociationIsAFullCone(t *testing.T) {
	_, proxy := proxyOn(t)
	other, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	far, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer far.Close()
	go func() {
		buf := make([]byte, 100)
		n, from, err := far.ReadFromUDPAddrPort(buf)
		if err == nil {
			other.WriteToUDPAddrPort(buf[:n], from) // from a port the client never sent to
		}
	}()
	_, c, relay := association(t, proxy)
	sendVia(c, relay, viaRemote(far.LocalAddr().String()), "hi")
	from, got, ok := recvVia(c, fetchTimeout())
	if !ok || got != "hi" || from != viaRemote(other.LocalAddr().String()) {
		t.Fatalf("got %q from %s, %v, want the other port's reply", got, from, ok)
	}
}

// Only the client's address may send through its association, from the port its first datagram
// came from: anyone else who learned the socket's port can't use it as an open relay.
func TestOnlyTheClientsPortCanSendThroughItsAssociation(t *testing.T) {
	s, proxy := proxyOn(t)
	sent := sentTo(s)
	_, c, relay := association(t, proxy)
	echo := udpEcho(t)
	if !echoVia(c, relay, echo, "first") {
		t.Fatal("no echo")
	}
	stranger := udpClient(t)
	sendVia(stranger, relay, echo, "stranger")
	if !echoVia(c, relay, echo, "after") {
		t.Fatal("no echo after the stranger's")
	}
	if got := sent()[onLoopback(echo)]; !slices.Equal(got, []string{"first", "after"}) {
		t.Fatalf("sent %q, want the client's two only", got)
	}
	if _, _, ok := recvVia(stranger, 100*time.Millisecond); ok {
		t.Fatal("the stranger got a reply")
	}
	// A request that names the client's port pins it before any datagram.
	control := socksHello(t, proxy)
	named := udpClient(t)
	rep, relay2, _ := socksAsk(control, socksAssociate, "0.0.0.0:"+strconv.Itoa(int(netip.MustParseAddrPort(named.LocalAddr().String()).Port())))
	if rep != socksOK {
		t.Fatalf("UDP ASSOCIATE with a port got %d", rep)
	}
	sendVia(stranger, relay2, echo, "first from a stranger")
	if !echoVia(named, relay2, echo, "named") {
		t.Fatal("the named port was refused after a stranger sent first")
	}
	// Another hotspot address is refused the same way, with nothing sent before.
	a := &socksAssoc{from: netip.MustParseAddr("172.20.10.2")}
	if a.admits(netip.MustParseAddrPort("172.20.10.3:5000")) || !a.admits(netip.MustParseAddrPort("172.20.10.2:5000")) || a.admits(netip.MustParseAddrPort("172.20.10.2:5001")) {
		t.Fatal("admits takes another address, or another port after the first")
	}
}

// Nothing goes to the iPhone's own addresses, loopback, multicast, or an IPv6 far end, which this
// first version doesn't carry. Fragments are dropped.
func TestAUDPAssociationKeepsTheTunnelsRules(t *testing.T) {
	s, proxy := proxyOn(t)
	ownAre(s, "172.20.10.1/28", "203.0.113.5/32")
	s.refreshLocal()
	sent := sentTo(s)
	_, c, relay := association(t, proxy)
	for _, target := range []string{"172.20.10.1:53", "203.0.113.5:53", "127.0.0.1:53", "224.0.0.251:5353", "255.255.255.255:9", "[2001:db8::7]:53", "10.7.0.1:53"} {
		sendVia(c, relay, target, "no")
	}
	echo := udpEcho(t)
	c.WriteToUDPAddrPort(append(append([]byte{0, 0, 1}, socksTarget(echo)...), "fragment"...), relay)
	if !echoVia(c, relay, echo, "yes") {
		t.Fatal("no echo")
	}
	if got := sent(); len(got) != 1 || !slices.Equal(got[onLoopback(echo)], []string{"yes"}) {
		t.Fatalf("sent %v, want only the allowed one", got)
	}
}

// Block covers UDP as it does a tunnel device's: a datagram to a local network goes out with Allow,
// and once Block turns on mid-association the next one doesn't. A reply from a local address is
// dropped too.
func TestBlockCoversAUDPAssociation(t *testing.T) {
	s, proxy := proxyOn(t)
	lan := netip.MustParseAddr("192.168.1.50")
	echo := netip.MustParseAddrPort(udpEcho(t))
	blocked, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer blocked.Close()
	blockedPort := netip.MustParseAddrPort(blocked.LocalAddr().String()).Port()
	s.mu.Lock()
	toNet, fromNet := s.toNet, s.fromNet
	s.toNet = func(a netip.AddrPort) netip.AddrPort {
		if a.Addr() == lan {
			return netip.AddrPortFrom(loopback, a.Port())
		}
		return toNet(a)
	}
	s.fromNet = func(a netip.AddrPort) netip.AddrPort {
		if a.Port() == blockedPort {
			return netip.AddrPortFrom(lan, a.Port())
		}
		return fromNet(a)
	}
	s.mu.Unlock()
	sent := sentTo(s) // before the association: its sender reads the hook without a lock
	_, c, relay := association(t, proxy)
	toLAN := netip.AddrPortFrom(lan, echo.Port()).String()
	sendVia(c, relay, toLAN, "allowed")
	if _, got, ok := recvVia(c, fetchTimeout()); !ok || got != "allowed" {
		t.Fatal("a local network with Allow got nothing back")
	}
	blockLocal(s, true)
	sendVia(c, relay, toLAN, "blocked")
	// The far end answers from a local address first, then from the internet.
	far, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer far.Close()
	go func() {
		buf := make([]byte, 100)
		n, from, err := far.ReadFromUDPAddrPort(buf)
		if err == nil {
			blocked.WriteToUDPAddrPort([]byte("from the LAN"), from)
			far.WriteToUDPAddrPort(buf[:n], from)
		}
	}()
	sendVia(c, relay, viaRemote(far.LocalAddr().String()), "internet")
	if _, got, ok := recvVia(c, fetchTimeout()); !ok || got != "internet" {
		t.Fatalf("got %q, %v, want only the internet's reply", got, ok)
	}
	if _, got, ok := recvVia(c, 200*time.Millisecond); ok {
		t.Fatalf("got %q too", got)
	}
	for to, payloads := range sent() {
		if slices.Contains(payloads, "blocked") {
			t.Fatalf("sent %q to %s with Block", payloads, to)
		}
	}
}

// On an IPv6-only carrier an IPv4 far end is reached through the carrier's NAT64, and its replies
// come back as from the IPv4 address the client sent to.
func TestAUDPAssociationReachesIPv4ThroughTheNAT64(t *testing.T) {
	s, proxy := proxyOn(t)
	withoutIPv4(s)
	_, c, relay := association(t, proxy)
	echo := udpEcho(t)
	for i := range 3 {
		if !echoVia(c, relay, echo, fmt.Sprint("ping ", i)) {
			t.Fatalf("echo %d didn't come back from %s", i, echo)
		}
	}
}

// Paused, the proxy ends its associations and their control connections, and refuses new ones.
// Resumed, it serves again.
func TestPauseEndsUDPAssociations(t *testing.T) {
	s, proxy := proxyOn(t)
	control, c, relay := association(t, proxy)
	echo := udpEcho(t)
	if !echoVia(c, relay, echo, "before") {
		t.Fatal("no echo")
	}
	s.SetProxy(true, true)
	if !ended(control, bufio.NewReader(control)) {
		t.Fatal("pause left the control connection open")
	}
	sendVia(c, relay, echo, "paused")
	if _, got, ok := recvVia(c, 200*time.Millisecond); ok {
		t.Fatalf("paused, got %q back", got)
	}
	if rep, _, _ := socksAsk(socksHello(t, proxy), socksAssociate, "0.0.0.0:0"); rep != socksNotAllowed {
		t.Fatalf("paused, UDP ASSOCIATE got %d", rep)
	}
	if _, rep := socksConnectTo(t, proxy, echoFarEnd(t)); rep != socksNotAllowed {
		t.Fatalf("paused, CONNECT got %d", rep)
	}
	if n := s.assocsLeft(); n != 0 {
		t.Fatalf("%d associations left", n)
	}
	s.SetProxy(true, false)
	_, c, relay = association(t, proxy)
	if !echoVia(c, relay, echo, "resumed") {
		t.Fatal("resumed, no echo")
	}
}

// An association ends with its control connection, and with off and Close.
func TestAnAssociationEndsWithItsControlConnectionOffAndClose(t *testing.T) {
	s, proxy := proxyOn(t)
	control, _, _ := association(t, proxy)
	control.Close()
	if !waitFor(5*time.Second, func() bool { return s.assocsLeft() == 0 && s.proxyFlowsLeft() == 0 }) {
		t.Fatalf("%d associations, %d flows after the control connection closed", s.assocsLeft(), s.proxyFlowsLeft())
	}
	for _, end := range []func(){func() { s.SetProxy(false, false) }, s.Close} {
		s.SetProxy(true, false)
		proxy = proxyListening(t, s)
		control, c, relay := association(t, proxy)
		echo := udpEcho(t)
		if !echoVia(c, relay, echo, "hi") {
			t.Fatal("no echo")
		}
		end()
		if !ended(control, bufio.NewReader(control)) {
			t.Fatal("the control connection is still open")
		}
		if n := s.assocsLeft(); n != 0 {
			t.Fatalf("%d associations left", n)
		}
		sendVia(c, relay, echo, "after")
		if _, got, ok := recvVia(c, 200*time.Millisecond); ok {
			t.Fatalf("got %q back after the end", got)
		}
	}
}

// When iOS closes the app's sockets, the associations end with them: the client asks again.
func TestIOSClosingTheSocketsEndsTheAssociations(t *testing.T) {
	s, proxy := proxyOn(t)
	control, _, _ := association(t, proxy)
	s.wakeProxy(true)
	if !ended(control, bufio.NewReader(control)) || s.assocsLeft() != 0 {
		t.Fatal("the association outlived its sockets")
	}
}

// Past one client's share of associations, a new one is refused, and one that ends makes room.
func TestUDPAssociationsStopAtTheCap(t *testing.T) {
	s := proxyReady(t)
	s.mu.Lock()
	s.proxy.maxAssocs, s.proxy.maxAssocsPerClient = 4, 2
	s.mu.Unlock()
	s.SetProxy(true, false)
	proxy := proxyListening(t, s)
	first, _, _ := association(t, proxy)
	association(t, proxy)
	if rep, _, _ := socksAsk(socksHello(t, proxy), socksAssociate, "0.0.0.0:0"); rep != socksFailed {
		t.Fatalf("one past the cap got %d", rep)
	}
	first.Close()
	if !waitFor(5*time.Second, func() bool { return s.assocsLeft() == 1 }) {
		t.Fatal("the closed association still counts")
	}
	association(t, proxy)
}

// An association whose client sent nothing for udpIdle ends, by the server's clock, as a tunnel
// device's cone does.
func TestAnIdleAssociationEndsByTheServersClock(t *testing.T) {
	priv, _ := keyPair(t)
	s, err := startWithClock([]netip.Addr{loopback}, 0, priv)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	s.mu.Lock()
	viaLoopback(s)
	s.proxy.at = netip.MustParseAddrPort("127.0.0.1:0")
	s.proxy.clients = netip.MustParsePrefix("127.0.0.0/8")
	s.mu.Unlock()
	s.SetProxy(true, false)
	proxy := proxyListening(t, s)
	k := clockOf(s)
	start := time.Now()
	k.set(start)
	k.manualTimers()
	control, c, relay := association(t, proxy)
	for due := (time.Time{}); !due.Equal(start.Add(udpIdle)); {
		select {
		case due = <-k.armed:
		case <-time.After(10 * time.Second):
			t.Fatal("the association's read never waited for udpIdle")
		}
	}
	if !echoVia(c, relay, udpEcho(t), "hi") {
		t.Fatal("no echo")
	}
	k.advance(udpIdle - time.Second)
	if s.assocsLeft() != 1 {
		t.Fatal("the association ended before udpIdle")
	}
	k.advance(time.Second)
	if !ended(control, bufio.NewReader(control)) || s.assocsLeft() != 0 {
		t.Fatal("the association outlived udpIdle")
	}
}

// On an IPv6 control connection UDP ASSOCIATE isn't taken in this version, and CONNECT still is.
func TestUDPAssociateOverIPv6IsRefused(t *testing.T) {
	_, _, at6, _ := proxyOn6(t, netip.IPv6Loopback(), "127.0.0.1/8", "::1/64")
	if rep, _, _ := socksAsk(socksHello(t, at6), socksAssociate, "0.0.0.0:0"); rep != socksCommandNotOK {
		t.Fatalf("UDP ASSOCIATE over IPv6 got %d, want %d", rep, socksCommandNotOK)
	}
	conn, rep := socksConnectTo(t, at6, echoFarEnd(t))
	if rep != socksOK || !echoes(conn, bufio.NewReader(conn)) {
		t.Fatalf("CONNECT over IPv6 got %d", rep)
	}
}

// What a client sends to start, its greeting and its request, never panics the proxy, and a request
// it takes has a host it checks. `go test` runs the seeds. Fuzz with:
// go test -run '^$' -fuzz FuzzSocksRequest
func FuzzSocksRequest(f *testing.F) {
	for _, seed := range [][]byte{
		{5, 1, 0, 5, 1, 0, 1, 1, 2, 3, 4, 0, 80},
		{5, 2, 0, 2, 5, 3, 0, 3, 11, 'e', 'x', 'a', 'm', 'p', 'l', 'e', '.', 'c', 'o', 'm', 1, 187},
		append([]byte{5, 1, 0, 5, 1, 0, 4}, append(make([]byte, 16), 0, 80)...),
		{5, 1, 0, 5, 1, 0, 3, 0, 0, 80},
		{5, 1, 0, 5, 1, 0, 3, 7, 'f', 'e', '8', '0', '%', '1', ']', 0, 80},
		{5, 0, 5, 1, 0, 1},
		{5, 1, 0, 5, 9, 0, 9},
		{4, 1, 0, 80, 1, 2, 3, 4, 0},
	} {
		f.Add(seed)
	}
	f.Fuzz(func(t *testing.T, raw []byte) {
		r := bytes.NewReader(raw)
		if _, err := readSocksGreeting(r); err != nil {
			return
		}
		req, rep, err := readSocksRequest(r)
		if err != nil || rep != 0 {
			return
		}
		if req.host == "" || slices.ContainsFunc([]byte(req.host), func(c byte) bool { return c <= ' ' || c > '~' || c == '[' || c == ']' || c == '%' }) {
			t.Fatalf("%v gave host %q", raw, req.host)
		}
		if a, err := netip.ParseAddr(req.host); err == nil && a.Zone() != "" {
			t.Fatalf("%v gave a zoned address %q", raw, req.host)
		}
	})
}

// A datagram's header, which the client writes, never panics the proxy, and an IPv4 target read
// from it is written back the same, with the payload what follows.
// go test -run '^$' -fuzz FuzzSocksUDPHeader
func FuzzSocksUDPHeader(f *testing.F) {
	f.Add([]byte{0, 0, 0, 1, 1, 2, 3, 4, 0, 53, 'h', 'i'})
	f.Add([]byte{0, 0, 1, 1, 1, 2, 3, 4, 0, 53})
	f.Add(append([]byte{0, 0, 0, 4}, append(make([]byte, 16), 1, 187, 'x')...))
	f.Add([]byte{0, 0, 0, 3, 4, 'a', '.', 'b', 'c', 0, 53})
	f.Add([]byte{0, 0, 0, 3, 200, 'a'})
	f.Add([]byte{0, 0, 0})
	f.Fuzz(func(t *testing.T, b []byte) {
		host, port, payload, ok := parseSocksUDP(b)
		if !ok {
			return
		}
		if len(payload) > len(b) || !bytes.HasSuffix(b, payload) || host == "" {
			t.Fatalf("%v gave %q %d %v", b, host, port, payload)
		}
		if a, err := netip.ParseAddr(host); err == nil && a.Is4() && b[3] == socksIPv4 {
			if again := append(socksAddrAfter([]byte{0, 0, 0}, netip.AddrPortFrom(a, port)), payload...); !bytes.Equal(again[2:], b[2:]) {
				t.Fatalf("%v came back as %v", b, again)
			}
		}
	})
}

// A client that sends faster than the iPhone can pass datagrams on fills its association's queue
// only up to socksQueueBytes, and the rest is dropped: a flood can't grow the app's memory.
func TestAFloodPastTheQueueIsDropped(t *testing.T) {
	s, proxy := proxyOn(t)
	hold := make(chan struct{})
	var sends atomic.Int32
	s.mu.Lock()
	send := s.sendTo
	s.sendTo = func(c *net.UDPConn, payload []byte, to netip.AddrPort) error {
		if sends.Add(1) == 1 {
			<-hold // the first send stalls, as on a slow link
		}
		return send(c, payload, to)
	}
	s.mu.Unlock()
	defer func() {
		select {
		case <-hold:
		default:
			close(hold)
		}
	}()
	_, c, relay := association(t, proxy)
	s.mu.Lock()
	var a *socksAssoc
	for a = range s.proxy.assocs {
	}
	s.mu.Unlock()
	echo := udpEcho(t)
	payload := string(bytes.Repeat([]byte("f"), 4000))
	for range 300 { // 1.2 MB, past the byte cap long before the queue runs out of places
		sendVia(c, relay, echo, payload)
	}
	if !waitFor(5*time.Second, func() bool { return a.cone.queued.Load() > socksQueueBytes-8000 }) {
		t.Fatalf("the queue holds %d bytes, never near its %d", a.cone.queued.Load(), socksQueueBytes)
	}
	time.Sleep(200 * time.Millisecond) // the rest of the flood arrives meanwhile
	if n := a.cone.queued.Load(); n > socksQueueBytes {
		t.Fatalf("the queue holds %d bytes, past its %d", n, socksQueueBytes)
	}
	close(hold)
	if !waitFor(5*time.Second, func() bool { return a.cone.queued.Load() == 0 }) {
		t.Fatalf("%d bytes still queued after the link came back", a.cone.queued.Load())
	}
	if n := int(sends.Load()); n > socksQueueBytes/4000+2 {
		t.Fatalf("sent %d datagrams of 4000 bytes, want at most the queue's worth", n)
	}
	// The flood's own echoes come back first.
	sendVia(c, relay, echo, "after")
	for {
		_, got, ok := recvVia(c, fetchTimeout())
		if !ok {
			t.Fatal("no echo after the flood")
		}
		if got == "after" {
			break
		}
	}
}

// An association that closes while its name lookup still waits on a slow DNS server keeps its
// place under the UDP share until the lookup really ends: opening and closing associations again
// can't take every lookup the proxy has, which CONNECT and plain requests need too.
func TestAClosedAssociationsLookupStillCountsUntilItEnds(t *testing.T) {
	s := proxyReady(t)
	s.mu.Lock()
	s.proxy.maxLookups = 2 // so UDP's share is 1
	s.mu.Unlock()
	s.SetProxy(true, false)
	proxy := proxyListening(t, s)
	d := newNamesDoH(t, map[string][]string{"slow.example": {remote}})
	d.held.Store(true)
	viaNames(s, d)
	echo := port(udpEcho(t))
	for i := range 3 {
		control, c, relay := association(t, proxy)
		sendVia(c, relay, "slow.example:"+echo, "x")
		if i == 0 && !waitFor(5*time.Second, func() bool { return d.asked.Load() > 0 }) {
			t.Fatal("the name was never looked up")
		}
		time.Sleep(100 * time.Millisecond)
		control.Close()
		if !waitFor(5*time.Second, func() bool { return s.assocsLeft() == 0 }) {
			t.Fatal("the association didn't end")
		}
	}
	s.mu.Lock()
	lookups := s.proxy.lookups
	s.mu.Unlock()
	if lookups > 1 {
		t.Fatalf("%d lookups out for closed associations, past UDP's share of 1", lookups)
	}
}

// A lookup that fails slowly is still left alone for socksNameFailed after it ends, not from when
// it started: otherwise every datagram to that name would wait out another slow lookup.
func TestASlowFailedLookupIsKeptFromWhenItEnds(t *testing.T) {
	priv, _ := keyPair(t)
	s, err := startWithClock([]netip.Addr{loopback}, 0, priv)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	var asked atomic.Int32
	s.mu.Lock()
	viaLoopback(s)
	s.proxy.at = netip.MustParseAddrPort("127.0.0.1:0")
	s.proxy.clients = netip.MustParsePrefix("127.0.0.0/8")
	s.proxy.systemLookup = func(context.Context, string) ([]netip.Addr, error) {
		n := asked.Add(1)
		clockOf(s).ahead(time.Duration(n) * (socksNameFailed + time.Second)) // the lookup took longer than that
		return nil, errors.New("no answer")
	}
	s.mu.Unlock()
	s.SetProxy(true, false)
	proxy := proxyListening(t, s)
	_, c, relay := association(t, proxy)
	echo := udpEcho(t)
	for i := range 2 {
		sendVia(c, relay, "slow.example:"+port(echo), "lost")
		if !echoVia(c, relay, echo, fmt.Sprint("marker ", i)) {
			t.Fatal("no echo")
		}
	}
	if n := asked.Load(); n != 1 {
		t.Fatalf("looked the name up %d times, want once", n)
	}
}

// The handshake time covers an HTTP client's first byte and its headers together: one that sends
// its first byte late and then nothing more is closed when the handshake time runs out, not a
// whole handshake time after its first byte.
func TestTheFirstByteCountsAgainstTheHTTPHandshake(t *testing.T) {
	s := proxyReady(t)
	s.mu.Lock()
	s.proxy.handshake = time.Second
	s.mu.Unlock()
	s.SetProxy(true, false)
	proxy := proxyListening(t, s)
	conn, err := net.Dial("tcp", proxy)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	start := time.Now()
	time.Sleep(800 * time.Millisecond)
	io.WriteString(conn, "G") // and nothing more
	if !ended(conn, bufio.NewReader(conn)) {
		t.Fatal("still connected")
	}
	if took := time.Since(start); took > 1500*time.Millisecond {
		t.Fatalf("closed after %v, want about the 1 s handshake time", took)
	}
}
