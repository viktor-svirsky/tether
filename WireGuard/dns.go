package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"mime"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"slices"
	"strings"
	"sync"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// DNS on 10.7.0.1 (#100, #121). Every device's config names 10.7.0.1 as its DNS server, and Tether
// answers there as a forwarding resolver. Each lookup, over UDP or TCP, is asked of the upstream Swift
// set at that moment, so a change of the setting reaches a device's next lookup, on a TCP connection
// already open too. The upstream is:
//
//   - A DoH server (RFC 8484), like a Control D profile's https://dns.controld.com/<id>. Tether
//     asks over HTTPS. The server knows the profile by the URL, so the iPhone's carrier address,
//     shared and changing, doesn't matter, as it does for Control D's plain resolvers, which answer
//     only addresses the user authorized.
//   - One or two plain servers, asked from the iPhone the way a device's own UDP and TCP leave it,
//     through the carrier's NAT64 when the iPhone has no IPv4 route (see nat64.go). The first is
//     asked first, and the second only when the first stays silent for plainTimeout or refuses a
//     TCP connection, so a second server is a backup and sees nothing while the first answers
//     (#123). Over UDP a server that's down is only silent: nothing tells an unconnected socket.
//     A lookup over TCP is asked over TCP, so an answer a server cut for UDP reaches the device
//     whole.
//
// Any answer ends a lookup, an error like REFUSED too: the server answered, and the next one isn't
// asked. When the upstream doesn't answer, the device gets SERVFAIL, and a query no server could
// read gets FORMERR without asking one, so it doesn't wait out its own
// timeouts. With no upstream, 10.7.0.1 stays inside like every tunnel address.
//
// A lookup ends when its device or the proxy is paused or removed, as their connections do, and
// asks no server from then on: with Only share through a VPN, the pause comes when the VPN drops,
// and a backup query or a second DoH request sent after it would leave without the VPN (#277).

var dnsAddr = netip.MustParseAddrPort("10.7.0.1:53")

const (
	// lookupTimeout is how long a lookup waits for its upstream before the device gets SERVFAIL:
	// a DoH server's second try included, or a plain server's backup. A device's resolver asks
	// again after about a second, and glibc's waits 5 s for each try. A cold cache can take
	// seconds, so one plain server alone has all of it too.
	lookupTimeout = 5 * time.Second
	// plainTimeout is how long a plain server has to answer before the next one is asked too. A
	// resolver answers from its cache in milliseconds, and most names it must look up in well under
	// a second, so one silent for 2 s is most likely down. The first server's late answer is still
	// taken while the second is asked.
	plainTimeout = 2 * time.Second
	// maxLookups caps a device's UDP lookups waiting for an answer. A page load asks for dozens of
	// names at once, and a resolver asks again when an answer is slow, so a slow server doubles
	// them. Each is a few goroutines and a request, or a socket a server and a buffer of up to
	// udpMax, a few KB.
	maxLookups = 128
	// dnsMessageMax is the biggest DNS message: TCP's length prefix is 2 bytes.
	dnsMessageMax = 0xffff
	// dnsHeaderLen is a DNS message's fixed header. Anything shorter isn't a lookup.
	dnsHeaderLen = 12
	// udpMax is the biggest UDP answer a device gets, whatever size its query offers. Bigger ones
	// are cut, and the device asks over TCP. Resolvers offer 1232 or 4096, and a lookup holds a
	// buffer of this size while it waits.
	udpMax = 4096
)

// dnsUpstream is where lookups to 10.7.0.1 go: doh when it's set, otherwise udp.
type dnsUpstream struct {
	doh string
	udp []netip.AddrPort // one or two, port 53, the first one first
}

// set says whether lookups go anywhere. Without an upstream, 10.7.0.1 stays inside.
func (u *dnsUpstream) set() bool { return u != nil && (u.doh != "" || len(u.udp) > 0) }

// SetDNS sets where lookups to 10.7.0.1 go from now on. Nil keeps them inside.
func (s *Server) SetDNS(u *dnsUpstream) { s.upstream.Store(u) }

