import XCTest
@testable import TetherCore

/// What the config page answers, from what the session tells it about this request. Saving the
/// device is the session's: a download comes back as a decision for it.
final class ConfigPageHandlerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let ready: WireGuardSetup.Ready = {
        var setup = WireGuardSetup.new()
        setup.prepareReady()
        return setup.ready!
    }()
    private let config = "[Interface]\nPrivateKey = x\n"

    private func inputs(letIn: Bool = true, onScreen: Bool = true, noReady: Bool = false,
                        host: String? = "172.20.10.1", config: String? = nil, stale: [StaleConfig] = [],
                        live: [String] = [], hosts: [String] = ["172.20.10.1", "2001:db8::1"],
                        localNetworks: Bool = false, at: Date? = nil) -> ConfigPageHandler.Inputs {
        ConfigPageHandler.Inputs(letIn: letIn, onScreen: onScreen, ready: noReady ? nil : ready, host: host,
                                 config: config ?? self.config, stale: stale, hosts: hosts, now: at ?? start,
                                 live: live, localNetworks: localNetworks)
    }

    /// The PAC (#346) holds no key, only where the proxy is, so it's answered whatever the add window
    /// and the screen: a Mac or a Windows PC fetches it again by itself at each network change. It
    /// names the proxy on the address the request came in on, IPv4 or IPv6, and sends the iPhone's own
    /// addresses direct.
    func testThePACNamesTheProxyWhereTheRequestCameIn() {
        let handler = ConfigPageHandler()
        let own = ["172.20.10.1", "2001:db8::1"]
        for (letIn, onScreen) in [(false, false), (true, true), (true, false)] {
            let page = inputs(letIn: letIn, onScreen: onScreen)
            XCTAssertEqual(handler.answer(.pac, from: "172.20.10.3", page), .answer(ConfigPage.pac(proxy: "172.20.10.1", own: own)))
            XCTAssertEqual(handler.answer(.pacHead, from: "172.20.10.3", page), .answer(ConfigPage.pac(proxy: "172.20.10.1", own: own).forHead))
            XCTAssertEqual(handler.answer(.pac, from: "2001:db8::5", page), .answer(ConfigPage.pac(proxy: "2001:db8::1", own: own)))
            XCTAssertEqual(handler.answer(.pac, from: "fe80::5%bridge100", page), .answer(ConfigPage.pac(proxy: "2001:db8::1", own: own)))
        }
        XCTAssertEqual(handler.answer(.pac, from: "172.20.10.3", inputs(localNetworks: true)),
                       .answer(ConfigPage.pac(proxy: "172.20.10.1", localNetworks: true, own: own)))
        XCTAssertEqual(handler.answer(.pac, from: "fe80::5%bridge100", inputs(hosts: ["172.20.10.1"])),
                       .answer(ConfigPage.pac(proxy: nil, own: ["172.20.10.1"])), "no proxy of its family to name")
    }

    /// Whether the proxy is on isn't an input: the PAC names it, with nothing after it, on or off. A
    /// device goes through it or nowhere, so a pause or a limit holds (with DIRECT after it, Safari goes
    /// round a paused proxy), and a file a browser keeps is right once the proxy is on again.
    func testThePACNamesTheProxyWhateverItsSwitch() throws {
        let handler = ConfigPageHandler()
        guard case let .answer(response) = handler.answer(.pac, from: "172.20.10.3", inputs()) else { return XCTFail("not an answer") }
        let script = String(decoding: response.body, as: UTF8.self)
        XCTAssertTrue(script.contains("PROXY 172.20.10.1:\(ProxyAddress.port)\";"))
        XCTAssertFalse(script.contains("; DIRECT"), "nothing to go to round the proxy")
    }

    func testThePageSaysWhatsMissing() {
        let handler = ConfigPageHandler()
        let cases: [(ConfigPageHandler.Inputs, ConfigPage.State, UInt)] = [
            (inputs(letIn: false), .openAddDevice, #line), // Add a device closed more than 10 minutes ago
            (inputs(letIn: false, onScreen: false), .openAddDevice, #line), // that comes first
            (inputs(onScreen: false), .openTether, #line),
            (inputs(noReady: true), .noConfig, #line),
            (inputs(), .ready, #line),
        ]
        for (inputs, state, line) in cases {
            XCTAssertEqual(handler.answer(.page, from: "172.20.10.3", inputs), .answer(ConfigPage.page(state, tunnel: .notConnected)), line: line)
            XCTAssertEqual(handler.answer(.pageHead, from: "172.20.10.3", inputs), .answer(ConfigPage.page(state, tunnel: .notConnected).forHead), line: line)
        }
    }

    func testADownloadIsTheSessionsToSave() {
        let handler = ConfigPageHandler()
        XCTAssertEqual(handler.answer(.config, from: "172.20.10.3", inputs()), .download(ready, host: "172.20.10.1", config: config))
    }

    func testNoDownloadWithoutEverythingItNeeds() {
        let handler = ConfigPageHandler()
        let cases: [(ConfigPageHandler.Inputs, ConfigPage.State, UInt)] = [
            (inputs(letIn: false), .openAddDevice, #line),
            (inputs(onScreen: false), .openTether, #line),
            (inputs(noReady: true), .noConfig, #line),
            // An IPv6-only carrier before a device joined: there's no address to point a config at.
            (inputs(host: nil), .ready, #line),
        ]
        for (inputs, state, line) in cases {
            XCTAssertEqual(handler.answer(.config, from: "172.20.10.3", inputs), .answer(ConfigPage.page(state, tunnel: .notConnected, status: .notFound)), line: line)
        }
    }

    /// A HEAD says what a download would be and adds nothing.
    func testAHeadForTheConfigAddsNothing() {
        let handler = ConfigPageHandler()
        XCTAssertEqual(handler.answer(.configHead, from: "172.20.10.3", inputs()),
                       .answer(ConfigPage.config(config, fileName: WireGuardSetup.fileName(for: "")).forHead))
        XCTAssertEqual(handler.answer(.configHead, from: "172.20.10.3", inputs(onScreen: false)),
                       .answer(ConfigPage.page(.openTether, tunnel: .notConnected, status: .notFound).forHead))
    }

    /// A browser or download manager that fetches twice mustn't list a second device.
    func testTheSameClientAgainRightAwayGetsTheSameConfig() {
        var handler = ConfigPageHandler()
        let saved = ConfigPage.config(config, fileName: "Tether-Device.conf")
        handler.downloaded(saved, by: "172.20.10.3", host: "172.20.10.1", at: start)
        XCTAssertEqual(handler.answer(.config, from: "172.20.10.3", inputs(at: start.addingTimeInterval(ConfigPageHandler.repeatWithin - 1))), .answer(saved))
        XCTAssertEqual(handler.answer(.configHead, from: "172.20.10.3", inputs(at: start.addingTimeInterval(ConfigPageHandler.repeatWithin - 1))), .answer(saved.forHead))
        // Not once the window has closed or Tether left the screen: no key goes out then (#160).
        XCTAssertEqual(handler.answer(.config, from: "172.20.10.3", inputs(letIn: false, at: start.addingTimeInterval(1))),
                       .answer(ConfigPage.page(.openAddDevice, tunnel: .notConnected, status: .notFound)))
        XCTAssertEqual(handler.answer(.config, from: "172.20.10.3", inputs(onScreen: false, at: start.addingTimeInterval(1))),
                       .answer(ConfigPage.page(.openTether, tunnel: .notConnected, status: .notFound)))
        // Another device, or a few seconds later (a second computer behind a travel router), is a new download.
        XCTAssertLessThanOrEqual(ConfigPageHandler.repeatWithin, 5)
        XCTAssertEqual(handler.answer(.config, from: "172.20.10.4", inputs(at: start.addingTimeInterval(1))),
                       .download(ready, host: "172.20.10.1", config: config))
        XCTAssertEqual(handler.answer(.config, from: "172.20.10.3", inputs(at: start.addingTimeInterval(ConfigPageHandler.repeatWithin))),
                       .download(ready, host: "172.20.10.1", config: config))
    }

    /// A repeat only while the config would point at the same place: once the iPhone's name stops being
    /// answered (taken by another device), a download right after one with the name gets the address.
    func testARepeatPointsWhereADownloadWouldNow() {
        var handler = ConfigPageHandler()
        let named = ConfigPage.config(config, fileName: "Tether-Device.conf")
        handler.downloaded(named, by: "2001:db8::3", host: "tether-ecba.local", at: start)
        XCTAssertEqual(handler.answer(.config, from: "2001:db8::3", inputs(host: "tether-ecba.local", at: start.addingTimeInterval(1))), .answer(named))
        XCTAssertEqual(handler.answer(.config, from: "2001:db8::3", inputs(host: "2001:db8::1", at: start.addingTimeInterval(1))),
                       .download(ready, host: "2001:db8::1", config: config))
        XCTAssertEqual(handler.answer(.configHead, from: "2001:db8::3", inputs(host: "2001:db8::1", at: start.addingTimeInterval(1))),
                       .answer(ConfigPage.config(config, fileName: WireGuardSetup.fileName(for: "")).forHead))
    }

    /// The hotspot going, a reset or a removal: that config mustn't be handed out again.
    func testAForgottenDownloadIsntRepeated() {
        var handler = ConfigPageHandler()
        handler.downloaded(ConfigPage.config(config, fileName: "Tether-Device.conf"), by: "172.20.10.3", host: "172.20.10.1", at: start)
        handler.forget()
        XCTAssertEqual(handler.answer(.config, from: "172.20.10.3", inputs(at: start.addingTimeInterval(1))),
                       .download(ready, host: "172.20.10.1", config: config))
    }

    func testRequestsItDoesntServe() {
        let handler = ConfigPageHandler()
        XCTAssertEqual(handler.answer(.notFound, from: "x", inputs()), .answer(ConfigPage.notFound))
        XCTAssertEqual(handler.answer(.notGet, from: "x", inputs()), .answer(ConfigPage.notGet))
        XCTAssertEqual(handler.answer(.malformed, from: "x", inputs()), .answer(ConfigPage.malformed))
    }

    // MARK: A config that no longer works (#63)

    /// A device whose config no longer works can't send through its tunnel, so it opens the page
    /// from the address it knocks from. The page says so for a minute after its last knock, like the
    /// main screen, and only to that device: another one's tunnel may work.
    func testTheDeviceWhoseConfigNoLongerWorksIsToldSo() {
        let handler = ConfigPageHandler()
        let knock = StaleConfig(kind: .device, at: start, from: "172.20.10.3:51820")
        let cases: [(client: String, at: Date, said: ConfigPage.Stale?, line: UInt)] = [
            ("172.20.10.3", start, .thisDevice, #line),
            ("172.20.10.3", start.addingTimeInterval(StaleConfig.shownFor - 1), .thisDevice, #line),
            ("172.20.10.3", start.addingTimeInterval(StaleConfig.shownFor), nil, #line), // it stopped trying
            ("172.20.10.4", start, nil, #line),
        ]
        for c in cases {
            XCTAssertEqual(handler.answer(.page, from: c.client, inputs(stale: [knock], at: c.at)),
                           .answer(ConfigPage.page(.ready, stale: c.said, tunnel: .notConnected)), line: c.line)
        }
        XCTAssertEqual(handler.answer(.page, from: "172.20.10.3", inputs(stale: [StaleConfig(kind: .device, at: start)])),
                       .answer(ConfigPage.page(.ready, tunnel: .notConnected)), "a knock that says nowhere is no device's")
        let v6 = StaleConfig(kind: .device, at: start, from: "[2001:db8::5]:51820")
        XCTAssertEqual(handler.answer(.page, from: "2001:db8::5", inputs(stale: [v6])), .answer(ConfigPage.page(.ready, stale: .thisDevice)),
                       "a handshake's endpoint has brackets and a port, a page client doesn't")
        XCTAssertEqual(handler.answer(.page, from: "2001:db8:0:0::5", inputs(stale: [v6])), .answer(ConfigPage.page(.ready, stale: .thisDevice)),
                       "the same address written another way (#303)")
    }

    /// Two removed devices may keep trying at once, and each hears about its own config, whichever
    /// knocked last. A device that knocked hears about itself before old server keys anyone may have.
    func testEachDeviceIsToldAboutItsOwnConfig() {
        let handler = ConfigPageHandler()
        let three = StaleConfig(kind: .device, at: start, from: "172.20.10.3:51820")
        let four = StaleConfig(kind: .device, at: start.addingTimeInterval(5), from: "172.20.10.4:51820")
        let oldKeys = StaleConfig(kind: .server, at: start)
        let cases: [(client: String, stale: [StaleConfig], said: ConfigPage.Stale?, line: UInt)] = [
            ("172.20.10.3", [three, four], .thisDevice, #line),
            ("172.20.10.4", [three, four], .thisDevice, #line),
            ("172.20.10.5", [three, four], nil, #line),
            ("172.20.10.5", [three, oldKeys], .oldKeys, #line),
            ("172.20.10.3", [oldKeys, three], .thisDevice, #line),
        ]
        for c in cases {
            XCTAssertEqual(handler.answer(.page, from: c.client, inputs(stale: c.stale, at: start.addingTimeInterval(10))),
                           .answer(ConfigPage.page(.ready, stale: c.said, tunnel: .notConnected)), line: c.line)
        }
    }

    /// wireguard-go doesn't say where a config for old server keys knocks from, so each device that
    /// opens the page hears it may be the one. Not a request from where Tether listens: that came
    /// through a tunnel that works, or from the iPhone itself.
    func testAConfigForOldKeysMayBeAnyDeviceButOneThatCameThroughTether() {
        let handler = ConfigPageHandler()
        let knock = StaleConfig(kind: .server, at: start)
        let cases: [(client: String, at: Date, said: ConfigPage.Stale?, line: UInt)] = [
            ("172.20.10.3", start, .oldKeys, #line),
            ("2001:db8::5", start, .oldKeys, #line),
            ("172.20.10.3", start.addingTimeInterval(StaleConfig.shownFor), nil, #line),
            ("172.20.10.1", start, nil, #line),
            ("2001:db8::1", start, nil, #line),
        ]
        for c in cases {
            XCTAssertEqual(handler.answer(.page, from: c.client, inputs(stale: [knock], at: c.at)),
                           .answer(ConfigPage.page(.ready, stale: c.said, tunnel: ["172.20.10.1", "2001:db8::1"].contains(c.client) ? .connected : .notConnected)), line: c.line)
        }
    }

    /// Whether this device's tunnel works (#63). A request from where Tether listens came through
    /// Tether: the proxy, or a tunnel that routes the page's address through it. WireGuard on Apple
    /// devices and wg-quick send it around the tunnel, so those ask from where a device whose tunnel
    /// is live connects from (see `PeerActivity`). Anything else on the hotspot isn't connected.
    func testThePageSaysWhetherThisDeviceIsConnected() {
        let handler = ConfigPageHandler()
        let cases: [(client: String, live: [String], said: ConfigPage.Tunnel?, line: UInt)] = [
            ("172.20.10.1", [], .connected, #line),
            ("2001:db8::1", [], .connected, #line),
            ("172.20.10.3", ["172.20.10.3"], .connected, #line),
            ("2001:db8::5", ["2001:db8::5"], .connected, #line),
            ("2001:db8:0:0::5", ["2001:db8::5"], .connected, #line), // the same address, written another way
            ("2001:db8:0::1", [], .connected, #line),
            ("172.20.10.3", ["172.20.10.4"], .notConnected, #line),
            ("172.20.10.3", [], .notConnected, #line),
            ("not an address", [], nil, #line),
        ]
        for c in cases {
            XCTAssertEqual(handler.answer(.page, from: c.client, inputs(live: c.live)),
                           .answer(ConfigPage.page(.ready, tunnel: c.said)), line: c.line)
        }
    }

    /// The device has to hear it whatever else the page says, and a download link it can't use
    /// says it too.
    func testTheLineComesWithEveryPage() {
        let handler = ConfigPageHandler()
        let knock = StaleConfig(kind: .device, at: start, from: "172.20.10.3:51820")
        XCTAssertEqual(handler.answer(.page, from: "172.20.10.3", inputs(onScreen: false, stale: [knock])),
                       .answer(ConfigPage.page(.openTether, stale: .thisDevice)))
        XCTAssertEqual(handler.answer(.pageHead, from: "172.20.10.3", inputs(letIn: false, stale: [knock])),
                       .answer(ConfigPage.page(.openAddDevice, stale: .thisDevice).forHead))
        XCTAssertEqual(handler.answer(.config, from: "172.20.10.3", inputs(noReady: true, stale: [knock])),
                       .answer(ConfigPage.page(.noConfig, stale: .thisDevice, status: .notFound)))
        XCTAssertEqual(handler.answer(.config, from: "172.20.10.3", inputs(stale: [knock])),
                       .download(ready, host: "172.20.10.1", config: config), "a new config is what it needs")
    }

    /// A page that fails every round is logged once, and again after it listened in between.
    func testAFailureIsLoggedOnceUntilThePageListensAgain() {
        var handler = ConfigPageHandler()
        XCTAssertEqual(handler.failed("address in use"), "config page: address in use")
        XCTAssertNil(handler.failed("address in use"))
        XCTAssertEqual(handler.failed("no route"), "config page: no route")
        handler.listening()
        XCTAssertEqual(handler.failed("no route"), "config page: no route")
    }
}
