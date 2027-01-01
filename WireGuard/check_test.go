package main

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// The connection check on the config page (#524), see check.go. The iPhone's two addresses and
// its DNS server are stood in for on loopback.

// checkDials has s's TCP dials go as dial says, and returns the addresses dialed so far.
func checkDials(s *Server, dial func(ctx context.Context, address string) error) func() []string {
	var mu sync.Mutex
	var dialed []string
	s.mu.Lock() // the check reads it after taking s.mu, so the race detector sees the order (#250)
	defer s.mu.Unlock()
	s.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
		mu.Lock()
		dialed = append(dialed, address)
		mu.Unlock()
		if err := dial(ctx, address); err != nil {
			return nil, err
		}
		near, far := net.Pipe()
		far.Close()
		return near, nil
	}
	return func() []string {
		mu.Lock()
		defer mu.Unlock()
		return slices.Clone(dialed)
	}
}

func answersAll(context.Context, string) error { return nil }

// hangs is a dial that waits until it's called off, like one to a server that drops SYNs.
func hangs(ctx context.Context, _ string) error {
	<-ctx.Done()
	return ctx.Err()
}

// dnsAnswer is a DNS server's answer to query, with what answer gives for its type, TC set when
// cut. Nil for a query it can't read.
func dnsAnswer(query []byte, answer func(dnsmessage.Type) (dnsmessage.RCode, []netip.Addr), cut bool) []byte {
	var p dnsmessage.Parser
	h, err := p.Start(query)
	if err != nil {
		return nil
	}
	q, err := p.Question()
	if err != nil {
		return nil
	}
	rcode, addrs := answer(q.Type)
	b := dnsmessage.NewBuilder(nil, dnsmessage.Header{ID: h.ID, Response: true, RCode: rcode, Truncated: cut})
	b.StartQuestions()
	b.Question(q)
	b.StartAnswers()
	for _, a := range addrs {
		rh := dnsmessage.ResourceHeader{Name: q.Name, Class: dnsmessage.ClassINET, TTL: 60}
		if a.Is4() {
			b.AResource(rh, dnsmessage.AResource{A: a.As4()})
		} else {
			b.AAAAResource(rh, dnsmessage.AAAAResource{AAAA: a.As16()})
		}
	}
	m, err := b.Finish()
	if err != nil {
		return nil
	}
	return m
}

// udpDNS is a DNS server on UDP only, answering each question with what answer gives for its type,
// TC set when cut. asked counts the queries.
func udpDNS(t *testing.T, answer func(dnsmessage.Type) (dnsmessage.RCode, []netip.Addr), cut ...bool) (at netip.AddrPort, asked *atomic.Int32) {
	t.Helper()
	c, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	asked = new(atomic.Int32)
	go func() {
		buf := make([]byte, 2048)
		for {
			n, from, err := c.ReadFrom(buf)
			if err != nil {
				return
			}
			m := dnsAnswer(buf[:n], answer, len(cut) > 0 && cut[0])
			if m == nil {
				continue
			}
			asked.Add(1)
			c.WriteTo(m, from)
		}
	}()
	return netip.MustParseAddrPort(viaRemote(c.LocalAddr().String())), asked
}

// found answers A lookups with an address and AAAA with none.
func found(t dnsmessage.Type) (dnsmessage.RCode, []netip.Addr) {
	if t == dnsmessage.TypeA {
		return dnsmessage.RCodeSuccess, []netip.Addr{netip.MustParseAddr("192.0.2.1")}
	}
	return dnsmessage.RCodeSuccess, nil
}

// checkServer is a server whose check reaches both addresses and whose DNS server answers.
func checkServer(t *testing.T) (*Server, func() []string) {
	t.Helper()
	s := startAlone(t)
	viaLoopback(s)
	dialed := checkDials(s, answersAll)
	at, _ := udpDNS(t, found)
	s.SetDNS(&dnsUpstream{udp: []netip.AddrPort{at}})
	return s, dialed
}

// startCheck starts one and returns its number.
func startCheck(t *testing.T, s *Server) int {
	t.Helper()
	id, err := s.Check()
	if err != nil || id == 0 {
		t.Fatalf("check %d, %v", id, err)
	}
	return id
}

// checked waits for check id to be over, and returns what the stats say of it.
func checked(t *testing.T, s *Server, id int) checkResult {
	t.Helper()
	var r *checkResult
	if !waitFor(scaled(10*time.Second), func() bool {
		r = s.statsMessage().Check
		return r != nil && r.ID == id && r.State != checkRunning
	}) {
		t.Fatalf("check %d isn't over: %+v", id, r)
	}
	return *r
}

// shortCheckDials gives each of the check's addresses less time, for a test that waits it out.
func shortCheckDials(t *testing.T, d time.Duration) {
	old := checkDialFor
	checkDialFor = d
	t.Cleanup(func() { checkDialFor = old })
}

