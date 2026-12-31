package main

import (
	"bytes"
	"context"
	"errors"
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

	"golang.org/x/sys/unix"
)

// awakeClock is the clock a permission goes by, moved by a test.
type awakeClock struct{ at atomic.Int64 }

func (k *awakeClock) now() time.Duration      { return time.Duration(k.at.Load()) }
func (k *awakeClock) advance(d time.Duration) { k.at.Add(int64(d)) }

const wifiLasts = 40 * time.Second

func interfaceIndex(t *testing.T, name string) int {
	t.Helper()
	i, err := net.InterfaceByName(name)
	if err != nil {
		t.Skip(err)
	}
	return i.Index
}

// startOnWiFi starts a server with one device, by a permission for the loopback interface, with
// prefix as the Wi-Fi network. The device connects over loopback.
func startOnWiFi(t *testing.T, prefix string) (*Server, *client, *awakeClock) {
	t.Helper()
	k := &awakeClock{}
	wifi, err := newWiFiPolicy(interfaceIndex(t, "lo0"), netip.MustParsePrefix(prefix), k.now()+wifiLasts, k.now)
	if err != nil {
		t.Fatal(err)
	}
	sPriv, sPub := keyPair(t)
	cPriv, cPub := keyPair(t)
	s, err := start([]netip.Addr{loopback}, 0, sPriv, net.InterfaceAddrs, time.Now, afterFunc, wifi)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	s.mu.Lock()
	viaLoopback(s)
	s.mu.Unlock()
	addr := netip.MustParseAddr("10.7.0.2")
	if err := s.SetPeers([]Peer{{PublicKey: cPub, Address: addr}}); err != nil {
		t.Fatal(err)
	}
	return s, newClient(t, s, sPub, cPriv, addr), k
}

func boundInterface(t *testing.T, s *Server) int {
	t.Helper()
	s.bind.mu.Lock()
	sock := s.bind.v4
	s.bind.mu.Unlock()
	raw, err := sock.SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var index int
	raw.Control(func(fd uintptr) { index, err = unix.GetsockoptInt(int(fd), syscall.IPPROTO_IP, unix.IP_BOUND_IF) })
	if err != nil {
		t.Fatal(err)
	}
	return index
}

// The permission is for one network the server can keep to: an interface, an IPv4 prefix that
// isn't the tunnel's own, and a time.
func TestAWiFiPermissionNeedsAnInterfaceAPrefixAndATime(t *testing.T) {
	for name, p := range map[string]struct {
		index  int
		prefix string
		lasts  time.Duration
	}{
		"no interface":         {0, "192.168.8.0/24", time.Minute},
		"IPv6":                 {1, "fd00::/64", time.Minute},
		"every address":        {1, "0.0.0.0/0", time.Minute},
		"too wide":             {1, "192.0.0.0/7", time.Minute},
		"no room for a device": {1, "192.168.8.0/31", time.Minute},
		"holds the tunnel":     {1, "10.0.0.0/8", time.Minute},
		"inside the tunnel":    {1, "10.7.0.0/28", time.Minute},
		"no time":              {1, "192.168.8.0/24", 0},
	} {
		if w, err := newWiFiPolicy(p.index, netip.MustParsePrefix(p.prefix), continuous()+p.lasts, continuous); err == nil {
			t.Errorf("%s: permitted %v", name, w.prefix)
		}
	}
	for _, p := range []string{"192.168.8.0/24", "10.0.0.0/16", "172.20.10.0/28", "198.18.0.0/15", "100.64.0.0/10"} {
		if _, err := newWiFiPolicy(1, netip.MustParsePrefix(p), continuous()+time.Minute, continuous); err != nil {
			t.Errorf("%s: %v", p, err)
		}
	}
}

