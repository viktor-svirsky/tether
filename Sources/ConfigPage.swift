import Foundation

/// The page on the hotspot that gives the next device its config, for a device that can't scan the
/// QR code: a laptop opens http://172.20.10.1, or the iPhone's IPv6 address on an IPv6-only hotspot
/// (see `Interfaces.hotspotAddress`), and downloads it. It serves the proxy's PAC too, see `pac`.
/// ConfigPageServer.swift listens, HotspotSession decides what it hands out. Foundation only, so
/// `swift test` covers it.
enum ConfigPage {
    /// 80, so the address is only the IP. The rule against listening below 1024 is macOS's, iOS
    /// never had it.
    static let port: UInt16 = 80
    static let configPath = "/Tether.conf"
    /// In the page's download link, and a download without it gets the page: each download claims
    /// the ready device, and another site can make a browser on the hotspot fetch a URL it knows, but
    /// can't read the page for this (#158). New with each launch, like the page's code window.
    static let token = randomCode()
    /// The proxy auto-config file, see `pac`.
    static let pacPath = "/proxy.pac"

    /// The page's download link. `nonce`: a code new with each page, so a repeat download goes only to
    /// the link it was fetched with, see `ConfigPageHandler`.
    static func downloadPath(nonce: String?) -> String {
        "\(configPath)?t=\(token)" + (nonce.map { "&n=\($0)" } ?? "")
    }

    static func newNonce() -> String { randomCode() }

    /// 128 bits, for the connection check's codes, runs and script nonce, see `ConnectionCheckPage`.
    static func newSecret() -> String { randomCode() + randomCode() }

    private static func randomCode() -> String {
        (0..<16).map { _ in String("0123456789abcdef".randomElement()!) }.joined()
    }

    /// The address to type, without the port when it's 80.
    static func url(host: String, port: UInt16 = port) -> String {
        let host = host.contains(":") ? "[\(host)]" : host
        return port == 80 ? "http://\(host)" : "http://\(host):\(port)"
    }

    /// A request's head ends with an empty line.
    static func headComplete(_ head: Data) -> Bool {
        head.range(of: Data("\r\n\r\n".utf8)) != nil
    }

    /// The language to answer in: the browser's first that Tether is translated into, else English.
    static func language(for head: Data) -> String {
        let name = "accept-language:" // a list, which may come as several lines
        let header = String(decoding: head, as: UTF8.self).components(separatedBy: "\r\n")
            .filter { $0.lowercased().hasPrefix(name) }.map { $0.dropFirst(name.count) }.joined(separator: ",")
        // A browser sends a handful: what a client sends past that isn't read.
        let weighted: [(tag: String, weight: Double)] = header.split(separator: ",").prefix(16).compactMap { item in
            let parts = item.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let tag = parts.first, tag.count <= 35, tag.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
            let weight = parts.dropFirst().first { $0.lowercased().hasPrefix("q=") }.map { Double($0.dropFirst(2)) ?? 0 } ?? 1
            return weight > 0 && weight <= 1 ? (tag, weight) : nil
        }
        // Sorting is stable: at one weight the browser's order stands.
        let asked = weighted.sorted { $0.weight > $1.weight }.map(\.tag)
        guard !asked.isEmpty else { return "en" }
        // English is listed first, so it's what nothing matching gets.
        let have = ["en"] + Copy.bundle.localizations.filter { $0 != "en" && $0 != "Base" }
        return Bundle.preferredLocalizations(from: have, forPreferences: asked).first ?? "en"
    }

    /// What a browser asks for, from the request line. Of the headers only Host counts: one that isn't
    /// an address of Tether's is a page on another site that pointed its own name at the iPhone (DNS
    /// rebinding), and gets a 400, so its script can't read a config (#158). A HEAD asks for the same
    /// as a GET, without the body. Download managers send one first.
    enum Request: Equatable {
        case page, pageHead, notFound, notGet, malformed
        /// A download, or its HEAD, with the page's token. `nonce`: the code in the link, nil without one.
        case config(nonce: String? = nil), configHead(nonce: String? = nil)
        /// A GET of the config without the page's token: it gets the page, with a 404 so a
        /// download tool doesn't save it as the config.
        case configWithoutToken
        /// The proxy auto-config file (#346), see `ConfigPage.pac`.
        case pac, pacHead
        /// The connection check (#524), see `ConnectionCheckPage`: its page, with the button's code,
        /// and a run's start and state. A HEAD of any of them does nothing.
        case check(code: String?), checkStart(run: String?), checkState(run: String?), checkHead