// resolve answers one query a device sent to 10.7.0.1, over UDP or TCP, from the upstream set now:
// the upstream's answer, SERVFAIL when it gave none, or FORMERR at once for questions that can't be
// read. Nil when there's nothing to answer: no upstream, a message that isn't a query, a lookup
// whose ctx ended (its device paused, or the server closing), or a SERVFAIL too big to send, see
// servfail. ctx comes from s.ctx.
func (s *Server) resolve(ctx context.Context, query []byte, overTCP bool) []byte {
	if len(query) < dnsHeaderLen || query[2]&0x80 != 0 { // QR: an answer, not a query
		return nil
	}
	u := s.upstream.Load()
	if !u.set() {
		return nil
	}
	if _, err := questionsOf(query); err != nil {
		return formerr(query) // no server could answer it either
	}
	var answer []byte
	var err error
	if u.doh != "" {
		answer, err = s.doh(ctx, u.doh, query)
		s.dnsResult(ctx, "DNS over HTTPS", err)
	} else {
		answer, err = s.askPlain(ctx, u.udp, query, overTCP)
		s.dnsResult(ctx, "DNS", err)
	}
	switch {
	case err == nil:
		return answer
	case ctx.Err() != nil:
		return nil
	default:
		return servfail(query)
	}
}

// lookup answers a device's UDP lookup to 10.7.0.1, on a goroutine of its own, so handleUDP never
// waits. A paused or removed device, one at maxLookups and a closing server get nothing, and the
// device's resolver asks again.
func (s *Server) lookup(device netip.AddrPort, query []byte) {
	if len(query) < dnsHeaderLen {
		return
	}
	s.mu.Lock()
	owner := s.ownerLocked(device.Addr())
	if !owner.IsValid() || s.closed || s.lookups[owner] >= s.maxLookups {
		s.mu.Unlock()
		return
	}
	s.lookups[owner]++
	if device.Addr() != owner {
		s.routed = true // a client's lookup through the router, as a cone marks its flows
	}
	key := s.keys[owner]
	counts := s.trafficOfLocked(owner)
	// Kept with the device's connections, so pausing or removing it ends the lookup too.
	ctx, end := newHeld(s.ctx)
	untrack := s.trackLocked(owner, netip.Addr{}, end)
	s.looking.Add(1) // under s.mu, so it comes before Close's Wait or not at all
	s.mu.Unlock()
	go func() {
		defer s.looking.Done()
		defer end.done()
		defer untrack()
		defer func() {
			s.mu.Lock()
			release(s.lookups, owner)
			s.mu.Unlock()
		}()
		s.count(counts, true, len(query))
		answer := s.resolve(ctx, query, false)
		if answer == nil {
			return
		}
		answer = fitUDP(query, answer)
		if answer == nil {
			return
		}
		packets := replyPackets(dnsAddr, device, answer, s.nextID())
		s.mu.Lock()
		defer s.mu.Unlock()
		// The device may have been paused or removed while the server answered, and its address
		// may be another device's now, which the key tells apart.
		if s.closed || s.ownerLocked(device.Addr()) != owner || s.keys[owner] != key {
			return
		}
		s.count(counts, false, len(answer))
		for _, p := range packets {
			s.tun.inject(p)
		}
	}()
}

// dnsResult logs the first failure of a run of them, and the first answer after it. A slow or
// wrong server fails every lookup of a page load, and a device may send anything to 10.7.0.1, so a
// line each would fill the log. Lookups ended by Close or a pause aren't failures. via says which
// kind of upstream it was.
func (s *Server) dnsResult(ctx context.Context, via string, err error) {
	switch {
	case err == nil:
		if s.dnsFailing.Swap(false) {
			s.notice("%s answers again", via)
		}
	case ctx.Err() != nil:
	case !s.dnsFailing.Swap(true):
		s.notice("%s: %v", via, err)
	}
}