// The listener is the iPhone's address on that network, nowhere else.
func TestAWiFiServerListensOnlyOnAnAddressOfItsNetwork(t *testing.T) {
	priv, _ := keyPair(t)
	for name, hosts := range map[string][]netip.Addr{
		"outside the network": {netip.MustParseAddr("127.0.0.1")},
		"two addresses":       {netip.MustParseAddr("192.168.8.2"), netip.IPv6Loopback()},
	} {
		wifi, err := newWiFiPolicy(1, netip.MustParsePrefix("192.168.8.0/24"), continuous()+time.Minute, continuous)
		if err != nil {
			t.Fatal(err)
		}
		s, err := StartWiFi(hosts, 0, priv, wifi)
		if err == nil {
			s.Close()
			t.Errorf("%s: started", name)
		}
	}
}

// The socket is bound to the Wi-Fi interface at every open, and one that can't be fails the start.
func TestAWiFiServersSocketIsBoundToItsInterface(t *testing.T) {
	s, c, _ := startOnWiFi(t, "127.0.0.0/8")
	lo := interfaceIndex(t, "lo0")
	addr := tcpServer(t, 1000)
	if n, err := fetch(t, c, viaRemote(addr)); err != nil || n != 1000 {
		t.Fatalf("got %d bytes, %v", n, err)
	}
	if got := boundInterface(t, s); got != lo {
		t.Fatalf("bound to interface %d, want %d", got, lo)
	}
	closeUnder(t, s)
	fetchesAgain(t, c, viaRemote(addr), 5*time.Second)
	if got := boundInterface(t, s); got != lo {
		t.Fatalf("reopened bound to interface %d, want %d", got, lo)
	}
	priv, _ := keyPair(t)
	wifi, err := newWiFiPolicy(9999, netip.MustParsePrefix("127.0.0.0/8"), continuous()+time.Minute, continuous)
	if err != nil {
		t.Fatal(err)
	}
	if other, err := StartWiFi([]netip.Addr{loopback}, 0, priv, wifi); err == nil {
		other.Close()
		t.Fatal("started with no such interface")
	}
}

// Block is on whatever the setting says, and there's no proxy and no page on a Wi-Fi network.
func TestAWiFiServerKeepsItsOwnRules(t *testing.T) {
	s, _, _ := startOnWiFi(t, "192.168.8.0/24")
	s.SetBlockLocal(false)
	if s.leaves(netip.MustParseAddr("192.168.1.50")) {
		t.Error("a local network is open")
	}
	s.SetProxy(true, false)
	s.mu.Lock()
	on := s.proxy.run != nil
	s.mu.Unlock()
	if on {
		t.Error("the proxy is on")
	}
	s.SetPage([]netip.AddrPort{netip.MustParseAddrPort("192.168.8.2:80")})
	if page := *s.page.Load(); len(page) != 0 {
		t.Errorf("the page is open at %v", page)
	}
	if err := s.ListenOn([]netip.Addr{netip.IPv6Loopback()}); err == nil {
		t.Error("it listens elsewhere")
	}
}

// Once the permission runs out nothing comes from the devices or goes to them, and it can't be
// renewed. Before that, each renewal gives it its time again.
func TestAWiFiPermissionThatRunsOutEndsTheTraffic(t *testing.T) {
	s, c, k := startOnWiFi(t, "127.0.0.0/8")
	addr := viaRemote(tcpServer(t, 1000))
	if n, err := fetch(t, c, addr); err != nil || n != 1000 {
		t.Fatalf("got %d bytes, %v", n, err)
	}
	k.advance(wifiLasts - time.Second)
	if err := s.wifi.renewUntil(k.now() + wifiLasts); err != nil {
		t.Fatal(err)
	}
	k.advance(wifiLasts - time.Second)
	if n, err := fetch(t, c, addr); err != nil || n != 1000 {
		t.Fatalf("after a renewal: got %d bytes, %v", n, err)
	}
	heard := s.bind.counts.in.Load()
	k.advance(2 * time.Second)
	if n, err := fetchBy(c, addr, time.Now().Add(1500*time.Millisecond)); err == nil {
		t.Fatalf("got %d bytes past the permission", n)
	}
	if got := s.bind.counts.in.Load(); got != heard {
		t.Errorf("%d datagrams were taken past the permission", got-heard)
	}
	if err := s.wifi.renewUntil(k.now() + wifiLasts); err == nil || s.wifi.live() {
		t.Error("renewed after it ran out")
	}
}

