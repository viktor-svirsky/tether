package main

// SOCKS5 on the proxy's port (#263), for apps with a SOCKS5 setting, and the one way the proxy
// carries UDP: qBittorrent and other apps that send UDP ASSOCIATE themselves. System proxy settings
// send TCP only, so a browser gains nothing over the HTTP proxy. RFC 1928, without a login, as the
// HTTP proxy has none: only the hotspot's clients get in, see admit.
//
// The first byte says which: 5 is a SOCKS5 greeting, a capital starts an HTTP request, see sniff.
// CONNECT goes out as the HTTP proxy's CONNECT does, through dial and relay. UDP ASSOCIATE gives the
// client a socket of its own on the address it reached the proxy on, and each datagram it sends
// there goes out through a cone, as a tunnel device's does: one iPhone socket for the association,
// so a reply from anyone reaches it. IPv4 only, the client and the far ends both: an IPv4 far end
// still goes through the carrier's NAT64 when the iPhone has no IPv4 route. The association lasts
// while its control connection stays open, and ends when it does, or after udpIdle without a
// datagram from the client.

import (
	"bytes"
	"context"
	"errors"
	"io"
	"math/rand/v2"
	"net"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

const (
	socksVersion = 5

	socksConnect   = 1
	socksAssociate = 3

	socksIPv4 = 1
	socksName = 3
	socksIPv6 = 4

	// Reply codes, RFC 1928 section 6.
	socksOK                = 0
	socksFailed            = 1
	socksNotAllowed        = 2
	socksNetUnreachable    = 3
	socksHostUnreachable   = 4
	socksConnRefused       = 5
	socksCommandNotOK      = 7
	socksAddressTypeNotOK  = 8
	socksNoAcceptableLogin = 0xff

	// maxSocksUDP caps the proxy's UDP associations, for all its clients, and maxSocksUDPPerClient
	// one client's. Each holds two UDP sockets, about 140 KB with their buffers, so 9 MB at the cap,
	// plus up to socksQueueBytes waiting to be sent: 25 MB at the cap.
	maxSocksUDP          = 64
	maxSocksUDPPerClient = maxSocksUDP / 2
	// socksNames is how many looked-up names an association keeps, for socksNameFor each: a name
	// looked up for every datagram would be too slow for a game.
	socksNames   = 64
	socksNameFor = time.Minute
	// socksNameFailed is how long a name that found no IPv4 address is left alone, so a tracker's
	// datagrams to a name whose lookup fails don't each hold up the association's others.
	socksNameFailed = 5 * time.Second
	// socksQueueBytes caps the datagrams an association holds while the iPhone can't send them as
	// fast as the client sends, like a socket's buffer. Past it they're dropped, as UDP can be.
	socksQueueBytes = 256 << 10
)

// socksRequest is what a client asks for: CONNECT or UDP ASSOCIATE, and where.
type socksRequest struct {
	cmd  byte
	host string // an address, or a name
	port uint16
}

// errNotSocks is a greeting or request whose version isn't 5.
var errNotSocks = errors.New("not SOCKS5")

// readSocksGreeting reads a client's greeting, and says whether it offers no login, the one method
// the proxy takes.
func readSocksGreeting(r io.Reader) (bool, error) {
	var h [2]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return false, err
	}
	if h[0] != socksVersion {
		return false, errNotSocks
	}
	methods := make([]byte, h[1])
	if _, err := io.ReadFull(r, methods); err != nil {
		return false, err
	}
	return slices.Contains(methods, 0), nil
}

// readSocksRequest reads a request. rep is the reply for one the proxy can't take, an address type
// it doesn't know say, and 0 when it can. An error is a request that can't be read at all.
func readSocksRequest(r io.Reader) (req socksRequest, rep byte, err error) {
	var h [4]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return req, 0, err
	}
	if h[0] != socksVersion {
		return req, 0, errNotSocks
	}
	req.cmd = h[1]
	req.host, req.port, rep, err = readSocksAddr(r, h[3])
	return req, rep, err
}