// askPlain asks the plain servers, the first one first. The next one is asked only once those before
// it failed (a refused TCP connection, or a send that can't leave) or stayed silent for plainTimeout,
// and a late answer from one asked before still counts. The lookup gets lookupTimeout, or
// plainTimeout for each server when that's longer. The first answer to the query is the answer,
// whatever its RCODE: the server answered.
//
// Neither clock runs while an ask looks up the carrier's NAT64 prefix (see nat64.go), which takes
// up to 2 s once in a while on an IPv6-only carrier: the query hasn't left yet, and the backup would
// get it.
func (s *Server) askPlain(ctx context.Context, servers []netip.AddrPort, query []byte, overTCP bool) ([]byte, error) {
	ctx, cancel := context.WithCancel(ctx)
	var wg sync.WaitGroup
	defer wg.Wait() // runs after cancel, which ends every ask at once
	defer cancel()
	ask := s.askUDP
	if overTCP {
		ask = s.askTCP
	}
	type result struct {
		answer []byte
		err    error
	}
	type held struct {
		server int
		held   bool
	}
	results := make(chan result, len(servers))
	holds := make(chan held, 2*len(servers))
	asked, failed := 0, 0
	askNext := func() {
		i := asked
		asked++
		wg.Go(func() {
			answer, err := ask(ctx, servers[i], query, func(h bool) { holds <- held{i, h} })
			results <- result{answer, err}
		})
	}
	budget := max(s.lookupTimeout, time.Duration(len(servers))*s.plainTimeout)
	deadline := time.NewTimer(budget)
	defer deadline.Stop()
	askNext()
	next := time.NewTimer(s.plainTimeout)
	defer next.Stop()
	for {
		select {
		case r := <-results:
			if r.err == nil {
				return r.answer, nil
			}
			if failed++; failed < asked {
				continue // one asked before may still answer
			}
			if asked == len(servers) {
				return nil, noAnswer(servers)
			}
		case h := <-holds:
			// The clocks start again from the top once the query has left. A lookup of the prefix
			// is rare, so a few seconds more for that lookup are fine.
			if h.held {
				deadline.Stop()
			} else {
				deadline.Reset(budget)
			}
			if h.server == asked-1 {
				if h.held {
					next.Stop()
				} else {
					next.Reset(s.plainTimeout)
				}
			}
			continue
		case <-next.C:
			if asked == len(servers) {
				continue // the last one has until the deadline
			}
		case <-deadline.C:
			return nil, noAnswer(servers)
		case <-ctx.Done():
			return nil, noAnswer(servers)
		}
		if ctx.Err() != nil {
			return nil, noAnswer(servers) // ended as the timer ran out: the next one isn't asked
		}
		askNext()
		next.Reset(s.plainTimeout)
	}
}

// newHeld is the ctx of one task that goes out for a device or the proxy (a lookup, a dial), and
// what a pause or removal of that device or the proxy closes, see trackLocked. Closing it also
// closes the sockets the task holds (see hold) and waits for its dials (see holdDial) before it
// returns, and the close of a socket waits for a send already on it. So a query or SYN that hadn't
// left when the pause came doesn't leave after the pause returns (#277, #336): looking at ctx
// before sending isn't enough, since the pause can come between the look and the send. A task
// that ends on its own calls done instead.
func newHeld(parent context.Context) (context.Context, *held) {
	ctx, cancel := context.WithCancel(parent)
	h := &held{cancel: cancel, open: map[io.Closer]struct{}{}}
	return context.WithValue(ctx, heldKey{}, h), h
}

type heldKey struct{}

// held are the sockets and dials one task goes out through, see newHeld.
type held struct {
	cancel context.CancelFunc
	mu     sync.Mutex
	open   map[io.Closer]struct{} // nil once the task has ended
	closed bool                   // ended by Close, not done
	// keeps has the connections dialed for the task held until it ends, see ownConn. Only for a
	// task that shares none, so not for a device's lookup: its DoH connection is the pool's.
	keeps bool
}

// ownConn is a connection of a task that keeps its own. Closing it resets it, so the kernel sends
// nothing more of it either, and returns only once it's closed, also when another call is at it: the
// net package's Close doesn't wait then for a write still going.
type ownConn struct {
	net.Conn
	close func()
}

func newOwnConn(conn net.Conn) *ownConn {
	return &ownConn{conn, sync.OnceFunc(func() { resetTCP(conn) })}
}

func (c *ownConn) Close() error { c.close(); return nil }

// ownDoH are the DoH clients of a task that shares no connection, in its ctx.
type ownDoH struct{ client, spare *http.Client }

type ownDoHKey struct{}

// Close ends the task for a pause or removal, and what it holds with it.
func (h *held) Close() error {
	// What it holds is taken before the task is cancelled: cancelled first, the task could end and
	// call done in between, which lets go of a pool dial that this Close then wouldn't end. Marked
	// closed, hold refuses from here on, before and after the cancel.
	h.mu.Lock()
	open := h.open
	h.open, h.closed = nil, true
	h.mu.Unlock()
	h.cancel() // before the closes, so the task reads as ended, not failed
	for c := range open {
		c.Close()
	}
	return nil
}

// done ends a task that's over. What it still holds is let go, not closed: the task's own sockets
// close as it returns, and a dial for an HTTP transport's pool goes on for the next lookup, as it
// did before #336. A pause after that ends the pool's connections, see swapDoHLocked.
func (h *held) done() {
	h.cancel()
	h.mu.Lock()
	h.open = nil
	h.mu.Unlock()
}

