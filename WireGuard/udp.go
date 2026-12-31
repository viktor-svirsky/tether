package main

import (
	"net"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/checksum"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
)

// UDP works like a full-cone NAT: each device port gets one unconnected iPhone socket, whatever it
// talks to, and a reply from any address reaches that port. That's what a call or a game needs to
// connect straight to the other side after STUN, instead of through a relay. A socket per
// destination, which gVisor's UDP forwarder gives, looks like a symmetric NAT to the other side.
//
// Packets from devices arrive through handleUDP, outside gVisor's UDP endpoints. Replies don't go
// through gVisor at all: replyPackets builds the IPv4 packet and it goes straight to wireguard-go.
// IPv4 only: a device's tunnel address, from WireGuardSetup.swift, is IPv4, so it never sends
// IPv6. The client config still routes ::/0 into the tunnel, so nothing IPv6 leaks around it. The
// iPhone's side can be IPv6 all the same, when it reaches an IPv4 address through NAT64.

// cone is one device port's iPhone socket.
type cone struct {
	device netip.AddrPort // where the packets come from: a device's tunnel address, or a client behind a router
	owner  netip.Addr     // whose traffic it is, see Server.owner
	// traffic is the owner's byte counter, see Server.count. Set when the cone is kept, under s.mu.
	traffic *traffic
	// conn is IPv4 only. A socket for IPv4 and IPv6 gets its port from the free IPv6 ports alone,
	// and on macOS and iOS that port can be another app's IPv4 one, which then gets every reply.
	conn *net.UDPConn
	// conn64 reaches IPv4 hosts through the carrier's NAT64 when there's no IPv4 route. Opened by
	// the first packet that needs it, under lock, and nil until then.
	conn64 *net.UDPConn
	// route is the way out its sockets were made for, see egress.go. Nil without routes.
	route *egressRoute
	// out is never closed, so a late packet from handleUDP can't panic. done ends send instead.
	out  chan outgoing
	done chan struct{}
	// last is when the device last sent through the cone, in UnixNano. Replies don't move it. RFC
	// 4787 (REQ-6) has a NAT refresh a mapping on outbound packets and leaves inbound ones up to
	// it, and with a full cone anyone may send to the port, so a host that kept sending could hold
	// one of the device's cones forever. A call or a game sends both ways, so it stays open.
	last atomic.Int64
	// heard is where the device has sent, kept on a Wi-Fi network only, under lock: replies are
	// taken from there alone.
	heard map[netip.AddrPort]struct{}
	// dnsOnly holds while every packet has gone to port 53. Such a cone idles out after dnsIdle.
	dnsOnly atomic.Bool
	once    sync.Once
	// deliver, when set, takes the replies instead of a device: a SOCKS5 client's, see socks.go.
	deliver func(src netip.AddrPort, payload []byte)
	// queued is the payload bytes waiting in out, kept only while maxQueued is set: a SOCKS5
	// client's datagrams can be 64 KB each, so its queue has a byte cap too, see socksQueueBytes.
	queued    atomic.Int64
	maxQueued int64
	// lock is the server's s.mu. Close takes it, and so does handing a reply to the device, so
	// once Close returns no reply of this cone's can reach a device that gets its address later.
	lock *sync.Mutex
}

type outgoing struct {
	dst     netip.AddrPort
	payload []byte
}

// maxHeard caps a cone's heard, which starts over when full: each packet sent puts its
// destination back.
const maxHeard = 1024

func (c *cone) hearFrom(dst netip.AddrPort) {
	c.lock.Lock()
	defer c.lock.Unlock()
	if _, ok := c.heard[dst]; ok {
		return
	}
	if c.heard == nil || len(c.heard) >= maxHeard {
		c.heard = map[netip.AddrPort]struct{}{}
	}
	c.heard[dst] = struct{}{}
}

func (c *cone) hears(src netip.AddrPort) bool {
	c.lock.Lock()
	defer c.lock.Unlock()
	_, ok := c.heard[src]
	return ok
}