// The sender may wait for the sockets, or send several datagrams, so each one is checked as it
// goes: the permission can run out in between.
func TestNoDatagramIsSentPastTheWiFiPermission(t *testing.T) {
	for name, waits := range map[string]bool{"waiting for the sockets": true, "between two datagrams": false} {
		t.Run(name, func(t *testing.T) {
			peer, err := net.ListenUDP("udp", net.UDPAddrFromAddrPort(netip.AddrPortFrom(loopback, 0)))
			if err != nil {
				t.Fatal(err)
			}
			defer peer.Close()
			k := &awakeClock{}
			var lapses atomic.Bool // runs out right after the next look at the clock
			looked := make(chan struct{}, 1)
			wifi, err := newWiFiPolicy(interfaceIndex(t, "lo0"), netip.MustParsePrefix("127.0.0.0/8"), k.now()+wifiLasts, func() time.Duration {
				now := k.now()
				if lapses.CompareAndSwap(true, false) {
					k.advance(2 * wifiLasts)
				}
				select {
				case looked <- struct{}{}:
				default:
				}
				return now
			})
			if err != nil {
				t.Fatal(err)
			}
			b := &hostBind{hosts: []netip.Addr{loopback}, wifi: wifi}
			if _, _, err := b.Open(0); err != nil {
				t.Fatal(err)
			}
			defer b.Close()
			to := endpoint{peer.LocalAddr().(*net.UDPAddr).AddrPort()}
			<-looked // newWiFiPolicy's or Open's

			var want []string
			sent := make(chan error, 1)
			if waits {
				b.mu.Lock()
				go func() { sent <- b.Send([][]byte{[]byte("late")}, to) }()
				select { // until Send has looked, if it does before it waits
				case <-looked:
				case <-time.After(200 * time.Millisecond):
				}
				k.advance(2 * wifiLasts)
				b.mu.Unlock()
			} else {
				lapses.Store(true)
				want = []string{"first"}
				sent <- b.Send([][]byte{[]byte("first"), []byte("second")}, to)
			}
			if err := <-sent; !errors.Is(err, errWiFiExpired) {
				t.Errorf("Send said %v", err)
			}
			var got []string
			buf := make([]byte, 64)
			peer.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
			for {
				n, err := peer.Read(buf)
				if err != nil {
					break
				}
				got = append(got, string(buf[:n]))
			}
			if !slices.Equal(got, want) {
				t.Errorf("sent %q, want %q", got, want)
			}
		})
	}
}

// iOS closes a suspended Tether's sockets, and the server opens them again by itself, before Swift
// has looked at the network. Past the permission it must not: this may be another network by then.
func TestPastItsPermissionAWiFiServerDoesNotReopenItsSocket(t *testing.T) {
	s, _, k := startOnWiFi(t, "127.0.0.0/8")
	tries := listenTries(t, s)
	k.advance(wifiLasts + time.Second)
	closeUnder(t, s)
	time.Sleep(1500 * time.Millisecond)
	if n := tries.Load(); n != 0 {
		t.Fatalf("%d tries to listen again", n)
	}
}

func TestTheAwakeClockRuns(t *testing.T) {
	before := continuous()
	time.Sleep(10 * time.Millisecond)
	if d := continuous() - before; d < 5*time.Millisecond || d > time.Minute {
		t.Fatalf("%v passed", d)
	}
}