// hold gives conn to the task of ctx (see newHeld), so closing the task closes it, and returns
// what lets go of it again. It fails when ctx has ended. A ctx from no task (s.ctx) is only looked
// at.
func hold(ctx context.Context, conn io.Closer) (release func(), err error) {
	h, _ := ctx.Value(heldKey{}).(*held)
	if h == nil {
		return func() {}, ctx.Err()
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := ctx.Err(); err != nil { // ended: done cancels ctx before it takes h.mu
		return nil, err
	}
	// Ended, and ctx doesn't say: a dial for a pool, see holdDial. After a pause it doesn't go
	// out, after the task's own end it goes on unheld.
	if h.closed {
		return nil, context.Canceled
	}
	if h.open == nil {
		return func() {}, nil
	}
	h.open[conn] = struct{}{}
	return func() {
		h.mu.Lock()
		defer h.mu.Unlock()
		delete(h.open, conn)
	}, nil
}

// holdDial runs dial on a ctx that closing ctx's task (see newHeld) also ends, and makes that close
// wait for the dial to return, up to dialWaitMax. Ending a dial's context doesn't stop a
// SYN that's about to leave: the dial may be past its look at the context. So without the wait, a
// pause could return and a SYN go out after it, outside a VPN that just went (#336). A dial
// returns at once when its context ends, so the wait is short. The ctx of a dial for an HTTP
// transport's pool has the task's values but not its end, hence the ctx of its own. The connection
// it makes is the caller's, or held from there on for a task that keeps its own, see held.keeps.
func holdDial(ctx context.Context, dial func(context.Context) (net.Conn, error)) (net.Conn, error) {
	h, _ := ctx.Value(heldKey{}).(*held)
	if h == nil {
		return dial(ctx)
	}
	dialing, cancel := context.WithCancel(ctx)
	defer cancel()
	w := &dialWait{cancel: cancel, done: make(chan struct{})}
	release, err := hold(ctx, w)
	if err != nil {
		return nil, err
	}
	defer release()
	defer close(w.done)
	conn, err := dial(dialing)
	if err != nil || !h.keeps {
		return conn, err
	}
	// Before w.done, so a close of the task finds either the dial or the connection.
	own := newOwnConn(conn)
	if _, err := hold(ctx, own); err != nil {
		own.Close()
		return nil, err
	}
	return own, nil
}

// dialWaitMax is the longest closing a task waits for a dial, see holdDial.
var dialWaitMax = time.Second

// dialWait is a dial in flight as its task holds it: closing it ends the dial and waits for it.
type dialWait struct {
	cancel context.CancelFunc
	done   chan struct{}
}

func (w *dialWait) Close() error {
	w.cancel()
	select {
	case <-w.done:
	case <-time.After(dialWaitMax):
	}
	return nil
}

func noAnswer(servers []netip.AddrPort) error {
	var names []string
	for _, a := range servers {
		names = append(names, a.Addr().String())
	}
	return fmt.Errorf("no answer from %s", strings.Join(names, " or "))
}

// askUDP sends the query to server from a socket of its own, a new port each time, the way a cone
// sends a device's packets: through the carrier's NAT64 when the iPhone has no IPv4 route. It returns
// the first answer from server to the query, and waits until ctx ends for one. An answer bigger
// than the device takes comes back too, and fitUDP cuts it. nat64Wait is told when the carrier's
// NAT64 prefix may be looked up, and when that's over, see askPlain.
func (s *Server) askUDP(ctx context.Context, server netip.AddrPort, query []byte, nat64Wait func(bool)) ([]byte, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if s.barred(server.Addr()) {
		return nil, errOnWiFi
	}
	route, err := s.egress.admit()
	if err != nil {
		return nil, err
	}
	// IPv4 only, as a cone's socket, see cone.conn.
	conn, err := s.listenUDP(route, "udp4")
	if err != nil {
		return nil, err
	}
	// Held by the lookup before anything is sent, so a pause closes it, see newHeld.
	release, err := hold(ctx, conn)
	if err != nil {
		conn.Close()
		return nil, err
	}
	defer release()
	err = s.sendWhileLive(route, conn, query, s.toNet(server))
	if noRoute(err) {
		nat64Wait(true)
		// On s.ctx, as dialTCP's: a lookup of the prefix cut short would leave the well-known
		// prefix in its place for a minute, for every device.
		via, ok := s.viaNAT64(s.ctx, server)
		nat64Wait(false)
		if ctx.Err() != nil {
			conn.Close()
			return nil, ctx.Err() // ended while the prefix was looked up: nothing is sent
		}
		if ok {
			conn.Close()
			// As a cone's NAT64 socket, see openNAT64.
			if conn, err = s.listenUDP(route, nat64Network(route)); err != nil {
				return nil, err
			}
			var release64 func()
			if release64, err = hold(ctx, conn); err != nil {
				conn.Close()
				return nil, err
			}
			defer release64()
			err = s.sendWhileLive(route, conn, query, s.toNet(via))
		}
	}
	defer conn.Close()
	if err != nil {
		return nil, err
	}
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	// One byte more than the device takes: an answer cut there is too big, and fitUDP needs only
	// its header and questions, at the front, to cut it for the device.
	buf := make([]byte, udpSize(query)+1)
	for {
		n, from, err := conn.ReadFromUDPAddrPort(buf)
		if err != nil {
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			return nil, err
		}
		src := s.fromNAT64(s.fromNet(netip.AddrPortFrom(from.Addr().Unmap(), from.Port())))
		if src == server && answers(query, buf[:n]) {
			return bytes.Clone(buf[:n]), nil
		}
	}
}

// askTCP asks server over a TCP connection of its own, dialed the way a device's connections are.
func (s *Server) askTCP(ctx context.Context, server netip.AddrPort, query []byte, nat64Wait func(bool)) ([]byte, error) {
	conn, err := s.dialTCP(ctx, server, nat64Wait)
	if err != nil {
		return nil, err
	}
	conn = s.whileLive(conn)
	// Held before the query is written and until it's closed, as askUDP's socket is, so a pause
	// closes it before it returns, see newHeld.
	release, err := hold(ctx, conn)
	if err != nil {
		conn.Close()
		return nil, err
	}
	defer release()
	defer conn.Close()
	stop := context.AfterFunc(ctx, func() { conn.Close() })
	defer stop()
	// One write, so the length and the query leave in one segment.
	if _, err := conn.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(query))), query...)); err != nil {
		return nil, err
	}
	var size [2]byte
	if _, err := io.ReadFull(conn, size[:]); err != nil {
		return nil, err
	}
	answer := make([]byte, binary.BigEndian.Uint16(size[:]))
	if _, err := io.ReadFull(conn, answer); err != nil {
		return nil, err
	}
	if !answers(query, answer) {
		return nil, errors.New("an answer to another query")
	}
	return answer, nil
}

