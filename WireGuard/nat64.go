package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// Some IPv6-only carriers give the iPhone no IPv4 route at all, so a device's connection to an
// IPv4 address, which is nearly every one, fails with no route. Others, T-Mobile US among them,
// run a CLAT on the iPhone, and then IPv4 works and none of this happens. The carrier's NAT64
// reaches IPv4 hosts from IPv6: the IPv4 address goes in the last 32 bits of an IPv6 address in
// its prefix (RFC 6052). iOS does that by itself inside getaddrinfo, which a socket dialing an
// address, as the server does, never goes through.
//
// The direct way is always tried first, so a network that lost its IPv4 route for a moment doesn't
// send everything to a NAT64 that isn't there. A failed dial or send costs one system call: the
// kernel refuses it before anything leaves.

// wellKnownNAT64 is the prefix most NAT64s use (RFC 6052), for when the carrier's can't be found.
var wellKnownNAT64 = netip.MustParsePrefix("64:ff9b::/96")

const (
	// nat64Keep is how long a found prefix is used before it's looked up again. A carrier doesn't
	// change it, but the hotspot can move to another carrier with a new SIM.
	nat64Keep = 10 * time.Minute
	// nat64Retry is how long the last prefix, or the well-known one when none was found, stands in
	// after a lookup failed.
	nat64Retry = time.Minute
	// nat64LookupTimeout bounds the lookup, which the first connection through the NAT64 waits for.
	nat64LookupTimeout = 2 * time.Second
)

type nat64 struct {
	// mu makes one lookup at a time, so a page load's hundred connections wait for one lookup
	// instead of making a hundred. found is read without it, by every UDP reply.
	mu     sync.Mutex
	found  atomic.Pointer[netip.Prefix]
	expiry time.Time
	// lookup finds the carrier's prefix. Nil is lookupNAT64. Tests set their own.
	lookup func(context.Context) (netip.Prefix, error)
	// egress is the server's, and on looks the prefix up on a pinned interface. Both nil without
	// routes, as on the hotspot.
	egress *egress
	on     func(ctx context.Context, index int) (netip.Prefix, error)
}

// clear forgets the prefix, once the route it was found on has ended. It waits for a lookup that's
// running, which that end calls off.
func (n *nat64) clear() {
	n.mu.Lock()
	defer n.mu.Unlock()
	n.found.Store(nil)
	n.expiry = time.Time{}
}

// standIn is the prefix when none can be looked up: the last one, or the well-known one.
func (n *nat64) standIn() netip.Prefix {
	if p := n.found.Load(); p != nil {
		return *p
	}
	return wellKnownNAT64
}

// prefix is the carrier's NAT64 prefix, looked up when there's none or it's old by now.
func (n *nat64) prefix(ctx context.Context, now func() time.Time) netip.Prefix {
	n.mu.Lock()
	defer n.mu.Unlock()
	if p := n.found.Load(); p != nil && now().Before(n.expiry) {
		return *p
	}
	route, err := n.egress.admit()
	if err != nil {
		return n.standIn()
	}
	lookup := n.lookup
	if lookup == nil {
		lookup = lookupNAT64
		if route.bound() != 0 {
			lookup = func(ctx context.Context) (netip.Prefix, error) { return n.on(ctx, route.index) }
		}
	}
	ctx, cancel := context.WithTimeout(ctx, nat64LookupTimeout)
	defer cancel()
	if route != nil {
		defer context.AfterFunc(route.ctx, cancel)()
	}
	p, err := lookup(ctx)
	if !n.egress.holds(route) {
		return n.standIn() // another way out by now, whose prefix this isn't
	}
	if err != nil {
		// A carrier's own prefix stays: a lookup fails on a weak link, and the well-known prefix may
		// not route there, which would break live traffic until the next lookup (#150).
		p = wellKnownNAT64
		if old := n.found.Load(); old != nil {
			p = *old
		}
		n.expiry = now().Add(nat64Retry)
	} else {
		n.expiry = now().Add(nat64Keep)
	}
	n.found.Store(&p)
	return p
}

