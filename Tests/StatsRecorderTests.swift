import XCTest
@testable import TetherCore

/// Session summaries and daily rows (#430): what `StatsRecorder` makes of what the session says,
/// what it keeps through a relaunch, and what never gets recorded.
@MainActor
final class StatsRecorderTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    /// 2026-10-17 12:00 UTC.
    private let start = StatsTests.now
    private var center: StatsCenter!
    private var recorder: StatsRecorder!
    private let ipad = UUID(), pc = UUID()
    private let source = StatsSource(appVersion: "1.17.0", osVersion: "26.1", deviceType: "iPhone17,1")!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("StatsRecorderTests-\(UUID().uuidString)")
        defaults = UserDefaults(suiteName: "StatsRecorderTests")
        defaults.removePersistentDomain(forName: "StatsRecorderTests")
        launch()
        center.markNoteShown()
    }

    override func tearDown() async throws {
        for folder in [queueFolder, sessionFolder] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        }
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: "StatsRecorderTests")
    }

    // Folders apart, so one can refuse writes while the other takes them.
    private var queueFolder: URL { directory.appendingPathComponent("queue") }
    private var sessionFolder: URL { directory.appendingPathComponent("session") }
    private var sessionFile: URL { sessionFolder.appendingPathComponent("stats-session.json") }

    /// A launch of Tether `seconds` after `start`, as after it was ended with no warning. `release`
    /// false is a build with nowhere to send, and `queueWillSave` runs before each write of the queue.
    private func launch(at seconds: TimeInterval = 0, source: StatsSource? = nil, release: Bool = true,
                        queueWillSave: (() -> Void)? = nil) {
        let now = start.addingTimeInterval(seconds)
        var queue = StatsQueue(url: queueFolder.appendingPathComponent("stats-queue.json"))
        queue.willSave = queueWillSave
        let config = StatsConfig(url: "https://example.supabase.co/functions/v1/ingest", key: "sb_publishable_test")
        center = StatsCenter(defaults: defaults, queue: queue, config: release ? config : nil, appVersion: "1.17.0", now: now)
        recorder = StatsRecorder(center: center, url: sessionFile, source: source ?? self.source, now: now)
    }

    /// One thing the session says, `seconds` after `start`.
    private func send(_ event: StatsEvent = .round, at seconds: TimeInterval, connected: Set<UUID> = [],
                      _ change: (inout StatsRound) -> Void = { _ in }) {
        var round = StatsRound(now: start.addingTimeInterval(seconds), devices: [ipad, pc], connected: connected)
        change(&round)
        recorder.record(event, round)
    }

    private var sessions: [StatsSession] {
        center.rows.compactMap { if case let .session(row) = $0 { row } else { nil } }
    }

    private var days: [StatsDay] {
        center.rows.compactMap { if case let .day(row) = $0 { row } else { nil } }
    }

    private func lock(_ folder: URL) throws {
        try XCTSkipIf(getuid() == 0, "root writes anywhere")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
    }

    private func unlock(_ folder: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
    }

    // MARK: One session

    func testASessionFromStartToStopIsOneRowQueuedAtOnce() throws {
        send(.started, at: 0)
        send(at: 60, connected: [ipad, pc]) { $0.vpnRule = true; $0.dns = .quad9 }
        send(at: 2_300, connected: [ipad]) { $0.ipv6Only = true; $0.vpnRule = true; $0.dns = .quad9 }
        XCTAssertEqual(sessions, [], "nothing until it ends")
        send(.stopped(.byYou), at: 2_400) { $0.vpnRule = true; $0.dns = .quad9 }
        let row = try XCTUnwrap(sessions.first)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(row.day, "2026-10-17")
        XCTAssertEqual(row.appVersion, "1.17.0")
        XCTAssertEqual(row.iosMajor, 26)
        XCTAssertEqual(row.iphoneFamily, "iPhone17")
        XCTAssertEqual(row.length, .thirtyMinutesTo2Hours)
        XCTAssertEqual(row.endReason, .byYou)
        XCTAssertEqual(row.devicesPeak, .two)
        XCTAssertEqual(row.drops, 0, "a stop counts none still waiting")
        XCTAssertEqual(row.serverRestarts, 0)
        XCTAssertEqual(row.data, .under1GB)
        XCTAssertTrue(row.vpnRule)
        XCTAssertTrue(row.ipv6Only, "seen in any round")
        XCTAssertEqual(row.dns, .quad9)
        XCTAssertFalse(row.proxyUsed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path), "handed over, so nothing is left")
    }

    func testEveryStopSaysItsReason() {
        for (number, reason) in [StatsSession.EndReason.idle, .lowBattery, .unplugged, .byYou].enumerated() {
            send(.started, at: Double(number) * 1_000)
            send(.stopped(reason), at: Double(number) * 1_000 + 10)
        }
        XCTAssertEqual(sessions.map(\.endReason), [.idle, .lowBattery, .unplugged, .byYou])
    }

    func testAStopWithNothingSharingIsNoRow() {
        send(.stopped(.byYou), at: 0)
        send(.hotspotLost, at: 1)
        send(at: 500)
        XCTAssertEqual(sessions, [])
    }

    // MARK: The hotspot, and WireGuard

    func testBackWithin179SecondsIsTheSameSessionAndGoneFor180ClosesIt() throws {
        send(.started, at: 0)
        send(.hotspotLost, at: 600)
        send(at: 779)
        send(.started, at: 779)
        XCTAssertEqual(sessions, [])
        send(.hotspotLost, at: 1_900)
        send(at: 2_079)
        XCTAssertEqual(sessions, [])
        send(at: 2_080)
        let row = try XCTUnwrap(sessions.first)
        XCTAssertEqual(row.endReason, .hotspotOff)
        XCTAssertEqual(row.serverRestarts, 1)
        XCTAssertEqual(row.length, .thirtyMinutesTo2Hours, "to when it went, 31 minutes 40 s")
    }

    func testAnAddressChangeIsOneSession() throws {
        send(.started, at: 0)
        send(.hotspotLost, at: 100)
        send(.started, at: 100)
        send(.stopped(.byYou), at: 200)
        XCTAssertEqual(sessions.map(\.serverRestarts), [1])
    }

    func testAReturnAfter180SecondsClosesTheOldOneFirst() {
        send(.started, at: 0)
        send(.hotspotLost, at: 100)
        send(.started, at: 400) // no watcher round in between
        XCTAssertEqual(sessions.map(\.endReason), [.hotspotOff])
        XCTAssertEqual(sessions.map(\.length), [.under5Minutes])
        send(.stopped(.idle), at: 500)
        XCTAssertEqual(sessions.map(\.endReason), [.hotspotOff, .idle])
        XCTAssertEqual(sessions.map(\.serverRestarts), [0, 0])
    }

    func testAStopWhileTheHotspotIsGoneEndsItAsItWentAndAStartIsANewOne() {
        send(.started, at: 0)
        send(.hotspotLost, at: 400)
        send(.stopped(.byYou), at: 450)
        XCTAssertEqual(sessions.map(\.endReason), [.hotspotOff])
        XCTAssertEqual(sessions.map(\.length), [.from5To30Minutes])
        send(.started, at: 460)
        send(.stopped(.byYou), at: 470)
        XCTAssertEqual(sessions.count, 2)
    }

    func testAStopAndAStartWithNoRoundBetweenAreTwoSessions() {
        send(.started, at: 0)
        send(.stopped(.byYou), at: 10)
        send(.started, at: 11)
        send(.stopped(.byYou), at: 20)
        XCTAssertEqual(sessions.count, 2)
    }

    func testWireGuardFailingWithTheHotspotOnIsUnknownUnlessItComesBack() {
        send(.started, at: 0)
        send(.serverFailed, at: 100)
        send(.serverFailed, at: 120) // each round tries again
        send(.started, at: 150)
        send(.serverFailed, at: 200)
        send(.hotspotLost, at: 250)
        send(at: 379)
        XCTAssertEqual(sessions, [])
        send(at: 380)
        XCTAssertEqual(sessions.map(\.endReason), [.unknown], "what it stopped for first")
        XCTAssertEqual(sessions.map(\.serverRestarts), [1])
    }

    // MARK: Drops

    func testADeviceGoneFor180SecondsIsADrop() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad, pc])
        send(at: 20, connected: [pc]) // the iPad is gone
        send(at: 199, connected: [ipad, pc]) // and back in time
        send(at: 300, connected: [pc]) // gone again
        send(at: 480, connected: [pc]) // for 180 s
        send(at: 490, connected: [ipad, pc]) // back
        send(at: 500, connected: []) // and both gone
        send(at: 700)
        send(.stopped(.byYou), at: 710)
        XCTAssertEqual(sessions.map(\.drops), [3])
        XCTAssertEqual(sessions.map(\.devicesPeak), [.two])
    }

    func testARemovedOrPausedDeviceIsntADrop() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad, pc])
        send(at: 20, connected: []) { $0.devices = [pc] } // the iPad removed or paused
        send(at: 300) { $0.devices = [] }
        send(.stopped(.byYou), at: 310)
        XCTAssertEqual(sessions.map(\.drops), [0])
    }

    func testADeviceThatGoesWhileKeptOutIsntADrop() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad, pc])
        send(at: 20, connected: [pc]) { $0.keptOut = true }
        send(at: 300, connected: [pc]) { $0.keptOut = true }
        send(at: 600, connected: [pc])
        send(.stopped(.byYou), at: 610)
        XCTAssertEqual(sessions.map(\.drops), [0])
    }

    func testAVPNThatDropsLaterKeepsADeviceAlreadyGone() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad, pc])
        send(at: 20, connected: [pc]) { $0.onCall = true } // the iPad is gone, with the VPN working
        send(at: 50, connected: [pc]) { $0.keptOut = true }
        send(.hotspotLost, at: 60) { $0.keptOut = true } // the PC goes while kept out
        send(at: 240) { $0.keptOut = true }
        XCTAssertEqual(sessions.map(\.drops), [1], "the iPad")
        XCTAssertEqual(sessions.map(\.dropsInCall), [1])
    }

    /// The hotspot's network goes when its last device leaves, so the devices connected when it went
    /// count, as the "disconnected" notification does.
    func testTheDevicesConnectedWhenTheHotspotWentAreDrops() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad, pc])
        send(.hotspotLost, at: 20)
        send(at: 200)
        XCTAssertEqual(sessions.map(\.drops), [2])
    }

    func testAStopCountsNoDeviceStillWithinItsThreeMinutes() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad, pc])
        send(at: 20, connected: [ipad])
        send(.stopped(.lowBattery), at: 30)
        XCTAssertEqual(sessions.map(\.drops), [0])
    }

    /// The call and the background as they were when the device was first seen gone, not when the
    /// drop is counted three minutes later.
    func testADropsCallAndBackgroundAreAsWhenItWasFirstSeenGone() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad, pc])
        send(at: 20, connected: [pc]) { $0.onCall = true; $0.inBackground = true }
        send(at: 30, connected: []) // the call is over, the PC goes
        send(at: 300) { $0.onCall = true; $0.inBackground = true }
        send(.stopped(.byYou), at: 310)
        XCTAssertEqual(sessions.map(\.drops), [2])
        XCTAssertEqual(sessions.map(\.dropsInCall), [1])
        XCTAssertEqual(sessions.map(\.dropsInBackground), [1])
    }

    func testADeviceGoneBeforeTetherWasSuspendedIsADrop() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad])
        send(at: 20)
        send(at: 7_300) // hours later
        send(.stopped(.byYou), at: 7_310)
        XCTAssertEqual(sessions.map(\.drops), [1])
        XCTAssertEqual(sessions.map(\.length), [.from2To6Hours])
    }

    func testCountsStopAt50() {
        send(.started, at: 0)
        for i in 0..<60 {
            send(at: Double(i) * 400 + 10, connected: [ipad]) { $0.onCall = true }
            send(at: Double(i) * 400 + 20) { $0.onCall = true; $0.sound = SoundCounts(interruptions: i + 1) }
            send(at: Double(i) * 400 + 300) { $0.sound = SoundCounts(interruptions: i + 1) }
            send(.hotspotLost, at: Double(i) * 400 + 310) { $0.sound = SoundCounts(interruptions: i + 1) }
            send(.started, at: Double(i) * 400 + 310) { $0.sound = SoundCounts(interruptions: i + 1) }
        }
        send(.stopped(.byYou), at: 30_000) { $0.sound = SoundCounts(interruptions: 60) }
        XCTAssertEqual(sessions.map(\.drops), [50])
        XCTAssertEqual(sessions.map(\.dropsInCall), [50])
        XCTAssertEqual(sessions.map(\.audioInterruptions), [50])
        XCTAssertEqual(sessions.map(\.serverRestarts), [50])
    }

    // MARK: Counters

    /// The server's counters start from zero with each run, so each run's are added up, and the share
    /// of failed connections is of all of them. Traffic only grows, so it's what it grew by.
    func testCountersAddUpOverTheSessionsRuns() {
        send(.started, at: 0) { $0.traffic = 40_000_000_000; $0.proxyTraffic = 500 }
        send(at: 10) { $0.server = StatsServerCounts(tcpTried: 10, tcpFailed: 10) }
        send(.runEnded(StatsServerCounts(rejected: 1, tcpTried: 100, tcpFailed: 15, udpFailed: 0)), at: 20)
        send(.hotspotLost, at: 20) { $0.traffic = 41_000_000_000; $0.proxyTraffic = 500 }
        send(.started, at: 30) { $0.traffic = 41_000_000_000; $0.proxyTraffic = 500 }
        send(at: 40) { $0.server = StatsServerCounts(tcpTried: 100, udpFailed: 2); $0.traffic = 49_000_000_000; $0.proxyTraffic = 500 }
        send(.runEnded(StatsServerCounts(tcpTried: 100, udpFailed: 2)), at: 50)
        send(.stopped(.byYou), at: 50) { $0.traffic = 49_000_000_000; $0.proxyTraffic = 500 }
        XCTAssertEqual(sessions.map(\.handshakesRejected), [true])
        XCTAssertEqual(sessions.map(\.udpSendFailed), [true])
        XCTAssertEqual(sessions.map(\.tcpFailedShare), [.from1To10], "15 of 200: over 10% of the first run, none of the second")
        XCTAssertEqual(sessions.map(\.data), [.from1To10GB], "9 GB in this session")
        XCTAssertEqual(sessions.map(\.proxyUsed), [false], "bytes from before it")
    }

    func testDataThroughTheProxyMeansItWasUsed() {
        send(.started, at: 0) { $0.proxyTraffic = 500 }
        send(at: 10) { $0.proxyTraffic = 501 }
        send(.stopped(.byYou), at: 20) { $0.proxyTraffic = 501 }
        XCTAssertEqual(sessions.map(\.proxyUsed), [true])
    }

    func testTheSoundsTroubleIsWhatCameDuringTheSession() {
        send(.started, at: 0) { $0.sound = SoundCounts(interruptions: 7, gaveUp: 2) }
        send(.stopped(.byYou), at: 10) { $0.sound = SoundCounts(interruptions: 7, gaveUp: 2) }
        send(.started, at: 20) { $0.sound = SoundCounts(interruptions: 7, gaveUp: 2) }
        send(.stopped(.byYou), at: 30) { $0.sound = SoundCounts(interruptions: 9, gaveUp: 3) }
        XCTAssertEqual(sessions.map(\.audioInterruptions), [0, 2])
        XCTAssertEqual(sessions.map(\.keepaliveFailed), [false, true])
    }

    // MARK: A relaunch

    func testASessionFoundAtLaunchIsOneIOSEndedAsItWasLastSaved() throws {
        send(.started, at: 0)
        send(at: 600, connected: [ipad]) { $0.vpnRule = true; $0.traffic = 20_000_000_000 }
        launch(at: 5_000)
        let row = try XCTUnwrap(sessions.first)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(row.endReason, .iosEnded)
        XCTAssertEqual(row.length, .from5To30Minutes, "to when it was last seen")
        XCTAssertEqual(row.devicesPeak, .one)
        XCTAssertEqual(row.data, .from10To50GB)
        XCTAssertTrue(row.vpnRule)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path))
        launch(at: 6_000)
        XCTAssertEqual(sessions.count, 1, "once")
    }

    func testEndedRightAfterItStartedItsStillThere() {
        send(.started, at: 0)
        launch(at: 5)
        XCTAssertEqual(sessions.map(\.endReason), [.iosEnded])
        XCTAssertEqual(sessions.map(\.length), [.under5Minutes])
    }

    func testEndedJustAfterTheHotspotWentItsHotspotOff() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad])
        send(.hotspotLost, at: 20)
        launch(at: 30)
        XCTAssertEqual(sessions.map(\.endReason), [.hotspotOff])
        XCTAssertEqual(sessions.map(\.drops), [0], "gone for 10 s as far as anyone knows")
    }

    func testEndedJustAfterTheHotspotCameBackItsNotHotspotOff() {
        send(.started, at: 0)
        send(.hotspotLost, at: 20)
        send(.started, at: 30)
        launch(at: 40)
        XCTAssertEqual(sessions.map(\.endReason), [.iosEnded])
        XCTAssertEqual(sessions.map(\.serverRestarts), [1])
    }

    func testADeviceGoneForThreeMinutesByTheNextLaunchIsADropWithItsCallAndBackground() {
        for (relaunch, drops) in [(194.0, 0), (195.0, 1)] {
            send(.started, at: 0)
            send(at: 10, connected: [ipad, pc])
            send(at: 15, connected: [pc]) { $0.onCall = true; $0.inBackground = true }
            launch(at: relaunch)
            XCTAssertEqual(sessions.last?.drops, drops, "\(relaunch - 15) s after it went")
            XCTAssertEqual(sessions.last?.dropsInCall, drops)
            XCTAssertEqual(sessions.last?.dropsInBackground, drops)
        }
    }

    func testAnotherVersionsSessionIsUnknownAndKeepsItsOwnVersion() {
        send(.started, at: 0)
        launch(at: 40, source: StatsSource(appVersion: "1.18", osVersion: "26.1", deviceType: "iPhone17,1"))
        XCTAssertEqual(sessions.map(\.endReason), [.unknown])
        XCTAssertEqual(sessions.map(\.appVersion), ["1.17.0"])
    }

    /// The counters of the run that was going are kept with the runs before it.
    func testARelaunchKeepsEveryRunsCounters() {
        send(.started, at: 0)
        send(.runEnded(StatsServerCounts(rejected: 1)), at: 10)
        send(.hotspotLost, at: 10)
        send(.started, at: 20)
        send(at: 100) { $0.server = StatsServerCounts(udpFailed: 1) }
        launch(at: 120)
        XCTAssertEqual(sessions.map(\.handshakesRejected), [true])
        XCTAssertEqual(sessions.map(\.udpSendFailed), [true])
    }

    func testAChangeOfBackgroundAndASoundThatGaveUpAreSavedAtOnce() {
        send(.started, at: 0)
        send(at: 5) { $0.inBackground = true; $0.traffic = 20_000_000_000 }
        launch(at: 30)
        XCTAssertEqual(sessions.map(\.data), [.from10To50GB])
        send(.started, at: 40)
        send(at: 45) { $0.sound = SoundCounts(gaveUp: 1) }
        launch(at: 50)
        XCTAssertEqual(sessions.map(\.keepaliveFailed), [false, true])
    }

    func testProgressAloneIsSavedAtMostOnceAMinute() {
        send(.started, at: 0)
        send(at: 30) { $0.traffic = 20_000_000_000 }
        launch(at: 40)
        XCTAssertEqual(sessions.map(\.data), [.under1GB])
        send(.started, at: 100)
        send(at: 161) { $0.traffic = 20_000_000_000 }
        launch(at: 170)
        XCTAssertEqual(sessions.map(\.data), [.under1GB, .from10To50GB])
    }

    func testASessionOlderThan14DaysAtLaunchIsDropped() {
        send(.started, at: 0)
        launch(at: 16 * 86_400)
        XCTAssertEqual(sessions, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path), "not tried again")
    }

    func testAFileThatCantBeReadYetIsLeftAsItIsAndReadLater() throws {
        try XCTSkipIf(getuid() == 0, "root reads anything")
        send(.started, at: 0)
        let saved = try Data(contentsOf: sessionFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sessionFile.path)
        launch(at: 100)
        send(.started, at: 110)
        send(.stopped(.byYou), at: 120)
        XCTAssertEqual(sessions.map(\.endReason), [.byYou], "this launch's own session still counts")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sessionFile.path)
        XCTAssertEqual(try Data(contentsOf: sessionFile), saved, "not written over")
        send(at: 130)
        XCTAssertEqual(sessions.map(\.endReason), [.byYou, .iosEnded])
    }

    func testAForeignFileIsNothing() throws {
        try FileManager.default.createDirectory(at: sessionFolder, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: sessionFile)
        launch()
        send(.started, at: 0)
        send(.stopped(.byYou), at: 10)
        XCTAssertEqual(sessions.count, 1)
    }

    func testTheSessionFileIsLeftOutOfBackups() throws {
        send(.started, at: 0)
        XCTAssertEqual(try sessionFolder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(try sessionFile.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(StatsRecorder.defaultURL.deletingLastPathComponent(), StatsQueue.defaultURL.deletingLastPathComponent())
        XCTAssertEqual(StatsRecorder.defaultURL.lastPathComponent, "stats-session.json")
    }

    func testTheSessionFileNamesNoDevice() throws {
        send(.started, at: 0)
        send(at: 10, connected: [ipad, pc])
        send(at: 20, connected: [pc])
        let file = String(decoding: try Data(contentsOf: sessionFile), as: UTF8.self)
        XCTAssertFalse(file.contains(ipad.uuidString), file)
        XCTAssertFalse(file.contains(pc.uuidString), file)
    }

    // MARK: A queue that can't be written

    func testFinishedRowsWaitForTheQueueAtMostFive() throws {
        try lock(queueFolder)
        for number in 0..<7 {
            send(.started, at: Double(number) * 1_000)
            send(.stopped(.byYou), at: Double(number) * 1_000 + Double(number) * 400)
        }
        XCTAssertEqual(sessions, [])
        launch(at: 8_000)
        XCTAssertEqual(sessions, [], "still on the recorder's file")
        try unlock(queueFolder)
        send(at: 8_010)
        send(at: 8_020)
        XCTAssertEqual(sessions.map(\.length), [.from5To30Minutes, .from5To30Minutes, .from5To30Minutes,
                                                .thirtyMinutesTo2Hours, .thirtyMinutesTo2Hours], "the newest five, once each")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path))
    }

    // MARK: The switch and the note

    func testNothingIsRecordedBeforeTheNewNoteWasSeen() {
        defaults.removeObject(forKey: Stats.sharingNoteShownKey)
        send(.started, at: 0)
        send(at: 100, connected: [ipad])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path))
        center.markNoteShown() // seen in the middle: not this one
        send(.hotspotLost, at: 200)
        send(.started, at: 210)
        send(.stopped(.byYou), at: 300)
        XCTAssertEqual(sessions, [])
        send(.started, at: 400)
        send(.stopped(.byYou), at: 500)
        XCTAssertEqual(sessions.count, 1)
    }

    func testOffDeletesTheSessionAndTheWholeOfItIsLeftOutWhenTurnedOnAgain() {
        send(.started, at: 0)
        send(at: 100, connected: [ipad])
        center.setOn(false, now: start.addingTimeInterval(110))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path))
        // The clock set back an hour, so the dates alone wouldn't keep it out.
        center.setOn(true, now: start.addingTimeInterval(-3_600))
        send(at: 120)
        send(.hotspotLost, at: 130)
        send(.started, at: 140)
        send(.stopped(.byYou), at: 150)
        XCTAssertEqual(sessions, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path))
        send(.started, at: 200)
        send(.stopped(.byYou), at: 210)
        XCTAssertEqual(sessions.count, 1)
    }

    func testASessionThatStartedWhileOffIsLeftOut() {
        center.setOn(false, now: start)
        send(.started, at: 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path))
        center.setOn(true, now: start.addingTimeInterval(20))
        send(.stopped(.byYou), at: 30)
        XCTAssertEqual(sessions, [])
    }

    func testOffForgetsRowsWaitingForTheQueue() throws {
        try lock(queueFolder)
        send(.started, at: 0)
        send(.stopped(.byYou), at: 10)
        try unlock(queueFolder)
        center.setOn(false, now: start.addingTimeInterval(20))
        center.setOn(true, now: start)
        send(at: 30)
        XCTAssertEqual(sessions, [])
    }

    func testAFileThatCantBeDeletedWhenTurnedOffIsNeverReadAndGoesAtALaterRound() throws {
        send(.started, at: 0)
        try lock(sessionFolder)
        center.setOn(false, now: start.addingTimeInterval(10))
        XCTAssertTrue(center.deletePending, "the Stats screen says it's still to be deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessionFile.path))
        launch(at: 20)
        XCTAssertTrue(center.deletePending)
        // The clock set back, so the dates alone wouldn't keep it out.
        center.setOn(true, now: start.addingTimeInterval(-3_600))
        launch(at: 40)
        XCTAssertEqual(sessions, [], "on again before it could be deleted: still not read")
        try unlock(sessionFolder)
        launch(at: 45)
        XCTAssertEqual(sessions, [], "nor at a launch that could write again")
        try lock(sessionFolder)
        center.setOn(false, now: start.addingTimeInterval(50))
        try unlock(sessionFolder)
        send(at: 60)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path))
        XCTAssertFalse(center.deletePending)
        center.setOn(true, now: start.addingTimeInterval(-3_600))
        launch(at: 80)
        XCTAssertEqual(sessions, [])
    }

    func testAFileLeftFromWhenStatsWereOffIsDeletedAtLaunchUnread() {
        send(.started, at: 0)
        defaults.set(false, forKey: Stats.onKey) // off, and Tether ended before the file went
        launch(at: 10)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path))
        center.setOn(true, now: start.addingTimeInterval(20))
        send(at: 30)
        XCTAssertEqual(sessions, [])
    }

    func testTheScreensHearThatTheFileWentAtALaterRound() throws {
        send(.started, at: 0)
        try lock(sessionFolder)
        center.setOn(false, now: start.addingTimeInterval(10))
        try unlock(sessionFolder)
        var pendingAsTold: [Bool] = []
        center.willChange = { [unowned self] in pendingAsTold.append(center.deletePending) }
        send(at: 20)
        XCTAssertFalse(center.deletePending)
        XCTAssertEqual(pendingAsTold, [true], "told before it changed, once")
        send(at: 30)
        XCTAssertEqual(pendingAsTold.count, 1)
    }

    /// Unreadable while the note wasn't seen: the note seen later says nothing about what's on it.
    func testAnUnreadableCheckpointWithoutTheNewNoteIsNeverMadeIntoARow() throws {
        try XCTSkipIf(getuid() == 0, "root reads anything")
        send(.started, at: 0)
        defaults.removeObject(forKey: Stats.sharingNoteShownKey)
        for deletable in [true, false] {
            if !deletable {
                center.markNoteShown()
                send(.started, at: 50)
                defaults.removeObject(forKey: Stats.sharingNoteShownKey)
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sessionFile.path)
            if !deletable { try lock(sessionFolder) }
            launch(at: 100)
            try unlock(sessionFolder)
            if FileManager.default.fileExists(atPath: sessionFile.path) {
                try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: sessionFile.path)
            }
            center.markNoteShown()
            send(at: 200)
            XCTAssertEqual(sessions, [], "deletable \(deletable)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path), "deletable \(deletable)")
        }
    }

    func testACheckpointWithoutTheNewNoteIsNeverMadeIntoARow() throws {
        send(.started, at: 0)
        defaults.removeObject(forKey: Stats.sharingNoteShownKey)
        try lock(sessionFolder) // it can't be deleted yet
        launch(at: 100)
        XCTAssertFalse(recorder.holdsData)
        center.markNoteShown()
        try unlock(sessionFolder)
        send(at: 200)
        XCTAssertEqual(sessions, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile.path))
    }

    func testAVersionOrIOSTheServerDoesntTakeRecordsNothing() {
        recorder = StatsRecorder(center: center, url: sessionFile, source: nil, now: start)
        send(.started, at: 0)
        send(.stopped(.byYou), at: 10)
        recorder.day(devices: 1, expires: nil, now: start)
        XCTAssertEqual(center.rows, [])
    }

    func testOffHoldsNothingOfASessionAtOnceOrLater() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad, pc])
        XCTAssertTrue(recorder.holdsData)
        center.setOn(false, now: start.addingTimeInterval(20))
        XCTAssertFalse(recorder.holdsData, "at once")
        send(at: 30, connected: [ipad])
        send(.hotspotLost, at: 40)
        send(.started, at: 50)
        XCTAssertFalse(recorder.holdsData)
        send(.stopped(.byYou), at: 60)
        send(.started, at: 70)
        send(at: 80, connected: [ipad])
        XCTAssertFalse(recorder.holdsData, "nor of one that starts while off")
        center.setOn(true, now: start.addingTimeInterval(90))
        send(at: 100, connected: [ipad])
        XCTAssertFalse(recorder.holdsData, "nor once on again")
    }

    /// The counters run from launch, through time stats may have been off: only the session's share is kept.
    func testTheSessionFileHoldsNoRunningTotals() throws {
        send(.started, at: 0) {
            $0.traffic = 123_456_789_012
            $0.proxyTraffic = 987_654_321
            $0.sound = SoundCounts(interruptions: 4_141, gaveUp: 2_323)
        }
        send(at: 100) {
            $0.traffic = 125_456_789_012
            $0.proxyTraffic = 987_654_322
            $0.sound = SoundCounts(interruptions: 4_143, gaveUp: 2_324)
        }
        let file = String(decoding: try Data(contentsOf: sessionFile), as: UTF8.self)
        for total in ["123456789012", "125456789012", "987654321", "987654322", "4141", "4143", "2323", "2324"] {
            XCTAssertFalse(file.contains(total), "\(total) in \(file)")
        }
        launch(at: 200)
        XCTAssertEqual(sessions.map(\.data), [.from1To10GB])
        XCTAssertEqual(sessions.map(\.proxyUsed), [true])
        XCTAssertEqual(sessions.map(\.audioInterruptions), [2])
        XCTAssertEqual(sessions.map(\.keepaliveFailed), [true])
    }

    // MARK: A build with nowhere to send

    /// A build from source installed over a release: it records and queues nothing, and leaves what
    /// the release recorded for the release.
    func testABuildWithNowhereToSendRecordsNothing() throws {
        send(.started, at: 0)
        send(at: 70, connected: [ipad])
        let file = try Data(contentsOf: sessionFile)
        launch(at: 100, release: false)
        send(.started, at: 110)
        send(at: 120, connected: [ipad, pc])
        XCTAssertFalse(recorder.holdsData)
        send(.stopped(.byYou), at: 130)
        recorder.day(devices: 2, expires: nil, now: start.addingTimeInterval(140))
        XCTAssertEqual(center.rows, [])
        XCTAssertNil(defaults.stringArray(forKey: Stats.dayRowsKey))
        XCTAssertEqual(try Data(contentsOf: sessionFile), file)
        launch(at: 200)
        XCTAssertEqual(sessions.map(\.endReason), [.iosEnded], "the release's own")
        XCTAssertEqual(sessions.map(\.devicesPeak), [.one])
    }

    // MARK: Ended half way

    /// Ended between the queue taking a row and the session file being written: the next launch may
    /// queue that row again, and never tells the session as ended by iOS as well.
    func testAKillAsTheRowIsQueuedRepeatsItAtMost() throws {
        var atQueueWrite: Data?
        launch(queueWillSave: { [sessionFile] in atQueueWrite = try? Data(contentsOf: sessionFile) })
        send(.started, at: 0)
        send(.stopped(.byYou), at: 600)
        XCTAssertEqual(sessions.map(\.endReason), [.byYou])
        // The file as it was then is what a kill there leaves.
        if let atQueueWrite { try atQueueWrite.write(to: sessionFile) }
        launch(at: 700)
        XCTAssertEqual(sessions.map(\.endReason), [.byYou, .byYou])
        XCTAssertEqual(sessions.first, sessions.last)
    }

    func testARecoveredSessionDoesntPushAWaitingRowOut() throws {
        try lock(queueFolder)
        for number in 0..<5 {
            send(.started, at: Double(number) * 1_000)
            send(.stopped(.byYou), at: Double(number) * 1_000 + 10)
        }
        send(.started, at: 6_000)
        try unlock(queueFolder)
        launch(at: 6_100)
        XCTAssertEqual(sessions.map(\.endReason), [.byYou, .byYou, .byYou, .byYou, .byYou, .iosEnded])
    }

    /// The rows already waiting go to the queue before the recovered one joins them, also when the
    /// session file can't be rewritten.
    func testRecoveryHandsOverWaitingRowsBeforeItsOwnCanPushOneOut() throws {
        try lock(queueFolder)
        for number in 0..<5 {
            send(.started, at: Double(number) * 1_000)
            send(.stopped(.byYou), at: Double(number) * 1_000 + 10)
        }
        send(.started, at: 6_000)
        try unlock(queueFolder)
        try lock(sessionFolder)
        launch(at: 6_100)
        try unlock(sessionFolder)
        send(at: 6_200)
        XCTAssertEqual(sessions.map(\.endReason), [.byYou, .byYou, .byYou, .byYou, .byYou, .iosEnded])
    }

    // MARK: While sharing is gone

    /// The session ends when sharing went, so nothing after that is in its row, unless sharing comes back.
    func testWhatHappensWhileSharingIsGoneCountsOnlyIfItComesBack() {
        func lose(at start: TimeInterval) {
            send(.started, at: start)
            send(at: start + 10, connected: [ipad])
            send(.hotspotLost, at: start + 600)
            send(at: start + 660) {
                $0.sound = SoundCounts(interruptions: 5, gaveUp: 1)
                $0.dns = .quad9
                $0.vpnRule = true
                $0.ipv6Only = true
                $0.inBackground = true
                $0.traffic = 20_000_000_000
                $0.proxyTraffic = 1
            }
        }
        lose(at: 0)
        send(at: 800)
        lose(at: 1_000)
        send(.started, at: 1_700) {
            $0.sound = SoundCounts(interruptions: 5, gaveUp: 1)
            $0.dns = .quad9
            $0.vpnRule = true
            $0.traffic = 20_000_000_000
            $0.proxyTraffic = 1
        }
        send(.stopped(.byYou), at: 1_800) {
            $0.sound = SoundCounts(interruptions: 5, gaveUp: 1)
            $0.dns = .quad9
            $0.vpnRule = true
            $0.traffic = 20_000_000_000
            $0.proxyTraffic = 1
        }
        XCTAssertEqual(sessions.map(\.audioInterruptions), [0, 5])
        XCTAssertEqual(sessions.map(\.keepaliveFailed), [false, true])
        XCTAssertEqual(sessions.map(\.dns), [.cloudflare, .quad9])
        XCTAssertEqual(sessions.map(\.vpnRule), [false, true])
        XCTAssertEqual(sessions.map(\.ipv6Only), [false, false])
        XCTAssertEqual(sessions.map(\.data), [.under1GB, .from10To50GB])
        XCTAssertEqual(sessions.map(\.proxyUsed), [false, true])
    }

    func testADeviceThatWentWhileKeptOutIsNoDropAfterTheVPNReturns() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad, pc])
        send(at: 20, connected: [pc]) { $0.keptOut = true }
        send(at: 50, connected: [pc])
        send(at: 300, connected: [pc])
        send(.stopped(.byYou), at: 310)
        XCTAssertEqual(sessions.map(\.drops), [0])
    }

    func testADevicePausedAsTheGraceRunsOutIsNoDrop() {
        send(.started, at: 0)
        send(at: 10, connected: [ipad, pc])
        send(.hotspotLost, at: 20)
        send(at: 200) { $0.devices = [pc] }
        XCTAssertEqual(sessions.map(\.drops), [1], "the PC")
    }

    // MARK: The daily row

    func testOneRowADay() throws {
        recorder.day(devices: 4, expires: start.addingTimeInterval(5 * 86_400), now: start)
        recorder.day(devices: 4, expires: nil, now: start.addingTimeInterval(3_600))
        launch(at: 7_200)
        recorder.day(devices: 4, expires: nil, now: start.addingTimeInterval(7_200))
        XCTAssertEqual(days, [StatsDay(day: "2026-10-17", appVersion: "1.17.0", iosMajor: 26, iphoneFamily: "iPhone17",
                                       devicesSetUp: .threeToFive, daysUntilExpiry: .from4To7)])
        recorder.day(devices: 0, expires: nil, now: start.addingTimeInterval(12 * 3_600)) // midnight UTC
        XCTAssertEqual(days.map(\.day), ["2026-10-17", "2026-10-18"])
        XCTAssertEqual(days.last?.devicesSetUp, StatsSession.Devices.none)
        XCTAssertEqual(days.last?.daysUntilExpiry, .unknown)
    }

    func testAClockSetForwardAndBackMakesNoSecondRowForADay() {
        for offset in [0, 2, 0, 2, 1, 0] {
            recorder.day(devices: 1, expires: nil, now: start.addingTimeInterval(Double(offset) * 86_400))
        }
        XCTAssertEqual(days.map(\.day), ["2026-10-17", "2026-10-19", "2026-10-18"])
    }

    func testTheLast31DaysAreKept() {
        for offset in 0..<40 { recorder.day(devices: 1, expires: nil, now: start.addingTimeInterval(Double(offset) * 86_400)) }
        XCTAssertEqual(defaults.stringArray(forKey: Stats.dayRowsKey)?.count, 31)
    }

    func testNoDailyRowWhileTheSetupCantBeReadOrBeforeTheNote() {
        recorder.day(devices: nil, expires: nil, now: start)
        XCTAssertEqual(days, [])
        defaults.removeObject(forKey: Stats.sharingNoteShownKey)
        recorder.day(devices: 1, expires: nil, now: start)
        XCTAssertEqual(days, [])
        center.markNoteShown()
        recorder.day(devices: 1, expires: nil, now: start)
        XCTAssertEqual(days.count, 1)
    }

    func testOffAndOnTheSameDayMakesNoSecondRow() {
        recorder.day(devices: 1, expires: nil, now: start)
        center.setOn(false, now: start)
        recorder.day(devices: 1, expires: nil, now: start.addingTimeInterval(86_400))
        center.setOn(true, now: start)
        recorder.day(devices: 1, expires: nil, now: start)
        XCTAssertEqual(days, [], "deleted with the queue, and not made again")
        recorder.day(devices: 1, expires: nil, now: start.addingTimeInterval(86_400))
        XCTAssertEqual(days.map(\.day), ["2026-10-18"], "nothing was recorded for the day it was off")
    }

    func testADailyRowTheQueueCantTakeIsMadeAtALaterRound() throws {
        try lock(queueFolder)
        recorder.day(devices: 1, expires: nil, now: start)
        XCTAssertEqual(days, [])
        try unlock(queueFolder)
        recorder.day(devices: 1, expires: nil, now: start)
        XCTAssertEqual(days.count, 1)
    }
}
