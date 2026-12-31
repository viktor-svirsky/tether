package main

// Where the server's own connections to the internet go, in Wi-Fi mode: the iPhone's own route, one
// interface's (cellular, while the devices are on Wi-Fi, #507), or nowhere. Swift decides, from the
// networks and the VPN it sees, and this only holds to it. A decision runs out unless renewed, like
// the permission for the Wi-Fi network (see wifi.go): past it nothing goes out until the next one.
//
// Everything that goes out is made on the route in force: TCP, both UDP sockets of a port, lookups,
// DoH and ping. A change of route ends all of it, and nothing new is made until that's done. What
// goes to the devices, the WireGuard socket and the pings of them, stays on the Wi-Fi.
//
// Pinned, a socket is bound to the interface before it sends (IP_BOUND_IF), and one that can't be
// isn't used: nothing falls back to the iPhone's own route. That goes around a VPN, so Swift pins
// only when it sees none.

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strconv"
	"sync"
	"syscall"
	"time"
)

type egressMode string

const (
	// egressOff is the iPhone's own route with no deadline: the setting is off, and it's as if
	// there were no decisions at all.
	egressOff     egressMode = "off"
	egressFollow  egressMode = "follow"
	egressPin     egressMode = "pin"
	egressBlocked egressMode = "blocked"
)

// egressDecision is one of Swift's decisions, see configEgress. The zero one is none.
type egressDecision struct {
	// run is Swift's number for this run of the server, so a decision meant for the one before,
	// on another network say, is refused. generation grows with each one.
	run, generation uint64
	mode            egressMode
	index           int // the interface, for a pin
	// until is when it runs out, on the permission's clock, see wifiPolicy.
	until time.Duration
}

func (d egressDecision) check(now time.Duration) error {
	switch d.mode {
	case egressOff, egressFollow, egressPin, egressBlocked:
	default:
		return fmt.Errorf("no such route: %q", d.mode)
	}
	switch {
	case d.run == 0 || d.generation == 0:
		return errors.New("a route needs its run and generation")
	case d.mode == egressPin && d.index <= 0:
		return errors.New("no interface to pin to")
	case d.mode != egressOff && d.until <= now:
		return errors.New("that decision ran out")
	}
	return nil
}

// way is what the decision means for a socket: which interface, or none at all.
func (d egressDecision) way() (index int, blocked bool) {
	if d.mode == egressPin {
		index = d.index
	}
	return index, d.mode == egressBlocked
}

var errNoEgress = errors.New("nothing goes out until the app says which way")

// egressRoute is one way out, from the decision that changed it to the next that does.
type egressRoute struct {
	index   int  // the interface its sockets are bound to, 0 for the iPhone's own route
	blocked bool // nothing goes out
	ctx     context.Context
	cancel  context.CancelFunc
	// open is what ends with the route besides the devices' flows: every TCP connection made by it, and
	// the ping socket. dials are its TCP dials and lookups for them not done yet. Both under egress.mu.
	open  map[*closer]struct{}
	dials sync.WaitGroup
}

// bound is the interface r's sockets are bound to, 0 for none, also without a route.
func (r *egressRoute) bound() int {
	if r == nil {
		return 0
	}
	return r.index
}

type routeKey struct{}

// egress holds the route in force. Nil for a server started with no decision, which is every one
// on the hotspot: its methods then say yes to everything, and no later decision is taken.
type egress struct {
	awake func() time.Duration
	run   uint64
	ctx   context.Context
	// applying makes one change of route at a time.
	applying sync.Mutex

	// mu guards the fields below. Nothing is called with it held that takes another lock.
	mu      sync.Mutex
	current *egressRoute
	// shut while a change of route ends what the old one holds.
	shut bool
	last egressDecision
	// changed is closed, and replaced, when a new route is in.
	changed chan struct{}
	stop    func() bool // the timer for the deadline
}

func newEgress(ctx context.Context, awake func() time.Duration, d egressDecision) *egress {
	e := &egress{awake: awake, run: d.run, ctx: ctx, last: d, changed: make(chan struct{})}
	e.openLocked(d.way())
	return e
}