func TestACheckThatPasses(t *testing.T) {
	s, dialed := checkServer(t)
	id := startCheck(t, s)
	if r := checked(t, s, id); r != (checkResult{ID: id, State: checkDone, Internet: true, Names: true}) {
		t.Fatalf("result %+v", r)
	}
	if got := dialed(); !slices.Equal(got, []string{"1.1.1.1:443"}) {
		t.Fatalf("dialed %v", got)
	}
	// Tether's own work counts for no device, not in the totals and not on the Diagnostics screen.
	st := s.statsMessage()
	if st.Up != 0 || st.Down != 0 || st.Proxy.Up != 0 || st.Proxy.Down != 0 ||
		st.Diag.TCPTried != 0 || st.Diag.TCPFailed != 0 || st.Diag.UDPFailed != 0 {
		t.Fatalf("counted %+v", st)
	}
}

func TestACheckTriesTheSecondAddress(t *testing.T) {
	for name, first := range map[string]func(context.Context, string) error{
		"refused": func(context.Context, string) error { return errors.New("refused") },
		"silent":  hangs,
	} {
		t.Run(name, func(t *testing.T) {
			shortCheckDials(t, scaled(300*time.Millisecond))
			s, _ := checkServer(t)
			dialed := checkDials(s, func(ctx context.Context, address string) error {
				if address == "1.1.1.1:443" {
					return first(ctx, address)
				}
				return nil
			})
			if r := checked(t, s, startCheck(t, s)); !r.Internet {
				t.Fatalf("result %+v", r)
			}
			if got := dialed(); !slices.Equal(got, []string{"1.1.1.1:443", "1.0.0.1:443"}) {
				t.Fatalf("dialed %v", got)
			}
		})
	}
}

func TestACheckWithNoInternet(t *testing.T) {
	s, _ := checkServer(t)
	dialed := checkDials(s, func(context.Context, string) error { return errors.New("no route to the internet") })
	r := checked(t, s, startCheck(t, s))
	if r.State != checkDone || r.Internet || !r.Names {
		t.Fatalf("result %+v", r)
	}
	if got := dialed(); len(got) != 2 {
		t.Fatalf("dialed %v", got)
	}
	if st := s.statsMessage(); st.Diag.TCPTried != 0 || st.Diag.TCPFailed != 0 || st.Diag.LastError != "" {
		t.Fatalf("counted on the Diagnostics screen: %+v", st.Diag)
	}
}

func TestWhatCountsAsANameFound(t *testing.T) {
	addr := netip.MustParseAddr
	for name, c := range map[string]struct {
		rcode    dnsmessage.RCode
		a, aaaa  []netip.Addr
		resolves bool
	}{
		"A":         {a: []netip.Addr{addr("192.0.2.1")}, resolves: true},
		"AAAA only": {aaaa: []netip.Addr{addr("2001:db8::1")}, resolves: true},
		"SERVFAIL":  {rcode: dnsmessage.RCodeServerFailure},
		"NXDOMAIN":  {rcode: dnsmessage.RCodeNameError},
		"empty":     {},
		// What a blocking server answers with.
		"0.0.0.0": {a: []netip.Addr{addr("0.0.0.0")}, aaaa: []netip.Addr{netip.IPv6Unspecified()}},
	} {
		t.Run(name, func(t *testing.T) {
			s, _ := checkServer(t)
			at, asked := udpDNS(t, func(q dnsmessage.Type) (dnsmessage.RCode, []netip.Addr) {
				if q == dnsmessage.TypeA {
					return c.rcode, c.a
				}
				return c.rcode, c.aaaa
			})
			s.SetDNS(&dnsUpstream{udp: []netip.AddrPort{at}})
			if r := checked(t, s, startCheck(t, s)); r.Names != c.resolves || !r.Internet {
				t.Fatalf("result %+v", r)
			}
			if !c.resolves && asked.Load() != 2 {
				t.Fatalf("%d queries, want A and AAAA", asked.Load())
			}
		})
	}
}

// Looking up the carrier's NAT64 prefix isn't the DNS server's time here either, as for a device's
// lookup, see askPlain.
func TestASlowNAT64PrefixDoesntFailTheNames(t *testing.T) {
	s, _ := checkServer(t)
	withoutIPv4(s)
	checkDials(s, answersAll)
	s.plainTimeout, s.lookupTimeout = scaled(100*time.Millisecond), scaled(300*time.Millisecond)
	hold := 2 * s.lookupTimeout
	s.mu.Lock() // the server reads it after taking s.mu, so the race detector sees the order (#250)
	s.nat64.lookup = func(context.Context) (netip.Prefix, error) {
		time.Sleep(hold)
		return carrierNAT64, nil
	}
	s.mu.Unlock()
	if r := checked(t, s, startCheck(t, s)); !r.Names {
		t.Fatalf("result %+v", r)
	}
}

func TestACheckWithASilentDNSServer(t *testing.T) {
	s, _ := checkServer(t)
	p := newPlain(t, 1)
	p.silent.Store(true)
	s.lookupTimeout, s.plainTimeout = scaled(300*time.Millisecond), scaled(100*time.Millisecond)
	viaPlain(s, p)
	if r := checked(t, s, startCheck(t, s)); r.Names || !r.Internet {
		t.Fatalf("result %+v", r)
	}
}