// Nothing of the Wi-Fi network is reachable, however wide it is and whatever range it's in, also
// written as IPv4 in IPv6 or behind the NAT64 prefix.
func TestNothingOfTheWiFiNetworkIsReachable(t *testing.T) {
	for prefix, inside := range map[string][]string{
		"192.168.8.0/24": {"192.168.8.1", "192.168.8.255", "::ffff:192.168.8.1", "64:ff9b::192.168.8.1"},
		"198.18.0.0/15":  {"198.18.0.5", "198.19.255.254"}, // Block leaves this range open
		"11.0.0.0/8":     {"11.200.3.4"},                   // wider than the on-link rule takes
	} {
		s, _, _ := startOnWiFi(t, prefix)
		for _, a := range inside {
			if s.leaves(netip.MustParseAddr(a)) {
				t.Errorf("%s: %s went out", prefix, a)
			}
		}
		if !s.leaves(netip.MustParseAddr("1.1.1.1")) {
			t.Errorf("%s: the internet is closed", prefix)
		}
	}
}

func TestADeviceCannotOpenAnythingOnTheWiFiNetwork(t *testing.T) {
	s, c, _ := startOnWiFi(t, "198.51.100.0/24") // where the tests' far ends are
	tcp := viaRemote(tcpServer(t, 1000))
	if n, err := fetchBy(c, tcp, time.Now().Add(3*time.Second)); err == nil {
		t.Errorf("TCP got %d bytes", n)
	}
	if err := echoOnce(c, udpEcho(t), "hello", time.Second); err == nil {
		t.Error("UDP got an echo")
	}
	if _, err := s.ProbeCarrier(netip.MustParseAddr(remote), 1, time.Second); err == nil {
		t.Error("the server pinged it")
	}
}

// A device port takes replies only from where it has sent, so nobody on the Wi-Fi network, or
// anywhere, reaches a device that didn't ask. On the hotspot it's a full cone, see
// TestUDPIsFullCone.
func TestOnWiFiAPortTakesRepliesOnlyFromWhereItSent(t *testing.T) {
	_, c, _ := startOnWiFi(t, "192.168.8.0/24")
	a, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	b, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	go func() {
		buf := make([]byte, 100)
		for {
			_, from, err := a.ReadFromUDPAddrPort(buf)
			if err != nil {
				return
			}
			b.WriteToUDPAddrPort([]byte("from b"), from) // first, so it would arrive first
			a.WriteToUDPAddrPort([]byte("from a"), from)
		}
	}()
	conn, err := c.net.ListenUDP(&net.UDPAddr{IP: net.IPv4(10, 7, 0, 2), Port: 40000})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	stop := make(chan struct{})
	defer close(stop)
	go func() {
		for {
			conn.WriteTo([]byte("hello"), &net.UDPAddr{IP: net.ParseIP(remote), Port: a.LocalAddr().(*net.UDPAddr).Port})
			select {
			case <-stop:
				return
			case <-time.After(time.Second):
			}
		}
	}()
	buf := make([]byte, 100)
	for deadline := 15 * time.Second; ; deadline = 500 * time.Millisecond {
		conn.SetReadDeadline(time.Now().Add(deadline))
		n, _, err := conn.ReadFrom(buf)
		if err != nil {
			if deadline == 15*time.Second {
				t.Fatalf("no reply from where it sent: %v", err)
			}
			return
		}
		if got := string(buf[:n]); got != "from a" {
			t.Fatalf("got %q", got)
		}
	}
}

// insideWiFi is an address on the tests' Wi-Fi network, which viaWiFi has lead to loopback like remote.
var insideWiFi = netip.MustParseAddr("203.0.113.9")

// viaWiFi has lookups and dials to insideWiFi reach loopback, so a test sees one that got out.
func viaWiFi(s *Server) {
	s.mu.Lock()
	defer s.mu.Unlock()
	to := s.toNet
	s.toNet = func(a netip.AddrPort) netip.AddrPort {
		if a.Addr() == insideWiFi {
			return netip.AddrPortFrom(loopback, a.Port())
		}
		return to(a)
	}
}

