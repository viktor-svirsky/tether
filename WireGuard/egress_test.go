package main

// Where the server's own connections go on a Wi-Fi network, see egress.go.

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"golang.org/x/net/icmp"
	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/waiter"
)

// routeLasts is how long a decision lasts in these tests, on the permission's clock, which only
// moves when a test moves it.
const routeLasts = 6 * time.Second

type egressRun struct {
	t   *testing.T
	s   *Server
	c   *client
	k   *awakeClock
	lo  int // lo0's index, which loopback's far ends are reached through
	en  int // another interface's
	gen uint64

	mu    sync.Mutex
	conns []*dialed
}

// dialed is a connection the server made with the test's dialer.
type dialed struct {
	net.Conn
	address string
	index   int // the interface its socket was bound to
	closed  atomic.Bool
}

func (d *dialed) Close() error {
	d.closed.Store(true)
	return d.Conn.Close()
}

// startEgress starts a server on a Wi-Fi network with one device and the run 1, with its first
// decision in force from the start. Its dials go through the server's own pin, to loopback for
// remote.
func startEgress(t *testing.T, mode egressMode, index int) *egressRun {
	t.Helper()
	return startEgressAfter(t, mode, index, afterFunc)
}

// startEgressAfter is startEgress with the server's timers made by after.
func startEgressAfter(t *testing.T, mode egressMode, index int, after func(time.Duration, func()) func() bool) *egressRun {
	t.Helper()
	r := &egressRun{t: t, k: &awakeClock{}, lo: interfaceIndex(t, "lo0"), en: interfaceIndex(t, "en0"), gen: 1}
	wifi, err := newWiFiPolicy(r.lo, netip.MustParsePrefix("192.168.8.0/24"), r.k.now()+time.Hour, r.k.now)
	if err != nil {
		t.Fatal(err)
	}
	wifi.egress = egressDecision{run: 1, generation: 1, mode: mode, index: index, until: r.k.now() + routeLasts}
	sPriv, sPub := keyPair(t)
	cPriv, cPub := keyPair(t)
	r.s, err = start([]netip.Addr{loopback}, 0, sPriv, net.InterfaceAddrs, time.Now, after, wifi)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(r.s.Close)
	r.s.mu.Lock()
	viaLoopback(r.s)
	r.s.dial = r.dial
	r.s.mu.Unlock()
	addr := netip.MustParseAddr("10.7.0.2")
	if err := r.s.SetPeers([]Peer{{PublicKey: cPub, Address: addr}}); err != nil {
		t.Fatal(err)
	}
	r.c = newClient(t, r.s, sPub, cPriv, addr)
	return r
}

// dial is the server's dialer without its checks of where it goes, so loopback can be reached: it
// pins as the server's does, and reads back what the socket got.
func (r *egressRun) dial(ctx context.Context, network, address string) (net.Conn, error) {
	to := address // a name is dialed as it is
	if a, err := netip.ParseAddrPort(address); err == nil && a.Addr() == netip.MustParseAddr(remote) {
		to = netip.AddrPortFrom(loopback, a.Port()).String()
	}
	index := 0
	d := net.Dialer{Timeout: 5 * time.Second, ControlContext: func(ctx context.Context, network, _ string, c syscall.RawConn) error {
		if err := r.s.pinDial(ctx, network, c); err != nil {
			return err
		}
		index = optionOn(c, strings.HasSuffix(network, "6"))
		return nil
	}}
	conn, err := d.DialContext(ctx, network, to)
	if err != nil {
		return nil, err
	}
	got := &dialed{Conn: conn, address: address, index: index}
	r.mu.Lock()
	r.conns = append(r.conns, got)
	r.mu.Unlock()
	return got, nil
}

func (r *egressRun) dials() []*dialed {
	r.mu.Lock()
	defer r.mu.Unlock()
	return slices.Clone(r.conns)
}

// decision is a fresh decision, newer than every one before.
func (r *egressRun) decision(mode egressMode, index int) egressDecision {
	r.gen++
	return egressDecision{run: 1, generation: r.gen, mode: mode, index: index, until: r.k.now() + routeLasts}
}

func (r *egressRun) decide(mode egressMode, index int) {
	r.t.Helper()
	if err := r.s.SetEgress(r.decision(mode, index)); err != nil {
		r.t.Fatal(err)
	}
}

func optionOn(c syscall.RawConn, v6 bool) int {
	level, option := unix.IPPROTO_IP, unix.IP_BOUND_IF
	if v6 {
		level, option = unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF
	}
	index := -1
	c.Control(func(fd uintptr) {
		if v, err := unix.GetsockoptInt(int(fd), level, option); err == nil {
			index = v
		}
	})
	return index
}

// optionOf is the interface conn's socket is bound to, 0 for none.
func optionOf(t *testing.T, conn any, v6 bool) int {
	if r, ok := conn.(*routeConn); ok {
		conn = r.Conn
	}
	t.Helper()
	sc, ok := conn.(syscall.Conn)
	if !ok {
		t.Fatalf("%T has no socket to look at", conn)
	}
	raw, err := sc.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	return optionOn(raw, v6)
}

func (r *egressRun) cones() []*cone {
	r.s.mu.Lock()
	defer r.s.mu.Unlock()
	var all []*cone
	for _, c := range r.s.cones {
		all = append(all, c)
	}
	return all
}

// udpFarEnd echoes on network and counts what it got.
func udpFarEnd(t *testing.T, network, address string) (addr netip.AddrPort, got *atomic.Int32) {
	t.Helper()
	c, err := net.ListenPacket(network, address)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	got = new(atomic.Int32)
	go func() {
		buf := make([]byte, 2048)
		for {
			n, from, err := c.ReadFrom(buf)
			if err != nil {
				return
			}
			got.Add(1)
			c.WriteTo(buf[:n], from)
		}
	}()
	return netip.MustParseAddrPort(c.LocalAddr().String()), got
}

// sendsFrom records the interface of each socket that sends a UDP packet for a device or a lookup.
func (r *egressRun) sendsFrom() (indexes func() []int) {
	var mu sync.Mutex
	var seen []int
	r.s.mu.Lock()
	defer r.s.mu.Unlock()
	send := r.s.sendTo
	r.s.sendTo = func(c *net.UDPConn, payload []byte, to netip.AddrPort) error {
		index := optionOf(r.t, c, false)
		mu.Lock()
		seen = append(seen, index)
		mu.Unlock()
		return send(c, payload, to)
	}
	return func() []int {
		mu.Lock()
		defer mu.Unlock()
		return slices.Clone(seen)
	}
}

// useDoH has the server ask d with its own clients, trusting d's certificate, at url.
func (r *egressRun) useDoH(d *dohServer, url string) {
	trust := d.Client().Transport.(*http.Transport).TLSClientConfig
	for _, c := range []*http.Client{r.s.dohClient, r.s.dohSpare} {
		c.Transport.(*http.Transport).TLSClientConfig = &tls.Config{RootCAs: trust.RootCAs}
	}
	r.s.SetDNS(&dnsUpstream{doh: url + "/abc123"})
}

// dialedOn checks every connection the server made to address is on the interface index, and that
// there is one.
func (r *egressRun) dialedOn(address string, index int) {
	r.t.Helper()
	n := 0
	for _, d := range r.dials() {
		if d.address == address {
			n++
			if d.index != index {
				r.t.Errorf("%s: a socket on interface %d, want %d", address, d.index, index)
			}
		}
	}
	if n == 0 {
		r.t.Errorf("%s was never dialed", address)
	}
}

