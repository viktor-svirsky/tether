package main

// Wi-Fi mode: the server listens on the iPhone's address on a Wi-Fi network it has joined, to share
// with the devices there. That network isn't the iPhone's, so its rules are stricter than the
// hotspot's: the listener is bound to the Wi-Fi interface, nothing of the network is reachable
// through the tunnel, and there's no proxy and no config page. All of it goes by a permission that
// runs out unless Swift, which watches the network, renews it.

import (
	"errors"
	"fmt"
	"math"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

// wifiPolicy is the permission to serve one Wi-Fi network. Nil on the hotspot.
type wifiPolicy struct {
	index  int          // the Wi-Fi interface
	prefix netip.Prefix // its network
	// until is when it runs out, on awake's clock. iOS can suspend Tether and wake it on another
	// network, and the server's own goroutines run before Swift has had a look.
	until atomic.Int64
	awake func() time.Duration
	// egress is where the server's own connections go from the start, see egress.go.
	egress egressDecision
}

// The widest and narrowest networks taken: wider isn't one link's, and /31 and up have no room for
// the iPhone and a device next to the network's own addresses.
const widestWiFi, narrowestWiFi = 8, 30

var (
	errWiFiExpired = errors.New("the permission for this Wi-Fi network ran out")
	errOnWiFi      = errors.New("that address is on the Wi-Fi network")
)

// newWiFiPolicy permits the network prefix on the interface index until then, on awake's clock. A
// deadline, not a length: iOS can suspend Tether between Swift's look at the network and here.
func newWiFiPolicy(index int, prefix netip.Prefix, until time.Duration, awake func() time.Duration) (*wifiPolicy, error) {
	switch {
	case index <= 0:
		return nil, errors.New("no Wi-Fi interface")
	case !prefix.IsValid() || !prefix.Addr().Is4() || prefix.Bits() < widestWiFi || prefix.Bits() > narrowestWiFi:
		return nil, fmt.Errorf("%v isn't a Wi-Fi network", prefix)
	case prefix.Overlaps(tunnelNet):
		return nil, fmt.Errorf("the Wi-Fi network %v overlaps the tunnel's %v", prefix, tunnelNet)
	case until <= awake():
		return nil, errWiFiExpired
	}
	w := &wifiPolicy{index: index, prefix: prefix.Masked(), awake: awake}
	w.until.Store(int64(until))
	return w, nil
}

// live says whether the server may still listen and pass traffic. Always on the hotspot.
func (w *wifiPolicy) live() bool { return w == nil || w.awake() < time.Duration(w.until.Load()) }

// renewUntil moves the deadline to until. One that ran out stays so.
func (w *wifiPolicy) renewUntil(until time.Duration) error {
	// One reading: iOS can suspend Tether between two, which would revive what had run out.
	now := w.awake()
	if until <= now || now >= time.Duration(w.until.Load()) {
		return errWiFiExpired
	}
	w.until.Store(int64(until))
	return nil
}

// continuous is a clock that counts the time the iPhone slept too. Go's monotonic clock stops
// then, and the wall clock can be set back.
func continuous() time.Duration {
	var t unix.Timespec
	if err := unix.ClockGettime(unix.CLOCK_MONOTONIC_RAW, &t); err != nil {
		return math.MaxInt64 // no clock, no permission
	}
	return time.Duration(t.Nano())
}

// boundTo binds a socket of network ("udp4", "tcp6") to the interface index (IP_BOUND_IF, or
// IPV6_BOUND_IF), so what it sends goes out there. Don't count on it for what arrives: that it takes
// nothing from another interface isn't verified.
func boundTo(network string, c syscall.RawConn, index int) error {
	level, option := unix.IPPROTO_IP, unix.IP_BOUND_IF
	if strings.HasSuffix(network, "6") {
		level, option = unix.IPPROTO_IPV6, unix.IPV6_BOUND_IF
	}
	var err error
	if e := c.Control(func(fd uintptr) {
		err = unix.SetsockoptInt(int(fd), level, option, index)
	}); e != nil {
		return e
	}
	return err
}

// StartWiFi is Start on the Wi-Fi network wifi permits, at the iPhone's one address there. Nil
// permits the hotspot, which is Start.
func StartWiFi(hosts []netip.Addr, port int, privateKey [32]byte, wifi *wifiPolicy) (*Server, error) {
	if wifi != nil && (len(hosts) != 1 || slices.ContainsFunc(hosts, func(h netip.Addr) bool { return !wifi.prefix.Contains(h) })) {
		return nil, fmt.Errorf("%v isn't the iPhone's one address on %v", hosts, wifi.prefix)
	}
	return start(hosts, port, privateKey, net.InterfaceAddrs, time.Now, afterFunc, wifi)
}

// barred says dst is on the Wi-Fi network, which nothing reaches, whatever Block would make of its
// range or width. Also written as IPv4 in IPv6, or behind a NAT64 prefix. Past the permission
// that's everywhere: Swift may not have looked at the network since iOS woke Tether.
func (s *Server) barred(dst netip.Addr) bool {
	if s.wifi == nil {
		return false
	}
	return !s.wifi.live() || s.wifi.prefix.Contains(s.behindNAT64(dst))
}

// sendWhileLive sends a device's or a lookup's datagram on a socket of route's, unless the
// permission has run out or the route is over: the NAT64 fallback may have waited past either since
// the destination was checked.
func (s *Server) sendWhileLive(route *egressRoute, conn *net.UDPConn, payload []byte, to netip.AddrPort) error {
	if !s.wifi.live() {
		return errWiFiExpired
	}
	if !s.egress.holds(route) {
		return errNoEgress
	}
	return s.sendTo(conn, payload, to)
}

// whileLive is conn taking no more writes once the permission has run out, for what goes out some
// time after its dial was allowed: a DNS query, DoH's TLS handshake and requests.
func (s *Server) whileLive(conn net.Conn) net.Conn {
	if s.wifi == nil {
		return conn
	}
	return liveConn{conn, s.wifi}
}

type liveConn struct {
	net.Conn
	wifi *wifiPolicy
}

func (c liveConn) Write(b []byte) (int, error) {
	if !c.wifi.live() {
		return 0, errWiFiExpired
	}
	return c.Conn.Write(b)
}

// endExpired closes what the devices have open once the permission has run out, so nothing waits
// on a connection that moves no more.
func (s *Server) endExpired() {
	if s.wifi.live() {
		return
	}
	for _, c := range s.openFlows() {
		c.Close()
	}
}
