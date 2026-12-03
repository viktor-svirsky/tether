package main

import (
	"net/netip"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// A series takes the reply to each ping it sent once, by its sequence, within the wait. A
// duplicate, a sequence it never sent and a reply after the wait count for nothing.
func TestAProbeSeriesTakesEachReplyOnce(t *testing.T) {
	at := time.Unix(1_800_000_000, 0)
	ms := func(n int) time.Duration { return time.Duration(n) * time.Millisecond }
	p := newProbeSeries(7, 5, time.Second)
	for seq := range 4 {
		p.send(seq, at.Add(ms(200*seq)))
	}
	if !p.reply(0, at.Add(ms(4))) {
		t.Fatal("the first reply wasn't taken")
	}
	if p.reply(0, at.Add(ms(9))) {
		t.Fatal("a duplicate was taken")
	}
	if p.reply(4, at.Add(ms(900))) || p.reply(60, at.Add(ms(900))) {
		t.Fatal("a reply to a ping never sent was taken")
	}
	if !p.reply(1, at.Add(ms(206))) || !p.reply(2, at.Add(ms(405))) {
		t.Fatal("replies in time weren't taken")
	}
	if p.reply(3, at.Add(ms(600)+time.Second+time.Millisecond)) {
		t.Fatal("a reply after the wait was taken")
	}
	r := p.result()
	if r.Sent != 4 || r.Got != 3 {
		t.Fatalf("sent %d got %d, want 4 and 3: the last one is lost", r.Sent, r.Got)
	}
	// 4, 6 and 5 ms: the middle one, and the jumps 2 and 1 on average.
	if r.PingMs != 5 || r.JitterMs != 1.5 {
		t.Fatalf("ping %v jitter %v, want 5 and 1.5", r.PingMs, r.JitterMs)
	}
}

// The ping is the middle of the replies, so one late reply doesn't drag it, and with an even count
// the two middle ones' mean. Jitter is the mean jump from one reply to the next, in order.
func TestThePingIsTheMiddleReplyAndJitterTheMeanJump(t *testing.T) {
	at := time.Unix(1_800_000_000, 0)
	p := newProbeSeries(1, 4, time.Second)
	for seq, rtt := range []int{4, 6, 5, 20} {
		p.send(seq, at)
		p.reply(uint16(seq), at.Add(time.Duration(rtt)*time.Millisecond))
	}
	r := p.result()
	if r.PingMs != 5.5 || r.JitterMs != 6 {
		t.Fatalf("ping %v jitter %v, want 5.5 and (2+1+15)/3 = 6", r.PingMs, r.JitterMs)
	}
	one := newProbeSeries(1, 3, time.Second)
	one.send(0, at)
	one.reply(0, at.Add(3*time.Millisecond))
	if r := one.result(); r.Sent != 1 || r.Got != 1 || r.PingMs != 3 || r.JitterMs != 0 {
		t.Fatalf("one reply: %+v, want its ping and no jitter", r)
	}
}

// No reply at all is every ping lost, with no ping or jitter.
func TestNoReplyIsEveryPingLost(t *testing.T) {
	p := newProbeSeries(1, 3, time.Second)
	for seq := range 3 {
		p.send(seq, time.Unix(1_800_000_000, 0))
	}
	if r := p.result(); r.Sent != 3 || r.Got != 0 || r.PingMs != 0 || r.JitterMs != 0 {
		t.Fatalf("%+v, want 3 sent, none back", r)
	}
}

// A reply is the series' only from the device it pings, with its identifier.
func TestAProbeReplyIsMatchedBySourceAndIdentifier(t *testing.T) {
	var p probes
	device := netip.MustParseAddr("10.7.0.2")
	run := p.begin(device, 3, time.Second)
	at := time.Now()
	p.mu.Lock()
	run.series.send(0, at)
	run.series.send(1, at)
	ident := run.series.ident
	p.mu.Unlock()
	if p.reply(netip.MustParseAddr("10.7.0.3"), ident, 0, at) {
		t.Fatal("taken from another device")
	}
	if p.reply(device, ident+1, 0, at) {
		t.Fatal("taken with another identifier")
	}
	if !p.reply(device, ident, 0, at) {
		t.Fatal("its own reply wasn't taken")
	}
	if !p.reply(device, ident, 0, at) {
		t.Fatal("a duplicate of its own is still the series', so it goes nowhere else")
	}
	p.mu.Lock()
	got := run.series.result().Got
	p.mu.Unlock()
	if got != 1 {
		t.Fatalf("got %d, want the duplicate not counted", got)
	}
}

// probed waits for the series on device to finish and returns its result.
func probed(t *testing.T, s *Server, device string) probeResult {
	t.Helper()
	var last probeResult
	if !waitFor(10*time.Second, func() bool {
		for _, r := range s.statsMessage().Probes {
			if r.Address == device {
				last = r
				return !r.Measuring
			}
		}
		return false
	}) {
		t.Fatalf("the series on %s never finished: %+v", device, last)
	}
	return last
}

// shaken has the device make its handshake, with a ping to the server's own address, and has the
// server read it, so the device counts as connected.
func shaken(t *testing.T, s *Server, c *client) {
	t.Helper()
	if _, err := pingFrom(c, "10.7.0.1", 0, []byte("hi"), 5*time.Second); err != nil {
		t.Fatal(err)
	}
	s.readHandshakes()
}

// The server pings a connected device through its tunnel, the device's own stack answers, and the
// result says how long that took. Nothing of it counts as the device's data.
func TestTheServerPingsADeviceThroughItsTunnel(t *testing.T) {
	s, c := setup(t)
	shaken(t, s, c)
	before := s.Stats()
	device := netip.MustParseAddr("10.7.0.2")
	if err := s.Probe(device, 5, 20*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	r := probed(t, s, "10.7.0.2")
	if r.Sent != 5 || r.Got != 5 || r.PingMs <= 0 || r.TCPMs != 0 || r.At == 0 {
		t.Fatalf("%+v, want 5 of 5 answered with a ping, and no TCP round trip needed", r)
	}
	if after := s.Stats(); after.Up != before.Up || after.Down != before.Down {
		t.Fatalf("counted up %d down %d, want %d and %d: the pings are Tether's, not the device's", after.Up, after.Down, before.Up, before.Down)
	}
}

// A second series while one runs does nothing, and a new one later starts again, keeping the last
// result while it measures.
func TestASecondProbeWhileOneRunsIsANoOp(t *testing.T) {
	s, c := setup(t)
	shaken(t, s, c)
	device := netip.MustParseAddr("10.7.0.2")
	if err := s.Probe(device, 3, 50*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if err := s.Probe(device, 40, 50*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if r := probed(t, s, "10.7.0.2"); r.Sent != 3 {
		t.Fatalf("sent %d, want the first series' 3", r.Sent)
	}
	if err := s.Probe(device, 20, time.Second); err != nil {
		t.Fatal(err)
	}
	r := s.statsMessage().Probes[0]
	if !r.Measuring || r.Sent != 3 || r.Got != 3 {
		t.Fatalf("%+v, want measuring with the last result kept", r)
	}
	s.StopProbes()
}

// A device that isn't connected, paused or unknown isn't pinged: nothing goes toward a tunnel
// that's gone, so a probe never makes a handshake that keeps a device counted as connected.
func TestADeviceThatIsntConnectedIsntPinged(t *testing.T) {
	s, c := setup(t)
	device := netip.MustParseAddr("10.7.0.2")
	if err := s.Probe(device, 3, 10*time.Millisecond); err == nil {
		t.Fatal("pinged a device with no handshake yet")
	}
	shaken(t, s, c)
	if err := s.Probe(netip.MustParseAddr("10.7.0.9"), 3, 10*time.Millisecond); err == nil {
		t.Fatal("pinged an address no device has")
	}
	// The handshake is old by the server's clock: the device is gone.
	clockOf(s).ahead(onlineWithin + time.Minute)
	s.readHandshakes()
	if err := s.Probe(device, 3, 10*time.Millisecond); err == nil {
		t.Fatal("pinged a device whose handshake is old")
	}
	if p := s.statsMessage().Probes; len(p) != 0 {
		t.Fatalf("results %+v, want none", p)
	}
	if st := s.Stats(); len(st.Connected) != 0 {
		t.Fatalf("connected %v, want none", st.Connected)
	}
	clockOf(s).ahead(0)
	s.readHandshakes()
	if err := s.SetPeers([]Peer{{PublicKey: s.keyOf(device), Address: device, Paused: true}}); err != nil {
		t.Fatal(err)
	}
	if err := s.Probe(device, 3, 10*time.Millisecond); err == nil {
		t.Fatal("pinged a paused device")
	}
}

// A device paused while its series runs gets no more pings, and what went out is what counts.
// Once it's removed its result goes too.
func TestAPausedDevicesSeriesEnds(t *testing.T) {
	s, c := setup(t)
	shaken(t, s, c)
	device := netip.MustParseAddr("10.7.0.2")
	key := s.keyOf(device)
	if err := s.Probe(device, 40, 50*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	time.Sleep(120 * time.Millisecond)
	if err := s.SetPeers([]Peer{{PublicKey: key, Address: device, Paused: true}}); err != nil {
		t.Fatal(err)
	}
	if r := probed(t, s, "10.7.0.2"); r.Sent == 0 || r.Sent >= 40 {
		t.Fatalf("sent %d, want the ones before the pause", r.Sent)
	}
	if err := s.SetPeers(nil); err != nil {
		t.Fatal(err)
	}
	if p := s.statsMessage().Probes; len(p) != 0 {
		t.Fatalf("results %+v of a removed device", p)
	}
}

// StopProbes, when Tether leaves the screen, ends a running series and keeps the last result.
// Close ends one too, and waits for it.
func TestStopAndCloseEndASeries(t *testing.T) {
	s, c := setup(t)
	shaken(t, s, c)
	device := netip.MustParseAddr("10.7.0.2")
	if err := s.Probe(device, 2, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	first := probed(t, s, "10.7.0.2")
	if err := s.Probe(device, 40, time.Second); err != nil {
		t.Fatal(err)
	}
	s.StopProbes()
	if p := s.statsMessage().Probes; len(p) != 1 || p[0] != first {
		t.Fatalf("results %+v, want the first series' %+v, not measuring", p, first)
	}
	if err := s.Probe(device, 40, time.Second); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { s.Close(); close(done) }()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("Close waited for the series to run out")
	}
}

// dropPings has the device's own stack drop every ping that reaches it, like Windows' firewall.
func dropPings(t *testing.T, c *client) {
	ipt := deviceStack(c).IPTables()
	table := ipt.GetTable(stack.FilterID, false)
	at := table.BuiltinChains[stack.Input]
	drop := stack.Rule{
		Filter: stack.IPHeaderFilter{Protocol: header.ICMPv4ProtocolNumber, CheckProtocol: true},
		Target: &stack.DropTarget{NetworkProtocol: header.IPv4ProtocolNumber},
	}
	table.Rules = append(table.Rules[:at], append([]stack.Rule{drop}, table.Rules[at:]...)...)
	for i := range table.BuiltinChains {
		if i != int(stack.Input) && table.BuiltinChains[i] != stack.HookUnset && table.BuiltinChains[i] >= at {
			table.BuiltinChains[i]++
		}
		if table.Underflows[i] != stack.HookUnset && table.Underflows[i] >= at {
			table.Underflows[i]++
		}
	}
	ipt.ReplaceTable(stack.FilterID, table, false)
}

// A device that doesn't answer pings, with a TCP connection open, gets the round trip gVisor
// measures on that connection instead. One with no connection gets nothing but its lost pings.
func TestADeviceThatDoesntAnswerPingsGetsItsTCPRoundTrip(t *testing.T) {
	s, c := setup(t)
	shaken(t, s, c)
	dropPings(t, c)
	if _, err := pingFrom(c, "10.7.0.1", 1, []byte("hi"), 300*time.Millisecond); err == nil {
		t.Fatal("the device still takes ping replies: the firewall rule isn't on")
	}
	device := netip.MustParseAddr("10.7.0.2")
	if err := s.Probe(device, 3, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if r := probed(t, s, "10.7.0.2"); r.Sent != 3 || r.Got != 0 || r.TCPMs != 0 {
		t.Fatalf("%+v, want 3 lost and no round trip without a connection", r)
	}
	dev, far := connectPair(t, c)
	if err := talk(dev, far, "hello"); err != nil {
		t.Fatal(err)
	}
	if err := s.Probe(device, 3, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if r := probed(t, s, "10.7.0.2"); r.Got != 0 || r.TCPMs <= 0 {
		t.Fatalf("%+v, want the connection's round trip", r)
	}
}

// A series that sent nothing, its device paused before the first ping, stores no result: the screen
// would say the device answered none of 0 pings. The last real result stays.
func TestASeriesThatSentNothingStoresNoResult(t *testing.T) {
	s, c := setup(t)
	shaken(t, s, c)
	device := netip.MustParseAddr("10.7.0.2")
	if err := s.Probe(device, 2, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	first := probed(t, s, "10.7.0.2")
	if err := s.SetPeers([]Peer{{PublicKey: s.keyOf(device), Address: device, Paused: true}}); err != nil {
		t.Fatal(err)
	}
	// As if the pause came between Probe's check and the first ping.
	run := s.probes.begin(device, 3, 10*time.Millisecond)
	s.runProbe(device, run, 10*time.Millisecond)
	if p := s.statsMessage().Probes; len(p) != 1 || p[0] != first {
		t.Fatalf("results %+v, want only the first series' %+v", p, first)
	}
}

// Once StopProbes returns, no ping of a stopped series goes out, the first included: Tether has
// left the screen (#385).
func TestNoPingGoesOutAfterStopProbes(t *testing.T) {
	s, c := setup(t)
	shaken(t, s, c)
	device := netip.MustParseAddr("10.7.0.2")
	run := s.probes.begin(device, 3, 10*time.Millisecond)
	s.StopProbes()
	s.runProbe(device, run, 10*time.Millisecond)
	s.probes.mu.Lock()
	defer s.probes.mu.Unlock()
	if r := run.series.result(); r.Sent != 0 {
		t.Fatalf("%d pings sent after the series was stopped", r.Sent)
	}
}

// A tunnel address given to another key doesn't show the old device's link: its result is gone, and
// a series still running for it ends.
func TestANewDeviceAtAnAddressDoesntGetTheOldOnesLink(t *testing.T) {
	s, c := setup(t)
	shaken(t, s, c)
	device := netip.MustParseAddr("10.7.0.2")
	if err := s.Probe(device, 2, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	probed(t, s, "10.7.0.2")
	run := s.probes.begin(device, 3, time.Second)
	_, pub := keyPair(t)
	if err := s.SetPeers([]Peer{{PublicKey: pub, Address: device}}); err != nil {
		t.Fatal(err)
	}
	if p := s.statsMessage().Probes; len(p) != 0 {
		t.Fatalf("results %+v for the new device", p)
	}
	select {
	case <-run.stop:
	default:
		t.Fatal("the old device's series still runs")
	}
}

// The TCP round trip reads only the device's own connections.
// With two connections, the quiet one's delayed ACKs read high: the fallback is the smaller.
func TestTheTCPRoundTripIsTheSmallestConnections(t *testing.T) {
	busy := tcpip.TCPInfoOption{RTT: 4 * time.Millisecond, RTTVar: time.Millisecond}
	quiet := tcpip.TCPInfoOption{RTT: 200 * time.Millisecond, RTTVar: 50 * time.Millisecond}
	for _, infos := range [][]tcpip.TCPInfoOption{{busy, quiet}, {quiet, busy}} {
		if rtt, rttVar := smallestRoundTrip(infos); rtt != busy.RTT || rttVar != busy.RTTVar {
			t.Errorf("%v %v from %+v, want the busy connection's %v %v", rtt, rttVar, infos, busy.RTT, busy.RTTVar)
		}
	}
	if rtt, rttVar := smallestRoundTrip(nil); rtt != 0 || rttVar != 0 {
		t.Errorf("%v %v with no connection", rtt, rttVar)
	}
}

func TestTheTCPRoundTripIsTheDevicesOwn(t *testing.T) {
	s, a, _ := setupTwo(t)
	dev, far := connectPair(t, a)
	if err := talk(dev, far, "hello"); err != nil {
		t.Fatal(err)
	}
	if rtt, _ := s.tcpRoundTrip(netip.MustParseAddr("10.7.0.3")); rtt != 0 {
		t.Fatalf("%v for the device with no connection", rtt)
	}
	if rtt, _ := s.tcpRoundTrip(netip.MustParseAddr("10.7.0.2")); rtt <= 0 {
		t.Fatal("no round trip for the device with one")
	}
}

// The ping to a device leaves the forwarded pings alone: a device's ping to the internet still
// goes through while the server pings it.
func TestAProbeLeavesForwardedPingsAlone(t *testing.T) {
	s, c := setup(t)
	shaken(t, s, c)
	if err := s.Probe(netip.MustParseAddr("10.7.0.2"), 10, 20*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	for seq := range 3 {
		if _, err := pingFrom(c, remote, seq, []byte("out"), 5*time.Second); err != nil {
			t.Fatalf("ping %d: %v", seq, err)
		}
	}
	if r := probed(t, s, "10.7.0.2"); r.Got != 10 {
		t.Fatalf("%+v, want every probe answered", r)
	}
}