// sentTo notes a packet's destination: anything but a DNS lookup gives the cone the full udpIdle.
func (c *cone) sentTo(dst netip.AddrPort) {
	if dst.Port() != 53 {
		c.dnsOnly.Store(false)
	}
}

func (c *cone) idle() time.Duration {
	if c.dnsOnly.Load() {
		return dnsIdle
	}
	return udpIdle
}

func (c *cone) Close() error {
	c.lock.Lock()
	defer c.lock.Unlock()
	c.once.Do(func() {
		c.conn.Close()
		if c.conn64 != nil {
			c.conn64.Close()
		}
		close(c.done)
	})
	return nil
}

// nat64Conn is the cone's NAT64 socket, nil until a packet needed it.
func (c *cone) nat64Conn() *net.UDPConn {
	c.lock.Lock()
	defer c.lock.Unlock()
	return c.conn64
}

// handleUDP runs on wireguard-go's receive goroutine, since gVisor calls protocol handlers inline.
// So it never blocks: it finds or makes the device port's cone and queues the packet, or drops it.
func (s *Server) handleUDP(id stack.TransportEndpointID, pkt *stack.PacketBuffer) bool {
	device := addrPort(id.RemoteAddress, id.RemotePort)
	dst := addrPort(id.LocalAddress, id.LocalPort)
	if !device.Addr().Is4() {
		return true // handled: dropped
	}
	if dst == dnsAddr && s.upstream.Load().set() {
		s.lookup(device, pkt.Data().AsRange().ToSlice()) // Tether answers it, see dns.go
		return true
	}
	if !s.leaves(dst.Addr()) {
		return true
	}
	c := s.cone(device)
	if c == nil {
		return true
	}
	c.sentTo(dst)
	payload := pkt.Data().AsRange().ToSlice()
	select {
	case c.out <- outgoing{dst, payload}:
	default: // the queue is full, which is what a slow link does to UDP anyway
	}
	return true
}

// cone returns the device port's cone, making one when sharing is on. Nil when it can't.
func (s *Server) cone(device netip.AddrPort) *cone {
	s.mu.Lock()
	c := s.cones[device]
	owner := s.ownerLocked(device.Addr())
	full := s.conesOf[owner] >= s.maxCones || s.closed
	s.mu.Unlock()
	if c != nil {
		if c.owner != owner {
			return nil // SetPeers is closing it: the address belongs to someone else now
		}
		return c
	}
	if !owner.IsValid() || full {
		return nil
	}
	route, err := s.egress.admit()
	if err != nil {
		return nil
	}
	conn, err := s.listenUDP(route, "udp4")
	if err != nil {
		return nil
	}
	c = &cone{device: device, owner: owner, conn: conn, route: route, out: make(chan outgoing, 256), done: make(chan struct{}), lock: &s.mu}
	c.last.Store(s.now().UnixNano())
	c.dnsOnly.Store(true) // until handleUDP's sentTo sees a packet to another port, the first one included
	s.mu.Lock()
	if other := s.cones[device]; other != nil || s.ownerLocked(device.Addr()) != owner || s.conesOf[owner] >= s.maxCones || s.closed || !s.egress.holds(route) {
		// Another packet from the same port made one first, SetPeers changed the devices since
		// the owner was read, the owner's other ports reached the cap meanwhile, or Close
		// began, which closes only the cones it can see, or the route changed, which does too. Only
		// handleUDP makes cones, on one goroutine per device, so this is a guard, not a path.
		s.mu.Unlock()
		conn.Close()
		if other != nil && other.owner == owner {
			return other
		}
		return nil // the packet belonged to an owner that's gone, or came too late, so it goes too
	}
	c.traffic = s.trafficOfLocked(owner)
	s.cones[device] = c
	s.conesOf[owner]++
	if device.Addr() != owner {
		s.routed = true // a client's flow through the router
	}
	untrack := s.trackLocked(owner, netip.Addr{}, c)
	s.conesRunning.Add(2) // under s.mu, so it comes before Close's Wait or not at all
	s.mu.Unlock()
	go func() { defer s.conesRunning.Done(); s.send(c) }()
	go func() {
		defer s.conesRunning.Done()
		s.receive(c)
		c.Close()
		untrack()
		s.mu.Lock()
		if s.cones[device] == c {
			delete(s.cones, device)
		}
		release(s.conesOf, owner)
		s.mu.Unlock()
	}()
	return c
}