// A DNS server on the Wi-Fi network is never asked, over UDP or TCP: the next one is, and with
// none the lookup fails.
func TestADNSServerOnTheWiFiNetworkIsNotAsked(t *testing.T) {
	s, c, _ := startOnWiFi(t, "203.0.113.0/24")
	viaWiFi(s)
	inside, outside := newPlain(t, 1), newPlain(t, 2)
	inside.addr = netip.AddrPortFrom(insideWiFi, inside.addr.Port())
	for _, overTCP := range []bool{false, true} {
		ask := func(id uint16) ([]byte, []byte) {
			q := lookupFor(t, id, "example.com.", 0)
			var a []byte
			var err error
			if overTCP {
				var all [][]byte
				if all, err = lookupsTCP(c, answerWait, q); err == nil {
					a = all[0]
				}
			} else {
				a, err = lookupUDP(c, q, answerWait)
			}
			if err != nil {
				t.Fatalf("over TCP %v: %v", overTCP, err)
			}
			return q, a
		}
		viaPlain(s, inside, outside)
		if _, a := ask(1); func() int { _, n := read(t, a); return n }() != 2 {
			t.Errorf("over TCP %v: not the backup's answer", overTCP)
		}
		viaPlain(s, inside)
		q, a := ask(2)
		serverFailure(t, q, a)
		inside.noneAsked(t)
	}
}

// A DoH server whose address turns out to be on the Wi-Fi network isn't connected to.
func TestADoHServerOnTheWiFiNetworkIsNotDialed(t *testing.T) {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	var reached atomic.Int32
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				return
			}
			reached.Add(1)
			c.Close()
		}
	}()
	_, port, _ := net.SplitHostPort(l.Addr().String())
	ask := func(wifi *wifiPolicy) {
		priv, _ := keyPair(t)
		s, err := start([]netip.Addr{loopback}, 0, priv, net.InterfaceAddrs, time.Now, afterFunc, wifi)
		if err != nil {
			t.Fatal(err)
		}
		defer s.Close()
		s.lookupTimeout = scaled(time.Second)
		for _, host := range []string{"127.0.0.1", "localhost"} {
			s.SetDNS(&dnsUpstream{doh: "https://" + net.JoinHostPort(host, port) + "/abc123"})
			q := lookupFor(t, 1, "example.com.", 0)
			serverFailure(t, q, s.resolve(s.ctx, q, false))
		}
	}
	ask(nil)
	if reached.Load() == 0 {
		t.Fatal("the test's server isn't reached even on the hotspot")
	}
	reached.Store(0)
	wifi, err := newWiFiPolicy(interfaceIndex(t, "lo0"), netip.MustParsePrefix("127.0.0.0/8"), continuous()+time.Minute, continuous)
	if err != nil {
		t.Fatal(err)
	}
	ask(wifi)
	if n := reached.Load(); n != 0 {
		t.Fatalf("%d connections into the Wi-Fi network", n)
	}
}

// iOS can suspend Tether in the middle of a renewal. What was live when asked gets its time from
// then, not from whenever Tether woke.
func TestARenewalThatSleepsDoesNotReviveThePermission(t *testing.T) {
	var at time.Duration
	var sleeps bool
	w, err := newWiFiPolicy(1, netip.MustParsePrefix("192.168.8.0/24"), wifiLasts, func() time.Duration {
		now := at
		if sleeps {
			at, sleeps = at+10*time.Minute, false // asleep right after the clock is read
		}
		return now
	})
	if err != nil {
		t.Fatal(err)
	}
	at, sleeps = wifiLasts-time.Second, true
	w.renewUntil(2*wifiLasts - time.Second)
	if w.live() {
		t.Error("live again ten minutes after it ran out")
	}
}

