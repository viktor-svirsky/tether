import XCTest
@testable import TetherCore

/// Each demo runs the real session against the fakes, so what a UI test sees is what the session
/// publishes. These check what each demo's session publishes: the hotspot, the connected iPad, the
/// speeds, the problems and the QR code. The expiry warning and Local Network are Model's own, set
/// from the demo in Model.init, and the UI tests check those screens.
@MainActor
final class DemoScenarioTests: XCTestCase {
    private let waiting: Set<DemoScenario> = [.waiting, .wireGuardLockedWaiting, .localNetworkIntro, .addDeviceNoAddress, .wifiWaiting]
    /// Sharing on a Wi-Fi network.
    private let onWiFi: [DemoScenario] = [.wifiSharing, .wifiNamed, .wifiInternet, .wifiDisconnected]
    /// Sharing on a Wi-Fi network that then ended: nothing runs, and no device is connected any more.
    private let wifiEnded: Set<DemoScenario> = [.wifiLeft, .wifiAddressChanged, .wifiInterrupted]
    /// The list shows both states: the iPad connected, the Windows PC not.
    private let iPadConnected: Set<DemoScenario> = [.sharing, .guest, .expiring, .qrCodeUnsaved, .notificationsOff, .notifying,
                                                    .settingsScreen, .addDeviceWaiting, .addDeviceDone, .addDeviceDoneUnsaved, .oldAddress, .nameNotAnswered, .staleConfig,
                                                    .notUsingTether, .vpnIPv4Only, .proxy, .proxyIPv6, .addDeviceProxy, .addDeviceProxyWorking,
                                                    .vpnBlocked, .stoppedIdle, .stoppedBattery, .manyWarnings, .addDeviceProxyOff,
                                                    .askNotifications, .replaceDevice, .linkNoReply, .restoreBackup, .restoreBackupGuest, .restoreBackupNewer, .restoreBackupNewDevice, .restoreOpenedFile, .stats, .historyUnreadable, .wifiSharing, .wifiNamed, .wifiInternet, .totalNear,
                                                    .manyNotes, .restoreBackupLong,
                                                    .wifiCellular, .wifiCellularVPN, .wifiCellularUnknownVPN, .wifiNoCellular]
    private let noSpeed: Set<DemoScenario> = [.waiting, .wireGuardLockedWaiting, .localNetworkIntro, .noDevices, .wireGuardUnsaved,
                                              .addDeviceScreen, .addDeviceComputer, .addDeviceComputerIPv6, .addDeviceNoAddress, .addDeviceConnects,
                                              .totalBlocked, .disconnected, .wifiDisconnected]

    /// The iPad of the guest demos stays until 7:00 PM (#525), and in `guestEnds` that time comes.
    func testTheGuestDemosHaveAGuestIPad() async throws {
        let end = DemoScenario.now.addingTimeInterval(3600)
        XCTAssertEqual(DemoState(.guest).makeSession().wireGuardPeers.map(\.expires), [end, nil])
        var demo = DemoState(.guestEnds)
        demo.connectsAfter = 0
        let session = demo.makeSession()
        for _ in 0..<100 where session.wireGuardPeers.count > 1 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(session.wireGuardPeers.map(\.name), ["Windows PC"])
    }

    /// Only its own demo has a device on the hotspot that isn't using Tether. The iPad answers the
    /// knock too, from where its handshake comes, so it isn't listed (#109).
    func testOnlyItsDemoHasADeviceNotUsingTether() {
        for scenario in DemoScenario.allCases {
            let session = DemoState(scenario).makeSession()
            XCTAssertEqual(session.notUsingTether, scenario == .notUsingTether ? ["172.20.10.3"] : [], "\(scenario)")
        }
    }

    func testTheHotspotIsOnExceptWhileWaiting() {
        for scenario in DemoScenario.allCases {
            XCTAssertEqual(DemoState(scenario).makeSession().running, !waiting.union(wifiEnded).contains(scenario), "\(scenario)")
        }
    }

