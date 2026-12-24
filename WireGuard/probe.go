package main

import (
	"cmp"
	"errors"
	"net/netip"
	"slices"
	"sync"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// A device's link to this iPhone (#378): the server pings the device's tunnel address through its
// tunnel a few times and says how long the replies took, how much that jumps, and how many got lost.
// Each echo request is built here and injected like answerPing's replies, from the server's own
// tunnel address, which every config's AllowedIPs lets in. gVisor hands the device's reply to
// handlePing, which gives it to the series by its source, identifier and sequence. Forwarded pings
// never meet these: their replies come back on the ping socket, see icmp.go.
//
// A device that doesn't answer pings, like Windows with its firewall's defaults, gets the round trip
// gVisor measures on its open TCP connections instead, with no loss figure: nothing to count lost.
// Swift starts a series when a device's screen shows, and stops it when Tether leaves the screen.

const (
	// probeWait is how long a ping's reply is waited for. A later one counts as lost.
	probeWait = time.Second
	// probeData is each ping's data, ping's default size.
	probeData = 56
)

// probeResult is a device's last series, as statsMessage sends it. Measuring is set while a new
// one runs, with the last one's numbers kept. Times are in milliseconds: PingMs is the middle reply,
// JitterMs the mean jump between replies in order, both 0 with no reply. TCPMs and TCPVarMs are
// gVisor's smoothed round trip and its variation on the device's TCP connections, only when no ping
// came back, and 0 with no connection that measured one. At is when it ended, Unix seconds.
type probeResult struct {
	Address   string  `json:"address"`
	Measuring bool    `json:"measuring"`
	Sent      int     `json:"sent"`
	Got       int     `json:"got"`
	PingMs    float64 `json:"pingMs"`
	JitterMs  float64 `json:"jitterMs"`
	TCPMs     float64 `json:"tcpMs"`
	TCPVarMs  float64 `json:"tcpVarMs"`
	At        int64   `json:"at"`
}

// probeSeries is one series' pings and replies, by sequence.
type probeSeries struct {
	ident uint16
	wait  time.Duration
	sent  []time.Time // zero for one not sent
	rtt   []time.Duration
	got   []bool
}

func newProbeSeries(ident uint16, count int, wait time.Duration) *probeSeries {
	return &probeSeries{ident: ident, wait: wait, sent: make([]time.Time, count), rtt: make([]time.Duration, count), got: make([]bool, count)}
}

func (p *probeSeries) send(seq int, at time.Time) { p.sent[seq] = at }

// reply takes the reply to seq that came at. False for a sequence not sent, a duplicate, or a reply
// after the wait.
func (p *probeSeries) reply(seq uint16, at time.Time) bool {
	i := int(seq)
	if i >= len(p.sent) || p.sent[i].IsZero() || p.got[i] {
		return false
	}
	rtt := at.Sub(p.sent[i])
	if rtt < 0 || rtt > p.wait {
		return false
	}
	p.got[i], p.rtt[i] = true, rtt
	return true
}

func (p *probeSeries) result() probeResult {
	var r probeResult
	var rtts []float64
	for i, at := range p.sent {
		if at.IsZero() {
			continue
		}
		r.Sent++
		if p.got[i] {
			rtts = append(rtts, ms(p.rtt[i]))
		}
	}
	r.Got = len(rtts)
	if r.Got == 0 {
		return r
	}
	for i := 1; i < len(rtts); i++ {
		d := rtts[i] - rtts[i-1]
		if d < 0 {
			d = -d
		}
		r.JitterMs += d
	}
	if len(rtts) > 1 {
		r.JitterMs /= float64(len(rtts) - 1)
	}
	r.PingMs = middle(rtts)
	return r
}

func ms(d time.Duration) float64 { return float64(d) / float64(time.Millisecond) }

// middle is the median: one late reply on Wi-Fi power save doesn't drag it, as it drags a mean.
func middle(v []float64) float64 {
	v = slices.Clone(v)
	slices.Sort(v)
	n := len(v)
	if n%2 == 1 {
		return v[n/2]
	}
	return (v[n/2-1] + v[n/2]) / 2
}

// probes are the series running and each device's last result. mu comes after Server.mu, never
// before. The packet path takes only mu, see reply.
type probes struct {
	mu      sync.Mutex
	next    uint16
	running map[netip.Addr]*probeRun
	last    map[netip.Addr]probeResult
	// done counts the series' goroutines, for Close to wait for.
	done sync.WaitGroup
}

type probeRun struct {
	series *probeSeries
	stop   chan struct{}
}

// begin starts a series on device, nil when one runs already.
func (p *probes) begin(device netip.Addr, count int, wait time.Duration) *probeRun {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.running[device] != nil {
		return nil
	}
	if p.running == nil {
		p.running, p.last = map[netip.Addr]*probeRun{}, map[netip.Addr]probeResult{}
	}
	p.next++
	run := &probeRun{series: newProbeSeries(p.next, count, wait), stop: make(chan struct{})}
	p.running[device] = run
	return run
}

// reply gives an echo reply from src to its series. True when it's a series' own, taken or not: a
// duplicate or a late one goes nowhere else either.
func (p *probes) reply(src netip.Addr, ident, seq uint16, at time.Time) bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	run := p.running[src]
	if run == nil || run.series.ident != ident {
		return false
	}
	run.series.reply(seq, at)
	return true
}