// A port's list of where it sent is full: sending to one of them again forgets none.
func TestAFullListOfWhereAPortSentKeepsItsOwn(t *testing.T) {
	c := &cone{lock: new(sync.Mutex)}
	at := func(port int) netip.AddrPort { return netip.AddrPortFrom(netip.MustParseAddr(remote), uint16(port)) }
	for port := 1; port <= maxHeard; port++ {
		c.hearFrom(at(port))
	}
	c.hearFrom(at(1))
	if !c.hears(at(2)) {
		t.Error("sending again to one of them forgot another")
	}
	c.hearFrom(at(maxHeard + 1))
	if !c.hears(at(maxHeard + 1)) {
		t.Error("a new one isn't heard once the list is full")
	}
}

// A datagram still queued when the permission ran out doesn't go out: Swift may not have looked at
// the network yet.
func TestPastItsPermissionNothingQueuedGoesOut(t *testing.T) {
	s, c, k := startOnWiFi(t, "192.168.8.0/24")
	far, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	defer far.Close()
	port := far.LocalAddr().(*net.UDPAddr).Port
	conn, err := c.net.ListenUDP(&net.UDPAddr{IP: net.IPv4(10, 7, 0, 2), Port: 40001})
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if _, err := conn.WriteTo([]byte("before"), &net.UDPAddr{IP: net.ParseIP(remote), Port: port}); err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, 100)
	far.SetReadDeadline(time.Now().Add(fetchTimeout()))
	if n, err := far.Read(buf); err != nil || string(buf[:n]) != "before" {
		t.Fatalf("got %q, %v", buf[:n], err)
	}
	s.mu.Lock()
	open := s.cones[netip.MustParseAddrPort("10.7.0.2:40001")]
	s.mu.Unlock()
	k.advance(wifiLasts + time.Second)
	open.out <- outgoing{netip.AddrPortFrom(netip.MustParseAddr(remote), uint16(port)), []byte("late")}
	far.SetReadDeadline(time.Now().Add(500 * time.Millisecond))
	if n, err := far.Read(buf); err == nil {
		t.Errorf("%q went out past the permission", buf[:n])
	}
}

// What a TCP connection still holds, either way, isn't passed on.
func TestPastItsPermissionNothingIsCopied(t *testing.T) {
	s, _, k := startOnWiFi(t, "192.168.8.0/24")
	k.advance(wifiLasts + time.Second)
	for _, up := range []bool{true, false} {
		var got bytes.Buffer
		if err, _ := s.copy(&got, strings.NewReader("data"), nil, up, nil); got.Len() != 0 || err == io.EOF {
			t.Errorf("up %v: %q copied, %v", up, got.String(), err)
		}
	}
}

func TestPastItsPermissionNoLookupIsSent(t *testing.T) {
	s, _, k := startOnWiFi(t, "192.168.8.0/24")
	plain := newPlain(t, 1)
	viaPlain(s, plain)
	q := lookupFor(t, 1, "example.com.", 0)
	if _, n := read(t, s.resolve(s.ctx, q, false)); n != 1 {
		t.Fatalf("%d records while permitted", n)
	}
	plain.askedOver(t, "udp")
	k.advance(wifiLasts + time.Second)
	for _, overTCP := range []bool{false, true} {
		serverFailure(t, q, s.resolve(s.ctx, q, overTCP))
		plain.noneAsked(t)
	}
}

// Nor over a connection to the DoH server made while it was permitted.
func TestPastItsPermissionNoDoHRequestIsSent(t *testing.T) {
	s, _, k := startOnWiFi(t, "192.168.8.0/24")
	d := newDoH(t, 1)
	viaDoH(s, d)
	q := lookupFor(t, 1, "example.com.", 0)
	if _, n := read(t, s.resolve(s.ctx, q, false)); n != 1 {
		t.Fatalf("%d records while permitted", n)
	}
	k.advance(wifiLasts + time.Second)
	serverFailure(t, q, s.resolve(s.ctx, q, false))
	if n := d.requests.Load(); n != 1 {
		t.Errorf("%d requests, want the one from before", n)
	}
}