// readSocksAddr reads an address of type atyp and its port. A name must be printable ASCII without
// brackets or a zone: a zoned address isn't one Tether checks, see proxyTarget.
func readSocksAddr(r io.Reader, atyp byte) (host string, port uint16, rep byte, err error) {
	var b []byte
	switch atyp {
	case socksIPv4:
		b = make([]byte, 4+2)
	case socksIPv6:
		b = make([]byte, 16+2)
	case socksName:
		var n [1]byte
		if _, err := io.ReadFull(r, n[:]); err != nil {
			return "", 0, 0, err
		}
		b = make([]byte, int(n[0])+2)
	default:
		return "", 0, socksAddressTypeNotOK, nil
	}
	if _, err := io.ReadFull(r, b); err != nil {
		return "", 0, 0, err
	}
	at := b[:len(b)-2]
	port = uint16(b[len(b)-2])<<8 | uint16(b[len(b)-1])
	switch atyp {
	case socksIPv4:
		host = netip.AddrFrom4([4]byte(at)).String()
	case socksIPv6:
		host = netip.AddrFrom16([16]byte(at)).String()
	default:
		if len(at) == 0 || slices.ContainsFunc(at, func(c byte) bool { return c <= ' ' || c > '~' || c == '[' || c == ']' || c == '%' }) {
			return "", 0, socksAddressTypeNotOK, nil
		}
		host = string(at)
	}
	return host, port, 0, nil
}

// socksReply is the reply rep, with bound as the address the proxy uses, 0.0.0.0:0 when invalid.
func socksReply(rep byte, bound netip.AddrPort) []byte {
	if !bound.Addr().Is4() {
		bound = netip.AddrPortFrom(netip.IPv4Unspecified(), 0)
	}
	return socksAddrAfter([]byte{socksVersion, rep, 0}, bound)
}

// socksAddrAfter appends an IPv4 address and its port, as a reply and a UDP header carry them.
func socksAddrAfter(b []byte, a netip.AddrPort) []byte {
	b = append(b, socksIPv4)
	b = append(b, a.Addr().AsSlice()...)
	return append(b, byte(a.Port()>>8), byte(a.Port()))
}

// parseSocksUDP reads the header a client puts on each datagram: where it goes, and the payload.
// False for a fragment, which the proxy drops as most servers do, and for a header it can't read.
func parseSocksUDP(b []byte) (host string, port uint16, payload []byte, ok bool) {
	if len(b) < 4 || b[2] != 0 {
		return "", 0, nil, false
	}
	r := bytes.NewReader(b[4:])
	host, port, rep, err := readSocksAddr(r, b[3])
	if err != nil || rep != 0 {
		return "", 0, nil, false
	}
	return host, port, b[len(b)-r.Len():], true
}

// socksReplyFor is the reply to a failed CONNECT, like statusFor.
func socksReplyFor(err error) byte {
	switch {
	case errors.Is(err, errRefused):
		return socksNotAllowed
	case errors.Is(err, syscall.ECONNREFUSED):
		return socksConnRefused
	case noRoute(err):
		return socksNetUnreachable
	}
	return socksHostUnreachable
}

