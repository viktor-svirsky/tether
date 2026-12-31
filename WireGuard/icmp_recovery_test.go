package main

import (
	"errors"
	"net"
	"net/netip"
	"os"
	"sync"
	"syscall"
	"testing"
	"time"

	"golang.org/x/net/icmp"
	"golang.org/x/net/ipv4"
)

// What happens to the ping socket when a send on it fails. The sockets here are stand-ins that need
// no network, so these run where the ping tests' real replies can't come.

var (
	errStuck   = errors.New("stuck")    // a write that only its deadline or Close ends
	errNoReply = errors.New("no reply") // a write that goes out and gets no reply
)

// fakePings opens the server's ping sockets and stands in for the internet behind them: every ping
// is answered, unless fail says otherwise for socket n, counted from 0.
type fakePings struct {
	mu      sync.Mutex
	sockets []*fakePing
	fail    func(n int, to netip.Addr) error
	delay   time.Duration // before each reply
	writes  int
	// unbounded counts writes with no deadline within a second, and overlapped is set when a
	// deadline changed under a write, which on a real socket moves that write's deadline too.
	unbounded  int
	overlapped bool
}

type fakePing struct {
	net.PacketConn // nil: the server calls only the methods below
	all            *fakePings
	n              int
	replies        chan fakeReply
	closed         chan struct{}
	once           sync.Once
	// deadline and writing are under all.mu.
	deadline time.Time
	writing  int
}

type fakeReply struct {
	b    []byte
	from net.Addr
}

// fakeSockets has the server open fake ping sockets. It's for before the first ping.
func fakeSockets(s *Server, fail func(n int, to netip.Addr) error) *fakePings {
	f := &fakePings{fail: fail}
	s.mu.Lock() // the server takes it before it reads listenPing
	defer s.mu.Unlock()
	s.listenPing = func(int) (net.PacketConn, error) {
		f.mu.Lock()
		defer f.mu.Unlock()
		c := &fakePing{all: f, n: len(f.sockets), replies: make(chan fakeReply, 1024), closed: make(chan struct{})}
		f.sockets = append(f.sockets, c)
		return c, nil
	}
	return f
}

func (f *fakePings) opened() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.sockets)
}

func (f *fakePings) written() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.writes
}

func (f *fakePings) closed(n int) bool {
	f.mu.Lock()
	c := f.sockets[n]
	f.mu.Unlock()
	select {
	case <-c.closed:
		return true
	default:
		return false
	}
}

func opError(op string, err error) error { return &net.OpError{Op: op, Net: "udp", Err: err} }

func (c *fakePing) SetWriteDeadline(t time.Time) error {
	c.all.mu.Lock()
	defer c.all.mu.Unlock()
	select {
	case <-c.closed:
		return opError("set", net.ErrClosed)
	default:
	}
	if c.writing > 0 {
		c.all.overlapped = true
	}
	c.deadline = t
	return nil
}

func (c *fakePing) WriteTo(b []byte, to net.Addr) (int, error) {
	select {
	case <-c.closed:
		return 0, opError("write", net.ErrClosed)
	default:
	}
	dst, _ := netip.AddrFromSlice(to.(*net.UDPAddr).IP)
	f := c.all
	f.mu.Lock()
	fail, deadline := f.fail, c.deadline
	f.writes++
	if deadline.IsZero() || time.Until(deadline) > time.Second {
		f.unbounded++
	}
	c.writing++
	f.mu.Unlock()
	defer func() {
		f.mu.Lock()
		c.writing--
		f.mu.Unlock()
	}()
	var err error
	if fail != nil {
		err = fail(c.n, dst.Unmap())
	}
	switch err {
	case nil:
	case errNoReply:
		return len(b), nil
	case errStuck:
		var timeout <-chan time.Time
		if !deadline.IsZero() {
			timeout = time.After(time.Until(deadline))
		}
		select {
		case <-timeout:
			return 0, opError("write", os.ErrDeadlineExceeded)
		case <-c.closed:
			return 0, opError("write", net.ErrClosed)
		}
	default:
		return 0, opError("write", os.NewSyscallError("sendto", err))
	}
	m, err := icmp.ParseMessage(1, b)
	if err != nil {
		return 0, err
	}
	m.Type = ipv4.ICMPTypeEchoReply
	reply, err := m.Marshal(nil)
	if err != nil {
		return 0, err
	}
	f.mu.Lock()
	delay := f.delay
	f.mu.Unlock()
	time.AfterFunc(delay, func() { c.replies <- fakeReply{reply, to} })
	return len(b), nil
}

