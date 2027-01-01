package main

// The connection check on the config page (#524): a device opens /check there and sees what works
// between it and the internet. Two parts of that are here.
//
// The iPhone's side, see Server.Check: whether it reaches the internet, and whether the DNS server
// picked in Settings finds names. Swift starts it when the page asks, and reads the result in the
// stats. It counts for no device, not in the totals and not on the Diagnostics screen. The server
// knows nothing of Only share through a VPN, so Swift cancels a running check before it pauses
// everyone, see CancelCheck.
//
// And the answer at http://10.7.0.1/, see answerConn and the proxy's ServeHTTP and serveSocks. Only
// a tunnel reaches that address, and the proxy answers it itself, so a device that reads "tunnel" or
// "proxy" there has one that works, which no look at recent traffic could tell. It says nothing of
// the device's other traffic: narrowed AllowedIPs, or a proxy only some apps use, leave that out.

import (
	"bufio"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strconv"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

// checkResult is the "check" object in statsMessage. Internet and Names mean something only when
// State is checkDone.
type checkResult struct {
	ID       int    `json:"id"`
	State    string `json:"state"`
	Internet bool   `json:"internet"`
	Names    bool   `json:"names"`
}

const (
	checkRunning   = "running"
	checkDone      = "done"
	checkCancelled = "cancelled"
)

// checkHosts are Cloudflare's, tried in turn: the check page loads its test page from Cloudflare
// too, and they answer on 443 where pings are often dropped.
var checkHosts = []netip.AddrPort{
	netip.MustParseAddrPort("1.1.1.1:443"),
	netip.MustParseAddrPort("1.0.0.1:443"),
}

var checkName = dnsmessage.MustNewName("www.cloudflare.com.")

// checkDialFor is how long each of checkHosts gets. Tests shorten it.
var checkDialFor = 3 * time.Second

// checkIDs numbers the checks across the server's runs, so a result read late from one run isn't
// taken for the next one's.
var checkIDs atomic.Int64

// checkRun is the last check: result under s.mu, and what ends it. end returns only once all the
// check held is closed, also when another call is at it.
type checkRun struct {
	result checkResult
	end    func()
}

// Check starts a check and returns its number, or the running one's: one runs at a time. The result
// comes in the stats.
func (s *Server) Check() (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return 0, errors.New("check: not running")
	}
	if s.checking != nil && s.checking.result.State == checkRunning {
		return s.checking.result.ID, nil
	}
	ctx, task := newHeld(s.ctx)
	task.keeps = true
	ctx = context.WithValue(ctx, ownDoHKey{}, ownDoH{fresh(s.dohClient), fresh(s.dohSpare)})
	run := &checkRun{result: checkResult{ID: int(checkIDs.Add(1)), State: checkRunning}, end: sync.OnceFunc(func() { task.Close() })}
	s.checking = run
	s.looking.Add(1) // under s.mu, so it comes before Close's Wait or not at all
	go s.runCheck(ctx, run)
	return run.result.ID, nil
}

// CancelCheck ends a running check. Like a pause of a device, it returns only once the check's
// sockets are closed and its dials have returned, see newHeld, so nothing of it leaves after. Its
// connections are its own and held from the dial on, see held.keeps, DNS over HTTPS too: on one of
// the devices', a request could still be written, and closing that one would fail their lookups.
// The system's lookups of a name, the DoH server's or the NAT64 prefix's, can't be called back.
func (s *Server) CancelCheck() {
	s.mu.Lock()
	run := s.checking
	if run == nil {
		s.mu.Unlock()
		return
	}
	if run.result.State == checkRunning {
		run.result.State = checkCancelled
	}
	s.mu.Unlock()
	run.end() // for one cancelled before too: that call may still be closing
}

func (s *Server) runCheck(ctx context.Context, run *checkRun) {
	defer s.looking.Done()
	var internet, names bool
	var wg sync.WaitGroup
	wg.Go(func() { internet = s.checkInternet(ctx) })
	wg.Go(func() { names = s.checkNames(ctx) })
	wg.Wait()
	run.end() // before it reads as done, since a cancel after that closes nothing
	s.mu.Lock()
	defer s.mu.Unlock()
	if run.result.State == checkRunning {
		run.result.State, run.result.Internet, run.result.Names = checkDone, internet, names
	}
}

