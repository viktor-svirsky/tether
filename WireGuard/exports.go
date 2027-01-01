package main

// The C API WireGuardServer.swift calls. One server at a time. Strings Go returns are malloc'd and
// the caller frees them with TetherWGFree. The server key is 32 raw bytes. The device list, the
// stats and the log are JSON messages with a version, see boundary.go and golog.go, which hold the
// work these only wrap.

/*
#include <stdlib.h>
#include <stdint.h>
*/
import "C"

import (
	"net/netip"
	"runtime/debug"
	"strings"
	"sync"
	"unsafe"
)

var (
	mu     sync.Mutex
	server *Server
)

func cerr(err error) *C.char {
	if err == nil {
		return nil
	}
	return C.CString(err.Error())
}

// survive turns a panic into an error message. A panic that leaves an exported function would end
// the whole app, not just the WireGuard server. Call it deferred, with the result to set.
func survive(result **C.char) {
	if r := recover(); r != nil {
		*result = C.CString(recovered(r))
	}
}

// TetherWGStart listens on port at each of hosts, a comma-separated list. wifi is nil on the
// hotspot, and a configWiFi on a Wi-Fi network, where hosts is the iPhone's one address there, with
// where the server's own connections go in it.
// Returns nil, or an error message.
//
//export TetherWGStart
func TetherWGStart(hosts *C.char, port C.int, privateKey *C.uint8_t, wifi *C.char) (result *C.char) {
	defer survive(&result)
	mu.Lock()
	defer mu.Unlock()
	if hosts == nil || privateKey == nil {
		return C.CString("no address or key")
	}
	if server != nil {
		server.Close()
		server = nil
	}
	var addrs []netip.Addr
	for _, h := range strings.Split(C.GoString(hosts), ",") {
		addr, err := netip.ParseAddr(h)
		if err != nil {
			return cerr(err)
		}
		addrs = append(addrs, addr)
	}
	var key [32]byte
	copy(key[:], unsafe.Slice((*byte)(privateKey), 32))
	var policy *wifiPolicy
	if wifi != nil {
		var err error
		if policy, err = parseWiFi(C.GoString(wifi)); err != nil {
			return cerr(err)
		}
	}
	s, err := StartWiFi(addrs, int(port), key, policy)
	if err != nil {
		return cerr(err)
	}
	server = s
	return nil
}

//export TetherWGStop
func TetherWGStop() {
	mu.Lock()
	defer mu.Unlock()
	if server == nil {
		return
	}
	s := server
	server = nil
	// A panic that leaves here would end the whole app, see survive. There's no error to return.
	defer func() { _ = recover() }()
	s.Close()
}

// TetherWGListenOn listens on hosts, a comma-separated list, instead, on the same port, and keeps
// every device's session (#219). Returns nil, or an error message.
//
//export TetherWGListenOn
func TetherWGListenOn(hosts *C.char) (result *C.char) {
	defer survive(&result)
	mu.Lock()
	defer mu.Unlock()
	if hosts == nil {
		return C.CString("no address")
	}
	if server == nil {
		return C.CString("not running")
	}
	var addrs []netip.Addr
	for _, h := range strings.Split(C.GoString(hosts), ",") {
		addr, err := netip.ParseAddr(h)
		if err != nil {
			return cerr(err)
		}
		addrs = append(addrs, addr)
	}
	return cerr(server.ListenOn(addrs))
}

// TetherWGRenewWiFi moves the Wi-Fi permission's deadline to untilMs, on CLOCK_MONOTONIC_RAW. Returns nil, or an error message: one
// that ran out can't be renewed, and the server takes and sends nothing from then on.
//
//export TetherWGRenewWiFi
func TetherWGRenewWiFi(untilMs C.longlong) (result *C.char) {
	defer survive(&result)
	return cerr(renewWiFi(int64(untilMs)))
}

// TetherWGSetEgress says where the server's own connections go from now on, in a JSON
// configEgress. Another route ends what went out on the old one before this returns. Returns nil, or
// an error message: a stale or lapsed decision changes nothing.
//
//export TetherWGSetEgress
func TetherWGSetEgress(message *C.char) (result *C.char) {
	defer survive(&result)
	if message == nil {
		return C.CString("no route")
	}
	return cerr(setEgress(C.GoString(message)))
}

// TetherWGConfigure lets in exactly the devices in a JSON configMessage. Returns nil, or an error
// message.
//
//export TetherWGConfigure
func TetherWGConfigure(message *C.char) (result *C.char) {
	defer survive(&result)
	if message == nil {
		return C.CString("no device list")
	}
	return cerr(configure(C.GoString(message)))
}

// TetherWGSetPage opens the config page to the devices at hosts, comma-separated, "" for nowhere:
// the addresses where its listener is ready now. Returns nil, or an error message.
//
//export TetherWGSetPage
func TetherWGSetPage(hosts *C.char) (result *C.char) {
	defer survive(&result)
	if hosts == nil {
		return C.CString("no page addresses")
	}
	return cerr(setPage(C.GoString(hosts)))
}