// Probe pings the device at target through its tunnel count times, every apart, see probe.go. While
// a series runs on it, another does nothing. A device that's paused, isn't one, or has no recent
// handshake is refused: nothing goes toward a tunnel that's gone, so a probe never makes a
// handshake that keeps a device counted as connected.
func (s *Server) Probe(target netip.Addr, count int, every time.Duration) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return errors.New("not running")
	}
	if s.ownerLocked(target) != target {
		return errors.New("not a device that's let in")
	}
	if at, ok := s.shaken[target]; !ok || s.now().Sub(at) >= onlineWithin {
		return errors.New("not connected")
	}
	run := s.probes.begin(target, count, probeWait)
	if run == nil {
		return nil
	}
	// Under s.mu, which Close takes to set closed before it waits for these.
	s.probes.done.Add(1)
	go func() {
		defer s.probes.done.Done()
		s.runProbe(target, run, every)
	}()
	return nil
}

// forget drops the device's result and ends its series, when its address goes to another key or
// none. Called with s.mu held, as probes.mu comes after it.
func (p *probes) forget(device netip.Addr) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if run := p.running[device]; run != nil {
		close(run.stop)
		delete(p.running, device)
	}
	delete(p.last, device)
}

// StopProbes ends the running series, the carrier's too, when Tether leaves the screen. The last
// results stay.
func (s *Server) StopProbes() {
	s.carrier.end()
	s.probes.mu.Lock()
	defer s.probes.mu.Unlock()
	for device, run := range s.probes.running {
		close(run.stop)
		delete(s.probes.running, device)
	}
}

// pingSeries sends a series' count pings, every apart, until send says no more, then waits for the
// last one's reply. sent is how many send took. ok is false when stop or Close came first, with
// nothing to store. The carrier's series is the same, see carrier.go, but its send takes a ping it
// skips too.
func (s *Server) pingSeries(count int, every, wait time.Duration, stop <-chan struct{}, send func(seq int) bool) (sent int, ok bool) {
	tick := time.NewTicker(every)
	defer tick.Stop()
	waited := func(d <-chan time.Time) bool {
		select {
		case <-d:
			return true
		case <-stop:
		case <-s.ctx.Done():
		}
		return false
	}
	for seq := range count {
		if seq > 0 && !waited(tick.C) {
			return sent, false
		}
		if !send(seq) {
			break // what went out counts
		}
		sent++
	}
	if sent == 0 {
		return 0, true
	}
	return sent, waited(time.After(wait))
}

