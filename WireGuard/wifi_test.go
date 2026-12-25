package main

import (
	"net"
	"net/netip"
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
	wifi, err := newWiFiPolicy(interfaceIndex(t, "lo0"), netip.MustParsePrefix(prefix), wifiLasts, k.now)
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
		if w, err := newWiFiPolicy(p.index, netip.MustParsePrefix(p.prefix), p.lasts, continuous); err == nil {
			t.Errorf("%s: permitted %v", name, w.prefix)
		}
	}
	for _, p := range []string{"192.168.8.0/24", "10.0.0.0/16", "172.20.10.0/28", "198.18.0.0/15", "100.64.0.0/10"} {
		if _, err := newWiFiPolicy(1, netip.MustParsePrefix(p), time.Minute, continuous); err != nil {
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
		wifi, err := newWiFiPolicy(1, netip.MustParsePrefix("192.168.8.0/24"), time.Minute, continuous)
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
	wifi, err := newWiFiPolicy(9999, netip.MustParsePrefix("127.0.0.0/8"), time.Minute, continuous)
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
	if err := s.wifi.renew(wifiLasts); err != nil {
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
	if err := s.wifi.renew(wifiLasts); err == nil || s.wifi.live() {
		t.Error("renewed after it ran out")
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
