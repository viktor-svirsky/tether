package main

import (
	"errors"
	"net"
	"net/netip"
	"os"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/net/icmp"
	"golang.org/x/net/ipv4"
	"golang.org/x/sys/unix"
	"gvisor.dev/gvisor/pkg/tcpip/checksum"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// Ping: a device's echo request goes out from the iPhone as a real one, and the real reply comes
// back, so a ping through the tunnel says what a ping from the iPhone would. gVisor hands echo
// requests to handlePing, after it put a fragmented one back together, and replies are built like
// UDP's. A ping to the server's own tunnel address is answered there, see answerPing.
//
// iOS lets an app ping without privileges, through a datagram ICMP socket. Darwin keeps the
// identifier the app chose and hands such a socket every echo reply, so one socket serves every
// device: each request goes out with an identifier of its own, the reply is matched by it, and the
// device gets its own identifier back. IPv4 only, like the rest of the tunnel, and not through
// NAT64 (see nat64.go) yet.

const (
	// pingWait is how long a reply is waited for. ping itself gives up on one sooner.
	pingWait = 10 * time.Second
	// pingWriteWait bounds a send on the ping socket, so a stuck one can't hold up every later ping.
	pingWriteWait = time.Second
	// maxPings caps a device's requests waiting for a reply. ping sends one a second, so only a
	// flood reaches it, and the device's next ones are dropped until replies come or time runs out.
	maxPings = 64
)

type pinger struct {
	once sync.Once
	// conn is nil when it couldn't be opened. receivePings opens a new one when iOS or writePing
	// closes it.
	conn atomic.Pointer[pingSocket]
	// closing is set by closePingSocket, under mu, so no socket opened after it is used.
	closing bool
	// writing is held from setting the socket's write deadline to the end of the write: a socket
	// has one deadline, and the devices' pings and the carrier's are written from two goroutines.
	writing sync.Mutex
	// reopened is when receivePings last opened the socket again.
	reopened time.Time
	queue    chan echoRequest
	// running counts the two goroutines, for Close to wait for.
	running sync.WaitGroup

	mu      sync.Mutex
	next    uint16
	waiting map[uint16]waitingPing // by the identifier the request went out with
	of      map[netip.Addr]int     // requests waiting, by owner
}

// pingSocket is one ping socket. The pointer to it says which one a read or write was on.
type pingSocket struct {
	net.PacketConn
	route  *egressRoute // the way out it was made for, see egress.go
	forget func()
}

// listenPing opens a ping socket, bound to the interface index unless it's 0.
func listenPing(index int) (net.PacketConn, error) {
	if index == 0 {
		return icmp.ListenPacket("udp4", "0.0.0.0")
	}
	// icmp.ListenPacket's socket, with the interface set before anything can go out: it has no way
	// in for that.
	fd, err := unix.Socket(unix.AF_INET, unix.SOCK_DGRAM, unix.IPPROTO_ICMP)
	if err != nil {
		return nil, os.NewSyscallError("socket", err)
	}
	unix.CloseOnExec(fd)
	f := os.NewFile(uintptr(fd), "ping")
	defer f.Close() // FilePacketConn takes a copy
	for _, o := range [][2]int{{unix.IP_STRIPHDR, 1}, {unix.IP_BOUND_IF, index}} {
		if err := unix.SetsockoptInt(fd, unix.IPPROTO_IP, o[0], o[1]); err != nil {
			return nil, os.NewSyscallError("setsockopt", err)
		}
	}
	if err := unix.Bind(fd, &unix.SockaddrInet4{}); err != nil {
		return nil, os.NewSyscallError("bind", err)
	}
	return net.FilePacketConn(f)
}

// openPing opens a ping socket on the route in force.
func (s *Server) openPing() (net.PacketConn, *egressRoute, error) {
	route, err := s.egress.admit()
	if err != nil {
		return nil, nil, err
	}
	conn, err := s.listenPing(route.bound())
	return conn, route, err
}

type waitingPing struct {
	device netip.Addr // where the request came from: a device's tunnel address or a router's client
	owner  netip.Addr // whose it is, see Server.owner
	// traffic is the owner's counter, taken with the request, so a reply that comes after the
	// owner left isn't counted for a device given its address since.
	traffic *traffic
	dst     netip.Addr
	id      uint16 // the device's own identifier
	at      time.Time
	// own is the carrier's series this ping of the server's own is in, see carrier.go. Nil for a
	// device's.
	own *carrierRun
}

// maxEcho is the biggest echo request, header included, that goes out.
const maxEcho = 8192

type echoRequest struct {
	src, dst netip.Addr
	m        header.ICMPv4
	route    *egressRoute // the way out when it came, see egress.go
}

// handlePing takes a device's echo request from gVisor, and a device's reply to the server's own
// ping, see probe.go. It runs on wireguard-go's receive goroutine, so it never blocks: the request
// waits for sendPings, or is dropped when too many do. Every echo request is taken, so gVisor never
// answers one itself.
func (s *Server) handlePing(id stack.TransportEndpointID, pkt *stack.PacketBuffer) bool {
	if pkt.NetworkProtocolNumber != header.IPv4ProtocolNumber {
		return false
	}
	v := stack.PayloadSince(pkt.TransportHeader())
	defer v.Release()
	m := header.ICMPv4(v.AsSlice())
	if len(m) < header.ICMPv4MinimumSize {
		return false
	}
	src, dst := netip.AddrFrom4(id.RemoteAddress.As4()), netip.AddrFrom4(id.LocalAddress.As4())
	// A device's reply to the server's own ping, see probe.go. Any other reply is left to gVisor,
	// which drops it.
	if m.Type() == header.ICMPv4EchoReply && dst == dnsAddr.Addr() {
		return s.probes.reply(src, m.Ident(), m.Sequence(), time.Now())
	}
	if m.Type() != header.ICMPv4Echo {
		return false
	}
	// The ping socket can't send more (Darwin's net.inet.raw.maxdgram), and the queue would hold
	// up to 256 of up to 64 KB each.
	if m.Code() != 0 || len(m) > maxEcho {
		return true
	}
	if dst == dnsAddr.Addr() {
		s.answerPing(src, dst, m)
		return true
	}
	s.pings.once.Do(s.startPinging)
	if s.pings.conn.Load() == nil {
		return true
	}
	select {
	case s.pings.queue <- echoRequest{src, dst, slices.Clone(m), s.egress.now()}:
	default:
	}
	return true
}

// answerPing replies to an echo request for the server's own tunnel address itself. Routers ping
// it to check the tunnel is up, and take it down when it doesn't answer (#132). Nothing leaves the
// iPhone, so nothing is counted. Pings to other tunnel addresses still get no reply, see leaves.
func (s *Server) answerPing(src, dst netip.Addr, m header.ICMPv4) {
	packets := echoReply(dst, src, m.Ident(), m.Sequence(), m.Payload(), s.nextID())
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.closed && s.ownerLocked(src).IsValid() {
		for _, p := range packets {
			s.tun.inject(p)
		}
	}
}

func (s *Server) startPinging() {
	s.mu.Lock()
	closed := s.closed
	s.mu.Unlock()
	if closed {
		return
	}
	conn, route, err := s.openPing()
	if err != nil {
		if !errors.Is(err, errNoEgress) {
			s.notice("ping: %v", err)
		}
		if s.egress == nil {
			return
		}
		// Another route may do: receivePings opens the socket then.
	} else if !s.usePingSocket(conn, route) {
		return
	}
	s.pings.queue = make(chan echoRequest, 256)
	s.pings.mu.Lock() // a change of route clears them, see forget
	s.pings.waiting = map[uint16]waitingPing{}
	s.pings.of = map[netip.Addr]int{}
	s.pings.mu.Unlock()
	s.pings.running.Add(2)
	go func() { defer s.pings.running.Done(); s.sendPings() }()
	go func() { defer s.pings.running.Done(); s.receivePings() }()
}

// usePingSocket has pings go out on conn, made for route. Once the server is closing it closes conn
// instead, and gives false. One whose route ended meanwhile is used closed, so another is opened.
func (s *Server) usePingSocket(conn net.PacketConn, route *egressRoute) bool {
	s.pings.mu.Lock()
	closing := s.pings.closing
	var old *pingSocket
	if !closing {
		forget, _ := s.egress.keep(route, &closer{func() { conn.Close() }})
		old = s.pings.conn.Swap(&pingSocket{conn, route, forget})
	}
	s.pings.mu.Unlock()
	if closing {
		conn.Close()
	}
	if old != nil {
		old.forget()
	}
	return !closing
}

// closePings ends the goroutines. It's for Close, after the tunnel stopped writing.
func (s *Server) closePings() {
	s.pings.once.Do(func() {}) // none starts after this
	s.closePingSocket()
	s.pings.running.Wait()
}

// closePingSocket ends a write that's stuck, and none is opened again after it.
func (s *Server) closePingSocket() {
	s.pings.mu.Lock()
	s.pings.closing = true
	conn := s.pings.conn.Load()
	s.pings.mu.Unlock()
	if conn != nil {
		conn.Close()
	}
}

func (s *Server) sendPings() {
	for {
		select {
		case p := <-s.pings.queue:
			s.sendPing(p)
		case <-s.ctx.Done():
			return
		}
	}
}

func (s *Server) sendPing(p echoRequest) {
	src, dst, m := p.src, p.dst, p.m
	if !s.leaves(dst) || !s.egress.holds(p.route) {
		return
	}
	owner := s.owner(src)
	if !owner.IsValid() {
		return
	}
	s.mu.Lock()
	limit := s.maxPings
	s.mu.Unlock()
	counts := s.trafficOf(owner)
	id, ok := s.pings.add(waitingPing{device: src, owner: owner, traffic: counts, dst: dst, id: m.Ident(), at: s.now()}, limit)
	if !ok {
		return
	}
	b, err := (&icmp.Message{Type: ipv4.ICMPTypeEcho, Body: &icmp.Echo{ID: int(id), Seq: int(m.Sequence()), Data: m.Payload()}}).Marshal(nil)
	if err != nil {
		s.pings.take(id, dst, s.now())
		return
	}
	if err := s.writePing(b, s.toNet(netip.AddrPortFrom(dst, 0)).Addr(), p.route); err != nil {
		s.pings.take(id, dst, s.now())
		return
	}
	s.count(counts, true, len(m.Payload())) // the data, as UDP and TCP count theirs
}

// writePing sends the ICMP message b to to on the ping socket, which must have been opened, and only
// while that's route's: the wait for the socket can outlast the route b was meant for. A send
// that fails because of the socket, or that the socket doesn't take in pingWriteWait, closes it, and
// receivePings opens a new one. One that fails because of where it goes, no route say, doesn't:
// the socket is every device's and the carrier's, see carrier.go.
func (s *Server) writePing(b []byte, to netip.Addr, route *egressRoute) error {
	s.pings.writing.Lock()
	defer s.pings.writing.Unlock()
	return s.writePingLocked(b, to, route)
}

// writePingLocked is writePing with pings.writing held.
func (s *Server) writePingLocked(b []byte, to netip.Addr, route *egressRoute) error {
	if !s.wifi.live() { // the wait for the socket came after the check of where this goes
		return errWiFiExpired
	}
	conn := s.pings.conn.Load()
	if conn == nil || conn.route != route || !s.egress.holds(route) {
		return errNoEgress
	}
	err := conn.SetWriteDeadline(time.Now().Add(pingWriteWait))
	if err == nil {
		_, err = conn.WriteTo(b, &net.UDPAddr{IP: to.AsSlice()})
	}
	if deadSocket(err) || errors.Is(err, os.ErrDeadlineExceeded) {
		conn.Close() // this socket only: a new one may be open by now
	}
	return err
}

// receivePings hands each reply to the device whose request it answers, until Close. A socket iOS
// closed, during a phone call say (#106), or that writePing closed, is opened again, at most once a
// second like reopen, so pings work after the call too (#151).
func (s *Server) receivePings() {
	buf := make([]byte, 65535)
	for {
		conn := s.pings.conn.Load()
		if conn == nil { // none could be opened on the route then
			if !s.reopenPings() {
				return
			}
			continue
		}
		n, from, err := conn.ReadFrom(buf)
		if err != nil {
			// A failed read may leave the socket open: close it, or each recovery keeps a descriptor.
			conn.Close()
			if !s.reopenPings() {
				return
			}
			continue
		}
		m, err := icmp.ParseMessage(1, buf[:n])
		if err != nil || m.Type != ipv4.ICMPTypeEchoReply {
			continue
		}
		echo, ok := m.Body.(*icmp.Echo)
		u, isUDP := from.(*net.UDPAddr)
		if !ok || !isUDP {
			continue
		}
		addr, _ := netip.AddrFromSlice(u.IP)
		s.echoReplied(echo, s.fromNet(netip.AddrPortFrom(addr.Unmap(), 0)).Addr())
	}
}

// echoReplied hands the echo reply that came from src to the device whose request it answers, or to
// the carrier's series for the server's own ping.
func (s *Server) echoReplied(echo *icmp.Echo, src netip.Addr) {
	at := time.Now()
	w, ok := s.pings.take(uint16(echo.ID), src, s.now())
	if ok && w.own != nil {
		s.carrier.reply(w.own, uint16(echo.Seq), at) // nobody's data, and nothing for a tunnel
		return
	}
	if !ok || s.blocks(src) {
		return // another app's, one that waited too long, or a local host's sent before Block
	}
	s.count(w.traffic, false, len(echo.Data))
	packets := echoReply(w.dst, w.device, w.id, uint16(echo.Seq), echo.Data, s.nextID())
	s.mu.Lock()
	// A reply whose owner went since, a removed device or a router that lost the role, is dropped.
	// A device that got the same tunnel address meanwhile drops it itself: it sent no such ping.
	if !s.closed && s.ownerLocked(w.device) == w.owner {
		for _, p := range packets {
			s.tun.inject(p)
		}
	}
	s.mu.Unlock()
}

// reopenPings opens a new ping socket after a read failed. False once the server is closing.
func (s *Server) reopenPings() bool {
	for {
		wait := make(chan struct{})
		stop := s.after(s.pings.reopened.Add(time.Second).Sub(s.now()), func() { close(wait) })
		select {
		case <-s.ctx.Done():
			stop()
			return false
		case <-wait:
		}
		s.pings.reopened = s.now()
		changed := s.egress.change() // taken first, so no change is missed
		conn, route, err := s.openPing()
		if errors.Is(err, errNoEgress) {
			select {
			case <-s.ctx.Done():
				return false
			case <-changed:
			}
			continue
		}
		if err != nil {
			s.notice("ping: can't listen again: %v", err)
			continue
		}
		if !s.usePingSocket(conn, route) {
			return false
		}
		s.notice("ping: listening again after its socket was closed")
		return true
	}
}

// forget drops the requests waiting for replies: their route ended, and the replies with it.
func (p *pinger) forget() {
	p.mu.Lock()
	defer p.mu.Unlock()
	clear(p.waiting)
	clear(p.of)
}

// add makes a request wait for its reply, under an identifier no other waiting one has. False
// when its owner already has limit waiting.
func (p *pinger) add(w waitingPing, limit int) (uint16, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	for id, old := range p.waiting {
		if w.at.Sub(old.at) > pingWait {
			p.removeLocked(id, old)
		}
	}
	if p.of[w.owner] >= limit {
		return 0, false
	}
	for range 1 << 16 {
		p.next++
		if _, used := p.waiting[p.next]; !used {
			p.waiting[p.next] = w
			p.of[w.owner]++
			return p.next, true
		}
	}
	return 0, false
}

// take ends the wait of the request that went out as id to from.
func (p *pinger) take(id uint16, from netip.Addr, now time.Time) (waitingPing, bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	w, ok := p.waiting[id]
	if !ok || w.dst != from {
		return waitingPing{}, false
	}
	p.removeLocked(id, w)
	return w, now.Sub(w.at) <= pingWait
}

func (p *pinger) removeLocked(id uint16, w waitingPing) {
	delete(p.waiting, id)
	if p.of[w.owner]--; p.of[w.owner] <= 0 {
		delete(p.of, w.owner)
	}
}

// echoReply builds the IPv4 packets of an echo reply from src to the device at dst.
func echoReply(src, dst netip.Addr, id, seq uint16, data []byte, ipID uint16) [][]byte {
	return echoPacket(header.ICMPv4EchoReply, src, dst, id, seq, data, ipID)
}

// echoPacket builds the IPv4 packets of an echo request or reply from src to the device at dst.
func echoPacket(typ header.ICMPv4Type, src, dst netip.Addr, id, seq uint16, data []byte, ipID uint16) [][]byte {
	m := header.ICMPv4(make([]byte, header.ICMPv4MinimumSize+len(data)))
	m.SetType(typ)
	m.SetIdent(id)
	m.SetSequence(seq)
	copy(m.Payload(), data)
	m.SetChecksum(header.ICMPv4Checksum(m[:header.ICMPv4MinimumSize], checksum.Checksum(data, 0)))
	return ipv4Packets(header.ICMPv4ProtocolNumber, src, dst, m, ipID)
}
