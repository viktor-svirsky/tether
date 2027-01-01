package main

// The messages between WireGuardServer.swift and the server, as JSON, and the plain Go functions
// behind the C exports in exports.go, which only convert strings. Tests call these, since a test
// file can't import "C".
//
// Each message carries "v", the version of its shape. Adding a key doesn't change it: both sides
// skip keys they don't know. Removing a key or changing what one means does, and each side refuses
// a version it doesn't know rather than reading it wrong.

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"sort"
	"strings"
	"time"
)

const messageVersion = 1

// configMessage is the devices Swift lets in, see TetherWGConfigure.
type configMessage struct {
	V     int          `json:"v"`
	Peers []configPeer `json:"peers"`
	// DNS is added later, see parseDNS. A message without it keeps lookups to 10.7.0.1 inside.
	DNS *configDNS `json:"dns"`
	// BlockLocal keeps the devices out of the iPhone's local networks (#230). Missing is false,
	// the way it was before the setting.
	BlockLocal bool `json:"blockLocal"`
	// Proxy turns the HTTP proxy on and pauses it, see proxy.go. Missing is off.
	Proxy *configProxy `json:"proxy"`
}

type configPeer struct {
	Key     []byte `json:"key"` // 32 bytes, base64 in the JSON
	Address string `json:"address"`
	// Paused is added later, so a message without it lets the device in as before.
	Paused bool `json:"paused"`
}

// statsMessage is what TetherWGStats returns. testdata/stats.json is an example, and
// WireGuardServerTests reads it, so a change here shows up on the Swift side.
type statsMessage struct {
	V    int    `json:"v"`
	Up   uint64 `json:"up"`
	Down uint64 `json:"down"`
	// Peers holds every device the server lets in, in address order.
	Peers []peerStats `json:"peers"`
	// Stale is the last config that knocked but no longer works, see stale.go.
	Stale staleStats `json:"stale"`
	// Recent is each address's stale config from the last minute, oldest first, so the config page
	// can tell each device its own (#63).
	Recent []staleStats `json:"recent"`
	// Proxy is the HTTP proxy's, one device for all its clients (#78).
	Proxy proxyStats `json:"proxy"`
	// Diag is for the Diagnostics screen in Settings (#256), see diagnostics.go.
	Diag diagStats `json:"diag"`
	// Probes are the devices' links to this iPhone, as the last series measured them (#378), in
	// address order, see probe.go.
	Probes []probeResult `json:"probes"`
	// Carrier is the iPhone's link to the internet, as the last series to the DNS server measured
	// it (#378), see carrier.go.
	Carrier carrierResult `json:"carrier"`
	// Check is the last connection check from the config page (#524), missing until the first, see
	// check.go.
	Check *checkResult `json:"check,omitempty"`
}

// staleStats is a config that no longer works. Kind is staleDevice or staleServer, and "" with At 0
// for none yet. At is when it last knocked, Unix seconds. From is where that knock came from,
// ip:port, for the config page to tell that device (#63), and "" for staleServer: wireguard-go
// doesn't say where a bad mac1 came from.
type staleStats struct {
	Kind string `json:"kind"`
	At   int64  `json:"at"`
	From string `json:"from"`
}

type peerStats struct {
	Address string `json:"address"`
	// Connected: a recent handshake, so the device is set up and working, also before it sent anything.
	Connected bool `json:"connected"`
	// Up and Down are its bytes since it got its address in this run, the same bytes as the totals.
	Up   uint64 `json:"up"`
	Down uint64 `json:"down"`
	// Handshake is its last one in Unix seconds, 0 for never. Endpoint is where that came from,
	// ip:port, empty for never.
	Handshake int64  `json:"handshake"`
	Endpoint  string `json:"endpoint"`
	// Rx is every byte wireguard-go took from it, keepalives too, as of the last handshake read.
	// It goes up at least every 25 s while the tunnel is on (PersistentKeepalive), so the config
	// page can tell a live tunnel from one turned off (#63).
	Rx uint64 `json:"rx"`
}