    func testTheWiFiDemosShareOverWiFiOrSayHowItEnded() {
        let ends: [DemoScenario: WiFiEnd] = [.wifiLeft: .networkChanged, .wifiAddressChanged: .addressChanged, .wifiInterrupted: .interrupted]
        for scenario in DemoScenario.allCases {
            let session = DemoState(scenario).makeSession()
            XCTAssertEqual(session.wifiEndpoint, onWiFi.contains(scenario) || cellular[scenario] != nil ? "192.168.1.23:51820" : nil, "\(scenario)")
            // The iPhone's internet is over the Wi-Fi in the pinned and blocked demos too, where it isn't said.
            XCTAssertEqual(session.internetOverWiFi, [.wifiInternet, .wifiCellularUnknownVPN].contains(scenario), "\(scenario)")
            XCTAssertEqual(session.wifiEnded, ends[scenario], "\(scenario)")
            // Home offers it wherever the iPhone is still on a Wi-Fi network and doesn't share there.
            XCTAssertEqual(session.wifiOffer != nil, [.wifiWaiting, .wifiLeft, .wifiAddressChanged, .wifiInterrupted].contains(scenario), "\(scenario)")
        }
    }

    /// The demos with the cellular data switch on (#507), and where each one's devices go.
    private let cellular: [DemoScenario: CellularUse] = [.wifiCellular: .cellular(3), .wifiCellularVPN: .vpn,
                                                         .wifiCellularUnknownVPN: .unknownVPN, .wifiNoCellular: .noCellular]

    func testOnlyTheCellularDemosHaveTheSwitchOn() {
        for scenario in DemoScenario.allCases {
            let session = DemoState(scenario).makeSession()
            XCTAssertEqual(session.cellularUse, cellular[scenario] ?? .off, "\(scenario)")
            XCTAssertEqual(UserDefaults(suiteName: DemoState.settingsSuite)!.bool(forKey: HotspotSession.useCellularKey),
                           cellular[scenario] != nil, "\(scenario)")
        }
    }

    func testTheIPadIsConnectedWhereTheListShowsBothStates() {
        for scenario in DemoScenario.allCases {
            let session = DemoState(scenario).makeSession()
            let connected: Set<String> = scenario == .limits ? ["10.7.0.2", "10.7.0.4"] : iPadConnected.contains(scenario) ? ["10.7.0.2"] : []
            XCTAssertEqual(session.wireGuardConnected, connected, "\(scenario)")
            if iPadConnected.contains(scenario) {
                XCTAssertEqual(session.wireGuardPeers.first { $0.address == "10.7.0.2" }?.name, "iPad", "\(scenario)")
            }
        }
    }

    func testTheSpeedsAreThe3Point2MbitDemoWhereItShowsOne() {
        for scenario in DemoScenario.allCases {
            let session = DemoState(scenario).makeSession()
            let none = noSpeed.union(wifiEnded).union([.wifiWaiting]).contains(scenario)
            XCTAssertEqual(session.downSpeed, none ? 0 : 3_200_000, "\(scenario)")
            XCTAssertEqual(session.upSpeed, none ? 0 : 400_000, "\(scenario)")
        }
    }

