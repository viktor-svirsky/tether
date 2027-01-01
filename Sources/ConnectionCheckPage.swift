import Foundation

/// The connection check's runs (#524), see `ConnectionCheckPage`. The main page's button carries a
/// code that opens one run, once: without it another site could have a browser on the hotspot
/// start checks it can't even read. A run starts the iPhone's part once and reads it as often as it
/// likes. The iPhone checks at most one at a time, and one each `startEvery` for everyone: a run that
/// asks sooner shares the last result, or waits when that one ran under other settings.
struct ConnectionChecks {
    /// Why nothing gets through for anyone: no VPN while Only share through a VPN is on, the total
    /// data limit, or both.
    enum KeptOut: String { case none, vpn, total, both }

    /// What a result depends on. One got under another DNS server, VPN or server run says nothing now.
    struct Key: Equatable {
        var dns: DNSChoice.Upstream
        var vpn: String?
        /// Also a VPN's that doesn't count, which the check goes through all the same.
        var tunnels: Set<String> = []
        var serverRun: Int
        /// How often a check was cancelled for a pause of everyone.
        var cancels: Int
    }

    /// The iPhone's part of a run.
    enum Phone: Equatable {
        case idle, running, done(internet: Bool, names: Bool), cancelled, unavailable

        init(_ check: ServerCheck) {
            self = switch check.state {
            case .running: .running
            case .done: .done(internet: check.internet, names: check.names)
            case .cancelled: .cancelled
            }
        }
    }

    /// How long a code opens a run, and a run is read.
    static let lasts: TimeInterval = 10 * 60
    /// Codes and runs kept: a hotspot has a handful of devices.
    static let kept = 16
    static let startEvery: TimeInterval = 5

    private var codes: [(code: String, at: Date)] = []
    /// `check`: the server's number of the check this run reads, 0 when none would start.
    private var runs: [(id: String, at: Date, check: Int?)] = []
    private var results: [(id: Int, key: Key, phone: Phone)] = []
    private var lastStart: (id: Int, at: Date)?

    /// A code put in a page. One already kept stays one: it opens one run.
    mutating func keep(_ code: String, at now: Date) {
        guard !codes.contains(where: { $0.code == code }) else { return }
        codes.append((code, now))
        codes.removeFirst(max(0, codes.count - Self.kept))
    }

    /// A new run for `code`, which works no more. Nil for a code that isn't one of the kept ones.
    mutating func open(_ code: String?, at now: Date) -> String? {
        guard let i = codes.firstIndex(where: { $0.code == code && now.timeIntervalSince($0.at) < Self.lasts }) else { return nil }
        codes.remove(at: i)
        let run = ConfigPage.newSecret()
        runs.append((run, now, nil))
        runs.removeFirst(max(0, runs.count - Self.kept))
        return run
    }

    private func index(of run: String?, at now: Date) -> Int? {
        runs.firstIndex { $0.id == run && now.timeIntervalSince($0.at) < Self.lasts }
    }

    /// Takes in what the server says now of the checks still running. What a finished one found goes
    /// too once something changed: a page still testing the device's side would show it as if it held.
    mutating func observe(_ check: ServerCheck?, key: Key?) {
        for i in results.indices {
            switch results[i].phone {
            case .running, .done: break
            case .idle, .cancelled, .unavailable: continue
            }
            guard let key, key.serverRun == results[i].key.serverRun else {
                results[i].phone = .unavailable
                continue
            }
            if key != results[i].key {
                results[i].phone = .cancelled
            } else if results[i].phone == .running, let check, check.id == results[i].id {
                results[i].phone = Phone(check)
            }
        }
    }