func TestEveryOutgoingSocketIsBoundToThePinnedInterface(t *testing.T) {
	r := startEgress(t, egressPin, interfaceIndex(t, "lo0"))
	sends := r.sendsFrom()

	tcp := tcpServer(t, 1000)
	if n, err := fetch(t, r.c, tcp); err != nil || n != 1000 {
		t.Fatalf("TCP: %d bytes, %v", n, err)
	}
	r.dialedOn(tcp, r.lo)

	if err := echoOnce(r.c, udpEcho(t), "hello", fetchTimeout()); err != nil {
		t.Fatalf("UDP: %v", err)
	}
	if cones := r.cones(); len(cones) != 1 || optionOf(t, cones[0].conn, false) != r.lo {
		t.Errorf("the UDP port's socket isn't on the pinned interface: %v", cones)
	}

	plain := newPlain(t, 1)
	viaPlain(r.s, plain)
	for _, overTCP := range []bool{false, true} {
		q := lookupFor(t, 1, "example.com.", 0)
		if _, n := read(t, r.s.resolve(r.s.ctx, q, overTCP)); n != 1 {
			t.Fatalf("plain DNS over TCP %v: %d records", overTCP, n)
		}
	}
	r.dialedOn(plain.addr.String(), r.lo)

	d := newDoH(t, 1)
	r.useDoH(d, d.URL)
	q := lookupFor(t, 2, "example.com.", 0)
	if _, n := read(t, r.s.resolve(r.s.ctx, q, false)); n != 1 {
		t.Fatalf("DoH: %d records", n)
	}
	r.dialedOn(strings.TrimPrefix(d.URL, "https://"), r.lo)

	got := sends()
	if len(got) < 2 || slices.ContainsFunc(got, func(i int) bool { return i != r.lo }) {
		t.Errorf("UDP sent from sockets on %v, want only %d", got, r.lo)
	}

	r.s.pings.once.Do(r.s.startPinging)
	first := r.s.pings.conn.Load()
	if first == nil {
		t.Fatal("no ping socket")
	}
	if i := optionOf(t, first.PacketConn, false); i != r.lo {
		t.Errorf("the ping socket is on interface %d, want %d", i, r.lo)
	}
	first.Close() // as iOS does during a phone call
	if !waitFor(5*time.Second, func() bool { return r.s.pings.conn.Load() != first }) {
		t.Fatal("no new ping socket")
	}
	if i := optionOf(t, r.s.pings.conn.Load().PacketConn, false); i != r.lo {
		t.Errorf("opened again, the ping socket is on interface %d, want %d", i, r.lo)
	}
}

// The server's own dialer, with its checks of where it goes, pins too.
func TestTheServersDialerPins(t *testing.T) {
	r := startEgress(t, egressPin, interfaceIndex(t, "lo0"))
	real := &net.Dialer{ControlContext: r.s.control}
	r.s.dial = real.DialContext
	_, port, _ := net.SplitHostPort(tcpServer(t, 1))
	conn, err := r.s.dialTCP(r.s.ctx, netip.MustParseAddrPort("127.0.0.1:"+port), func(bool) {})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if i := optionOf(t, conn, false); i != r.lo {
		t.Errorf("on interface %d, want %d", i, r.lo)
	}
	// And keeps what was barred barred.
	if _, err := r.s.dialTCP(r.s.ctx, netip.MustParseAddrPort("192.168.8.1:80"), func(bool) {}); !errors.Is(err, errOnWiFi) {
		t.Errorf("into the Wi-Fi network: %v", err)
	}
}

func TestTheNAT64SocketIsBoundToo(t *testing.T) {
	r := startEgress(t, egressPin, interfaceIndex(t, "lo0"))
	far, got := udpFarEnd(t, "udp6", "[::1]:0")
	s, lo6 := r.s, netip.IPv6Loopback()
	s.mu.Lock()
	s.nat64.lookup = func(context.Context) (netip.Prefix, error) { return carrierNAT64, nil }
	send, from := s.sendTo, s.fromNet
	s.sendTo = func(c *net.UDPConn, payload []byte, dst netip.AddrPort) error {
		if dst.Addr() == netip.MustParseAddr(remote) {
			return unreachable("sendto")
		}
		return send(c, payload, dst)
	}
	s.toNet = func(a netip.AddrPort) netip.AddrPort {
		if a.Addr() == remoteVia {
			return netip.AddrPortFrom(lo6, a.Port())
		}
		return a // remote too, so its direct send is the one refused
	}
	s.fromNet = func(a netip.AddrPort) netip.AddrPort {
		if a.Addr() == lo6 {
			return netip.AddrPortFrom(remoteVia, a.Port())
		}
		return from(a)
	}
	s.mu.Unlock()
	if err := echoOnce(r.c, net.JoinHostPort(remote, fmt.Sprint(far.Port())), "hello", fetchTimeout()); err != nil {
		t.Fatal(err)
	}
	cones := r.cones()
	if len(cones) != 1 || cones[0].nat64Conn() == nil {
		t.Fatalf("no NAT64 socket: %v", cones)
	}
	if i := optionOf(t, cones[0].nat64Conn(), true); i != r.lo {
		t.Errorf("the NAT64 socket is on interface %d, want %d", i, r.lo)
	}
	plain := &plainServer{addr: netip.AddrPortFrom(netip.MustParseAddr(remote), far.Port())}
	viaPlain(s, plain)
	before := got.Load()
	ctx, cancel := context.WithTimeout(s.ctx, time.Second)
	defer cancel()
	s.resolve(ctx, lookupFor(t, 1, "example.com.", 0), false) // the echo is no answer
	if got.Load() == before {
		t.Error("a lookup didn't go through the NAT64")
	}
}

// An interface that can't be pinned to, one that's gone say, gets nothing, and nothing goes out
// another way.
func TestAPinThatCantBeSetSendsNothing(t *testing.T) {
	asked := sentinel(t)
	r := startEgress(t, egressPin, 9999)
	var accepted atomic.Int32
	tcp := farEnd(t, func(*net.TCPConn) { accepted.Add(1) })
	udp, datagrams := udpFarEnd(t, "udp4", "127.0.0.1:0")

	if n, err := fetchBy(r.c, tcp, time.Now().Add(2*time.Second)); err == nil {
		t.Errorf("TCP got %d bytes", n)
	}
	if err := echoOnce(r.c, net.JoinHostPort(remote, fmt.Sprint(udp.Port())), "hello", time.Second); err == nil {
		t.Error("UDP got an echo")
	}
	plain, backup := newPlain(t, 1), newPlain(t, 2)
	viaPlain(r.s, plain, backup)
	q := lookupFor(t, 1, "example.com.", 0)
	for _, overTCP := range []bool{false, true} {
		serverFailure(t, q, r.s.resolve(r.s.ctx, q, overTCP))
		plain.noneAsked(t)
		backup.noneAsked(t)
	}
	// Discovery finds nothing there, and doesn't look elsewhere.
	if p := r.s.nat64.prefix(r.s.ctx, r.s.now); p != wellKnownNAT64 {
		t.Errorf("NAT64 prefix %v", p)
	}
	d := newDoH(t, 1)
	r.useDoH(d, d.URL)
	r.s.lookupTimeout = scaled(time.Second) // past the hedge, so the spare and the retry go too
	applyDNS(r.s)
	serverFailure(t, q, r.s.resolve(r.s.ctx, q, false))
	noneAsked(t, d)
	r.useDoH(d, "https://dns.example:443")
	serverFailure(t, q, r.s.resolve(r.s.ctx, q, false))

	r.s.pings.once.Do(r.s.startPinging)
	if err := r.s.writePing([]byte{8, 0, 0xf7, 0xff, 0, 0, 0, 0}, loopback, r.s.egress.now()); err == nil {
		t.Error("a ping was written")
	}
	if n := accepted.Load(); n != 0 {
		t.Errorf("%d TCP connections got out", n)
	}
	if n := datagrams.Load(); n != 0 {
		t.Errorf("%d datagrams got out", n)
	}
	if n := len(r.dials()); n != 0 {
		t.Errorf("%d connections were made", n)
	}
	if n := asked.Load(); n != 0 {
		t.Errorf("the system's resolver was asked %d times", n)
	}
}

