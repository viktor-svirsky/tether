package main

import (
	"errors"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/net/icmp"
)

var cloudflare = netip.MustParseAddr("1.1.1.1")

// carrierServer starts a server with no device: the carrier's pings are the iPhone's own.
func carrierServer(t *testing.T) *Server {
	t.Helper()
	priv, _ := keyPair(t)
	s, err := startWithClock([]netip.Addr{loopback}, 0, priv)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(s.Close)
	return s
}

// fakeCarrier stands in for the ping socket and the internet behind it: each ping the server sends
// is answered after rtt(seq), not at all when that's negative, or refused with fail(seq).
type fakeCarrier struct {
	mu   sync.Mutex
	sent []int // the sequences that went out, in order
	to   []netip.Addr
	rtt  func(seq int) time.Duration
	fail func(seq int) error
}

// The fake answers within milliseconds, so a series waits a fraction of the real carrierWait for
// its last reply.
func answer(s *Server, rtt func(seq int) time.Duration) *fakeCarrier {
	f := &fakeCarrier{rtt: rtt, fail: func(int) error { return nil }}
	s.carrierWait = 200 * time.Millisecond
	s.ownPing = func(run *carrierRun, seq int) error {
		if err := f.fail(seq); err != nil {
			return err
		}
		f.mu.Lock()
		f.sent = append(f.sent, seq)
		f.to = append(f.to, run.target)
		f.mu.Unlock()
		if d := f.rtt(seq); d >= 0 {
			// Never inside ownPing: it's called with the carrier's lock held, as the socket's write is.
			go func() {
				time.Sleep(d)
				s.carrier.reply(run, uint16(seq), time.Now())
			}()
		}
		return nil
	}
	return f
}

func (f *fakeCarrier) pings() []int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]int(nil), f.sent...)
}

func every(d time.Duration) func(int) time.Duration { return func(int) time.Duration { return d } }

// carried waits for the carrier's series to finish and returns its result.
func carried(t *testing.T, s *Server) carrierResult {
	t.Helper()
	var last carrierResult
	if !waitFor(10*time.Second, func() bool {
		last = s.statsMessage().Carrier
		return !last.Measuring && last.At != 0
	}) {
		t.Fatalf("the carrier's series never finished: %+v", last)
	}
	return last
}

