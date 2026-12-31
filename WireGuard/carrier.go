package main

import (
	"errors"
	"fmt"
	"math"
	"net/netip"
	"sync"
	"time"

	"golang.org/x/net/icmp"
	"golang.org/x/net/ipv4"
)

// The carrier (#378): the server pings an address on the internet from the iPhone itself, the way
// it pings a device (probe.go), and says how long the replies took, how much that jumps and how many
// got lost. Swift picks the address, the DNS server the devices' lookups go to, and starts a series
// when Tether comes on screen while sharing. StopProbes ends it when Tether leaves the screen, and
// StopCarrier, alone, when Home goes behind another screen.
//
// The pings go out on the devices' ping socket (icmp.go), each with an identifier no waiting ping
// has, so a device pinging the same address never takes a reply of these or the other way round.
// receivePings hands their replies to the series. IPv4 only, like the devices' pings, and not
// through NAT64 yet: an iPhone with no IPv4 route says so in the result instead.
//
// A ping that can't be sent is skipped, counted neither sent nor lost: that's Tether's socket, not
// the link. No route is the link, though: before any ping went out it ends the series as no route,
// and after, each such ping counts as sent and lost.

// carrierWait is how long a ping's reply is waited for. A busy cellular link holds packets in its
// queues for longer than the hotspot does, see probeWait.
const carrierWait = 2 * time.Second

// carrierResult is the last series to the carrier's side, as statsMessage sends it. Series is its
// number, counted from 1 in each server's run, so Swift knows what it knew as that series started.
// Measuring is set while a new one runs, with its number in Running and the last one's numbers and
// target kept. NoRoute says the iPhone had no route for
// the first ping, so none went out: on an IPv6-only carrier without a CLAT, or with no connection. Times are in milliseconds,
// as in probeResult. All zero, with At 0, before a series ended.
type carrierResult struct {
	Series    int     `json:"series"`
	Running   int     `json:"running"` // 0 with none
	Target    string  `json:"target"`
	Measuring bool    `json:"measuring"`
	Sent      int     `json:"sent"`
	Got       int     `json:"got"`
	PingMs    float64 `json:"pingMs"`
	JitterMs  float64 `json:"jitterMs"`
	NoRoute   bool    `json:"noRoute"`
	At        int64   `json:"at"`
}

// carrierProbe is the series running and the last result. mu comes after Server.mu, never before,
// and nothing under it takes Server.mu: it's held while a ping is written, see sendCarrierPing.
type carrierProbe struct {
	mu      sync.Mutex
	running *carrierRun
	last    carrierResult
	count   int // series started, the last one's number
}

// out is set once a ping went out, and noRoute when the first one couldn't for lack of a route.
type carrierRun struct {
	n       int
	target  netip.Addr
	series  *probeSeries
	stop    chan struct{}
	out     bool
	noRoute bool
	told    bool // a ping that couldn't be sent was logged: once a series is enough
}

// begin starts a series to target and returns its number, or nil and the running one's number when
// one runs already.
func (c *carrierProbe) begin(target netip.Addr, count int, wait time.Duration) (*carrierRun, int) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.running != nil {
		return nil, c.running.n
	}
	c.count++
	c.running = &carrierRun{n: c.count, target: target, series: newProbeSeries(0, count, wait), stop: make(chan struct{})}
	return c.running, c.count
}

// end ends the running series, if any. The last result stays.
func (c *carrierProbe) end() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.running != nil {
		close(c.running.stop)
		c.running = nil
	}
}

// reply gives the reply to ping seq of run, which came at, to the series if it still runs.
func (c *carrierProbe) reply(run *carrierRun, seq uint16, at time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.running == run {
		run.series.reply(seq, at)
	}
}

// result is the last series', measuring while one runs.
func (c *carrierProbe) result() carrierResult {
	c.mu.Lock()
	defer c.mu.Unlock()
	r := c.last
	if c.running != nil {
		r.Measuring, r.Running = true, c.running.n
	}
	return r
}