// heldFlows is one of each kind of thing that goes out, held open.
type heldFlows struct {
	device    net.Conn      // a TCP connection, at the device's end
	farEnded  chan struct{} // closed when the far end of it ends
	udp       net.Conn
	cone      *cone
	dialing   chan struct{} // a dial in flight has started
	dialEnded *atomic.Int64 // when it returned, UnixNano
	doh       *dohServer
	dohAsked  *atomic.Bool // the request held at the DoH server ended
	ping      *fakePings
}

const stuckPort = 9

func (r *egressRun) holdFlows() *heldFlows {
	t := r.t
	t.Helper()
	h := &heldFlows{farEnded: make(chan struct{}), dialing: make(chan struct{}, 1), dialEnded: new(atomic.Int64), dohAsked: new(atomic.Bool)}
	h.ping = fakeSockets(r.s, func(int, netip.Addr) error { return errNoReply })
	stuck := netip.AddrPortFrom(netip.MustParseAddr(remote), stuckPort).String()
	r.s.mu.Lock()
	r.s.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
		if address != stuck {
			return r.dial(ctx, network, address)
		}
		h.dialing <- struct{}{}
		<-ctx.Done()
		time.Sleep(scaled(50 * time.Millisecond)) // past the look at ctx, the SYN goes out late
		h.dialEnded.Store(time.Now().UnixNano())
		return nil, ctx.Err()
	}
	r.s.mu.Unlock()

	got := make(chan struct{})
	far := farEnd(t, func(conn *net.TCPConn) {
		defer close(h.farEnded)
		if _, err := io.ReadFull(conn, make([]byte, 5)); err == nil {
			close(got)
			io.Copy(conn, conn)
		}
	})
	h.device = connect(t, r.c, far)
	t.Cleanup(func() { h.device.Close() })
	if _, err := h.device.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-got:
	case <-time.After(fetchTimeout()):
		t.Fatal("the far end got nothing")
	}

	udp, err := r.c.net.Dial("udp", udpEcho(t))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { udp.Close() })
	h.udp = udp
	if err := echoOn(udp, "hello", fetchTimeout()); err != nil {
		t.Fatal(err)
	}
	h.cone = r.cones()[0]

	go fetchBy(r.c, stuck, time.Now().Add(fetchTimeout()))
	select {
	case <-h.dialing:
	case <-time.After(fetchTimeout()):
		t.Fatal("the dial never started")
	}

	h.doh = newDoH(t, 1)
	r.useDoH(h.doh, h.doh.URL)
	r.s.lookupTimeout = time.Minute
	applyDNS(r.s)
	q := lookupFor(t, 1, "example.com.", 0)
	if _, err := lookupUDP(r.c, q, answerWait); err != nil { // a connection now idle in the pool
		t.Fatal(err)
	}
	waitAsked(t, h.doh)
	if resp, err := r.s.dohNow().Get(h.doh.URL); err != nil || resp.ProtoMajor != 2 {
		t.Fatalf("not over HTTP/2: %v", err)
	} else {
		resp.Body.Close()
	}
	h.doh.holding(t)
	go lookupUDP(r.c, q, answerWait) // and one in use on it
	waitAsked(t, h.doh)

	pingAndForget(r.c, "ping")
	if !waitFor(5*time.Second, func() bool { return h.ping.written() == 1 }) {
		t.Fatal("no ping went out")
	}
	r.s.nat64.found.Store(&carrierNAT64)
	return h
}

// ended checks that a change of route ended everything h holds.
func (r *egressRun) ended(h *heldFlows) {
	t := r.t
	t.Helper()
	if at := h.dialEnded.Load(); at == 0 || at > time.Now().UnixNano() {
		t.Error("the change returned with a dial still in flight")
	}
	select {
	case <-h.farEnded:
	case <-time.After(5 * time.Second):
		t.Error("the TCP connection is still open at the far end")
	}
	h.device.SetReadDeadline(time.Now().Add(fetchTimeout()))
	if _, err := h.device.Read(make([]byte, 1)); err == nil || errors.Is(err, io.EOF) || isTimeout(err) {
		t.Errorf("the device's side wasn't reset: %v", err)
	}
	if !h.cone.closed() {
		t.Error("the UDP port is still open")
	}
	doh := strings.TrimPrefix(h.doh.URL, "https://")
	if !waitFor(5*time.Second, func() bool {
		return !slices.ContainsFunc(r.dials(), func(d *dialed) bool { return d.address == doh && !d.closed.Load() })
	}) {
		t.Error("a connection to the DoH server is still open")
	}
	if !h.ping.closed(0) {
		t.Error("the ping socket is still open")
	}
	if n := stillWaiting(r.s); n != 0 {
		t.Errorf("%d pings still wait for a reply", n)
	}
	if p := r.s.nat64.found.Load(); p != nil {
		t.Errorf("the NAT64 prefix %v is kept", p)
	}
	if slices.Contains(r.cones(), h.cone) {
		t.Error("the closed UDP port is still the device's")
	}
	r.s.pings.mu.Lock()
	defer r.s.pings.mu.Unlock()
	if n := len(r.s.pings.of); n != 0 {
		t.Errorf("%d devices still count pings that wait", n)
	}
}

func isTimeout(err error) bool {
	var ne net.Error
	return errors.As(err, &ne) && ne.Timeout()
}

func TestEveryChangeOfRouteEndsWhatGoesOut(t *testing.T) {
	lo, en := interfaceIndex(t, "lo0"), interfaceIndex(t, "en0")
	type way struct {
		mode  egressMode
		index int
	}
	follow, pinLo, pinEn, blocked := way{egressFollow, 0}, way{egressPin, lo}, way{egressPin, en}, way{egressBlocked, 0}
	for name, change := range map[string][2]way{
		"follow to pin":          {follow, pinLo},
		"off to pin":             {{egressOff, 0}, pinLo},
		"pin to follow":          {pinLo, follow},
		"pin to off":             {pinLo, {egressOff, 0}},
		"to another interface":   {pinLo, pinEn},
		"pin to blocked":         {pinLo, blocked},
		"follow to blocked":      {follow, blocked},
		"back from blocked, set": {pinLo, blocked},
	} {
		t.Run(name, func(t *testing.T) {
			r := startEgress(t, change[0].mode, change[0].index)
			h := r.holdFlows()
			doh, spare := r.s.dohNow(), r.s.dohSpare
			before := r.s.Stats()
			r.decide(change[1].mode, change[1].index)
			r.ended(h)
			if r.s.dohNow() == doh || r.s.dohSpare == spare {
				t.Error("a DoH client of the old route is kept")
			}
			if after := r.s.Stats(); after.Up < before.Up || after.Down < before.Down || before.Up == 0 {
				t.Errorf("the counters went from %+v to %+v", before, after)
			}
			// The device and its session stay, and what goes out next goes by the new route.
			if change[1].mode == egressBlocked {
				if n, err := fetchBy(r.c, tcpServer(t, 100), time.Now().Add(time.Second)); err == nil {
					t.Errorf("got %d bytes while blocked", n)
				}
				q := lookupFor(t, 3, "example.com.", 0)
				a, err := lookupUDP(r.c, q, answerWait)
				if err != nil {
					t.Fatal(err)
				}
				serverFailure(t, q, a)
				r.decide(egressPin, lo)
			} else if change[1] == pinEn {
				r.decide(egressPin, lo) // the far ends are on loopback
			}
			tcp := tcpServer(t, 100)
			if n, err := fetch(t, r.c, tcp); err != nil || n != 100 {
				t.Fatalf("after the change: %d bytes, %v", n, err)
			}
			if err := echoOnce(r.c, udpEcho(t), "again", fetchTimeout()); err != nil {
				t.Fatalf("after the change: %v", err)
			}
			// The socket is opened again within a second, and a ping meanwhile is lost.
			if !waitFor(5*time.Second, func() bool {
				pingAndForget(r.c, "again")
				return h.ping.written() > 1
			}) {
				t.Error("no ping goes out after the change")
			}
		})
	}
}

