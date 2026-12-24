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
    /// The code in the link of the page this request would get.
    private let nonce = "0123456789abcdef"

    private func inputs(letIn: Bool = true, onScreen: Bool = true, noReady: Bool = false,
                        host: String? = "172.20.10.1", config: String? = nil, stale: [StaleConfig] = [],
                        live: [String] = [], hosts: [String] = ["172.20.10.1", "2001:db8::1"],
                        localNetworks: Bool = false, at: Date? = nil) -> ConfigPageHandler.Inputs {
        ConfigPageHandler.Inputs(letIn: letIn, onScreen: onScreen, ready: noReady ? nil : ready, host: host,
                                 config: config ?? self.config, stale: stale, hosts: hosts, now: at ?? start,
                                 nonce: nonce, live: live, localNetworks: localNetworks)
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

    /// Whether the proxy is on isn't an input: off, nothing listens at the address the PAC names, the
    /// connection is refused and the device goes direct, and a file a browser keeps is right once the
    /// proxy is turned on. It also names the proxy and DIRECT after it, in the script itself.
    func testThePACNamesTheProxyWhateverItsSwitch() throws {
        let handler = ConfigPageHandler()
        guard case let .answer(response) = handler.answer(.pac, from: "172.20.10.3", inputs()) else { return XCTFail("not an answer") }
        XCTAssertTrue(String(decoding: response.body, as: UTF8.self).contains("PROXY 172.20.10.1:\(ProxyAddress.port); DIRECT"))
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
            XCTAssertEqual(handler.answer(.page, from: "172.20.10.3", inputs), .answer(ConfigPage.page(state, tunnel: .notConnected, nonce: nonce)), line: line)
            XCTAssertEqual(handler.answer(.pageHead, from: "172.20.10.3", inputs), .answer(ConfigPage.page(state, tunnel: .notConnected, nonce: nonce).forHead), line: line)
        }
    }

    func testADownloadIsTheSessionsToSave() {
        let handler = ConfigPageHandler()
        XCTAssertEqual(handler.answer(.config(), from: "172.20.10.3", inputs()), .download(ready, host: "172.20.10.1", config: config))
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
            XCTAssertEqual(handler.answer(.config(), from: "172.20.10.3", inputs), .answer(ConfigPage.page(state, tunnel: .notConnected, nonce: nonce, status: .notFound)), line: line)
        }
    }

    /// A HEAD says what a download would be and adds nothing.
    func testAHeadForTheConfigAddsNothing() {
        let handler = ConfigPageHandler()
        XCTAssertEqual(handler.answer(.configHead(), from: "172.20.10.3", inputs()),
                       .answer(ConfigPage.config(config, fileName: WireGuardSetup.fileName(for: "")).forHead))
        XCTAssertEqual(handler.answer(.configHead(), from: "172.20.10.3", inputs(onScreen: false)),
                       .answer(ConfigPage.page(.openTether, tunnel: .notConnected, status: .notFound).forHead))
    }

    /// A browser or download manager that fetches the same link twice mustn't list a second device.
    func testTheSameLinkAgainRightAwayGetsTheSameConfig() {
        var handler = ConfigPageHandler()
        let saved = ConfigPage.config(config, fileName: "Tether-Device.conf")
        handler.downloaded(saved, by: "172.20.10.3", nonce: "a1", host: "172.20.10.1", at: start)
        let soon = start.addingTimeInterval(ConfigPageHandler.repeatWithin - 1)
        XCTAssertEqual(handler.answer(.config(nonce: "a1"), from: "172.20.10.3", inputs(at: soon)), .answer(saved))
        XCTAssertEqual(handler.answer(.configHead(nonce: "a1"), from: "172.20.10.3", inputs(at: soon)), .answer(saved.forHead))
        // Not once the window has closed or Tether left the screen: no key goes out then (#160).
        XCTAssertEqual(handler.answer(.config(nonce: "a1"), from: "172.20.10.3", inputs(letIn: false, at: start.addingTimeInterval(1))),
                       .answer(ConfigPage.page(.openAddDevice, tunnel: .notConnected, status: .notFound)))
        XCTAssertEqual(handler.answer(.config(nonce: "a1"), from: "172.20.10.3", inputs(onScreen: false, at: start.addingTimeInterval(1))),
                       .answer(ConfigPage.page(.openTether, tunnel: .notConnected, status: .notFound)))
        // Another device, or a few seconds later, is a new download.
        XCTAssertLessThanOrEqual(ConfigPageHandler.repeatWithin, 5)
        XCTAssertEqual(handler.answer(.config(nonce: "a1"), from: "172.20.10.4", inputs(at: start.addingTimeInterval(1))),
                       .download(ready, host: "172.20.10.1", config: config))
        XCTAssertEqual(handler.answer(.config(nonce: "a1"), from: "172.20.10.3", inputs(at: start.addingTimeInterval(ConfigPageHandler.repeatWithin))),
                       .download(ready, host: "172.20.10.1", config: config))
    }

    /// Devices behind one router, and every request through Tether's proxy or a tunnel, ask from one
    /// address. Only the link from the page the first one got repeats its download: another device's
    /// own link, or none, is a new download, and a HEAD doesn't say a download just happened.
    func testAnotherLinkFromTheSameAddressIsANewDownload() {
        var handler = ConfigPageHandler()
        handler.downloaded(ConfigPage.config(config, fileName: "Tether-Device.conf"), by: "172.20.10.1", nonce: "a1", host: "172.20.10.1", at: start)
        let soon = inputs(at: start.addingTimeInterval(1))
        let head = ConfigPage.config(config, fileName: WireGuardSetup.fileName(for: "")).forHead
        for nonce in ["b2", nil, "a", "a1b", "A1"] { // another link, none, and near misses of the first one's
            XCTAssertEqual(handler.answer(.config(nonce: nonce), from: "172.20.10.1", soon), .download(ready, host: "172.20.10.1", config: config),
                           nonce ?? "none")
            XCTAssertEqual(handler.answer(.configHead(nonce: nonce), from: "172.20.10.1", soon), .answer(head), nonce ?? "none")
        }
    }

    /// A download without a link code is never repeated, even for the same request again.
    func testADownloadWithoutACodeIsntRepeated() {
        var handler = ConfigPageHandler()
        handler.downloaded(ConfigPage.config(config, fileName: "Tether-Device.conf"), by: "172.20.10.3", nonce: nil, host: "172.20.10.1", at: start)
        XCTAssertEqual(handler.answer(.config(), from: "172.20.10.3", inputs(at: start.addingTimeInterval(1))),
                       .download(ready, host: "172.20.10.1", config: config))
        XCTAssertEqual(handler.answer(.configHead(), from: "172.20.10.3", inputs(at: start.addingTimeInterval(1))),
                       .answer(ConfigPage.config(config, fileName: WireGuardSetup.fileName(for: "")).forHead))
    }

    /// A repeat only while the config would point at the same place: once the iPhone's name stops being
    /// answered (taken by another device), a download right after one with the name gets the address.
    func testARepeatPointsWhereADownloadWouldNow() {
        var handler = ConfigPageHandler()
        let named = ConfigPage.config(config, fileName: "Tether-Device.conf")
        handler.downloaded(named, by: "2001:db8::3", nonce: "a1", host: "tether-ecba.local", at: start)
        XCTAssertEqual(handler.answer(.config(nonce: "a1"), from: "2001:db8::3", inputs(host: "tether-ecba.local", at: start.addingTimeInterval(1))), .answer(named))
        XCTAssertEqual(handler.answer(.config(nonce: "a1"), from: "2001:db8::3", inputs(host: "2001:db8::1", at: start.addingTimeInterval(1))),
                       .download(ready, host: "2001:db8::1", config: config))
        XCTAssertEqual(handler.answer(.configHead(nonce: "a1"), from: "2001:db8::3", inputs(host: "2001:db8::1", at: start.addingTimeInterval(1))),
                       .answer(ConfigPage.config(config, fileName: WireGuardSetup.fileName(for: "")).forHead))
    }

    /// The hotspot going, a reset or a removal: that config mustn't be handed out again.
    func testAForgottenDownloadIsntRepeated() {
        var handler = ConfigPageHandler()
        handler.downloaded(ConfigPage.config(config, fileName: "Tether-Device.conf"), by: "172.20.10.3", nonce: "a1", host: "172.20.10.1", at: start)
        handler.forget()
        XCTAssertEqual(handler.answer(.config(nonce: "a1"), from: "172.20.10.3", inputs(at: start.addingTimeInterval(1))),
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
                           .answer(ConfigPage.page(.ready, stale: c.said, tunnel: .notConnected, nonce: nonce)), line: c.line)
        }
        XCTAssertEqual(handler.answer(.page, from: "172.20.10.3", inputs(stale: [StaleConfig(kind: .device, at: start)])),
                       .answer(ConfigPage.page(.ready, tunnel: .notConnected, nonce: nonce)), "a knock that says nowhere is no device's")
        let v6 = StaleConfig(kind: .device, at: start, from: "[2001:db8::5]:51820")
        XCTAssertEqual(handler.answer(.page, from: "2001:db8::5", inputs(stale: [v6])), .answer(ConfigPage.page(.ready, stale: .thisDevice, nonce: nonce)),
                       "a handshake's endpoint has brackets and a port, a page client doesn't")
        XCTAssertEqual(handler.answer(.page, from: "2001:db8:0:0::5", inputs(stale: [v6])), .answer(ConfigPage.page(.ready, stale: .thisDevice, nonce: nonce)),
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
                           .answer(ConfigPage.page(.ready, stale: c.said, tunnel: .notConnected, nonce: nonce)), line: c.line)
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
                           .answer(ConfigPage.page(.ready, stale: c.said, tunnel: ["172.20.10.1", "2001:db8::1"].contains(c.client) ? .connected : .notConnected, nonce: nonce)), line: c.line)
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
                           .answer(ConfigPage.page(.ready, tunnel: c.said, nonce: nonce)), line: c.line)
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
        XCTAssertEqual(handler.answer(.config(), from: "172.20.10.3", inputs(noReady: true, stale: [knock])),
                       .answer(ConfigPage.page(.noConfig, stale: .thisDevice, status: .notFound)))
        XCTAssertEqual(handler.answer(.config(), from: "172.20.10.3", inputs(stale: [knock])),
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