// ProbeCarrier pings target from the iPhone count times, every apart, see carrier.go, and returns the
// series' number. While a series runs, another does nothing, and the running one's number comes back.
func (s *Server) ProbeCarrier(target netip.Addr, count int, every time.Duration) (int, error) {
	if s.barred(target) {
		return 0, fmt.Errorf("carrier: %v is on the Wi-Fi network", target)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return 0, errors.New("not running")
	}
	run, n := s.carrier.begin(target, count, s.carrierWait)
	if run == nil {
		return n, nil
	}
	// Under s.mu, which Close takes to set closed before it waits for these, like a device's series.
	s.probes.done.Add(1)
	go func() {
		defer s.probes.done.Done()
		s.runCarrier(run, every)
	}()
	return n, nil
}

// StopCarrier ends the carrier's series alone, when Home goes behind another screen: a device's
// link, measured on its own screen, goes on. The last result stays.
func (s *Server) StopCarrier() {
	s.carrier.end()
}

func (s *Server) runCarrier(run *carrierRun, every time.Duration) {
	// Here, with no lock held: opening the socket takes s.mu.
	s.pings.once.Do(s.startPinging)
	c := &s.carrier
	if _, ok := s.pingSeries(len(run.series.sent), every, run.series.wait, run.stop, func(seq int) bool { return s.sendCarrierPing(run, seq) }); !ok {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.running != run {
		return
	}
	c.running = nil
	p := run.series.result()
	if p.Sent == 0 && !run.noRoute {
		return // nothing went out, for a reason the log has: the last result stays
	}
	c.last = carrierResult{Series: run.n, Target: run.target.String(), Sent: p.Sent, Got: p.Got, PingMs: p.PingMs, JitterMs: p.JitterMs,
		NoRoute: run.noRoute, At: s.now().Unix()}
}

// sendCarrierPing sends ping seq of a series, see carrier.go for one that can't be sent. False once
// the series was stopped, or ended with no route before any ping went out. carrier.mu is held through
// the write, so once StopProbes returns no ping of a stopped series goes out, and a reply can't come
// before its time is taken. The time is taken before the ping is built: microseconds, nothing next to
// a carrier's round trip.
func (s *Server) sendCarrierPing(run *carrierRun, seq int) bool {
	c := &s.carrier
	// First, and only then the carrier's lock and the time: a device's ping being written holds this
	// one up, which is no part of its round trip, and the replies to earlier ones need that lock.
	s.pings.writing.Lock()
	c.mu.Lock()
	if c.running != run {
		c.mu.Unlock()
		s.pings.writing.Unlock()
		return false
	}
	run.series.send(seq, time.Now())
	err := s.ownPing(run, seq)
	if err == nil || (noRoute(err) && run.out) {
		run.out = true
	} else {
		run.series.sent[seq] = time.Time{}
		run.noRoute = noRoute(err)
	}
	tell := err != nil && !noRoute(err) && !run.told
	if tell {
		run.told = true
	}
	c.mu.Unlock()
	s.pings.writing.Unlock()
	if tell {
		s.notice("ping to the carrier's side: %v", err) // after the lock: notice can take s.mu
	}
	return !run.noRoute
}

// sendOwnPing writes ping seq of the carrier's series to the ping socket, under an identifier of its
// own, see receivePings. Called with pings.writing and carrier.mu held, so it never takes s.mu.
func (s *Server) sendOwnPing(run *carrierRun, seq int) error {
	if s.pings.conn.Load() == nil {
		return errors.New("no ping socket")
	}
	// A series is 50 pings at most, see probeCarrier, so it needs no cap of its own.
	id, ok := s.pings.add(waitingPing{own: run, dst: run.target, at: s.now()}, math.MaxInt)
	if !ok {
		return errors.New("every identifier is waiting")
	}
	b, err := (&icmp.Message{Type: ipv4.ICMPTypeEcho, Body: &icmp.Echo{ID: int(id), Seq: seq, Data: make([]byte, probeData)}}).Marshal(nil)
	if err == nil {
		err = s.writePingLocked(b, s.toNet(netip.AddrPortFrom(run.target, 0)).Addr(), s.egress.now())
	}
	if err != nil {
		s.pings.take(id, run.target, s.now())
	}
	return err
}