// New sockets take the new route's interface.
func TestAfterAChangeSocketsAreOnTheNewInterface(t *testing.T) {
	r := startEgress(t, egressPin, interfaceIndex(t, "lo0"))
	send := func() *cone {
		conn, err := r.c.net.Dial("udp", net.JoinHostPort(remote, "9"))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		conn.Write([]byte("hello"))
		var c *cone
		if !waitFor(fetchTimeout(), func() bool {
			for _, open := range r.cones() {
				if !open.closed() {
					c = open
				}
			}
			return c != nil
		}) {
			t.Fatal("no UDP port")
		}
		return c
	}
	if i := optionOf(t, send().conn, false); i != r.lo {
		t.Errorf("on interface %d, want %d", i, r.lo)
	}
	r.decide(egressPin, r.en)
	if i := optionOf(t, send().conn, false); i != r.en {
		t.Errorf("on interface %d, want %d", i, r.en)
	}
	r.decide(egressFollow, 0)
	if i := optionOf(t, send().conn, false); i != 0 {
		t.Errorf("following, on interface %d", i)
	}
}

// Swift renews the decision every couple of seconds: that only moves its deadline.
func TestARenewalLeavesWhatGoesOutAlone(t *testing.T) {
	for name, change := range map[string]struct {
		mode egressMode
		then egressMode
		pin  bool
	}{
		"pin":           {egressPin, egressPin, true},
		"follow":        {egressFollow, egressFollow, false},
		"off to follow": {egressOff, egressFollow, false},
		"follow to off": {egressFollow, egressOff, false},
	} {
		t.Run(name, func(t *testing.T) {
			index := 0
			if change.pin {
				index = interfaceIndex(t, "lo0")
			}
			r := startEgress(t, change.mode, index)
			h := r.holdFlows()
			doh, spare := r.s.dohNow(), r.s.dohSpare
			for range 4 {
				r.k.advance(routeLasts - time.Second)
				r.decide(change.then, index)
			}
			// The same generation again is a renewal too.
			d := r.decision(change.then, index)
			for range 2 {
				if err := r.s.SetEgress(d); err != nil {
					t.Fatal(err)
				}
			}
			h.device.SetDeadline(time.Now().Add(fetchTimeout()))
			if err := echoOn(h.device, "still", fetchTimeout()); err != nil {
				t.Errorf("TCP: %v", err)
			}
			if err := echoOn(h.udp, "still", fetchTimeout()); err != nil {
				t.Errorf("UDP: %v", err)
			}
			if h.cone.closed() {
				t.Error("the UDP port was closed")
			}
			if h.dialEnded.Load() != 0 {
				t.Error("the dial was ended")
			}
			if r.s.dohNow() != doh || r.s.dohSpare != spare {
				t.Error("the DoH clients were replaced")
			}
			if h.ping.closed(0) || r.s.nat64.found.Load() == nil {
				t.Error("the ping socket or the NAT64 prefix is gone")
			}
		})
	}
}

// Past its deadline a decision sends nothing, and what was open ends without a word from Swift.
func TestADecisionThatRunsOutSendsNothingUntilTheNextOne(t *testing.T) {
	for name, mode := range map[string]egressMode{"pin": egressPin, "follow": egressFollow} {
		t.Run(name, func(t *testing.T) {
			index := 0
			if mode == egressPin {
				index = interfaceIndex(t, "lo0")
			}
			var timers deadlines // none fires: the refresher's look has to do
			r := startEgressAfter(t, mode, index, timers.set)
			h := r.holdFlows()
			udp, datagrams := udpFarEnd(t, "udp4", "127.0.0.1:0")
			plain := newPlain(t, 1)
			r.k.advance(routeLasts)

			h.cone.out <- outgoing{netip.AddrPortFrom(netip.MustParseAddr(remote), udp.Port()), []byte("late")}
			if err := r.s.writePing([]byte{8, 0, 0xf7, 0xff, 0, 0, 0, 0}, loopback, r.s.egress.now()); err == nil {
				t.Error("a ping was written")
			}
			select {
			case <-h.farEnded:
			case <-time.After(localEvery + 5*time.Second):
				t.Fatal("the connection is still open")
			}
			if !waitFor(5*time.Second, h.cone.closed) {
				t.Error("the UDP port is still open")
			}
			viaPlain(r.s, plain)
			q := lookupFor(t, 1, "example.com.", 0)
			for _, overTCP := range []bool{false, true} {
				serverFailure(t, q, r.s.resolve(r.s.ctx, q, overTCP))
				plain.noneAsked(t)
			}
			if n, err := fetchBy(r.c, tcpServer(t, 100), time.Now().Add(time.Second)); err == nil {
				t.Errorf("got %d bytes past the deadline", n)
			}
			if datagrams.Load() != 0 {
				t.Error("a queued datagram went out")
			}
			r.decide(mode, index)
			if n, err := fetch(t, r.c, tcpServer(t, 100)); err != nil || n != 100 {
				t.Fatalf("after a new decision: %d bytes, %v", n, err)
			}
		})
	}
}

// deadlines are the timers a server set for its decisions' ends. They fire when a test says so.
type deadlines struct {
	mu     sync.Mutex
	timers []*deadline
}

type deadline struct {
	after   time.Duration
	fire    func()
	stopped bool
}