// answers says whether m is an answer to query: QR set, the query's ID and its questions (RFC 5452
// 9.1), so a stray or forged packet to the port isn't taken. A name's case doesn't count (RFC 4343):
// a server may change it, or echo the query's random case back.
func answers(query, m []byte) bool {
	if len(m) < dnsHeaderLen || m[2]&0x80 == 0 || m[0] != query[0] || m[1] != query[1] {
		return false
	}
	asked, err := questionsOf(query)
	if err != nil {
		return false
	}
	got, err := questionsOf(m)
	return err == nil && slices.EqualFunc(got, asked, func(a, b dnsmessage.Question) bool {
		return a.Type == b.Type && a.Class == b.Class && sameName(a.Name, b.Name)
	})
}

// sameName compares two names ignoring the case of ASCII letters, the only ones DNS folds.
func sameName(a, b dnsmessage.Name) bool {
	if a.Length != b.Length {
		return false
	}
	for i := range a.Length {
		x, y := a.Data[i], b.Data[i]
		if 'A' <= x && x <= 'Z' {
			x += 'a' - 'A'
		}
		if 'A' <= y && y <= 'Z' {
			y += 'a' - 'A'
		}
		if x != y {
			return false
		}
	}
	return true
}

func questionsOf(m []byte) ([]dnsmessage.Question, error) {
	var p dnsmessage.Parser
	if _, err := p.Start(m); err != nil {
		return nil, err
	}
	return p.AllQuestions()
}

// formerr is FORMERR for a query whose questions can't be read (RFC 1035 4.1.1): its ID and opcode,
// QR set and RCODE 1, and no questions. Nil for less than a header.
func formerr(query []byte) []byte {
	var p dnsmessage.Parser
	h, err := p.Start(query)
	if err != nil {
		return nil
	}
	b := dnsmessage.NewBuilder(nil, dnsmessage.Header{
		ID: h.ID, Response: true, OpCode: h.OpCode, RecursionDesired: h.RecursionDesired,
		RecursionAvailable: true, RCode: dnsmessage.RCodeFormatError,
	})
	m, err := b.Finish()
	if err != nil {
		return nil
	}
	return m
}