// parseConfig reads a configMessage. A key that isn't 32 bytes, an address that isn't one, or a
// key or address used twice is an error, so a device can't be shown as set up while the server
// leaves it out.
func parseConfig(js string) ([]Peer, *dnsUpstream, bool, configProxy, error) {
	var m configMessage
	if err := json.Unmarshal([]byte(js), &m); err != nil {
		return nil, nil, false, configProxy{}, fmt.Errorf("device list: %w", err)
	}
	if m.V != messageVersion {
		return nil, nil, false, configProxy{}, fmt.Errorf("device list version %d, this server reads %d", m.V, messageVersion)
	}
	if m.Peers == nil { // missing or null, while no devices is []
		return nil, nil, false, configProxy{}, fmt.Errorf("device list: no peers")
	}
	peers := make([]Peer, 0, len(m.Peers))
	seenKeys := map[[32]byte]bool{}
	seenAddrs := map[netip.Addr]bool{}
	for i, p := range m.Peers {
		if len(p.Key) != 32 {
			return nil, nil, false, configProxy{}, fmt.Errorf("device %d: its key is %d bytes, not 32", i+1, len(p.Key))
		}
		a, err := netip.ParseAddr(p.Address)
		if err != nil {
			return nil, nil, false, configProxy{}, fmt.Errorf("device %d: %w", i+1, err)
		}
		// Inside the tunnel's network and not its DNS address: one at 10.7.0.1 would take DNS's
		// place, and an IPv6 one would look set up while its UDP is dropped (#155).
		if !a.Is4() || !tunnelNet.Contains(a) || a == dnsAddr.Addr() {
			return nil, nil, false, configProxy{}, fmt.Errorf("device %d: %v isn't a device address in %v", i+1, a, tunnelNet)
		}
		var key [32]byte
		copy(key[:], p.Key)
		if seenKeys[key] || seenAddrs[a] {
			return nil, nil, false, configProxy{}, fmt.Errorf("device %d repeats a key or address", i+1)
		}
		seenKeys[key], seenAddrs[a] = true, true
		peers = append(peers, Peer{PublicKey: key, Address: a, Paused: p.Paused})
	}
	dns, err := parseDNS(m.DNS)
	if err != nil {
		return nil, nil, false, configProxy{}, err
	}
	var proxy configProxy
	if m.Proxy != nil {
		proxy = *m.Proxy
	}
	return peers, dns, m.BlockLocal, proxy, nil
}

// configure lets in exactly the devices in a configMessage. With no server it only checks the
// message: WireGuardServer.swift sends the devices again with each start.
func configure(js string) error {
	peers, dns, blockLocal, proxy, err := parseConfig(js)
	if err != nil {
		return err
	}
	mu.Lock()
	defer mu.Unlock()
	if server == nil {
		return nil
	}
	server.SetDNS(dns)
	server.SetBlockLocal(blockLocal)
	server.SetProxy(proxy.On, proxy.Paused)
	return server.SetPeers(peers)
}

// setPage opens the config page to the devices at hosts, comma-separated, "" for nowhere: the
// addresses where Swift's page listener is ready, on pagePort. One it can't read closes the page
// everywhere, so an address the page left stays closed. With no server it only checks them: a new
// server opens the page nowhere until Swift says again.
func setPage(hosts string) error {
	var page []netip.AddrPort
	var err error
	if hosts != "" {
		for _, h := range strings.Split(hosts, ",") {
			a, e := netip.ParseAddr(h)
			if e != nil {
				page, err = nil, fmt.Errorf("page address: %w", e)
				break
			}
			page = append(page, netip.AddrPortFrom(a.Unmap(), pagePort))
		}
	}
	mu.Lock()
	defer mu.Unlock()
	if server != nil {
		server.SetPage(page)
	}
	return err
}

// probe pings the device at target, count times, every ms apart, see Server.Probe. A target that
// isn't an IPv4 address, or a count or gap out of range, is refused before the server sees it.
func probe(target string, count, every int) error {
	addr, err := netip.ParseAddr(target)
	if err != nil || !addr.Is4() {
		return fmt.Errorf("probe: %q isn't an IPv4 address", target)
	}
	if count < 1 || count > 50 || every < 100 {
		return fmt.Errorf("probe: %d pings %d ms apart, want 1 to 50 at least 100 ms apart", count, every)
	}
	mu.Lock()
	defer mu.Unlock()
	if server == nil {
		return fmt.Errorf("probe: not running")
	}
	return server.Probe(addr, count, time.Duration(every)*time.Millisecond)
}