// serveSocks takes a SOCKS5 client whose first byte, 5, sniff read already, within deadline for the
// greeting, the request and CONNECT's dial.
func (r *proxyRun) serveSocks(c *proxyConn, deadline time.Time) {
	refuse := func(rep byte) {
		c.Write(socksReply(rep, netip.AddrPort{}))
		c.Close()
	}
	noLogin, err := readSocksGreeting(io.MultiReader(bytes.NewReader([]byte{socksVersion}), c.Conn))
	if err != nil {
		c.Close()
		return
	}
	if !noLogin {
		c.Write([]byte{socksVersion, socksNoAcceptableLogin})
		c.Close()
		return
	}
	if _, err := c.Write([]byte{socksVersion, 0}); err != nil {
		c.Close()
		return
	}
	req, rep, err := readSocksRequest(c.Conn)
	switch {
	case err != nil:
		c.Close()
		return
	case rep != 0:
		refuse(rep)
		return
	case r.paused():
		refuse(socksNotAllowed)
		return
	}
	switch req.cmd {
	case socksConnect:
		if req.port == 0 {
			refuse(socksNotAllowed)
			return
		}
		// Tether's own answer for the connection check, as ServeHTTP gives it: nothing is dialed,
		// and nothing counts. Within the handshake time, and a pause resets it like any other.
		if req.host == routeAddr.Addr().String() && req.port == routeAddr.Port() {
			if _, err := c.Write(socksReply(socksOK, netip.AddrPort{})); err == nil && askedRoute(c.Conn) {
				writeRoute(c, "proxy")
			}
			c.Close()
			return
		}
		ctx, cancel := context.WithDeadline(r.ctx, deadline)
		out, err := r.dial(ctx, req.host, req.port, nil)
		cancel()
		if err != nil {
			refuse(socksReplyFor(err))
			return
		}
		if _, err := c.Write(socksReply(socksOK, netip.AddrPort{})); err != nil {
			c.Close()
			out.Close()
			return
		}
		c.SetDeadline(time.Time{}) // the handshake is over
		r.relay(c, c, out)
	case socksAssociate:
		r.associate(c, req.port)
	default:
		refuse(socksCommandNotOK)
	}
}

// socksAssoc is one UDP association: the client's socket on the hotspot side, and the cone that
// takes its datagrams out.
type socksAssoc struct {
	r       *proxyRun
	control *proxyConn
	relay   *net.UDPConn // where the client sends, on the address it reached the proxy on
	cone    *cone
	from    netip.Addr // the client, the control connection's source address
	ctx     context.Context
	cancel  context.CancelFunc
	once    sync.Once
	untrack func()

	mu     sync.Mutex
	client netip.AddrPort // the port its first datagram came from, which the rest must too
	served time.Time      // when the client was last marked served, see markServed
	names  map[string]socksNamed
}

// socksNamed is a name's IPv4 address, looked up for a datagram, and until when it's kept.
type socksNamed struct {
	addr  netip.Addr
	until time.Time
}

// associate answers UDP ASSOCIATE, and keeps the association until the control connection ends.
// Only on IPv4: on an IPv6 control connection the client gets "command not supported", and its
// CONNECT still works.
// port is where the client says it sends from, 0 when it doesn't know yet.
func (r *proxyRun) associate(c *proxyConn, port uint16) {
	local, _ := c.LocalAddr().(*net.TCPAddr)
	if local == nil || !local.AddrPort().Addr().Unmap().Is4() {
		c.Write(socksReply(socksCommandNotOK, netip.AddrPort{}))
		c.Close()
		return
	}
	a, rep := r.newAssoc(c, local.AddrPort().Addr().Unmap(), port)
	if a == nil {
		c.Write(socksReply(rep, netip.AddrPort{}))
		c.Close()
		return
	}
	bound := a.relay.LocalAddr().(*net.UDPAddr).AddrPort()
	if _, err := c.Write(socksReply(socksOK, netip.AddrPortFrom(bound.Addr().Unmap(), bound.Port()))); err != nil {
		a.Close()
		return
	}
	c.SetDeadline(time.Time{})
	read := make(chan struct{})
	go func() {
		defer close(read)
		a.fromClient()
	}()
	io.Copy(io.Discard, c.Conn) // until the client closes it, or pause, off, Close or the cone ending do
	a.Close()
	<-read
}

