package main

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"slices"
	"sort"
	"strings"
	"testing"
	"time"
)

// configJSON is a configMessage with these keys and addresses, as WireGuardServer.swift sends it.
func configJSON(v int, keys [][]byte, addresses []string) string {
	var peers []string
	for i, a := range addresses {
		peers = append(peers, fmt.Sprintf(`{"key":%q,"address":%q}`, base64.StdEncoding.EncodeToString(keys[i]), a))
	}
	return fmt.Sprintf(`{"v":%d,"peers":[%s]}`, v, strings.Join(peers, ","))
}

func key(b byte) []byte {
	k := make([]byte, 32)
	k[0] = b
	return k
}

func TestParseConfig(t *testing.T) {
	peers, _, _, _, err := parseConfig(configJSON(1, [][]byte{key(1), key(7)}, []string{"10.7.0.2", "10.7.0.3"}))
	if err != nil || len(peers) != 2 || peers[1].PublicKey[0] != 7 || peers[1].Address.String() != "10.7.0.3" {
		t.Fatalf("%+v %v", peers, err)
	}
	if peers, _, _, _, err := parseConfig(`{"v":1,"peers":[]}`); err != nil || len(peers) != 0 {
		t.Fatalf("no devices is fine: %v %v", peers, err)
	}
	if _, _, _, _, err := parseConfig(`{"v":1,"peers":[],"paused":[]}`); err != nil {
		t.Fatalf("a key this version doesn't know is skipped, so one can be added without a new version: %v", err)
	}
	refused := map[string]string{
		"another version":           configJSON(2, [][]byte{key(1)}, []string{"10.7.0.2"}),
		"no version":                `{"peers":[]}`,
		"no peers":                  `{"v":1}`,
		"not JSON":                  `10.7.0.2`,
		"a short key":               configJSON(1, [][]byte{make([]byte, 31)}, []string{"10.7.0.2"}),
		"a key that isn't base64":   `{"v":1,"peers":[{"key":"not base64!","address":"10.7.0.2"}]}`,
		"a bad address":             configJSON(1, [][]byte{key(1)}, []string{"nonsense"}),
		"anything after an address": configJSON(1, [][]byte{key(1)}, []string{"10.7.0.2 router"}),
		"a repeated key":            configJSON(1, [][]byte{key(1), key(1)}, []string{"10.7.0.2", "10.7.0.3"}),
		"a repeated address":        configJSON(1, [][]byte{key(1), key(2)}, []string{"10.7.0.2", "10.7.0.2"}),
		"the DNS address":           configJSON(1, [][]byte{key(1)}, []string{"10.7.0.1"}),
		"outside the tunnel":        configJSON(1, [][]byte{key(1)}, []string{"10.8.0.2"}),
		"an IPv6 address":           configJSON(1, [][]byte{key(1)}, []string{"fd00::2"}),
	}
	for what, js := range refused {
		if _, _, _, _, err := parseConfig(js); err == nil {
			t.Errorf("%s should be refused: %s", what, js)
		}
	}
}

// A paused device is sent with "paused": true. One without the key, from before there was one, isn't.
func TestParseConfigReadsPaused(t *testing.T) {
	js := fmt.Sprintf(`{"v":1,"peers":[{"key":%q,"address":"10.7.0.2","paused":true},{"key":%q,"address":"10.7.0.3"}]}`,
		base64.StdEncoding.EncodeToString(key(1)), base64.StdEncoding.EncodeToString(key(2)))
	peers, _, _, _, err := parseConfig(js)
	if err != nil || len(peers) != 2 || !peers[0].Paused || peers[1].Paused {
		t.Fatalf("%+v %v", peers, err)
	}
}

// exported makes s the server the exports use, for one test.
func exported(t *testing.T, s *Server) {
	mu.Lock()
	server = s
	mu.Unlock()
	t.Cleanup(func() {
		mu.Lock()
		server = nil
		mu.Unlock()
	})
}