func TestACheckAsksTheDoHServer(t *testing.T) {
	for name, c := range map[string]struct {
		path     string
		resolves bool
	}{
		"answers": {"/abc123", true},
		"refuses": {"/another", false},
	} {
		t.Run(name, func(t *testing.T) {
			s, _ := checkServer(t)
			d := newDoH(t, 1)
			viaDoH(s, d)
			s.SetDNS(&dnsUpstream{doh: d.URL + c.path})
			if r := checked(t, s, startCheck(t, s)); r.Names != c.resolves {
				t.Fatalf("result %+v", r)
			}
		})
	}
}

// The check asks the way a device's lookup does, so a paused proxy doesn't fail it.
func TestACheckFindsNamesWithTheProxyPaused(t *testing.T) {
	s, _ := checkServer(t)
	s.SetProxy(true, true)
	if r := checked(t, s, startCheck(t, s)); !r.Names || !r.Internet {
		t.Fatalf("result %+v", r)
	}
}

func TestOneCheckAtATime(t *testing.T) {
	s, _ := checkServer(t)
	release := make(chan struct{})
	dialed := checkDials(s, func(ctx context.Context, _ string) error {
		select {
		case <-release:
			return nil
		case <-ctx.Done():
			return ctx.Err()
		}
	})
	id := startCheck(t, s)
	if again := startCheck(t, s); again != id {
		t.Fatalf("a second check %d started while %d ran", again, id)
	}
	if r := s.statsMessage().Check; r == nil || *r != (checkResult{ID: id, State: checkRunning}) {
		t.Fatalf("while it runs the stats say %+v", r)
	}
	close(release)
	checked(t, s, id)
	if got := dialed(); len(got) != 1 {
		t.Fatalf("dialed %v", got)
	}
	if next := startCheck(t, s); next <= id {
		t.Fatalf("the next check is %d, after %d", next, id)
	}
}

// A new run of the server numbers its checks after the last run's, so a result read late isn't
// taken for the new one's.
func TestCheckNumbersGoOnAcrossRuns(t *testing.T) {
	s, _ := checkServer(t)
	first := startCheck(t, s)
	s.Close()
	s2, _ := checkServer(t)
	if r := s2.statsMessage().Check; r != nil {
		t.Fatalf("a new server has a check: %+v", r)
	}
	if next := startCheck(t, s2); next <= first {
		t.Fatalf("the new run's check is %d, after %d", next, first)
	}
}

// CancelCheck is what Swift calls before it pauses everyone: once it returns, nothing of the check
// is on its way out, and nothing more goes out.
func TestCancellingACheckEndsItsDials(t *testing.T) {
	s, _ := checkServer(t)
	p := newPlain(t, 1)
	p.silent.Store(true)
	s.lookupTimeout, s.plainTimeout = time.Minute, scaled(200*time.Millisecond)
	viaPlain(s, p, newPlain(t, 1))
	var returned atomic.Bool
	dialing := make(chan struct{}, 2)
	dialed := checkDials(s, func(ctx context.Context, _ string) error {
		dialing <- struct{}{}
		<-ctx.Done()
		time.Sleep(100 * time.Millisecond) // a SYN about to leave
		returned.Store(true)
		return ctx.Err()
	})
	id := startCheck(t, s)
	<-dialing
	p.waitAsked(t)
	s.CancelCheck()
	if !returned.Load() {
		t.Fatal("CancelCheck returned while the dial was still on its way")
	}
	if r := s.statsMessage().Check; r == nil || *r != (checkResult{ID: id, State: checkCancelled}) {
		t.Fatalf("the stats say %+v", r)
	}
	time.Sleep(2 * s.plainTimeout) // past when the backup DNS server would be asked
	if got := dialed(); len(got) != 1 {
		t.Fatalf("dialed %v after the cancel", got)
	}
	s.looking.Wait()
	if r := s.statsMessage().Check; r.State != checkCancelled {
		t.Fatalf("once it ended the stats say %+v", r)
	}
}

func TestCancellingWithNothingRunningChangesNothing(t *testing.T) {
	s, _ := checkServer(t)
	s.CancelCheck()
	if r := s.statsMessage().Check; r != nil {
		t.Fatalf("the stats say %+v", r)
	}
	id := startCheck(t, s)
	want := checked(t, s, id)
	s.CancelCheck()
	if r := s.statsMessage().Check; *r != want {
		t.Fatalf("a finished check became %+v", r)
	}
}

