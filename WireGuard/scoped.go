package main

// Looking a name up on one interface, for what the server looks up itself while pinned to it (see
// egress.go): the DoH server and the carrier's NAT64 prefix. The system's resolver asks wherever the
// iPhone's own route leads. DNSServiceQueryRecord with an interface's index asks its DNS servers
// only, and finds nothing on one that has none.

/*
#include <dns_sd.h>
#include <stdlib.h>
#include <string.h>

// tetherAnswers is what one query got: up to 16 addresses, each length bytes of it.
typedef struct {
	int n, done;
	uint8_t length[16];
	uint8_t address[16][16];
} tetherAnswers;

static void DNSSD_API tetherAnswer(DNSServiceRef ref, DNSServiceFlags flags, uint32_t interface, DNSServiceErrorType err,
	const char *name, uint16_t type, uint16_t class, uint16_t length, const void *data, uint32_t ttl, void *context) {
	tetherAnswers *a = context;
	if (err != kDNSServiceErr_NoError) {
		a->done = 1;
		return;
	}
	// A CNAME comes too, on the way to the addresses.
	if ((flags & kDNSServiceFlagsAdd) && a->n < 16 &&
		((type == kDNSServiceType_A && length == 4) || (type == kDNSServiceType_AAAA && length == 16))) {
		memcpy(a->address[a->n], data, length);
		a->length[a->n++] = length;
	}
	if (a->n > 0 && !(flags & kDNSServiceFlagsMoreComing)) {
		a->done = 1;
	}
}

static DNSServiceErrorType tetherQuery(DNSServiceRef *ref, uint32_t interface, const char *name, uint16_t type, tetherAnswers *a) {
	return DNSServiceQueryRecord(ref, kDNSServiceFlagsReturnIntermediates | kDNSServiceFlagsTimeout,
		interface, name, type, kDNSServiceClass_IN, tetherAnswer, a);
}
*/
import "C"

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"sync"
	"time"
	"unsafe"

	"golang.org/x/sys/unix"
)

// otherFamily is how long the addresses of one family wait for the other's.
const otherFamily = 300 * time.Millisecond

// scopedLookup is host's addresses as found on the interface index, -1 for this device alone: IPv4
// and IPv6 ones for the network "ip", IPv6 ones for "ip6". It waits until ctx ends at most.
func scopedLookup(ctx context.Context, index int, network, host string) ([]netip.Addr, error) {
	name := C.CString(strings.TrimSuffix(host, ".") + ".") // whole, so no search domain is added
	defer C.free(unsafe.Pointer(name))
	asking, enough := context.WithCancel(ctx)
	defer enough()
	types := []C.uint16_t{C.kDNSServiceType_A, C.kDNSServiceType_AAAA}
	if network == "ip6" {
		types = types[1:]
	}
	var found [2][]netip.Addr
	var errs [2]error
	var wg sync.WaitGroup
	for i, t := range types {
		wg.Go(func() {
			found[i], errs[i] = scopedQuery(asking, index, name, t)
			if len(found[i]) > 0 {
				time.AfterFunc(otherFamily, enough)
			}
		})
	}
	wg.Wait()
	if err := ctx.Err(); errors.Is(err, context.Canceled) {
		return nil, err
	}
	if addrs := append(found[0], found[1]...); len(addrs) > 0 {
		return addrs, nil
	}
	if err := errors.Join(errs[0], errs[1], ctx.Err()); err != nil {
		return nil, err
	}
	return nil, fmt.Errorf("no address for the name on interface %d", index) // no name: it can be a profile's
}

// scopedQuery is one DNSServiceQueryRecord, until it has its answers or ctx ends.
func scopedQuery(ctx context.Context, index int, name *C.char, recordType C.uint16_t) ([]netip.Addr, error) {
	// C's memory: the query keeps the pointer.
	a := (*C.tetherAnswers)(C.calloc(1, C.sizeof_tetherAnswers))
	defer C.free(unsafe.Pointer(a))
	var ref C.DNSServiceRef
	if code := C.tetherQuery(&ref, C.uint32_t(uint32(index)), name, recordType, a); code != 0 {
		return nil, fmt.Errorf("DNSServiceQueryRecord: %d", int(code))
	}
	defer C.DNSServiceRefDeallocate(ref)
	fds := []unix.PollFd{{Fd: int32(C.DNSServiceRefSockFD(ref)), Events: unix.POLLIN}}
	for a.done == 0 && ctx.Err() == nil {
		n, err := unix.Poll(fds, 20)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		if err != nil {
			return nil, err
		}
		if n > 0 {
			if code := C.DNSServiceProcessResult(ref); code != 0 {
				return nil, fmt.Errorf("DNSServiceProcessResult: %d", int(code))
			}
		}
	}
	var addrs []netip.Addr
	for i := range int(a.n) {
		b := C.GoBytes(unsafe.Pointer(&a.address[i]), C.int(a.length[i]))
		if ip, ok := netip.AddrFromSlice(b); ok {
			addrs = append(addrs, ip)
		}
	}
	return addrs, nil
}
