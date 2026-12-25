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
        XCTAssertThrowsError(try JSONDecoder().decode(StatsRow.self, from: Data(#"{"type":"session"}"#.utf8)))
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

    // MARK: Nothing else gets in (#430's done-when)

    static let allowedKeys: Set<String> = [
        "rows", "type", "day", "app_version", "ios_major", "iphone_family", "kind", "exception_type", "exception_code", "signal",
        "hang_length", "call_stack", "background", "foreground",
        "normal", "abnormal", "watchdog", "cpu_limit", "memory_limit", "memory_pressure", "suspended_with_locked_file", "bad_access",
        "illegal_instruction", "task_assertion_timeout",
        "callStackPerThread", "callStacks", "threadAttributed", "callStackRootFrames", "binaryName", "binaryUUID",
        "offsetIntoBinaryTextSegment", "sampleCount", "subFrames",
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
        XCTAssertEqual(Self.crash(day: "2026-10-03").title(now: Self.now), "Crash, October 3")
        XCTAssertEqual(Self.crash().summary, "Tether 1.15 · iOS 26 · iPhone17")
        XCTAssertEqual(StatsRow.diagnostic(StatsDiagnostic(Self.input(.hang, hang: 4))!).summary, "Tether 1.15 · iOS 26 · iPhone17 · 3 to 10 s")
        XCTAssertEqual(Self.exits().summary, "Tether 1.15 · iOS 26 · iPhone17 · 8 exits, 4 unexpected")
    }
}