// Stop ends a check wherever it is, and waits for it.
func TestStopEndsACheck(t *testing.T) {
	for name, stuck := range map[string]func(t *testing.T, s *Server) (reached <-chan struct{}){
		"the first dial": func(t *testing.T, s *Server) <-chan struct{} {
			reached := make(chan struct{}, 2)
			checkDials(s, func(ctx context.Context, address string) error {
				reached <- struct{}{}
				return hangs(ctx, address)
			})
			return reached
		},
		"the second dial": func(t *testing.T, s *Server) <-chan struct{} {
			reached := make(chan struct{}, 2)
			checkDials(s, func(ctx context.Context, address string) error {
				if address == "1.1.1.1:443" {
					return errors.New("refused")
				}
				reached <- struct{}{}
				return hangs(ctx, address)
			})
			return reached
		},
		"the NAT64 prefix": func(t *testing.T, s *Server) <-chan struct{} {
			reached := make(chan struct{}, 2)
			checkDials(s, func(context.Context, string) error { return unreachable("connect") })
			s.mu.Lock()
			defer s.mu.Unlock()
			s.nat64.lookup = func(ctx context.Context) (netip.Prefix, error) {
				reached <- struct{}{}
				<-ctx.Done()
				return netip.Prefix{}, ctx.Err()
			}
			return reached
		},
		"a UDP lookup": func(t *testing.T, s *Server) <-chan struct{} {
			p := newPlain(t, 1)
			p.silent.Store(true)
			s.lookupTimeout = time.Minute
			viaPlain(s, p)
			reached := make(chan struct{}, 2)
			go func() { <-p.asked; reached <- struct{}{} }()
			return reached
		},
		"a DoH lookup": func(t *testing.T, s *Server) <-chan struct{} {
			d := newDoH(t, 1)
			d.holding(t)
			viaDoH(s, d)
			s.lookupTimeout = time.Minute
			applyDNS(s)
			reached := make(chan struct{}, 2)
			go func() { <-d.asked; reached <- struct{}{} }()
			return reached
		},
	} {
		t.Run(name, func(t *testing.T) {
			shortCheckDials(t, time.Minute)
			s, _ := checkServer(t)
			reached := stuck(t, s)
			startCheck(t, s)
			<-reached
			// Stats reads go on while it closes.
			stop := make(chan struct{})
			var reading sync.WaitGroup
			reading.Go(func() {
				for {
					select {
					case <-stop:
						return
					default:
						s.statsMessage()
					}
				}
			})
			closed := make(chan struct{})
			go func() { s.Close(); close(closed) }()
			select {
			case <-closed:
			case <-time.After(scaled(10 * time.Second)):
				t.Fatal("Close didn't return")
			}
			close(stop)
			reading.Wait()
			if _, err := s.Check(); err == nil {
				t.Fatal("a stopped server started a check")
			}
			// And the next run starts one at once.
			next, _ := checkServer(t)
			if r := checked(t, next, startCheck(t, next)); !r.Internet || !r.Names {
				t.Fatalf("after the restart %+v", r)
			}
		})
	}
}

// getRoute asks for url through client, and returns the status, headers and body.
func getRoute(t *testing.T, client *http.Client, url string) (int, http.Header, string) {
	t.Helper()
	client.Timeout = fetchTimeout()
	resp, err := client.Get(url)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp.StatusCode, resp.Header, string(b)
}

func throughTunnel(c *client) *http.Client {
	return &http.Client{Transport: &http.Transport{DialContext: c.net.DialContext, DisableKeepAlives: true}}
}

func wantRoute(t *testing.T, status int, header http.Header, body, route string) {
	t.Helper()
	if status != http.StatusOK || body != route {
		t.Fatalf("got %d %q, want 200 %q", status, body, route)
	}
	if header.Get("Access-Control-Allow-Origin") != "*" || header.Get("Cache-Control") != "no-store" {
		t.Fatalf("headers %v", header)
	}
}

// slowClose is a connection that takes a while to close, so a test sees whether someone waited.
type slowClose struct {
	net.Conn
	closed atomic.Bool
}

func (c *slowClose) Close() error {
	time.Sleep(50 * time.Millisecond)
	err := c.Conn.Close()
	c.closed.Store(true)
	return err
}

// cutOffCheck is a check server whose DNS server cuts every UDP answer off, with what udp gives, and
// answers over TCP with what tcp gives, never when tcp is nil. conns returns the TCP connections
// that asked it.
func cutOffCheck(t *testing.T, udp, tcp func(dnsmessage.Type) (dnsmessage.RCode, []netip.Addr)) (s *Server, conns func() []*slowClose) {
	t.Helper()
	s, _ = checkServer(t)
	at, _ := udpDNS(t, udp, true)
	s.SetDNS(&dnsUpstream{udp: []netip.AddrPort{at}})
	var mu sync.Mutex
	var asked []*slowClose
	s.mu.Lock()
	s.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
		near, far := net.Pipe()
		if strings.HasSuffix(address, ":443") {
			far.Close()
			return near, nil
		}
		conn := &slowClose{Conn: near}
		go func() {
			defer far.Close()
			var size [2]byte
			if _, err := io.ReadFull(far, size[:]); err != nil {
				return
			}
			query := make([]byte, binary.BigEndian.Uint16(size[:]))
			if _, err := io.ReadFull(far, query); err != nil {
				return
			}
			mu.Lock()
			asked = append(asked, conn)
			mu.Unlock()
			if tcp == nil {
				io.Copy(io.Discard, far)
				return
			}
			m := dnsAnswer(query, tcp, false)
			far.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(m))), m...))
		}()
		return conn, nil
	}
	s.mu.Unlock()
	return s, func() []*slowClose {
		mu.Lock()
		defer mu.Unlock()
		return slices.Clone(asked)
	}
}

// nothing answers with no address.
func nothing(dnsmessage.Type) (dnsmessage.RCode, []netip.Addr) { return dnsmessage.RCodeSuccess, nil }