// servfail is SERVFAIL for the query (RFC 1035 4.1.1): its ID, opcode and questions, QR set and RCODE
// 2, so the device's resolver stops waiting. Nil for a message that isn't a query, and for one
// whose SERVFAIL wouldn't fit in 64 KiB.
func servfail(query []byte) []byte {
	var p dnsmessage.Parser
	h, err := p.Start(query)
	if err != nil || h.Response {
		return nil
	}
	questions, err := p.AllQuestions()
	if err != nil {
		return nil
	}
	size := dnsHeaderLen // what the questions take spelled out: a name, its type and class
	for _, q := range questions {
		size += int(q.Name.Length) + 1 + 4 // "a.b." is 1a1b0, one byte more than its text
		if q.Name.Length == 1 {
			size-- // the root "." is the 0 alone
		}
	}
	if size > dnsMessageMax {
		return nil // too big for a TCP frame's 2-byte length, so don't build it
	}
	b := dnsmessage.NewBuilder(nil, dnsmessage.Header{
		ID: h.ID, Response: true, OpCode: h.OpCode, RecursionDesired: h.RecursionDesired,
		RecursionAvailable: true, RCode: dnsmessage.RCodeServerFailure,
	})
	b.StartQuestions()
	for _, q := range questions {
		if b.Question(q) != nil {
			return nil
		}
	}
	m, err := b.Finish()
	if err != nil {
		return nil
	}
	return m
}

// doh asks the DoH server and returns its answer with the query's ID. A request that fails before
// the server answers is made once more on a new connection: a kept-alive connection dies without a
// word when the iPhone moves between Wi-Fi and cellular, and only the first request on it finds
// out. One that dies with no error at all only hangs, so a request still unanswered after 2/5 of
// the lookup's time gets a second one next to it on dohSpare's own connection, and the first answer
// wins (#148). The first isn't cancelled: on a slow but working server it's the one that answers,
// and its connection carries other lookups too. An error never carries the URL, since its path is
// the user's profile.
func (s *Server) doh(ctx context.Context, doh string, query []byte) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, s.lookupTimeout)
	defer cancel() // ends the request that didn't win
	q := bytes.Clone(query)
	q[0], q[1] = 0, 0 // RFC 8484 4.1: ID 0, so a cache on the way answers anyone who asks the same
	type result struct {
		answer []byte
		err    error
	}
	results := make(chan result, 2)
	ask := func(c *http.Client) {
		answer, err := s.dohOnce(ctx, c, doh, q)
		results <- result{answer, err}
	}
	client, spare := s.dohNow(), s.spareNow()
	if own, ok := ctx.Value(ownDoHKey{}).(ownDoH); ok {
		client, spare = own.client, own.spare
	}
	go ask(client)
	asked, pending := 1, 1
	hedge := time.NewTimer(s.lookupTimeout * 2 / 5)
	defer hedge.Stop()
	var err error
	for pending > 0 {
		select {
		case <-hedge.C:
			if asked < 2 && ctx.Err() == nil {
				asked, pending = asked+1, pending+1
				go ask(spare)
			}
		case r := <-results:
			pending--
			if r.err == nil {
				r.answer[0], r.answer[1] = query[0], query[1]
				return r.answer, nil
			}
			var ue *url.Error
			if !errors.As(r.err, &ue) {
				// The server answered and would answer the same again, or its answer broke off.
				// The other request may still bring a good one.
				if pending > 0 {
					err = r.err
					continue
				}
				return nil, r.err
			}
			err = ue.Err
			if asked < 2 && ctx.Err() == nil {
				client.CloseIdleConnections()
				asked, pending = asked+1, pending+1
				go ask(client)
			}
		}
	}
	return nil, err
}

func (s *Server) dohOnce(ctx context.Context, c *http.Client, doh string, query []byte) ([]byte, error) {
	// A connection made while permitted takes requests without another dial to refuse.
	if !s.wifi.live() {
		return nil, errWiFiExpired
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, doh, bytes.NewReader(query))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/dns-message")
	req.Header.Set("Accept", "application/dns-message")
	resp, err := c.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("the server answered %s", resp.Status)
	}
	answer, err := io.ReadAll(io.LimitReader(resp.Body, dnsMessageMax+1))
	if err != nil {
		var ue *url.Error
		if errors.As(err, &ue) {
			err = ue.Err
		}
		return nil, fmt.Errorf("reading the answer: %w", err)
	}
	if len(answer) < dnsHeaderLen || len(answer) > dnsMessageMax {
		return nil, fmt.Errorf("an answer of %d bytes", len(answer))
	}
	// A web page in place of DNS, from a wrong profile say, is the device's SERVFAIL and a line in
	// the log, not garbage handed on as its answer (#152).
	if mt, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type")); mt != "application/dns-message" {
		return nil, fmt.Errorf("the server answered with %q, not DNS", mt)
	}
	if !answers(query, answer) {
		return nil, errors.New("the server answered another question")
	}
	return answer, nil
}