// What a device has open ends with the permission, without a word from Swift.
func TestPastItsPermissionAWiFiServerEndsItsFlows(t *testing.T) {
	s, c, k := startOnWiFi(t, "192.168.8.0/24")
	got, ended := make(chan struct{}), make(chan struct{})
	far := farEnd(t, func(conn *net.TCPConn) {
		defer close(ended)
		if _, err := io.ReadFull(conn, make([]byte, 5)); err == nil {
			close(got)
			io.Copy(io.Discard, conn)
		}
	})
	conn, err := c.net.Dial("tcp", far)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if _, err := conn.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-got:
	case <-time.After(fetchTimeout()):
		t.Fatal("the far end got nothing")
	}
	if err := echoOnce(c, udpEcho(t), "hello", fetchTimeout()); err != nil {
		t.Fatal(err)
	}
	k.advance(wifiLasts + time.Second)
	select {
	case <-ended:
	case <-time.After(localEvery + 5*time.Second):
		t.Fatal("the connection is still open")
	}
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		s.mu.Lock()
		cones := len(s.cones)
		s.mu.Unlock()
		if cones == 0 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("%d UDP ports are still open", cones)
		}
	}
}

// The NAT64 fallback waits for the carrier's prefix, and iOS can suspend Tether meanwhile: neither a
// device's datagram nor a lookup goes out after that if the permission ran out.
func TestPastItsPermissionNoNAT64FallbackIsSent(t *testing.T) {
	for what, ask := range map[string]func(*Server, *client){
		"a device's datagram": func(_ *Server, c *client) {
			echoOnce(c, net.JoinHostPort(remote, "9"), "late", time.Second)
		},
		"a lookup": func(s *Server, _ *client) {
			viaPlain(s, &plainServer{addr: netip.AddrPortFrom(netip.MustParseAddr(remote), 53)})
			q := lookupFor(t, 1, "example.com.", 0)
			serverFailure(t, q, s.resolve(s.ctx, q, false))
		},
	} {
		s, c, k := startOnWiFi(t, "192.168.8.0/24")
		var sends atomic.Int32
		s.mu.Lock()
		s.nat64.lookup = func(context.Context) (netip.Prefix, error) {
			k.advance(wifiLasts + time.Second)
			return carrierNAT64, nil
		}
		s.sendTo = func(*net.UDPConn, []byte, netip.AddrPort) error {
			sends.Add(1)
			return unreachable("sendto")
		}
		s.mu.Unlock()
		ask(s, c)
		if n := sends.Load(); n != 1 {
			t.Errorf("%s: %d sends, want only the one made while permitted", what, n)
		}
	}
}