// bothFound answers A and AAAA lookups with an address each.
func bothFound(t dnsmessage.Type) (dnsmessage.RCode, []netip.Addr) {
	if t == dnsmessage.TypeA {
		return found(t)
	}
	return dnsmessage.RCodeSuccess, []netip.Addr{netip.MustParseAddr("2001:db8::1")}
}

// A server may cut a UDP answer off for the asker to come again over TCP, which devices do (#524).
func TestACheckAsksAgainOverTCPForACutOffAnswer(t *testing.T) {
	for name, tc := range map[string]struct {
		udp, tcp       func(dnsmessage.Type) (dnsmessage.RCode, []netip.Addr)
		names, overTCP bool
	}{
		"found over TCP":               {nothing, found, true, true},
		"nothing over TCP either":      {nothing, nothing, false, true},
		"an address in the cut answer": {bothFound, nothing, true, false},
		"no answer over TCP, in time":  {nothing, nil, false, true},
	} {
		t.Run(name, func(t *testing.T) {
			s, conns := cutOffCheck(t, tc.udp, tc.tcp)
			s.mu.Lock()
			s.lookupTimeout = scaled(500 * time.Millisecond)
			s.mu.Unlock()
			if r := checked(t, s, startCheck(t, s)); r.State != checkDone || r.Names != tc.names {
				t.Fatalf("result %+v", r)
			}
			if asked := len(conns()) > 0; asked != tc.overTCP {
				t.Fatalf("asked over TCP: %v", asked)
			}
		})
	}
}

// The lookup over TCP is the check's too: a cancel returns only once its connections are closed.
func TestCancellingACheckClosesItsLookupsOverTCPFirst(t *testing.T) {
	s, conns := cutOffCheck(t, nothing, nil)
	startCheck(t, s)
	if !waitFor(scaled(5*time.Second), func() bool { return len(conns()) == 2 }) {
		t.Fatalf("%d lookups over TCP", len(conns()))
	}
	s.CancelCheck()
	for _, c := range conns() {
		if !c.closed.Load() {
			t.Fatal("cancelled with a lookup's connection still open")
		}
	}
}

// wire is where s's TCP connections leave by, in place of s.dial, with the :443 ones answered at
// once. It says what left, and can keep it from leaving.
type wire struct {
	mu    sync.Mutex
	conns []*wireConn
	// shut, while not nil, keeps every write until it's closed, or the connection is.
	shut   chan struct{}
	waits  chan struct{} // gets one for each write kept
	writes int           // the ones that left
}

type wireConn struct {
	net.Conn
	w      *wire
	ended  chan struct{} // its Close was called
	end    sync.Once
	closed atomic.Bool // and is over
}

func (c *wireConn) Write(b []byte) (int, error) {
	c.w.mu.Lock()
	shut := c.w.shut
	c.w.mu.Unlock()
	if shut != nil {
		c.w.waits <- struct{}{}
		select {
		case <-shut:
		case <-c.ended:
			return 0, net.ErrClosed
		}
	}
	n, err := c.Conn.Write(b)
	if n > 0 {
		c.w.mu.Lock()
		c.w.writes++
		c.w.mu.Unlock()
	}
	return n, err
}

// Close takes a while, so a test sees whether someone waited for it.
func (c *wireConn) Close() (err error) {
	c.end.Do(func() {
		close(c.ended)
		time.Sleep(50 * time.Millisecond)
		err = c.Conn.Close()
		c.closed.Store(true)
	})
	return err
}

func (w *wire) shutIt() {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.shut = make(chan struct{})
}

// openIt lets what was kept go, and returns how many writes leave in the time after.
func (w *wire) openIt() int {
	w.mu.Lock()
	before := w.writes
	if w.shut != nil {
		close(w.shut)
		w.shut = nil
	}
	w.mu.Unlock()
	time.Sleep(scaled(100 * time.Millisecond))
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.writes - before
}

// made is how many connections were dialed, and how many of them are open.
func (w *wire) made() (all, open int) {
	w.mu.Lock()
	defer w.mu.Unlock()
	for _, c := range w.conns {
		if !c.closed.Load() {
			open++
		}
	}
	return len(w.conns), open
}

func (w *wire) conn(c net.Conn) net.Conn {
	w.mu.Lock()
	defer w.mu.Unlock()
	conn := &wireConn{Conn: c, w: w, ended: make(chan struct{})}
	w.conns = append(w.conns, conn)
	return conn
}

// wiredDoH is a check server asking d through the clients a server starts with, over HTTP/1.1 or
// HTTP/2.
func wiredDoH(t *testing.T, d *dohServer, http1 bool) (*Server, *wire) {
	t.Helper()
	s, _ := checkServer(t)
	w := &wire{waits: make(chan struct{}, 100)}
	s.mu.Lock()
	for _, c := range []*http.Client{s.dohClient, s.dohSpare} {
		tr := c.Transport.(*http.Transport)
		tr.TLSClientConfig = d.Client().Transport.(*http.Transport).TLSClientConfig.Clone()
		if http1 {
			tr.Protocols = new(http.Protocols)
			tr.Protocols.SetHTTP1(true)
		}
	}
	s.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
		if strings.HasSuffix(address, ":443") {
			near, far := net.Pipe()
			far.Close()
			return near, nil
		}
		c, err := new(net.Dialer).DialContext(ctx, network, address)
		if err != nil {
			return nil, err
		}
		return w.conn(c), nil
	}
	s.lookupTimeout = time.Minute // no second request beside a slow one
	s.mu.Unlock()
	s.SetDNS(&dnsUpstream{doh: d.URL + "/abc123"})
	return s, w
}

