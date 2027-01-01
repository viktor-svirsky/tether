import JavaScriptCore
import XCTest
@testable import TetherCore

/// The connection check on the config page (#524): the button, the one-time code, the run, what
/// the iPhone tells it, and what the page's script makes of it.
final class ConnectionCheckTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let client = "172.20.10.3"
    private let hosts = ["172.20.10.1", "2001:db8::1"]
    private let ready: WireGuardSetup.Ready = {
        var setup = WireGuardSetup.new()
        setup.prepareReady()
        return setup.ready!
    }()
    private var handler = ConfigPageHandler()
    private var key = ConnectionChecks.Key(dns: .servers(["1.1.1.1"]), vpn: nil, serverRun: 1, cancels: 0)

    private func inputs(at: Date? = nil, letIn: Bool = true, onScreen: Bool = true, noReady: Bool = false, stale: [StaleConfig] = [],
                        live: [String] = [], language: String = "en", code: String? = ConfigPage.newSecret(),
                        keptOut: ConnectionChecks.KeptOut = .none, vpn: Bool = false, paused: [String] = [], proxyPaused: Bool = false,
                        check: ServerCheck? = nil, noServer: Bool = false) -> ConfigPageHandler.Inputs {
        var inputs = ConfigPageHandler.Inputs(letIn: letIn, onScreen: onScreen, ready: noReady ? nil : ready, host: "172.20.10.1",
                                              config: "[Interface]\nPrivateKey = secret-key\n", stale: stale, hosts: hosts,
                                              now: at ?? start, nonce: "0123456789abcdef", live: live, language: language)
        inputs.checkCode = code
        inputs.keptOut = keptOut
        inputs.vpn = vpn
        inputs.paused = paused
        inputs.proxyPaused = proxyPaused
        inputs.check = check
        inputs.checkKey = noServer ? nil : key
        return inputs
    }

    private func response(_ request: ConfigPage.Request, from: String? = nil, _ inputs: ConfigPageHandler.Inputs? = nil,
                          file: StaticString = #filePath, line: UInt = #line) -> ConfigPage.Response {
        let decision = handler.answer(request, from: from ?? client, inputs ?? self.inputs())
        guard case let .answer(response) = decision else {
            XCTFail("\(decision)", file: file, line: line)
            return ConfigPage.notFound
        }
        return response
    }

    private func body(_ response: ConfigPage.Response) -> String { String(decoding: response.body, as: UTF8.self) }

    private func first(_ pattern: String, in text: String) -> String? {
        guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private func code(in response: ConfigPage.Response) -> String? { first(#"href="/check\?c=([0-9a-f]+)""#, in: body(response)) }

    private func run(in response: ConfigPage.Response) -> String? { first(#"data-run="([0-9a-f]+)""#, in: body(response)) }

    /// A run, made the way a device makes one: the button on the main page, then the page it opens.
    private func newRun(at: Date? = nil, file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let code = try XCTUnwrap(code(in: response(.page, inputs(at: at))), "no button", file: file, line: line)
        return try XCTUnwrap(run(in: response(.check(code: code), inputs(at: at))), "no run", file: file, line: line)
    }

    private struct Facts: Decodable, Equatable {
        struct Phone: Decodable, Equatable { var state: String; var internet: Bool; var names: Bool }
        var keptOut: String
        var vpn: Bool
        var stale: String?
        var paused: Bool
        var proxyPaused: Bool
        var phone: Phone
    }

    private func facts(_ response: ConfigPage.Response, file: StaticString = #filePath, line: UInt = #line) throws -> Facts {
        XCTAssertEqual(response.status, .ok, file: file, line: line)
        XCTAssertEqual(response.contentType, "application/json", file: file, line: line)
        return try JSONDecoder().decode(Facts.self, from: response.body)
    }

    private func state(_ run: String, from: String? = nil, _ inputs: ConfigPageHandler.Inputs? = nil,
                       file: StaticString = #filePath, line: UInt = #line) throws -> Facts {
        try facts(response(.checkState(run: run), from: from, inputs), file: file, line: line)
    }

    /// `/check/start`, as the session answers it: a start when the handler asks for one.
    private func begin(_ run: String, id: Int = 1, _ inputs: ConfigPageHandler.Inputs? = nil,
                       file: StaticString = #filePath, line: UInt = #line) throws -> (started: Bool, facts: Facts) {
        let inputs = inputs ?? self.inputs()
        switch handler.answer(.checkStart(run: run), from: client, inputs) {
        case let .answer(response):
            return (false, try facts(response, file: file, line: line))
        case let .startCheck(started):
            XCTAssertEqual(started, run, file: file, line: line)
            return (true, try facts(handler.checkStarted(run, id: id, from: client, inputs), file: file, line: line))
        case .download:
            XCTFail("a download", file: file, line: line)
            throw CancellationError()
        }
    }

    private func check(_ id: Int, _ state: ServerCheck.State = .done, internet: Bool = true, names: Bool = true) -> ServerCheck {
        ServerCheck(id: id, state: state, internet: internet, names: names)
    }

    // MARK: Requests

    func testTheCheckRequests() {
        func request(_ text: String) -> ConfigPage.Request { ConfigPage.Request(Data("\(text)\r\n\r\n".utf8), hosts: hosts) }
        XCTAssertEqual(request("GET /check HTTP/1.1"), .check(code: nil))
        XCTAssertEqual(request("GET /check?c=ab12 HTTP/1.1"), .check(code: "ab12"))
        XCTAssertEqual(request("GET /check?c= HTTP/1.1"), .check(code: nil))
        XCTAssertEqual(request("GET /check/start?r=ab12 HTTP/1.1"), .checkStart(run: "ab12"))
        XCTAssertEqual(request("GET /check/start HTTP/1.1"), .checkStart(run: nil))
        XCTAssertEqual(request("GET /check/state?r=ab12 HTTP/1.1\r\nHost: [2001:db8::1]"), .checkState(run: "ab12"))
        // A HEAD does nothing: it mustn't use up a code or start anything.
        for target in ["/check?c=ab12", "/check/start?r=ab12", "/check/state?r=ab12"] {
            XCTAssertEqual(request("HEAD \(target) HTTP/1.1"), .checkHead, target)
            XCTAssertEqual(request("POST \(target) HTTP/1.1"), .notGet, target)
            // DNS rebinding (#158).
            XCTAssertEqual(request("GET \(target) HTTP/1.1\r\nHost: evil.example"), .malformed, target)
        }
        XCTAssertEqual(request("GET /checks HTTP/1.1"), .notFound)
        XCTAssertEqual(request("GET /check/other HTTP/1.1"), .notFound)
    }

    // MARK: The button and the code

    func testEveryPageHasTheButtonWithItsOwnCode() throws {
        var codes = Set<String>()
        for inputs in [inputs(), inputs(letIn: false), inputs(onScreen: false), inputs(noReady: true)] {
            let page = response(.page, inputs)
            XCTAssertTrue(body(page).contains(">Check the connection</a>"), body(page))
            XCTAssertTrue(body(page).contains("It loads a test page from Cloudflare."), body(page))
            let code = try XCTUnwrap(code(in: page))
            XCTAssertEqual(code.count, 32, "128 bits")
            codes.insert(code)
        }
        XCTAssertEqual(codes.count, 4)
    }

    func testACodeOpensOneRun() throws {
        let code = try XCTUnwrap(code(in: response(.page)))
        let page = response(.check(code: code))
        XCTAssertNotNil(run(in: page))
        XCTAssertTrue(body(page).contains("<script nonce="))
        let again = response(.check(code: code))
        XCTAssertNil(run(in: again), "a code works once")
        XCTAssertFalse(body(again).contains("<script"))
        XCTAssertNotNil(self.code(in: again), "and the button is there to get another")
    }

    func testACodeKeptTwiceStillOpensOneRun() {
        var checks = ConnectionChecks()
        checks.keep("ab12", at: start)
        checks.keep("ab12", at: start)
        XCTAssertNotNil(checks.open("ab12", at: start))
        XCTAssertNil(checks.open("ab12", at: start))
    }

    func testWithoutAGoodCodeNothingRuns() {
        for code in [nil, "", "0123456789abcdef0123456789abcdef"] {
            let page = response(.check(code: code))
            XCTAssertEqual(page.status, .ok)
            XCTAssertNil(run(in: page))
            XCTAssertFalse(body(page).contains("<script"))
            XCTAssertNotNil(self.code(in: page))
        }
    }

    func testACodeLastsTenMinutes() throws {
        let code = try XCTUnwrap(code(in: response(.page)))
        XCTAssertNil(run(in: response(.check(code: code), inputs(at: start.addingTimeInterval(601)))))
        let next = try XCTUnwrap(self.code(in: response(.page)))
        XCTAssertNotNil(run(in: response(.check(code: next), inputs(at: start.addingTimeInterval(599)))))
    }

    func testOnlySixteenCodesAreKept() throws {
        let codes = try (0..<17).map { _ in try XCTUnwrap(code(in: response(.page))) }
        XCTAssertNotNil(run(in: response(.check(code: codes[1]))))
        XCTAssertNotNil(run(in: response(.check(code: codes[16]))))
        XCTAssertNil(run(in: response(.check(code: codes[0]))), "the oldest one went")
    }

    /// A HEAD of the page doesn't take a place among the codes.
    func testAHeadKeepsNoCode() throws {
        let code = try XCTUnwrap(code(in: response(.pageHead)))
        XCTAssertNil(run(in: response(.check(code: code))))
        XCTAssertTrue(response(.checkHead).headOnly)
    }

    // MARK: The headers

    func testOnlyTheRunningPageAllowsAScript() throws {
        let plain = "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
        func policy(_ response: ConfigPage.Response) -> [String] {
            String(decoding: response.bytes, as: UTF8.self).components(separatedBy: "\r\n")
                .filter { $0.hasPrefix("Content-Security-Policy:") }.map { String($0.dropFirst(25)) }
        }
        XCTAssertEqual(policy(response(.page)), [plain])
        XCTAssertEqual(policy(response(.check(code: nil))), [plain])
        let code = try XCTUnwrap(code(in: response(.page)))
        let page = response(.check(code: code))
        let nonce = try XCTUnwrap(first(#"<script nonce="([0-9a-f]+)""#, in: body(page)))
        XCTAssertEqual(nonce.count, 32)
        XCTAssertEqual(policy(page), ["default-src 'none'; style-src 'unsafe-inline'; script-src 'nonce-\(nonce)'; "
            + "connect-src 'self' https://1.1.1.1 https://www.cloudflare.com http://10.7.0.1; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"])
        let run = try XCTUnwrap(run(in: page))
        let state = response(.checkState(run: run))
        XCTAssertEqual(policy(state), [plain])
        for response in [page, state] {
            XCTAssertFalse(String(decoding: response.bytes, as: UTF8.self).contains("Access-Control-Allow-Origin"), "no other site reads it")
        }
    }

    // MARK: Starting and reading

    func testAnUnknownRunIsNotFound() {
        for request: ConfigPage.Request in [.checkState(run: nil), .checkState(run: "ab"), .checkStart(run: nil), .checkStart(run: "ab")] {
            XCTAssertEqual(response(request), ConfigPage.notFound)
        }
    }

    func testARunIsForgottenAfterTenMinutes() throws {
        let run = try newRun()
        XCTAssertEqual(response(.checkState(run: run), inputs(at: start.addingTimeInterval(601))), ConfigPage.notFound)
    }

    func testReadingStartsNothingAndAStartStartsOnce() throws {
        let run = try newRun()
        for _ in 0..<3 {
            XCTAssertEqual(try state(run).phone, .init(state: "idle", internet: false, names: false))
        }
        let first = try begin(run)
        XCTAssertTrue(first.started)
        XCTAssertEqual(first.facts.phone.state, "running")
        XCTAssertFalse(try begin(run, inputs(check: check(1, .running))).started)
        XCTAssertEqual(try state(run, inputs(check: check(1, internet: true, names: false))).phone, .init(state: "done", internet: true, names: false))
        // Long after, and with another check since, its own result stands.
        XCTAssertFalse(try begin(run, inputs(at: start.addingTimeInterval(60), check: check(2))).started)
        XCTAssertEqual(try state(run, inputs(at: start.addingTimeInterval(60), check: check(2, .running))).phone,
                       .init(state: "done", internet: true, names: false))
    }

    func testASecondRunSoonAfterSharesTheResult() throws {
        let a = try newRun(), b = try newRun(), c = try newRun()
        XCTAssertTrue(try begin(a).started)
        // While it runs.
        let shared = try begin(b, inputs(at: start.addingTimeInterval(8), check: check(1, .running)))
        XCTAssertFalse(shared.started)
        XCTAssertEqual(shared.facts.phone.state, "running")
        XCTAssertEqual(try state(b, inputs(check: check(1))).phone.state, "done")
        // And just after.
        let late = try begin(c, inputs(at: start.addingTimeInterval(4.9), check: check(1)))
        XCTAssertFalse(late.started)
        XCTAssertEqual(late.facts.phone.state, "done")
    }

    func testAfterFiveSecondsAFinishedCheckIsRunAgain() throws {
        let a = try newRun(), b = try newRun()
        XCTAssertTrue(try begin(a).started)
        XCTAssertTrue(try begin(b, id: 2, inputs(at: start.addingTimeInterval(5), check: check(1))).started)
    }

    /// With the DNS server, the VPN or the server's run changed, another's result isn't this
    /// run's, and a new check waits its turn.
    func testAChangedSettingSharesNothingAndStillWaits() throws {
        let changes: [(String, (inout ConnectionChecks.Key) -> Void)] = [
            ("dns", { $0.dns = .servers(["9.9.9.9"]) }), ("vpn", { $0.vpn = "utun4" }),
            ("server run", { $0.serverRun = 2 }), ("cancelled", { $0.cancels = 1 }),
        ]
        for (name, change) in changes {
            handler = ConfigPageHandler()
            key = ConnectionChecks.Key(dns: .servers(["1.1.1.1"]), vpn: nil, serverRun: 1, cancels: 0)
            let a = try newRun(), b = try newRun()
            XCTAssertTrue(try begin(a).started, name)
            change(&key)
            let soon = try begin(b, inputs(at: start.addingTimeInterval(1), check: check(1)))
            XCTAssertFalse(soon.started, name)
            XCTAssertEqual(soon.facts.phone.state, "idle", name)
            XCTAssertTrue(try begin(b, id: 2, inputs(at: start.addingTimeInterval(5), check: check(1))).started, name)
        }
    }

    /// One at a time: a check still running under other settings is waited for.
    func testNothingStartsBesideARunningCheck() throws {
        let a = try newRun(), b = try newRun()
        XCTAssertTrue(try begin(a).started)
        key.dns = .servers(["9.9.9.9"])
        XCTAssertFalse(try begin(b, inputs(at: start.addingTimeInterval(7), check: check(1, .running))).started)
        // Once it's over, the new settings get their own.
        XCTAssertTrue(try begin(b, id: 2, inputs(at: start.addingTimeInterval(8), check: check(1))).started)
    }

    func testWhatAResultBecomesWhenSomethingChanged() throws {
        for (name, change, noServer, then) in [
            ("settings changed while it ran", { (k: inout ConnectionChecks.Key) in k.dns = .servers(["9.9.9.9"]) }, false, "cancelled"),
            ("the VPN changed", { $0.vpn = "utun4" }, false, "cancelled"),
            ("the server restarted", { $0.serverRun = 2 }, false, "unavailable"),
            ("the server stopped", { _ in }, true, "unavailable"),
        ] {
            handler = ConfigPageHandler()
            key = ConnectionChecks.Key(dns: .servers(["1.1.1.1"]), vpn: nil, serverRun: 1, cancels: 0)
            let run = try newRun()
            XCTAssertTrue(try begin(run).started)
            change(&key)
            XCTAssertEqual(try state(run, inputs(check: check(1), noServer: noServer)).phone.state, then, name)
        }
    }

    /// With the stats unread, nothing says the old check still runs, and the server answers a start with
    /// its number: it still has the settings it began with.
    func testACheckStillRunningKeepsTheSettingsItBeganWith() throws {
        let first = try newRun(), second = try newRun()
        XCTAssertTrue(try begin(first).started)
        key.dns = .servers(["9.9.9.9"])
        let later = start.addingTimeInterval(ConnectionChecks.startEvery)
        XCTAssertTrue(try begin(second, inputs(at: later)).started)
        for run in [first, second] {
            XCTAssertEqual(try state(run, inputs(at: later, check: check(1))).phone.state, "cancelled")
        }
    }

    /// The page may still be testing the device's side: what the iPhone found no longer holds.
    func testAFinishedResultIsntKeptOnceSomethingChanged() throws {
        for (change, noServer, then) in [
            ({ (k: inout ConnectionChecks.Key) in k.dns = .servers(["9.9.9.9"]) }, false, "cancelled"),
            ({ $0.vpn = "utun4" }, false, "cancelled"),
            ({ _ in }, true, "unavailable"),
        ] {
            handler = ConfigPageHandler()
            key = ConnectionChecks.Key(dns: .servers(["1.1.1.1"]), vpn: nil, serverRun: 1, cancels: 0)
            let run = try newRun()
            XCTAssertTrue(try begin(run).started)
            let done = check(1, .done, internet: true, names: true)
            XCTAssertEqual(try state(run, inputs(check: done)).phone.state, "done")
            change(&key)
            XCTAssertEqual(try state(run, inputs(check: done, noServer: noServer)).phone.state, then)
        }
    }

    func testACancelledAMissingOrAFailedCheckSaysSo() throws {
        let run = try newRun()
        XCTAssertTrue(try begin(run).started)
        // A failed read of the stats has no check: not running, and not done.
        XCTAssertEqual(try state(run, inputs(check: nil)).phone.state, "unavailable")
        XCTAssertEqual(try state(run, inputs(check: check(1, .cancelled))).phone.state, "cancelled")
        // A cancelled one isn't shared.
        let next = try newRun()
        XCTAssertFalse(try begin(next, inputs(at: start.addingTimeInterval(1), check: check(1, .cancelled))).started)
        XCTAssertTrue(try begin(next, id: 2, inputs(at: start.addingTimeInterval(5), check: check(1, .cancelled))).started)
        // The server started none.
        let failed = try newRun()
        XCTAssertEqual(try begin(failed, id: 0, inputs(at: start.addingTimeInterval(20))).facts.phone.state, "unavailable")
        XCTAssertFalse(try begin(failed, inputs(at: start.addingTimeInterval(40))).started, "once for each run")
    }

    func testNothingStartsWhileKeptOut() throws {
        for keptOut: ConnectionChecks.KeptOut in [.vpn, .total, .both] {
            handler = ConfigPageHandler()
            let run = try newRun()
            let answer = try begin(run, inputs(keptOut: keptOut))
            XCTAssertFalse(answer.started)
            XCTAssertEqual(answer.facts.keptOut, keptOut.rawValue)
            XCTAssertEqual(answer.facts.phone.state, "idle")
        }
    }

    // MARK: What the iPhone says about the device

    func testTheFacts() throws {
        let run = try newRun()
        func knock(_ kind: StaleConfig.Kind, from: String = "") -> StaleConfig { StaleConfig(kind: kind, at: start, from: from) }
        func facts(from: String? = nil, _ inputs: ConfigPageHandler.Inputs) throws -> Facts { try state(run, from: from, inputs) }

        var said = try facts(inputs())
        XCTAssertEqual(said, Facts(keptOut: "none", vpn: false, stale: nil, paused: false, proxyPaused: false,
                                   phone: .init(state: "idle", internet: false, names: false)))
        said = try facts(inputs(vpn: true, paused: [client], proxyPaused: true))
        XCTAssertTrue(said.vpn && said.paused && said.proxyPaused)
        // Another device's pause isn't this one's.
        XCTAssertFalse(try facts(inputs(paused: ["172.20.10.9"])).paused)
        XCTAssertEqual(try facts(inputs(stale: [knock(.device, from: "\(client):51820")])).stale, "device")
        XCTAssertEqual(try facts(inputs(stale: [knock(.device, from: "172.20.10.9:51820")])).stale, nil)
        // Old keys say nothing of whose they are.
        XCTAssertEqual(try facts(inputs(stale: [knock(.server)])).stale, "server")
        // A working tunnel from this address counts over an old knock or a paused neighbour's.
        said = try facts(inputs(stale: [knock(.device, from: "\(client):51820")], live: [client], paused: [client]))
        XCTAssertNil(said.stale)
        XCTAssertFalse(said.paused)
        // A request through Tether comes from the iPhone, whoever sent it.
        said = try facts(from: "172.20.10.1", inputs(stale: [knock(.server)], paused: ["172.20.10.1"]))
        XCTAssertNil(said.stale)
        XCTAssertFalse(said.paused)
    }

    func testNeitherAnswerHasKeysOrNames() throws {
        let code = try XCTUnwrap(code(in: response(.page)))
        let page = response(.check(code: code))
        let run = try XCTUnwrap(run(in: page))
        XCTAssertTrue(try begin(run).started)
        let answers = [body(page), body(response(.checkState(run: run), inputs(paused: [client], check: check(1))))]
        for answer in answers {
            XCTAssertFalse(answer.contains("PrivateKey"))
            XCTAssertFalse(answer.contains("secret-key"))
            XCTAssertFalse(answer.contains(ready.privateKey.base64EncodedString()))
            XCTAssertFalse(answer.contains(ready.address))
        }
    }

    // MARK: The page

    func testThePageLinksTheIPhoneDirectly() throws {
        for (from, direct) in [(client, "http://172.20.10.1"), ("fe80::5%bridge100", "http://[2001:db8::1]")] {
            let code = try XCTUnwrap(code(in: response(.page)))
            let page = body(response(.check(code: code), from: from))
            XCTAssertTrue(page.contains(#"href="\#(direct)""#), page)
        }
    }

    /// A screen reader hears each row with its result as it comes, and the advice and the notes.
    func testThePageTellsAScreenReaderWhatChanges() throws {
        let page = body(response(.check(code: try XCTUnwrap(code(in: response(.page))))))
        XCTAssertTrue(page.contains(#"<ol class="rows" aria-live="polite" hidden>"#), page)
        XCTAssertEqual(page.components(separatedBy: #"<li aria-atomic="true">"#).count, 7)
        let said = try XCTUnwrap(page.components(separatedBy: #"<div aria-live="polite">"#).dropFirst().first?.components(separatedBy: "</div>").first, page)
        XCTAssertEqual(said.components(separatedBy: "data-advice=").count, page.components(separatedBy: "data-advice=\"").count)
        XCTAssertEqual(said.components(separatedBy: "data-note=").count, page.components(separatedBy: "data-note=\"").count)
        XCTAssertTrue(said.contains(#"<p id="passed" class="stale" hidden>All checks passed at <bdi id="passed-at"></bdi>.</p>"#), said)
    }

    /// The address comes in later than the rows, and is read whole.
    func testThePageTellsAScreenReaderTheAddress() throws {
        let page = try checkPage()
        XCTAssertNotNil(first(#"<div aria-live="polite" aria-atomic="true">\s*(<p id="seen" hidden>)"#, in: page), page)
    }

    private func checkPage() throws -> String {
        body(response(.check(code: try XCTUnwrap(code(in: response(.page))))))
    }

    /// What the line of advice or the note `id` of the page says.
    private func line(_ kind: String, _ id: String, in page: String) -> String? {
        first("<p data-\(kind)=\"\(id)\"[^>]*>(.*?)</p>", in: page)
    }

    /// A row names what's checked, not that it works: "Doesn't work" after it doesn't argue with it.
    func testTheRowsNameWhatIsChecked() throws {
        let page = try checkPage()
        let names = (1...6).map { first("<li aria-atomic=\"true\"><span>([^<]*)</span> <strong data-row=\"\($0)\">", in: page) }
        XCTAssertEqual(names, ["Connection to Tether", "Tunnel or proxy", "Access through Tether", "iPhone's internet",
                               "Website names (DNS)", "Web pages"])
    }

    /// The reader holds the other device: the VPN meant is the iPhone's.
    func testTheVPNSpokenOfIsTheIPhones() throws {
        let page = try checkPage()
        XCTAssertEqual(line("note", "vpnOn", in: page), "The iPhone is using a VPN.")
        let none = "No VPN carries all of the iPhone's internet, so nothing gets through. Turn one on there."
        XCTAssertEqual(line("note", "vpnBlocked", in: page), none)
        XCTAssertEqual(line("advice", "vpn", in: page), none)
    }

    /// A TV or a console has no WireGuard: the proxy's way is said too.
    func testTheAdviceForNoAnswerCoversTheTunnelAndTheProxy() throws {
        let page = try checkPage()
        XCTAssertEqual(line("advice", "notConnected", in: page), "Tether didn't answer through a tunnel or proxy. "
            + "If this device has a config, turn its tunnel on in WireGuard. If it uses the proxy, check its proxy settings.")
        let paused = "If this device uses Tether's proxy, resume it in Tether on the iPhone."
        XCTAssertEqual(line("advice", "proxyPaused", in: page), paused)
        XCTAssertEqual(line("note", "proxyPaused", in: page), paused)
        // The tunnel's way, plain, beside the proxy's advice.
        XCTAssertEqual(line("note", "tunnel", in: page), "If this device has a config, turn its tunnel on in WireGuard.")
    }

    /// Where the advice is to add the tunnel again, the page that hands out configs is a tap away.
    /// The link carries nothing of the run.
    func testTheOldConfigAdviceLinksBackToTheConfigPage() throws {
        let page = try checkPage()
        for id in ["stale", "oldKeys"] {
            let said = try XCTUnwrap(line("advice", id, in: page), id)
            XCTAssertTrue(said.hasSuffix(#"add it again.<br><a href="/">Connect to Tether</a>"#), said)
        }
        XCTAssertEqual(page.components(separatedBy: #"href="/""#).count, 3, "nowhere else")
    }

    /// Once each: the rows are shown again with every read, and said again they'd never end.
    func testTheScriptChangesARowOnlyWhenItsResultDoes() throws {
        let running = factsJSON(phone: "running")
        let seen = try visit([running, running, running, running, factsJSON()])
        // The first one works as the list comes up: the page is there.
        XCTAssertEqual(seen.said.sorted(), (2...6).map { "\($0) Works" })
    }

    /// Beside a VPN, a page at the IPv6 address sends the device to the IPv4 one to try its pages.
    func testThePageNamesTheIPv4AddressForWhatItLeavesUntried() throws {
        let code = try XCTUnwrap(code(in: response(.page)))
        let page = body(response(.check(code: code), from: "fe80::5%bridge100"))
        for id in ["ipv6VPN", "ipv6Route"] {
            let note = try XCTUnwrap(page.components(separatedBy: "<p data-note=\"\(id)\"").dropFirst().first?.components(separatedBy: "</p>").first, page)
            XCTAssertTrue(note.contains(#"href="http://172.20.10.1""#), note)
        }
    }

    func testThePageIsInTheVisitorsLanguage() throws {
        let english = ["Check the connection", "Connection to Tether", "Tunnel or proxy", "Access through Tether",
                       "iPhone's internet", "Website names (DNS)", "Web pages</span>", "Doesn't work", "Not tested", "The iPhone is using a VPN.",
                       "No VPN carries all of", "check its proxy settings", "resume it in Tether", "All checks passed at",
                       "This check needs JavaScript.", "may be going out as hotspot traffic", "lost contact", "answer through a tunnel or proxy",
                       "couldn't be checked from this address", "Websites see this device",
                       "Pages weren't tested here"]
        for language in Copy.bundle.localizations where language != "Base" {
            let code = try XCTUnwrap(code(in: response(.page, inputs(language: language))))
            let page = body(response(.check(code: code), inputs(language: language)))
            let rtl = language == "ar"
            XCTAssertTrue(page.contains(#"<html lang="\#(language)" dir="\#(rtl ? "rtl" : "ltr")">"#), language)
            XCTAssertFalse(page.contains("\u{1}"), "\(language): a place for a link or a value left unfilled")
            XCTAssertFalse(page.contains("%@"), language)
            XCTAssertTrue(page.contains(#"<bdi id="seen-at"></bdi>"#), language)
            XCTAssertTrue(page.contains(#"<bdi id="passed-at"></bdi>"#), language)
            for text in english {
                XCTAssertEqual(page.contains(text), language == "en", "\(language): \(text)")
            }
        }
    }

    /// The day the total limit lets go again, in the page's language.
    func testTheTotalLimitsDayIsThePages() throws {
        var inputs = inputs()
        inputs.totalResets = "December 1"
        let code = try XCTUnwrap(code(in: response(.page)))
        XCTAssertTrue(body(response(.check(code: code), inputs)).contains("nothing gets through until December 1."))
    }

    /// The script holds no words: everything shown is in the HTML, translated and escaped.
    func testTheScriptSaysNothingItself() throws {
        let code = try XCTUnwrap(code(in: response(.page)))
        let script = try XCTUnwrap(body(response(.check(code: code))).components(separatedBy: "</script>").first?.components(separatedBy: "\">\n").last)
        XCTAssertFalse(script.contains("Tether "), script)
        XCTAssertFalse(script.contains("innerHTML"), "a trace's text is never read as markup")
        for option in ["credentials: \"omit\"", "redirect: \"error\"", "cache: \"no-store\"", "referrerPolicy: \"no-referrer\""] {
            XCTAssertTrue(script.contains(option), option)
        }
    }

    // MARK: The script's decision

    private func script() throws -> JSContext {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(ConnectionCheckPage.script)
        XCTAssertNil(context.exception, "the script")
        return context
    }

    private struct Decision: Decodable, Equatable {
        var rows: [String]
        var advice: String?
        var notes: [String]
    }

    private func decide(_ facts: String, _ device: String, lost: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws -> Decision {
        let context = try script()
        let result = context.evaluateScript("JSON.stringify(decide(\(facts), \(device), \(lost)))")
        XCTAssertNil(context.exception, file: file, line: line)
        return try JSONDecoder().decode(Decision.self, from: Data(try XCTUnwrap(result?.toString(), file: file, line: line).utf8))
    }

    private func factsJSON(keptOut: String = "none", vpn: Bool = false, stale: String? = nil, paused: Bool = false,
                           proxyPaused: Bool = false, phone: String = "done", internet: Bool = true, names: Bool = true) -> String {
        """
        {"keptOut":"\(keptOut)","vpn":\(vpn),\(stale.map { "\"stale\":\"\($0)\"," } ?? "")"paused":\(paused),"proxyPaused":\(proxyPaused),\
        "phone":{"state":"\(phone)","internet":\(internet),"names":\(names)}}
        """
    }

    private let trace = #"{"ip":"203.0.113.7","loc":"UA"}"#

    private func device(route: String? = "\"tunnel\"", name: String? = "TRACE", address: String? = "TRACE", ipv6: Bool = false,
                        skipped: Bool = false) -> String {
        let flags = (ipv6 ? ["\"ipv6\":true"] : []) + (skipped ? ["\"skipped\":true"] : [])
        let parts = [("route", route), ("name", name), ("address", address)].compactMap { key, value in
            value.map { "\"\(key)\":\($0 == "TRACE" ? trace : $0)" }
        }
        return "{\((flags + parts).joined(separator: ","))}"
    }

    func testEveryRowFailingInTurn() throws {
        let ok = "ok", failed = "failed", unknown = "unknown", untested = "notTested", checking = "checking"
        let cases: [(String, String, String, Decision, UInt)] = [
            ("all passing", factsJSON(), device(), Decision(rows: [ok, ok, ok, ok, ok, ok], advice: nil, notes: []), #line),
            ("through the proxy", factsJSON(), device(route: "\"proxy\""), Decision(rows: [ok, ok, ok, ok, ok, ok], advice: nil, notes: []), #line),
            ("nothing read yet", "null", "{}", Decision(rows: [ok, checking, checking, checking, checking, checking], advice: nil, notes: []), #line),
            ("nothing back yet", factsJSON(phone: "running"), "{}", Decision(rows: [ok, checking, ok, checking, checking, checking], advice: nil, notes: []), #line),
            ("not connected, but loading", factsJSON(), device(route: "null"),
             Decision(rows: [ok, failed, ok, ok, ok, ok], advice: "notConnected", notes: ["around"]), #line),
            ("not connected, not loading", factsJSON(), device(route: "null", name: "null", address: "null"),
             Decision(rows: [ok, failed, ok, ok, unknown, failed], advice: "notConnected", notes: []), #line),
            ("paused", factsJSON(paused: true), device(route: "null"),
             Decision(rows: [ok, failed, failed, ok, ok, ok], advice: "paused", notes: ["around"]), #line),
            ("paused, but not yet tried", factsJSON(paused: true), device(route: nil),
             Decision(rows: [ok, checking, checking, ok, ok, ok], advice: nil, notes: []), #line),
            ("its old config", factsJSON(stale: "device"), device(route: "null", name: "null", address: "null"),
             Decision(rows: [ok, failed, ok, ok, unknown, failed], advice: "stale", notes: []), #line),
            ("somebody's old keys", factsJSON(stale: "server"), device(route: "null"),
             Decision(rows: [ok, failed, ok, ok, ok, ok], advice: "oldKeys", notes: ["around"]), #line),
            // A working tunnel says more than an old knock or a paused neighbour.
            ("old keys, but through Tether", factsJSON(stale: "server", paused: true), device(),
             Decision(rows: [ok, ok, ok, ok, ok, ok], advice: nil, notes: []), #line),
            // Nothing says whether this device is one of the proxy's.
            ("the proxy paused", factsJSON(proxyPaused: true), device(route: "null"),
             Decision(rows: [ok, failed, unknown, ok, ok, ok], advice: "proxyPaused", notes: ["around", "tunnel"]), #line),
            ("the proxy paused, nothing loading", factsJSON(proxyPaused: true), device(route: "null", name: "null", address: "null"),
             Decision(rows: [ok, failed, unknown, ok, unknown, failed], advice: "proxyPaused", notes: ["tunnel"]), #line),
            ("the proxy paused, the iPhone still at it", factsJSON(proxyPaused: true, phone: "running"), device(route: "null"),
             Decision(rows: [ok, failed, unknown, checking, checking, ok], advice: nil, notes: ["around", "proxyPaused"]), #line),
            // What Tether knows of this device itself, or of an old config, comes first.
            ("the proxy paused, and this device", factsJSON(paused: true, proxyPaused: true), device(route: "null"),
             Decision(rows: [ok, failed, failed, ok, ok, ok], advice: "paused", notes: ["around", "proxyPaused"]), #line),
            ("the proxy paused, its old config", factsJSON(stale: "device", proxyPaused: true), device(route: "null"),
             Decision(rows: [ok, failed, unknown, ok, ok, ok], advice: "stale", notes: ["around", "proxyPaused"]), #line),
            ("the proxy paused, somebody's old keys", factsJSON(stale: "server", proxyPaused: true), device(route: "null"),
             Decision(rows: [ok, failed, unknown, ok, ok, ok], advice: "oldKeys", notes: ["around", "proxyPaused"]), #line),
            ("the proxy paused, but through Tether", factsJSON(proxyPaused: true), device(),
             Decision(rows: [ok, ok, ok, ok, ok, ok], advice: nil, notes: []), #line),
            ("no VPN", factsJSON(keptOut: "vpn", phone: "idle"), "{}",
             Decision(rows: [ok, untested, failed, untested, untested, untested], advice: "vpn", notes: []), #line),
            ("the total limit", factsJSON(keptOut: "total", phone: "idle"), "{}",
             Decision(rows: [ok, untested, failed, untested, untested, untested], advice: "total", notes: []), #line),
            ("both", factsJSON(keptOut: "both", phone: "idle"), "{}",
             Decision(rows: [ok, untested, failed, untested, untested, untested], advice: "total", notes: ["vpnBlocked"]), #line),
            ("the iPhone has no internet", factsJSON(internet: false), device(name: "null", address: "null"),
             Decision(rows: [ok, ok, ok, failed, unknown, failed], advice: "noInternet", notes: []), #line),
            ("the DNS server finds nothing", factsJSON(names: false), device(name: "null"),
             Decision(rows: [ok, ok, ok, ok, failed, ok], advice: "dns", notes: []), #line),
            // A name the device still had doesn't clear a DNS server that answers nothing.
            ("the DNS server finds nothing, the name cached", factsJSON(names: false), device(),
             Decision(rows: [ok, ok, ok, ok, failed, ok], advice: "dns", notes: []), #line),
            ("by address but not by name", factsJSON(), device(name: "null"),
             Decision(rows: [ok, ok, ok, ok, failed, ok], advice: "byName", notes: []), #line),
            ("by name but not by address", factsJSON(), device(address: "null"),
             Decision(rows: [ok, ok, ok, ok, ok, ok], advice: nil, notes: []), #line),
            ("neither page", factsJSON(), device(name: "null", address: "null"),
             Decision(rows: [ok, ok, ok, ok, unknown, failed], advice: "noPages", notes: []), #line),
            ("a VPN is on", factsJSON(vpn: true), device(), Decision(rows: [ok, ok, ok, ok, ok, ok], advice: nil, notes: ["vpnOn"]), #line),
            ("the check was cancelled", factsJSON(phone: "cancelled"), device(),
             Decision(rows: [ok, ok, ok, unknown, ok, ok], advice: "unknown", notes: []), #line),
            ("the check is unavailable", factsJSON(phone: "unavailable"), device(),
             Decision(rows: [ok, ok, ok, unknown, ok, ok], advice: "unknown", notes: []), #line),
            ("no advice until all is in", factsJSON(internet: false), device(name: nil),
             Decision(rows: [ok, ok, ok, failed, checking, ok], advice: nil, notes: []), #line),
        ]
        for (name, facts, device, expected, line) in cases {
            XCTAssertEqual(try decide(facts, device, line: line), expected, name, line: line)
        }
    }

    /// A browser may keep a page at an IPv6 address from asking 10.7.0.1 (Chrome's Local Network
    /// Access), so no answer there says nothing. An answer still counts, and what Tether knows itself
    /// is still said.
    func testNoAnswerAtAnIPv6AddressIsUnknown() throws {
        let ok = "ok", failed = "failed", unknown = "unknown", untested = "notTested"
        func silent(skipped: Bool = false) -> String { device(route: "null", ipv6: true, skipped: skipped) }
        let cases: [(String, String, String, Decision, UInt)] = [
            ("answered", factsJSON(), device(ipv6: true), Decision(rows: [ok, ok, ok, ok, ok, ok], advice: nil, notes: []), #line),
            ("no answer", factsJSON(), silent(),
             Decision(rows: [ok, unknown, ok, ok, ok, ok], advice: nil, notes: ["ipv6Route"]), #line),
            ("paused", factsJSON(paused: true), silent(),
             Decision(rows: [ok, unknown, failed, ok, ok, ok], advice: "paused", notes: ["ipv6Route"]), #line),
            ("its old config", factsJSON(stale: "device"), silent(),
             Decision(rows: [ok, unknown, ok, ok, ok, ok], advice: "stale", notes: ["ipv6Route"]), #line),
            // Somebody's old keys say nothing of this device.
            ("somebody's old keys", factsJSON(stale: "server"), silent(),
             Decision(rows: [ok, unknown, ok, ok, ok, ok], advice: nil, notes: ["ipv6Route"]), #line),
            ("the proxy paused", factsJSON(proxyPaused: true), silent(),
             Decision(rows: [ok, unknown, unknown, ok, ok, ok], advice: "unknown", notes: ["proxyPaused", "ipv6Route"]), #line),
            ("another step failing", factsJSON(internet: false), device(route: "null", name: "null", address: "null", ipv6: true),
             Decision(rows: [ok, unknown, ok, failed, unknown, failed], advice: "noInternet", notes: ["ipv6Route"]), #line),
            // The pages' own note already says where to check from.
            ("beside a VPN", factsJSON(vpn: true), device(route: "null", name: nil, address: nil, ipv6: true, skipped: true),
             Decision(rows: [ok, unknown, ok, ok, untested, untested], advice: nil, notes: ["vpnOn", "ipv6VPN"]), #line),
        ]
        for (name, facts, device, expected, line) in cases {
            XCTAssertEqual(try decide(facts, device, line: line), expected, name, line: line)
        }
    }

    /// Nothing read before contact was lost still holds: not its rows, its notes or its advice.
    func testLostContactLeavesOnlyThatStanding() throws {
        let lost = Decision(rows: ["failed", "unknown", "unknown", "unknown", "unknown", "unknown"], advice: "lost", notes: [])
        XCTAssertEqual(try decide("null", "{}", lost: true), lost)
        XCTAssertEqual(try decide(factsJSON(), device(), lost: true), lost)
        XCTAssertEqual(try decide(factsJSON(vpn: true, proxyPaused: true, phone: "running"), device(route: "null"), lost: true), lost)
        XCTAssertEqual(try decide(factsJSON(keptOut: "both", phone: "idle"), "{}", lost: true), lost)
    }

    /// Only an address and a country as Cloudflare writes them are shown.
    func testTheTraceIsReadStrictly() throws {
        let context = try script()
        func read(_ text: String) throws -> String {
            let function = try XCTUnwrap(context.objectForKeyedSubscript("readTrace"))
            let result = try XCTUnwrap(function.call(withArguments: [text]))
            XCTAssertNil(context.exception)
            return result.isNull ? "null" : "\(result.forProperty("ip").toString()!) \(result.forProperty("loc").toString()!)"
        }
        XCTAssertEqual(try read("fl=1\nip=203.0.113.7\nloc=UA\ntls=TLSv1.3\n"), "203.0.113.7 UA")
        XCTAssertEqual(try read("ip=2001:db8::1\nloc=PL\n"), "2001:db8::1 PL")
        XCTAssertEqual(try read("ip=203.0.113.7\nloc=<b>\n"), "203.0.113.7 ")
        XCTAssertEqual(try read("ip=203.0.113.7\nloc=T1\n"), "203.0.113.7 ")
        XCTAssertEqual(try read("ip=203.0.113.7\n"), "203.0.113.7 ")
        for bad in ["", "ip=<img src=x>\nloc=UA", "ip=1.2.3\n", "ip=203.0.113.7 <b>\n", "ip=not:an:address\n", "<html>captive portal</html>", "xip=1.2.3.4"] {
            XCTAssertEqual(try read(bad), "null", bad)
        }
    }

    /// A request from a page at an IPv6 address names that address in its Origin, whichever way it
    /// goes: beside a VPN that would show Cloudflare the iPhone's address from outside it.
    func testAPageAtAnIPv6AddressBesideAVPNLeavesCloudflareAlone() throws {
        let context = try script()
        for (vpn, host, expected) in [(true, "[2001:db8::1]", true), (true, "2001:db8::1", true), (true, "172.20.10.1", false),
                                      (false, "[2001:db8::1]", false), (false, "172.20.10.1", false)] {
            let result = context.evaluateScript("skipsCloudflare({\"vpn\": \(vpn)}, \"\(host)\")")
            XCTAssertNil(context.exception)
            XCTAssertEqual(result?.toBool(), expected, "\(vpn) \(host)")
        }
    }

    func testPagesLeftUntriedAreNotTested() throws {
        let ok = "ok", failed = "failed", untested = "notTested", checking = "checking"
        func skipped(_ route: String) -> String { "{\"skipped\":true,\"route\":\(route)}" }
        let cases: [(String, String, String, Decision, UInt)] = [
            ("all else passing", factsJSON(vpn: true), skipped("\"tunnel\""),
             Decision(rows: [ok, ok, ok, ok, untested, untested], advice: nil, notes: ["vpnOn", "ipv6VPN"]), #line),
            ("the DNS server finds nothing", factsJSON(vpn: true, names: false), skipped("\"tunnel\""),
             Decision(rows: [ok, ok, ok, ok, failed, untested], advice: "dns", notes: ["vpnOn", "ipv6VPN"]), #line),
            ("not connected", factsJSON(vpn: true), skipped("null"),
             Decision(rows: [ok, failed, ok, ok, untested, untested], advice: "notConnected", notes: ["vpnOn", "ipv6VPN"]), #line),
            ("the iPhone still at it", factsJSON(vpn: true, phone: "running"), skipped("\"tunnel\""),
             Decision(rows: [ok, ok, ok, checking, checking, untested], advice: nil, notes: ["vpnOn", "ipv6VPN"]), #line),
        ]
        for (name, facts, device, expected, line) in cases {
            XCTAssertEqual(try decide(facts, device, line: line), expected, name, line: line)
        }
    }

    // MARK: The script's fetches

    /// What the script did on a stand-in for the browser: the addresses it asked for in order, and
    /// what it showed at the end.
    private struct Visit: Decodable {
        var said: [String]
        var requests: [String]
        var rows: [String]
        var advice: [String]
        var notes: [String]
        var seen: String?
        /// How often the page wrote that line, which a screen reader reads each time.
        var seenWrites: Int
        /// The conclusion, each time it came up.
        var passed: [String]
        /// When each request that hung was called off, by the stand-in's clock in ms.
        var calledOff: [String: Int]
    }

    /// Runs the page's script to its end, with the elements of the page itself, a clock that jumps to
    /// the next timer and a `fetch` answered here. `states`: the answers to /check/start and
    /// /check/state in turn, the last one for good, nil for no answer from Tether. `hanging`: the
    /// addresses that answer nothing until the script gives up on them. `late`: how many ms the others
    /// take, at once without.
    private func visit(at host: String = "172.20.10.1", _ states: [String?], route: String? = "tunnel", routeGoes: Bool = false, thenRoute: String? = nil, duringLastRoute: String? = nil, hanging: [String] = [], late: [String: Int] = [:],
                       refused: [String] = [], file: StaticString = #filePath, line: UInt = #line) throws -> Visit {
        let code = try XCTUnwrap(code(in: response(.page)))
        let page = body(response(.check(code: code)))
        func all(_ pattern: String) throws -> [[String]] {
            try NSRegularExpression(pattern: pattern).matches(in: page, range: NSRange(page.startIndex..., in: page)).map { match in
                (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: page).map { String(page[$0]) } }
            }
        }
        func json(_ value: Any) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed), as: UTF8.self)
        }
        let words = try all(#"<span data-state="(\w+)">([^<]*)</span>"#)
        let browser = """
        var requests = [], timers = [], clock = 0, ids = 0;
        Date.now = function () { return clock; };
        function setTimeout(fn, ms) { timers.push({ id: ++ids, at: clock + ms, fn: fn }); return ids; }
        function clearTimeout(id) { timers = timers.filter(function (t) { return t.id !== id; }); }
        function tick() {
          if (!timers.length) return false;
          timers.sort(function (a, b) { return a.at - b.at || a.id - b.id; });
          var timer = timers.shift();
          clock = timer.at;
          timer.fn();
          return true;
        }
        function AbortController() { this.signal = {}; var signal = this.signal; this.abort = function () { if (signal.abort) signal.abort(); }; }
        function TextDecoder() { this.decode = function (bytes) { return bytes ? String.fromCharCode.apply(null, bytes) : ""; }; }
        var states = \(try json(states.map { $0 as Any? ?? NSNull() })), route = \(try json(route as Any? ?? NSNull()));
        var hanging = \(try json(hanging)), late = \(try json(late)), refused = \(try json(refused)), calledOff = {};
        function fetch(url, options) {
          var path = url.split("?")[0], text = "ip=203.0.113.7\\nloc=DE\\n";
          requests.push(path);
          if (hanging.indexOf(path) >= 0) {
            return new Promise(function (resolve, reject) {
              options.signal.abort = function () { calledOff[path] = clock; reject(new Error("called off")); };
            });
          }
          if (path.indexOf("/check/") === 0) text = states.length > 1 ? states.shift() : states[0];
          if (path === "http://10.7.0.1/") {
            text = route;
            if (\(routeGoes)) route = null;
            route = \(try json(thenRoute as Any? ?? NSNull())) || route;
            var then = \(try json(duringLastRoute as Any? ?? NSNull()));
            if (then && requests.filter(function (r) { return r === path; }).length > 1) {
              states = [then];
              late[path] = 3000;
            }
          }
          if (text === null) return Promise.reject(new Error("refused"));
          var bytes = Array.from(text, function (c) { return c.charCodeAt(0); }), sent = false;
          function read() { var done = sent; sent = true; return Promise.resolve(done ? { done: true } : { done: false, value: bytes }); }
          var response = { status: 200, body: { getReader: function () { return { read: read }; } } };
          if (refused.indexOf(path) >= 0) {
            response.status = 503;
            options.signal.abort = function () { calledOff[path] = clock; };
          }
          if (!late[path]) return Promise.resolve(response);
          return new Promise(function (resolve, reject) {
            options.signal.abort = function () { calledOff[path] = clock; reject(new Error("called off")); };
            setTimeout(function () { options.signal.abort = null; resolve(response); }, late[path]);
          });
        }
        function element(data) {
          var text = "", children = [];
          return {
            dataset: data || {}, hidden: true,
            get textContent() { return text + children.map(function (c) { return typeof c === "string" ? c : c.textContent; }).join(""); },
            set textContent(value) { text = String(value); children = []; },
            append: function () { children.push.apply(children, arguments); },
          };
        }
        var advice = \(try json(try all(#"data-advice="(\w+)""#).map { $0[0] })).map(function (id) { return element({ advice: id }); });
        var notes = \(try json(try all(#"data-note="(\w+)""#).map { $0[0] })).map(function (id) { return element({ note: id }); });
        var words = \(try json(Dictionary(uniqueKeysWithValues: words.map { ($0[0], $0[1]) })));
        var parts = { ".rows": element(), "#seen": element(), "#seen-at": element(), "#passed": element(), "#passed-at": element() };
        // The time of day as the stand-in's clock, in the language asked for.
        Date.prototype.toLocaleTimeString = function (language) { return language + "@" + clock; };
        var passed = [];
        (function (line) {
          var hidden = true;
          Object.defineProperty(line, "hidden", { get: function () { return hidden; }, set: function (value) {
            if (hidden && !value) passed.push(parts["#passed-at"].textContent);
            hidden = value;
          } });
        })(parts["#passed"]);
        var seenWrites = 0;
        (function (at) {
          var written = Object.getOwnPropertyDescriptor(at, "textContent");
          Object.defineProperty(at, "textContent", { get: written.get, set: function (value) { seenWrites++; written.set(value); } });
        })(parts["#seen-at"]);
        var said = []; // each change of a row once the list shows, which a screen reader reads
        for (var i = 1; i <= 6; i++) (function (i, row) {
          var written = Object.getOwnPropertyDescriptor(row, "textContent");
          Object.defineProperty(row, "textContent", { get: written.get, set: function (value) {
            if (!parts[".rows"].hidden) said.push(i + " " + value);
            written.set(value);
          } });
          parts['[data-row="' + i + '"]'] = row;
        })(i, element());
        for (var state in words) { parts['[data-state="' + state + '"]'] = element(); parts['[data-state="' + state + '"]'].textContent = words[state]; }
        var main = element({ run: "ab" });
        main.querySelector = function (selector) { return parts[selector] || null; };
        main.querySelectorAll = function (selector) { return selector === "[data-advice]" ? advice : notes; };
        var location = { hostname: "\(host)" };
        var document = { documentElement: { lang: "en" }, createElement: function () { return element(); }, querySelector: function () { return main; } };
        """
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(browser)
        XCTAssertNil(context.exception, "the stand-in", file: file, line: line)
        context.evaluateScript(ConnectionCheckPage.script)
        var ticks = 0
        while context.evaluateScript("tick()").toBool(), ticks < 1000 { ticks += 1 }
        XCTAssertNil(context.exception, file: file, line: line)
        XCTAssertLessThan(ticks, 1000, "it never stops", file: file, line: line)
        let result = context.evaluateScript("""
        JSON.stringify({ requests: requests,
          rows: [1, 2, 3, 4, 5, 6].map(function (i) { return parts['[data-row="' + i + '"]'].dataset.is || ""; }),
          advice: advice.filter(function (p) { return !p.hidden; }).map(function (p) { return p.dataset.advice; }),
          notes: notes.filter(function (p) { return !p.hidden; }).map(function (p) { return p.dataset.note; }),
          seen: parts["#seen"].hidden ? null : parts["#seen-at"].textContent, seenWrites: seenWrites, calledOff: calledOff, said: said, passed: passed })
        """)
        return try JSONDecoder().decode(Visit.self, from: Data(try XCTUnwrap(result?.toString(), file: file, line: line).utf8))
    }

    private let read = "/check/state", begun = "/check/start"
    private let route = "http://10.7.0.1/", byName = "https://www.cloudflare.com/cdn-cgi/trace", byAddress = "https://1.1.1.1/cdn-cgi/trace"

    func testTheScriptStartsOnceAndThenOnlyReads() throws {
        let running = factsJSON(phone: "running")
        let seen = try visit([factsJSON(phone: "idle"), running, running, running, factsJSON()])
        XCTAssertEqual(seen.seenWrites, 1, "not with every read")
        XCTAssertEqual(seen.requests, [read, route, byName, byAddress, begun, read, read, read, route, read])
        XCTAssertEqual(seen.rows, ["ok", "ok", "ok", "ok", "ok", "ok"])
        XCTAssertEqual(seen.seen, "203.0.113.7 (Germany)")
        // Still waiting its turn, so asked again.
        let idle = factsJSON(phone: "idle")
        let waited = try visit([idle, idle, idle, factsJSON()])
        XCTAssertEqual(waited.requests, [read, route, byName, byAddress, begun, begun, begun, route, read])
    }

    func testKeptOutTheScriptLoadsNothing() throws {
        for keptOut in ["vpn", "total", "both"] {
            let seen = try visit([factsJSON(keptOut: keptOut, phone: "idle")])
            XCTAssertEqual(seen.requests, [read], keptOut)
            XCTAssertEqual(seen.rows, ["ok", "notTested", "failed", "notTested", "notTested", "notTested"], keptOut)
            XCTAssertNil(seen.seen, keptOut)
        }
    }

    /// The VPN goes, or the limit is reached, while the check runs.
    func testKeptOutPartWayTheScriptStopsAskingAndShowsIt() throws {
        let out = factsJSON(keptOut: "total", phone: "cancelled")
        let starting = try visit([factsJSON(phone: "idle"), out])
        XCTAssertEqual(starting.requests, [read, route, byName, byAddress, begun])
        // Only at the last read, after the start already had its result.
        let last = try visit([factsJSON(phone: "idle"), factsJSON(), out])
        XCTAssertEqual(last.requests, [read, route, byName, byAddress, begun, read])
        for seen in [starting, last] {
            XCTAssertEqual(seen.rows, ["ok", "notTested", "failed", "notTested", "notTested", "notTested"])
            XCTAssertEqual(seen.advice, ["total"])
            XCTAssertNil(seen.seen, "what loaded before says nothing now")
        }
    }

    func testAfterThreeFailuresTheScriptSaysItLostContact() throws {
        let never = try visit([nil])
        XCTAssertEqual(never.requests, [read, read, read])
        XCTAssertEqual(never.advice, ["lost"])
        let later = try visit([factsJSON(phone: "idle"), factsJSON(phone: "running"), nil])
        XCTAssertEqual(later.requests, [read, route, byName, byAddress, begun, read, read, read])
        let lostRows = ["failed", "unknown", "unknown", "unknown", "unknown", "unknown"]
        XCTAssertEqual(later.rows, lostRows)
        XCTAssertEqual(later.advice, ["lost"])
        // After all six worked, with a note and an address showing.
        let green = try visit([factsJSON(phone: "idle"), factsJSON(vpn: true), nil])
        XCTAssertEqual(green.rows, lostRows)
        XCTAssertEqual(green.notes, [])
        XCTAssertNil(green.seen, "the address was read before")
        XCTAssertEqual(green.passed, [])
        // One or two misses are no loss.
        let missed = try visit([factsJSON(phone: "idle"), factsJSON(phone: "running"), nil, nil, factsJSON()])
        XCTAssertEqual(missed.rows, ["ok", "ok", "ok", "ok", "ok", "ok"])
        XCTAssertEqual(missed.advice, [])
    }

    /// Kept out while the pages are still asked: what's on its way would go around Tether.
    func testKeptOutTheScriptCallsOffWhatItStillLoads() throws {
        let idle = factsJSON(phone: "idle"), out = factsJSON(keptOut: "vpn", phone: "cancelled")
        // While the iPhone's part runs, and after it ended.
        for states in [[idle, factsJSON(phone: "running"), out], [idle, factsJSON(), factsJSON(), out]] {
            let seen = try visit(states, hanging: [byName, byAddress])
            XCTAssertEqual(Set(seen.calledOff.keys), [byName, byAddress], "\(states.count)")
            XCTAssertTrue(seen.calledOff.values.allSatisfy { $0 < 4000 }, "before their own 8 s: \(seen.calledOff)")
            XCTAssertEqual(seen.rows, ["ok", "notTested", "failed", "notTested", "notTested", "notTested"])
            XCTAssertEqual(seen.advice, ["vpn"])
            XCTAssertEqual(seen.requests.last, read, "nothing is asked after")
        }
    }

    func testLosingContactTheScriptCallsOffWhatItStillLoads() throws {
        let idle = factsJSON(phone: "idle")
        for phone in ["done", "running"] {
            let seen = try visit([idle, factsJSON(phone: phone), nil], hanging: [byName, byAddress])
            XCTAssertEqual(Set(seen.calledOff.keys), [byName, byAddress], phone)
            XCTAssertTrue(seen.calledOff.values.allSatisfy { $0 < 8000 }, "\(phone): \(seen.calledOff)")
            XCTAssertEqual(seen.rows, ["failed", "unknown", "unknown", "unknown", "unknown", "unknown"], "\(phone): what was called off didn't fail")
            XCTAssertEqual(seen.advice, ["lost"], phone)
        }
    }

    /// With the iPhone's part done, a page that hangs is still given its time.
    func testAPageThatHangsIsWaitedForAndFails() throws {
        let seen = try visit([factsJSON(phone: "idle"), factsJSON()], hanging: [byName])
        XCTAssertEqual(seen.calledOff, [byName: 8000])
        XCTAssertEqual(seen.rows, ["ok", "ok", "ok", "ok", "failed", "ok"])
        XCTAssertEqual(seen.advice, ["byName"])
        XCTAssertGreaterThan(seen.requests.filter { $0 == read }.count, 10, "asked all along")
    }

    /// An answer other than a 200 isn't read, so its body mustn't go on loading after.
    func testARefusedPageIsCalledOffAtOnce() throws {
        let seen = try visit([factsJSON(phone: "idle"), factsJSON()], refused: [byName])
        XCTAssertEqual(seen.calledOff, [byName: 0])
        XCTAssertEqual(seen.rows, ["ok", "ok", "ok", "ok", "failed", "ok"])
    }

    func testNoAnswerFromTethersAddressFailsAtTheIPv4AddressAlone() throws {
        let states = [factsJSON(phone: "idle"), factsJSON()]
        let v4 = try visit(states, route: nil)
        XCTAssertEqual(v4.rows[1], "failed")
        XCTAssertEqual(v4.notes, ["around"])
        XCTAssertEqual(v4.advice, ["notConnected"])
        let v6 = try visit(at: "[2001:db8::1]", states, route: nil)
        XCTAssertEqual(v6.rows, ["ok", "unknown", "ok", "ok", "ok", "ok"])
        XCTAssertEqual(v6.notes, ["ipv6Route"])
        XCTAssertEqual(v6.advice, [])
        XCTAssertEqual(try visit(at: "[2001:db8::1]", states).rows[1], "ok")
    }

    func testBesideAVPNAnIPv6PageAsksCloudflareNothing() throws {
        let states = [factsJSON(vpn: true, phone: "idle"), factsJSON(vpn: true)]
        let seen = try visit(at: "[2001:db8::1]", states)
        // The device's own fetch is still out when the start answers, so the state is read once more.
        XCTAssertEqual(seen.requests, [read, route, begun, read, read])
        XCTAssertEqual(seen.rows, ["ok", "ok", "ok", "ok", "notTested", "notTested"])
        XCTAssertEqual(seen.notes, ["vpnOn", "ipv6VPN"])
        XCTAssertNil(seen.seen)
        // Either alone tells Cloudflare nothing new.
        for (host, states) in [("172.20.10.1", states), ("[2001:db8::1]", [factsJSON(phone: "idle"), factsJSON()])] {
            let seen = try visit(at: host, states)
            XCTAssertEqual(seen.requests, [read, route, byName, byAddress, begun, read, route, read], host)
            XCTAssertEqual(seen.rows[5], "ok", host)
        }
    }

    /// A VPN comes on while an IPv6 page's requests to Cloudflare are on their way: they're called
    /// off, and the one to Tether's own address isn't.
    func testAVPNPartWayCallsOffWhatAnIPv6PageStillAsksCloudflare() throws {
        let idle = factsJSON(phone: "idle"), running = factsJSON(phone: "running")
        for loaded in [[], [byName], [byAddress]] {
            let hanging = [byName, byAddress].filter { !loaded.contains($0) }
            let states = [idle, running, factsJSON(vpn: true, phone: "running"), factsJSON(vpn: true)]
            let seen = try visit(at: "[2001:db8::1]", states, hanging: hanging, late: [route: 3000])
            XCTAssertEqual(Set(seen.calledOff.keys), Set(hanging), "\(loaded)")
            XCTAssertTrue(seen.calledOff.values.allSatisfy { $0 < 3000 }, "as soon as it's read: \(seen.calledOff)")
            XCTAssertEqual(seen.rows, ["ok", "ok", "ok", "ok", "notTested", "notTested"], "\(loaded)")
            XCTAssertEqual(seen.notes, ["vpnOn", "ipv6VPN"])
            XCTAssertEqual(seen.advice, [])
            XCTAssertNil(seen.seen, "what loaded before says nothing now")
        }
        // At the IPv4 address they go on.
        let v4 = try visit([idle, running, factsJSON(vpn: true)], late: [byName: 2000, byAddress: 2000])
        XCTAssertEqual(v4.calledOff, [:])
        XCTAssertEqual(v4.rows, ["ok", "ok", "ok", "ok", "ok", "ok"])
        XCTAssertEqual(v4.seen, "203.0.113.7 (Germany)")
    }

    /// Also when both had loaded, and the VPN shows only at the last read.
    func testAVPNAfterAnIPv6PageLoadedTakesBackWhatItMeasured() throws {
        let seen = try visit(at: "[2001:db8::1]", [factsJSON(phone: "idle"), factsJSON(), factsJSON(vpn: true)])
        XCTAssertEqual(seen.rows, ["ok", "ok", "ok", "ok", "notTested", "notTested"])
        XCTAssertEqual(seen.notes, ["vpnOn", "ipv6VPN"])
        XCTAssertNil(seen.seen)
    }

    /// The VPN goes again: what it kept from being asked isn't asked in this run, as the VPN may be
    /// back before the next read.
    func testAVPNThatGoesAgainLeavesCloudflareUnasked() throws {
        let idle = factsJSON(phone: "idle"), running = factsJSON(phone: "running")
        for states in [[idle, running, factsJSON(vpn: true, phone: "running"), factsJSON(phone: "cancelled")],
                       [factsJSON(vpn: true, phone: "idle"), factsJSON(vpn: true, phone: "running"), factsJSON(phone: "cancelled")]] {
            let seen = try visit(at: "[2001:db8::1]", states, hanging: [byName, byAddress], late: [route: 3000])
            XCTAssertLessThanOrEqual(seen.requests.filter { $0 == byName || $0 == byAddress }.count, 2)
            XCTAssertTrue(seen.calledOff.values.allSatisfy { $0 < 3000 }, "\(seen.calledOff)")
            XCTAssertEqual(seen.rows, ["ok", "ok", "ok", "unknown", "notTested", "notTested"])
            XCTAssertEqual(seen.notes, ["ipv6VPN"])
            XCTAssertEqual(seen.advice, ["unknown"])
            XCTAssertNil(seen.seen)
        }
    }

    /// Kept out after that, the request to Tether's own address is called off too.
    func testKeptOutAfterAVPNPartWayTheRestIsCalledOff() throws {
        let seen = try visit(at: "[2001:db8::1]", [factsJSON(phone: "idle"), factsJSON(vpn: true, phone: "running"),
                                                   factsJSON(keptOut: "vpn", phone: "cancelled")], hanging: [route, byName, byAddress])
        XCTAssertEqual(Set(seen.calledOff.keys), [route, byName, byAddress])
        XCTAssertTrue(seen.calledOff.values.allSatisfy { $0 < 4000 }, "\(seen.calledOff)")
        XCTAssertEqual(seen.rows, ["ok", "notTested", "failed", "notTested", "notTested", "notTested"])
        XCTAssertEqual(seen.advice, ["vpn"])
    }

    // MARK: The conclusion

    /// All six work: said once, with the time the last read came in.
    func testAllPassingTheScriptSaysSoOnceWithTheTime() throws {
        let idle = factsJSON(phone: "idle")
        let quick = try visit([idle, factsJSON()])
        XCTAssertEqual(quick.passed, ["en@500"])
        // Each read takes 3 s: all six work at 6.5 s, and the time said is the last read's.
        let slow = try visit([idle, factsJSON()], late: [read: 3000])
        XCTAssertEqual(slow.requests, [read, route, byName, byAddress, begun, read, route, read])
        XCTAssertEqual(slow.passed, ["en@9500"])
        // A VPN on the iPhone takes nothing from it.
        XCTAssertEqual(try visit([factsJSON(vpn: true, phone: "idle"), factsJSON(vpn: true)]).passed, ["en@500"])
    }

    /// Paused after the route answered: that answer no longer holds, and what loaded went through Tether.
    func testAPausePartWayTakesBackTheRouteItCloses() throws {
        let idle = factsJSON(phone: "idle"), done = factsJSON()
        let proxy = try visit([idle, done, factsJSON(proxyPaused: true)], route: "proxy")
        XCTAssertEqual(proxy.rows, ["ok", "failed", "failed", "ok", "ok", "ok"])
        XCTAssertEqual(proxy.advice, ["proxyPaused"])
        XCTAssertEqual(proxy.notes, ["tunnel"], "not that pages go around Tether")
        XCTAssertEqual(proxy.passed, [])
        let device = try visit([idle, done, factsJSON(paused: true)])
        XCTAssertEqual(device.rows, ["ok", "failed", "failed", "ok", "ok", "ok"])
        XCTAssertEqual(device.advice, ["paused"])
        XCTAssertEqual(device.notes, [])
        XCTAssertEqual(device.passed, [])
        // At an IPv6 address too, where no answer alone would say nothing.
        XCTAssertEqual(try visit(at: "2001:db8::1", [idle, done, factsJSON(proxyPaused: true)], route: "proxy").rows[1], "failed")
        // The answer was still on its way when the pause came.
        for (name, route, paused, advice) in [("the device", "tunnel", factsJSON(paused: true), "paused"),
                                              ("the proxy", "proxy", factsJSON(proxyPaused: true), "proxyPaused")] {
            let late = try visit([idle, done, paused], route: route, late: [self.route: 3000])
            XCTAssertEqual(late.rows, ["ok", "failed", "failed", "ok", "ok", "ok"], name)
            XCTAssertEqual(late.advice, [advice], name)
            XCTAssertEqual(late.passed, [], name)
        }
        // Resumed by the time it came: it holds.
        XCTAssertEqual(try visit([idle, factsJSON(paused: true), done], late: [route: 3000]).passed.count, 1)
        // The proxy paused takes nothing from a tunnel, nor does a pause that was there when it answered.
        XCTAssertEqual(try visit([idle, done, factsJSON(proxyPaused: true)]).passed.count, 1)
        XCTAssertEqual(try visit([factsJSON(paused: true, phone: "idle"), factsJSON(paused: true)]).passed.count, 1)
    }

    /// The proxy turned off or the device removed part way, which no state read tells.
    func testTheRouteIsAskedOnceMoreBeforeTheConclusion() throws {
        let idle = factsJSON(phone: "idle"), done = factsJSON()
        let passing = try visit([idle, done])
        XCTAssertEqual(passing.requests, [read, route, byName, byAddress, begun, read, route, read])
        XCTAssertEqual(passing.passed.count, 1)
        for kind in ["proxy", "tunnel"] {
            let gone = try visit([idle, done], route: kind, routeGoes: true)
            XCTAssertEqual(gone.rows, ["ok", "failed", "ok", "ok", "ok", "ok"], kind)
            XCTAssertEqual(gone.advice, ["notConnected"], kind)
            XCTAssertEqual(gone.notes, [], "\(kind): what loaded went through Tether")
            XCTAssertEqual(gone.passed, [], kind)
        }
        // The state is read again then, for what closed it.
        let blocked = try visit([idle, done, done, factsJSON(keptOut: "vpn", phone: "cancelled")], routeGoes: true)
        XCTAssertEqual(blocked.advice, ["vpn"])
        XCTAssertEqual(blocked.passed, [])
        // Each rule that comes on while the route's second answer is on its way: the state is read after it.
        for (advice, facts) in [("paused", factsJSON(paused: true)), ("vpn", factsJSON(keptOut: "vpn", phone: "cancelled")),
                                ("total", factsJSON(keptOut: "total", phone: "cancelled"))] {
            let late = try visit([idle, done], duringLastRoute: facts)
            XCTAssertEqual(late.requests.last, read, advice)
            XCTAssertEqual(late.advice, [advice])
            XCTAssertEqual(late.passed, [], advice)
        }
        // The proxy turned off, and the proxy file falls back to the tunnel: its pause counts then.
        let fellBack = try visit([idle, done], route: "proxy", thenRoute: "tunnel", duringLastRoute: factsJSON(paused: true))
        XCTAssertEqual(fellBack.advice, ["paused"])
        XCTAssertEqual(fellBack.passed, [])
        XCTAssertEqual(try visit([idle, done], route: "proxy", thenRoute: "tunnel").passed.count, 1)
        // Nothing to conclude, nothing to ask again.
        XCTAssertEqual(try visit([idle, factsJSON(internet: false)]).requests.filter { $0 == route }.count, 1)
    }

    func testTheScriptConcludesNothingUnlessAllSixWork() throws {
        let idle = factsJSON(phone: "idle"), done = factsJSON()
        for (name, states) in [
            ("lost at the last read", [idle, done, nil]),
            ("kept out at the last read", [idle, done, factsJSON(keptOut: "total", phone: "cancelled")]),
            ("cancelled at the last read", [idle, done, factsJSON(phone: "cancelled")]),
            ("the iPhone has no internet", [idle, factsJSON(internet: false)]),
            ("the iPhone never done", [idle, factsJSON(phone: "running")]),
        ] {
            XCTAssertEqual(try visit(states).passed, [], name)
        }
        XCTAssertEqual(try visit([idle, done], route: nil).passed, [], "no answer from Tether's address")
        // Nothing to advise, but not all tried.
        let untried = try visit(at: "[2001:db8::1]", [factsJSON(vpn: true, phone: "idle"), factsJSON(vpn: true)])
        XCTAssertEqual(untried.advice, [])
        XCTAssertEqual(untried.passed, [])
    }

    // MARK: The PAC

    /// 10.7.0.1 is where Tether answers a device's tunnel or proxy: by the proxy first, and with that
    /// one off, as a browser that kept the PAC may find it, by the tunnel, which is "direct" here.
    /// Without a tunnel nothing answers there.
    func testThePACSendsTethersAddressToTheProxyThenDirect() throws {
        for localNetworks in [false, true] {
            let pac = ConfigPage.pac(proxy: "172.20.10.1", localNetworks: localNetworks, own: hosts)
            let context = try XCTUnwrap(JSContext())
            context.evaluateScript(String(decoding: pac.body, as: UTF8.self))
            let find = try XCTUnwrap(context.objectForKeyedSubscript("FindProxyForURL"))
            for host in ["10.7.0.1", "::ffff:10.7.0.1"] {
                XCTAssertEqual(find.call(withArguments: ["http://\(host)/", host]).toString(), "PROXY 172.20.10.1:\(ProxyAddress.port); DIRECT", host)
            }
        }
    }
}