// newAssoc opens an association's sockets for client c on local, or says why it can't: paused or
// off, or past maxSocksUDP or the client's share of it.
func (r *proxyRun) newAssoc(c *proxyConn, local netip.Addr, port uint16) (*socksAssoc, byte) {
	s, p := r.s, r.p
	relay, err := net.ListenUDP("udp4", net.UDPAddrFromAddrPort(netip.AddrPortFrom(local, 0)))
	if err != nil {
		return nil, socksFailed
	}
	// IPv4 only, as a device's cone, see cone.conn.
	out, err := net.ListenUDP("udp4", nil)
	if err != nil {
		relay.Close()
		return nil, socksFailed
	}
	a := &socksAssoc{r: r, control: c, relay: relay, from: c.from, names: map[string]socksNamed{}}
	if port != 0 {
		a.client = netip.AddrPortFrom(c.from, port)
	}
	a.ctx, a.cancel = context.WithCancel(r.ctx)
	k := &cone{conn: out, out: make(chan outgoing, 256), done: make(chan struct{}), lock: &s.mu, deliver: a.deliver, maxQueued: socksQueueBytes}
	k.last.Store(s.now().UnixNano())
	a.cone = k
	s.mu.Lock()
	var rep byte
	switch {
	case r.stopped || s.closed || p.paused:
		rep = socksNotAllowed
	case len(p.assocs) >= p.maxAssocs || p.assocsBy[a.from] >= p.maxAssocsPerClient:
		rep = socksFailed
	}
	if rep != 0 {
		s.mu.Unlock()
		a.cancel()
		relay.Close()
		out.Close()
		return nil, rep
	}
	k.traffic = &p.counts
	p.assocs[a] = struct{}{}
	p.assocsBy[a.from]++
	a.untrack = s.trackLocked(proxyFlows, netip.Addr{}, a)
	s.conesRunning.Add(2) // under s.mu, so it comes before Close's Wait or not at all
	s.mu.Unlock()
	go func() { defer s.conesRunning.Done(); s.send(k) }()
	go func() {
		defer s.conesRunning.Done()
		s.receive(k) // until udpIdle passes without a datagram, or the cone closes
		a.Close()
	}()
	return a, 0
}

// Close ends the association: its sockets, its place under the caps, then its control connection.
func (a *socksAssoc) Close() error {
	a.once.Do(func() {
		a.cancel()
		a.relay.Close()
		a.cone.Close()
		a.untrack()
		s := a.r.s
		s.mu.Lock()
		delete(s.proxy.assocs, a)
		release(s.proxy.assocsBy, a.from)
		s.mu.Unlock()
		// Last, so a client that sees it end and asks again doesn't find this one still counted (#393).
		a.control.Close()
	})
	return nil
}