    /// The run's iPhone part, nil for a run that isn't known. Call `observe` first.
    func phone(of run: String?, check: ServerCheck?, key: Key?, at now: Date) -> Phone? {
        guard let i = index(of: run, at: now) else { return nil }
        guard let id = runs[i].check else { return key == nil ? .unavailable : .idle }
        guard let result = results.first(where: { $0.id == id }) else { return .unavailable }
        // A read of the stats that failed has no check: nothing says it still runs.
        return result.phone == .running && check?.id != id ? .unavailable : result.phone
    }

    /// Whether `run` needs a check started now. One that may share the last one's does so here.
    /// Call `observe` first.
    mutating func needsStart(_ run: String?, check: ServerCheck?, key: Key, at now: Date) -> Bool {
        guard let i = index(of: run, at: now), runs[i].check == nil else { return false }
        guard let lastStart, now.timeIntervalSince(lastStart.at) < Self.startEvery || check?.state == .running else { return true }
        if let result = results.first(where: { $0.id == lastStart.id }), result.key == key {
            switch result.phone {
            case .running, .done: runs[i].check = result.id
            case .idle, .cancelled, .unavailable: break
            }
        }
        return false
    }

    /// The server started check `id` for `run`, 0 when it couldn't.
    mutating func started(_ run: String, check id: Int, key: Key, at now: Date) {
        guard let i = index(of: run, at: now) else { return }
        runs[i].check = id
        lastStart = (id, now)
        // The server gives a check still running its old number, also where a failed read hid that it
        // runs: that one keeps the settings it began with.
        guard id != 0, !results.contains(where: { $0.id == id }) else { return }
        results.append((id, key, .running))
        results.removeFirst(max(0, results.count - Self.kept))
    }
}

/// The page at /check on the hotspot: what works between the device that opens it and the internet,
/// row by row, and what to do about the first that doesn't. Its script loads a test page from
/// Cloudflare and asks 10.7.0.1 whether a tunnel or the proxy answers there, see WireGuard/check.go,
/// and `decide` in it, a pure function the tests run, makes the rows. All the words are in the HTML,
/// in the visitor's language: the script only shows them.
enum ConnectionCheckPage {
    static let path = "/check"
    static let startPath = "/check/start"
    static let statePath = "/check/state"

    /// The button that opens a run, on the main page and here.
    static func button(code: String, _ label: String) -> String {
        #"<p><a class="button second" href="\#(path)?c=\#(code)">\#(ConfigPage.escaped(label))</a></p>"#
    }

    static func cloudflareNote(_ words: Bundle) -> String {
        let note = String(localized: "It loads a test page from Cloudflare.", bundle: words)
        return "<p class=\"note\">\(ConfigPage.escaped(note))</p>"
    }

    /// /check without a good code: the button, and nothing runs.
    static func ask(code: String, language: String) -> ConfigPage.Response {
        let words = Copy.words(in: language)
        let title = String(localized: "Check the connection", bundle: words)
        return response(ConfigPage.document(language, body: """
        <main>
        <h1>\(ConfigPage.escaped(title))</h1>
        \(button(code: code, title))
        \(cloudflareNote(words))
        </main>
        """))
    }