// fitUDP is the answer as a device that asked over UDP takes it: whole when it fits the size the
// query offers, otherwise only its header and questions with TC set, so the device asks again over
// TCP (RFC 1035 4.2.1, RFC 6891 6.2.5). Nil for an answer too big that can't be read.
func fitUDP(query, answer []byte) []byte {
	if len(answer) <= udpSize(query) {
		return answer
	}
	var p dnsmessage.Parser
	h, err := p.Start(answer)
	if err != nil {
		return nil
	}
	questions, err := p.AllQuestions()
	if err != nil {
		return nil
	}
	h.Truncated = true
	b := dnsmessage.NewBuilder(nil, h)
	b.StartQuestions()
	for _, q := range questions {
		if b.Question(q) != nil {
			return nil
		}
	}
	cut, err := b.Finish()
	if err != nil || len(cut) > 512 {
		return nil
	}
	return cut
}

// udpSize is how big a UDP answer the query's sender takes: its EDNS0 size, 512 bytes without one or
// below it, and udpMax at most.
func udpSize(query []byte) int {
	var p dnsmessage.Parser
	if _, err := p.Start(query); err != nil {
		return 512
	}
	if p.SkipAllQuestions() != nil || p.SkipAllAnswers() != nil || p.SkipAllAuthorities() != nil {
		return 512
	}
	for {
		h, err := p.AdditionalHeader()
		if err != nil {
			return 512
		}
		if h.Type == dnsmessage.TypeOPT {
			return min(max(512, int(h.Class)), udpMax) // an OPT record's class is the size
		}
		if p.SkipAdditional() != nil {
			return 512
		}
	}
}

// lookupConn is DNS over TCP to 10.7.0.1: forwardTCP copies the device's side to it as it would to
// a connection it dialed, so the caps, the counting and the closing work the same. serveTCP reads
// the queries written to it and writes the answers to be read from it, each after its length in 2
// bytes (RFC 7766). Closing it ends the lookup it waits for, which a pause does, see SetPeers. Nil
// when the server is closing.
func (s *Server) lookupConn() net.Conn {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil
	}
	s.looking.Add(1)
	s.mu.Unlock()
	queriesIn, queriesOut := io.Pipe()
	answersIn, answersOut := io.Pipe()
	ctx, end := newHeld(s.ctx)
	go func() {
		defer s.looking.Done()
		defer end.done()
		s.serveTCP(ctx, queriesIn, answersOut)
		queriesIn.Close()  // a write still waiting fails
		answersOut.Close() // the device's side gets a FIN
	}()
	return &dnsConn{answers: answersIn, queries: queriesOut, end: end}
}

// serveTCP answers the queries one at a time, in order, each from the upstream set when it's read,
// until the device closes its side, a query can't be read, or there's nothing to answer, see
// resolve. RFC 7766 would have them answered at once, but a device asks over TCP only after a cut
// UDP answer.
func (s *Server) serveTCP(ctx context.Context, queries io.Reader, answers io.Writer) {
	for {
		var size [2]byte
		if _, err := io.ReadFull(queries, size[:]); err != nil {
			return
		}
		query := make([]byte, binary.BigEndian.Uint16(size[:]))
		if _, err := io.ReadFull(queries, query); err != nil {
			return
		}
		answer := s.resolve(ctx, query, true)
		if answer == nil {
			return
		}
		if _, err := answers.Write(binary.BigEndian.AppendUint16(nil, uint16(len(answer)))); err != nil {
			return
		}
		if _, err := answers.Write(answer); err != nil {
			return
		}
	}
}

// dnsConn is the connection forwardTCP holds for lookupConn. CloseWrite passes the device's FIN on.
type dnsConn struct {
	answers *io.PipeReader
	queries *io.PipeWriter
	end     io.Closer // ends the lookup serveTCP waits for
}

func (c *dnsConn) Read(b []byte) (int, error)  { return c.answers.Read(b) }
func (c *dnsConn) Write(b []byte) (int, error) { return c.queries.Write(b) }
func (c *dnsConn) CloseWrite() error           { return c.queries.Close() }

func (c *dnsConn) Close() error {
	c.end.Close()
	c.queries.Close()
	return c.answers.Close()
}

func (c *dnsConn) LocalAddr() net.Addr  { return net.TCPAddrFromAddrPort(netip.AddrPort{}) }
func (c *dnsConn) RemoteAddr() net.Addr { return net.TCPAddrFromAddrPort(dnsAddr) }

// No deadlines: forwardTCP sets none on the connections it dials either.
func (c *dnsConn) SetDeadline(time.Time) error      { return nil }
func (c *dnsConn) SetReadDeadline(time.Time) error  { return nil }
func (c *dnsConn) SetWriteDeadline(time.Time) error { return nil }

// A DoH connection that stops answering without a reset is pinged once nothing has come from it
// for dohPingAfter, and closed when the ping goes unanswered for dohPingWait, so lookups stop going
// to it (#148). Until then each lookup waits for its hedge, see doh, so not much longer. Not much
// shorter either: an idle connection is pinged too, until IdleConnTimeout, and a ping wakes the
// radio. Tests shorten them.
var dohPingAfter, dohPingWait = 5 * time.Second, 3 * time.Second