func TestConfigureWithNoServerDoesNothing(t *testing.T) {
	if err := configure(configJSON(1, [][]byte{key(1)}, []string{"10.7.0.2"})); err != nil {
		t.Fatalf("Swift sends the devices again with each start, so there's nothing to do: %v", err)
	}
	if err := configure(`{"v":9,"peers":[]}`); err == nil {
		t.Fatal("a list it can't read is an error even with no server")
	}
}

func TestConfigureReplacesTheDevices(t *testing.T) {
	s, _ := setup(t)
	exported(t, s)
	if err := configure(configJSON(1, [][]byte{key(1), key(2)}, []string{"10.7.0.5", "10.7.0.6"})); err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(s.addresses(), " "); got != "10.7.0.5 10.7.0.6" {
		t.Fatalf("devices %q, want the two configured", got)
	}
}

// Swift says where its config page listens as each listener gets ready, and "" once it fails or
// stops. A new server opens it nowhere until then, and an address it can't read closes it
// everywhere rather than leaving the last ones open (#27).
func TestSetPageOpensPort80WhereThePageListens(t *testing.T) {
	s := startAlone(t)
	exported(t, s)
	if got := *s.page.Load(); len(got) != 0 {
		t.Fatalf("a new server opens the page at %v before Swift says it listens", got)
	}
	if err := setPage("172.20.10.1,2607:fb90:1:2::5"); err != nil {
		t.Fatal(err)
	}
	want := []netip.AddrPort{netip.MustParseAddrPort("172.20.10.1:80"), netip.MustParseAddrPort("[2607:fb90:1:2::5]:80")}
	if got := *s.page.Load(); !slices.Equal(got, want) {
		t.Fatalf("the page is at %v, want %v", got, want)
	}
	if err := setPage(""); err != nil || len(*s.page.Load()) != 0 {
		t.Fatalf("the page stopped and is still at %v: %v", *s.page.Load(), err)
	}
	setPage("172.20.10.1")
	if err := setPage("172.20.10.1,nonsense"); err == nil || len(*s.page.Load()) != 0 {
		t.Fatalf("an address it can't read left the page at %v: %v", *s.page.Load(), err)
	}
}

func TestSetPageWithNoServerDoesNothing(t *testing.T) {
	if err := setPage("172.20.10.1"); err != nil {
		t.Fatalf("a new server starts with the page nowhere, so there's nothing to do: %v", err)
	}
	if err := setPage("nonsense"); err == nil {
		t.Fatal("an address it can't read is an error even with no server")
	}
}

func TestStatsWithNoServerAreNone(t *testing.T) {
	for _, fresh := range []bool{false, true} {
		if js, ok := statsJSON(fresh); ok {
			t.Fatalf("stats %s with no server", js)
		}
	}
}

// The stats serve the handshakes as of the last read, which comes a second after one at the
// soonest, see noticeHandshake. Fresh stats read them first, so a device that has just connected
// is connected in them (#388). setup's clock never fires that read on its own.
func TestFreshStatsReadTheHandshakesFirst(t *testing.T) {
	s, c := setup(t)
	exported(t, s)
	if _, err := fetch(t, c, tcpServer(t, 10)); err != nil {
		t.Fatal(err)
	}
	connected := func(fresh bool) bool {
		js, ok := statsJSON(fresh)
		if !ok {
			t.Fatal("no stats from a running server")
		}
		var m statsMessage
		if err := json.Unmarshal([]byte(js), &m); err != nil {
			t.Fatal(err)
		}
		return len(m.Peers) == 1 && m.Peers[0].Connected
	}
	if connected(false) {
		t.Fatal("connected before the handshakes were read again: the test shows nothing")
	}
	if !connected(true) {
		t.Fatal("fresh stats don't show the device that just connected")
	}
}