func await(t *testing.T, c <-chan struct{}, what string) {
	t.Helper()
	select {
	case <-c:
	case <-time.After(scaled(10 * time.Second)):
		t.Fatal(what)
	}
}

func eachHTTP(t *testing.T, f func(t *testing.T, http1 bool)) {
	for name, http1 := range map[string]bool{"HTTP/1.1": true, "HTTP/2": false} {
		t.Run(name, func(t *testing.T) { f(t, http1) })
	}
}

// Once a cancel returns, nothing of the check's DNS over HTTPS leaves, with no device on the server
// whose pause would end it, and the devices' lookups at the same server go on (#524).
func TestCancellingACheckEndsItsDoHFirst(t *testing.T) {
	cancelled := func(t *testing.T, s *Server, w *wire, devices int) {
		t.Helper()
		began := time.Now()
		s.CancelCheck()
		if took := time.Since(began); took > scaled(time.Second) {
			t.Errorf("the cancel took %v", took)
		}
		if _, open := w.made(); open != devices {
			t.Errorf("%d connections open after the cancel, want %d", open, devices)
		}
		if n := w.openIt(); n != 0 {
			t.Errorf("%d writes left after the cancel", n)
		}
	}
	t.Run("in the TLS handshake", func(t *testing.T) {
		eachHTTP(t, func(t *testing.T, http1 bool) {
			s, w := wiredDoH(t, newDoH(t, 1), http1)
			w.shutIt()
			startCheck(t, s)
			await(t, w.waits, "no handshake began")
			cancelled(t, s, w, 0)
		})
	})
	t.Run("waiting for its answers", func(t *testing.T) {
		eachHTTP(t, func(t *testing.T, http1 bool) {
			d := newDoH(t, 1)
			d.holding(t)
			s, w := wiredDoH(t, d, http1)
			startCheck(t, s)
			waitAsked(t, d)
			waitAsked(t, d)
			w.shutIt()
			cancelled(t, s, w, 0)
		})
	})
	t.Run("beside a device's lookup", func(t *testing.T) {
		eachHTTP(t, func(t *testing.T, http1 bool) {
			d := newDoH(t, 1)
			s, w := wiredDoH(t, d, http1)
			lookup := func(id uint16) bool {
				return len(addressesIn(s.resolve(s.ctx, lookupFor(t, id, "example.com.", 0), false))) == 1
			}
			// One leaves a connection open, and another waits for its answer on it.
			if !lookup(1) {
				t.Fatal("no answer before the check")
			}
			waitAsked(t, d)
			d.holding(t)
			answered := make(chan bool, 1)
			go func() { answered <- lookup(2) }()
			waitAsked(t, d)
			devices, _ := w.made()
			w.shutIt()
			startCheck(t, s)
			await(t, w.waits, "the check wrote nothing")
			cancelled(t, s, w, devices)
			d.release()
			select {
			case ok := <-answered:
				if !ok {
					t.Error("the device's lookup failed")
				}
			case <-time.After(answerWait):
				t.Error("the device's lookup got no answer")
			}
			if !lookup(3) {
				t.Error("no answer after the cancel")
			}
		})
	})
	// The check's request goes out on a connection a device's lookup left open.
	t.Run("with a connection left open", func(t *testing.T) {
		eachHTTP(t, func(t *testing.T, http1 bool) {
			s, w := wiredDoH(t, newDoH(t, 1), http1)
			if s.resolve(s.ctx, lookupFor(t, 1, "example.com.", 0), false) == nil {
				t.Fatal("no answer before the check")
			}
			w.shutIt()
			startCheck(t, s)
			await(t, w.waits, "the check wrote nothing")
			cancelled(t, s, w, 1)
			if s.resolve(s.ctx, lookupFor(t, 2, "example.com.", 0), false) == nil {
				t.Error("no answer after the cancel")
			}
		})
	})
}

// A finished check can't be cancelled any more, so it leaves no connection that could send.
func TestAFinishedCheckLeavesNoConnection(t *testing.T) {
	eachHTTP(t, func(t *testing.T, http1 bool) {
		s, w := wiredDoH(t, newDoH(t, 1), http1)
		if r := checked(t, s, startCheck(t, s)); !r.Names {
			t.Fatalf("result %+v", r)
		}
		if all, open := w.made(); all == 0 || open != 0 {
			t.Fatalf("%d of its %d connections are open", open, all)
		}
	})
}