func (c *fakePing) ReadFrom(b []byte) (int, net.Addr, error) {
	select {
	case r := <-c.replies:
		return copy(b, r.b), r.from, nil
	case <-c.closed:
		return 0, nil, opError("read", net.ErrClosed)
	}
}

func (c *fakePing) Close() error {
	c.once.Do(func() { close(c.closed) })
	return nil
}

// onFirst fails every write on the first socket with err.
func onFirst(err error) func(int, netip.Addr) error {
	return func(n int, _ netip.Addr) error {
		if n == 0 {
			return err
		}
		return nil
	}
}

// opensSockets waits until the server uses its nth ping socket, not only opened it.
func opensSockets(t *testing.T, s *Server, f *fakePings, n int) {
	t.Helper()
	if !waitFor(5*time.Second, func() bool {
		f.mu.Lock()
		defer f.mu.Unlock()
		return len(f.sockets) == n && s.pings.conn.Load().PacketConn == net.PacketConn(f.sockets[n-1])
	}) {
		t.Fatalf("%d ping sockets opened, want %d", f.opened(), n)
	}
}

// pingAndForget sends a ping that gets no reply, without waiting one out.
func pingAndForget(c *client, data string) {
	pingFrom(c, remote, 0, []byte(data), 10*time.Millisecond)
}

func stillWaiting(s *Server) int {
	s.pings.mu.Lock()
	defer s.pings.mu.Unlock()
	return len(s.pings.waiting)
}

// A socket that can't send any more, broken or stuck, is closed and another opened, so pings work
// again without a restart. Only what went out is counted.
func TestAPingSocketThatStopsSendingIsReplaced(t *testing.T) {
	for name, err := range map[string]error{"broken pipe": syscall.EPIPE, "not connected": syscall.ENOTCONN, "stuck": errStuck} {
		t.Run(name, func(t *testing.T) {
			s, c := setup(t)
			f := fakeSockets(s, onFirst(err))
			pingAndForget(c, "lost")
			opensSockets(t, s, f, 2)
			if _, err := pingFrom(c, remote, 1, []byte("after"), 5*time.Second); err != nil {
				t.Fatal("no reply on the new socket: ", err)
			}
			if !f.closed(0) || f.closed(1) {
				t.Fatal("want the failed socket closed and the new one open")
			}
			waitFor(time.Second, func() bool { return s.Stats().Up == 5 })
			if st := s.Stats(); st.Up != 5 || st.Down != 5 {
				t.Fatalf("counted up %d down %d, want the 5 bytes that went out each way", st.Up, st.Down)
			}
			if n := stillWaiting(s); n != 0 {
				t.Fatalf("%d pings still waiting", n)
			}
		})
	}
}

// A send that fails for where it goes, and a ping nobody answers, say nothing about the socket,
// which every device and the carrier's pings share.
func TestAFailedRouteOrASilentHostKeepsThePingSocket(t *testing.T) {
	s, c := setup(t)
	errs := []error{syscall.ENETUNREACH, syscall.EHOSTUNREACH, syscall.ENETDOWN, syscall.ENOBUFS, syscall.EACCES, errNoReply}
	var mu sync.Mutex
	writes := 0
	f := fakeSockets(s, func(int, netip.Addr) error {
		mu.Lock()
		defer mu.Unlock()
		writes++
		if writes <= 2*len(errs) {
			return errs[(writes-1)/2]
		}
		return nil
	})
	for range 2 * len(errs) {
		pingAndForget(c, "gone")
	}
	if _, err := pingFrom(c, remote, 1, []byte("after"), 5*time.Second); err != nil {
		t.Fatal(err)
	}
	if n := f.written(); n != 2*len(errs)+1 {
		t.Fatalf("%d pings reached the socket, want %d", n, 2*len(errs)+1)
	}
	if f.opened() != 1 || f.closed(0) {
		t.Fatalf("%d sockets opened, want the first kept", f.opened())
	}
	// The two silent ones went out, 4 bytes each, and still wait; the failed ones don't.
	waitFor(time.Second, func() bool { return s.Stats().Up == 13 })
	if st, n := s.Stats(), stillWaiting(s); st.Up != 13 || st.Down != 5 || n != 2 {
		t.Fatalf("counted up %d down %d with %d waiting, want 13, 5 and 2", st.Up, st.Down, n)
	}
}

