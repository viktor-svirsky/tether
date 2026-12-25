import XCTest
@testable import TetherCore

/// Anonymous stats (#430, #431): what a row holds, and that nothing else can get into what's sent.
final class StatsTests: XCTestCase {
    /// 2026-10-17 12:00 UTC.
    static let now = Date(timeIntervalSince1970: 1_792_238_400)

    static func input(_ kind: StatsDiagnostic.Kind = .crash, stack: Data? = nil, hang: Double? = nil,
                      version: String = "1.15", os: String = "iPhone OS 26.1 (23B85)", device: String = "iPhone17,1") -> StatsDiagnostic.Input {
        StatsDiagnostic.Input(kind: kind, end: now, appVersion: version, osVersion: os, deviceType: device,
                              exceptionType: 1, exceptionCode: 2, signal: 11, hangSeconds: hang, callStackJSON: stack)
    }

    static func crash(day: String = "2026-10-17") -> StatsRow {
        var row = StatsDiagnostic(input())!
        row.day = day
        return .diagnostic(row)
    }

    static func exits(day: String = "2026-10-17") -> StatsRow {
        var row = StatsDailyExits(end: now, appVersion: "1.15", osVersion: "iPhone OS 26.1", deviceType: "iPhone17,1",
                                  background: .init(normal: 3, abnormal: 1, memoryPressure: 2), foreground: .init(normal: 1, watchdog: 1))!
        row.day = day
        return .dailyExits(row)
    }

    /// The fixture's session row, whose values Deno checks too.
    static func session(day: String = "2026-10-17") -> StatsSession {
        StatsSession(day: day, appVersion: "1.17.0", iosMajor: 26, iphoneFamily: "iPhone17", length: .thirtyMinutesTo2Hours,
                     endReason: .hotspotOff, devicesPeak: .two, drops: 2, dropsInCall: 1, dropsInBackground: 1, audioInterruptions: 1,
                     keepaliveFailed: false, serverRestarts: 0, handshakesRejected: false, tcpFailedShare: .under1, udpSendFailed: false,
                     proxyUsed: false, ipv6Only: false, vpnRule: true, dns: .cloudflare, data: .from1To10GB)
    }

    static func dayRow(day: String = "2026-10-17") -> StatsDay {
        StatsDay(day: day, appVersion: "1.17.0", iosMajor: 26, iphoneFamily: "iPhone17", devicesSetUp: .threeToFive, daysUntilExpiry: .from4To7)
    }