    /// The page that checks. `direct`: the iPhone's address to type when the page loses contact.
    /// `ipv4`: its IPv4 one, where pages are tried when this address keeps them from being.
    /// `totalResets`: the day the total limit lets go, in the page's language.
    static func page(run: String, code: String, direct: String, ipv4: String, totalResets: String, language: String) -> ConfigPage.Response {
        let words = Copy.words(in: language)
        let nonce = ConfigPage.newSecret()
        let title = String(localized: "Check the connection", bundle: words)
        let needsScript = String(localized: "This check needs JavaScript.", bundle: words)
        let again = String(localized: "Check again", bundle: words)
        func line(_ kind: String, _ id: String, _ text: String, _ markup: String = "", after: String = "") -> String {
            let text = markup.isEmpty ? ConfigPage.escaped(text) : ConfigPage.filled(text, markup)
            return "<p data-\(kind)=\"\(id)\"\(kind == "advice" ? " class=\"stale\"" : "") hidden>\(text)\(after)</p>"
        }
        let rows = [
            String(localized: "Connection to Tether", bundle: words),
            String(localized: "Tunnel or proxy", bundle: words),
            String(localized: "Access through Tether", bundle: words),
            String(localized: "iPhone's internet", bundle: words),
            String(localized: "Website names (DNS)", bundle: words),
            String(localized: "Web pages", bundle: words),
        ].enumerated().map { "<li aria-atomic=\"true\"><span>\(ConfigPage.escaped($0.element))</span> <strong data-row=\"\($0.offset + 1)\"></strong></li>" }
        func link(_ url: String) -> String { "<a href=\"\(url)\"><bdi dir=\"ltr\">\(url)</bdi></a>" }
        let states = [
            ("ok", String(localized: "Works", bundle: words)),
            ("failed", String(localized: "Doesn't work", bundle: words)),
            ("unknown", String(localized: "Unknown", bundle: words)),
            ("notTested", String(localized: "Not tested", bundle: words)),
            ("checking", String(localized: "Checking", bundle: words)),
        ].map { "<span data-state=\"\($0.0)\">\(ConfigPage.escaped($0.1))</span>" }
        let noVPN = String(localized: "No VPN carries all of the iPhone's internet, so nothing gets through. Turn one on there.", bundle: words)
        let proxyPaused = String(localized: "If this device uses Tether's proxy, resume it in Tether on the iPhone.", bundle: words)
        // The main page, which hands out configs. Nothing of this run goes with it.
        let back = "<br><a href=\"/\">\(ConfigPage.escaped(String(localized: "Connect to Tether", bundle: words)))</a>"
        let lines = [
            line("note", "vpnOn", String(localized: "The iPhone is using a VPN.", bundle: words)),
            line("note", "around", String(localized: "Pages load, but the tunnel or proxy didn't answer, so they may be going out as hotspot traffic.", bundle: words)),
            line("note", "proxyPaused", proxyPaused),
            line("note", "tunnel", String(localized: "If this device has a config, turn its tunnel on in WireGuard.", bundle: words)),
            line("note", "ipv6VPN", String(localized: "Pages weren't tested here: it would show Cloudflare the iPhone's address outside its VPN. If this device can open \(ConfigPage.mark), check from there.", bundle: words),
                 link(ipv4)),
            line("note", "ipv6Route", String(localized: "The tunnel or proxy couldn't be checked from this address. If this device can open \(ConfigPage.mark), check from there.", bundle: words),
                 link(ipv4)),
            line("note", "vpnBlocked", noVPN),
            line("advice", "paused", String(localized: "This device is paused in Tether. Resume it in Tether on the iPhone.", bundle: words)),
            line("advice", "stale", ConfigPage.Stale.thisDevice.line(words), after: back),
            line("advice", "oldKeys", ConfigPage.Stale.oldKeys.line(words), after: back),
            line("advice", "proxyPaused", proxyPaused),
            line("advice", "notConnected", String(localized: "Tether didn't answer through a tunnel or proxy. If this device has a config, turn its tunnel on in WireGuard. If it uses the proxy, check its proxy settings.", bundle: words)),
            line("advice", "vpn", noVPN),
            line("advice", "total", String(localized: "The total data limit is reached, so nothing gets through until \(totalResets).", bundle: words)),
            line("advice", "noInternet", String(localized: "The iPhone couldn't reach the internet. Check its cellular data, and its VPN if one is on.", bundle: words)),
            line("advice", "dns", String(localized: "The DNS server picked in Tether found no address for a test name. Pick another under DNS in Tether's Settings.", bundle: words)),
            line("advice", "byName", String(localized: "This device opened a page by its address but not by its name. Turn off any DNS setting or app of its own on this device.", bundle: words)),
            line("advice", "noPages", String(localized: "This device couldn't load the test page. Check its browser's content blockers and its firewall.", bundle: words)),
            line("advice", "unknown", String(localized: "Some of it couldn't be checked. Check again.", bundle: words)),
            line("advice", "lost", String(localized: "This page lost contact with Tether. Turn off the tunnel or proxy on this device, then open \(ConfigPage.mark).", bundle: words),
                 link(direct)),
        ]
        let passed = ConfigPage.filled(String(localized: "All checks passed at \(ConfigPage.mark).", bundle: words), "<bdi id=\"passed-at\"></bdi>")
        let seen = ConfigPage.filled(String(localized: "Websites see this device at \(ConfigPage.mark).", bundle: words), "<bdi id=\"seen-at\"></bdi>")
        var response = response(ConfigPage.document(language, body: """
        <main data-run="\(run)">
        <h1>\(ConfigPage.escaped(title))</h1>
        <noscript><p class="stale">\(ConfigPage.escaped(needsScript))</p></noscript>
        <ol class="rows" aria-live="polite" hidden>
        \(rows.joined(separator: "\n"))
        </ol>
        <div aria-live="polite">
        <p id="passed" class="stale" hidden>\(passed)</p>
        \(lines.joined(separator: "\n"))
        </div>
        <div aria-live="polite" aria-atomic="true">
        <p id="seen" hidden>\(seen)</p>
        </div>
        \(button(code: code, again))
        \(cloudflareNote(words))
        <div hidden>\(states.joined())</div>
        </main>
        <script nonce="\(nonce)">
        \(script)
        </script>
        """))
        response.contentSecurityPolicy = "default-src 'none'; style-src 'unsafe-inline'; script-src 'nonce-\(nonce)'; "
            + "connect-src 'self' https://1.1.1.1 https://www.cloudflare.com http://10.7.0.1; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
        return response
    }

    private static func response(_ html: String) -> ConfigPage.Response {
        ConfigPage.Response(status: .ok, contentType: "text/html; charset=utf-8", body: Data(html.utf8))
    }

    /// What /check/state and /check/start answer: what the iPhone knows of the device that asks, and
    /// of its own part of the run. Nothing of any other device.
    static func state(keptOut: ConnectionChecks.KeptOut, vpn: Bool, stale: ConfigPage.Stale?, paused: Bool, proxyPaused: Bool,
                      phone: ConnectionChecks.Phone) -> ConfigPage.Response {
        struct State: Encodable {
            struct Phone: Encodable { var state: String; var internet = false; var names = false }
            var keptOut: String
            var vpn: Bool
            var stale: String?
            var paused: Bool
            var proxyPaused: Bool
            var phone: Phone
        }
        let said: State.Phone = switch phone {
        case .idle: .init(state: "idle")
        case .running: .init(state: "running")
        case let .done(internet, names): .init(state: "done", internet: internet, names: names)
        case .cancelled: .init(state: "cancelled")
        case .unavailable: .init(state: "unavailable")
        }
        let old: String? = switch stale {
        case .thisDevice: "device"
        case .oldKeys: "server"
        case nil: nil
        }
        let state = State(keptOut: keptOut.rawValue, vpn: vpn, stale: old, paused: paused, proxyPaused: proxyPaused, phone: said)
        let body = (try? JSONEncoder().encode(state)) ?? Data() // plain strings and flags, so it can't fail
        return ConfigPage.Response(status: .ok, contentType: "application/json", body: body)
    }

    /// No words of its own, so nothing here needs translating.
    static let script = #"""
    "use strict";
    // The rows, each ok, failed, unknown, notTested or checking, the line of advice and the notes.
    // facts: /check/state's answer, null before it's read. device: what this browser measured, each
    // of route, name and address missing while it's still asked, and null when it failed. skipped:
    // name and address aren't asked, or no longer, see skipsCloudflare. ipv6: the page is at an IPv6
    // address. cut: the route answered, then it closed.
    function decide(facts, device, lost) {
      // Without contact nothing read before still holds, the first row's "ok" too.
      if (lost) return { rows: ["failed", "unknown", "unknown", "unknown", "unknown", "unknown"], advice: "lost", notes: [] };
      var loaded = !!(device.name || device.address);
      var pending = device.name === undefined || device.address === undefined;
      var rows = ["ok", "checking", "checking", "checking", "checking", "checking"], notes = [], advice = null;
      // A browser may keep a page at an IPv6 address from asking 10.7.0.1: Chrome's Local Network
      // Access blocks a public page's request to a local address, and a page over http can't ask to
      // be let. No answer says nothing there.
      var blind = false;
      if (facts && facts.keptOut !== "none") {
        rows = ["ok", "notTested", "failed", "notTested", "notTested", "notTested"];
        if (facts.keptOut === "both") notes.push("vpnBlocked");
      } else if (facts) {
        var phone = facts.phone, done = phone.state === "done";
        var over = phone.state !== "idle" && phone.state !== "running";
        blind = !!device.ipv6 && device.route === null && !device.cut;
        rows[2] = "ok";
        if (device.route !== undefined) rows[1] = device.route ? "ok" : blind ? "unknown" : "failed";
        // Paused, going by its address, or maybe one of the paused proxy's: let through only if an
        // answer shows it.
        if ((facts.paused || facts.proxyPaused) && !device.route) {
          rows[2] = device.route === undefined ? "checking" : facts.paused || device.cut ? "failed" : "unknown";
        }
        if (over) rows[3] = !done ? "unknown" : phone.internet ? "ok" : "failed";
        if (done && !phone.names) rows[4] = "failed";
        else if (over && device.name) rows[4] = "ok";
        else if (over && device.name === null && device.address !== undefined) rows[4] = device.address ? "failed" : "unknown";
        if (loaded) rows[5] = "ok";
        else if (!pending) rows[5] = "failed";
        if (device.skipped) {
          rows[5] = "notTested";
          if (over) rows[4] = done && !phone.names ? "failed" : "notTested";
        }
        // What loaded before a pause went through Tether.
        if (rows[1] === "failed" && loaded && !device.cut) notes.push("around");
        if (device.route === null && facts.proxyPaused) notes.push("proxyPaused");
        if (facts.vpn) notes.push("vpnOn");
        // Either note says where to check from.
        if (device.skipped) notes.push("ipv6VPN");
        else if (blind) notes.push("ipv6Route");
      }
      if (rows.indexOf("checking") < 0) {
        var first = rows.indexOf("failed");
        // What the iPhone knows of this device itself.
        var own = facts && (facts.paused ? "paused" : facts.stale === "device" ? "stale" : null);
        if (first === 1) advice = own || (facts.stale === "server" ? "oldKeys" : facts.proxyPaused ? "proxyPaused" : "notConnected");
        else if (blind && own) advice = own;
        else if (first === 2) advice = facts.keptOut === "vpn" ? "vpn" : "total";
        else if (first === 3) advice = "noInternet";
        else if (first === 4) advice = facts.phone.state === "done" && !facts.phone.names ? "dns" : "byName";
        else if (first === 5) advice = "noPages";
        else if (rows.some(function (row, i) { return row === "unknown" && !(blind && i === 1); })) advice = "unknown";
      }
      // The proxy's line is said once: as the advice, it leaves its note's place to the tunnel's way.
      if (advice === "proxyPaused") notes[notes.indexOf("proxyPaused")] = "tunnel";
      return { rows: rows, advice: advice, notes: notes };
    }

    // Whether loading Cloudflare would tell it the iPhone's address outside its VPN: a browser names
    // the page's own address, here the iPhone's IPv6 one, in the request's Origin, whichever way the
    // request goes.
    function skipsCloudflare(facts, host) {
      return facts.vpn && host.indexOf(":") >= 0;
    }

    // The address and country in Cloudflare's trace, null for anything that isn't one.
    function readTrace(text) {
      var ip = /^ip=(.*)$/m.exec(text), loc = /^loc=(.*)$/m.exec(text);
      if (!ip || !/^(?:(?:\d{1,3}\.){3}\d{1,3}|(?=[0-9a-fA-F]*:[0-9a-fA-F]*:)[0-9a-fA-F:]{2,39})$/.test(ip[1])) return null;
      return { ip: ip[1], loc: loc && /^[A-Z]{2}$/.test(loc[1]) ? loc[1] : "" };
    }

    // The body of a 200, of 4 KB at most, within ms. Null for anything else. requests: takes what
    // calls this one off.
    async function get(url, ms, requests) {
      var stop = new AbortController(), timer = setTimeout(function () { stop.abort(); }, ms);
      if (requests) requests.push(stop);
      try {
        var response = await fetch(url, { signal: stop.signal, credentials: "omit", redirect: "error", cache: "no-store", referrerPolicy: "no-referrer" });
        if (response.status !== 200) return null;
        var reader = response.body.getReader(), decoder = new TextDecoder(), text = "", size = 0;
        for (;;) {
          var part = await reader.read();
          if (part.done) return text + decoder.decode();
          size += part.value.length;
          if (size > 4096) return null;
          text += decoder.decode(part.value, { stream: true });
        }
      } catch (e) {
        return null;
      } finally {
        clearTimeout(timer);
        stop.abort(); // what wasn't read doesn't go on loading
      }
    }

    async function check(main) {
      var facts = null, device = { ipv6: location.hostname.indexOf(":") >= 0 }, failures = 0;
      // The requests on their way, by what they measure. One called off says nothing: it didn't fail.
      var loading = { route: [], name: [], address: [] }, calledOff = {};
      function callOff(keys) {
        keys.forEach(function (key) {
          calledOff[key] = true;
          loading[key].forEach(function (request) { request.abort(); });
        });
      }
      // Paused since the first read. A pause from before it may be a neighbour's, see decide.
      var pausedSince = false;
      // The route's answer no longer holds once it's paused, also one on its way when that came.
      function cutRoute() {
        if (!device.route || !(device.route === "proxy" ? facts.proxyPaused : pausedSince)) return;
        device.route = null;
        device.cut = true;
      }
      function find(selector) { return main.querySelector(selector); }
      function country(code) {
        try {
          // XX is Cloudflare's for a country it doesn't know.
          return code && code !== "XX" && new Intl.DisplayNames([document.documentElement.lang], { type: "region" }).of(code);
        } catch (e) {
          return code;
        }
      }
      function showAddress() {
        var traces = [device.name, device.address].filter(Boolean);
        if (traces.length === 2 && traces[0].ip === traces[1].ip) traces.pop();
        var at = find("#seen-at"), is = JSON.stringify(traces);
        if (traces.length && at.dataset.is !== is) { // a screen reader would say it again
          at.dataset.is = is;
          at.textContent = "";
          traces.forEach(function (trace, i) {
            var ip = document.createElement("bdi"), name = country(trace.loc);
            ip.dir = "ltr";
            ip.textContent = trace.ip;
            at.append(i ? " / " : "", ip, name ? " (" + name + ")" : "");
          });
        }
        find("#seen").hidden = !traces.length || facts.keptOut !== "none" || failures >= 3;
      }
      function show() {
        var result = decide(facts, device, failures >= 3);
        result.rows.forEach(function (state, i) {
          var row = find('[data-row="' + (i + 1) + '"]');
          if (row.dataset.is === state) return; // a screen reader would say it again
          row.dataset.is = state;
          row.textContent = find('[data-state="' + state + '"]').textContent;
        });
        main.querySelectorAll("[data-advice]").forEach(function (p) { p.hidden = p.dataset.advice !== result.advice; });
        main.querySelectorAll("[data-note]").forEach(function (p) { p.hidden = result.notes.indexOf(p.dataset.note) < 0; });
        if (facts) showAddress();
      }
      async function ask(path) {
        var answer = null;
        try { answer = JSON.parse(await get(path + "?r=" + main.dataset.run, 4000)); } catch (e) {}
        if (answer && answer.phone) {
          pausedSince = answer.paused && (pausedSince || !!facts && !facts.paused);
          facts = answer;
          failures = 0;
          cutRoute();
          // Also for a VPN that comes on part way, which takes back what loaded before. It stays so
          // when the VPN goes: it may be back before the next read.
          if (!device.skipped && skipsCloudflare(facts, location.hostname)) {
            device.skipped = true;
            callOff(["name", "address"]);
            delete device.name;
            delete device.address;
          }
        } else {
          answer = null;
          failures++;
        }
        show();
        return answer;
      }
      function sleep(ms) { return new Promise(function (resolve) { setTimeout(resolve, ms); }); }

      show(); // while hidden, so a screen reader doesn't start with "Checking" six times
      find(".rows").hidden = false;
      // The iPhone is asked first: kept out, nothing goes to Cloudflare, not even around Tether.
      while (!(await ask("/check/state"))) {
        if (failures >= 3) return;
        await sleep(500);
      }
      if (facts.keptOut !== "none") return;
      function measure(key, url, ms, read) {
        return get(url, ms, loading[key]).then(function (text) {
          if (calledOff[key]) return;
          device[key] = text === null ? null : read(text);
          cutRoute();
          show();
        });
      }
      function readRoute(text) { return text === "tunnel" || text === "proxy" ? text : null; }
      var asked = [measure("route", "http://10.7.0.1/", 4000, readRoute)];
      if (!device.skipped) {
        asked.push(measure("name", "https://www.cloudflare.com/cdn-cgi/trace", 8000, readTrace),
                   measure("address", "https://1.1.1.1/cdn-cgi/trace", 8000, readTrace));
      }
      var waiting = true;
      var measured = Promise.all(asked).then(function () { waiting = false; });
      // A start is asked again while the iPhone waits its turn. It starts once for this page. Asked
      // on while this device still loads, to hear of being kept out.
      var path = "/check/start", until = Date.now() + 20000;
      while (Date.now() < until) {
        var answer = await ask(path);
        // What's still on its way may go around the iPhone's rules, as hotspot traffic.
        if (failures >= 3 || facts.keptOut !== "none") return callOff(Object.keys(loading));
        if (answer) {
          path = answer.phone.state === "idle" ? "/check/start" : "/check/state";
          if (answer.phone.state !== "idle" && answer.phone.state !== "running" && !waiting) break;
        }
        await sleep(path === "/check/start" ? 1000 : 500);
      }
      await measured;
      function passing() { return decide(facts, device, false).rows.every(function (row) { return row === "ok"; }); }
      // The proxy turned off or this device removed since: no read says so, only the route itself.
      // It may also be another one now, with pauses of its own.
      if (passing()) {
        device.route = readRoute(await get("http://10.7.0.1/", 4000));
        device.cut = !device.route;
      }
      // Last, the state once more: what keeps the device out may have come on meanwhile.
      while (!(await ask("/check/state"))) {
        if (failures >= 3) return;
        await sleep(500);
      }
      if (facts.phone.state === "idle" || facts.phone.state === "running") {
        facts.phone = { state: "unavailable" };
        show();
      }
      if (!passing()) return;
      // No row changes after this: said once, with when.
      find("#passed-at").textContent = new Date().toLocaleTimeString(document.documentElement.lang, { hour: "numeric", minute: "2-digit" });
      find("#passed").hidden = false;
    }

    if (typeof document !== "undefined") check(document.querySelector("main"));
    """#
}
