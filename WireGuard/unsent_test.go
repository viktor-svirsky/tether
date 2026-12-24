package main

import (
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"testing/iotest"
	"time"
)

// What the iPhone couldn't send doesn't count as data, or it would use up a device's limit.

// upCounted checks the upload the totals and the one device at 10.7.0.2 count.
func upCounted(t *testing.T, s *Server, want uint64) {
	t.Helper()
	if st, p := s.Stats(), deviceStats(t, s, "10.7.0.2"); st.Up != want || p.Up != want {
		t.Fatalf("counted %d up in all and %d for the device, want %d", st.Up, p.Up, want)
	}
}

// sendUDP sends one packet from the device to addr.
func sendUDP(t *testing.T, c *client, addr, data string) {
	t.Helper()
	conn, err := c.net.Dial("udp", addr)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	if _, err := conn.Write([]byte(data)); err != nil {
		t.Fatal(err)
	}
}

func TestAUDPSendThatFailedIsntCounted(t *testing.T) {
	for name, fail := range map[string]func(*Server){
		"refused": func(s *Server) {
			s.mu.Lock()
			defer s.mu.Unlock()
			s.sendTo = func(*net.UDPConn, []byte, netip.AddrPort) error { return syscall.ENOBUFS }
		},
		"no route, nor through NAT64": func(s *Server) {
			withoutIPv4(s)
			s.mu.Lock()
			defer s.mu.Unlock()
			s.sendTo = func(*net.UDPConn, []byte, netip.AddrPort) error { return unreachable("sendto") }
		},
	} {
		t.Run(name, func(t *testing.T) {
			s, c := setup(t)
			fail(s)
			sendUDP(t, c, net.JoinHostPort(remote, "9"), "hello")
			diagWithin(t, s, func(d diagStats) bool { return d.UDPFailed == 1 })
			upCounted(t, s, 0)
		})
	}
}

// A cone can close, when the device is paused say, between taking a packet and sending it.
func TestAUDPSendOnAClosedSocketIsntCounted(t *testing.T) {
	s, c := setup(t)
	sent := make(chan error, 1)
	s.mu.Lock()
	send := s.sendTo
	s.sendTo = func(conn *net.UDPConn, payload []byte, to netip.AddrPort) error {
		conn.Close()
		err := send(conn, payload, to)
		sent <- err
		return err
	}
	s.mu.Unlock()
	sendUDP(t, c, net.JoinHostPort(remote, "9"), "hello")
	select {
	case err := <-sent:
		if !errors.Is(err, net.ErrClosed) {
			t.Fatalf("sent with %v, want a closed socket", err)
		}
	case <-time.After(fetchTimeout()):
		t.Fatal("nothing was sent")
	}
	time.Sleep(100 * time.Millisecond) // the count would follow the send
	upCounted(t, s, 0)
}

// The first send fails for lack of an IPv4 route and the one through NAT64 goes: one packet, once.
func TestAUDPSendThroughNAT64IsCountedOnce(t *testing.T) {
	s, c := setup(t)
	withoutIPv4(s)
	conn, err := c.net.Dial("udp", udpEcho(t))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(fetchTimeout()))
	if _, err := conn.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Read(make([]byte, 100)); err != nil {
		t.Fatal(err)
	}
	waitFor(5*time.Second, func() bool { return s.Stats().Up != 0 })
	upCounted(t, s, 5)
}

// shortConn is a connection that broke: a write takes n bytes of it at most and fails.
type shortConn struct {
	net.Conn
	n int
}

func (c shortConn) Write(b []byte) (int, error) { return min(c.n, len(b)), syscall.EPIPE }

// failUploads makes every connection the server dials take n bytes of a write and fail.
func failUploads(s *Server, n int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	dial := s.dial
	s.dial = func(ctx context.Context, network, address string) (net.Conn, error) {
		conn, err := dial(ctx, network, address)
		if err != nil {
			return nil, err
		}
		return shortConn{conn, n}, nil
	}
}

func TestAFailedTCPUploadCountsOnlyWhatWentOut(t *testing.T) {
	for name, n := range map[string]int{"nothing": 0, "part": 3} {
		t.Run(name, func(t *testing.T) {
			s, c := setup(t)
			failUploads(s, n)
			conn := connect(t, c, farEnd(t, func(far *net.TCPConn) { io.Copy(io.Discard, far) }))
			if _, err := conn.Write([]byte("hello")); err != nil {
				t.Fatal(err)
			}
			if _, err := io.ReadAll(conn); err == nil {
				t.Fatal("a clean end after a failed upload")
			}
			upCounted(t, s, uint64(n))
		})
	}
}

// The proxy's connections go the same way as the tunnel's.
func TestAFailedProxyUploadCountsOnlyWhatWentOut(t *testing.T) {
	s, proxy := proxyOn(t)
	failUploads(s, 3)
	conn, r, status := tunnel(t, proxy, echoFarEnd(t))
	if status != http.StatusOK {
		t.Fatalf("CONNECT got %d", status)
	}
	if _, err := conn.Write([]byte("hello")); err != nil {
		t.Fatal(err)
	}
	if !ended(conn, r) {
		t.Fatal("the tunnel stayed open after a failed upload")
	}
	if m := s.statsMessage(); m.Up != 3 || m.Proxy.Up != 3 {
		t.Fatalf("counted %d up in all and %d for the proxy, want 3", m.Up, m.Proxy.Up)
	}
}

type writerFunc func([]byte) (int, error)

func (f writerFunc) Write(b []byte) (int, error) { return f(b) }

// Uploads count what Write took, also with an error. Downloads count what came from the internet,
// which the iPhone's data already paid for, whether or not the device took it.
func TestCopyCountsUploadsAsWrittenAndDownloadsAsRead(t *testing.T) {
	broken := errors.New("broken pipe")
	takes := func(n int, err error) io.Writer {
		return writerFunc(func([]byte) (int, error) { return n, err })
	}
	data := func() io.Reader { return strings.NewReader("hello") }
	for _, c := range []struct {
		name            string
		up              bool
		dst             io.Writer
		src             io.Reader
		counted, moved  int64
		err             error
		failedInWriting bool
	}{
		{"upload, all written", true, takes(5, nil), data(), 5, 5, io.EOF, false},
		{"upload, the last bytes with the end", true, takes(5, nil), iotest.DataErrReader(data()), 5, 5, io.EOF, false},
		{"upload, nothing written", true, takes(0, broken), data(), 0, 0, broken, true},
		{"upload, part written", true, takes(3, broken), data(), 3, 0, broken, true},
		{"download, nothing written", false, takes(0, broken), data(), 5, 0, broken, true},
		{"download, part written", false, takes(3, broken), data(), 5, 0, broken, true},
	} {
		t.Run(c.name, func(t *testing.T) {
			s, counts := &Server{}, &traffic{}
			var moved atomic.Int64
			err, writing := s.copy(c.dst, c.src, counts, c.up, &moved)
			if err != c.err || writing != c.failedInWriting {
				t.Fatalf("ended with %v, writing %v, want %v, %v", err, writing, c.err, c.failedInWriting)
			}
			total, device := s.up.Load(), counts.up.Load()
			if !c.up {
				total, device = s.down.Load(), counts.down.Load()
			}
			if total != uint64(c.counted) || device != uint64(c.counted) || moved.Load() != c.moved {
				t.Fatalf("counted %d in all and %d for the device, moved %d, want %d, %d and %d",
					total, device, moved.Load(), c.counted, c.counted, c.moved)
			}
		})
	}
}