        /// `hosts`: where the page listens, see `HotspotSession.boundHosts`.
        init(_ head: Data, hosts: [String]) {
            guard let text = String(data: head, encoding: .utf8), let end = text.range(of: "\r\n") else {
                self = .malformed
                return
            }
            let parts = text[..<end.lowerBound].split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[1].hasPrefix("/"), parts[2].hasPrefix("HTTP/1.") else {
                self = .malformed
                return
            }
            guard parts[0] == "GET" || parts[0] == "HEAD" else {
                self = .notGet
                return
            }
            let lines = text[end.upperBound...].components(separatedBy: "\r\n")
            let host = lines.first { $0.lowercased().hasPrefix("host:") }.map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }
            if let host, !hosts.contains(where: { ConfigPage.sameAddress(ConfigPage.address(inHost: host), $0) }) {
                self = .malformed
                return
            }
            let head = parts[0] == "HEAD"
            let target = parts[1]
            let query = target.drop { $0 != "?" }.dropFirst().prefix { $0 != "#" }
            let items = query.split(separator: "&")
            func value(_ prefix: String) -> String? {
                items.first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }.flatMap { $0.isEmpty ? nil : $0 }
            }
            switch target.prefix(while: { $0 != "?" && $0 != "#" }) {
            case "/": self = head ? .pageHead : .page
            case Substring(ConfigPage.pacPath): self = head ? .pacHead : .pac
            case Substring(ConnectionCheckPage.path): self = head ? .checkHead : .check(code: value("c="))
            case Substring(ConnectionCheckPage.startPath): self = head ? .checkHead : .checkStart(run: value("r="))
            case Substring(ConnectionCheckPage.statePath): self = head ? .checkHead : .checkState(run: value("r="))
            case Substring(ConfigPage.configPath):
                let tokened = items.contains { $0 == "t=\(ConfigPage.token)" }
                let nonce = value("n=")
                self = tokened ? (head ? .configHead(nonce: nonce) : .config(nonce: nonce)) : head ? .pageHead : .configWithoutToken
            default: self = .notFound
            }
        }

        var nonce: String? {
            switch self {
            case let .config(nonce), let .configHead(nonce): nonce
            default: nil
            }
        }
    }

    /// The address in a Host header: without the port, and an IPv6 one without its brackets.
    static func address(inHost host: String) -> String {
        if host.hasPrefix("["), let close = host.firstIndex(of: "]") {
            return String(host[host.index(after: host.startIndex)..<close])
        }
        return host.split(separator: ":", omittingEmptySubsequences: false).count == 2
            ? String(host.prefix { $0 != ":" }) : host
    }

    /// The same IP address, however it's written.
    static func sameAddress(_ a: String, _ b: String) -> Bool {
        if let a = ipv6(a), let b = ipv6(b) { return a == b }
        return !a.isEmpty && a == b
    }

    /// Whether a client is on the hotspot. On an IPv6-only carrier the page listens on the iPhone's
    /// global address, which the internet may reach if the carrier lets it in, so an IPv6 client must
    /// be link-local or in that address's /64, the hotspot's (#159). An IPv4 one is on the hotspot or
    /// behind its NAT, which nobody outside gets through.
    static func onHotspot(_ client: String, hosts: [String]) -> Bool {
        guard let address = ipv6(client) else {
            var v4 = in_addr()
            return inet_pton(AF_INET, client, &v4) == 1 // anything else isn't a client address
        }
        if address[0] == 0xfe && address[1] & 0xc0 == 0x80 { return true } // fe80::/10
        return hosts.compactMap(ipv6).contains { $0.prefix(8) == address.prefix(8) }
    }

    /// The 16 bytes of an IPv6 address, without a zone (%bridge100). Nil for anything else.
    private static func ipv6(_ text: String) -> [UInt8]? {
        let plain = text.prefix { $0 != "%" }
        var address = in6_addr()
        guard plain.contains(":"), inet_pton(AF_INET6, String(plain), &address) == 1 else { return nil }
        return withUnsafeBytes(of: address) { Array($0) }
    }

    enum Status: Equatable {
        case ok, badRequest, notFound, notGet, unavailable

        var line: String {
            switch self {
            case .ok: "200 OK"
            case .badRequest: "400 Bad Request"
            case .notFound: "404 Not Found"
            case .notGet: "405 Method Not Allowed"
            case .unavailable: "503 Service Unavailable"
            }
        }
    }

    struct Response: Equatable {
        var status: Status
        var contentType: String
        var extraHeaders: [String] = []
        var body: Data
        /// The answer to a HEAD: the GET's headers, Content-Length included, and no body.
        var headOnly = false
        /// No scripts, except on the connection check's page, which replaces this.
        var contentSecurityPolicy = "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

        /// Every answer closes the connection, is never cached (the config holds a private key),
        /// and is never sniffed into another type.
        var bytes: Data {
            let head = ["HTTP/1.1 \(status.line)",
                        "Content-Type: \(contentType)",
                        "Content-Length: \(body.count)",
                        "Cache-Control: no-store",
                        "X-Content-Type-Options: nosniff",
                        "Referrer-Policy: no-referrer",
                        "Content-Security-Policy: \(contentSecurityPolicy)",
                        "Connection: close"] + extraHeaders
            return Data((head.joined(separator: "\r\n") + "\r\n\r\n").utf8) + (headOnly ? Data() : body)
        }

        /// This answer without its body, for a HEAD.
        var forHead: Response {
            var head = self
            head.headOnly = true
            return head
        }
    }

    static let notFound = text(.notFound, "Not found.")
    static let notGet = Response(status: .notGet, contentType: "text/plain; charset=utf-8", extraHeaders: ["Allow: GET, HEAD"],
                                 body: Data("Only GET and HEAD.\n".utf8))
    static let malformed = text(.badRequest, "Bad request.")

    private static func text(_ status: Status, _ text: String) -> Response {
        Response(status: status, contentType: "text/plain; charset=utf-8", body: Data((text + "\n").utf8))
    }

    /// The config as a file to save, not a page to show. Nothing is registered for WireGuard's
    /// .conf, so a browser saves it and the device's WireGuard imports it from there.
    static func config(_ text: String, fileName: String) -> Response {
        Response(status: .ok, contentType: "application/octet-stream",
                 extraHeaders: ["Content-Disposition: attachment; filename=\"\(fileName)\""], body: Data(text.utf8))
    }

    /// The proxy auto-config file (#346), the one field a Mac, a Windows PC, an iPhone or Android takes
    /// in place of the server and port. It names the proxy at `proxy`, the address the request came in
    /// on, with DIRECT after it, whether the proxy is on or not: while it's off nothing listens there,
    /// the connection is refused and the device goes direct, and a file a browser keeps (Chrome keeps a
    /// good one for hours) is right once the proxy is on again. Only without an address to name (nil)
    /// is it DIRECT alone. Names only the device's own network knows, and addresses on it, go direct,
    /// and so do the iPhone's own addresses, `own`, which the proxy refuses (own_test.go), and the
    /// private ranges while the local networks are blocked (localNets in WireGuard/local.go). An
    /// IPv4-mapped IPv6 address (::ffff:192.168.1.1, or ::ffff:c0a8:101 as a browser may pass it) is
    /// read as the IPv4 one. Plain string checks, not isInNet, which looks the name up, and JavaScript
    /// old enough for any PAC runtime.
    static func pac(proxy: String?, localNetworks: Bool = false, own: [String] = []) -> Response {
        guard let proxy else {
            return pacResponse("""
            // Tether has no address to name here.
            function FindProxyForURL(url, host) {
              return "DIRECT";
            }

            """)
        }
        let server = proxy.contains(":") ? "[\(proxy)]" : proxy
        let private6 = localNetworks ? "" : #"\#n    if (/^f[cd][0-9a-f]{2}:/.test(h)) return "DIRECT";"#
        let private4 = localNetworks ? "" : #"\#n    if (a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) || (a == 100 && b >= 64 && b <= 127)) return "DIRECT";"#
        let own = ownAddresses(own)
        // An IPv6 one's /64: the hotspot's network on an IPv6-only carrier, see hotspotNet6 in local.go.
        let nets = own.filter { $0.contains(":") }.map { "\"" + $0.split(separator: ":").prefix(4).joined(separator: ":") + ":\"" }
        let ownList = own.map { "\"\($0)\"" }.joined(separator: ", ")
        return pacResponse(#"""
        // Tether's proxy on the iPhone's hotspot. Devices go direct on any other network.
        var own = [\#(ownList)], nets = [\#(nets.joined(separator: ", "))];
        function part(s, end) {
          var out = [], t, k, m;
          if (s == "") return out;
          t = s.split(":");
          for (k = 0; k < t.length; k++) {
            if (end && k == t.length - 1 && (m = /^(\d+)\.(\d+)\.(\d+)\.(\d+)$/.exec(t[k]))) {
              if (/(^|\.)0\d/.test(t[k])) return null;
              if (parseInt(m[1], 10) > 255 || parseInt(m[2], 10) > 255 || parseInt(m[3], 10) > 255 || parseInt(m[4], 10) > 255) return null;
              out.push(parseInt(m[1], 10) * 256 + parseInt(m[2], 10));
              out.push(parseInt(m[3], 10) * 256 + parseInt(m[4], 10));
            } else if (/^[0-9a-f]{1,4}$/.test(t[k])) {
              out.push(parseInt(t[k], 16));
            } else {
              return null;
            }
          }
          return out;
        }
        function words(s) {
          var i = s.indexOf("%"), j, a, b;
          if (i >= 0) s = s.substring(0, i);
          j = s.indexOf("::");
          if (j >= 0 && s.indexOf("::", j + 1) >= 0) return null;
          a = part(j >= 0 ? s.substring(0, j) : s, j < 0);
          b = j >= 0 ? part(s.substring(j + 2), true) : [];
          if (!a || !b) return null;
          if (j < 0) return a.length == 8 ? a : null;
          if (a.length + b.length > 7) return null;
          while (a.length + b.length < 8) a.push(0);
          return a.concat(b);
        }
        function FindProxyForURL(url, host) {
          var h = host.toLowerCase(), m, a, b, w, k;
          if (h.charAt(0) == "[") h = h.substring(1, h.length - 1);
          if (h.charAt(h.length - 1) == ".") h = h.substring(0, h.length - 1);
          if (h.indexOf(":") >= 0) {
            // Not an address, so nothing below may match it by its start.
            if (!(w = words(h))) return "PROXY \#(server):\#(ProxyAddress.port); DIRECT";
            if (w[0] + w[1] + w[2] + w[3] + w[4] == 0 && w[5] == 65535) {
              h = (w[6] >> 8) + "." + (w[6] & 255) + "." + (w[7] >> 8) + "." + (w[7] & 255);
            } else {
              for (k = 0; k < 8; k++) w[k] = w[k].toString(16);
              h = w.join(":");
            }
          }
          // Tether's own address, for the connection check (#524): the proxy answers it, and with the
          // proxy off, as a browser that kept this file may find it, a working tunnel does. Without a
          // tunnel nothing answers there directly.
          if (h == "10.7.0.1") return "PROXY \#(server):\#(ProxyAddress.port); DIRECT";
          for (k = 0; k < own.length; k++) {
            if (own[k] == h) return "DIRECT";
          }
          for (k = 0; k < nets.length; k++) {
            if (h.indexOf(nets[k]) == 0) return "DIRECT";
          }
          if (h.indexOf(":") >= 0) {
            if (h == "0:0:0:0:0:0:0:1" || /^fe[89ab][0-9a-f]:/.test(h)) return "DIRECT";\#(private6)
          } else if ((m = /^(\d+)\.(\d+)\.(\d+)\.(\d+)$/.exec(h))) {
            a = parseInt(m[1], 10);
            b = parseInt(m[2], 10);
            if (a == 127 || (a == 169 && b == 254)) return "DIRECT";
            if (a == 172 && b == 20 && parseInt(m[3], 10) == 10 && parseInt(m[4], 10) < 16) return "DIRECT";\#(private4)
          } else if (h.indexOf(".") < 0 || /\.local$/.test(h)) {
            return "DIRECT";
          }
          return "PROXY \#(server):\#(ProxyAddress.port); DIRECT";
        }

        """#)
    }

    /// `hosts` as the PAC compares them: an IPv6 address as eight words in hex, without leading zeros
    /// or a zone, an IPv4 one as it is. Anything else is left out.
    private static func ownAddresses(_ hosts: [String]) -> [String] {
        hosts.compactMap { host in
            if let bytes = ipv6(host) {
                return stride(from: 0, to: 16, by: 2).map { String(Int(bytes[$0]) << 8 | Int(bytes[$0 + 1]), radix: 16) }.joined(separator: ":")
            }
            var v4 = in_addr()
            return inet_pton(AF_INET, host, &v4) == 1 ? host : nil
        }
    }

    private static func pacResponse(_ script: String) -> Response {
        Response(status: .ok, contentType: "application/x-ns-proxy-autoconfig", body: Data(script.utf8))
    }

    /// Where a device fetches the PAC: the page's address on `host`.
    static func pacURL(host: String) -> String { url(host: host) + pacPath }

    /// What the page says.
    enum State {
        /// It links the config.
        case ready
        /// Tether isn't on screen, so it hands nothing out.
        case openTether
        /// Add a device isn't open on the iPhone, and didn't close in the last 10 minutes, see
        /// `AddWindow`.
        case openAddDevice
        /// On screen, but there's no config for a new device: Tether's screen says why.
        case noConfig
    }

    /// A config that no longer works knocked in the last minute (#63), said before the rest: it's
    /// why the device can't connect. Only these two can be told.
    enum Stale: Equatable {
        /// A device key the server doesn't let in, from the address that asks.
        case thisDevice
        /// A config for other server keys, from somewhere: wireguard-go doesn't say where.
        case oldKeys

        func line(_ words: Bundle) -> String {
            switch self {
            case .thisDevice: String(localized: "This device's config no longer works. Delete its tunnel in WireGuard and add it again.", bundle: words)
            case .oldKeys: String(localized: "A device here has an old config. If it's this one, delete its tunnel in WireGuard and add it again.", bundle: words)
            }
        }
    }

    /// Whether the device that asks is connected (#63), said before the rest when no `Stale` is.
    /// A request through Tether, by a tunnel or the proxy, comes from the iPhone, whichever device
    /// sent it, so that one is connected.
    enum Tunnel: Equatable {
        /// It came through Tether, or from where a device whose tunnel is live connects from.
        case connected
        /// From elsewhere on the hotspot.
        case notConnected

        func line(_ words: Bundle) -> String {
            switch self {
            case .connected: String(localized: "This device is connected to Tether.", bundle: words)
            case .notConnected: String(localized: "This device isn't connected to Tether. If it has a config, turn its tunnel on in WireGuard.", bundle: words)
            }
        }
    }

    /// `nonce`: the code for a ready page's download link, see `downloadPath`. `check`: the one for
    /// the connection check's button, none without it.
    static func page(_ state: State, stale: Stale? = nil, tunnel: Tunnel? = nil, nonce: String? = nil, status: Status = .ok,
                     language: String = "en", check: String? = nil) -> Response {
        Response(status: status, contentType: "text/html; charset=utf-8", body: Data(html(state, stale, tunnel, nonce, language, check).utf8))
    }

    static func escaped(_ text: String) -> String {
        [("&", "&amp;"), ("<", "&lt;"), (">", "&gt;"), ("\"", "&quot;")].reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    /// Where a translation puts a link or a command: it's swapped for the markup after escaping.
    static let mark = "\u{1}"

    static func filled(_ text: String, _ markup: String) -> String {
        escaped(text).replacingOccurrences(of: mark, with: markup)
    }

    private static func html(_ state: State, _ stale: Stale?, _ tunnel: Tunnel?, _ nonce: String?, _ language: String, _ check: String?) -> String {
        let words = Copy.words(in: language)
        let mac = #"<a href="https://apps.apple.com/app/wireguard/id1451685025">"# + escaped(String(localized: "the Mac App Store", bundle: words)) + "</a>"
        let windows = #"<a href="https://www.wireguard.com/install/">wireguard.com/install</a>"#
        let content = switch state {
        case .ready:
            """
            <p><a class="button" href="\(downloadPath(nonce: nonce).replacingOccurrences(of: "&", with: "&amp;"))">\(escaped(String(localized: "Download the config", bundle: words)))</a></p>
            <p>\(escaped(String(localized: "Then import it in the WireGuard app.", bundle: words)))</p>
            <p>\(escaped(String(localized: "Turn the tunnel on. Tether on the iPhone then shows this device as connected.", bundle: words)))</p>
            <details open>
            <summary>\(escaped(String(localized: "How, on Mac, Windows, Linux or a phone", bundle: words)))</summary>
            <ul>
            <li>\(filled(String(localized: "Mac: get WireGuard from \(mark), then Import Tunnel(s) from File.", bundle: words), mac))</li>
            <li>\(filled(String(localized: "Windows: get WireGuard from \(mark), then Import tunnel(s) from file.", bundle: words), windows))</li>
            <li>\(escaped(String(localized: "iPhone, iPad or Android: in the WireGuard app, tap + and import the file.", bundle: words)))</li>
            <li>\(filled(String(localized: "Linux: \(mark) and the file's path.", bundle: words), "<code>sudo wg-quick up</code>"))</li>
            <li>\(escaped(String(localized: "Each config is for one device. For another device, open this page on it.", bundle: words)))</li>
            </ul>
            </details>
            """
        case .openTether:
            """
            <p>\(escaped(String(localized: "Open Tether on the iPhone and keep it on screen. This page reloads by itself.", bundle: words)))</p>
            """
        case .openAddDevice:
            """
            <p>\(escaped(String(localized: "In Tether on the iPhone, open Add a device. This page reloads by itself.", bundle: words)))</p>
            """
        case .noConfig:
            """
            <p>\(escaped(String(localized: "Tether can't make a config for a new device right now. Tether's screen on the iPhone says why.", bundle: words)))</p>
            """
        }
        // A waiting page reloads until the iPhone is ready. It goes to the page, not to the URL it was
        // served at: that can be the download link, and each download claims the ready device.
        let refresh = state == .ready ? "" : "<meta http-equiv=\"refresh\" content=\"5; url=/\">\n"
        let notice = stale.map { "<p class=\"stale\">\(escaped($0.line(words)))</p>\n" } ?? tunnel.map { "<p id=\"tunnel\">\(escaped($0.line(words)))</p>\n" } ?? ""
        let button = check.map {
            "\n" + ConnectionCheckPage.button(code: $0, String(localized: "Check the connection", bundle: words))
                + "\n" + ConnectionCheckPage.cloudflareNote(words)
        } ?? ""
        return document(language, head: refresh, body: """
        <main>
        <h1>\(escaped(String(localized: "Connect to Tether", bundle: words)))</h1>
        \(notice)\(content)\(button)
        </main>
        """)
    }

    /// A whole page in `language`, with the look both of the hotspot's pages share.
    static func document(_ language: String, head: String = "", body: String) -> String {
        """
        <!doctype html>
        <html lang="\(language)" dir="\(Locale.Language(identifier: language).characterDirection == .rightToLeft ? "rtl" : "ltr")">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        \(head)<title>Tether</title>
        <style>
        :root { color-scheme: light dark; --bg: #f2f2f7; --text: #1c1c1e; --muted: #6c6c70; --accent: #0070c2; --on-accent: #fff; --bad: #c4001a; --good: #1a7f37; }
        @media (prefers-color-scheme: dark) { :root { --bg: #000; --text: #f2f2f7; --muted: #98989f; --accent: #4db3ff; --on-accent: #0b1a26; --bad: #ff6961; --good: #4cd964; } }
        body { margin: 0; background: var(--bg); color: var(--text); font: 17px/1.45 -apple-system, "Segoe UI", Roboto, sans-serif; }
        main { max-width: 520px; margin: 0 auto; padding: 24px 16px; }
        h1 { font-size: 28px; margin: 0 0 16px; }
        li, summary { color: var(--muted); }
        summary { cursor: pointer; }
        a { color: var(--accent); }
        ul { padding-inline-start: 20px; margin: 8px 0 0; }
        code { font: 15px ui-monospace, Menlo, Consolas, monospace; }
        .stale { color: var(--text); font-weight: 600; }
        .button { display: block; text-align: center; text-decoration: none; font-weight: 600; padding: 14px; border-radius: 12px; background: var(--accent); color: var(--on-accent); }
        .second { background: none; color: var(--accent); border: 1px solid var(--accent); }
        .note { color: var(--muted); font-size: 15px; text-align: center; }
        .rows { list-style: none; padding: 0; }
        .rows li { display: flex; justify-content: space-between; gap: 12px; padding: 10px 0; border-bottom: 1px solid #8884; color: var(--text); }
        .rows strong { text-align: end; white-space: nowrap; color: var(--muted); }
        .rows strong[data-is="ok"] { color: var(--good); }
        .rows strong[data-is="failed"] { color: var(--bad); }
        </style>
        </head>
        <body>
        \(body)
        </body>
        </html>

        """
    }
}