// The server pings the address Swift gives it from the iPhone itself, and the result says how long
// the replies took, how much that jumps and how many got lost, as a device's link does. Nothing of
// it counts as a device's data, so it keeps no idle stop away.
func TestTheCarrierIsPingedFromTheIPhone(t *testing.T) {
	s := carrierServer(t)
	f := answer(s, every(30*time.Millisecond))
	if r := s.statsMessage().Carrier; r != (carrierResult{}) {
		t.Fatalf("%+v before any series, want nothing", r)
	}
	before := s.Stats()
	if _, err := s.ProbeCarrier(cloudflare, 5, 20*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	r := carried(t, s)
	if r.Target != "1.1.1.1" || r.Sent != 5 || r.Got != 5 || r.NoRoute {
		t.Fatalf("%+v, want 5 of 5 to 1.1.1.1 answered", r)
	}
	if r.PingMs < 30 || r.PingMs > 1000 || r.JitterMs < 0 {
		t.Fatalf("ping %v jitter %v, want at least the 30 ms each reply took", r.PingMs, r.JitterMs)
	}
	if got := f.pings(); len(got) != 5 || got[0] != 0 || got[4] != 4 {
		t.Fatalf("sequences %v, want 0 to 4", got)
	}
	for _, to := range f.to {
		if to != cloudflare {
			t.Fatalf("pinged %v, want only 1.1.1.1", to)
		}
	}
	if after := s.Stats(); after.Up != before.Up || after.Down != before.Down {
		t.Fatalf("counted up %d down %d, want %d and %d: the pings are Tether's own", after.Up, after.Down, before.Up, before.Down)
	}
}

// Pings the carrier drops or holds back past the wait count as lost, and no reply at all is every
// one lost, with no ping or jitter: not the same as no route.
func TestTheCarriersLostPingsAreCounted(t *testing.T) {
	s := carrierServer(t)
	answer(s, func(seq int) time.Duration {
		if seq%2 == 1 {
			return -1
		}
		return 0
	})
	if _, err := s.ProbeCarrier(cloudflare, 5, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if r := carried(t, s); r.Sent != 5 || r.Got != 3 {
		t.Fatalf("%+v, want 3 of 5 back", r)
	}
	answer(s, every(-1))
	if _, err := s.ProbeCarrier(cloudflare, 3, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if r := carried(t, s); r.Sent != 3 || r.Got != 0 || r.PingMs != 0 || r.JitterMs != 0 || r.NoRoute {
		t.Fatalf("%+v, want 3 sent and none back", r)
	}
}

// With no route before any ping went out, the kernel refuses the first: on an IPv6-only carrier
// without a CLAT there's no IPv4 route, and with no cellular data at all there's none either. Swift
// tells which. The result says no route, nothing more goes out, and it isn't a lost ping.
func TestNoRouteBeforeAnyPingIsSaidAsSuch(t *testing.T) {
	s := carrierServer(t)
	f := answer(s, every(0))
	tries := 0
	f.fail = func(int) error {
		tries++
		return unreachable("sendto")
	}
	if _, err := s.ProbeCarrier(cloudflare, 5, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	r := carried(t, s)
	if !r.NoRoute || r.Sent != 0 || r.Got != 0 || r.Target != "1.1.1.1" {
		t.Fatalf("%+v, want no route and nothing sent", r)
	}
	if tries != 1 {
		t.Fatalf("tried %d pings, want only the first", tries)
	}
}

// The route going after some pings went out, as in a dead zone or a call on a carrier with no data
// during calls, is the link losing them: each counts as sent and lost, and the series goes on.
func TestNoRouteAfterPingsWentOutCountsAsLost(t *testing.T) {
	s := carrierServer(t)
	f := answer(s, every(0))
	var mu sync.Mutex
	tries := 0
	f.fail = func(seq int) error {
		mu.Lock()
		tries++
		mu.Unlock()
		if seq >= 2 && seq != 4 {
			return unreachable("sendto")
		}
		return nil
	}
	if _, err := s.ProbeCarrier(cloudflare, 5, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if r := carried(t, s); r.NoRoute || r.Sent != 5 || r.Got != 3 {
		t.Fatalf("%+v, want 3 of 5 back and the 2 with no route lost", r)
	}
	mu.Lock()
	defer mu.Unlock()
	if tries != 5 {
		t.Fatalf("tried %d pings, want all 5", tries)
	}
}

// A ping that can't be sent for another reason, like iOS closing the ping socket during a call, is
// Tether's and not the link's: it's skipped, neither sent nor lost, and the series goes on. A series
// that sent nothing stores nothing, and the last result stays.
func TestAPingThatCantBeSentIsSkipped(t *testing.T) {
	s := carrierServer(t)
	f := answer(s, every(0))
	f.fail = func(seq int) error {
		if seq == 2 {
			return errors.New("no ping socket")
		}
		return nil
	}
	if _, err := s.ProbeCarrier(cloudflare, 5, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	first := carried(t, s)
	if first.Sent != 4 || first.Got != 4 || first.NoRoute {
		t.Fatalf("%+v, want the 4 that went out, answered", first)
	}
	if got := f.pings(); !slices.Equal(got, []int{0, 1, 3, 4}) {
		t.Fatalf("sequences %v, want all but 2", got)
	}
	f.fail = func(int) error { return errors.New("no ping socket") }
	if _, err := s.ProbeCarrier(cloudflare, 5, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if !waitFor(5*time.Second, func() bool { return !s.statsMessage().Carrier.Measuring }) {
		t.Fatal("the series that sent nothing never ended")
	}
	if r := s.statsMessage().Carrier; r != first {
		t.Fatalf("%+v, want the last result %+v kept", r, first)
	}
}

// Pings that can't be sent are told once a series, not once each: with no ping socket that would be
// every ping, on every visit.
func TestPingsThatCantBeSentAreToldOnceASeries(t *testing.T) {
	s := carrierServer(t)
	var mu sync.Mutex
	var told []string
	heard := func(line string) {
		if strings.HasPrefix(line, "ping to the carrier's side") {
			mu.Lock()
			told = append(told, line)
			mu.Unlock()
		}
	}
	s.heard.Store(&heard)
	f := answer(s, every(0))
	f.fail = func(int) error { return errors.New("no ping socket") }
	if _, err := s.ProbeCarrier(cloudflare, 5, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if !waitFor(5*time.Second, func() bool { return !s.statsMessage().Carrier.Measuring }) {
		t.Fatal("the series never ended")
	}
	mu.Lock()
	defer mu.Unlock()
	if len(told) != 1 {
		t.Fatalf("told %q, want once", told)
	}
}

// Each series has a number of its own, counted from 1 in a server's run, so Swift can tell which
// series a result is from. A second request while one runs does nothing and answers with the
// running series' number. A later series keeps the last result, its target and its number, while it
// measures, and says its own number as running. A stopped series' number isn't used again.
func TestASecondCarrierProbeWhileOneRunsIsANoOp(t *testing.T) {
	s := carrierServer(t)
	answer(s, every(0))
	n, err := s.ProbeCarrier(cloudflare, 3, 30*time.Millisecond)
	if err != nil || n != 1 {
		t.Fatalf("series %d, %v, want the first", n, err)
	}
	if again, err := s.ProbeCarrier(cloudflare, 40, 30*time.Millisecond); err != nil || again != 1 {
		t.Fatalf("series %d, %v, want the running one's 1", again, err)
	}
	first := carried(t, s)
	if first.Sent != 3 || first.Series != 1 || first.Running != 0 {
		t.Fatalf("%+v, want the first series' 3 pings, from series 1, none running", first)
	}
	quad9 := netip.MustParseAddr("9.9.9.9")
	if n, err := s.ProbeCarrier(quad9, 20, time.Second); err != nil || n != 2 {
		t.Fatalf("series %d, %v, want 2", n, err)
	}
	want := first
	want.Measuring, want.Running = true, 2
	if r := s.statsMessage().Carrier; r != want {
		t.Fatalf("%+v, want series 2 measuring with the last result %+v kept, 1.1.1.1 its target", r, first)
	}
	s.StopProbes()
	if n, err := s.ProbeCarrier(quad9, 20, time.Second); err != nil || n != 3 {
		t.Fatalf("series %d, %v, want 3 after the stopped 2", n, err)
	}
	s.StopProbes()
}

// StopProbes, when Tether leaves the screen, ends the carrier's series too and keeps the last
// result. Once it returns no ping of the stopped series goes out, the first included. Close ends
// one too, without waiting it out.
func TestStopAndCloseEndTheCarriersSeries(t *testing.T) {
	s := carrierServer(t)
	f := answer(s, every(0))
	if _, err := s.ProbeCarrier(cloudflare, 2, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	first := carried(t, s)
	run, _ := s.carrier.begin(cloudflare, 3, s.carrierWait)
	s.StopProbes()
	s.runCarrier(run, 10*time.Millisecond)
	if n := len(f.pings()); n != first.Sent {
		t.Fatalf("%d pings in all, want only the first series' %d: none after StopProbes", n, first.Sent)
	}
	if r := s.statsMessage().Carrier; r != first {
		t.Fatalf("%+v, want the first series' %+v, not measuring", r, first)
	}
	if _, err := s.ProbeCarrier(cloudflare, 40, time.Second); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { s.Close(); close(done) }()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("Close waited for the series to run out")
	}
	if _, err := s.ProbeCarrier(cloudflare, 2, 10*time.Millisecond); err == nil {
		t.Fatal("a closed server started a series")
	}
}

// StopCarrier, when Home goes behind another screen, ends the carrier's series alone: a device's
// link, measured on its screen, goes on. The last result stays, and no ping of the stopped series
// goes out.
func TestStopCarrierEndsTheCarriersSeriesAlone(t *testing.T) {
	s := carrierServer(t)
	f := answer(s, every(0))
	if _, err := s.ProbeCarrier(cloudflare, 2, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	first := carried(t, s)
	link := s.probes.begin(netip.MustParseAddr("10.7.0.2"), 3, time.Second)
	run, _ := s.carrier.begin(cloudflare, 3, s.carrierWait)
	s.StopCarrier()
	s.runCarrier(run, 10*time.Millisecond)
	if n := len(f.pings()); n != first.Sent {
		t.Fatalf("%d pings in all, want only the first series' %d: none after StopCarrier", n, first.Sent)
	}
	if r := s.statsMessage().Carrier; r != first {
		t.Fatalf("%+v, want the first series' %+v, not measuring", r, first)
	}
	select {
	case <-link.stop:
		t.Fatal("StopCarrier ended a device's series")
	default:
	}
	s.StopProbes()
}

// A reply to a series that was stopped counts for none: not for the next one either.
func TestAStoppedCarrierSeriesReplyCountsForNone(t *testing.T) {
	s := carrierServer(t)
	old, _ := s.carrier.begin(cloudflare, 3, time.Second)
	at := time.Now()
	s.carrier.mu.Lock()
	old.series.send(0, at)
	s.carrier.mu.Unlock()
	s.StopProbes()
	run, _ := s.carrier.begin(cloudflare, 3, time.Second)
	s.carrier.mu.Lock()
	run.series.send(0, at)
	s.carrier.mu.Unlock()
	s.carrier.reply(old, 0, at.Add(time.Millisecond))
	s.carrier.mu.Lock()
	defer s.carrier.mu.Unlock()
	if old.series.result().Got != 0 || run.series.result().Got != 0 {
		t.Fatal("a stopped series' reply was counted")
	}
}

// The carrier's pings share the devices' ping socket, each with an identifier no waiting ping has.
// A reply to one goes to the series, never into a tunnel, and isn't counted as anyone's data. The
// same identifier from another host is someone else's.
func TestTheCarriersRepliesComeBackOnThePingSocket(t *testing.T) {
	s := carrierServer(t)
	s.pings.waiting, s.pings.of = map[uint16]waitingPing{}, map[netip.Addr]int{}
	run, _ := s.carrier.begin(cloudflare, 2, time.Second)
	at := time.Now()
	s.carrier.mu.Lock()
	run.series.send(0, at)
	run.series.send(1, at)
	s.carrier.mu.Unlock()
	device, _ := s.pings.add(waitingPing{owner: netip.MustParseAddr("10.7.0.2"), dst: cloudflare, at: s.now()}, 64)
	own, ok := s.pings.add(waitingPing{own: run, dst: cloudflare, at: s.now()}, 64)
	if !ok || own == device {
		t.Fatalf("identifiers %d and %d, want two", device, own)
	}
	before := s.Stats()
	s.echoReplied(&icmp.Echo{ID: int(own), Seq: 1, Data: make([]byte, probeData)}, netip.MustParseAddr("1.0.0.1"))
	s.echoReplied(&icmp.Echo{ID: int(own), Seq: 0, Data: make([]byte, probeData)}, cloudflare)
	s.carrier.mu.Lock()
	r := run.series.result()
	s.carrier.mu.Unlock()
	if r.Got != 1 || !run.series.got[0] {
		t.Fatalf("%+v, want the reply from 1.1.1.1 to ping 0 taken, and the other host's not", r)
	}
	if after := s.Stats(); after.Up != before.Up || after.Down != before.Down {
		t.Fatalf("counted up %d down %d, want %d and %d: the carrier's pings are nobody's data", after.Up, after.Down, before.Up, before.Down)
	}
	if _, waiting := s.pings.waiting[device]; !waiting {
		t.Fatal("the device's own ping stopped waiting")
	}
}

// Through the real ping socket: the carrier's pings go out from the iPhone and come back. The
// address is the tests' remote host, which the server reaches on loopback. Like the other ping
// tests it needs the Mac to answer pings to itself, which a firewall in stealth mode doesn't.
func TestTheCarrierIsPingedThroughThePingSocket(t *testing.T) {
	s := carrierServer(t)
	viaLoopback(s)
	if _, err := s.ProbeCarrier(netip.MustParseAddr(remote), 3, 20*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if r := carried(t, s); r.Sent != 3 || r.Got != 3 || r.Target != remote {
		t.Fatalf("%+v, want 3 of 3 answered", r)
	}
}