func (d *deadlines) set(after time.Duration, f func()) func() bool {
	if after > routeLasts || after <= time.Second { // another timer: only the clock of the test moves these
		return afterFunc(after, f)
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	one := &deadline{after: after, fire: f}
	d.timers = append(d.timers, one)
	return func() bool {
		d.mu.Lock()
		defer d.mu.Unlock()
		one.stopped = true
		return true
	}
}

// waiting is the timers not stopped, by when they fire.
func (d *deadlines) waiting() (after []time.Duration, last func()) {
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, one := range d.timers {
		if !one.stopped {
			after, last = append(after, one.after), one.fire
		}
	}
	return after, last
}

// Each decision has one timer, for its own deadline, which ends the route then and not before.
func TestATimerEndsTheRouteAtItsDeadline(t *testing.T) {
	var timers deadlines
	r := startEgressAfter(t, egressPin, interfaceIndex(t, "lo0"), timers.set)
	want := func(when string, after ...time.Duration) (fire func()) {
		t.Helper()
		got, fire := timers.waiting()
		if !slices.Equal(got, after) {
			t.Fatalf("%s the timers are %v, want %v", when, got, after)
		}
		return fire
	}
	want("from the start", routeLasts)
	r.k.advance(2 * time.Second)
	r.decide(egressPin, r.lo)
	want("after a renewal", routeLasts)
	if n := len(timers.timers); n != 2 {
		t.Errorf("%d timers after a renewal, want one more", n)
	}
	r.decide(egressFollow, 0)
	want("after a change", routeLasts)
	r.decide(egressBlocked, 0)
	want("while blocked")
	r.decide(egressOff, 0)
	want("with the switch off")
	r.decide(egressPin, r.lo)
	fire := want("pinned again", routeLasts)

	h := r.holdFlows()
	r.k.advance(2 * time.Second)
	fire() // the clock it goes by ran ahead
	fire = want("after one that came early", routeLasts-2*time.Second)
	if h.cone.closed() || r.s.egress.now().blocked {
		t.Fatal("the route ended before its deadline")
	}
	changed := r.s.egress.change()
	r.k.advance(routeLasts)
	fire()
	r.ended(h)
	over := r.s.egress.now()
	if !over.blocked {
		t.Error("the route that ran out is still in force")
	}
	select {
	case <-changed:
	default:
		t.Error("what waits for a change isn't told")
	}
	r.s.expireEgress() // the refresher's
	if r.s.egress.now() != over {
		t.Error("it ended twice")
	}

	r.decide(egressPin, r.lo)
	if got, _ := timers.waiting(); len(got) == 0 {
		t.Error("no timer after a new decision")
	}
	r.s.Close()
	for _, one := range timers.timers[len(timers.timers)-1:] {
		if !one.stopped {
			t.Error("the timer outlives the server")
		}
	}
}

// Past the deadline an open connection takes nothing more from its device, also before anything
// has noticed.
func TestPastTheDeadlineAnOpenConnectionSendsNothing(t *testing.T) {
	var timers deadlines
	r := startEgressAfter(t, egressPin, interfaceIndex(t, "lo0"), timers.set)
	got := make(chan string, 1)
	conn := connect(t, r.c, farEnd(t, func(far *net.TCPConn) {
		b, _ := io.ReadAll(far)
		got <- string(b)
	}))
	defer conn.Close()
	if _, err := conn.Write([]byte("in time")); err != nil {
		t.Fatal(err)
	}
	time.Sleep(scaled(100 * time.Millisecond)) // it's passed on
	r.k.advance(routeLasts)
	conn.Write([]byte(", late"))
	select {
	case b := <-got:
		if b != "in time" {
			t.Errorf("the far end got %q", b)
		}
	case <-time.After(fetchTimeout()):
		t.Error("the connection is still open")
	}
}

// What's closed by itself isn't kept for the route's end, and what's made too late is closed at once.
func TestARouteHoldsOnlyWhatsOpen(t *testing.T) {
	r := startEgress(t, egressPin, interfaceIndex(t, "lo0"))
	route := r.s.egress.now()
	open := func() int {
		r.s.egress.mu.Lock()
		defer r.s.egress.mu.Unlock()
		return len(route.open)
	}
	before := open()
	a, b := net.Pipe()
	defer b.Close()
	conn, err := r.s.onRoute(a, route)
	if err != nil || open() != before+1 {
		t.Fatalf("%d are kept, %v", open()-before, err)
	}
	conn.Close()
	if n := open(); n != before {
		t.Errorf("%d are kept after the close", n-before)
	}
	fakeSockets(r.s, func(int, netip.Addr) error { return errNoReply })
	for range 2 { // the second takes the first one's place
		conn, _ := r.s.listenPing(0)
		if !r.s.usePingSocket(conn, route) {
			t.Fatal("the server is closing")
		}
	}
	if n := open(); n != before+1 {
		t.Errorf("%d ping sockets are kept", n-before)
	}

	r.decide(egressFollow, 0)
	var closed atomic.Bool
	if _, ok := r.s.egress.keep(route, &closer{func() { closed.Store(true) }}); ok || !closed.Load() {
		t.Errorf("made for a route that's over: kept %v, closed %v", ok, closed.Load())
	}
	c, d := net.Pipe()
	defer d.Close()
	if _, err := r.s.onRoute(c, route); !errors.Is(err, errNoEgress) {
		t.Errorf("a connection for a route that's over: %v", err)
	}
}

// Each of the DoH server's addresses is tried, all but the last for a short time only.
func TestTheDoHServersAddressesAreTriedInTurn(t *testing.T) {
	r := startEgress(t, egressPin, interfaceIndex(t, "lo0"))
	var addrs []netip.Addr
	var tried []string
	var short []bool
	var answers string // the address that answers
	r.s.mu.Lock()
	r.s.resolveScoped = func(context.Context, int, string, string) ([]netip.Addr, error) { return addrs, nil }
	r.s.dial = func(ctx context.Context, _, address string) (net.Conn, error) {
		tried = append(tried, address)
		at, limited := ctx.Deadline()
		short = append(short, limited && time.Until(at) <= dohAttempt)
		if address != answers {
			return nil, syscall.ECONNREFUSED
		}
		a, b := net.Pipe()
		t.Cleanup(func() { b.Close() })
		return a, nil
	}
	r.s.mu.Unlock()
	route := r.s.egress.now()

	if conn, err := r.s.dialDoH(r.s.ctx, route, "tcp", "dns.example:443"); err == nil || conn != nil {
		t.Errorf("a name with no address: %v, %v", conn, err)
	}
	addrs = []netip.Addr{netip.MustParseAddr("192.0.2.1"), netip.MustParseAddr("192.0.2.2"), netip.MustParseAddr("192.0.2.3")}
	answers = "192.0.2.2:443"
	conn, err := r.s.dialDoH(r.s.ctx, route, "tcp", "dns.example:443")
	if err != nil {
		t.Fatal(err)
	}
	conn.Close()
	if want := []string{"192.0.2.1:443", "192.0.2.2:443"}; !slices.Equal(tried, want) {
		t.Errorf("tried %v, want %v", tried, want)
	}
	tried, short, answers = nil, nil, ""
	if _, err := r.s.dialDoH(r.s.ctx, route, "tcp", "dns.example:443"); !errors.Is(err, syscall.ECONNREFUSED) {
		t.Errorf("none answered: %v", err)
	}
	if !slices.Equal(short, []bool{true, true, false}) {
		t.Errorf("tried %v, for a short time: %v", tried, short)
	}
}

// The one that ran out, sent again with a new deadline, is taken: it's the same decision.
func TestARunOutDecisionCanBeRenewedByItsNumber(t *testing.T) {
	r := startEgress(t, egressFollow, 0)
	d := r.decision(egressPin, r.lo)
	if err := r.s.SetEgress(d); err != nil {
		t.Fatal(err)
	}
	r.k.advance(routeLasts)
	r.s.expireEgress() // as the timer does
	d.until = r.k.now() + routeLasts
	if err := r.s.SetEgress(d); err != nil {
		t.Fatal(err)
	}
	if n, err := fetch(t, r.c, tcpServer(t, 100)); err != nil || n != 100 {
		t.Fatalf("got %d bytes, %v", n, err)
	}
}

// A decision that comes after the last one ran out, before anything noticed, is a change: what was
// open may have been cut off meanwhile.
func TestALateRenewalEndsWhatWasOpen(t *testing.T) {
	r := startEgress(t, egressPin, interfaceIndex(t, "lo0"))
	h := r.holdFlows()
	r.k.advance(routeLasts)
	r.decide(egressPin, r.lo)
	r.ended(h)
}

func TestOnlyANewerDecisionForThisRunIsTaken(t *testing.T) {
	r := startEgress(t, egressPin, interfaceIndex(t, "lo0"))
	first := r.decision(egressPin, r.lo)
	old := r.decision(egressFollow, 0)
	r.decide(egressPin, r.lo)
	conn, err := r.c.net.Dial("udp", udpEcho(t))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if err := echoOn(conn, "hello", fetchTimeout()); err != nil {
		t.Fatal(err)
	}
	cone := r.cones()[0]
	sameNumber := r.decision(egressFollow, 0)
	sameNumber.generation = r.gen - 1
	otherRun := r.decision(egressFollow, 0)
	otherRun.run = 2
	sameElsewhere := r.decision(egressPin, r.en)
	sameElsewhere.generation = r.gen - 3 // the one in force
	late := r.decision(egressFollow, 0)
	late.until = r.k.now()
	for name, d := range map[string]egressDecision{
		"an older one":                      old,
		"an older one for the same route":   first,
		"the same number for another route": sameNumber,
		"the same number, other interface":  sameElsewhere,
		"another run's":                     otherRun,
		"one that ran out already":          late,
		"a pin with no interface":           r.decision(egressPin, 0),
		"a mode this server doesn't know":   r.decision("cellular", 1),
		"no run":                            {generation: 100, mode: egressFollow, until: r.k.now() + routeLasts},
	} {
		if err := r.s.SetEgress(d); err == nil {
			t.Errorf("%s was taken", name)
		}
	}
	if cone.closed() {
		t.Error("a refused decision ended what goes out")
	}
}

// A dial that succeeds after its route changed, one past its look at the context, is reset.
func TestADialThatOutlastsItsRouteIsReset(t *testing.T) {
	r := startEgress(t, egressFollow, 0)
	dialing, release := make(chan struct{}), make(chan struct{})
	read := make(chan error, 1)
	far := farEnd(t, func(conn *net.TCPConn) {
		_, err := io.ReadFull(conn, make([]byte, 1))
		read <- err
	})
	r.s.mu.Lock()
	r.s.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
		close(dialing)
		<-release
		return toLoopback(context.Background(), network, address)
	}
	r.s.mu.Unlock()
	go fetchBy(r.c, far, time.Now().Add(fetchTimeout()))
	<-dialing
	changed := make(chan error, 1)
	d := r.decision(egressPin, r.lo)
	go func() { changed <- r.s.SetEgress(d) }()
	time.Sleep(scaled(100 * time.Millisecond))
	close(release)
	if err := <-changed; err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-read:
		if !errors.Is(err, syscall.ECONNRESET) {
			t.Errorf("the far end read %v, want a reset", err)
		}
	case <-time.After(fetchTimeout()):
		t.Error("the connection is still open")
	}
}