// NAT64 is the prefix a connection through the NAT64 would use now, as text, for Swift's check of
// where the devices' traffic leaves (#277). It never waits. With no prefix yet, or an old one, it
// starts the lookup a connection would make: "" until the first one ends, and the last prefix while
// a later one runs, which is what stays in use when that fails too.
func (s *Server) NAT64() string {
	n := &s.nat64
	if n.mu.TryLock() { // held while a lookup runs
		fresh := n.found.Load() != nil && s.now().Before(n.expiry)
		n.mu.Unlock()
		if !fresh {
			s.mu.Lock()
			if !s.closed {
				s.looking.Add(1) // under s.mu, so it comes before Close's Wait or not at all
				go func() {
					defer s.looking.Done()
					n.prefix(s.ctx, s.now)
				}()
			}
			s.mu.Unlock()
		}
	}
	if p := n.found.Load(); p != nil {
		return p.String()
	}
	return ""
}

// lookupNAT64 finds the prefix the way RFC 7050 says: the carrier's DNS64 answers the IPv6 lookup
// of ipv4only.arpa with its two well-known IPv4 addresses inside the prefix.
func lookupNAT64(ctx context.Context) (netip.Prefix, error) {
	addrs, err := net.DefaultResolver.LookupNetIP(ctx, "ip6", "ipv4only.arpa")
	if err != nil {
		return netip.Prefix{}, err
	}
	if p, ok := nat64In(addrs); ok {
		return p, nil
	}
	return netip.Prefix{}, errors.New("ipv4only.arpa has no NAT64 prefix in its answer")
}

// nat64In picks the prefix out of the answer for ipv4only.arpa. Only a /96 is used, where the IPv4
// address is the last 32 bits. The shorter ones RFC 6052 allows are rare, and the well-known prefix
// stands in for them. An IPv4-mapped answer is no NAT64 at all: Go's lookup on Darwin asks for those
// too, and gets ::ffff:192.0.0.170 on a network with IPv4.
func nat64In(addrs []netip.Addr) (netip.Prefix, bool) {
	for _, a := range addrs {
		b := a.As16()
		if a.Is6() && !a.Is4In6() && b[12] == 192 && b[13] == 0 && b[14] == 0 && (b[15] == 170 || b[15] == 171) {
			return netip.PrefixFrom(a, 96).Masked(), true
		}
	}
	return netip.Prefix{}, false
}

// noRoute says a dial or send failed because the iPhone has no route there. Darwin says ENETUNREACH
// or EHOSTUNREACH depending on where it found out, and ENETDOWN when the interface is down.
func noRoute(err error) bool {
	return errors.Is(err, syscall.ENETUNREACH) || errors.Is(err, syscall.EHOSTUNREACH) ||
		errors.Is(err, syscall.ENETDOWN)
}

// viaNAT64 is where to reach an IPv4 address that had no route. ok is false for an IPv6 one.
func (s *Server) viaNAT64(ctx context.Context, dst netip.AddrPort) (via netip.AddrPort, ok bool) {
	if !dst.Addr().Is4() {
		return dst, false
	}
	p := s.nat64.prefix(ctx, s.now).Addr().As16()
	v4 := dst.Addr().As4()
	copy(p[12:], v4[:])
	return netip.AddrPortFrom(netip.AddrFrom16(p), dst.Port()), true
}

// fromNAT64 is the IPv4 address a reply through the NAT64 came from. Anything else stays as it is.
func (s *Server) fromNAT64(a netip.AddrPort) netip.AddrPort {
	p := s.nat64.found.Load()
	if p == nil || !p.Contains(a.Addr()) {
		return a
	}
	b := a.Addr().As16()
	return netip.AddrPortFrom(netip.AddrFrom4([4]byte(b[12:])), a.Port())
}

// behindNAT64 is dst, or the IPv4 address it reaches through the well-known NAT64 prefix or the
// carrier's.
func (s *Server) behindNAT64(dst netip.Addr) netip.Addr {
	a := dst.Unmap()
	if p := s.nat64.found.Load(); a.Is6() && (wellKnownNAT64.Contains(a) || p != nil && p.Contains(a)) {
		b := a.As16()
		a = netip.AddrFrom4([4]byte(b[12:]))
	}
	return a
}
