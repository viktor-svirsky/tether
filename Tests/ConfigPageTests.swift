import JavaScriptCore
import XCTest
@testable import TetherCore

/// What the config page reads from a request, and the answers it sends.
final class ConfigPageTests: XCTestCase {
    private func request(_ text: String, hosts: [String] = ["172.20.10.1"]) -> ConfigPage.Request {
        ConfigPage.Request(Data(text.utf8), hosts: hosts)
    }

    private let download = "GET \(ConfigPage.downloadPath(nonce: "0123456789abcdef")) HTTP/1.1\r\n"

    func testTheRequestLineSaysWhatIsAsked() {
        let cases: [(head: String, request: ConfigPage.Request, line: UInt)] = [
            ("GET / HTTP/1.1\r\nHost: 172.20.10.1\r\n\r\n", .page, #line),
            ("GET / HTTP/1.0\r\n\r\n", .page, #line),
            ("GET /?from=qr HTTP/1.1\r\n\r\n", .page, #line), // the query is ignored
            ("GET /Tether.conf?t=\(ConfigPage.token) HTTP/1.1\r\n\r\n", .config(), #line),
            ("GET /Tether.conf?x=1&t=\(ConfigPage.token) HTTP/1.1\r\n\r\n", .config(), #line),
            ("GET /favicon.ico HTTP/1.1\r\n\r\n", .notFound, #line),
            ("GET /tether.conf HTTP/1.1\r\n\r\n", .notFound, #line), // paths are case-sensitive
            ("GET /Tether.conf/ HTTP/1.1\r\n\r\n", .notFound, #line),
            ("HEAD / HTTP/1.1\r\n\r\n", .pageHead, #line),
            ("HEAD /Tether.conf?t=\(ConfigPage.token) HTTP/1.1\r\n\r\n", .configHead(), #line),
            ("GET /Tether-Mac.conf?t=\(ConfigPage.token) HTTP/1.1\r\n\r\n", .notFound, #line), // the old link for a Mac (#65)
            ("HEAD /favicon.ico HTTP/1.1\r\n\r\n", .notFound, #line),
            ("GET /proxy.pac HTTP/1.1\r\nHost: 172.20.10.1\r\n\r\n", .pac, #line), // #346
            ("GET /proxy.pac?v=2 HTTP/1.1\r\n\r\n", .pac, #line),
            ("HEAD /proxy.pac HTTP/1.1\r\n\r\n", .pacHead, #line),
            ("GET /Proxy.pac HTTP/1.1\r\n\r\n", .notFound, #line),
            ("GET /proxy.pac/ HTTP/1.1\r\n\r\n", .notFound, #line),
            ("POST /proxy.pac HTTP/1.1\r\n\r\n", .notGet, #line),
            ("OPTIONS / HTTP/1.1\r\n\r\n", .notGet, #line),
            ("POST /Tether.conf HTTP/1.1\r\n\r\n", .notGet, #line),
            ("get / HTTP/1.1\r\n\r\n", .notGet, #line), // methods are case-sensitive
            ("", .malformed, #line),
            ("GET / HTTP/1.1", .malformed, #line), // no line end
            ("GET /\r\n\r\n", .malformed, #line), // HTTP/0.9
            ("GET / SPDY/3\r\n\r\n", .malformed, #line),
            ("GET  / HTTP/1.1\r\n\r\n", .malformed, #line), // two spaces
            ("GET http://172.20.10.1/ HTTP/1.1\r\n\r\n", .malformed, #line), // only the path form
            ("GET / HTTP/1.1 extra\r\n\r\n", .malformed, #line),
        ]
        for c in cases {
            XCTAssertEqual(request(c.head), c.request, line: c.line)
        }
        XCTAssertEqual(ConfigPage.Request(Data([0x47, 0x45, 0x54, 0x20, 0xFF, 0xFE, 0x0D, 0x0A]), hosts: []), .malformed, "not UTF-8")
    }

    /// A page from another site that points its name at the iPhone (DNS rebinding) sends its own name
    /// as Host, and gets a 400 instead of a config it could read (#158).
    func testOnlyTetherOwnAddressesAreAcceptedAsHost() {
        let hosts = ["172.20.10.1", "2607:fb91:88a2:e822::1"]
        let cases: [(host: String?, request: ConfigPage.Request, line: UInt)] = [
            ("172.20.10.1", .config(nonce: "0123456789abcdef"), #line),
            ("172.20.10.1:80", .config(nonce: "0123456789abcdef"), #line),
            ("[2607:fb91:88a2:e822::1]", .config(nonce: "0123456789abcdef"), #line),
            ("[2607:FB91:88A2:E822:0:0:0:1]:80", .config(nonce: "0123456789abcdef"), #line), // the same address, written another way
            (nil, .config(nonce: "0123456789abcdef"), #line), // HTTP/1.0 may send none, and a rebinding browser always does
            ("evil.example", .malformed, #line),
            ("172.20.10.1.", .malformed, #line), // a trailing dot is a name, not the address
            ("evil.example:80", .malformed, #line),
            ("172.20.10.2", .malformed, #line),
            ("[2607:fb91:88a2:e822::2]", .malformed, #line),
            ("", .malformed, #line),
        ]
        for c in cases {
            let head = download + (c.host.map { "Host: \($0)\r\n" } ?? "") + "\r\n"
            XCTAssertEqual(request(head, hosts: hosts), c.request, c.host ?? "none", line: c.line)
        }
        XCTAssertEqual(request("GET / HTTP/1.1\r\nhOsT:  evil.example \r\n\r\n"), .malformed, "the name is case-insensitive")
        XCTAssertEqual(request("GET /proxy.pac HTTP/1.1\r\nHost: evil.example\r\n\r\n"), .malformed, "the PAC too")
    }

    /// The page's link carries a code of its own with each page (`n=`), so a repeat download goes only
    /// to the device that has that page. A link without one, or with an empty one, still downloads.
    func testTheDownloadLinkCarriesThePagesCode() {
        let t = ConfigPage.token
        let cases: [(head: String, request: ConfigPage.Request, line: UInt)] = [
            ("GET /Tether.conf?t=\(t)&n=a1b2 HTTP/1.1\r\n\r\n", .config(nonce: "a1b2"), #line),
            ("GET /Tether.conf?n=a1b2&t=\(t) HTTP/1.1\r\n\r\n", .config(nonce: "a1b2"), #line),
            ("HEAD /Tether.conf?t=\(t)&n=a1b2 HTTP/1.1\r\n\r\n", .configHead(nonce: "a1b2"), #line),
            ("GET /Tether.conf?t=\(t)&n=a1b2#x HTTP/1.1\r\n\r\n", .config(nonce: "a1b2"), #line),
            ("GET /Tether.conf?t=\(t)&n=a1b2&n=c3 HTTP/1.1\r\n\r\n", .config(nonce: "a1b2"), #line), // the first
            ("GET /Tether.conf?t=\(t)&n= HTTP/1.1\r\n\r\n", .config(), #line),
            ("GET /Tether.conf?t=\(t)&n HTTP/1.1\r\n\r\n", .config(), #line),
            ("GET /Tether.conf?t=\(t)&N=a1b2 HTTP/1.1\r\n\r\n", .config(), #line),
            ("GET /Tether.conf?t=\(t)&nn=a1b2 HTTP/1.1\r\n\r\n", .config(), #line),
            ("GET /Tether.conf?n=a1b2 HTTP/1.1\r\n\r\n", .configWithoutToken, #line),
            ("HEAD /Tether.conf?n=a1b2 HTTP/1.1\r\n\r\n", .pageHead, #line),
            ("GET /?n=a1b2 HTTP/1.1\r\n\r\n", .page, #line),
        ]
        for c in cases {
            XCTAssertEqual(request(c.head), c.request, line: c.line)
        }
        XCTAssertEqual(request("GET \(ConfigPage.downloadPath(nonce: "a1b2")) HTTP/1.1\r\n\r\n"), .config(nonce: "a1b2"))
        XCTAssertEqual(ConfigPage.Request.config(nonce: "a1b2").nonce, "a1b2")
        XCTAssertEqual(ConfigPage.Request.configHead(nonce: "a1b2").nonce, "a1b2")
        XCTAssertNil(ConfigPage.Request.page.nonce)
        let html = String(decoding: ConfigPage.page(.ready, nonce: "a1b2").body, as: UTF8.self)
        XCTAssertTrue(html.contains("href=\"/Tether.conf?t=\(t)&amp;n=a1b2\""), html)
        let nonce = ConfigPage.newNonce()
        XCTAssertGreaterThanOrEqual(nonce.count, 16)
        XCTAssertTrue(nonce.allSatisfy(\.isHexDigit))
        XCTAssertNotEqual(ConfigPage.newNonce(), nonce)
    }

    /// Another site can make a browser on the hotspot fetch the download (an <img>, say), and each
    /// download claims the ready device. Without the token from the page it gets the page (#158).
    func testADownloadWithoutThePagesTokenGetsThePage() {
        XCTAssertEqual(request("GET /Tether.conf HTTP/1.1\r\n\r\n"), .configWithoutToken)
        XCTAssertEqual(request("GET /Tether.conf?t=wrong HTTP/1.1\r\n\r\n"), .configWithoutToken)
        XCTAssertEqual(request("GET /Tether.conf?t=\(ConfigPage.token)x HTTP/1.1\r\n\r\n"), .configWithoutToken)
        XCTAssertEqual(request("HEAD /Tether.conf HTTP/1.1\r\n\r\n"), .pageHead, "no config headers either")
        // Everything a download needs is there, so only the missing token keeps the ready device unclaimed.
        var setup = WireGuardSetup.new()
        setup.prepareReady()
        var handler = ConfigPageHandler()
        let inputs = ConfigPageHandler.Inputs(letIn: true, onScreen: true, ready: setup.ready, host: "172.20.10.1",
                                              config: "[Interface]\n", stale: [], hosts: ["172.20.10.1"], now: Date(), nonce: "a1b2")
        XCTAssertEqual(handler.answer(.configWithoutToken, from: "172.20.10.3", inputs),
                       .answer(ConfigPage.page(.ready, tunnel: .notConnected, nonce: "a1b2", status: .notFound)), "the page with a 404, not a download")
        XCTAssertTrue(String(decoding: ConfigPage.page(.ready).body, as: UTF8.self).contains("href=\"/Tether.conf?t=\(ConfigPage.token)\""))
        XCTAssertGreaterThanOrEqual(ConfigPage.token.count, 16)
    }

    /// On an IPv6-only carrier the page listens on a global address. Only the hotspot's own /64 and
    /// link-local clients are answered, not the internet (#159). IPv4 on the hotspot is NATed.
    func testOnlyClientsOnTheHotspotAreAnswered() {
        let hosts = ["172.20.10.1", "2607:fb91:88a2:e822::1"]
        XCTAssertTrue(ConfigPage.onHotspot("172.20.10.3", hosts: hosts))
        XCTAssertTrue(ConfigPage.onHotspot("2607:fb91:88a2:e822:1c2d:3e4f:5a6b:7c8d", hosts: hosts))
        XCTAssertTrue(ConfigPage.onHotspot("fe80::1c2d:3e4f:5a6b:7c8d%bridge100", hosts: hosts))
        XCTAssertFalse(ConfigPage.onHotspot("2001:db8::7", hosts: hosts))
        XCTAssertFalse(ConfigPage.onHotspot("2607:fb91:88a2:e823::5", hosts: hosts), "the next /64")
        XCTAssertFalse(ConfigPage.onHotspot("2001:db8::7", hosts: ["172.20.10.1"]), "no IPv6 here at all")
        XCTAssertFalse(ConfigPage.onHotspot("somewhere:80", hosts: hosts), "not an address: refused, not let through")
    }

    func testAHeadIsCompleteAtTheEmptyLine() {
        XCTAssertFalse(ConfigPage.headComplete(Data("GET / HTTP/1.1\r\nHost: x\r\n".utf8)))
        XCTAssertTrue(ConfigPage.headComplete(Data("GET / HTTP/1.1\r\nHost: x\r\n\r\n".utf8)))
    }

    /// The parts of a response, split the way a client reads it.
    private func parts(_ response: ConfigPage.Response) throws -> (status: String, headers: [String: String], body: Data) {
        let bytes = response.bytes
        let end = try XCTUnwrap(bytes.range(of: Data("\r\n\r\n".utf8)))
        let head = try XCTUnwrap(String(data: bytes[..<end.lowerBound], encoding: .utf8))
        var lines = head.components(separatedBy: "\r\n")
        let status = lines.removeFirst()
        var headers: [String: String] = [:]
        for line in lines {
            let pair = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            XCTAssertEqual(pair.count, 2, line)
            XCTAssertNil(headers[pair[0]], "\(pair[0]) twice")
            headers[pair[0]] = pair[1]
        }
        return (status, headers, Data(bytes[end.upperBound...]))
    }

    /// The config holds a private key: it's never cached, never shown as text, and the page runs no scripts.
    func testEveryAnswerIsClosedUncachedAndScriptFree() throws {
        let all: [(ConfigPage.Response, String)] = [
            (ConfigPage.page(.ready), "HTTP/1.1 200 OK"),
            (ConfigPage.page(.openTether), "HTTP/1.1 200 OK"),
            (ConfigPage.page(.openTether, status: .notFound), "HTTP/1.1 404 Not Found"),
            (ConfigPage.page(.noConfig, status: .unavailable), "HTTP/1.1 503 Service Unavailable"),
            (ConfigPage.config("[Interface]\n", fileName: "Tether-Device.conf"), "HTTP/1.1 200 OK"),
            (ConfigPage.notFound, "HTTP/1.1 404 Not Found"),
            (ConfigPage.notGet, "HTTP/1.1 405 Method Not Allowed"),
            (ConfigPage.malformed, "HTTP/1.1 400 Bad Request"),
            (ConfigPage.pac(proxy: "172.20.10.1"), "HTTP/1.1 200 OK"),
            (ConfigPage.pac(proxy: nil), "HTTP/1.1 200 OK"),
        ]
        for (response, status) in all {
            let p = try parts(response)
            XCTAssertEqual(p.status, status)
            XCTAssertEqual(p.headers["Content-Length"], String(response.body.count), status)
            XCTAssertEqual(p.body, response.body, status)
            XCTAssertEqual(p.headers["Cache-Control"], "no-store", status)
            XCTAssertEqual(p.headers["X-Content-Type-Options"], "nosniff", status)
            XCTAssertEqual(p.headers["Referrer-Policy"], "no-referrer", status)
            XCTAssertEqual(p.headers["Connection"], "close", status)
            XCTAssertTrue(p.headers["Content-Security-Policy"]?.hasPrefix("default-src 'none'") ?? false, status)
        }
        XCTAssertEqual(try parts(ConfigPage.notGet).headers["Allow"], "GET, HEAD")
    }

    func testAHeadAnswerHasTheGetsLengthAndNoBody() throws {
        let get = ConfigPage.config("[Interface]\n", fileName: "Tether-Device.conf")
        let head = try parts(get.forHead)
        XCTAssertEqual(head.headers["Content-Length"], String(get.body.count))
        XCTAssertTrue(head.body.isEmpty)
        XCTAssertEqual(head.headers["Content-Disposition"], "attachment; filename=\"Tether-Device.conf\"")
    }

    func testTheConfigDownloadsAsAFileNamedForTheDevice() throws {
        let text = "[Interface]\nPrivateKey = abc\n"
        let p = try parts(ConfigPage.config(text, fileName: "Tether-Device-2.conf"))
        XCTAssertEqual(p.headers["Content-Type"], "application/octet-stream")
        XCTAssertEqual(p.headers["Content-Disposition"], "attachment; filename=\"Tether-Device-2.conf\"")
        XCTAssertEqual(String(data: p.body, encoding: .utf8), text)
    }

    func testOnlyAReadyPageLinksTheConfig() throws {
        func html(_ state: ConfigPage.State) throws -> String {
            let p = try parts(ConfigPage.page(state))
            XCTAssertEqual(p.headers["Content-Type"], "text/html; charset=utf-8")
            return try XCTUnwrap(String(data: p.body, encoding: .utf8))
        }
        let ready = try html(.ready)
        XCTAssertTrue(ready.contains("href=\"/Tether.conf?t=\(ConfigPage.token)\""))
        XCTAssertTrue(ready.contains("Then import it in the WireGuard app."))
        // The button comes first, then the steps, then the steps for each system.
        let button = try XCTUnwrap(ready.range(of: "Download the config"))
        let steps = try XCTUnwrap(ready.range(of: "<details"))
        XCTAssertLessThan(button.lowerBound, steps.lowerBound)
        XCTAssertEqual(ready.components(separatedBy: "<p>").count - 1, 3, "the button and two lines")
        let open = try html(.openTether)
        XCTAssertFalse(open.contains("Tether.conf"))
        XCTAssertTrue(open.contains("Open Tether on the iPhone"))
        let closed = try html(.openAddDevice)
        XCTAssertFalse(closed.contains("Tether.conf"))
        XCTAssertTrue(closed.contains("open Add a device"))
        let none = try html(.noConfig)
        XCTAssertFalse(none.contains("Tether.conf"))
        XCTAssertTrue(none.contains("can't make a config"))
    }

    private func html(_ state: ConfigPage.State) throws -> String {
        try XCTUnwrap(String(data: parts(ConfigPage.page(state)).body, encoding: .utf8))
    }

    /// The page ends at a working tunnel, not at the import (#179).
    func testTheReadyPageEndsWithTurningTheTunnelOn() throws {
        let ready = try html(.ready)
        let importLine = try XCTUnwrap(ready.range(of: "Then import it in the WireGuard app."))
        let last = try XCTUnwrap(ready.range(of: "<p>Turn the tunnel on. Tether on the iPhone then shows this device as connected.</p>"))
        XCTAssertLessThan(importLine.lowerBound, last.lowerBound)
        XCTAssertLessThan(last.lowerBound, try XCTUnwrap(ready.range(of: "<details")).lowerBound)
    }

    /// The computer often has internet through the hotspot by now, so the install hints are links,
    /// and shown without a tap (#179).
    func testTheInstallHintsAreOpenLinks() throws {
        let ready = try html(.ready)
        XCTAssertTrue(ready.contains("<details open>"))
        XCTAssertTrue(ready.contains("<a href=\"https://www.wireguard.com/install/\">wireguard.com/install</a>"))
        XCTAssertTrue(ready.contains("<a href=\"https://apps.apple.com/app/wireguard/id1451685025\">the Mac App Store</a>"))
    }

    /// A waiting page moves on by itself once the iPhone is ready (#179). It goes back to the page,
    /// not to the URL it was served at: that can be a download link, and a download claims the device.
    func testOnlyTheWaitingPagesReloadThemselves() throws {
        let refresh = "<meta http-equiv=\"refresh\" content=\"5; url=/\">"
        XCTAssertFalse(try html(.ready).contains("http-equiv=\"refresh\""))
        for state in [ConfigPage.State.openTether, .openAddDevice, .noConfig] {
            let page = try html(state)
            XCTAssertTrue(page.contains(refresh), "\(state)")
            XCTAssertFalse(page.contains("reload this page"), "\(state)")
        }
    }

    /// The instruction reads in the text colour, only the hints are grey (#179).
    func testOnlyTheHintsAreGrey() throws {
        let ready = try html(.ready)
        XCTAssertTrue(ready.contains("li, summary { color: var(--muted); }"))
        XCTAssertFalse(ready.contains("p, li, summary"))
        XCTAssertFalse(ready.contains("--card"), "defined and never used")
    }

    /// A config that no longer works is why the device can't connect, so the page says it first.
    func testAConfigThatNoLongerWorksIsSaidFirst() throws {
        func html(_ state: ConfigPage.State, _ stale: ConfigPage.Stale?) throws -> String {
            try XCTUnwrap(String(data: parts(ConfigPage.page(state, stale: stale)).body, encoding: .utf8))
        }
        let device = "This device's config no longer works. Delete its tunnel in WireGuard and add it again."
        let oldKeys = "A device here has an old config. If it's this one, delete its tunnel in WireGuard and add it again."
        let ready = try html(.ready, .thisDevice)
        let line = try XCTUnwrap(ready.range(of: device))
        XCTAssertLessThan(line.lowerBound, try XCTUnwrap(ready.range(of: "Download the config")).lowerBound)
        XCTAssertTrue(try html(.openTether, .oldKeys).contains(oldKeys))
        XCTAssertTrue(try html(.openTether, .oldKeys).contains("Open Tether on the iPhone"))
        for state in [ConfigPage.State.ready, .openTether, .openAddDevice, .noConfig] {
            let plain = try html(state, nil)
            XCTAssertFalse(plain.contains("no longer works") || plain.contains("old config"), "\(state)")
        }
    }

    /// Whether this device's tunnel works, in one line before the rest (#63). A config that no
    /// longer works says more, so that line comes instead.
    func testThePageSaysWhetherThisDeviceIsConnected() throws {
        func html(_ tunnel: ConfigPage.Tunnel?, stale: ConfigPage.Stale? = nil) throws -> String {
            try XCTUnwrap(String(data: parts(ConfigPage.page(.ready, stale: stale, tunnel: tunnel)).body, encoding: .utf8))
        }
        let connected = try html(.connected)
        let line = try XCTUnwrap(connected.range(of: "<p id=\"tunnel\">This device is connected to Tether.</p>"))
        XCTAssertLessThan(line.lowerBound, try XCTUnwrap(connected.range(of: "Download the config")).lowerBound)
        XCTAssertTrue(try html(.notConnected).contains(
            "<p id=\"tunnel\">This device isn't connected to Tether. If it has a config, turn its tunnel on in WireGuard.</p>"))
        XCTAssertFalse(try html(nil).contains("id=\"tunnel\""))
        let stale = try html(.notConnected, stale: .thisDevice)
        XCTAssertTrue(stale.contains("This device's config no longer works."))
        XCTAssertFalse(stale.contains("id=\"tunnel\""), "one line, and that one says more")
    }

    func testTheAddressLeavesOutPort80() {
        XCTAssertEqual(ConfigPage.url(host: "172.20.10.1", port: 80), "http://172.20.10.1")
        XCTAssertEqual(ConfigPage.url(host: "172.20.10.1", port: 8080), "http://172.20.10.1:8080")
        XCTAssertEqual(ConfigPage.url(host: "2607:fb91::1", port: 80), "http://[2607:fb91::1]")
        XCTAssertEqual(ConfigPage.url(host: "2607:fb91::1", port: 8080), "http://[2607:fb91::1]:8080")
    }

    // MARK: The PAC (#346)

    /// What FindProxyForURL says for `host`, run in JavaScriptCore with none of a PAC runtime's own
    /// functions (isPlainHostName, isInNet and the rest): the script mustn't need them, and isInNet
    /// would look the name up, which the device can't do on its own off the hotspot.
    private func findProxy(_ pac: ConfigPage.Response, _ host: String, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(String(decoding: pac.body, as: UTF8.self))
        XCTAssertNil(context.exception, "the script", file: file, line: line)
        let url = host.contains(":") && !host.hasPrefix("[") ? "http://[\(host)]/" : "http://\(host)/"
        let result = context.objectForKeyedSubscript("FindProxyForURL").call(withArguments: [url, host])
        XCTAssertNil(context.exception, host, file: file, line: line)
        return try XCTUnwrap(result?.toString(), file: file, line: line)
    }

    func testThePACIsAScriptNoPageCanRun() throws {
        let p = try parts(ConfigPage.pac(proxy: "172.20.10.1"))
        XCTAssertEqual(p.headers["Content-Type"], "application/x-ns-proxy-autoconfig")
        XCTAssertNil(p.headers["Content-Disposition"], "the system reads it, nobody saves it")
        let head = try parts(ConfigPage.pac(proxy: "172.20.10.1").forHead)
        XCTAssertEqual(head.headers["Content-Length"], String(ConfigPage.pac(proxy: "172.20.10.1").body.count))
        XCTAssertTrue(head.body.isEmpty)
    }

    /// The proxy for the internet, with DIRECT after it, so a device that left the hotspot with the
    /// PAC still cached goes direct once the proxy doesn't answer. Names that only the device's own
    /// network knows (a plain name, .local) and addresses on it go direct.
    func testThePACSendsTheInternetThroughTheProxy() throws {
        let pac = ConfigPage.pac(proxy: "172.20.10.1")
        let proxy = "PROXY 172.20.10.1:\(ProxyAddress.port); DIRECT"
        let cases: [(host: String, answer: String, line: UInt)] = [
            ("example.com", proxy, #line),
            ("WWW.Example.COM", proxy, #line),
            ("example.com.", proxy, #line),
            ("93.184.216.34", proxy, #line),
            ("2606:4700::1111", proxy, #line),
            ("localnet.example", proxy, #line),
            ("example.local.com", proxy, #line),
            ("1.2.3", proxy, #line), // not an address: a name
            ("172.32.0.1", proxy, #line), // just past 172.16.0.0/12
            ("100.128.0.1", proxy, #line), // just past 100.64.0.0/10
            ("198.18.0.1", proxy, #line), // a proxy app's fake addresses stay open, see local.go
            ("printer", "DIRECT", #line),
            ("localhost", "DIRECT", #line),
            ("MacBook.local", "DIRECT", #line),
            ("macbook.local.", "DIRECT", #line),
            ("127.0.0.1", "DIRECT", #line),
            ("172.20.10.3", "DIRECT", #line), // the hotspot itself
            ("172.20.10.1", "DIRECT", #line),
            ("169.254.10.20", "DIRECT", #line),
            ("::1", "DIRECT", #line),
            ("fe80::1c2d:3e4f:5a6b:7c8d", "DIRECT", #line),
            ("[fe80::1]", "DIRECT", #line), // some runtimes keep the brackets
        ]
        for c in cases {
            XCTAssertEqual(try findProxy(pac, c.host, line: c.line), c.answer, c.host, line: c.line)
        }
    }

    /// The private ranges go where the local networks setting says (#230): blocked, the proxy would
    /// refuse them, so they go direct; allowed, through the proxy to the iPhone's Wi-Fi or VPN.
    func testThePACsPrivateRangesFollowTheLocalNetworksSetting() throws {
        let proxy = "PROXY 172.20.10.1:\(ProxyAddress.port); DIRECT"
        let blocked = ConfigPage.pac(proxy: "172.20.10.1", localNetworks: false)
        let allowed = ConfigPage.pac(proxy: "172.20.10.1", localNetworks: true)
        for host in ["10.0.0.5", "172.16.0.1", "172.31.255.254", "192.168.1.1", "100.64.0.1", "100.127.255.254", "fd12:3456::1", "FC00::1"] {
            XCTAssertEqual(try findProxy(blocked, host), "DIRECT", host)
            XCTAssertEqual(try findProxy(allowed, host), proxy, host)
        }
        // The device's own network and names go direct either way.
        for host in ["172.20.10.3", "169.254.10.20", "127.0.0.1", "fe80::1", "printer", "tv.local"] {
            XCTAssertEqual(try findProxy(allowed, host), "DIRECT", host)
        }
        XCTAssertEqual(try findProxy(allowed, "fc::1"), proxy, "00fc::, not fc00::/7")
    }

    /// On an IPv6-only hotspot the proxy's address goes in brackets, as PAC wants it.
    func testThePACWritesAnIPv6ProxyInBrackets() throws {
        let pac = ConfigPage.pac(proxy: "2607:fb91:88a2:e822::1")
        XCTAssertEqual(try findProxy(pac, "example.com"), "PROXY [2607:fb91:88a2:e822::1]:\(ProxyAddress.port); DIRECT")
        XCTAssertEqual(try findProxy(pac, "printer"), "DIRECT")
    }

    /// With no address to name, which only happens when the page has none of the request's family, a
    /// device still set to the PAC keeps its internet. While the proxy is off the PAC names it all the
    /// same, see `ConfigPageHandlerTests`.
    func testWithNoAddressToNameThePACGoesDirect() throws {
        let pac = ConfigPage.pac(proxy: nil)
        for host in ["example.com", "93.184.216.34", "printer"] {
            XCTAssertEqual(try findProxy(pac, host), "DIRECT", host)
        }
        XCTAssertEqual(ConfigPage.pac(proxy: nil, localNetworks: true, own: ["172.20.10.1"]), pac)
    }

    /// The iPhone's own addresses go direct, whatever the local networks setting says: the proxy would
    /// refuse them (see own_test.go), and the page is there. IPv6 ones too, written any way a browser
    /// writes them.
    func testThePACSendsTheiPhonesOwnAddressesDirect() throws {
        let v6 = "2607:fb91:88a2:e822:2c2a:d4de:6d26:71e2"
        let proxy = "PROXY 172.20.10.1:\(ProxyAddress.port); DIRECT"
        for localNetworks in [false, true] {
            let pac = ConfigPage.pac(proxy: "172.20.10.1", localNetworks: localNetworks, own: ["172.20.10.1", v6, "2001:DB8::1"])
            for host in [v6, "[\(v6)]", v6.uppercased(), "2607:fb91:88a2:e822:2c2a:d4de:6d26:71e2.", "2001:db8::1", "[2001:db8::1]",
                         "2001:0db8:0:0:0:0:0:1", "[2001:DB8:0000::0001]", "::ffff:172.20.10.1", "[::ffff:ac14:a01]"] {
                XCTAssertEqual(try findProxy(pac, host), "DIRECT", "\(host), local networks \(localNetworks)")
            }
            // On its /64 is the hotspot on an IPv6-only carrier: other devices there go direct too, as on
            // 172.20.10.x. The proxy would refuse them while the local networks are blocked.
            for host in ["2607:fb91:88a2:e822:2c2a:d4de:6d26:71e3", "2607:fb91:88a2:e822::5", "[2607:FB91:88A2:E822::5]", "[2001:db8::2]", "2001:db8::1:0"] {
                XCTAssertEqual(try findProxy(pac, host), "DIRECT", "\(host), on the iPhone's /64, local networks \(localNetworks)")
            }
            for host in ["2607:fb91:88a2:e823::5", "2607:fb91:88a2::5", "2001:db8:0:1::1", "2001:db9::1"] {
                XCTAssertEqual(try findProxy(pac, host), proxy, "\(host), another network")
            }
        }
    }

    /// Browsers hand over an IPv4-mapped IPv6 literal as it was typed or linked, dotted or in hex. It's
    /// the IPv4 address, so the IPv4 exceptions apply to it.
    func testThePACReadsIPv4MappedAddressesAsIPv4() throws {
        let proxy = "PROXY 172.20.10.1:\(ProxyAddress.port); DIRECT"
        let blocked = ConfigPage.pac(proxy: "172.20.10.1", localNetworks: false)
        let allowed = ConfigPage.pac(proxy: "172.20.10.1", localNetworks: true)
        for host in ["::ffff:192.168.1.1", "::ffff:c0a8:101", "::FFFF:C0A8:0101", "[::ffff:c0a8:101]", "0:0:0:0:0:ffff:10.0.0.5",
                     "::ffff:172.16.0.1", "::ffff:6440:1", "::ffff:100.64.0.1"] {
            XCTAssertEqual(try findProxy(blocked, host), "DIRECT", "\(host), blocked")
            XCTAssertEqual(try findProxy(allowed, host), proxy, "\(host), allowed")
        }
        // The hotspot, loopback and link-local go direct either way.
        for host in ["::ffff:172.20.10.3", "::ffff:ac14:a03", "::ffff:127.0.0.1", "[::ffff:7f00:1]", "::ffff:169.254.1.1", "::ffff:a9fe:101"] {
            XCTAssertEqual(try findProxy(allowed, host), "DIRECT", host)
        }
        // A public one and anything that isn't mapped go through the proxy.
        for host in ["::ffff:93.184.216.34", "::ffff:5db8:d822", "::fffe:c0a8:101", "::1:ffff:c0a8:101", "64:ff9b::c0a8:101",
                     "::ffff:300.1.1.1", "::ffff:192.168.1", "::ffff:c0a8:101:1"] {
            XCTAssertEqual(try findProxy(blocked, host), proxy, host)
        }
    }

    /// Malformed IPv6 literals aren't read as an address: a dotted part only at the very end, no
    /// leading zeros in it, and nothing after a failed read matches a prefix.
    func testThePACSendsMalformedIPv6LiteralsThroughTheProxy() throws {
        let proxy = "PROXY 172.20.10.1:\(ProxyAddress.port); DIRECT"
        let pac = ConfigPage.pac(proxy: "172.20.10.1", localNetworks: false)
        for host in ["0.0.0.0::1", "::ffff:192.168.001.1", "fe80:::2", "fd00::1::2", "1.2.3.4:ffff::"] {
            XCTAssertEqual(try findProxy(pac, host), proxy, host)
        }
    }

    /// Windows runs a PAC in JScript, which is ES3. A short list of newer syntax and methods none of
    /// the scripts uses: a blacklist, not a proof that every runtime accepts them.
    func testThePACUsesNoneOfTheNewerSyntaxOnAShortList() {
        for pac in [ConfigPage.pac(proxy: "172.20.10.1", own: ["172.20.10.1", "2607:fb91::1"]),
                    ConfigPage.pac(proxy: "2607:fb91::1", localNetworks: true), ConfigPage.pac(proxy: nil)] {
            let script = String(decoding: pac.body, as: UTF8.self)
            for modern in ["let ", "const ", "=>", "`", ".endsWith", ".startsWith", ".includes", ".trim", ".padStart", ".repeat("] {
                XCTAssertFalse(script.contains(modern), modern)
            }
        }
    }

    func testThePACsURLIsOnThePagesAddress() {
        XCTAssertEqual(ConfigPage.pacURL(host: "172.20.10.1"), "http://172.20.10.1/proxy.pac")
        XCTAssertEqual(ConfigPage.pacURL(host: "2607:fb91::1"), "http://[2607:fb91::1]/proxy.pac")
    }

    /// The blue of the links and the buttons on both of the hotspot's pages reads, in both appearances.
    func testTheBlueHasTextContrast() throws {
        let page = String(decoding: ConfigPage.page(.openTether).body, as: UTF8.self)
        let looks = page.components(separatedBy: ":root {").dropFirst().map { $0.prefix { $0 != "}" } }
        XCTAssertEqual(looks.count, 2, "light and dark")
        for (look, name) in zip(looks, ["light", "dark"]) {
            func color(_ role: String) throws -> Palette.RGB {
                let hex = try XCTUnwrap(look.components(separatedBy: "--\(role): #").dropFirst().first).prefix { $0.isHexDigit }
                let full = hex.count == 3 ? hex.map { "\($0)\($0)" }.joined() : String(hex)
                return Palette.RGB(try XCTUnwrap(UInt32(full, radix: 16)))
            }
            let blue = try color("accent")
            XCTAssertGreaterThanOrEqual(blue.contrast(with: try color("bg")), 4.5, "links and the outlined button, \(name)")
            XCTAssertGreaterThanOrEqual(try color("on-accent").contrast(with: blue), 4.5, "the filled button, \(name)")
        }
    }
}