// admits says whether a datagram from from is the client's: its address, and the port its request
// named, or else the one its first datagram came from. Anyone who knows the socket could send to it otherwise (RFC 1928 section 7).
func (a *socksAssoc) admits(from netip.AddrPort) bool {
	if from.Addr() != a.from {
		return false
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	if !a.client.IsValid() {
		a.client = from
	}
	return from == a.client
}

// fromClient takes the client's datagrams out through the cone until the association ends. One
// for a destination a tunnel device couldn't reach is dropped, see leaves, and so is one that
// isn't IPv4 or whose name has no IPv4 address.
func (a *socksAssoc) fromClient() {
	s := a.r.s
	buf := make([]byte, 65535)
	for {
		n, from, err := a.relay.ReadFromUDPAddrPort(buf)
		if err != nil {
			a.Close()
			return
		}
		if !a.admits(netip.AddrPortFrom(from.Addr().Unmap(), from.Port())) {
			continue
		}
		host, port, payload, ok := parseSocksUDP(buf[:n])
		if !ok || port == 0 {
			continue
		}
		dst, ok := a.target(host)
		if !ok || !s.leaves(dst) {
			continue
		}
		size := int64(len(payload))
		if a.cone.queued.Add(size) > socksQueueBytes {
			a.cone.queued.Add(-size) // full, which is what a slow link does to UDP anyway
			continue
		}
		select {
		case a.cone.out <- outgoing{netip.AddrPortFrom(dst, port), bytes.Clone(payload)}:
		default:
			a.cone.queued.Add(-size)
		}
	}
}

// target is host's IPv4 address: the address itself, or a name's first IPv4 one, looked up through
// Tether's DNS as CONNECT's are and kept for socksNameFor. The association's own datagrams wait for
// the lookup, no one else's.
func (a *socksAssoc) target(host string) (netip.Addr, bool) {
	if addr, err := netip.ParseAddr(host); err == nil {
		addr = addr.Unmap()
		return addr, addr.Is4()
	}
	s := a.r.s
	a.mu.Lock()
	named, ok := a.names[host]
	a.mu.Unlock()
	if ok && s.now().Before(named.until) {
		return named.addr, named.addr.IsValid()
	}
	if !s.takeSocksLookup() {
		return netip.Addr{}, false
	}
	ctx, cancel := context.WithTimeout(a.ctx, a.r.handshake)
	addr, err := a.r.lookup4(ctx, host, s.releaseSocksLookup)
	cancel()
	now := s.now() // the lookup may have taken a while
	named = socksNamed{addr, now.Add(socksNameFor)}
	if err != nil {
		named = socksNamed{until: now.Add(socksNameFailed)}
	}
	a.mu.Lock()
	if len(a.names) >= socksNames {
		clear(a.names)
	}
	a.names[host] = named
	a.mu.Unlock()
	return named.addr, named.addr.IsValid()
}

// lookup4 is a name's first IPv4 address, as lookup finds it, but with Tether's DNS asked for A
// only: one lookup slot, and no AAAA left running after it. ended runs once the lookup itself is
// over, which with Tether's DNS can be after ctx ended, see resolveCtx.
func (r *proxyRun) lookup4(ctx context.Context, host string, ended func()) (netip.Addr, error) {
	var addrs []netip.Addr
	if r.s.upstream.Load().set() {
		name, err := dnsmessage.NewName(strings.TrimSuffix(host, ".") + ".")
		if err != nil {
			ended()
			return netip.Addr{}, err
		}
		b := dnsmessage.NewBuilder(nil, dnsmessage.Header{ID: uint16(rand.Uint32()), RecursionDesired: true})
		b.StartQuestions()
		if err := b.Question(dnsmessage.Question{Name: name, Type: dnsmessage.TypeA, Class: dnsmessage.ClassINET}); err != nil {
			ended()
			return netip.Addr{}, err
		}
		q, err := b.Finish()
		if err != nil {
			ended()
			return netip.Addr{}, err
		}
		m, err := r.s.resolveCtx(ctx, q, ended)
		if err != nil {
			return netip.Addr{}, err
		}
		addrs = addressesIn(m)
	} else {
		var err error
		addrs, err = r.lookup(ctx, host) // the iPhone's resolver ends with ctx
		ended()
		if err != nil {
			return netip.Addr{}, err
		}
	}
	for _, a := range addrs {
		if a = a.Unmap(); a.Is4() {
			return a, nil
		}
	}
	return netip.Addr{}, errors.New("no IPv4 address")
}

// takeSocksLookup counts a lookup for a datagram, which gets half the proxy's maxLookups at most,
// so UDP can't hold up CONNECT's and plain requests' lookups.
func (s *Server) takeSocksLookup() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.proxy.socksLookups >= max(1, s.proxy.maxLookups/2) {
		return false
	}
	s.proxy.socksLookups++
	return true
}

func (s *Server) releaseSocksLookup() {
	s.mu.Lock()
	s.proxy.socksLookups--
	s.mu.Unlock()
}

// deliver hands a reply from src to the client, behind the header that says where it came from,
// and marks the client served, at most every servedEvery.
func (a *socksAssoc) deliver(src netip.AddrPort, payload []byte) {
	s := a.r.s
	now := s.now()
	a.mu.Lock()
	client := a.client
	if !client.IsValid() { // a reply before the client sent anything, which can't be its
		a.mu.Unlock()
		return
	}
	mark := a.served.IsZero() || now.Sub(a.served) >= servedEvery
	if mark {
		a.served = now
	}
	a.mu.Unlock()
	a.relay.WriteToUDPAddrPort(append(socksAddrAfter([]byte{0, 0, 0}, src), payload...), client)
	if mark {
		s.markServed(a.from)
	}
}