// A connection is the route's from its dial on: a change that comes before the caller has done anything
// with it closes it before SetEgress returns.
func TestAChangeEndsAConnectionItsCallerHasNotTakenYet(t *testing.T) {
	r := startEgress(t, egressFollow, 0)
	far := farEnd(t, func(conn *net.TCPConn) { io.Copy(io.Discard, conn) })
	conn, err := r.s.dialTCP(r.s.ctx, netip.MustParseAddrPort(far), func(bool) {})
	if err != nil {
		t.Fatal(err)
	}
	r.decide(egressBlocked, 0)
	if conns := r.dials(); len(conns) != 1 || !conns[0].closed.Load() {
		t.Error("the connection is still open")
	}
	if _, err := conn.Write([]byte("x")); err == nil {
		t.Error("it still sends")
	}
}

// closing is a connection whose Close waits, and says when it began.
type closing struct {
	net.Conn
	began, release chan struct{}
	once           sync.Once
}

func (c *closing) Close() error {
	c.once.Do(func() { close(c.began) })
	<-c.release
	return c.Conn.Close()
}

// A connection being closed is still the route's until it's closed, so a change that comes meanwhile
// closes it too before SetEgress returns.
func TestAChangeFindsAConnectionThatIsStillClosing(t *testing.T) {
	r := startEgress(t, egressFollow, 0)
	a, b := net.Pipe()
	defer b.Close()
	c := &closing{Conn: a, began: make(chan struct{}), release: make(chan struct{})}
	route := r.s.egress.now()
	conn, err := r.s.onRoute(c, route)
	if err != nil {
		t.Fatal(err)
	}
	go conn.Close()
	<-c.began
	r.s.egress.mu.Lock()
	kept := len(route.open)
	r.s.egress.mu.Unlock()
	close(c.release)
	if kept != 1 {
		t.Errorf("%d connections are the route's, want the one that isn't closed yet", kept)
	}
}

// A lookup of the DoH server's name on the old interface is over before SetEgress returns, also one
// for a dial nobody waits for any more.
func TestAChangeWaitsForALookupOnTheOldInterface(t *testing.T) {
	r := startEgress(t, egressPin, interfaceIndex(t, "lo0"))
	asking, release := make(chan struct{}), make(chan struct{})
	r.s.mu.Lock()
	r.s.resolveScoped = func(ctx context.Context, _ int, _, _ string) ([]netip.Addr, error) {
		close(asking)
		<-ctx.Done()
		<-release
		return nil, ctx.Err()
	}
	r.s.mu.Unlock()
	route := r.s.egress.now()
	go r.s.dialDoH(r.s.ctx, route, "tcp", "dns.example:443")
	<-asking
	changed := make(chan error, 1)
	d := r.decision(egressFollow, 0)
	go func() { changed <- r.s.SetEgress(d) }()
	select {
	case <-changed:
		close(release)
		t.Fatal("the change returned with the lookup still out")
	case <-time.After(dialWaitMax / 5):
	}
	close(release)
	select {
	case <-changed:
	case <-time.After(fetchTimeout()):
		t.Error("the change never returned")
	}
}

// A ping that waited for the socket while the route changed isn't sent on the new route's socket.
func TestAPingForAnEndedRouteIsNotSentOnTheNext(t *testing.T) {
	r := startEgress(t, egressFollow, 0)
	r.s.pings.once.Do(r.s.startPinging)
	route, socket := r.s.egress.now(), r.s.pings.conn.Load()
	r.decide(egressPin, r.lo)
	replaced(t, r.s, socket)
	echo := []byte{8, 0, 0xf7, 0xff, 0, 0, 0, 0}
	if err := r.s.writePing(echo, loopback, route); !errors.Is(err, errNoEgress) {
		t.Errorf("a ping for the route before: %v", err)
	}
	if err := r.s.writePing(echo, loopback, r.s.egress.now()); err != nil {
		t.Errorf("a ping for this route: %v", err)
	}
}

// creatingRequest is gVisor's request that says when the device's side is about to be made, which
// waits for the device's ACK.
type creatingRequest struct {
	*tcp.ForwarderRequest
	creating chan struct{}
}

func (r creatingRequest) CreateEndpoint(wq *waiter.Queue) (tcpip.Endpoint, tcpip.Error) {
	close(r.creating)
	return r.ForwarderRequest.CreateEndpoint(wq)
}

// A route that changes once the dial is done, but before its connection is kept with the others to
// close, ends it without waiting for the device's ACK.
func TestAChangeRightAfterADialEndsItBeforeTheDeviceAnswers(t *testing.T) {
	r := startEgress(t, egressFollow, 0)
	creating, done := make(chan struct{}), make(chan struct{})
	r.s.forwarder = tcp.NewForwarder(r.s.stack, 0, 2*maxInFlight, func(req *tcp.ForwarderRequest) {
		defer close(done)
		r.s.forwardTCP(creatingRequest{req, creating})
	})
	far := farEnd(t, func(conn *net.TCPConn) { io.Copy(io.Discard, conn) })
	dialed := make(chan struct{})
	r.s.mu.Lock()
	r.s.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
		conn, err := r.dial(ctx, network, address)
		r.s.mu.Lock() // holds forwardTCP right after its dial, where it takes mu
		close(dialed)
		return conn, err
	}
	r.s.mu.Unlock()
	go fetchBy(r.c, far, time.Now().Add(fetchTimeout()))
	<-dialed
	time.Sleep(scaled(50 * time.Millisecond))
	changed := make(chan error, 1)
	d := r.decision(egressBlocked, 0)
	go func() { changed <- r.s.SetEgress(d) }()
	// It waits for mu behind forwardTCP, and gets it before forwardTCP takes it again.
	time.Sleep(scaled(50 * time.Millisecond))
	r.s.mu.Unlock()
	if err := <-changed; err != nil {
		t.Fatal(err)
	}
	select {
	case <-done:
	case <-time.After(fetchTimeout()):
		t.Fatal("the connection is still open")
	}
	select {
	case <-creating:
		t.Error("the device was answered for a connection on the old route")
	default:
	}
	if conns := r.dials(); len(conns) != 1 || !conns[0].closed.Load() {
		t.Errorf("%d connections made, want one, closed", len(conns))
	}
}