// The stats Swift reads, from a server with traffic and one of its two devices connected. Every key
// the live message has is in testdata/stats.json and the other way round, so the fixture
// WireGuardServerTests decodes is the shape Go really sends.
func TestStatsMatchTheFixtureSwiftReads(t *testing.T) {
	s, a, _ := setupTwo(t)
	fetchAndShake(t, s, a, tcpServer(t, 1000))
	// A stale config too, so the keys of one in the recent list show.
	knockTwice(s, "172.20.10.9:51820", s.now())
	// A finished series, so the keys of a probe result show.
	if err := s.Probe(netip.MustParseAddr("10.7.0.2"), 1, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	probed(t, s, "10.7.0.2")
	// And one to the carrier's side (#378).
	answer(s, every(0))
	if _, err := s.ProbeCarrier(cloudflare, 1, 10*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	carried(t, s)
	// And a connection check (#524).
	checkDials(s, answersAll)
	checked(t, s, startCheck(t, s))
	exported(t, s)
	js, ok := statsJSON(false)
	if !ok {
		t.Fatal("no stats from a running server")
	}
	var live statsMessage
	if err := json.Unmarshal([]byte(js), &live); err != nil {
		t.Fatal(err)
	}
	if live.V != messageVersion || live.Up == 0 || live.Down == 0 {
		t.Fatalf("stats %s, want this version and traffic both ways", js)
	}
	if len(live.Peers) != 2 || !live.Peers[0].Connected || live.Peers[0].Address != "10.7.0.2" || live.Peers[1].Connected {
		t.Fatalf("peers %+v, want 10.7.0.2 connected and 10.7.0.3 not", live.Peers)
	}
	fixture, err := os.ReadFile("testdata/stats.json")
	if err != nil {
		t.Fatal(err)
	}
	if got, want := keys(t, []byte(js)), keys(t, fixture); got != want {
		t.Fatalf("live stats have keys %s, testdata/stats.json has %s: update the fixture and WireGuardServer.swift", got, want)
	}
}

// keys lists every key path in a JSON document, the first element standing for each array.
func keys(t *testing.T, js []byte) string {
	var doc any
	if err := json.Unmarshal(js, &doc); err != nil {
		t.Fatal(err)
	}
	var paths []string
	var walk func(prefix string, v any)
	walk = func(prefix string, v any) {
		switch v := v.(type) {
		case map[string]any:
			for k, child := range v {
				paths = append(paths, prefix+k)
				walk(prefix+k+".", child)
			}
		case []any:
			if len(v) > 0 {
				walk(prefix+"[].", v[0])
			}
		}
	}
	walk("", doc)
	sort.Strings(paths)
	return strings.Join(paths, " ")
}

// probe refuses what Swift should never send before the server sees it, and says when no server runs.
func TestProbeRefusesABadTargetOrCount(t *testing.T) {
	for what, args := range map[string]struct {
		target       string
		count, every int
	}{
		"not an address":   {"iPad", 20, 200},
		"IPv6":             {"fd00::2", 20, 200},
		"no pings":         {"10.7.0.2", 0, 200},
		"too many pings":   {"10.7.0.2", 51, 200},
		"too close":        {"10.7.0.2", 20, 99},
		"no server to ask": {"10.7.0.2", 20, 200},
	} {
		if err := probe(args.target, args.count, args.every); err == nil {
			t.Errorf("%s: not refused", what)
		}
	}
	stopProbes() // with no server, nothing to stop
}

// probeCarrier refuses the same, an IPv6 target too: the pings are IPv4 only for now (#378). Each is
// refused by a running server, which starts no series, with no series number. With no server, a
// good request is refused too.
func TestProbeCarrierRefusesABadTargetOrCount(t *testing.T) {
	if n, err := probeCarrier("1.1.1.1", 20, 500); err == nil || n != 0 {
		t.Errorf("no server to ask: series %d, %v, want refused", n, err)
	}
	s := carrierServer(t)
	answer(s, every(0))
	exported(t, s)
	for what, args := range map[string]struct {
		target       string
		count, every int
	}{
		"not an address": {"one.one.one.one", 20, 500},
		"IPv6":           {"2606:4700:4700::1111", 20, 500},
		"no pings":       {"1.1.1.1", 0, 500},
		"too many pings": {"1.1.1.1", 51, 500},
		"too close":      {"1.1.1.1", 20, 99},
	} {
		if n, err := probeCarrier(args.target, args.count, args.every); err == nil || n != 0 {
			t.Errorf("%s: series %d, %v, want refused", what, n, err)
		}
	}
	if r := s.statsMessage().Carrier; r != (carrierResult{}) {
		t.Fatalf("%+v, want no series started", r)
	}
	if n, err := probeCarrier("1.1.1.1", 2, 100); err != nil || n != 1 {
		t.Fatalf("series %d, %v, want the first: no refusal took a number", n, err)
	}
}

// Through the exports' functions, a series reaches the running server and its result the stats.
func TestProbeCarrierReachesTheServer(t *testing.T) {
	s := carrierServer(t)
	answer(s, every(0))
	exported(t, s)
	if _, err := probeCarrier("1.1.1.1", 2, 100); err != nil {
		t.Fatal(err)
	}
	if r := carried(t, s); r.Target != "1.1.1.1" || r.Got != 2 {
		t.Fatalf("%+v, want 2 of 2 to 1.1.1.1", r)
	}
}

func TestRecoveredSaysWhatPanicked(t *testing.T) {
	if got := recovered("index out of range"); got != "wireguard: index out of range" {
		t.Fatalf("%q", got)
	}
}

func TestParseWiFi(t *testing.T) {
	if w, err := parseWiFi(""); w != nil || err != nil {
		t.Errorf("the hotspot: %v, %v", w, err)
	}
	permission := func(until time.Duration) string {
		return fmt.Sprintf(`{"v":1,"interface":14,"prefix":"192.168.8.2/24","untilMs":%d}`, until.Milliseconds())
	}
	// A deadline, not a length: one that passed on the way here isn't counted again.
	if _, err := parseWiFi(permission(continuous() - time.Second)); !errors.Is(err, errWiFiExpired) {
		t.Errorf("a deadline that passed: %v", err)
	}
	w, err := parseWiFi(permission(continuous() + 40*time.Second))
	if err != nil {
		t.Fatal(err)
	}
	if w.index != 14 || w.prefix.String() != "192.168.8.0/24" || !w.live() {
		t.Errorf("got interface %d, %v, live %v", w.index, w.prefix, w.live())
	}
	for _, js := range []string{
		`{`,
		`{"v":2,"interface":14,"prefix":"192.168.8.0/24","untilMs":9000000000000}`,
		`{"v":1,"prefix":"192.168.8.0/24","untilMs":9000000000000}`,
		`{"v":1,"interface":14,"prefix":"192.168.8.0","untilMs":9000000000000}`,
		`{"v":1,"interface":14,"prefix":"192.168.8.0/24"}`,
	} {
		if _, err := parseWiFi(js); err == nil {
			t.Errorf("%s: taken", js)
		}
	}
}

// Only a running server on a Wi-Fi network has a permission to renew.
func TestRenewWiFiNeedsAWiFiServer(t *testing.T) {
	if err := renewWiFi((continuous() + 40*time.Second).Milliseconds()); err == nil {
		t.Error("renewed with no server")
	}
	s := startAlone(t)
	mu.Lock()
	server = s
	mu.Unlock()
	t.Cleanup(func() { mu.Lock(); server = nil; mu.Unlock() })
	if err := renewWiFi((continuous() + 40*time.Second).Milliseconds()); err == nil {
		t.Error("renewed a hotspot server")
	}
	wifi, _, _ := startOnWiFi(t, "127.0.0.0/8")
	mu.Lock()
	server = wifi
	mu.Unlock()
	if err := renewWiFi((continuous() + 40*time.Second).Milliseconds()); err != nil {
		t.Error(err)
	}
	if err := renewWiFi((wifi.wifi.awake() - time.Second).Milliseconds()); !errors.Is(err, errWiFiExpired) {
		t.Errorf("renewed to a deadline that passed: %v", err)
	}
}