    /// server/supabase/functions/ingest/testdata/rows.json, which the function's tests read too.
    static func fixture() throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("server/supabase/functions/ingest/testdata/rows.json"))
    }

    /// The JSON with its keys sorted, so two that say the same compare equal, `true` apart from `1`.
    static func canonical(_ data: Data) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data),
                                                    options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }

    /// A tree as MetricKit writes it, with an address, a key MetricKit might add, and a path for a name.
    static let appleTree = Data("""
    {"callStackTree": {"callStackPerThread": true, "callStacks": [
      {"threadAttributed": false, "callStackRootFrames": [
        {"binaryName": "libsystem_kernel.dylib", "binaryUUID": "9a1f7b3c-0000-4000-8000-000000000001", "address": 7449128, "offsetIntoBinaryTextSegment": 512, "sampleCount": 1}]},
      {"threadAttributed": true, "callStackRootFrames": [
        {"binaryName": "Tether", "binaryUUID": "9A1F7B3C-0000-4000-8000-000000000002", "address": 4295000000, "offsetIntoBinaryTextSegment": 1234, "sampleCount": 1, "newKey": "10.0.0.7",
         "subFrames": [{"binaryName": "/private/var/containers/Bundle/Application/x/Tether.app/Tether", "binaryUUID": "not a uuid", "offsetIntoBinaryTextSegment": 99, "sampleCount": 1}]}]}
    ]}}
    """.utf8)

    // MARK: Where a row is from

    func testTheVersionIOSAndFamilyAreTheOnlyThingsKeptAboutTheIPhone() {
        XCTAssertTrue(Stats.isVersion("1.15"))
        XCTAssertTrue(Stats.isVersion("1.15.2"))
        for bad in ["1", "1.15 (66)", "v1.15", "1.15.2.1", "", "10.0.0.1"] {
            XCTAssertFalse(Stats.isVersion(bad), bad)
        }
        XCTAssertEqual(Stats.iosMajor("iPhone OS 26.1 (23B85)"), 26)
        XCTAssertEqual(Stats.iosMajor("27.0"), 27)
        XCTAssertNil(Stats.iosMajor("iPhone OS 18.6"), "older than Tether supports")
        XCTAssertNil(Stats.iosMajor("unknown"))
        XCTAssertEqual(Stats.iphoneFamily("iPhone17,1"), "iPhone17")
        XCTAssertEqual(Stats.iphoneFamily("iPhone9,3"), "iPhone9")
        XCTAssertEqual(Stats.iphoneFamily("arm64"), "other")
        XCTAssertEqual(Stats.iphoneFamily("Vik's iPhone"), "other")
    }

    func testTheDayIsTheUTCDayAndNothingFiner() {
        XCTAssertEqual(Stats.day(Self.now), "2026-10-17")
        XCTAssertEqual(Stats.day(Self.now.addingTimeInterval(12 * 3600 - 1)), "2026-10-17")
        XCTAssertEqual(Stats.day(Self.now.addingTimeInterval(12 * 3600)), "2026-10-18")
    }

    // MARK: Diagnostics

    func testADiagnosticKeepsItsNumbersAndAHangItsLengthAsABucket() throws {
        let crash = try XCTUnwrap(StatsDiagnostic(Self.input()))
        XCTAssertEqual(crash.day, "2026-10-17")
        XCTAssertEqual(crash.appVersion, "1.15")
        XCTAssertEqual(crash.iosMajor, 26)
        XCTAssertEqual(crash.iphoneFamily, "iPhone17")
        XCTAssertEqual(crash.exceptionType, 1)
        XCTAssertEqual(crash.exceptionCode, 2)
        XCTAssertEqual(crash.signal, 11)
        XCTAssertNil(crash.hangLength)
        let lengths: [(Double, StatsDiagnostic.HangLength)] = [(0.4, .under1s), (1, .oneTo3s), (2.9, .oneTo3s), (3, .threeTo10s), (10, .over10s), (300, .over10s)]
        for (seconds, bucket) in lengths {
            XCTAssertEqual(StatsDiagnostic(Self.input(.hang, hang: seconds))?.hangLength, bucket, "\(seconds) s")
        }
    }

    /// Run inside another app, such as LiveContainer, MetricKit reports on that app (#431).
    func testOnlyTethersOwnReportsAreKept() {
        let app = "com.vsvirskyi.phoneshare.AB12CD34EF"
        XCTAssertTrue(Stats.reportsOn(app, app: app))
        XCTAssertTrue(Stats.reportsOn(app + ".widgets", app: app))
        XCTAssertFalse(Stats.reportsOn("com.kdt.livecontainer.AB12CD34EF", app: app))
        XCTAssertFalse(Stats.reportsOn(app + "2", app: app))
        // Not known to be Tether's: not sent.
        XCTAssertFalse(Stats.reportsOn("", app: app))
        XCTAssertFalse(Stats.reportsOn(app, app: nil))
        XCTAssertFalse(Stats.reportsOn(".widgets", app: ""))
    }

    /// A host such as LiveContainer loads Tether from its own folders, and may pass its own identifier
    /// off as Tether's: only an app iOS installed sends reports.
    func testAnAppRunFromAHostsFoldersSendsNoReports() {
        let installed = "/private/var/containers/Bundle/Application/E63EEE1D-D380-4EB6-8C51-DE6BEC0EDF2A/Tether.app"
        let simulator = "/Users/a/Library/Developer/CoreSimulator/Devices/1/data/Containers/Bundle/Application/2/Tether.app"
        XCTAssertTrue(Stats.isInstalled(at: installed))
        XCTAssertTrue(Stats.isInstalled(at: simulator))
        for hosted in ["/private/var/mobile/Containers/Data/Application/1/Documents/Applications/Tether.app",
                       "/private/var/mobile/Containers/Shared/AppGroup/1/LiveContainer/Applications/Tether.app", ""] {
            XCTAssertFalse(Stats.isInstalled(at: hosted), hosted)
        }
    }

    /// What an earlier version queued may be another app's report, and a row doesn't say whose: none of it is read.
    func testAQueueFromBeforeTheFilterIsDeletedNotSent() throws {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }
        try FileManager.default.createDirectory(at: support.appendingPathComponent("Stats"), withIntermediateDirectories: true)
        let earlier = ["stats-queue.json", "Stats/stats-queue.json"].map { support.appendingPathComponent($0) }
        let current = StatsQueue.fileURL(in: support)
        for url in earlier + [current] { try Data("{}".utf8).write(to: url) }

        StatsQueue.deleteEarlier(in: support)

        XCTAssertEqual(earlier.map { FileManager.default.fileExists(atPath: $0.path) }, [false, false])
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))
    }

    func testARowFromAVersionOrIOSTheServerDoesntTakeIsntMade() {
        XCTAssertNil(StatsDiagnostic(Self.input(version: "1.15 (66)")))
        XCTAssertNil(StatsDiagnostic(Self.input(os: "iPhone OS 17.0")))
        XCTAssertNil(StatsDailyExits(end: Self.now, appVersion: "x", osVersion: "26.0", deviceType: "iPhone17,1", background: .init(), foreground: .init()))
    }

    func testAnExceptionNumberTooBigForTheServerIsLeftOut() throws {
        var input = Self.input()
        input.exceptionType = Int64(Int32.max) + 1
        input.signal = -1
        let row = try XCTUnwrap(StatsDiagnostic(input))
        XCTAssertNil(row.exceptionType)
        XCTAssertEqual(row.signal, -1)
    }

    // MARK: Call stacks

    func testACallStackKeepsUUIDsOffsetsAndPlainNamesOnly() throws {
        let stack = try XCTUnwrap(StatsCallStack(json: Self.appleTree))
        XCTAssertTrue(stack.callStackPerThread)
        XCTAssertEqual(stack.callStacks.map(\.threadAttributed), [true, false], "the thread the problem is in comes first")
        let top = try XCTUnwrap(stack.callStacks.first?.callStackRootFrames.first)
        XCTAssertEqual(top.binaryName, "Tether")
        XCTAssertEqual(top.binaryUUID, "9A1F7B3C-0000-4000-8000-000000000002")
        XCTAssertEqual(top.offsetIntoBinaryTextSegment, 1234)
        let sub = try XCTUnwrap(top.subFrames?.first)
        XCTAssertNil(sub.binaryName, "a path is left out")
        XCTAssertNil(sub.binaryUUID, "so is what isn't a UUID")
        XCTAssertEqual(sub.offsetIntoBinaryTextSegment, 99)
        XCTAssertEqual(stack.callStacks[1].callStackRootFrames.first?.binaryUUID, "9A1F7B3C-0000-4000-8000-000000000001", "upper case")
        let json = String(decoding: try Stats.encoder().encode(stack), as: UTF8.self)
        XCTAssertFalse(json.contains("address"))
        XCTAssertFalse(json.contains("newKey"))
        XCTAssertFalse(json.contains("10.0.0.7"))
        XCTAssertFalse(json.contains("/private"))
        XCTAssertTrue(stack.isValid, "and it's one the queue reads back")
    }

    func testOnlyAHangHasALength() {
        XCTAssertNil(StatsDiagnostic(Self.input(.crash, hang: 4))?.hangLength, "the server refuses one on anything else")
        XCTAssertEqual(StatsDiagnostic(Self.input(.hang, hang: 4))?.hangLength, .threeTo10s)
    }

    func testANameThatCouldReadAsAHostnameIsLeftOut() {
        XCTAssertEqual(StatsCallStack.binaryName("libswiftCore.dylib"), "libswiftCore.dylib")
        XCTAssertEqual(StatsCallStack.binaryName("UIKitCore"), "UIKitCore")
        for bad in ["evil.example.com", "10.0.0.1", "Tether app", "a/b", String(repeating: "x", count: 65)] {
            XCTAssertNil(StatsCallStack.binaryName(bad), bad)
        }
    }

    func testADeepOrWideStackStopsAtItsBudget() throws {
        func frame(_ depth: Int) -> [String: Any] {
            var item: [String: Any] = ["binaryUUID": UUID().uuidString, "offsetIntoBinaryTextSegment": depth, "sampleCount": 1]
            if depth > 0 { item["subFrames"] = [frame(depth - 1)] }
            return item
        }
        func count(_ frames: [StatsCallStack.Frame]) -> Int { frames.reduce(0) { $0 + 1 + count($1.subFrames ?? []) } }
        func depth(_ frames: [StatsCallStack.Frame]) -> Int { frames.map { 1 + depth($0.subFrames ?? []) }.max() ?? 0 }
        // 200 frames deep is past maxDepth, and still inside the nesting JSONSerialization reads.
        let threads = (0..<20).map { ["threadAttributed": $0 == 7, "callStackRootFrames": [frame(200)]] as [String: Any] }
        let data = try JSONSerialization.data(withJSONObject: ["callStackPerThread": true, "callStacks": threads])
        let stack = try XCTUnwrap(StatsCallStack(json: data))
        XCTAssertLessThanOrEqual(stack.callStacks.first.map { depth($0.callStackRootFrames) } ?? 0, StatsCallStack.maxDepth)
        XCTAssertTrue(stack.callStacks.first?.threadAttributed ?? false)
        XCTAssertLessThanOrEqual(stack.callStacks.reduce(0) { $0 + count($1.callStackRootFrames) }, StatsCallStack.frameBudget)
        XCTAssertTrue(stack.isValid, "a stack cut to its budget is read back")
        // One frame deeper, or one more frame, than a stack can be isn't.
        var deep = StatsCallStack.Frame(sampleCount: 1)
        for _ in 1..<StatsCallStack.maxDepth { deep = StatsCallStack.Frame(sampleCount: 1, subFrames: [deep]) }
        var tooDeepStack = stack
        tooDeepStack.callStacks = [.init(threadAttributed: true, callStackRootFrames: [deep])]
        XCTAssertTrue(tooDeepStack.isValid, "maxDepth deep")
        tooDeepStack.callStacks = [.init(threadAttributed: true, callStackRootFrames: [StatsCallStack.Frame(subFrames: [deep])])]
        XCTAssertFalse(tooDeepStack.isValid, "one deeper")
        var tooWide = stack
        tooWide.callStacks = [.init(threadAttributed: true, callStackRootFrames: Array(repeating: StatsCallStack.Frame(sampleCount: 1),
                                                                                         count: StatsCallStack.frameBudget + 1))]
        XCTAssertFalse(tooWide.isValid, "one frame over the budget")
        let row = try XCTUnwrap(StatsDiagnostic(Self.input(stack: data)))
        XCTAssertLessThan(try Stats.encoder().encode(row.callStack).count, 60_000, "under the server's 64 KB")

        // Deeper than JSONSerialization reads: the report still goes, without its stack.
        let tooDeep = try JSONSerialization.data(withJSONObject: ["callStacks": [["threadAttributed": true, "callStackRootFrames": [frame(300)]]]])
        let plain = try XCTUnwrap(StatsDiagnostic(Self.input(stack: tooDeep)))
        XCTAssertEqual(plain.kind, .crash)
    }

    func testAWideStackWithLongNamesKeepsFewerFramesToFitItsBytes() throws {
        // 300 threads of one frame each, every name 64 characters: within the frame budget, but about
        // 75 KB as JSON and more as the server's jsonb.
        let name = String(repeating: "A", count: 64)
        let threads = (0..<300).map { index in
            ["threadAttributed": index == 150,
             "callStackRootFrames": [["binaryName": name, "binaryUUID": UUID().uuidString,
                                      "offsetIntoBinaryTextSegment": (1 << 40) - 1, "sampleCount": 999_999]]] as [String: Any]
        }
        let data = try JSONSerialization.data(withJSONObject: ["callStackPerThread": true, "callStacks": threads])
        let whole = try XCTUnwrap(StatsCallStack(json: data, maxBytes: .max))
        XCTAssertGreaterThan(try Stats.encoder().encode(whole).count, StatsCallStack.maxBytes, "too big at the full budget")

        let stack = try XCTUnwrap(StatsCallStack(json: data))
        XCTAssertLessThanOrEqual(try Stats.encoder().encode(stack).count, StatsCallStack.maxBytes)
        XCTAssertTrue(stack.callStacks.first?.threadAttributed ?? false, "the thread the problem is in is kept")
        XCTAssertLessThan(stack.callStacks.count, 300)
        XCTAssertGreaterThan(stack.callStacks.count, 100, "cut in proportion, not to almost nothing")
        let row = try XCTUnwrap(StatsDiagnostic(Self.input(stack: data)))
        XCTAssertEqual(row.callStack, stack)
    }

    func testAStackWithNoFrameIsNone() {
        XCTAssertNil(StatsCallStack(json: Data("{}".utf8)))
        XCTAssertNil(StatsCallStack(json: Data("not json".utf8)))
        XCTAssertNil(StatsCallStack(json: Data(#"{"callStacks":[{"callStackRootFrames":[]}]}"#.utf8)))
    }

    // MARK: Encoding

    func testEveryRowRoundTripsWithItsType() throws {
        let rows = [Self.crash(), Self.exits(), .diagnostic(StatsDiagnostic(Self.input(.hang, stack: Self.appleTree, hang: 2))!)]
        let body = try Stats.body(rows)
        XCTAssertEqual(try JSONDecoder().decode(Stats.Batch.self, from: body).rows, rows)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let sent = try XCTUnwrap(json["rows"] as? [[String: Any]])
        XCTAssertEqual(sent.map { $0["type"] as? String }, ["diagnostic", "daily_exits", "diagnostic"])
        XCTAssertEqual(sent[1]["background"] as? [String: Int], ["normal": 3, "abnormal": 1, "watchdog": 0, "cpu_limit": 0, "memory_limit": 0,
                                                                "memory_pressure": 2, "suspended_with_locked_file": 0, "bad_access": 0,
                                                                "illegal_instruction": 0, "task_assertion_timeout": 0])
        XCTAssertEqual(sent[2]["hang_length"] as? String, "1-3s")
    }

    func testAnUnknownTypeIsntRead() {
        XCTAssertThrowsError(try JSONDecoder().decode(StatsRow.self, from: Data(#"{"type":"other"}"#.utf8)))
    }

    func testExitCountsAreClamped() throws {
        let row = try XCTUnwrap(StatsDailyExits(end: Self.now, appVersion: "1.15", osVersion: "26.0", deviceType: "iPhone17,1",
                                                background: .init(normal: -4, abnormal: 1_000_000), foreground: .init()))
        XCTAssertEqual(row.background.normal, 0)
        XCTAssertEqual(row.background.abnormal, StatsDailyExits.maxCount)
    }

    func testExitsFromADayThatSpansTwoVersionsAreLeftOut() {
        XCTAssertNil(StatsDailyExits(end: Self.now, appVersion: "1.15", osVersion: "26.0", deviceType: "iPhone17,1",
                                     background: .init(normal: 3), foreground: .init(), includesMultipleVersions: true),
                     "the exits can't be put down to either version")
        XCTAssertNotNil(StatsDailyExits(end: Self.now, appVersion: "1.15", osVersion: "26.0", deviceType: "iPhone17,1",
                                        background: .init(normal: 3), foreground: .init()))
    }

    // MARK: Session summaries and daily rows

    func testTheRowsSentMatchTheFixtureTheServerChecks() throws {
        let rows: [StatsRow] = [.session(Self.session(day: "2026-12-20")), .day(Self.dayRow(day: "2026-12-20"))]
        XCTAssertEqual(try Self.canonical(Stats.body(rows)), try Self.canonical(Self.fixture()))
        XCTAssertEqual(try JSONDecoder().decode(Stats.Batch.self, from: Self.fixture()).rows, rows, "and they're read back from the queue")
        XCTAssertTrue(rows.allSatisfy(\.isValid))
    }

    func testALengthIsARange() {
        let lengths: [(TimeInterval, StatsSession.Length)] = [(0, .under5Minutes), (299, .under5Minutes), (300, .from5To30Minutes),
                                                             (1_799, .from5To30Minutes), (1_800, .thirtyMinutesTo2Hours),
                                                             (7_199, .thirtyMinutesTo2Hours), (7_200, .from2To6Hours),
                                                             (21_599, .from2To6Hours), (21_600, .over6Hours), (-100, .under5Minutes)]
        for (seconds, length) in lengths { XCTAssertEqual(StatsSession.Length(seconds: seconds), length, "\(seconds) s") }
    }

    func testDeviceCountsDataAndFailedConnectionsAreRanges() {
        let devices: [(Int, StatsSession.Devices)] = [(0, .none), (1, .one), (2, .two), (3, .threeToFive), (5, .threeToFive), (6, .sixOrMore), (200, .sixOrMore)]
        for (count, range) in devices { XCTAssertEqual(StatsSession.Devices(count: count), range, "\(count)") }
        let data: [(UInt64, StatsSession.DataUsed)] = [(0, .under1GB), (999_999_999, .under1GB), (1_000_000_000, .from1To10GB),
                                                       (9_999_999_999, .from1To10GB), (10_000_000_000, .from10To50GB),
                                                       (49_999_999_999, .from10To50GB), (50_000_000_000, .over50GB), (.max, .over50GB)]
        for (bytes, range) in data { XCTAssertEqual(StatsSession.DataUsed(bytes: bytes), range, "\(bytes)") }
        let shares: [(UInt64, UInt64, StatsSession.FailedShare)] = [(0, 0, .none), (0, 100, .none), (5, 0, .none), (1, 1_000, .under1),
                                                                   (1, 100, .from1To10), (10, 100, .from1To10), (11, 100, .over10),
                                                                   (.max, .max, .over10)]
        for (failed, tried, share) in shares { XCTAssertEqual(StatsSession.FailedShare(failed: failed, tried: tried), share, "\(failed) of \(tried)") }
    }

    func testDaysUntilExpiryAreARangeOrUnknown() {
        func days(_ n: Double?) -> StatsDay.Expiry { StatsDay.Expiry(expires: n.map { Self.now.addingTimeInterval($0 * 86_400) }, now: Self.now) }
        XCTAssertEqual(days(nil), .unknown, "no profile, or one past its date at launch")
        XCTAssertEqual(days(-1), .unknown)
        XCTAssertEqual(days(0), .unknown)
        XCTAssertEqual(days(0.1), .from0To1)
        XCTAssertEqual(days(1.99), .from0To1)
        XCTAssertEqual(days(2), .from2To3)
        XCTAssertEqual(days(3.99), .from2To3)
        XCTAssertEqual(days(4), .from4To7)
        XCTAssertEqual(days(7.99), .from4To7)
        XCTAssertEqual(days(8), .over7)
        XCTAssertEqual(days(365), .over7)
    }

    func testEveryDNSChoiceHasItsOwnWordOnTheServer() {
        XCTAssertEqual(DNSChoice.allCases.map { StatsSession.DNS($0).rawValue },
                       ["cloudflare", "cloudflare_malware", "quad9", "adguard", "controld", "other"])
    }

    func testARowTheServerWouldRefuseIsntValid() {
        func broken(_ change: (inout StatsSession) -> Void) -> Bool {
            var row = Self.session()
            change(&row)
            return StatsRow.session(row).isValid
        }
        XCTAssertTrue(broken { _ in })
        XCTAssertFalse(broken { $0.day = "today" })
        XCTAssertFalse(broken { $0.appVersion = "10.0.0.7" })
        XCTAssertFalse(broken { $0.iosMajor = 18 })
        XCTAssertFalse(broken { $0.iphoneFamily = "Vik's iPhone" })
        for count in [-1, 51] {
            XCTAssertFalse(broken { $0.drops = count; $0.dropsInCall = 0; $0.dropsInBackground = 0 })
            XCTAssertFalse(broken { $0.audioInterruptions = count })
            XCTAssertFalse(broken { $0.serverRestarts = count })
        }
        XCTAssertFalse(broken { $0.dropsInCall = 3 }, "more than all drops")
        XCTAssertFalse(broken { $0.dropsInBackground = 3 })
        var day = Self.dayRow()
        day.appVersion = "x"
        XCTAssertFalse(StatsRow.day(day).isValid)
    }

    /// Every string in a session or day row is one of its enum's words, the day, the version or the
    /// family, and no number is over 50 but the iOS major: nothing else, no exact time, fits.
    func testASessionOrDayRowHoldsOnlyKnownWordsAndSmallNumbers() throws {
        var row = Self.session()
        (row.drops, row.dropsInCall, row.dropsInBackground, row.audioInterruptions, row.serverRestarts) = (50, 50, 50, 50, 50)
        let body = try Stats.body([.session(row), .day(Self.dayRow())])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        for item in try XCTUnwrap(object["rows"] as? [[String: Any]]) {
            for (key, value) in item {
                XCTAssertTrue(Self.allowedKeys.contains(key), key)
                if let text = value as? String {
                    XCTAssertTrue(Self.knownWords[key]?.contains(text) == true, "\(key): \(text)")
                } else {
                    let number = try XCTUnwrap(value as? NSNumber, key)
                    XCTAssertTrue(number.doubleValue <= (key == "ios_major" ? 40 : 50) && number.doubleValue >= 0, "\(key): \(number)")
                }
            }
        }
    }

    static let knownWords: [String: Set<String>] = [
        "type": ["session", "day"], "day": ["2026-10-17"], "app_version": ["1.17.0"], "iphone_family": ["iPhone17"],
        "length": Set(StatsSession.Length.allCases.map(\.rawValue)),
        "end_reason": ["hotspot_off", "idle", "low_battery", "by_you", "unplugged", "ios_ended", "unknown"],
        "devices_peak": ["0", "1", "2", "3-5", "6+"], "devices_set_up": ["0", "1", "2", "3-5", "6+"],
        "tcp_failed_share": ["none", "lt1", "1-10", "gt10"],
        "dns": ["cloudflare", "cloudflare_malware", "quad9", "adguard", "controld", "other"],
        "data": ["lt1g", "1-10g", "10-50g", "gt50g"],
        "days_until_expiry": ["0-1", "2-3", "4-7", "gt7", "unknown"],
    ]

    func testAnEndReasonSaysWhatTheServerTakes() {
        XCTAssertEqual(Set(StatsSession.EndReason.allCases.map(\.rawValue)), Self.knownWords["end_reason"])
    }

    func testSessionAndDayRowsSayWhatTheyHold() {
        XCTAssertEqual(StatsRow.session(Self.session()).title(now: Self.now), "Sharing session, today")
        XCTAssertEqual(StatsRow.session(Self.session()).summary, "30 min to 2 h · 2 devices · stopped: hotspot off · 2 drops · DNS: Cloudflare")
        var one = Self.session()
        (one.devicesPeak, one.drops, one.endReason, one.dns) = (.one, 1, .iosEnded, .controlD)
        XCTAssertEqual(StatsRow.session(one).summary, "30 min to 2 h · 1 device · stopped: iOS ended it · 1 drop · DNS: Control D")
        XCTAssertEqual(StatsRow.day(Self.dayRow(day: "2026-10-16")).title(now: Self.now), "Day row, yesterday")
        XCTAssertEqual(StatsRow.day(Self.dayRow()).summary, "Tether 1.17.0 · iOS 26 · iPhone17 · 3 to 5 devices set up")
        var alone = Self.dayRow()
        alone.devicesSetUp = .one
        XCTAssertEqual(StatsRow.day(alone).summary, "Tether 1.17.0 · iOS 26 · iPhone17 · 1 device set up")
    }

    // MARK: Nothing else gets in (#430's done-when)

    static let allowedKeys: Set<String> = [
        "rows", "type", "day", "app_version", "ios_major", "iphone_family", "kind", "exception_type", "exception_code", "signal",
        "hang_length", "call_stack", "background", "foreground",
        "normal", "abnormal", "watchdog", "cpu_limit", "memory_limit", "memory_pressure", "suspended_with_locked_file", "bad_access",
        "illegal_instruction", "task_assertion_timeout",
        "callStackPerThread", "callStacks", "threadAttributed", "callStackRootFrames", "binaryName", "binaryUUID",
        "offsetIntoBinaryTextSegment", "sampleCount", "subFrames",
        "length", "end_reason", "devices_peak", "drops", "drops_in_call", "drops_in_background", "audio_interruptions",
        "keepalive_failed", "server_restarts", "handshakes_rejected", "tcp_failed_share", "udp_send_failed", "proxy_used",
        "ipv6_only", "vpn_rule", "dns", "data", "devices_set_up", "days_until_expiry",
    ]

    static let hostile = ["10.0.0.7", "172.20.10.2", "192.168.1.1:51820", "fe80::1", "2001:db8::7", "::ffff:10.0.0.1",
                          "evil.example.com", "vik-iphone.local", "Vik's iPhone", "https://example.com/x?y=1",
                          "wg0: handshake from 10.0.0.9", String(repeating: "A", count: 5_000), "\u{0}", "\"},{\"x\":1",
                          "iPhone17,1 10.1.1.1", "../../etc/passwd"]

    /// Every input MetricKit hands over, filled with addresses, hostnames and long strings: what's
    /// encoded holds only allowlisted keys, and nothing that reads as an IP address or a hostname.
    func testHostileInputsNeverReachWhatsSent() throws {
        var generator = SystemRandomNumberGenerator()
        for round in 0..<300 {
            func pick() -> String { Self.hostile.randomElement(using: &generator)! }
            var frames: [[String: Any]] = []
            for _ in 0..<Int.random(in: 1...5, using: &generator) {
                frames.append(["binaryName": Bool.random() ? pick() : "Tether", "binaryUUID": Bool.random() ? pick() : UUID().uuidString,
                               "address": pick(), pick(): pick(), "offsetIntoBinaryTextSegment": Bool.random() ? pick() as Any : 12 as Any,
                               "sampleCount": Bool.random() ? true as Any : 1 as Any, "subFrames": [["binaryName": pick(), "hostname": pick()]]])
            }
            let tree = try JSONSerialization.data(withJSONObject: ["callStackTree": ["callStackPerThread": pick(), pick(): pick(),
                                                                                     "callStacks": [["threadAttributed": true, "callStackRootFrames": frames, "ip": pick()]]]])
            var rows: [StatsRow] = []
            for kind in StatsDiagnostic.Kind.allCases {
                let input = StatsDiagnostic.Input(kind: kind, end: Self.now, appVersion: round % 3 == 0 ? pick() : "1.15",
                                                  osVersion: round % 5 == 0 ? pick() : "iPhone OS 26.\(round % 4) (\(pick()))",
                                                  deviceType: round % 2 == 0 ? pick() : "iPhone17,1",
                                                  exceptionType: Int64.random(in: .min ... .max, using: &generator),
                                                  exceptionCode: Int64.random(in: .min ... .max, using: &generator),
                                                  signal: 11, hangSeconds: Double.random(in: -10...1000, using: &generator), callStackJSON: tree)
                if let row = StatsDiagnostic(input) {
                    XCTAssertTrue(row.isValid, "round \(round): what's made from MetricKit is read back from the queue")
                    rows.append(.diagnostic(row))
                }
            }
            if let exits = StatsDailyExits(end: Self.now, appVersion: round % 3 == 0 ? pick() : "1.15", osVersion: pick() + " 26.0",
                                           deviceType: pick(), background: .init(abnormal: .max), foreground: .init(normal: .min)) {
                rows.append(.dailyExits(exits))
            }
            let body = try Stats.body(rows)
            let object = try JSONSerialization.jsonObject(with: body)
            try Self.check(object, path: "round \(round)")
            for value in Self.hostile where value.count > 3 {
                XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(value), "round \(round): \(value)")
            }
        }
    }

    /// Only allowlisted keys, and no string that reads as an IP address or a hostname.
    static func check(_ value: Any, path: String) throws {
        switch value {
        case let object as [String: Any]:
            for (key, value) in object {
                XCTAssertTrue(allowedKeys.contains(key), "\(path): key \(key)")
                try check(value, path: "\(path).\(key)")
            }
        case let list as [Any]:
            for item in list { try check(item, path: path) }
        case let text as String:
            XCTAssertFalse(text.range(of: #"\d{1,3}(\.\d{1,3}){3}"#, options: .regularExpression) != nil, "\(path): \(text) reads as an IPv4 address")
            XCTAssertFalse(text.contains(":"), "\(path): \(text) could be an IPv6 address")
            let hostname = text.range(of: #"[A-Za-z0-9-]+\.[A-Za-z]{2,}"#, options: .regularExpression) != nil
            XCTAssertFalse(hostname && !text.hasSuffix(".dylib"), "\(path): \(text) reads as a hostname")
            XCTAssertLessThanOrEqual(text.count, 64, "\(path): a long string")
        default:
            break
        }
    }

    // MARK: The Stats screen's words

    func testEachRowSaysWhatItIsAndWhen() {
        XCTAssertEqual(Self.crash().title(now: Self.now), "Crash, today")
        XCTAssertEqual(Self.exits(day: "2026-10-16").title(now: Self.now), "Day's exits, yesterday")
        XCTAssertEqual(Self.crash(day: "2026-10-03").title(now: Self.now, locale: Locale(identifier: "en_US")), "Crash, October 3")
        XCTAssertEqual(Self.crash().summary, "Tether 1.15 · iOS 26 · iPhone17")
        XCTAssertEqual(StatsRow.diagnostic(StatsDiagnostic(Self.input(.hang, hang: 4))!).summary, "Tether 1.15 · iOS 26 · iPhone17 · 3 to 10 s")
        XCTAssertEqual(Self.exits().summary, "Tether 1.15 · iOS 26 · iPhone17 · 8 exits, 4 unexpected")
    }
}