// TetherWGFreeMemory gives memory the GC has freed back to iOS. Swift calls it on a memory warning.
//
//export TetherWGFreeMemory
func TetherWGFreeMemory() { debug.FreeOSMemory() }

// TetherWGStats returns a JSON statsMessage, or nil when the server isn't running.
//
//export TetherWGStats
func TetherWGStats() (result *C.char) {
	// A panic that leaves here would end the whole app, see survive. This one is dropped on
	// purpose: Swift reads nil as no stats this round and keeps the last counters it read.
	defer func() {
		if recover() != nil {
			result = nil
		}
	}()
	js, ok := statsJSON(false)
	if !ok {
		return nil
	}
	return C.CString(js)
}

// TetherWGFreshStats is TetherWGStats after reading the devices' handshakes again, which TetherWGStats
// gives as of the last read: up to 10 seconds old. For a check that mustn't miss a device that
// has just connected (#388).
//
//export TetherWGFreshStats
func TetherWGFreshStats() (result *C.char) {
	// A panic that leaves here would end the whole app, see survive. Dropped like TetherWGStats'.
	defer func() {
		if recover() != nil {
			result = nil
		}
	}()
	js, ok := statsJSON(true)
	if !ok {
		return nil
	}
	return C.CString(js)
}

// TetherWGNAT64 returns the NAT64 prefix the server reaches IPv4 addresses through, like
// "64:ff9b::/96", "" while the first lookup of it runs, or nil when the server isn't running. See
// Server.NAT64.
//
//export TetherWGNAT64
func TetherWGNAT64() (result *C.char) {
	// A panic that leaves here would end the whole app, see survive. Dropped like TetherWGStats':
	// Swift reads nil as no server.
	defer func() {
		if recover() != nil {
			result = nil
		}
	}()
	mu.Lock()
	defer mu.Unlock()
	if server == nil {
		return nil
	}
	return C.CString(server.NAT64())
}

// TetherWGLog returns a JSON logMessage of the server's lines since the last call, or nil when there
// are none. It works with no server running, so the lines of one that stopped aren't lost.
//
//export TetherWGLog
func TetherWGLog() (result *C.char) {
	// A panic that leaves here would end the whole app, see survive. Dropped like TetherWGStats'.
	defer func() {
		if recover() != nil {
			result = nil
		}
	}()
	js, ok := logJSON()
	if !ok {
		return nil
	}
	return C.CString(js)
}

// TetherWGProbe pings the device at target, count times, everyMs apart, to measure its link to this
// iPhone (#378). The result comes in the stats. Returns nil, or an error message.
//
//export TetherWGProbe
func TetherWGProbe(target *C.char, count, everyMs C.int) (result *C.char) {
	defer survive(&result)
	if target == nil {
		return C.CString("no address")
	}
	return cerr(probe(C.GoString(target), int(count), int(everyMs)))
}

// TetherWGProbeCarrier pings target from the iPhone, count times, everyMs apart, to measure its link
// to the internet (#378). The result comes in the stats. series gets the series' number, the running
// one's while one runs, 0 on an error. Returns nil, or an error message.
//
//export TetherWGProbeCarrier
func TetherWGProbeCarrier(target *C.char, count, everyMs C.int, series *C.int) (result *C.char) {
	if series != nil {
		*series = 0 // until a series has its number, so an error or a panic says none
	}
	defer survive(&result)
	if target == nil {
		return C.CString("no address")
	}
	n, err := probeCarrier(C.GoString(target), int(count), int(everyMs))
	if series != nil {
		*series = C.int(n)
	}
	return cerr(err)
}

// TetherWGCheck starts the iPhone's part of the config page's connection check (#524), or joins the
// running one. The result comes in the stats under the number returned, 0 when none started.
//
//export TetherWGCheck
func TetherWGCheck() (id C.int) {
	// A panic that leaves here would end the whole app, see survive. Swift reads 0 as no check.
	defer func() {
		if recover() != nil {
			id = 0
		}
	}()
	n, err := check()
	if err != nil {
		return 0
	}
	return C.int(n)
}

// TetherWGCancelCheck ends a running check, and returns once nothing of it is on its way out.
//
//export TetherWGCancelCheck
func TetherWGCancelCheck() {
	// A panic that leaves here would end the whole app, see survive. There's no error to return.
	defer func() { _ = recover() }()
	cancelCheck()
}

// TetherWGStopProbes ends the running series, the carrier's too, when Tether leaves the screen.
//
//export TetherWGStopProbes
func TetherWGStopProbes() {
	// A panic that leaves here would end the whole app, see survive. There's no error to return.
	defer func() { _ = recover() }()
	stopProbes()
}

// TetherWGStopCarrier ends the carrier's running series alone, when Home goes behind another screen.
//
//export TetherWGStopCarrier
func TetherWGStopCarrier() {
	// A panic that leaves here would end the whole app, see survive. There's no error to return.
	defer func() { _ = recover() }()
	stopCarrier()
}

//export TetherWGFree
func TetherWGFree(p *C.char) { C.free(unsafe.Pointer(p)) }

func main() {}