// While a change waits for such a dial, the app's other calls go through: it makes them on the main
// thread.
func TestAChangeOfRouteHoldsUpNoOtherCall(t *testing.T) {
	r := startEgress(t, egressFollow, 0)
	dialing, release := make(chan struct{}), make(chan struct{})
	r.s.mu.Lock()
	r.s.dial = func(context.Context, string, string) (net.Conn, error) {
		close(dialing)
		<-release
		return nil, errors.New("too late")
	}
	r.s.mu.Unlock()
	mu.Lock()
	server = r.s
	mu.Unlock()
	t.Cleanup(func() { mu.Lock(); server = nil; mu.Unlock() })
	go r.s.dialTCP(r.s.ctx, netip.MustParseAddrPort("198.51.100.7:80"), func(bool) {})
	<-dialing
	d := r.decision(egressBlocked, 0)
	js := fmt.Sprintf(`{"v":1,"run":%d,"generation":%d,"mode":"blocked","untilMs":%d}`, d.run, d.generation, (continuous() + time.Hour).Milliseconds())
	changed := make(chan error, 1)
	go func() { changed <- setEgress(js) }()
	for r.s.egress.holds(r.s.egress.now()) { // until the change is under way
		time.Sleep(time.Millisecond)
	}
	select {
	case err := <-changed:
		t.Fatalf("something could still go out until the change was over: %v", err)
	default:
	}
	other := make(chan struct{})
	go func() { mu.Lock(); mu.Unlock(); close(other) }() //nolint:staticcheck // what every call does first
	select {
	case <-other:
	case <-time.After(dialWaitMax / 2):
		t.Error("the change held up the other call")
	}
	close(release)
	if err := <-changed; err != nil {
		t.Error(err)
	}
}

// DoH's pool dials go on past their lookup's end, but not past their route.
func TestAChangeOfRouteEndsADoHDialLeftToThePool(t *testing.T) {
	r := startEgress(t, egressFollow, 0)
	r.s.lookupTimeout = scaled(300 * time.Millisecond)
	dialing := make(chan struct{}, 4)
	var ended atomic.Int64
	r.s.mu.Lock()
	r.s.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
		dialing <- struct{}{}
		<-ctx.Done()
		time.Sleep(scaled(50 * time.Millisecond))
		ended.Add(1)
		return nil, ctx.Err()
	}
	r.s.mu.Unlock()
	r.s.SetDNS(&dnsUpstream{doh: "https://127.0.0.1:9/abc123"})
	lookupUDP(r.c, lookupFor(t, 1, "example.com.", 0), answerWait) // ends with the lookup's timeout
	<-dialing
	if ended.Load() != 0 {
		t.Skip("the pool's dial ended with the lookup")
	}
	r.decide(egressPin, r.lo)
	if ended.Load() == 0 {
		t.Error("the change returned with the pool's dial still in flight")
	}
}

// sentinel makes the system's resolver fail every lookup Go asks it, and counts them.
func sentinel(t *testing.T) *atomic.Int32 {
	var asked atomic.Int32
	was := net.DefaultResolver
	net.DefaultResolver = &net.Resolver{PreferGo: true, Dial: func(context.Context, string, string) (net.Conn, error) {
		asked.Add(1)
		return nil, errors.New("the system's resolver was asked")
	}}
	t.Cleanup(func() { net.DefaultResolver = was })
	return &asked
}

// While pinned the names the server looks up itself are asked on that interface only.
func TestWhilePinnedTheSystemsResolverIsNotAsked(t *testing.T) {
	asked := sentinel(t)
	r := startEgress(t, egressPin, interfaceIndex(t, "lo0"))
	var mu sync.Mutex
	var scoped []string
	r.s.mu.Lock()
	r.s.resolveScoped = func(_ context.Context, index int, network, host string) ([]netip.Addr, error) {
		mu.Lock()
		scoped = append(scoped, fmt.Sprintf("%s %s on %d", network, host, index))
		mu.Unlock()
		if host == "ipv4only.arpa" {
			return []netip.Addr{netip.MustParseAddr("192.0.0.170"), netip.MustParseAddr("2001:db8:64::c000:aa")}, nil
		}
		return []netip.Addr{netip.MustParseAddr(remote)}, nil
	}
	r.s.mu.Unlock()

	d := newDoH(t, 1)
	port := d.URL[strings.LastIndex(d.URL, ":"):]
	r.useDoH(d, "https://example.com"+port) // the test certificate's name
	q := lookupFor(t, 1, "example.com.", 0)
	if _, n := read(t, r.s.resolve(r.s.ctx, q, false)); n != 1 {
		t.Fatalf("DoH by name: %d records", n)
	}
	r.dialedOn(remote+port, r.lo)

	// TLS still goes by the name, not by the address it was found at.
	r.useDoH(d, "https://other.test"+port)
	serverFailure(t, q, r.s.resolve(r.s.ctx, q, false))

	if p := r.s.nat64.prefix(r.s.ctx, r.s.now); p != carrierNAT64 {
		t.Errorf("NAT64 prefix %v, want the one found on the interface", p)
	}
	on := fmt.Sprint(" on ", r.lo)
	for _, want := range []string{"ip example.com" + on, "ip other.test" + on, "ip6 ipv4only.arpa" + on} {
		if !slices.Contains(scoped, want) {
			t.Errorf("%q wasn't asked: %v", want, scoped)
		}
	}
	if n := asked.Load(); n != 0 {
		t.Errorf("the system's resolver was asked %d times", n)
	}
}

// Following, names are found the way they always were.
func TestFollowingTheRouteNamesAreTheSystemsToFind(t *testing.T) {
	asked := sentinel(t)
	r := startEgress(t, egressFollow, 0)
	r.s.resolveScoped = func(context.Context, int, string, string) ([]netip.Addr, error) {
		t.Error("asked on an interface")
		return nil, errors.New("no")
	}
	r.s.SetDNS(&dnsUpstream{doh: "https://dns.example.invalid/abc123"})
	q := lookupFor(t, 1, "example.com.", 0)
	serverFailure(t, q, r.s.resolve(r.s.ctx, q, false))
	if asked.Load() == 0 {
		t.Error("the system's resolver wasn't asked")
	}
}

// While blocked, nothing is looked up at all.
func TestWhileBlockedNothingIsLookedUp(t *testing.T) {
	asked := sentinel(t)
	r := startEgress(t, egressBlocked, 0)
	var looked atomic.Int32
	r.s.resolveScoped = func(context.Context, int, string, string) ([]netip.Addr, error) {
		looked.Add(1)
		return nil, errors.New("no")
	}
	r.s.nat64.lookup = func(context.Context) (netip.Prefix, error) {
		looked.Add(1)
		return carrierNAT64, nil
	}
	if p := r.s.NAT64(); p != "" {
		t.Errorf("NAT64 %q", p)
	}
	r.s.nat64.prefix(r.s.ctx, r.s.now)
	r.s.SetDNS(&dnsUpstream{doh: "https://dns.example.invalid/abc123"})
	q := lookupFor(t, 1, "example.com.", 0)
	serverFailure(t, q, r.s.resolve(r.s.ctx, q, false))
	if n := looked.Load() + asked.Load(); n != 0 {
		t.Errorf("%d lookups", n)
	}
}