// send passes a device's packets on and counts the ones that went out.
func (s *Server) send(c *cone) {
	for {
		var o outgoing
		select {
		case o = <-c.out:
		case <-c.done:
			return
		}
		if c.maxQueued > 0 {
			c.queued.Add(-int64(len(o.payload)))
		}
		if s.blocks(o.dst.Addr()) {
			continue // queued before Block turned on
		}
		if s.wifi != nil {
			c.hearFrom(o.dst) // before the send, so a quick reply isn't dropped
		}
		err := s.sendWhileLive(c.route, c.conn, o.payload, s.toNet(o.dst))
		if noRoute(err) {
			if via, ok := s.viaNAT64(s.ctx, o.dst); ok {
				if conn64 := s.openNAT64(c); conn64 != nil {
					err = s.sendWhileLive(c.route, conn64, o.payload, s.toNet(via))
				}
			}
		}
		s.diag.sent(o.dst, err)
		if err == nil { // what didn't go out used no data
			s.count(c.traffic, true, len(o.payload))
			c.last.Store(s.now().UnixNano())
		}
	}
}

// nat64Network is the socket for the NAT64 by r. Pinned it's IPv6 only, which the NAT64's addresses
// are: one for both would need the pin of each family.
func nat64Network(r *egressRoute) string {
	if r.bound() != 0 {
		return "udp6"
	}
	return "udp"
}

// openNAT64 is the cone's NAT64 socket, opened the first time, with a goroutine that hands its
// replies to the device until the cone closes. Unless pinned it takes both IPv4 and IPv6: the
// NAT64's addresses are IPv6, and tests reach theirs on loopback IPv4. Nil when it can't open, or
// the cone, its route or the server ended.
func (s *Server) openNAT64(c *cone) *net.UDPConn {
	s.mu.Lock()
	defer s.mu.Unlock()
	if c.conn64 != nil {
		return c.conn64
	}
	select {
	case <-c.done:
		return nil
	default:
	}
	if s.closed {
		return nil
	}
	conn, err := s.listenUDP(c.route, nat64Network(c.route))
	if err != nil {
		return nil
	}
	c.conn64 = conn
	s.conesRunning.Add(1) // under s.mu, so it comes before Close's Wait or not at all
	go func() {
		defer s.conesRunning.Done()
		buf := make([]byte, 65535)
		for s.reply(c, conn, buf) == nil {
		}
		// A NAT64 socket nobody reads must not stay in use, so the cone goes, as with its own socket.
		c.Close()
	}()
	return conn
}

// receive hands replies from anyone to the device, until the cone's idle time passes without the
// device sending. The cone's NAT64 socket has a loop of its own, which ends when the cone closes.
// The idle time goes by the server's clock: s.after wakes the read when it's up, and the read
// looks again, since the device may have sent meanwhile. One timer per wait, not per packet.
func (s *Server) receive(c *cone) {
	buf := make([]byte, 65535)
	for {
		left := time.Unix(0, c.last.Load()).Add(c.idle()).Sub(s.now())
		if left <= 0 {
			return
		}
		c.conn.SetReadDeadline(time.Time{})
		stop := s.after(left, func() { c.conn.SetReadDeadline(time.Now()) })
		var err error
		for err == nil {
			err = s.reply(c, c.conn, buf)
		}
		stop()
		if ne, ok := err.(net.Error); !ok || !ne.Timeout() {
			return
		}
		// A timeout is the wait ending, or a test waking the read: quiet this way, so look again.
	}
}