// newDoHClient is the HTTP client for DoH. Its connections keep TCP keepalive as rare as the
// server's dials do, see Start, and one idle for a minute is closed. Before that, HTTP/2 pings find
// one that went quiet. No proxy: lookups go out like the devices' traffic.
func newDoHClient(dial func(ctx context.Context, network, address string) (net.Conn, error)) *http.Client {
	return &http.Client{Transport: &http.Transport{
		DialContext:         dial,
		ForceAttemptHTTP2:   true, // a custom dial turns HTTP/2 off otherwise
		TLSHandshakeTimeout: lookupTimeout,
		IdleConnTimeout:     time.Minute,
		MaxIdleConnsPerHost: 2,
		HTTP2:               &http.HTTP2Config{SendPingTimeout: dohPingAfter, PingTimeout: dohPingWait},
	},
		// A redirect would turn the POST into a GET without the query, and answer with a page (#152).
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

// dohNow is the client lookups ask DoH on from now, see swapDoHLocked.
func (s *Server) dohNow() *http.Client {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.dohClient
}

// swapDoHLocked gives the lookups a new DoH client when a device or the proxy is paused or
// resumed, and returns what closes the old one's idle connections, to call once s.mu is let go.
// With Only share through a VPN that's when the VPN went or came back, and a connection made over
// another route would carry the lookups on through it (#277). Closing the old connections alone
// isn't enough: one a paused lookup was on isn't idle until HTTP/2 lets go of its stream, a moment
// after the pause, and Swift resumes right away. The old client is used no more, so that one only
// waits out its idle time. A client whose transport can't be copied (tests') keeps its place.
func (s *Server) swapDoHLocked() io.Closer {
	old := s.dohClient
	s.dohClient = fresh(old)
	return &closer{old.CloseIdleConnections}
}

// fresh is c with a transport of its own, so none of c's connections takes another request.
func fresh(c *http.Client) *http.Client {
	t, ok := c.Transport.(*http.Transport)
	if !ok {
		return c
	}
	n := *c
	n.Transport = t.Clone()
	return &n
}

// spareNow is the client a slow lookup asks again on, see doh.
func (s *Server) spareNow() *http.Client {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.dohSpare
}

// retireDoH replaces both DoH clients when the route changes. Their connections end with the route.
func (s *Server) retireDoH() {
	s.mu.Lock()
	old := s.swapDoHLocked()
	spare := s.dohSpare
	s.dohSpare = fresh(spare)
	s.mu.Unlock()
	old.Close()
	spare.CloseIdleConnections()
}

// newDoHSpare is the client a slow lookup asks again on, see doh. It keeps no connection: after a
// network switch a kept one could be as dead as the main client's, and the second request would
// wait on it too.
func newDoHSpare(dial func(ctx context.Context, network, address string) (net.Conn, error)) *http.Client {
	c := newDoHClient(dial)
	c.Transport.(*http.Transport).DisableKeepAlives = true
	return c
}

// configDNS is the device list's "dns": a DoH URL, or one or two plain IPv4 servers.
type configDNS struct {
	DoH string   `json:"doh"`
	UDP []string `json:"udp"`
}

// parseDNS reads the device list's "dns". Missing is nil, and lookups to 10.7.0.1 stay inside. An
// error never quotes the URL, since its path is the user's profile.
func parseDNS(d *configDNS) (*dnsUpstream, error) {
	switch {
	case d == nil:
		return nil, nil
	case d.DoH != "" && len(d.UDP) == 0:
		u, err := url.Parse(d.DoH)
		if err != nil || u.Scheme != "https" || u.Host == "" || u.User != nil {
			return nil, errors.New("DNS: the DoH server isn't an https URL")
		}
		return &dnsUpstream{doh: d.DoH}, nil
	case d.DoH == "" && len(d.UDP) >= 1 && len(d.UDP) <= 2:
		var servers []netip.AddrPort
		for _, text := range d.UDP {
			a, err := netip.ParseAddr(text)
			// IPv4 only, as a device's tunnel is, and somewhere the lookup can go.
			if err != nil || !a.Is4() || !forwardable(a) {
				return nil, fmt.Errorf("DNS: %q isn't a server's IPv4 address", text)
			}
			servers = append(servers, netip.AddrPortFrom(a, 53))
		}
		return &dnsUpstream{udp: servers}, nil
	default:
		return nil, errors.New("DNS: a DoH server, or one or two plain servers")
	}
}