// The lookup on an interface asks what's reached that way and nothing else, and ends with its ctx.
func TestAScopedLookup(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	// -1 is this device alone, which needs no network.
	got, err := scopedLookup(ctx, -1, "ip", "localhost")
	if err != nil || !slices.Contains(got, loopback) || !slices.Contains(got, netip.IPv6Loopback()) {
		t.Errorf("localhost on this device: %v, %v", got, err)
	}
	// IPv6 alone, for the NAT64 prefix: an IPv4 answer would cut a slower IPv6 one off.
	if got, err := scopedLookup(ctx, -1, "ip6", "localhost"); err != nil || !slices.Equal(got, []netip.Addr{netip.IPv6Loopback()}) {
		t.Errorf("localhost's IPv6 address on this device: %v, %v", got, err)
	}
	// lo0 has no DNS server, and no other one is asked for it.
	if got, err := scopedLookup(ctx, interfaceIndex(t, "lo0"), "ip", "example.com"); err == nil {
		t.Errorf("lo0 found %v", got)
	}
	over, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := scopedLookup(over, interfaceIndex(t, "en0"), "ip", "example.com"); !errors.Is(err, context.Canceled) {
		t.Errorf("a lookup called off: %v", err)
	}
}

// With no decision nothing changes: no socket is bound, the ping socket is the one it was, and the
// hotspot has no route at all.
func TestWithNoDecisionSocketsAreAsBefore(t *testing.T) {
	s, c, _ := startOnWiFi(t, "192.168.8.0/24")
	sent := make(chan int, 8)
	s.mu.Lock()
	send := s.sendTo
	s.sendTo = func(conn *net.UDPConn, payload []byte, to netip.AddrPort) error {
		sent <- optionOf(t, conn, false)
		return send(conn, payload, to)
	}
	s.mu.Unlock()
	if err := echoOnce(c, udpEcho(t), "hello", fetchTimeout()); err != nil {
		t.Fatal(err)
	}
	if i := <-sent; i != 0 || len(sent) != 0 {
		t.Errorf("sent from a socket on interface %d, and %d more", i, len(sent))
	}
	conn, err := s.listenPing(0)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if _, ok := conn.(*icmp.PacketConn); !ok {
		t.Errorf("the ping socket is a %T", conn)
	}
	// A ping socket that can't be opened is tried once, and ping stays off.
	var opens atomic.Int32
	s.listenPing = func(int) (net.PacketConn, error) {
		opens.Add(1)
		return nil, errors.New("no socket")
	}
	s.pings.once.Do(s.startPinging)
	if waitFor(2*time.Second, func() bool { return opens.Load() > 1 }) {
		t.Errorf("the ping socket was tried %d times", opens.Load())
	}
	// And nothing runs out.
	if err := s.SetEgress(egressDecision{run: 1, generation: 1, mode: egressPin, index: 1, until: continuous() + time.Minute}); err == nil {
		t.Error("a decision was taken for a server started without a run")
	}
	hotspot, _ := setup(t)
	if hotspot.egress != nil {
		t.Error("the hotspot has a route")
	}
	if err := hotspot.SetEgress(egressDecision{run: 1, generation: 1, mode: egressBlocked, until: continuous() + time.Minute}); err == nil {
		t.Error("the hotspot took a decision")
	}
}

// The DNS server the user chose stays barred on the Wi-Fi network, pinned or not.
func TestAPinDoesNotOpenTheWiFiNetwork(t *testing.T) {
	r := startEgress(t, egressPin, interfaceIndex(t, "lo0"))
	for _, a := range []string{"192.168.8.1", "64:ff9b::192.168.8.1"} {
		if r.s.leaves(netip.MustParseAddr(a)) {
			t.Errorf("%s went out", a)
		}
	}
	// The WireGuard listener stays on the Wi-Fi interface, whatever the route.
	r.decide(egressPin, r.en)
	if got := boundInterface(t, r.s); got != r.lo {
		t.Errorf("the listener is on interface %d, want the Wi-Fi's %d", got, r.lo)
	}
}

// The decision comes in the Wi-Fi message at the start, and later ones by themselves.
func TestTheDecisionsMessages(t *testing.T) {
	until := (continuous() + time.Minute).Milliseconds()
	decision := func(run, generation int, mode string, index int, until int64) string {
		return fmt.Sprintf(`{"v":1,"run":%d,"generation":%d,"mode":%q,"interface":%d,"untilMs":%d}`, run, generation, mode, index, until)
	}
	network := func(egress string) string {
		return fmt.Sprintf(`{"v":1,"interface":1,"prefix":"192.168.8.0/24","untilMs":%d%s}`, until, egress)
	}
	w, err := parseWiFi(network(`,"egress":` + decision(7, 3, "pin", 4, until)))
	if err != nil {
		t.Fatal(err)
	}
	want := egressDecision{run: 7, generation: 3, mode: egressPin, index: 4, until: time.Duration(until) * time.Millisecond}
	if w.egress != want {
		t.Errorf("got %+v, want %+v", w.egress, want)
	}
	if w, err := parseWiFi(network("")); err != nil || w.egress != (egressDecision{}) {
		t.Errorf("with no decision: %v", err)
	}
	for name, js := range map[string]string{
		"not JSON":        "{",
		"another version": `{"v":2,"run":7,"generation":4,"mode":"blocked","untilMs":1}`,
		"an unknown mode": decision(7, 4, "cellular", 1, until),
		"no run":          decision(0, 4, "blocked", 0, until),
		"no generation":   decision(7, 0, "blocked", 0, until),
		"a pin nowhere":   decision(7, 4, "pin", 0, until),
		"run out":         decision(7, 4, "blocked", 0, 1),
	} {
		if _, err := parseWiFi(network(`,"egress":` + js)); err == nil {
			t.Errorf("%s: parsed at the start", name)
		}
		if err := setEgress(js); err == nil {
			t.Errorf("%s: taken", name)
		}
	}
	if err := setEgress(decision(7, 4, "blocked", 0, until)); err == nil {
		t.Error("taken with no server")
	}
	priv, _ := keyPair(t)
	// Over loopback, where the tests' servers listen.
	wifi, err := parseWiFi(fmt.Sprintf(`{"v":1,"interface":%d,"prefix":"127.0.0.0/8","untilMs":%d,"egress":%s}`,
		interfaceIndex(t, "lo0"), until, decision(7, 3, "blocked", 0, until)))
	if err != nil {
		t.Fatal(err)
	}
	s, err := StartWiFi([]netip.Addr{loopback}, 0, priv, wifi)
	if err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	server = s
	mu.Unlock()
	t.Cleanup(func() { mu.Lock(); server = nil; mu.Unlock(); s.Close() })
	// In force before any device or lookup.
	if _, err := s.dialTCP(s.ctx, netip.MustParseAddrPort("198.51.100.7:80"), func(bool) {}); !errors.Is(err, errNoEgress) {
		t.Errorf("a dial while blocked from the start: %v", err)
	}
	if err := setEgress(decision(8, 4, "follow", 0, until)); err == nil {
		t.Error("another run's was taken")
	}
	if err := setEgress(decision(7, 4, "follow", 0, until)); err != nil {
		t.Fatal(err)
	}
	if err := setEgress(decision(7, 3, "blocked", 0, until)); err == nil {
		t.Error("an older one was taken")
	}
	if err := setEgress(decision(7, 5, "off", 0, 0)); err != nil {
		t.Errorf("off needs no deadline: %v", err)
	}
}
