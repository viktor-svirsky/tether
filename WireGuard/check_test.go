package main

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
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

// udpDNS is a DNS server on UDP only, answering each question with what answer gives for its type.
// asked counts the queries.
func udpDNS(t *testing.T, answer func(dnsmessage.Type) (dnsmessage.RCode, []netip.Addr)) (at netip.AddrPort, asked *atomic.Int32) {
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
			var p dnsmessage.Parser
			h, err := p.Start(buf[:n])
			if err != nil {
				continue
			}
			q, err := p.Question()
			if err != nil {
				continue
			}
			asked.Add(1)
			rcode, addrs := answer(q.Type)
			b := dnsmessage.NewBuilder(nil, dnsmessage.Header{ID: h.ID, Response: true, RCode: rcode})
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
				continue
			}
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

// The check page's proof that the device's requests go through its tunnel: nothing else answers at
// 10.7.0.1.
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