// A dial can connect just as the check is cancelled. That connection is closed before the cancel
// returns, as its end would leave too.
func TestCancellingACheckClosesAConnectionJustMade(t *testing.T) {
	for name, upstream := range map[string]*dnsUpstream{
		"the internet": nil, "DNS over TCP": nil, "DNS over HTTPS": {doh: "https://127.0.0.1:9/abc123"},
	} {
		t.Run(name, func(t *testing.T) {
			s, _ := cutOffCheck(t, nothing, nil)
			if upstream != nil {
				s.SetDNS(upstream)
			}
			w := &wire{waits: make(chan struct{}, 100)}
			dialing := make(chan struct{}, 10)
			s.mu.Lock()
			s.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
				near, far := net.Pipe()
				if internet := strings.HasSuffix(address, ":443"); internet != (name == "the internet") {
					if internet {
						far.Close()
						return near, nil
					}
					return nil, errors.New("refused")
				}
				t.Cleanup(func() { far.Close() })
				dialing <- struct{}{}
				<-ctx.Done()
				return w.conn(near), nil
			}
			s.mu.Unlock()
			startCheck(t, s)
			await(t, dialing, "nothing was dialed")
			s.CancelCheck()
			if all, open := w.made(); all == 0 || open != 0 {
				t.Fatalf("%d of %d connections open after the cancel", open, all)
			}
		})
	}
}

// The check's connections end with a reset: after a FIN the kernel would still send what the far end
// hasn't acknowledged, past a cancel.
func TestACheckResetsItsConnections(t *testing.T) {
	s, _ := checkServer(t)
	target, accepted := acceptOne(t)
	s.mu.Lock()
	s.dial = func(ctx context.Context, network, _ string) (net.Conn, error) {
		return toLoopback(ctx, network, target)
	}
	s.mu.Unlock()
	if r := checked(t, s, startCheck(t, s)); !r.Internet {
		t.Fatalf("result %+v", r)
	}
	far := <-accepted
	defer far.Close()
	far.SetReadDeadline(time.Now().Add(scaled(5 * time.Second)))
	if _, err := far.Read(make([]byte, 1)); !errors.Is(err, syscall.ECONNRESET) {
		t.Fatalf("the far end read %v, want a reset", err)
	}
}

// A lookup over TCP that has its answer is closing its connection as the cancel comes, which waits
// for that too.
func TestCancellingACheckWaitsForAConnectionBeingClosed(t *testing.T) {
	s, _ := cutOffCheck(t, nothing, nothing)
	w := &wire{waits: make(chan struct{}, 100)}
	s.mu.Lock()
	answering := s.dial
	s.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
		if strings.HasSuffix(address, ":443") {
			return nil, hangs(ctx, address) // so the check still runs
		}
		c, err := answering(ctx, network, address)
		if err != nil {
			return nil, err
		}
		return w.conn(c), nil
	}
	s.mu.Unlock()
	startCheck(t, s)
	if !waitFor(scaled(5*time.Second), func() bool { all, _ := w.made(); return all == 2 }) {
		t.Fatal("no lookups over TCP")
	}
	for _, c := range w.conns {
		await(t, c.ended, "the lookup isn't over")
	}
	s.CancelCheck()
	if _, open := w.made(); open != 0 {
		t.Fatalf("%d connections open after the cancel", open)
	}
}

// A second cancel, while the first is still closing, returns only once that's done too.
func TestASecondCancelWaitsForTheFirst(t *testing.T) {
	s, _ := checkServer(t)
	dialing := make(chan struct{})
	var once sync.Once
	var ended atomic.Bool
	checkDials(s, func(ctx context.Context, _ string) error {
		once.Do(func() { close(dialing) })
		<-ctx.Done()
		time.Sleep(dialWaitMax / 4) // slow to end, but waited for
		ended.Store(true)
		return ctx.Err()
	})
	startCheck(t, s)
	await(t, dialing, "no dial")
	first := make(chan struct{})
	go func() {
		defer close(first)
		s.CancelCheck()
	}()
	if !waitFor(scaled(5*time.Second), func() bool { return s.statsMessage().Check.State == checkCancelled }) {
		t.Fatal("not cancelled")
	}
	if ended.Load() {
		t.Fatal("the first was done already, so this shows nothing")
	}
	s.CancelCheck()
	if !ended.Load() {
		t.Error("the second returned with the dial still going")
	}
	<-first
}

// The NAT64 prefix is looked up for every device, so a cancel neither ends that nor waits for it.
// The check dials nothing once it's in.
func TestCancellingACheckLeavesTheNAT64LookupAlone(t *testing.T) {
	s, _ := checkServer(t)
	looking, free := make(chan struct{}, 2), make(chan struct{})
	dialed := checkDials(s, func(context.Context, string) error { return unreachable("connect") })
	s.mu.Lock()
	s.nat64.lookup = func(context.Context) (netip.Prefix, error) {
		looking <- struct{}{}
		<-free
		return wellKnownNAT64, nil
	}
	s.mu.Unlock()
	startCheck(t, s)
	await(t, looking, "no lookup of the prefix")
	began := time.Now()
	s.CancelCheck()
	if took := time.Since(began); took > scaled(500*time.Millisecond) {
		t.Errorf("the cancel took %v", took)
	}
	before := len(dialed())
	close(free)
	s.looking.Wait()
	if n := len(dialed()) - before; n != 0 {
		t.Errorf("%d dials after the cancel", n)
	}
}