// A write that fails after its socket was replaced closes the old one, not its replacement.
func TestALateSendErrorLeavesTheNewPingSocketOpen(t *testing.T) {
	s, c := setup(t)
	writing, release := make(chan struct{}), make(chan struct{})
	letGo := sync.OnceFunc(func() { close(release) })
	defer letGo() // or a failure below leaves Close waiting for the write
	f := fakeSockets(s, func(n int, _ netip.Addr) error {
		if n == 0 {
			close(writing)
			<-release
			return syscall.EPIPE
		}
		return nil
	})
	pingAndForget(c, "late")
	<-writing
	f.mu.Lock()
	first := f.sockets[0]
	f.mu.Unlock()
	first.Close() // the read fails, and the socket is opened again while the write is still on it
	opensSockets(t, s, f, 2)
	letGo()
	if _, err := pingFrom(c, remote, 1, []byte("after"), 5*time.Second); err != nil {
		t.Fatal(err)
	}
	if f.closed(1) || f.opened() != 2 {
		t.Fatalf("%d sockets opened, the second closed: %v", f.opened(), f.closed(1))
	}
}

// The carrier's pings go out on the same socket, and replace it the same way.
func TestACarrierPingReplacesABrokenSocket(t *testing.T) {
	s := carrierServer(t)
	s.carrierWait = 200 * time.Millisecond
	f := fakeSockets(s, onFirst(syscall.EPIPE))
	if _, err := s.ProbeCarrier(cloudflare, 5, 100*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if r := carried(t, s); r.Sent != 4 || r.Got != 4 || r.NoRoute {
		t.Fatalf("%+v, want the 4 pings after the failed one sent and answered", r)
	}
	if f.opened() != 2 || !f.closed(0) || stillWaiting(s) != 0 {
		t.Fatalf("%d sockets opened, %d pings waiting", f.opened(), stillWaiting(s))
	}
}

func TestACarrierPingWithNoRouteKeepsThePingSocket(t *testing.T) {
	s := carrierServer(t)
	f := fakeSockets(s, func(int, netip.Addr) error { return syscall.ENETUNREACH })
	if _, err := s.ProbeCarrier(cloudflare, 5, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if r := carried(t, s); !r.NoRoute || r.Sent != 0 {
		t.Fatalf("%+v, want no route", r)
	}
	if f.opened() != 1 || f.closed(0) || stillWaiting(s) != 0 {
		t.Fatalf("%d sockets opened, %d pings waiting", f.opened(), stillWaiting(s))
	}
}

// The devices' pings and the carrier's are written from two goroutines. A socket has one write
// deadline, so neither may set it while the other writes.
func TestEveryPingWriteHasADeadlineOfItsOwn(t *testing.T) {
	s, c := setup(t)
	s.carrierWait = 200 * time.Millisecond
	f := fakeSockets(s, func(int, netip.Addr) error {
		time.Sleep(5 * time.Millisecond)
		return nil
	})
	if _, err := s.ProbeCarrier(cloudflare, 40, 3*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	for seq := range 20 {
		if _, err := pingFrom(c, remote, seq, []byte("device"), 5*time.Second); err != nil {
			t.Fatal(err)
		}
	}
	if r := carried(t, s); r.Sent != 40 || r.Got != 40 {
		t.Fatalf("%+v, want all 40 answered", r)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.unbounded != 0 || f.overlapped || f.writes != 60 {
		t.Fatalf("%d of %d writes without a deadline within 1 s, one moved under a write: %v", f.unbounded, f.writes, f.overlapped)
	}
}

// A carrier ping waits while a device's is written, and that wait isn't the carrier's round trip.
func TestACarrierPingIsTimedFromItsOwnWrite(t *testing.T) {
	s, c := setup(t)
	s.carrierWait = 200 * time.Millisecond
	writing := make(chan struct{})
	first := sync.OnceFunc(func() {
		close(writing)
		time.Sleep(400 * time.Millisecond)
	})
	fakeSockets(s, func(_ int, to netip.Addr) error {
		if to != cloudflare {
			first()
		}
		return nil
	})
	pingAndForget(c, "slow")
	<-writing
	if _, err := s.ProbeCarrier(cloudflare, 1, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if r := carried(t, s); r.Sent != 1 || r.Got != 1 || r.PingMs > 100 {
		t.Fatalf("%+v, want one answered at once", r)
	}
}

// Nor do the replies to its earlier pings wait with it: each is read, and timed, as it comes.
func TestCarrierRepliesAreReadWhileItsNextPingWaits(t *testing.T) {
	s, c := setup(t)
	s.carrierWait = 300 * time.Millisecond
	second, writing := make(chan struct{}), make(chan struct{})
	var mu sync.Mutex
	sent := 0
	f := fakeSockets(s, func(_ int, to netip.Addr) error {
		if to != cloudflare {
			close(writing)
			time.Sleep(600 * time.Millisecond)
			return nil
		}
		mu.Lock()
		defer mu.Unlock()
		if sent++; sent == 2 {
			close(second)
		}
		return nil
	})
	f.delay = 200 * time.Millisecond
	if _, err := s.ProbeCarrier(cloudflare, 3, 80*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	<-second
	pingAndForget(c, "slow") // the third waits for it, and the first two's replies come meanwhile
	<-writing
	if r := carried(t, s); r.Sent != 3 || r.Got != 3 {
		t.Fatalf("%+v, want all 3 answered in time", r)
	}
}

// Sockets that keep failing are opened at most once a second, so it can't spin.
func TestABrokenPingSocketIsReplacedAtMostOnceASecond(t *testing.T) {
	s, c := setup(t)
	f := fakeSockets(s, func(int, netip.Addr) error { return syscall.EPIPE })
	start := time.Now()
	for time.Since(start) < 2500*time.Millisecond {
		pingAndForget(c, "x")
		time.Sleep(20 * time.Millisecond)
	}
	// The first socket, one at once when it failed, then one a second.
	if n, most := f.opened(), 2+int(time.Since(start)/time.Second); n < 3 || n > most {
		t.Fatalf("%d sockets in %v, want 3 to %d", n, time.Since(start), most)
	}
}

func TestClosingWhileABrokenPingSocketWaitsToBeReplaced(t *testing.T) {
	s, c := setup(t)
	f := fakeSockets(s, func(int, netip.Addr) error { return syscall.EPIPE })
	pingAndForget(c, "x")
	opensSockets(t, s, f, 2)
	pingAndForget(c, "x")
	if !waitFor(5*time.Second, func() bool { return f.closed(1) }) {
		t.Fatal("the second socket wasn't closed")
	}
	at := time.Now()
	s.Close()
	if took := time.Since(at); took > 500*time.Millisecond {
		t.Fatalf("Close took %v during the retry wait", took)
	}
	time.Sleep(1200 * time.Millisecond)
	if n := f.opened(); n != 2 {
		t.Fatalf("%d sockets opened, want none after Close", n)
	}
}

func TestClosingDuringAStuckPingWrite(t *testing.T) {
	s, c := setup(t)
	f := fakeSockets(s, func(int, netip.Addr) error { return errStuck })
	pingAndForget(c, "x")
	if !waitFor(5*time.Second, func() bool { return f.written() == 1 }) {
		t.Fatal("no write")
	}
	at := time.Now()
	s.Close()
	if took := time.Since(at); took > 500*time.Millisecond {
		t.Fatalf("Close took %v during a stuck write", took)
	}
}

// The carrier's ping waits for the device's, and Close for the carrier's series.
func TestClosingWhileACarrierPingWaitsForAStuckWrite(t *testing.T) {
	s, c := setup(t)
	f := fakeSockets(s, func(int, netip.Addr) error { return errStuck })
	pingAndForget(c, "x")
	if !waitFor(5*time.Second, func() bool { return f.written() == 1 }) {
		t.Fatal("no write")
	}
	if _, err := s.ProbeCarrier(cloudflare, 5, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	time.Sleep(50 * time.Millisecond) // for it to get to the lock
	at := time.Now()
	s.Close()
	if took := time.Since(at); took > 500*time.Millisecond {
		t.Fatalf("Close took %v with a carrier ping waiting", took)
	}
}

// The carrier's series opens the first socket, and Close waits for the series.
func TestClosingWhileTheFirstPingSocketOpens(t *testing.T) {
	s, _ := setup(t)
	f := fakeSockets(s, func(int, netip.Addr) error { return errStuck })
	opening, open := make(chan struct{}), make(chan struct{})
	release := sync.OnceFunc(func() { close(open) })
	defer release() // or setup's Close waits for the socket after a failure
	s.mu.Lock()
	listen := s.listenPing
	s.listenPing = func(index int) (net.PacketConn, error) {
		close(opening)
		<-open
		return listen(index)
	}
	s.mu.Unlock()
	if _, err := s.ProbeCarrier(cloudflare, 5, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	<-opening
	done := make(chan struct{})
	go func() { s.Close(); close(done) }()
	if !waitFor(5*time.Second, func() bool {
		s.pings.mu.Lock()
		defer s.pings.mu.Unlock()
		return s.pings.closing
	}) {
		t.Fatal("Close didn't get to the ping socket")
	}
	at := time.Now()
	release()
	<-done
	if took := time.Since(at); took > 500*time.Millisecond {
		t.Errorf("Close took %v after the socket opened", took)
	}
	if n := f.written(); n != 0 {
		t.Errorf("%d pings written while closing, want none", n)
	}
	if !f.closed(0) {
		t.Error("the socket is still open")
	}
}