// A DoH server's name can lead anywhere, the Wi-Fi's IPv6 network included, which the permission's
// IPv4 prefix doesn't name.
func TestADoHServerOnALocalNetworkIsNotDialed(t *testing.T) {
	k := &awakeClock{}
	wifi, err := newWiFiPolicy(interfaceIndex(t, "lo0"), netip.MustParsePrefix("192.168.8.0/24"), k.now()+wifiLasts, k.now)
	if err != nil {
		t.Fatal(err)
	}
	_, onLink, _ := net.ParseCIDR("2001:db8:77::1/64")
	onLink.IP = net.ParseIP("2001:db8:77::1")
	priv, _ := keyPair(t)
	s, err := start([]netip.Addr{loopback}, 0, priv, func() ([]net.Addr, error) { return []net.Addr{onLink}, nil }, time.Now, afterFunc, wifi)
	if err != nil {
		t.Fatal(err)
	}
	defer s.Close()
	refused := func(dial func(context.Context, string, string) (net.Conn, error), address string) bool {
		// Nothing answers at these: what isn't refused fails some other way, or waits.
		ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
		defer cancel()
		conn, err := dial(ctx, "tcp", address)
		if err == nil {
			conn.Close()
		}
		return errors.Is(err, errOnWiFi)
	}
	doh := s.dohClient.Transport.(*http.Transport).DialContext
	for _, address := range []string{"[2001:db8:77::5]:443", "[fd00::5]:443", "10.1.2.3:443", "[64:ff9b::10.1.2.3]:443", "[2001:db8:77::5%lo0]:443", "[fd00::5%lo0]:443", "[2001:db8:77::1%lo0]:443"} {
		if !refused(doh, address) {
			t.Errorf("DoH dialed %s", address)
		}
		if !refused(s.dohSpare.Transport.(*http.Transport).DialContext, address) {
			t.Errorf("the DoH spare dialed %s", address)
		}
	}
	// Nor to the iPhone itself, nor by a link-local address, whatever zone the name came with.
	for _, address := range []string{"127.0.0.1:443", "[::1]:443", "[::ffff:127.0.0.1]:443", "169.254.1.2:443", "[fe80::1%lo0]:443", "[2001:db8:77::1]:443"} {
		if !refused(doh, address) {
			t.Errorf("DoH dialed %s", address)
		}
	}
	for _, address := range []string{"[2001:db8:78::5]:443", "203.0.113.9:443"} {
		if refused(doh, address) {
			t.Errorf("DoH can't dial %s", address)
		}
	}
	// A DNS server the user chose may be on a local network, over a VPN say, and is asked over TCP too.
	if refused(s.dial, "10.1.2.3:53") {
		t.Error("a DNS server on another local network isn't dialed")
	}
}

// A dial can wait past the permission, for the carrier's NAT64 prefix or while iOS has Tether
// suspended: nothing is written on the connection it then gets, not even DoH's TLS hello.
func TestADialThatOutlastsThePermissionWritesNothing(t *testing.T) {
	for what, upstream := range map[string]func(server string) *dnsUpstream{
		"DNS over TCP": func(server string) *dnsUpstream {
			return &dnsUpstream{udp: []netip.AddrPort{netip.MustParseAddrPort(server)}}
		},
		"DoH": func(server string) *dnsUpstream { return &dnsUpstream{doh: "https://" + server + "/abc123"} },
	} {
		s, _, k := startOnWiFi(t, "192.168.8.0/24")
		received := make(chan int64, 10)
		far := farEnd(t, func(conn *net.TCPConn) {
			n, _ := io.Copy(io.Discard, conn)
			received <- n
		})
		s.mu.Lock()
		dial := s.dial
		s.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
			conn, err := dial(ctx, network, address)
			k.advance(wifiLasts + time.Second)
			return conn, err
		}
		s.mu.Unlock()
		s.SetDNS(upstream(far))
		q := lookupFor(t, 1, "example.com.", 0)
		serverFailure(t, q, s.resolve(s.ctx, q, true))
		select {
		case n := <-received:
			if n != 0 {
				t.Errorf("%s: %d bytes written past the permission", what, n)
			}
		case <-time.After(fetchTimeout()):
			t.Errorf("%s: the connection is still open", what)
		}
	}
}

// A ping can wait for the ping socket between the check of where it goes and the send.
func TestPastItsPermissionNoPingIsWritten(t *testing.T) {
	s, _, k := startOnWiFi(t, "192.168.8.0/24")
	s.pings.once.Do(s.startPinging)
	k.advance(wifiLasts + time.Second)
	echo := []byte{8, 0, 0xf7, 0xff, 0, 0, 0, 0}
	if err := s.writePing(echo, loopback, nil); !errors.Is(err, errWiFiExpired) {
		t.Errorf("the ping was written: %v", err)
	}
}