// A SOCKS5 client reaches Tether's own address too: Chrome names it, Firefox and curl send it as an
// IPv4 address. It's answered as the HTTP proxy answers it, and counted the same way: not at all.
func TestTheProxyAnswersForItselfOverSOCKS(t *testing.T) {
	s, proxy := proxyOn(t)
	dialed := checkDials(s, answersAll)
	name := append([]byte{5, socksConnect, 0, socksName, 8}, "10.7.0.1\x00\x50"...)
	address := []byte{5, socksConnect, 0, socksIPv4, 10, 7, 0, 1, 0, 80}
	connect := func(request []byte) net.Conn {
		t.Helper()
		conn := socksHello(t, proxy)
		if rep, _, ok := socksSend(conn, request); !ok || rep != socksOK {
			t.Fatalf("CONNECT got %d, %v", rep, ok)
		}
		return conn
	}
	for _, request := range [][]byte{address, name} {
		conn := connect(request)
		fmt.Fprint(conn, "GET / HTTP/1.1\r\nHost: 10.7.0.1\r\n\r\n")
		r := bufio.NewReader(conn)
		resp, err := http.ReadResponse(r, nil)
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(resp.Body)
		wantRoute(t, resp.StatusCode, resp.Header, string(body), "proxy")
		if !ended(conn, r) {
			t.Fatal("left open")
		}
	}
	// Anything but a GET gets the connection's end, as through a tunnel.
	conn := connect(address)
	fmt.Fprint(conn, "POST / HTTP/1.1\r\nHost: 10.7.0.1\r\nContent-Length: 0\r\n\r\n")
	if b, _ := io.ReadAll(conn); len(b) != 0 {
		t.Fatalf("a POST got %q", b)
	}
	if st := s.statsMessage().Proxy; len(st.Served) != 0 || st.Up != 0 || st.Down != 0 {
		t.Fatalf("counted %+v", st)
	}
	if _, rep := socksConnectTo(t, proxy, "10.7.0.1:443"); rep != socksNotAllowed {
		t.Fatalf("another port got %d", rep)
	}
	if got := dialed(); len(got) != 0 {
		t.Fatalf("dialed %v", got)
	}
	// A pause ends one still waiting to ask, and refuses the next.
	waiting := connect(address)
	s.SetProxy(true, true)
	fmt.Fprint(waiting, "GET / HTTP/1.1\r\nHost: 10.7.0.1\r\n\r\n")
	if b, _ := io.ReadAll(waiting); len(b) != 0 {
		t.Fatalf("paused, got %q", b)
	}
	if _, rep := socksConnectTo(t, proxy, "10.7.0.1:80"); rep != socksNotAllowed {
		t.Fatalf("paused, CONNECT got %d", rep)
	}
}

// The check page's proof that the device's tunnel works: nothing else answers at 10.7.0.1.
func TestTheTunnelAnswersForItself(t *testing.T) {
	s, c := setup(t)
	dialed := checkDials(s, answersAll)
	for _, url := range []string{"http://10.7.0.1/", "http://10.7.0.1/etc/passwd?x=1"} {
		status, header, body := getRoute(t, throughTunnel(c), url)
		wantRoute(t, status, header, body, "tunnel")
	}
	if got := dialed(); len(got) != 0 {
		t.Fatalf("dialed %v", got)
	}
	// It's the device's own traffic, as a lookup is.
	if !waitFor(5*time.Second, func() bool { return s.Stats().Down > 0 }) {
		t.Fatal("not counted for the device")
	}
	if st := s.statsMessage(); st.Diag.TCPTried != 0 {
		t.Fatalf("counted as a connection to the internet: %+v", st.Diag)
	}
}

func TestAPausedDeviceGetsNoAnswerForItsRoute(t *testing.T) {
	s, c := setup(t)
	pause(t, s, true)
	ctx, cancel := context.WithTimeout(context.Background(), scaled(time.Second))
	defer cancel()
	if conn, err := c.net.DialContext(ctx, "tcp", "10.7.0.1:80"); err == nil {
		conn.Close()
		t.Fatal("a paused device connected")
	}
}

// The proxy answers the same address itself, and dials nothing for it.
func TestTheProxyAnswersForItself(t *testing.T) {
	s, proxy := proxyOn(t)
	dialed := checkDials(s, answersAll)
	for _, url := range []string{"http://10.7.0.1/", "http://10.7.0.1:80/anything"} {
		status, header, body := getRoute(t, viaProxy(proxy), url)
		wantRoute(t, status, header, body, "proxy")
	}
	// Its answer is no proof the internet answered, so the client isn't marked served.
	if st := s.statsMessage().Proxy; len(st.Served) != 0 || st.Up != 0 || st.Down != 0 {
		t.Fatalf("counted %+v", st)
	}
	if _, _, status := tunnel(t, proxy, "10.7.0.1:80"); status == http.StatusOK {
		t.Fatal("CONNECT to Tether's address")
	}
	if got := dialed(); len(got) != 0 {
		t.Fatalf("dialed %v", got)
	}
	s.SetProxy(true, true)
	status, _, body := getRoute(t, viaProxy(proxy), "http://10.7.0.1/")
	if status != http.StatusForbidden || strings.TrimSpace(body) == "proxy" {
		t.Fatalf("a paused proxy answered %d %q", status, body)
	}
}