    /// The Windows PC last connected two hours before the demo's clock, so its screen says when (#73).
    func testTheWindowsPCLastConnectedTwoHoursBefore() throws {
        let session = DemoState(.sharing).makeSession()
        let pc = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "Windows PC" })
        XCTAssertEqual(session.lastConnected(of: pc.id), DemoScenario.now.addingTimeInterval(-2 * 3600))
    }

    /// The carrier on Home (#378): 38 ms on 5G, a minute before the demo's clock, or no route on the
    /// IPv6-only carrier's demos, said as such. Nothing measured while the hotspot is off or WireGuard
    /// isn't running, or while the devices are kept out without a VPN, where the card doesn't show.
    func testTheCarrierIsMeasuredWhereWireGuardRuns() {
        let measured = DemoScenario.now.addingTimeInterval(-60)
        // Over Wi-Fi there's no carrier card, so nothing is measured either.
        let notRunning = waiting.union(wifiEnded).union(onWiFi).union([.wireGuardLocked, .wireGuardNeedsReset, .wireGuardUnsaved, .vpnBlocked,
                                                          .wifiCellular, .wifiCellularVPN, .wifiCellularUnknownVPN, .wifiNoCellular])
        for scenario in DemoScenario.allCases {
            let carrier = DemoState(scenario).makeSession().carrierQuality
            if notRunning.contains(scenario) {
                XCTAssertEqual(carrier, CarrierQuality(), "\(scenario)")
            } else if [.addDeviceComputerIPv6, .proxyIPv6, .nameNotAnswered].contains(scenario) {
                XCTAssertEqual(carrier, CarrierQuality(target: "1.1.1.1", noRoute: true, at: measured, network: "5G", ipv6Only: true, series: 1), "\(scenario)")
            } else {
                XCTAssertEqual(carrier.ping, 38, "\(scenario)")
                XCTAssertFalse(carrier.ipv6Only, "\(scenario)")
                XCTAssertEqual(carrier.at, measured, "\(scenario)")
            }
        }
    }

    /// The iPad connects from an address on the hotspot, so its screen says it (#73). Not while it's paused.
    func testTheIPadConnectsFromAHotspotAddress() throws {
        for scenario in [DemoScenario.sharing, .paused] {
            let session = DemoState(scenario).makeSession()
            let ipad = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "iPad" })
            XCTAssertEqual(session.connectsFrom(of: ipad.id), scenario == .sharing ? "172.20.10.2" : nil, "\(scenario)")
        }
    }

    func testTheProblemDemosShowTheirProblem() {
        for scenario in DemoScenario.allCases {
            let session = DemoState(scenario).makeSession()
            let hasProblem = [.wireGuardLocked, .wireGuardLockedWaiting, .wireGuardNeedsReset, .wireGuardUnsaved].contains(scenario)
            XCTAssertEqual(session.wireGuardProblem != nil, hasProblem, "\(scenario): \(session.wireGuardProblem.map { "\($0)" } ?? "no problem")")
            XCTAssertEqual(session.wireGuardProblem == .keysUnreadable, scenario == .wireGuardNeedsReset, "\(scenario)")
            XCTAssertEqual(session.wireGuardReady == nil, hasProblem || [.qrCodeUnsaved, .addDeviceDoneUnsaved].contains(scenario), "\(scenario): the QR code")
        }
    }

    /// The sheet's name for the iPad can't be saved, and the session says so for the iPad.
    func testNamingTheIPadFailsInTheUnsavedAddDeviceDemo() throws {
        let session = DemoState(.addDeviceDoneUnsaved).makeSession()
        let ipad = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "iPad" })
        session.renameWireGuardDevice(ipad.id, to: "Living room")
        XCTAssertEqual(session.wireGuardDeviceProblem?.device, ipad.id)
        XCTAssertEqual(session.wireGuardPeers.first { $0.id == ipad.id }?.name, "iPad")
    }

    func testOnlyTheStaleConfigDemosShowOne() {
        for scenario in DemoScenario.allCases {
            XCTAssertEqual(DemoState(scenario).makeSession().showsStaleConfig, [.staleConfig, .manyWarnings].contains(scenario), "\(scenario)")
        }
    }

    /// Its demo has nowhere to point the iPhone's code, which is what the sheet shows it for.
    func testOnlyTheNoAddressDemoHasNoDeviceHost() {
        for scenario in DemoScenario.allCases {
            XCTAssertEqual(DemoState(scenario).makeSession().deviceHost == nil, scenario == .addDeviceNoAddress, "\(scenario)")
        }
    }

    func testTheOldAddressDemosNeedTheWindowsPCGivenANewConfig() throws {
        for scenario in [DemoScenario.oldAddress, .replaceDevice] {
            let session = DemoState(scenario).makeSession()
            let pc = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "Windows PC" })
            XCTAssertEqual(session.newConfig(pc), .oldAddress, "\(scenario)")
        }
    }

    // MARK: The 1.14 UX demos (#349)

    /// Only `vpnBlocked` has Only share through a VPN on, and it doesn't leak into the next demo.
    func testOnlyTheVPNBlockedDemoKeepsTheDevicesOut() {
        for scenario in DemoScenario.allCases {
            XCTAssertEqual(DemoState(scenario).makeSession().blockedWithoutVPN, scenario == .vpnBlocked, "\(scenario)")
        }
    }

    /// The stopped demos have a last stop for Home's note, 4:00 PM on the demo's day, and the others none.
    func testTheStoppedDemosHaveTheirLastStop() {
        let at = DemoScenario.now.addingTimeInterval(-2 * 3600)
        for scenario in DemoScenario.allCases {
            let expected: LastStop? = switch scenario {
            case .stoppedIdle, .manyWarnings, .manyNotes: LastStop(at: at, reason: .idle(.thirtyMinutes))
            case .stoppedBattery: LastStop(at: at, reason: .lowBattery(percent: 19))
            default: nil
            }
            let session = DemoState(scenario).makeSession()
            XCTAssertEqual(session.lastStop, expected, "\(scenario)")
            XCTAssertNil(session.idleStopped, "\(scenario): sharing again since")
        }
    }

    /// `limits`: the iPad near its limit and connected, the Windows PC paused at its, the Pixel resumed over its.
    func testTheLimitsDemoHasOneNearOneAtAndOneOver() throws {
        let session = DemoState(.limits).makeSession()
        let ipad = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "iPad" })
        let pc = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "Windows PC" })
        let pixel = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "Pixel" })
        XCTAssertNil(ipad.paused)
        XCTAssertEqual(session.limitStanding(of: ipad.id), .near)
        XCTAssertEqual(pc.paused, .atLimit)
        XCTAssertNil(pixel.paused)
        XCTAssertEqual(session.limitStanding(of: pixel.id), .over)
        XCTAssertTrue(session.overLimit(pixel.id))
        XCTAssertEqual(session.shortcutDevices()?.map(\.status),
                       ["Connected, near its limit", "Paused at its limit", "Connected, over its limit"])
    }

    /// `totalNear` and `totalBlocked` are the iPad's 3.12 GB against a 3.3 and a 3 GB total limit (#512).
    func testTheTotalLimitDemosAreNearItAndAtIt() throws {
        _ = DemoState(.sharing).settingsDefaults() // empty, as at a launch
        for scenario in DemoScenario.allCases {
            let session = DemoState(scenario).makeSession()
            XCTAssertEqual(session.totalBlocked, scenario == .totalBlocked, "\(scenario)")
            XCTAssertEqual(session.totalLimit, scenario == .totalBlocked ? 3_000_000_000 : scenario == .totalNear ? 3_300_000_000 : nil, "\(scenario)")
        }
        let near = DemoState(.totalNear).makeSession()
        XCTAssertEqual(near.totalUsage.thisMonth.total, 3_120_000_000, "what the iPad's screen says")
        XCTAssertEqual(LimitStanding(used: near.totalUsage.thisMonth.total, limit: near.totalLimit), .near)
        XCTAssertEqual(near.wireGuardConnected, ["10.7.0.2"])
        let blocked = DemoState(.totalBlocked).makeSession()
        XCTAssertEqual(blocked.shortcutDevices()?.map(\.status), ["Kept out, total limit", "Kept out, total limit"])
        XCTAssertTrue(blocked.liftTotalLimit(3_000_000_000, in: blocked.period))
        XCTAssertEqual(blocked.wireGuardConnected, ["10.7.0.2"], "the iPad is back once it's lifted")
    }

    /// The demos where Home says nobody uses Tether, and the one where only the proxy does.
    func testWhoUsesTetherInTheReadyAndProxyDemos() {
        let using = { DemoState($0).makeSession().usingTether }
        XCTAssertEqual(using(.noDevices), UsingTether())
        XCTAssertEqual(using(.disconnected), UsingTether(added: true))
        XCTAssertEqual(using(.wifiDisconnected), UsingTether(added: true, wiFi: true))
        XCTAssertEqual(using(.paused), UsingTether(paused: 1, added: true))
        XCTAssertEqual(using(.proxyOnly), UsingTether(proxy: true, added: true))
        XCTAssertEqual(using(.proxy), UsingTether(devices: 1, proxy: true, added: true))
    }

    /// `manyNotes`: every note that can be dismissed at once, with one warning.
    func testTheManyNotesDemoHasEveryNote() {
        let state = DemoState(.manyNotes)
        let session = state.makeSession()
        XCTAssertNotNil(session.lastStop)
        XCTAssertTrue(session.stopIgnored)
        XCTAssertNotNil(state.expiry)
    }

    /// `restoreBackupLong`: a confirmation too long for a small screen at the largest text size, many
    /// devices with long names and Add a device's code still working.
    func testTheLongRestoreDemoCutsOffManyDevices() throws {
        let state = DemoState(.restoreBackupLong)
        let session = state.makeSession()
        let backup = try Backup.open(try XCTUnwrap(state.backupFile()), passphrase: DemoState.backupPassphrase)
        XCTAssertGreaterThanOrEqual(backup.cutOff(from: try XCTUnwrap(session.backupSetup)).count, 7)
        XCTAssertTrue(session.addWindowOpen)
    }

    /// `manyWarnings`: the battery at the stop level, a stale config and a last stop at once.
    func testTheManyWarningsDemoHasEveryWarning() {
        let session = DemoState(.manyWarnings).makeSession()
        XCTAssertEqual(session.belowBatteryStop, BelowBatteryStop(percent: 15, level: .twenty))
        XCTAssertTrue(session.sharing, "on screen it doesn't stop")
        XCTAssertTrue(session.showsStaleConfig)
        XCTAssertNotNil(session.lastStop)
        XCTAssertNotNil(DemoState(.manyWarnings).expiry)
    }

    func testTheProxyOffDemoHasNoProxyAndOnlyAskNotificationsOffersThem() {
        XCTAssertNil(DemoState(.addDeviceProxyOff).makeSession().proxy)
        XCTAssertEqual(ProxyStatus.blocked(DemoState(.addDeviceProxyOff).makeSession().proxy), .off)
        for scenario in DemoScenario.allCases {
            XCTAssertEqual(DemoState(scenario).offersNotifications, scenario == .askNotifications || scenario == .manyNotes, "\(scenario)")
        }
    }

    /// The Windows PC's config uses the iPhone's name, which the demo never answers (#65).
    func testTheNameNotAnsweredDemoSaysSoForTheWindowsPC() throws {
        let session = DemoState(.nameNotAnswered).makeSession()
        let pc = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "Windows PC" })
        XCTAssertEqual(session.newConfig(pc), .nameNotAnswered)
        XCTAssertNil(session.newConfig(try XCTUnwrap(session.wireGuardPeers.first { $0.name == "iPad" })))
    }

    /// The proxy demos (#78) have it on, with the iPad and the Windows PC, and only they and `proxyOnly` do. `proxy`
    /// has two connections open and 85 MB this month, `proxyIPv6` listens at both addresses, and Add a
    /// device's waits for the first page or has one loading through it.
    func testTheProxyDemosHaveTheProxyOn() throws {
        let on: Set<DemoScenario> = [.proxy, .proxyIPv6, .addDeviceProxy, .addDeviceProxyWorking, .proxyOnly]
        for scenario in DemoScenario.allCases {
            XCTAssertEqual(DemoState(scenario).makeSession().proxy?.on == true, on.contains(scenario), "\(scenario)")
        }
        let proxy = DemoState(.proxy).makeSession()
        XCTAssertEqual(proxy.proxyStats.open, 2)
        XCTAssertEqual(proxy.proxyStats.addresses, ["172.20.10.1:8118"])
        XCTAssertEqual(proxy.usage(of: try XCTUnwrap(proxy.proxy?.id)).thisMonth.total, 85_000_000)
        XCTAssertEqual(DemoState(.proxyIPv6).makeSession().proxyStats.addresses,
                       ["172.20.10.1:8118", "[2001:db8:9e74:4eaa:459:5cd0:7ec7:f792]:8118"])
        XCTAssertEqual(DemoState(.addDeviceProxy).makeSession().proxyStats.open, 0)
        XCTAssertEqual(DemoState(.addDeviceProxyWorking).makeSession().proxyStats.open, 1)
    }

    /// In `addDeviceConnects` nothing connects until Add a device lets the code in. Then the device
    /// behind it connects from the hotspot and is listed (#315).
    func testTheConnectingDemoConnectsTheCodesDeviceOnceTheSheetIsOpen() async throws {
        var demo = DemoState(.addDeviceConnects)
        demo.connectsAfter = 1
        let session = demo.makeSession()
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(session.wireGuardConnected, [], "not before the sheet opens")
        XCTAssertEqual(session.wireGuardPeers, [])
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        for _ in 0..<40 where session.wireGuardConnected.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(session.wireGuardConnected, [ready.address])
        let device = try XCTUnwrap(session.wireGuardPeers.first { $0.address == ready.address }, "listed")
        XCTAssertEqual(session.connectsFrom(of: device.id), "172.20.10.4")
    }

    /// Closing the sheet doesn't start the wait over: the code is still let in for 10 minutes, and
    /// the device behind it connects then, as a real one could.
    func testTheConnectingDemoStillConnectsAfterTheSheetCloses() async throws {
        var demo = DemoState(.addDeviceConnects)
        demo.connectsAfter = 2
        let session = demo.makeSession()
        session.openAddWindow()
        let ready = try XCTUnwrap(session.wireGuardReady)
        session.closeAddWindow()
        XCTAssertTrue(session.addWindowOpen, "the code still works")
        for _ in 0..<50 where session.wireGuardConnected.isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(session.wireGuardConnected, [ready.address])
    }

    /// A demo's log is its own, emptied at each launch, so the app's log never gets a demo's lines.
    func testADemoKeepsItsOwnLogEmptiedAtEachLaunch() {
        let log = DemoState(.sharing).debugLog()
        log.append("from a demo")
        XCTAssertTrue(log.export(header: "").contains("from a demo"))
        XCTAssertTrue(DemoState(.sharing).debugLog().export(header: "").hasSuffix("Nothing logged yet.\n"))
    }

    /// The restore demos open a backup made at launch elsewhere (#372): the iPad and a MacBook whose
    /// name restore cleans up, the proxy, and the 15th as the reset day. The newer one is refused.
    func testTheRestoreDemosCarryABackup() throws {
        let file = try XCTUnwrap(DemoState(.restoreBackup).backupFile())
        let backup = try Backup.open(file, passphrase: DemoState.backupPassphrase)
        XCTAssertEqual(try backup.setup().peers.map(\.name), ["iPad", "MacBook"])
        XCTAssertEqual(backup.proxy?.on, true)
        XCTAssertEqual(backup.settings?.resetDay, 15)
        let here = DemoState(.restoreBackup).makeSession()
        XCTAssertNotEqual(backup.serverPrivateKey, here.backupSetup?.serverPrivateKey)
        let newer = try XCTUnwrap(DemoState(.restoreBackupNewer).backupFile())
        XCTAssertThrowsError(try Backup.open(newer, passphrase: DemoState.backupPassphrase)) { error in
            XCTAssertEqual(error as? Backup.Failure, .newer)
        }
        let same = try Backup.open(try XCTUnwrap(DemoState(.restoreBackupNewDevice).backupFile()), passphrase: DemoState.backupPassphrase)
        XCTAssertEqual(try same.setup().peers.map(\.name), ["iPad", "MacBook"])
        for scenario in DemoScenario.allCases where ![.restoreBackup, .restoreBackupGuest, .restoreBackupNewer, .restoreBackupNewDevice, .restoreOpenedFile, .restoreBackupLong].contains(scenario) {
            XCTAssertNil(DemoState(scenario).backupFile(), "\(scenario)")
        }
    }

    /// The restore demos hand Model their backup as iOS hands over a file opened in Files (#383): a
    /// copy in the demo's inbox, which opening reads and deletes. `restoreOpenedFile` opens on the
    /// first launch's screen about Local Network, with the same backup as `restoreBackup`.
    func testTheRestoreDemosOpenTheirBackupAsAFileFromAnotherApp() throws {
        let url = try XCTUnwrap(DemoState(.restoreOpenedFile).openedBackup())
        XCTAssertEqual(url.lastPathComponent, Backup.fileName(made: DemoScenario.now, calendar: .current))
        let opened = try XCTUnwrap(RestoreFile.opened(url, inbox: DemoState.inbox))
        let data = try opened.contents.get()
        XCTAssertEqual(try Backup.open(data, passphrase: DemoState.backupPassphrase).setup().peers.map(\.name), ["iPad", "MacBook"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "read and deleted, as iOS's copy is")
        XCTAssertTrue(DemoState(.restoreOpenedFile).showsLocalNetworkIntro)
        XCTAssertFalse(DemoState(.restoreBackup).showsLocalNetworkIntro)
        for scenario in DemoScenario.allCases {
            let url = DemoState(scenario).openedBackup()
            XCTAssertEqual(url != nil, DemoState(scenario).backupFile() != nil, "\(scenario)")
            if let url { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// In `restoreBackupNewDevice` Add a device's code still works, and a device connected with it
    /// since the server last read the handshakes (#388): it isn't listed until Restore reads them, which
    /// then hands back the list with it.
    func testTheNewDeviceDemoListsTheDeviceOnlyOnRestore() throws {
        let session = DemoState(.restoreBackupNewDevice).makeSession()
        XCTAssertTrue(session.addWindowOpen, "the code still works")
        XCTAssertEqual(session.wireGuardPeers.map(\.name), ["iPad", "Windows PC"])
        session.sampleTraffic()
        XCTAssertEqual(session.wireGuardPeers.count, 2, "not until the handshakes are read again")
        let backup = try Backup.open(try XCTUnwrap(DemoState(.restoreBackupNewDevice).backupFile()), passphrase: DemoState.backupPassphrase)
        let shown = backup.cutOff(from: try XCTUnwrap(session.backupSetup))
        guard case let .devicesChanged(now) = session.restore(backup, cutOff: shown) else { return XCTFail("restored") }
        XCTAssertEqual(now.map(\.name), ["iPad", "Windows PC", "Device"])
        XCTAssertEqual(session.restore(backup, cutOff: now), .restored)
        XCTAssertFalse(DemoState(.restoreBackup).makeSession().addWindowOpen)
    }

    /// The iPad's days this month (#348) add up to its month, today's 620 MB the most, and there are none
    /// before it, so last month stays empty. Also with the largest speed a demo takes, whose 30 seconds
    /// come out of today's.
    func testTheIPadsDaysAddUpToItsMonth() throws {
        _ = DemoState(.sharing).settingsDefaults() // empty, as at a launch: another test's restore moves the reset day
        let session = DemoState(.sharing).makeSession()
        let ipad = try XCTUnwrap(session.wireGuardPeers.first { $0.name == "iPad" })
        XCTAssertEqual(session.usage(of: ipad.id), MonthlyUsage.Usage(thisMonth: TrafficTotals(bytesUp: 120_000_000, bytesDown: 3_000_000_000)))
        let days = try XCTUnwrap(session.usageDays(of: ipad.id)).days
        XCTAssertEqual(days.map(\.used.total).reduce(0, +), 3_120_000_000)
        XCTAssertEqual(days.map(\.used.total).max(), 620_000_000)
        XCTAssertEqual(days.first { $0.used.total > 0 }?.day, "2026-10-01")
        XCTAssertEqual(days.filter { $0.used.total > 0 }.count, 14, "3 days with nothing")
        UserDefaults.standard.set(5e9, forKey: "demoDownSpeed")
        defer { UserDefaults.standard.removeObject(forKey: "demoDownSpeed") }
        let fast = DemoState(.sharing).makeSession()
        XCTAssertEqual(fast.usage(of: try XCTUnwrap(fast.wireGuardPeers.first).id).thisMonth.total, 3_120_000_000)
    }

    /// Only `stats` shows Home's note on anonymous stats, with a row of each kind waiting (#430, #431).
    func testOnlyTheStatsDemoHasRowsWaiting() {
        for scenario in DemoScenario.allCases {
            let state = DemoState(scenario)
            XCTAssertEqual(state.showsStatsNote, scenario == .stats || scenario == .manyNotes, "\(scenario)")
            let rows = state.statsQueue().load()
            XCTAssertEqual(rows.map { $0.title(now: DemoScenario.now).components(separatedBy: ",").first },
                           scenario == .stats ? ["Sharing session", "Day row", "Crash", "Day's exits"] : [], "\(scenario)")
        }
    }
}