// probeCarrier pings target from the iPhone, count times, every ms apart, see Server.ProbeCarrier.
// What probe refuses is refused here too.
func probeCarrier(target string, count, every int) (int, error) {
	addr, err := netip.ParseAddr(target)
	if err != nil || !addr.Is4() {
		return 0, fmt.Errorf("carrier: %q isn't an IPv4 address", target)
	}
	if count < 1 || count > 50 || every < 100 {
		return 0, fmt.Errorf("carrier: %d pings %d ms apart, want 1 to 50 at least 100 ms apart", count, every)
	}
	mu.Lock()
	defer mu.Unlock()
	if server == nil {
		return 0, fmt.Errorf("carrier: not running")
	}
	return server.ProbeCarrier(addr, count, time.Duration(every)*time.Millisecond)
}

// stopCarrier ends the carrier's running series, see Server.StopCarrier.
func stopCarrier() {
	mu.Lock()
	defer mu.Unlock()
	if server != nil {
		server.StopCarrier()
	}
}

// check starts the connection check, see Server.Check.
func check() (int, error) {
	mu.Lock()
	defer mu.Unlock()
	if server == nil {
		return 0, errors.New("check: not running")
	}
	return server.Check()
}

// cancelCheck ends a running check, see Server.CancelCheck.
func cancelCheck() {
	mu.Lock()
	s := server
	mu.Unlock()
	// Without mu, as setEgress: ending its dials can take a second, and every other call takes mu.
	if s != nil {
		s.CancelCheck()
	}
}

// stopProbes ends the running series, see Server.StopProbes.
func stopProbes() {
	mu.Lock()
	defer mu.Unlock()
	if server != nil {
		server.StopProbes()
	}
}

// statsJSON is the running server's statsMessage, and false when no server runs. Which devices are
// connected comes from the last read of the handshakes, up to handshakeEvery old. fresh reads them
// first, for a check that mustn't miss a device that connected a moment ago (#388).
func statsJSON(fresh bool) (string, bool) {
	mu.Lock()
	defer mu.Unlock()
	if server == nil {
		return "", false
	}
	if fresh {
		server.readHandshakes()
	}
	b, err := json.Marshal(server.statsMessage())
	if err != nil {
		return "", false // plain numbers and strings, so it can't fail
	}
	return string(b), true
}

// statsMessage reads the totals and the devices one after the other, so bytes moving meanwhile can
// make the devices differ from the totals for one read.
func (s *Server) statsMessage() statsMessage {
	st := s.Stats()
	connected := map[string]bool{}
	for _, a := range st.Connected {
		connected[a] = true
	}
	// Before s.mu, which nothing under carrier.mu takes, see sendCarrierPing.
	m := statsMessage{V: messageVersion, Up: st.Up, Down: st.Down, Peers: []peerStats{}, Diag: s.diagStats(), Carrier: s.carrier.result()}
	addresses := s.addresses()
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, a := range addresses {
		p := peerStats{Address: a, Connected: connected[a]}
		addr := netip.MustParseAddr(a)
		if t := s.traffic[addr]; t != nil {
			p.Up, p.Down = t.up.Load(), t.down.Load()
		}
		if at, ok := s.shaken[addr]; ok {
			p.Handshake = at.Unix()
		}
		p.Endpoint = s.endpoints[addr]
		p.Rx = s.received[addr]
		m.Peers = append(m.Peers, p)
	}
	if s.checking != nil {
		result := s.checking.result
		m.Check = &result
	}
	m.Probes = s.probeResultsLocked(addresses)
	m.Proxy = s.proxyStatsLocked()
	m.Stale = s.namedLocked(s.knocks.latest)
	m.Recent = s.knocks.recentAt(s.now())
	for i, st := range m.Recent {
		m.Recent[i] = s.namedLocked(st)
	}
	return m
}