func (e *egress) openLocked(index int, blocked bool) {
	r := &egressRoute{index: index, blocked: blocked, open: map[*closer]struct{}{}}
	r.ctx, r.cancel = context.WithCancel(e.ctx)
	e.current, e.shut = r, false
}

// ranOutLocked says the last decision is past its deadline.
func (e *egress) ranOutLocked() bool { return e.last.mode != egressOff && e.awake() >= e.last.until }

func (e *egress) holdsLocked(r *egressRoute) bool {
	return r == e.current && !e.shut && !r.blocked && !e.ranOutLocked()
}

// holds says what's made on r may still send: r is the route, and its decision hasn't run out.
func (e *egress) holds(r *egressRoute) bool {
	if e == nil {
		return true
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.holdsLocked(r)
}

// now is the route in force, whether or not anything may go out on it.
func (e *egress) now() *egressRoute {
	if e == nil {
		return nil
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.current
}

// admit is the route to make something new on, or errNoEgress.
func (e *egress) admit() (*egressRoute, error) {
	if e == nil {
		return nil, nil
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if !e.holdsLocked(e.current) {
		return nil, errNoEgress
	}
	return e.current, nil
}

// keep has c closed when r ends, until forget. One that's over already closes it at once.
func (e *egress) keep(r *egressRoute, c *closer) (forget func(), ok bool) {
	if e == nil {
		return func() {}, true
	}
	e.mu.Lock()
	if !e.holdsLocked(r) {
		e.mu.Unlock()
		c.Close()
		return func() {}, false
	}
	r.open[c] = struct{}{}
	e.mu.Unlock()
	return func() {
		e.mu.Lock()
		defer e.mu.Unlock()
		delete(r.open, c)
	}, true
}

// dialing counts a dial on r, which a change of route waits for.
func (e *egress) dialing(r *egressRoute) (done func(), err error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if !e.holdsLocked(r) {
		return nil, errNoEgress
	}
	r.dials.Add(1) // under mu and not shut, so it comes before the change's Wait or not at all
	return r.dials.Done, nil
}

// change is closed once another route is in. Nil, so never, without routes.
func (e *egress) change() <-chan struct{} {
	if e == nil {
		return nil
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.changed
}

func (e *egress) stopTimer() {
	if e == nil {
		return
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.stop != nil {
		e.stop()
	}
}

// SetEgress goes by d from now on. A renewal of the route in force only moves its deadline. Another
// route ends all that went out on the old one before this returns.
func (s *Server) SetEgress(d egressDecision) error {
	e := s.egress
	if e == nil {
		return errors.New("this server takes no route")
	}
	e.applying.Lock()
	defer e.applying.Unlock()
	if d.run != e.run {
		return errors.New("a route for another run of the server")
	}
	if err := d.check(e.awake()); err != nil {
		return err
	}
	index, blocked := d.way()
	e.mu.Lock()
	// A number used again is the same decision renewed, or it's stale.
	lastIndex, _ := e.last.way()
	if d.generation < e.last.generation || d.generation == e.last.generation && (d.mode != e.last.mode || index != lastIndex) {
		e.mu.Unlock()
		return errors.New("a route older than the one in force")
	}
	old := e.current
	// One that ran out stays ended, also with nothing having noticed yet: what was open may have
	// been cut off meanwhile.
	same := !e.ranOutLocked() && old.index == index && old.blocked == blocked
	if same {
		e.last = d
		s.armEgressLocked()
		e.mu.Unlock()
		return nil
	}
	e.shut = true
	e.mu.Unlock()
	s.endRoute(old)
	e.mu.Lock()
	defer e.mu.Unlock()
	e.last = d
	e.openLocked(index, blocked)
	s.armEgressLocked()
	close(e.changed)
	e.changed = make(chan struct{})
	return nil
}

// armEgressLocked has expireEgress look when the decision runs out. Runs with egress.mu held.
func (s *Server) armEgressLocked() {
	e := s.egress
	if e.stop != nil {
		e.stop()
		e.stop = nil
	}
	if e.last.mode != egressOff && !e.current.blocked {
		e.stop = s.after(max(e.last.until-e.awake(), time.Millisecond), s.expireEgress)
	}
}

// expireEgress ends what goes out once the decision has run out, so nothing waits on it, and the
// kernel sends no more of it. A timer calls it, and the refresher too: a timer doesn't count the
// time the iPhone slept.
func (s *Server) expireEgress() {
	e := s.egress
	if e == nil {
		return
	}
	e.applying.Lock()
	defer e.applying.Unlock()
	e.mu.Lock()
	old := e.current
	if old.blocked || !e.ranOutLocked() {
		s.armEgressLocked()
		e.mu.Unlock()
		return
	}
	e.shut = true
	e.mu.Unlock()
	s.endRoute(old)
	e.mu.Lock()
	defer e.mu.Unlock()
	e.openLocked(0, true)
	close(e.changed)
	e.changed = make(chan struct{})
}

// endRoute ends all that went out on old, with the gate shut. Nothing here runs with s.mu held while
// it closes.
func (s *Server) endRoute(old *egressRoute) {
	old.cancel() // its dials and lookups of names
	for _, c := range s.openFlows() {
		c.Close() // TCP is reset, UDP ports and lookups are closed
	}
	s.egress.mu.Lock()
	open := old.open
	old.open = map[*closer]struct{}{}
	s.egress.mu.Unlock()
	for c := range open {
		c.Close()
	}
	s.retireDoH()
	s.mu.Lock()
	for device, c := range s.cones {
		if c.route == old {
			delete(s.cones, device) // closed above: a packet from here on gets a new one
		}
	}
	s.mu.Unlock()
	s.pings.forget()
	s.nat64.clear() // a prefix is one network's
	// A dial can be past its look at its context, about to send its SYN, see holdDial.
	dialed := make(chan struct{})
	go func() { old.dials.Wait(); close(dialed) }()
	select {
	case <-dialed:
	case <-time.After(dialWaitMax):
	}
}

// listenUDP opens a socket that sends by r, an IPv4 one for "udp4".
func (s *Server) listenUDP(r *egressRoute, network string) (*net.UDPConn, error) {
	if !s.egress.holds(r) {
		return nil, errNoEgress
	}
	if r.bound() == 0 {
		return net.ListenUDP(network, nil)
	}
	lc := net.ListenConfig{Control: func(network, _ string, c syscall.RawConn) error { return boundTo(network, c, r.index) }}
	pc, err := lc.ListenPacket(r.ctx, network, "")
	if err != nil {
		return nil, err
	}
	return pc.(*net.UDPConn), nil
}

// pinDial is a TCP socket's last step before it connects, see control: the route in ctx, which
// dialRoute puts there.
func (s *Server) pinDial(ctx context.Context, network string, c syscall.RawConn) error {
	if s.egress == nil {
		return nil
	}
	r, _ := ctx.Value(routeKey{}).(*egressRoute)
	if !s.egress.holds(r) { // nor does a dial that forgot its route
		return errNoEgress
	}
	if r.index == 0 {
		return nil
	}
	return boundTo(network, c, r.index)
}

// dialRoute is one TCP connection by r. A change of route ends the dial, waits for it, and resets
// what it made too late.
func (s *Server) dialRoute(ctx context.Context, r *egressRoute, network, address string) (net.Conn, error) {
	if s.egress == nil {
		return s.dial(ctx, network, address)
	}
	done, err := s.egress.dialing(r)
	if err != nil {
		return nil, err
	}
	defer done()
	ctx, cancel := context.WithCancel(context.WithValue(ctx, routeKey{}, r))
	defer cancel()
	defer context.AfterFunc(r.ctx, cancel)()
	conn, err := s.dial(ctx, network, address)
	if err != nil {
		return nil, err
	}
	return s.onRoute(conn, r) // before done, so a change finds either the dial or the connection
}

// onRoute is conn, made by r: reset when r ends, and taking no writes once it may send no more.
func (s *Server) onRoute(conn net.Conn, r *egressRoute) (net.Conn, error) {
	forget, ok := s.egress.keep(r, &closer{func() { resetTCP(conn) }})
	if !ok {
		return nil, errNoEgress
	}
	return &routeConn{conn, s.egress, r, forget}, nil
}

type routeConn struct {
	net.Conn
	egress *egress
	route  *egressRoute
	forget func()
}

func (c *routeConn) Write(b []byte) (int, error) {
	if !c.egress.holds(c.route) {
		return 0, errNoEgress
	}
	return c.Conn.Write(b)
}

// Close forgets the connection only once it's closed, so a change of route never misses an open one.
func (c *routeConn) Close() error {
	defer c.forget()
	return c.Conn.Close()
}

func (c *routeConn) CloseWrite() error {
	if w, ok := c.Conn.(interface{ CloseWrite() error }); ok {
		return w.CloseWrite()
	}
	return nil
}

// tcpOf is the TCP connection c is, or wraps for its route.
func tcpOf(c net.Conn) (*net.TCPConn, bool) {
	if r, ok := c.(*routeConn); ok {
		c = r.Conn
	}
	t, ok := c.(*net.TCPConn)
	return t, ok
}

// dohAttempt is how long one of a name's addresses is tried while there's another to try.
const dohAttempt = 2 * time.Second

// dialDoH makes DoH's connection by r. Following the iPhone's route, the system finds the server's
// name, as always. Pinned, its own resolver would ask wherever its route leads, over the Wi-Fi, so
// the name is asked on the interface (see scoped.go) and the addresses tried in turn. TLS still goes
// by the name, from the URL.
func (s *Server) dialDoH(ctx context.Context, r *egressRoute, network, address string) (net.Conn, error) {
	if r.bound() == 0 {
		return s.dialRoute(ctx, r, network, address)
	}
	host, service, err := net.SplitHostPort(address)
	if err != nil {
		return nil, err
	}
	port, err := strconv.ParseUint(service, 10, 16)
	if err != nil {
		return nil, err
	}
	var addrs []netip.Addr
	if a, err := netip.ParseAddr(host); err == nil {
		addrs = []netip.Addr{a}
	} else {
		done, err := s.egress.dialing(r) // a change of route waits for the lookup too
		if err != nil {
			return nil, err
		}
		looking, cancel := context.WithTimeout(ctx, lookupTimeout)
		stop := context.AfterFunc(r.ctx, cancel)
		addrs, err = s.resolveScoped(looking, r.index, "ip", host)
		stop()
		cancel()
		done()
		if err != nil {
			return nil, err
		}
	}
	err = errors.New("the DoH server's name has no address")
	for i, a := range addrs {
		try, cancel := context.WithCancel(ctx)
		if i < len(addrs)-1 {
			try, cancel = context.WithTimeout(ctx, dohAttempt)
		}
		to := netip.AddrPortFrom(a.Unmap(), uint16(port))
		var conn net.Conn
		conn, err = s.dialRoute(try, r, network, to.String())
		if noRoute(err) {
			if via, ok := s.viaNAT64(s.ctx, to); ok {
				conn, err = s.dialRoute(try, r, network, via.String())
			}
		}
		cancel()
		if err == nil || ctx.Err() != nil {
			return conn, err
		}
	}
	return nil, err
}

// lookupNAT64On is lookupNAT64 asking on the interface index alone. IPv6 only: the name has IPv4
// addresses everywhere, and their answer would cut a slower one with the prefix off.
func (s *Server) lookupNAT64On(ctx context.Context, index int) (netip.Prefix, error) {
	addrs, err := s.resolveScoped(ctx, index, "ip6", "ipv4only.arpa")
	if err != nil {
		return netip.Prefix{}, err
	}
	if p, ok := nat64In(addrs); ok {
		return p, nil
	}
	return netip.Prefix{}, errors.New("ipv4only.arpa has no NAT64 prefix in its answer")
}