// reply reads one packet from conn and hands it to the cone's device. The read's error, a timeout
// included, or net.ErrClosed once the cone closed.
func (s *Server) reply(c *cone, conn *net.UDPConn, buf []byte) error {
	n, from, err := conn.ReadFromUDPAddrPort(buf)
	if err != nil {
		return err
	}
	src := s.fromNAT64(s.fromNet(netip.AddrPortFrom(from.Addr().Unmap(), from.Port())))
	if !src.Addr().Is4() || s.blocks(src.Addr()) { // the cone takes replies from anyone, see SetBlockLocal
		return nil
	}
	if s.wifi != nil && !c.hears(src) {
		return nil // a full cone would let anyone on to the device
	}
	s.count(c.traffic, false, n)
	if c.deliver != nil {
		if c.closed() {
			return net.ErrClosed
		}
		c.deliver(src, buf[:n]) // not under s.mu: the client's socket may make it wait
		return nil
	}
	packets := replyPackets(src, c.device, buf[:n], s.nextID())
	s.mu.Lock()
	defer s.mu.Unlock()
	if c.closed() {
		return net.ErrClosed
	}
	for _, p := range packets {
		s.tun.inject(p)
	}
	return nil
}

func (c *cone) closed() bool {
	select {
	case <-c.done:
		return true
	default:
		return false
	}
}

func (s *Server) nextID() uint16 { return uint16(s.ipID.Add(1)) }

// replyPackets builds the IPv4 packets for a UDP reply.
func replyPackets(src, dst netip.AddrPort, payload []byte, id uint16) [][]byte {
	udpLen := header.UDPMinimumSize + len(payload)
	if udpLen > 0xffff-header.IPv4MinimumSize {
		return nil
	}
	srcAddr, dstAddr := tcpip.AddrFrom4(src.Addr().As4()), tcpip.AddrFrom4(dst.Addr().As4())
	datagram := make([]byte, udpLen)
	u := header.UDP(datagram)
	u.Encode(&header.UDPFields{SrcPort: src.Port(), DstPort: dst.Port(), Length: uint16(udpLen)})
	copy(datagram[header.UDPMinimumSize:], payload)
	xsum := header.PseudoHeaderChecksum(header.UDPProtocolNumber, srcAddr, dstAddr, uint16(udpLen))
	xsum = checksum.Checksum(payload, xsum)
	u.SetChecksum(^u.CalculateChecksum(xsum))
	return ipv4Packets(header.UDPProtocolNumber, src.Addr(), dst.Addr(), datagram, id)
}

// ipv4Packets wraps a datagram from src to the device at dst in IPv4, as fragments when it
// doesn't fit the tunnel's MTU. The device's own stack puts the fragments back together.
func ipv4Packets(proto tcpip.TransportProtocolNumber, src, dst netip.Addr, datagram []byte, id uint16) [][]byte {
	if len(datagram) > 0xffff-header.IPv4MinimumSize {
		return nil
	}
	// Each fragment but the last carries a multiple of 8 bytes.
	most := (MTU - header.IPv4MinimumSize) &^ 7
	var packets [][]byte
	for off := 0; off < len(datagram); off += most {
		end := min(off+most, len(datagram))
		flags := uint8(0)
		if end < len(datagram) {
			flags = header.IPv4FlagMoreFragments
		}
		p := make([]byte, header.IPv4MinimumSize+end-off)
		ip := header.IPv4(p)
		ip.Encode(&header.IPv4Fields{
			TotalLength:    uint16(len(p)),
			ID:             id,
			Flags:          flags,
			FragmentOffset: uint16(off),
			TTL:            64,
			Protocol:       uint8(proto),
			SrcAddr:        tcpip.AddrFrom4(src.As4()),
			DstAddr:        tcpip.AddrFrom4(dst.As4()),
		})
		ip.SetChecksum(^ip.CalculateChecksum())
		copy(p[header.IPv4MinimumSize:], datagram[off:end])
		packets = append(packets, p)
	}
	return packets
}