func (s *Server) runProbe(target netip.Addr, run *probeRun, every time.Duration) {
	p := &s.probes
	// A device paused or removed, or the series stopped, sends no more.
	sent, ok := s.pingSeries(len(run.series.sent), every, run.series.wait, run.stop, func(seq int) bool { return s.sendProbe(target, run, seq) })
	if !ok {
		return
	}
	if sent == 0 {
		// Paused or removed before the first ping: nothing to say, and the last result stays.
		p.mu.Lock()
		defer p.mu.Unlock()
		if p.running[target] == run {
			delete(p.running, target)
		}
		return
	}
	p.mu.Lock()
	r := run.series.result()
	p.mu.Unlock()
	if r.Got == 0 {
		rtt, rttVar := s.tcpRoundTrip(target)
		r.TCPMs, r.TCPVarMs = ms(rtt), ms(rttVar)
	}
	r.Address, r.At = target.String(), s.now().Unix()
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.running[target] == run {
		delete(p.running, target)
		p.last[target] = r
	}
}

// sendProbe sends ping seq of a series to the device at dst, from the server's own tunnel address.
// False once the device is paused or gone, the series stopped, or the server is closing. The time
// is taken right before the ping goes into the tunnel, so building it doesn't count in the round
// trip. probes.mu is held through the injection, so once StopProbes returns no ping of a stopped
// series goes out.
func (s *Server) sendProbe(dst netip.Addr, run *probeRun, seq int) bool {
	packets := echoPacket(header.ICMPv4Echo, dnsAddr.Addr(), dst, run.series.ident, uint16(seq), make([]byte, probeData), s.nextID())
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed || s.ownerLocked(dst) != dst {
		return false
	}
	s.probes.mu.Lock() // after s.mu, as everywhere
	defer s.probes.mu.Unlock()
	if s.probes.running[dst] != run {
		return false
	}
	run.series.send(seq, time.Now())
	for _, p := range packets {
		s.tun.inject(p) // never blocks or locks: a full queue drops
	}
	return true
}

// tcpRoundTrip is gVisor's smoothed round trip and its variation on the device's open TCP
// connections, the smallest connection's. A quiet connection's round trip reads high: the device
// delays its ACK for data that comes alone, up to 200 ms, and that wait goes into the average. The
// smallest is the one closest to the link itself. Zero with none, or before one had data acknowledged.
func (s *Server) tcpRoundTrip(device netip.Addr) (rtt, rttVar time.Duration) {
	want := tcpip.AddrFrom4(device.As4())
	var infos []tcpip.TCPInfoOption
	for _, ep := range s.stack.RegisteredEndpoints() {
		e, ok := ep.(tcpip.Endpoint)
		if !ok {
			continue
		}
		// gVisor plays the far end, so the device is the remote side.
		if info, ok := e.Info().(*stack.TransportEndpointInfo); !ok || info.ID.RemoteAddress != want {
			continue
		}
		var info tcpip.TCPInfoOption
		if e.GetSockOpt(&info) != nil || info.RTT <= 0 {
			continue
		}
		infos = append(infos, info)
	}
	return smallestRoundTrip(infos)
}

// smallestRoundTrip is the round trip and variation of the connection with the smallest, see
// tcpRoundTrip. Zero with none.
func smallestRoundTrip(infos []tcpip.TCPInfoOption) (rtt, rttVar time.Duration) {
	if len(infos) == 0 {
		return 0, 0
	}
	m := slices.MinFunc(infos, func(a, b tcpip.TCPInfoOption) int { return cmp.Compare(a.RTT, b.RTT) })
	return m.RTT, m.RTTVar
}

// probeResults are the devices' results for statsMessage, in address order. A device no longer let
// in has none, see forget. Called with s.mu held.
func (s *Server) probeResultsLocked(addresses []string) []probeResult {
	p := &s.probes
	p.mu.Lock()
	defer p.mu.Unlock()
	out := []probeResult{}
	for _, a := range addresses {
		device := netip.MustParseAddr(a)
		r, done := p.last[device]
		if p.running[device] != nil {
			r.Address, r.Measuring = a, true
		} else if !done {
			continue
		}
		out = append(out, r)
	}
	return out
}