// addresses are the tunnel addresses of the devices the server lets in, in order.
func (s *Server) addresses() []string {
	s.mu.Lock()
	ips := make([]netip.Addr, 0, len(s.peers))
	for _, a := range s.peers {
		ips = append(ips, a)
	}
	s.mu.Unlock()
	sort.Slice(ips, func(i, j int) bool { return ips[i].Less(ips[j]) })
	out := make([]string, len(ips))
	for i, a := range ips {
		out[i] = a.String()
	}
	return out
}

// recovered is the error a recovered panic becomes, see survive.
func recovered(r any) string {
	return fmt.Sprint("wireguard: ", r)
}

// configWiFi is Swift's permission to serve a Wi-Fi network, see TetherWGStart and wifi.go.
type configWiFi struct {
	V         int    `json:"v"`
	Interface int    `json:"interface"` // its index
	Prefix    string `json:"prefix"`    // the network, like "192.168.8.0/24"
	UntilMs   int64  `json:"untilMs"`   // when it runs out unless renewed, on continuous's clock
	// Egress is where the server's own connections go from the start. Missing is the iPhone's own
	// route, and then no later decision is taken either.
	Egress *configEgress `json:"egress"`
}

// configEgress is one of Swift's decisions on where the server's own connections go, see egress.go:
// in configWiFi for the first one, and by itself for the later ones, see TetherWGSetEgress.
type configEgress struct {
	V int `json:"v"`
	// Run is Swift's number for this run of the server, not 0: the first decision sets it, and a
	// later one with another is refused. Generation grows with each decision. One used before is
	// taken again only for the same mode and interface, as a renewal.
	Run        uint64 `json:"run"`
	Generation uint64 `json:"generation"`
	// Mode is "off" (the iPhone's own route, with no deadline), "follow" (the same until untilMs),
	// "pin" (the interface's) or "blocked".
	Mode      string `json:"mode"`
	Interface int    `json:"interface"` // its index, for a pin
	UntilMs   int64  `json:"untilMs"`   // as configWiFi's
}

// decision reads a configEgress.
func (m configEgress) decision() (egressDecision, error) {
	if m.V != messageVersion {
		return egressDecision{}, fmt.Errorf("route version %d, this server reads %d", m.V, messageVersion)
	}
	d := egressDecision{run: m.Run, generation: m.Generation, mode: egressMode(m.Mode), index: m.Interface,
		until: time.Duration(m.UntilMs) * time.Millisecond}
	return d, d.check(continuous())
}

// setEgress has the running server go by a configEgress.
func setEgress(js string) error {
	var m configEgress
	if err := json.Unmarshal([]byte(js), &m); err != nil {
		return fmt.Errorf("route: %w", err)
	}
	d, err := m.decision()
	if err != nil {
		return err
	}
	mu.Lock()
	s := server
	mu.Unlock()
	if s == nil {
		return errors.New("not running")
	}
	// Without mu: ending what went out the old way can take a second, and every other call takes mu.
	// A server closed meanwhile has nothing left to end, and the next one refuses this run's number.
	return s.SetEgress(d)
}

// parseWiFi reads a configWiFi, "" for the hotspot, which is nil.
func parseWiFi(js string) (*wifiPolicy, error) {
	if js == "" {
		return nil, nil
	}
	var m configWiFi
	if err := json.Unmarshal([]byte(js), &m); err != nil {
		return nil, fmt.Errorf("Wi-Fi network: %w", err)
	}
	if m.V != messageVersion {
		return nil, fmt.Errorf("Wi-Fi network version %d, this server reads %d", m.V, messageVersion)
	}
	prefix, err := netip.ParsePrefix(m.Prefix)
	if err != nil {
		return nil, fmt.Errorf("Wi-Fi network: %w", err)
	}
	w, err := newWiFiPolicy(m.Interface, prefix, time.Duration(m.UntilMs)*time.Millisecond, continuous)
	if err != nil || m.Egress == nil {
		return w, err
	}
	if w.egress, err = m.Egress.decision(); err != nil {
		return nil, err
	}
	return w, nil
}

// renewWiFi moves the running server's Wi-Fi permission to untilMs.
func renewWiFi(untilMs int64) error {
	mu.Lock()
	defer mu.Unlock()
	if server == nil || server.wifi == nil {
		return errors.New("not running on a Wi-Fi network")
	}
	return server.wifi.renewUntil(time.Duration(untilMs) * time.Millisecond)
}