// checkInternet says whether a TCP connection from the iPhone gets through, dialed the way a
// device's is, so the VPN and the carrier's NAT64 count.
func (s *Server) checkInternet(ctx context.Context) bool {
	for _, dst := range checkHosts {
		dialing, cancel := context.WithCancel(ctx)
		timeout := time.AfterFunc(checkDialFor, cancel)
		out, err := s.dialTCP(dialing, dst, func(looking bool) {
			// The time for this address doesn't run while the NAT64 prefix is looked up: the
			// SYN hasn't left yet.
			if looking {
				timeout.Stop()
			} else {
				timeout.Reset(checkDialFor)
			}
		})
		timeout.Stop()
		cancel()
		if err == nil {
			out.Close()
			return true
		}
		if ctx.Err() != nil {
			return false
		}
	}
	return false
}

// checkNames says whether the DNS server finds an address for checkName, asked the way a device's
// UDP lookup is. A and AAAA go at once, and either one is enough. Each lookup has its own time,
// which doesn't run while the NAT64 prefix is looked up, see askPlain: one over them all would.
func (s *Server) checkNames(ctx context.Context) bool {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	var found atomic.Bool
	var wg sync.WaitGroup
	for _, t := range []dnsmessage.Type{dnsmessage.TypeA, dnsmessage.TypeAAAA} {
		query, err := nameQuery(checkName, t)
		if err != nil {
			continue
		}
		wg.Go(func() {
			// A blocking server answers with 0.0.0.0, which finds nothing.
			usable := func(answer []byte) bool { return slices.ContainsFunc(addressesIn(answer), forwardable) }
			answer := s.resolve(ctx, query, false)
			// A server may cut an answer off (TC) for the asker to come again over TCP, as a device
			// does.
			if !usable(answer) && len(answer) >= dnsHeaderLen && answer[2]&0x02 != 0 {
				answer = s.resolve(ctx, query, true)
			}
			if usable(answer) {
				found.Store(true)
				cancel() // the other family isn't waited for
			}
		})
	}
	wg.Wait()
	return found.Load()
}

// routeAddr is where Tether says which way a device reached it.
var routeAddr = netip.AddrPortFrom(dnsAddr.Addr(), 80)

// routeHeaders let the check page, which comes from the iPhone's hotspot address, read the answer,
// and keep a browser from giving an old one.
var routeHeaders = map[string]string{"Access-Control-Allow-Origin": "*", "Cache-Control": "no-store", "Connection": "close",
	"Content-Type": "text/plain"}

// writeRoute answers a GET at routeAddr with the way it came, and says the connection ends.
func writeRoute(w io.Writer, route string) {
	answer := "HTTP/1.1 200 OK\r\nContent-Length: " + strconv.Itoa(len(route)) + "\r\n"
	for name, value := range routeHeaders {
		answer += name + ": " + value + "\r\n"
	}
	io.WriteString(w, answer+"\r\n"+route)
}

// askedRoute says whether r sends a GET, whatever its path.
func askedRoute(r io.Reader) bool {
	req, err := http.ReadRequest(bufio.NewReader(io.LimitReader(r, 8<<10)))
	return err == nil && req.Method == http.MethodGet
}

// answerConn is a device's connection to routeAddr through its tunnel: forwardTCP copies the
// device's side to it as it would to a connection it dialed, as for lookupConn. A GET, whatever its
// path, gets "tunnel", and anything else the connection's end.
func answerConn() net.Conn {
	requestsIn, requestsOut := io.Pipe()
	answersIn, answersOut := io.Pipe()
	go func() {
		if askedRoute(requestsIn) {
			writeRoute(answersOut, "tunnel")
		}
		answersOut.Close()              // the device's side gets a FIN
		io.Copy(io.Discard, requestsIn) // until the connection closes, so no write is left waiting
	}()
	return &dnsConn{answers: answersIn, queries: requestsOut, end: &closer{func() {}}}
}
