import Network
import XCTest
@testable import TetherCore

/// The queue on the iPhone, the switch, and the daily send (#431).
@MainActor
final class StatsSenderTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private let now = StatsTests.now
    private let config = StatsConfig(url: "https://example.supabase.co/functions/v1/ingest", key: "sb_publishable_test")!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("StatsSenderTests-\(UUID().uuidString)")
        defaults = UserDefaults(suiteName: "StatsSenderTests")
        defaults.removePersistentDomain(forName: "StatsSenderTests")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: "StatsSenderTests")
    }

    private var queue: StatsQueue { StatsQueue(url: directory.appendingPathComponent("stats-queue.json")) }

    private func center(_ transport: FakeStatsTransport = FakeStatsTransport(), nowhereToSend: Bool = false) -> StatsCenter {
        StatsCenter(defaults: defaults, queue: queue, config: nowhereToSend ? nil : config, appVersion: "1.15", transport: transport, now: now)
    }

    // MARK: The queue

    func testTheQueueKeepsRowsInOrderAndTakesAwayWhatWasSent() throws {
        let crash = StatsTests.crash(), exits = StatsTests.exits()
        try queue.append([crash, exits], now: now)
        XCTAssertEqual(queue.load(), [crash, exits])
        try queue.append([crash], now: now)
        XCTAssertEqual(try queue.remove([crash], now: now), [exits, crash], "one of the two crashes, the older")
        XCTAssertEqual(try queue.remove([exits, crash], now: now), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.url.path), "an empty queue is no file")
    }

    func testRowsOnTheFileThatTheAppCouldntHaveMadeArentReadBack() throws {
        // The file is the app's own, but nothing on it goes out without the checks a new row gets.
        let good = StatsRow.diagnostic(try XCTUnwrap(StatsDiagnostic(StatsTests.input(stack: StatsTests.appleTree))))
        guard case let .diagnostic(base) = good else { return XCTFail("a diagnostic") }
        var named = base, lower = base, negative = base, noThreads = base, hung = base, wide = base
        named.callStack?.callStacks[0].callStackRootFrames[0].binaryName = "10.0.0.7"
        lower.callStack?.callStacks[0].callStackRootFrames[0].binaryUUID = "9a1f7b3c-0000-4000-8000-000000000002"
        negative.callStack?.callStacks[0].callStackRootFrames[0].offsetIntoBinaryTextSegment = -1
        noThreads.callStack?.callStacks = []
        hung.hangLength = .over10s
        wide.signal = Int(Int32.max) + 1
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Stats.body([named, lower, negative, noThreads, hung, wide].map(StatsRow.diagnostic) + [good]).write(to: queue.url)
        XCTAssertEqual(queue.load(), [good])
        XCTAssertFalse(String(decoding: try Stats.body(queue.load()), as: UTF8.self).contains("10.0.0.7"))
    }

    func testTheQueueIsLeftOutOfBackups() throws {
        try queue.append([StatsTests.crash()], now: now)
        XCTAssertEqual(try queue.url.deletingLastPathComponent().resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true,
                       "the folder, which leaves out what's in it")
        XCTAssertEqual(try queue.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        try queue.append([StatsTests.exits()], now: now)
        XCTAssertEqual(try queue.url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true,
                       "and still after the next write, which is a new file")
    }

    func testAMarkThatDoesntMatchTheFilesFrontIsDroppedAndNothingIsTakenOff() async throws {
        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport)
        stats.markNoteShown()
        let crash = StatsTests.crash(), exits = StatsTests.exits()
        stats.add([crash, exits], now: now)
        defaults.set(StatsCenter.sentMark([exits]), forKey: Stats.sentNotRemovedKey)
        XCTAssertFalse(stats.isDue(now: now), "nothing goes while a mark stands")
        stats.expire(now: now)
        XCTAssertNil(defaults.string(forKey: Stats.sentNotRemovedKey))
        XCTAssertEqual(queue.load(), [crash, exits], "the front isn't the marked batch, so it stays")
        let result = await stats.send(now: now)
        XCTAssertEqual(result, .sent(rows: 2))
    }

    func testRowsOlderThan14DaysAreDroppedUnsent() throws {
        try queue.append([StatsTests.crash(day: "2026-10-02"), StatsTests.crash(day: "2026-10-03"), StatsTests.exits()], now: now)
        XCTAssertEqual(queue.load().map(\.day), ["2026-10-03", "2026-10-17"])
    }

    func testRowsThatExpireWhileWaitingAreNeitherSentNorKept() async throws {
        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        let later = now.addingTimeInterval(16 * 86_400)
        let relaunched = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15", transport: transport, now: later)
        XCTAssertEqual(relaunched.rows, [], "gone at the next launch")
        let result = await stats.send(now: later)
        XCTAssertEqual(result, .notDue, "and from a center that was already running")
        XCTAssertEqual(stats.rows, [])
        XCTAssertEqual(transport.bodies.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.url.path))
    }

    func testAnOlderRowBehindANewerOneStillExpires() async throws {
        // MetricKit can hand over an older report after a newer one, so the queue isn't in day order.
        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash(day: "2026-10-17"), StatsTests.crash(day: "2026-10-03")], now: now)
        XCTAssertEqual(stats.rows.map(\.day), ["2026-10-17", "2026-10-03"], "both still inside 14 days")
        let nextDay = now.addingTimeInterval(86_400)
        let result = await stats.send(now: nextDay)
        XCTAssertEqual(result, .sent(rows: 1), "the newer one alone")
        let body = try XCTUnwrap(transport.bodies.first)
        let sent = try JSONDecoder().decode(Stats.Batch.self, from: body)
        XCTAssertEqual(sent.rows.map(\.day), ["2026-10-17"])
        XCTAssertEqual(stats.rows, [])
        XCTAssertEqual(queue.load(), [])
    }

    func testRemovingWhatWasSentTakesOnlyItsRowsAtTheFrontThenTrims() throws {
        let a = StatsTests.crash(), b = StatsTests.exits(), old = StatsTests.crash(day: "2026-10-02")
        // Sent [a, b]; meanwhile a row just like a, and one already too old, came in untrimmed.
        try queue.append([a, b], now: now)
        try queue.append([a, old], now: now, trim: false)
        XCTAssertEqual(queue.load(), [a, b, a, old])
        XCTAssertEqual(try queue.remove([a, b], now: now), [a], "the new one stays, the old one goes")
        // A front that isn't the batch: nothing that isn't it goes.
        XCTAssertEqual(try queue.remove([b], now: now), [a])
    }

    func testARowJustLikeOneOnItsWayStaysAndTheCapsWaitForTheSend() async {
        let transport = FakeStatsTransport(statuses: [200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        let crash = StatsTests.crash()
        stats.add([crash], from: now, now: now)
        async let result = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        stats.add([crash, StatsTests.crash(day: "2026-10-02")], from: now, now: now)
        XCTAssertEqual(stats.rows.count, 3, "nothing trimmed while it's on its way")
        stats.expire(now: now)
        XCTAssertEqual(stats.rows.count, 3)
        transport.release()
        let answer = await result
        XCTAssertEqual(answer, .sent(rows: 1))
        XCTAssertEqual(stats.rows, [crash], "the new one, and the old one gone")
        XCTAssertEqual(queue.load(), [crash])
    }

    func testSizesAddUpToTheBody() throws {
        let rows = [StatsTests.crash(), StatsTests.exits(), StatsTests.crash(day: "2026-10-16")]
        for n in 0...rows.count {
            XCTAssertEqual(Stats.bodySize(Stats.sizes(Array(rows.prefix(n)))), try Stats.body(Array(rows.prefix(n))).count)
        }
    }

    func testAtMost200RowsTheNewestKept() throws {
        let rows = (0..<230).map { StatsTests.crash(day: $0 < 30 ? "2026-10-10" : "2026-10-17") }
        try queue.append(rows, now: now)
        let kept = queue.load()
        XCTAssertEqual(kept.count, StatsQueue.maxRows)
        XCTAssertEqual(Set(kept.map(\.day)), ["2026-10-17"])
    }

    func testAtMost256KBTheNewestKept() throws {
        func frame(_ i: Int) -> [String: Any] { ["binaryName": "Frame\(i)", "binaryUUID": UUID().uuidString, "offsetIntoBinaryTextSegment": i, "sampleCount": 1] }
        let tree = try JSONSerialization.data(withJSONObject: ["callStacks": [["threadAttributed": true, "callStackRootFrames": (0..<400).map(frame)]]])
        let big = StatsRow.diagnostic(StatsDiagnostic(StatsTests.input(stack: tree))!)
        try queue.append(Array(repeating: big, count: 12) + [StatsTests.exits()], now: now)
        let kept = queue.load()
        XCTAssertLessThanOrEqual(try Stats.body(kept).count, StatsQueue.maxBytes)
        XCTAssertEqual(kept.last, StatsTests.exits(), "the newest stays")
        XCTAssertLessThan(kept.count, 13)
    }

    func testAnUnreadableOrForeignFileIsAnEmptyQueue() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: queue.url)
        XCTAssertEqual(queue.load(), [])
        try Data(#"{"rows":[{"type":"diagnostic","day":"2026-10-17","app_version":"10.0.0.1","ios_major":26,"iphone_family":"iPhone17","kind":"crash"}]}"#.utf8).write(to: queue.url)
        XCTAssertEqual(queue.load(), [], "a row in a form the server doesn't take isn't kept")
    }

    // MARK: The switch

    func testAReportAboutTimeBeforeStatsWereOnIsDropped() {
        let stats = center()
        XCTAssertEqual(stats.onSince, now, "on since the first launch that saw it on")
        stats.add([StatsTests.crash()], from: now.addingTimeInterval(-3_600), now: now)
        XCTAssertEqual(stats.rows, [], "from an hour before")
        stats.add([StatsTests.crash()], from: now.addingTimeInterval(60), now: now)
        XCTAssertEqual(stats.rows.count, 1)

        stats.setOn(false, now: now.addingTimeInterval(120))
        XCTAssertNil(stats.onSince)
        let back = now.addingTimeInterval(7_200)
        stats.setOn(true, now: back)
        XCTAssertEqual(stats.onSince, back)
        stats.add([StatsTests.crash()], from: back.addingTimeInterval(-60), now: back)
        XCTAssertEqual(stats.rows, [], "a report that covers time while it was off")
        stats.add([StatsTests.crash()], from: back.addingTimeInterval(60), now: back)
        XCTAssertEqual(stats.rows.count, 1)

        let relaunched = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15",
                                     transport: FakeStatsTransport(), now: back.addingTimeInterval(86_400))
        XCTAssertEqual(relaunched.onSince, back, "a relaunch keeps it")
    }

    func testItIsOnUntilTurnedOff() {
        XCTAssertTrue(Stats.isOn(in: defaults))
        defaults.set(false, forKey: Stats.onKey)
        XCTAssertFalse(Stats.isOn(in: defaults))
    }

    func testOffDeletesTheQueueAndTheLastSendAndKeepsNothingMore() async throws {
        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        await stats.send(now: now)
        stats.add([StatsTests.exits()], now: now)
        XCTAssertNotNil(stats.lastSent)
        stats.setOn(false)
        XCTAssertEqual(stats.rows, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.url.path))
        XCTAssertNil(stats.lastSent)
        XCTAssertEqual(stats.lastSentRows, 0)
        stats.add([StatsTests.crash()], now: now)
        XCTAssertEqual(stats.rows, [], "nothing is kept while off")
        XCTAssertEqual(queue.load(), [])
        stats.setOn(true)
        XCTAssertEqual(stats.rows, [], "on again starts empty")
        XCTAssertTrue(stats.noteShown, "the note was seen, so it doesn't come back")
    }

    func testAQueueLeftFromWhenItWasOffIsDeletedAtLaunch() throws {
        try queue.append([StatsTests.crash()], now: now)
        defaults.set(false, forKey: Stats.onKey)
        XCTAssertEqual(center().rows, [])
        XCTAssertEqual(queue.load(), [])
    }

    /// The note says more now, so it has flags of its own: whatever an earlier version saved, the new
    /// note shows again, nothing about sharing is recorded until it has, and an opt-out stays.
    func testEveryUpdateShowsTheNewNoteAgainAndKeepsTheSwitch() {
        for shown in [false, true] {
            for dismissed in [false, true] {
                for on: Bool? in [nil, true, false] {
                    defaults.removePersistentDomain(forName: "StatsSenderTests")
                    if shown { defaults.set(true, forKey: "stats.noteShown") }
                    if dismissed { defaults.set(true, forKey: "stats.noteDismissed") }
                    if let on { defaults.set(on, forKey: "stats.on") }
                    let stats = center()
                    let was = "shown \(shown), dismissed \(dismissed), on \(String(describing: on))"
                    XCTAssertEqual(stats.isOn, on ?? true, was)
                    XCTAssertEqual(stats.noteShown, shown, "rows of the first kinds keep their gate, \(was)")
                    XCTAssertFalse(stats.sharingNoteShown, was)
                    XCTAssertFalse(stats.noteDismissed, was)
                }
            }
        }
    }

    func testTheNewNoteSeenOrAnsweredIsKept() {
        let stats = center()
        stats.markNoteShown()
        XCTAssertTrue(stats.noteShown)
        XCTAssertTrue(stats.sharingNoteShown)
        XCTAssertFalse(stats.noteDismissed, "seen isn't answered")
        stats.dismissNote()
        XCTAssertTrue(center().noteDismissed)

        defaults.removePersistentDomain(forName: "StatsSenderTests")
        center().dismissNote()
        XCTAssertTrue(center().sharingNoteShown, "answered is seen, however quickly")
        XCTAssertTrue(center().noteShown)
    }

    func testAddSaysWhatBecameOfTheRows() {
        let stats = center()
        XCTAssertEqual(stats.add([StatsTests.crash()], now: now), .stored)
        XCTAssertEqual(stats.add([StatsTests.crash()], from: now.addingTimeInterval(-60), now: now), .discarded, "before stats were on")
        XCTAssertEqual(stats.add([StatsTests.crash(day: "2026-10-02")], now: now), .discarded, "older than 14 days")
        XCTAssertEqual(stats.add([StatsTests.crash(day: "x")], now: now), .discarded, "not a row the server takes")
        XCTAssertEqual(stats.rows.count, 1)
        stats.setOn(false, now: now)
        XCTAssertEqual(stats.add([StatsTests.crash()], now: now), .discarded, "off")
    }

    func testRowsTheFileCantTakeAreToBeTriedAgain() throws {
        let stats = center()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try readOnlyFolder()
        XCTAssertEqual(stats.add([StatsTests.crash()], now: now), .retryLater)
        try writable()
        XCTAssertEqual(stats.add([StatsTests.crash()], now: now), .stored)
    }

    /// Whatever put them on the file, rows about sharing and days don't go before the note that tells
    /// of them was seen, and the rows of the first kinds go as before.
    func testRowsAboutSharingWaitForTheirNoteWhateverTheQueueHolds() async throws {
        try queue.append([.session(StatsTests.session()), StatsTests.crash(), .day(StatsTests.dayRow()), StatsTests.exits()], now: now)
        defaults.set(true, forKey: "stats.noteShown")
        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport)
        let result = await stats.send(now: now)
        XCTAssertEqual(result, .sent(rows: 2))
        XCTAssertEqual(transport.bodies, [try Stats.body([StatsTests.crash(), StatsTests.exits()])])
        XCTAssertEqual(stats.rows, [])
        XCTAssertEqual(queue.load(), [])
    }

    func testARetryLeavesOutRowsAboutSharingOnceTheirNoteIsntSeen() async throws {
        let transport = FakeStatsTransport(statuses: [500, 200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash(), .session(StatsTests.session())], now: now)
        _ = await stats.send(now: now)
        defaults.removeObject(forKey: "stats.sharingNoteShown")
        let result = await stats.send(now: now.addingTimeInterval(3_600))
        XCTAssertEqual(result, .sent(rows: 1))
        XCTAssertEqual(transport.bodies.last, try Stats.body([StatsTests.crash()]))
        // The same token: the server may have taken the batch and lost only its answer.
        XCTAssertEqual(transport.tokens.count, 2)
        XCTAssertEqual(transport.tokens.first, transport.tokens.last)
    }

    func testRowsAboutSharingArentKeptBeforeTheirNote() {
        defaults.set(true, forKey: "stats.noteShown")
        let stats = center()
        XCTAssertEqual(stats.add([.session(StatsTests.session()), .day(StatsTests.dayRow())], now: now), .discarded)
        XCTAssertEqual(stats.add([StatsTests.crash()], now: now), .stored)
        XCTAssertEqual(stats.rows, [StatsTests.crash()])
    }

    /// A row that would never be kept isn't one to try again, however the file is.
    func testARowNeverKeptIsDiscardedWhenTheFileCantBeWrittenToo() throws {
        let stats = center()
        stats.add([StatsTests.exits()], now: now)
        try readOnlyFolder()
        XCTAssertEqual(stats.add([StatsTests.crash(day: "x")], now: now), .discarded)
        XCTAssertEqual(stats.add([StatsTests.crash(day: "2026-10-02")], now: now), .discarded)
        try writable()
    }

    /// The headers as they reach a server, the ones URLSession adds too: nothing of the iPhone's
    /// languages is among them.
    func testTheRequestAsSentNamesNoLanguageOfTheIPhones() async throws {
        let server = try HeaderServer()
        defer { server.stop() }
        var local = config
        local.url = try await server.url()
        _ = try await URLSessionStatsTransport().post(Data("{}".utf8), token: Self.token, config: local, userAgent: "Tether/1.15")
        let headers = server.request.components(separatedBy: "\r\n")
        XCTAssertEqual(headers.filter { $0.lowercased().hasPrefix("accept-language:") }, ["Accept-Language: en"], server.request)
    }

    /// Whether stats are on can't be read yet, as when the Keychain's copy is locked: nothing is kept
    /// or sent, and what was waiting stays on the file until it's known.
    func testNothingIsKeptOrSentUntilTheChoiceIsKnown() async throws {
        try queue.append([StatsTests.crash()], now: now)
        let transport = FakeStatsTransport(statuses: [200])
        let stats = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15", choiceKnown: false, transport: transport, now: now)
        XCTAssertFalse(stats.isOn)
        stats.markNoteShown()
        stats.add([StatsTests.exits()], now: now)
        let result = await stats.send(now: now)
        XCTAssertEqual(result, .notDue)
        XCTAssertEqual(transport.bodies.count, 0)
        XCTAssertNil(stats.onSince)
        XCTAssertEqual(queue.load(), [StatsTests.crash()])

        stats.choiceIsKnown(now: now)
        XCTAssertTrue(stats.isOn)
        XCTAssertEqual(stats.onSince, now)
        XCTAssertEqual(stats.rows, [StatsTests.crash()])
    }

    func testOffOnceTheChoiceIsKnownDeletesTheQueue() throws {
        try queue.append([StatsTests.crash()], now: now)
        let stats = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15", choiceKnown: false, transport: FakeStatsTransport(), now: now)
        defaults.set(false, forKey: Stats.onKey)
        stats.choiceIsKnown(now: now)
        XCTAssertFalse(stats.isOn)
        XCTAssertEqual(queue.load(), [])
    }

    func testTheSwitchAnswersAChoiceThatIsntKnown() {
        for on in [true, false] {
            defaults.removeObject(forKey: Stats.onKey)
            let stats = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15", choiceKnown: false, transport: FakeStatsTransport(), now: now)
            stats.setOn(on, now: now)
            XCTAssertEqual(stats.isOn, on)
            XCTAssertEqual(defaults.object(forKey: Stats.onKey) as? Bool, on)
        }
    }

    // MARK: Sending

    func testNothingIsSentBeforeTheNoteWasSeen() async {
        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport)
        stats.add([StatsTests.crash()], now: now)
        var result = await stats.send(now: now)
        XCTAssertEqual(result, .notDue)
        XCTAssertEqual(transport.bodies.count, 0)
        stats.markNoteShown()
        result = await stats.send(now: now)
        XCTAssertEqual(result, .sent(rows: 1))
        XCTAssertEqual(transport.bodies.count, 1)
    }

    func testABuildWithNowhereToSendKeepsNothingAndSendsNothing() async throws {
        try queue.append([StatsTests.exits()], now: now) // a release's, installed before this build
        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport, nowhereToSend: true)
        stats.markNoteShown()
        XCTAssertEqual(stats.add([StatsTests.crash()], now: now), .discarded)
        XCTAssertEqual(stats.rows, [StatsTests.exits()], "the release's row stays for it, and the screen shows it")
        let result = await stats.send(now: now)
        XCTAssertEqual(result, .notDue)
        XCTAssertEqual(transport.bodies.count, 0)
    }

    func testWhatsSentIsWhatTheScreenShows() async throws {
        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash(), StatsTests.exits()], now: now)
        let shown = stats.nextBody
        await stats.send(now: now)
        XCTAssertEqual(transport.bodies.first.map { String(decoding: $0, as: UTF8.self) }, shown)
        XCTAssertEqual(transport.userAgents, ["Tether/1.15"])
    }

    func testWhileASendIsOutTheScreenShowsItsBodyNotRowsThatCameInMeanwhile() async throws {
        let transport = FakeStatsTransport(statuses: [200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        let crash = StatsTests.crash(), exits = StatsTests.exits()
        stats.add([crash], now: now)
        let before = stats.nextBody
        async let result = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        stats.add([exits], now: now)
        XCTAssertEqual(stats.rows, [crash, exits], "the new row is waiting")
        XCTAssertEqual(stats.nextBody, before, "but the body shown is the one under way")
        transport.release()
        let answer = await result
        XCTAssertEqual(answer, .sent(rows: 1))
        XCTAssertEqual(transport.bodies.map { String(decoding: $0, as: UTF8.self) }, [before])
        XCTAssertEqual(stats.nextBody, String(decoding: try Stats.body([exits]), as: UTF8.self), "and then the next one")
    }

    func testARowThatCameInDuringASendWaitsADayLikeOneThatCameAfter() async {
        let transport = FakeStatsTransport(statuses: [200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        async let result = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        stats.add([StatsTests.exits()], now: now)
        transport.release()
        let answer = await result
        XCTAssertEqual(answer, .sent(rows: 1))
        XCTAssertEqual(stats.rows.count, 1, "the new one is waiting")
        XCTAssertFalse(stats.isDue(now: now.addingTimeInterval(StatsSchedule.day - 1)), "not straight away: at most once a day")
        XCTAssertTrue(stats.isDue(now: now.addingTimeInterval(StatsSchedule.day)))
    }

    func testASentBatchIsDeletedAndTheNextGoesADayLater() async {
        let transport = FakeStatsTransport(statuses: [200, 200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        let result = await stats.send(now: now)
        XCTAssertEqual(result, .sent(rows: 1))
        XCTAssertEqual(stats.rows, [])
        XCTAssertEqual(stats.lastSent, now)
        XCTAssertEqual(stats.lastSentRows, 1)
        stats.add([StatsTests.exits()], now: now)
        XCTAssertFalse(stats.isDue(now: now.addingTimeInterval(StatsSchedule.day - 1)), "at most once a day")
        XCTAssertTrue(stats.isDue(now: now.addingTimeInterval(StatsSchedule.day)))
    }

    func testFailuresKeepTheRowsAndWait1Hour4HoursThenADay() async {
        let transport = FakeStatsTransport(statuses: [500, 429, -1, 503, 200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        var at = now
        var result: StatsSendResult
        for wait: TimeInterval in [3_600, 4 * 3_600, 86_400, 86_400] {
            result = await stats.send(now: at)
            XCTAssertEqual(result, .failed)
            XCTAssertEqual(stats.rows.count, 1)
            XCTAssertFalse(stats.isDue(now: at.addingTimeInterval(wait - 1)))
            at = at.addingTimeInterval(wait)
            XCTAssertTrue(stats.isDue(now: at))
        }
        result = await stats.send(now: at)
        XCTAssertEqual(result, .sent(rows: 1))
        XCTAssertEqual(defaults.integer(forKey: Stats.failuresKey), 0)
    }

    func testARefusedBatchIsDropped() async {
        let transport = FakeStatsTransport(statuses: [400])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        let result = await stats.send(now: now)
        XCTAssertEqual(result, .dropped(rows: 1, status: 400))
        XCTAssertEqual(stats.rows, [])
        XCTAssertEqual(queue.load(), [])
        XCTAssertNil(stats.lastSent, "nothing was sent")
    }

    func testMoreThanOneRequestTakesGoesInTurns() async {
        let transport = FakeStatsTransport(statuses: [200, 200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add((0..<70).map { _ in StatsTests.crash() }, now: now)
        var result = await stats.send(now: now)
        XCTAssertEqual(result, .sent(rows: StatsSchedule.maxRows))
        XCTAssertTrue(stats.isDue(now: now), "the rest go at the next round")
        result = await stats.send(now: now)
        XCTAssertEqual(result, .sent(rows: 20))
        XCTAssertFalse(stats.isDue(now: now), "and then not again that day")
    }

    func testRowsThatCameInDuringADaysSendOverSeveralRequestsWaitForTheNextDay() async throws {
        let transport = FakeStatsTransport(statuses: [200, 200, 200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        stats.add((0..<70).map { _ in StatsTests.crash() }, now: now)
        async let first = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        let late = StatsTests.exits()
        stats.add([late], now: now)
        transport.release()
        let firstResult = await first
        XCTAssertEqual(firstResult, .sent(rows: StatsSchedule.maxRows))
        XCTAssertTrue(stats.isDue(now: now), "the rest of what was waiting goes at the next round")
        let second = await stats.send(now: now)
        XCTAssertEqual(second, .sent(rows: 20), "without the row that came in meanwhile")
        XCTAssertEqual(stats.rows, [late])
        XCTAssertFalse(stats.isDue(now: now.addingTimeInterval(StatsSchedule.day - 1)), "which waits a day")
        XCTAssertTrue(stats.isDue(now: now.addingTimeInterval(StatsSchedule.day)))
        let next = await stats.send(now: now.addingTimeInterval(StatsSchedule.day))
        XCTAssertEqual(next, .sent(rows: 1))
        let body = try XCTUnwrap(transport.bodies.last)
        XCTAssertEqual(try JSONDecoder().decode(Stats.Batch.self, from: body).rows, [late])
    }

    func testARelaunchInTheMiddleOfADaysSendKeepsWhatItStillOwes() async {
        let transport = FakeStatsTransport(statuses: [200, 200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add((0..<70).map { _ in StatsTests.crash() }, now: now)
        _ = await stats.send(now: now)
        let relaunched = center(transport)
        relaunched.add([StatsTests.exits()], now: now)
        let result = await relaunched.send(now: now)
        XCTAssertEqual(result, .sent(rows: 20), "what was owed, and not the new row")
        XCTAssertEqual(relaunched.rows.count, 1)
    }

    func testARetryAfterAFailedFirstRequestTakesOnlyWhatWasWaitingWhenTheDaysSendBegan() async throws {
        let transport = FakeStatsTransport(statuses: [500, 200, 200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        let waiting = [StatsTests.crash(), StatsTests.crash(), StatsTests.exits()]
        stats.add(waiting, now: now)
        async let first = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        let during = StatsTests.crash()
        stats.add([during], now: now)
        transport.release()
        let firstResult = await first
        XCTAssertEqual(firstResult, .failed)
        let after = StatsTests.exits()
        stats.add([after], now: now.addingTimeInterval(60))
        let retryAt = now.addingTimeInterval(3_600)
        XCTAssertTrue(stats.isDue(now: retryAt))
        XCTAssertEqual(stats.nextBody, String(decoding: try Stats.body(waiting), as: UTF8.self), "and the screen shows what the retry takes")
        let retry = await stats.send(now: retryAt)
        XCTAssertEqual(retry, .sent(rows: 3), "the retry takes only what was waiting when the day's send began")
        let body = try XCTUnwrap(transport.bodies.last)
        XCTAssertEqual(try JSONDecoder().decode(Stats.Batch.self, from: body).rows, waiting)
        XCTAssertEqual(stats.rows, [during, after])
        XCTAssertFalse(stats.isDue(now: retryAt.addingTimeInterval(StatsSchedule.day - 1)), "the rest wait a day")
        let next = await stats.send(now: retryAt.addingTimeInterval(StatsSchedule.day))
        XCTAssertEqual(next, .sent(rows: 2))
    }

    func testARelaunchWhileTheFirstRequestIsOutKeepsWhatTheDaysSendOwes() async {
        let slow = FakeStatsTransport(statuses: [200], held: true)
        let stats = center(slow)
        stats.markNoteShown()
        stats.add([StatsTests.crash(), StatsTests.exits()], now: now)
        let out = Task { await stats.send(now: now) }
        await slow.waitUntilBegun()
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 2, "kept before the request goes")
        // The app ends with the request out and starts again.
        let relaunched = center(FakeStatsTransport(statuses: [200]))
        relaunched.add([StatsTests.crash()], now: now)
        let result = await relaunched.send(now: now)
        XCTAssertEqual(result, .sent(rows: 2), "what was waiting, and not the row that came in after")
        XCTAssertEqual(relaunched.rows.count, 1)
        stats.setOn(false, now: now)
        _ = await out.value
    }

    func testTheTrimKeepsPositionsSoEqualRowsAreToldApart() {
        let old = StatsTests.crash(day: "2026-10-01"), a = StatsTests.crash(), b = StatsTests.exits()
        XCTAssertEqual(StatsQueue.kept([a, b, a], now: now), [0, 1, 2])
        XCTAssertEqual(StatsQueue.kept([old, a, old, a], now: now), [1, 3], "the expired ones, wherever they are")
        let many = Array(repeating: b, count: StatsQueue.maxRows + 2)
        XCTAssertEqual(StatsQueue.kept(many, now: now), Array(2..<(StatsQueue.maxRows + 2)), "the oldest of equal rows go first")
        XCTAssertEqual(StatsQueue.trim([old, a, b], now: now), [a, b])
    }

    func testARowJustLikeAnOwedOneThatCameInDuringTheSendIsntOwed() async {
        let transport = FakeStatsTransport(statuses: [200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        let crash = StatsTests.crash()
        stats.add([crash], now: now)
        async let result = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        stats.add([crash], now: now)
        transport.release()
        _ = await result
        XCTAssertEqual(stats.rows, [crash], "the one that came in meanwhile")
        XCTAssertNil(defaults.object(forKey: Stats.owedKey), "isn't owed, though it's just like the sent one")
        XCTAssertFalse(stats.isDue(now: now), "so it waits a day")
    }

    func testRowsThatExpireDuringADaysSendLeaveTheNewOnesForTheNextDay() async {
        let transport = FakeStatsTransport(statuses: [200, 200])
        let stats = center(transport)
        stats.markNoteShown()
        let old = (0..<60).map { _ in StatsTests.crash(day: "2026-10-03") }
        stats.add(old + (0..<10).map { _ in StatsTests.crash() }, now: now)
        _ = await stats.send(now: now)
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20)
        // The 10 old ones still waiting pass 14 days; a new row comes in.
        let later = now.addingTimeInterval(2 * 86_400)
        let late = StatsTests.exits(day: Stats.day(later))
        stats.add([late], now: later)
        let result = await stats.send(now: later)
        XCTAssertEqual(result, .sent(rows: 10), "what's left of what was owed")
        XCTAssertEqual(stats.rows, [late], "the new row waits")
        XCTAssertFalse(stats.isDue(now: later))
    }

    func testAQueueThatOutgrowsItsCapsDuringASendOwesOnlyWhatsLeft() async {
        let transport = FakeStatsTransport(statuses: [200, 200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        stats.add((0..<70).map { _ in StatsTests.crash() }, now: now)
        async let first = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        // Nothing is trimmed while it's out, so the file goes past 200 rows until it's back.
        stats.add((0..<190).map { _ in StatsTests.exits() }, now: now)
        transport.release()
        _ = await first
        XCTAssertEqual(stats.rows.count, StatsQueue.maxRows, "trimmed once it was back, the oldest first: 10 of the 20 owed")
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 10, "so 10 are owed")
        XCTAssertTrue(stats.isDue(now: now))
        let second = await stats.send(now: now)
        XCTAssertEqual(second, .sent(rows: 10))
        XCTAssertFalse(stats.isDue(now: now), "and the rest wait for the next day")
    }

    func testWhenTheCapTakesTheLastOwedRowsTheNewOnesWaitForTheNextDay() async {
        let transport = FakeStatsTransport(statuses: [200, 200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add((0..<70).map { _ in StatsTests.crash() }, now: now)
        let first = await stats.send(now: now)
        XCTAssertEqual(first, .sent(rows: StatsSchedule.maxRows))
        XCTAssertTrue(stats.isDue(now: now), "20 still owed")
        stats.add((0..<StatsQueue.maxRows).map { _ in StatsTests.exits() }, now: now)
        XCTAssertNil(defaults.object(forKey: Stats.owedKey), "the cap took the 20 owed")
        XCTAssertFalse(stats.isDue(now: now), "so the day's send is over, and the new rows don't go with it")
        XCTAssertFalse(stats.isDue(now: now.addingTimeInterval(StatsSchedule.day - 1)))
        XCTAssertTrue(stats.isDue(now: now.addingTimeInterval(StatsSchedule.day)))
    }

    func testWhenAFailedSendsRowsExpireARowThatCameInMeanwhileWaitsForTheNextDay() async {
        let transport = FakeStatsTransport(statuses: [500, 200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash(day: "2026-10-03")], now: now)
        async let first = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        let late = StatsTests.crash()
        stats.add([late], now: now)
        transport.release()
        let firstResult = await first
        XCTAssertEqual(firstResult, .failed)
        // The row that failed passes 14 days before it's tried again.
        let retryAt = now.addingTimeInterval(StatsSchedule.day)
        let retry = await stats.send(now: retryAt)
        XCTAssertEqual(retry, .notDue, "the late row doesn't go in the failed send's place")
        XCTAssertEqual(stats.rows, [late])
        XCTAssertEqual(defaults.integer(forKey: Stats.failuresKey), 0, "that send is over")
        XCTAssertFalse(stats.isDue(now: retryAt.addingTimeInterval(StatsSchedule.day - 1)))
        let next = await stats.send(now: retryAt.addingTimeInterval(StatsSchedule.day))
        XCTAssertEqual(next, .sent(rows: 1))
    }

    func testAFileThatCantBeReadYetKeepsWhatsOwedAndHoldsTheSend() async throws {
        try XCTSkipIf(getuid() == 0, "root reads anything")
        let transport = FakeStatsTransport(statuses: [200, 200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add((0..<70).map { _ in StatsTests.crash() }, now: now)
        _ = await stats.send(now: now)
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20)
        // The iPhone restarts, and the app is woken before the first unlock.
        let path = queue.url.path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        XCTAssertNil(queue.read())
        let relaunched = center(transport)
        XCTAssertEqual(relaunched.rows, [])
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20, "what's owed isn't counted off a file that can't be read")
        relaunched.add([StatsTests.exits()], now: now)
        relaunched.expire(now: now)
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20)
        XCTAssertFalse(relaunched.isDue(now: now))

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        relaunched.expire(now: now)
        XCTAssertEqual(relaunched.rows.count, 20, "read once it can be, and the file wasn't written over with the new row")
        let result = await relaunched.send(now: now)
        XCTAssertEqual(result, .sent(rows: 20))
        XCTAssertEqual(queue.load(), [])
    }

    func testAFolderThatCantBeLookedIntoIsntAnEmptyQueue() throws {
        try XCTSkipIf(getuid() == 0, "root reads anything")
        let stats = center()
        let crash = StatsTests.crash()
        stats.add([crash], now: now)
        XCTAssertEqual(StatsQueue(url: directory.appendingPathComponent("none/stats-queue.json")).read(), [], "no folder is no file")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
        addTeardownBlock { [directory] in
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory!.path)
        }
        XCTAssertNil(queue.read(), "the file is there, though it can't be seen")
        XCTAssertThrowsError(try queue.append([StatsTests.exits()], now: now))
        XCTAssertThrowsError(try queue.expire(now: now))
        XCTAssertThrowsError(try queue.remove([crash], now: now))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertEqual(queue.load(), [crash], "and none of them changed it")
    }

    func testASentBatchWhoseFileCantBeReadWhenItsBackIsTakenOffOnceItCanBe() async throws {
        try XCTSkipIf(getuid() == 0, "root reads anything")
        let transport = FakeStatsTransport(statuses: [200, 200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        let sent = StatsTests.crash()
        stats.add([sent], now: now)
        async let result = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        let late = StatsTests.exits()
        stats.add([late], now: now)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
        addTeardownBlock { [directory] in
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory!.path)
        }
        transport.release()
        let answer = await result
        XCTAssertEqual(answer, .sent(rows: 1))
        XCTAssertNotNil(defaults.string(forKey: Stats.sentNotRemovedKey), "remembered, not taken off a file read as empty")
        XCTAssertEqual(stats.rows, [late])

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertEqual(queue.load(), [sent, late], "the file was left as it was")
        stats.expire(now: now)
        XCTAssertNil(defaults.string(forKey: Stats.sentNotRemovedKey))
        XCTAssertEqual(queue.load(), [late], "the sent row is off once the file can be read, and the late one stays")
        XCTAssertEqual(transport.bodies.count, 1, "and it isn't sent again")
    }

    func testAnExpiryThatCantBeWrittenDoesntTakeTheOwedRowsOffTwice() async throws {
        let transport = FakeStatsTransport(statuses: [200, 200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add((0..<60).map { _ in StatsTests.crash(day: "2026-10-03") } + (0..<10).map { _ in StatsTests.crash() }, now: now)
        _ = await stats.send(now: now)
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20, "10 old ones and 10 new ones")
        let late = StatsTests.exits()
        stats.add([late], now: now)

        // Two days on the 10 old ones expire, but the file can't be rewritten.
        let later = now.addingTimeInterval(2 * 86_400)
        try readOnlyFolder()
        stats.expire(now: later)
        XCTAssertEqual(stats.rows.count, 11, "off the screen")
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20, "but the count goes by the file, which still has them")
        XCTAssertFalse(stats.isDue(now: later), "and nothing goes until the file is trimmed")
        let shown = try JSONDecoder().decode(Stats.Batch.self, from: Data(stats.nextBody.utf8)).rows
        XCTAssertEqual(shown.count, 10, "the screen shows what's owed, not the late row")
        stats.expire(now: later)
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20, "a second try that fails changes nothing")

        try writable()
        stats.expire(now: later)
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 10, "taken off once, when the file is trimmed")
        let result = await stats.send(now: later)
        XCTAssertEqual(result, .sent(rows: 10))
        XCTAssertEqual(stats.rows, [late], "the late row waits")
        XCTAssertFalse(stats.isDue(now: later))
    }

    func testRowsThatExpireWhileASentBatchCantBeTakenOffLeaveTheScreen() async throws {
        // Before the send is held: a skip from readOnlyFolder() would leave it waiting forever.
        try XCTSkipIf(getuid() == 0, "root writes anywhere")
        let transport = FakeStatsTransport(statuses: [200, 200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        stats.add((0..<50).map { _ in StatsTests.crash() } + (0..<10).map { _ in StatsTests.crash(day: "2026-10-03") }
            + (0..<10).map { _ in StatsTests.crash() }, now: now)
        async let result = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        let late = StatsTests.exits()
        stats.add([late], now: now)
        try readOnlyFolder()
        transport.release()
        let answer = await result
        XCTAssertEqual(answer, .sent(rows: 50))
        XCTAssertNotNil(defaults.string(forKey: Stats.sentNotRemovedKey), "the sent rows are still on the file")
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20, "10 old ones and 10 new ones")

        // A day on the 10 old ones expire, while the sent rows still can't be taken off the file.
        let later = now.addingTimeInterval(86_400)
        stats.expire(now: later)
        XCTAssertNotNil(defaults.string(forKey: Stats.sentNotRemovedKey))
        XCTAssertEqual(stats.rows.count, 11, "off the screen")
        XCTAssertFalse(stats.rows.contains { $0.day == "2026-10-03" })
        let shown = try JSONDecoder().decode(Stats.Batch.self, from: Data(stats.nextBody.utf8)).rows
        XCTAssertEqual(shown.count, 10, "the preview shows what's still owed, not the late row")
        XCTAssertFalse(shown.contains { $0.day == "2026-10-03" })
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20, "the count goes by the file, which still has them")
        XCTAssertEqual(queue.load().count, 71, "and the file is left as it is")
        let relaunched = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15", transport: transport, now: later)
        XCTAssertEqual(relaunched.rows.count, 11, "nor do they come back at a relaunch")
        XCTAssertEqual(try JSONDecoder().decode(Stats.Batch.self, from: Data(relaunched.nextBody.utf8)).rows.count, 10)

        try writable()
        stats.expire(now: later)
        XCTAssertNil(defaults.string(forKey: Stats.sentNotRemovedKey))
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 10, "taken off once, when the file is trimmed")
        let next = await stats.send(now: later)
        XCTAssertEqual(next, .sent(rows: 10))
        XCTAssertEqual(stats.rows, [late], "the late row waits")
        XCTAssertEqual(transport.bodies.count, 2, "and the sent rows went once")
    }

    func testOnlyAgeTakesRowsOffTheScreenWhileTheFileCantBePutRight() async throws {
        // Before the send is held: a skip from readOnlyFolder() would leave it waiting forever.
        try XCTSkipIf(getuid() == 0, "root writes anywhere")
        let transport = FakeStatsTransport(statuses: [200, 200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        func isExits(_ row: StatsRow) -> Bool { if case .dailyExits = row { true } else { false } }
        stats.add((0..<50).map { _ in StatsTests.crash() } + (0..<10).map { _ in StatsTests.exits() }
            + (0..<10).map { _ in StatsTests.crash(day: "2026-10-03") } + (0..<130).map { _ in StatsTests.crash() }, now: now)
        async let result = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        stats.add((0..<60).map { _ in StatsTests.crash() }, now: now)
        try readOnlyFolder()
        transport.release()
        _ = await result
        XCTAssertNotNil(defaults.string(forKey: Stats.sentNotRemovedKey))

        // Rows over the file's limits aren't the screen's to drop: the file's own trim decides those.
        let later = now.addingTimeInterval(86_400)
        stats.expire(now: now)
        stats.expire(now: later)
        let shown = stats.rows.filter(isExits).count

        try writable()
        stats.expire(now: later)
        _ = await stats.send(now: later)
        let sent = try JSONDecoder().decode(Stats.Batch.self, from: try XCTUnwrap(transport.bodies.last)).rows
        XCTAssertLessThanOrEqual(sent.filter(isExits).count, shown, "nothing taken off the screen comes back to be sent")
    }

    func testRowsThatExpireWhileTheFileCantBeReadLeaveTheScreen() async throws {
        try XCTSkipIf(getuid() == 0, "root reads anything")
        let transport = FakeStatsTransport(statuses: [200, 200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add((0..<60).map { _ in StatsTests.crash(day: "2026-10-03") } + (0..<10).map { _ in StatsTests.crash() }, now: now)
        _ = await stats.send(now: now)
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20, "10 old ones and 10 new ones")
        let late = StatsTests.exits()
        stats.add([late], now: now)

        // Two days on the 10 old ones expire, while the file can't be read.
        let path = queue.url.path
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path) }
        let later = now.addingTimeInterval(2 * 86_400)
        stats.expire(now: later)
        XCTAssertEqual(stats.rows.count, 11, "off the screen")
        XCTAssertFalse(stats.rows.contains { $0.day == "2026-10-03" })
        let shown = try JSONDecoder().decode(Stats.Batch.self, from: Data(stats.nextBody.utf8)).rows
        XCTAssertEqual(shown.count, 10, "the preview shows what's still owed, not the late row")
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20, "nothing is counted off a file that can't be read")
        XCTAssertFalse(stats.isDue(now: later))
        stats.expire(now: later)
        XCTAssertEqual(stats.rows.count, 11, "a second round that can't read it changes nothing")
        XCTAssertEqual(try JSONDecoder().decode(Stats.Batch.self, from: Data(stats.nextBody.utf8)).rows.count, 10)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        stats.expire(now: later)
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 10, "taken off once, when the file is trimmed")
        let result = await stats.send(now: later)
        XCTAssertEqual(result, .sent(rows: 10))
        XCTAssertEqual(stats.rows, [late], "the late row waits")
    }

    func testTurningOffForgetsWhatADaysSendStillOwed() async {
        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add((0..<70).map { _ in StatsTests.crash() }, now: now)
        _ = await stats.send(now: now)
        XCTAssertEqual(defaults.integer(forKey: Stats.owedKey), 20)
        stats.setOn(false)
        XCTAssertNil(defaults.object(forKey: Stats.owedKey))
    }

    func testHomesNoteCountsAsSeenOnlyAfterASecondInSight() {
        let stats = center()
        // The clock Model's wait sleeps on, not the iPhone's clock, which can be set back during it.
        let start = ContinuousClock.now
        stats.noteInSight(true, now: start)
        XCTAssertFalse(stats.noteShown, "not at once")
        stats.checkNoteSeen(now: start.advanced(by: .seconds(0.5)))
        XCTAssertFalse(stats.noteShown)
        stats.noteInSight(false, now: start.advanced(by: .seconds(0.6)))
        stats.checkNoteSeen(now: start.advanced(by: .seconds(5)))
        XCTAssertFalse(stats.noteShown, "covered or gone before the second was up")
        stats.noteInSight(true, now: start.advanced(by: .seconds(10)))
        stats.noteInSight(true, now: start.advanced(by: .seconds(10.5)))
        XCTAssertFalse(stats.noteShown, "in sight again starts the second over, and staying in sight doesn't")
        stats.checkNoteSeen(now: start.advanced(by: .seconds(11)))
        XCTAssertTrue(stats.noteShown)
        XCTAssertTrue(center().noteShown, "and it's kept")
    }

    func testTurningOffWhileSendingChangesNothingWhenItReturns() async {
        // Held, so it never ends by itself: the cancel ends it.
        let transport = FakeStatsTransport(statuses: [200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        async let result = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        stats.setOn(false)
        let answer = await result
        XCTAssertEqual(answer, .notDue)
        XCTAssertEqual(transport.cancelled, 1, "the request itself is cancelled")
        XCTAssertNil(stats.lastSent)
        XCTAssertEqual(queue.load(), [])
    }

    func testTheScreenListsRowsByTheirDayNewestFirstWhateverOrderTheyCameIn() {
        // MetricKit can hand over an older report after a newer one.
        let stats = center()
        let newer = StatsTests.crash(day: "2026-10-17"), older = StatsTests.crash(day: "2026-10-10"), exits = StatsTests.exits(day: "2026-10-17")
        stats.add([newer], now: now)
        stats.add([older], now: now)
        stats.add([exits], now: now)
        XCTAssertEqual(stats.rows, [newer, older, exits], "the queue keeps them as they came, which is the order they're sent in")
        XCTAssertEqual(stats.newestFirst, [exits, newer, older], "the screen shows them by day, and the later one first on the same day")
    }

    // MARK: The request

    func testTheRequestCarriesOnlyTheKeyTheTypeAndTheUserAgent() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StatsURLProtocol.self]
        StatsURLProtocol.status = 201
        StatsURLProtocol.seen = nil
        let status = try await URLSessionStatsTransport(configuration: configuration).post(Data("{}".utf8), token: Self.token, config: config, userAgent: "Tether/1.15")
        XCTAssertEqual(status, 201)
        let request = try XCTUnwrap(StatsURLProtocol.seen)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url, config.url)
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "sb_publishable_test")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), "Supabase's new keys never go as a bearer token")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Tether/1.15")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
    }

    func testARedirectIsntFollowedAndTheRowsWait() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StatsURLProtocol.self]
        StatsURLProtocol.status = 200
        StatsURLProtocol.seen = nil
        StatsURLProtocol.urls = []
        StatsURLProtocol.redirect = URL(string: "https://elsewhere.example/collect")!
        defer { StatsURLProtocol.redirect = nil }
        let status = try await URLSessionStatsTransport(configuration: configuration).post(Data("{}".utf8), token: Self.token, config: config, userAgent: "Tether/1.15")
        XCTAssertEqual(status, 307, "the address's own answer, not the 200 behind it")
        XCTAssertEqual(StatsURLProtocol.urls, [config.url], "the body went nowhere else")
        XCTAssertNil(StatsURLProtocol.seen)

        let stats = center(FakeStatsTransport(statuses: [307]))
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        let result = await stats.send(now: now)
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(stats.rows.count, 1, "kept for the next try")
    }

    // MARK: A batch sent again (#446)

    static let token = "0123456789abcdef0123456789abcdef"

    func testATriedAgainBatchCarriesTheSameTokenAndRowsAndTheNextANewOne() async throws {
        let transport = FakeStatsTransport(statuses: [500, 429, -1, 307, 200, 200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        var at = now
        for _ in 0..<4 {
            let result = await stats.send(now: at)
            XCTAssertEqual(result, .failed)
            at = at.addingTimeInterval(StatsSchedule.day)
        }
        let result = await stats.send(now: at)
        XCTAssertEqual(result, .sent(rows: 1))
        XCTAssertEqual(Set(transport.tokens).count, 1, "every try of the batch carries its token")
        XCTAssertEqual(Set(transport.bodies).count, 1)
        let token = try XCTUnwrap(transport.tokens.first)
        XCTAssertNotNil(token.range(of: "^[0-9a-f]{32}$", options: .regularExpression), token)
        XCTAssertNil(defaults.object(forKey: Stats.pendingKey), "forgotten once the server took it")
        stats.add([StatsTests.exits()], now: at)
        _ = await stats.send(now: at.addingTimeInterval(StatsSchedule.day))
        XCTAssertEqual(transport.tokens.count, 6)
        XCTAssertNotEqual(transport.tokens.last, token, "another batch, another token")
    }

    func testARefusedBatchsTokenIsntUsedAgain() async {
        let transport = FakeStatsTransport(statuses: [400, 200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        _ = await stats.send(now: now)
        XCTAssertNil(defaults.object(forKey: Stats.pendingKey))
        stats.add([StatsTests.crash()], now: now)
        _ = await stats.send(now: now.addingTimeInterval(StatsSchedule.day))
        XCTAssertEqual(transport.tokens.count, 2)
        XCTAssertNotEqual(transport.tokens[0], transport.tokens[1])
    }

    /// The server takes a batch whose token it has as already in. So a retry carries only rows of the
    /// first try: an owed row from behind it would be counted as in, and lost.
    func testWhenRowsOfAFailedBatchExpireItsRetryCarriesOnlyTheRestWithItsToken() async throws {
        let transport = FakeStatsTransport(statuses: [500, 200, 200])
        let stats = center(transport)
        stats.markNoteShown()
        let old = (0..<5).map { _ in StatsTests.crash(day: "2026-10-03") }
        let new = (0..<65).map { _ in StatsTests.exits() }
        stats.add(old + new, now: now)
        let first = await stats.send(now: now)
        XCTAssertEqual(first, .failed)
        // The 5 old rows of the 50 it carried pass 14 days before it's tried again.
        let retryAt = now.addingTimeInterval(StatsSchedule.day)
        stats.expire(now: retryAt)
        let survivors = Array(new.prefix(45))
        XCTAssertEqual(stats.nextBody, String(decoding: try Stats.body(survivors), as: UTF8.self), "the screen shows what the retry takes")
        let retry = await stats.send(now: retryAt)
        XCTAssertEqual(retry, .sent(rows: 45))
        XCTAssertEqual(try JSONDecoder().decode(Stats.Batch.self, from: transport.bodies[1]).rows, survivors)
        XCTAssertEqual(transport.tokens[1], transport.tokens[0])
        let rest = await stats.send(now: retryAt)
        XCTAssertEqual(rest, .sent(rows: 20), "what the day's send still owes")
        XCTAssertNotEqual(transport.tokens[2], transport.tokens[0])
        XCTAssertEqual(stats.rows, [])
    }

    func testWhenTheCapsTakeSomeOfAFailedBatchItsRetryCarriesTheRestWithItsToken() async throws {
        let transport = FakeStatsTransport(statuses: [500, 200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        let batch = (0..<50).map { _ in StatsTests.crash() }
        stats.add(batch, now: now)
        async let first = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        // Nothing is trimmed while it's out; once it fails, the cap takes the oldest 30.
        stats.add((0..<180).map { _ in StatsTests.exits() }, now: now)
        transport.release()
        let firstResult = await first
        XCTAssertEqual(firstResult, .failed)
        XCTAssertEqual(stats.rows.count, StatsQueue.maxRows)
        let retry = await stats.send(now: now.addingTimeInterval(3_600))
        XCTAssertEqual(retry, .sent(rows: 20))
        XCTAssertEqual(transport.tokens[1], transport.tokens[0])
    }

    func testWhenTheCapsTakeAllOfAFailedBatchTheNextRequestHasANewToken() async throws {
        let transport = FakeStatsTransport(statuses: [500, 200], held: true)
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        async let first = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        stats.add((0..<StatsQueue.maxRows).map { _ in StatsTests.exits() }, now: now)
        transport.release()
        _ = await first
        XCTAssertNil(defaults.object(forKey: Stats.pendingKey), "nothing of it is left to try again")
        _ = await stats.send(now: now.addingTimeInterval(StatsSchedule.day))
        XCTAssertEqual(transport.tokens.count, 2)
        XCTAssertNotEqual(transport.tokens[1], transport.tokens[0])
    }

    func testARelaunchKeepsAFailedBatchsToken() async {
        let transport = FakeStatsTransport(statuses: [500])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash(), StatsTests.exits()], now: now)
        _ = await stats.send(now: now)
        let again = FakeStatsTransport(statuses: [200])
        let relaunched = center(again)
        relaunched.add([StatsTests.crash()], now: now)
        let result = await relaunched.send(now: now.addingTimeInterval(3_600))
        XCTAssertEqual(result, .sent(rows: 2))
        XCTAssertEqual(again.tokens, transport.tokens)
    }

    func testARelaunchWhileABatchIsOutKeepsItsToken() async {
        let slow = FakeStatsTransport(statuses: [200], held: true)
        let stats = center(slow)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        let out = Task { await stats.send(now: now) }
        await slow.waitUntilBegun()
        XCTAssertNotNil(defaults.string(forKey: Stats.pendingKey), "kept before the request goes")
        let again = FakeStatsTransport(statuses: [200])
        let relaunched = center(again)
        _ = await relaunched.send(now: now)
        stats.setOn(false, now: now)
        _ = await out.value
        XCTAssertEqual(again.tokens.count, 1)
        XCTAssertEqual(again.tokens, slow.tokens)
    }

    func testATokenForRowsThatArentAtTheFrontIsntUsed() async throws {
        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        // As after a restore: the settings name a batch the file doesn't start with.
        let other = try XCTUnwrap(StatsCenter.sentMark([StatsTests.exits()]))
        defaults.set("\(other) \(Self.token)", forKey: Stats.pendingKey)
        let result = await stats.send(now: now)
        XCTAssertEqual(result, .sent(rows: 1))
        XCTAssertNotEqual(transport.tokens, [Self.token])
    }

    func testWhileRowsOfAFailedBatchExpireAndTheFileCantBeTrimmedTheScreenShowsWhatsLeftOfIt() async throws {
        let transport = FakeStatsTransport(statuses: [500, 200, 200])
        let stats = center(transport)
        stats.markNoteShown()
        let new = (0..<65).map { _ in StatsTests.exits() }
        stats.add((0..<5).map { _ in StatsTests.crash(day: "2026-10-03") } + new, now: now)
        _ = await stats.send(now: now)
        let later = now.addingTimeInterval(StatsSchedule.day)
        try readOnlyFolder()
        func shown(_ stats: StatsCenter) throws -> [StatsRow] {
            try JSONDecoder().decode(Stats.Batch.self, from: Data(stats.nextBody.utf8)).rows
        }
        stats.expire(now: later)
        XCTAssertEqual(try shown(stats), Array(new.prefix(45)), "off the screen, the file left as it is")
        stats.expire(now: later)
        XCTAssertEqual(try shown(stats).count, 45, "and a second round that fails changes nothing")
        let relaunched = center(transport)
        relaunched.expire(now: later)
        XCTAssertEqual(try shown(relaunched).count, 45, "nor a relaunch")
        XCTAssertFalse(relaunched.isDue(now: later))
        try writable()
        let retry = await relaunched.send(now: later)
        XCTAssertEqual(retry, .sent(rows: 45))
        XCTAssertEqual(transport.tokens[1], transport.tokens[0])
        let rest = await relaunched.send(now: later)
        XCTAssertEqual(rest, .sent(rows: 20))
        XCTAssertNotEqual(transport.tokens[2], transport.tokens[0])
    }

    func testWhenAllOfAFailedBatchExpiresWhileTheFileCantBeTrimmedTheScreenShowsTheNextRequest() async throws {
        let transport = FakeStatsTransport(statuses: [500])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add((0..<50).map { _ in StatsTests.crash(day: "2026-10-03") } + (0..<15).map { _ in StatsTests.exits() }, now: now)
        _ = await stats.send(now: now)
        try readOnlyFolder()
        stats.expire(now: now.addingTimeInterval(StatsSchedule.day))
        XCTAssertEqual(stats.rows.count, 15)
        XCTAssertEqual(try JSONDecoder().decode(Stats.Batch.self, from: Data(stats.nextBody.utf8)).rows.count, 15)
    }

    /// The mark is put right before the file is written, so the app ending between the two can't leave
    /// a mark for more rows than the file's front holds of the batch: rows just like them behind it
    /// would go under its token, and the server would count them as in without keeping them.
    func testAFailedBatchsMarkNamesWhatATrimKeepsBeforeTheFileIsWritten() async throws {
        let transport = FakeStatsTransport(statuses: [500], held: true)
        var watched = queue
        var marks: [String?] = []
        watched.willSave = { [defaults] in marks.append(defaults?.string(forKey: Stats.pendingKey)) }
        let stats = StatsCenter(defaults: defaults, queue: watched, config: config, appVersion: "1.15", transport: transport, now: now)
        stats.markNoteShown()
        let batch = (0..<50).map { _ in StatsTests.crash() }
        stats.add(batch, now: now)
        async let first = stats.send(now: StatsTests.now)
        await transport.waitUntilBegun()
        stats.add((0..<180).map { _ in StatsTests.crash() }, now: now)
        transport.release()
        _ = await first
        marks = []
        stats.add([StatsTests.crash()], now: now)
        XCTAssertEqual(marks.count, 1)
        let survivors = try XCTUnwrap(StatsCenter.sentMark(Array(batch.prefix(19))))
        XCTAssertEqual(marks.first??.hasPrefix("\(survivors) "), true, "the 19 the trim keeps, named before the file is written")
    }

    func testTurningOffForgetsAFailedBatchsToken() async {
        let stats = center(FakeStatsTransport(statuses: [500]))
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        _ = await stats.send(now: now)
        XCTAssertNotNil(defaults.string(forKey: Stats.pendingKey))
        stats.setOn(false, now: now)
        XCTAssertNil(defaults.string(forKey: Stats.pendingKey))
    }

    func testTheTokenGoesInAHeaderAndNotInTheBody() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StatsURLProtocol.self]
        StatsURLProtocol.status = 200
        StatsURLProtocol.seen = nil
        _ = try await URLSessionStatsTransport(configuration: configuration).post(Data("{}".utf8), token: Self.token, config: config, userAgent: "Tether/1.15")
        XCTAssertEqual(StatsURLProtocol.seen?.value(forHTTPHeaderField: "Idempotency-Key"), Self.token)

        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        _ = await stats.send(now: now)
        let token = try XCTUnwrap(transport.tokens.first)
        XCTAssertFalse(String(decoding: try XCTUnwrap(transport.bodies.first), as: UTF8.self).contains(token))
    }

    func testTheAddressMustBeHTTPSAndTheKeyPlain() {
        XCTAssertNil(StatsConfig(url: "http://example.supabase.co/functions/v1/ingest", key: "sb_publishable_test"))
        XCTAssertNil(StatsConfig(url: "https://user:pw@example.supabase.co/x", key: "sb_publishable_test"))
        XCTAssertNil(StatsConfig(url: "https://example.supabase.co/x", key: ""))
        XCTAssertNil(StatsConfig(url: "https://example.supabase.co/x", key: "has space in it"))
        XCTAssertNil(StatsConfig(info: [StatsConfig.urlKey: "", StatsConfig.keyKey: ""]), "a build from source")
        XCTAssertNil(StatsConfig(info: [StatsConfig.urlKey: "$(TETHER_STATS_URL)", StatsConfig.keyKey: "$(TETHER_STATS_KEY)"]))
        XCTAssertNil(StatsConfig(info: nil))
        XCTAssertEqual(StatsConfig(info: [StatsConfig.urlKey: "https://a.supabase.co/functions/v1/ingest", StatsConfig.keyKey: "sb_publishable_x1"])?.key,
                       "sb_publishable_x1")
    }
}

/// Answers with the statuses given, one per post; -1 is no answer at all.
final class FakeStatsTransport: StatsTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var statuses: [Int]
    private let delay: Duration?
    /// Held: each post waits until `release()`, or until its task is cancelled, so a test acts while
    /// one is surely out rather than racing a timer.
    private let held: Bool
    private var released = false
    private(set) var bodies: [Data] = []
    private(set) var userAgents: [String] = []
    private(set) var tokens: [String] = []
    /// Posts whose task was cancelled while they waited.
    private(set) var cancelled = 0
    /// Posts begun, so a test can act while one is out rather than after a guessed wait.
    private var begun = 0

    init(statuses: [Int] = [], delay: Duration? = nil, held: Bool = false) {
        self.statuses = statuses
        self.delay = delay
        self.held = held
    }

    /// Returns once `count` posts have begun, or fails the test after 10 seconds, since a send that
    /// returned without posting would otherwise leave it waiting for good.
    func waitUntilBegun(_ count: Int = 1, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while lock.withLock({ begun }) < count {
            guard ContinuousClock.now < deadline else {
                XCTFail("\(count) posts didn't begin", file: file, line: line)
                return
            }
            await Task.yield()
        }
    }

    /// Lets a held post, and every one after it, go on.
    func release() {
        lock.withLock { released = true }
    }

    func post(_ body: Data, token: String, config: StatsConfig, userAgent: String) async throws -> Int {
        lock.withLock { begun += 1 }
        if held {
            while !lock.withLock({ released }), !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            if Task.isCancelled { lock.withLock { cancelled += 1 } }
        } else if let delay {
            try? await Task.sleep(for: delay)
            if Task.isCancelled { lock.withLock { cancelled += 1 } }
        }
        let status: Int = lock.withLock {
            bodies.append(body)
            userAgents.append(userAgent)
            tokens.append(token)
            return statuses.isEmpty ? 500 : statuses.removeFirst()
        }
        if status < 0 { throw URLError(.notConnectedToInternet) }
        return status
    }
}

/// Answers every request with `status`, and keeps the last one.
final class StatsURLProtocol: URLProtocol {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var seen: URLRequest?
    /// Every address asked for, in order.
    nonisolated(unsafe) static var urls: [URL] = []
    /// Set: the first request is answered with a 307 to here, which answers `status`.
    nonisolated(unsafe) static var redirect: URL?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.urls.append(request.url!)
        if let target = Self.redirect, request.url != target {
            // As a server would: the redirect, then its own (empty) answer for a client that doesn't follow.
            let moved = HTTPURLResponse(url: request.url!, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: moved)
            client?.urlProtocol(self, didReceive: moved, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        Self.seen = request
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: Edges: the watcher's rounds, odd answers, a version that isn't one, and a disk that says no

extension StatsSenderTests {
    /// Waits for `done`, at most 2 seconds.
    private func wait(until done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testAWatcherRoundSendsOnceAndTheNextRoundDoesntAskAgainWhileItsOnItsWay() async {
        let transport = FakeStatsTransport(statuses: [200, 200], delay: .milliseconds(100))
        let stats = center(transport)
        stats.add([StatsTests.crash()], now: now)
        stats.sendIfDue(now: now)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(transport.bodies.count, 0, "not before Home's note was seen")
        stats.markNoteShown()
        stats.sendIfDue(now: now)
        stats.sendIfDue(now: now)
        await wait { stats.rows.isEmpty }
        stats.sendIfDue(now: now)
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(transport.bodies.count, 1, "two rounds while it was starting, and one after with nothing waiting")
        XCTAssertEqual(stats.rows, [])
        XCTAssertEqual(stats.lastSentRows, 1)
    }

    func testAWatcherRoundInABuildWithNowhereToSendSendsNothing() async throws {
        let transport = FakeStatsTransport(statuses: [200])
        try queue.append([StatsTests.crash()], now: now)
        let stats = center(transport, nowhereToSend: true)
        stats.markNoteShown()
        stats.sendIfDue(now: now)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(transport.bodies.count, 0)
        XCTAssertEqual(stats.rows.count, 1, "kept, so the Stats screen still shows it")
    }

    func testAnAnswerThatIsntASuccessOrARefusalKeepsTheRows() async {
        let transport = FakeStatsTransport(statuses: [0, 302])
        let stats = center(transport)
        stats.markNoteShown()
        stats.add([StatsTests.crash()], now: now)
        var result = await stats.send(now: now)
        XCTAssertEqual(result, .failed, "no status at all")
        result = await stats.send(now: now.addingTimeInterval(3_600))
        XCTAssertEqual(result, .failed, "a redirect isn't followed or counted as sent")
        XCTAssertEqual(stats.rows.count, 1)
        XCTAssertEqual(defaults.integer(forKey: Stats.failuresKey), 2)
    }

    func testAnAppVersionThatIsntAPlainNumberGoesAsZero() async {
        let transport = FakeStatsTransport(statuses: [200])
        let stats = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15 (debug)", transport: transport, now: now)
        XCTAssertEqual(stats.userAgent, "Tether/0")
        XCTAssertEqual(center().userAgent, "Tether/1.15")
    }

    func testRowsThatCantBeKeptOnDiskAreLoggedAndNotShown() throws {
        // The queue's folder is a file, so nothing can be written there.
        let blocked = directory.appendingPathComponent("not-a-folder")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: blocked)
        let lines = LogLines()
        let stats = StatsCenter(defaults: defaults, queue: StatsQueue(url: blocked.appendingPathComponent("stats-queue.json")),
                                config: config, appVersion: "1.15", transport: FakeStatsTransport(), now: now,
                                log: { lines.lines.append($0) })
        stats.add([StatsTests.crash()], now: now)
        XCTAssertEqual(stats.rows, [], "what isn't on disk isn't shown as waiting")
        XCTAssertEqual(lines.lines.filter { $0.hasPrefix("stats: couldn't keep 1 rows") }.count, 1)
    }

    /// The queue's folder can't be written to, until `writable` is called or the test ends.
    private func readOnlyFolder() throws {
        try XCTSkipIf(getuid() == 0, "root writes anywhere")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        addTeardownBlock { [directory] in
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory!.path)
        }
    }

    private func writable() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
    }

    func testSentRowsThatCantBeTakenOffTheFileArentSentAgain() async throws {
        let transport = FakeStatsTransport(statuses: [200, 200, 200])
        let lines = LogLines()
        let stats = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15", transport: transport, now: now,
                                log: { lines.lines.append($0) })
        stats.markNoteShown()
        let crash = StatsTests.crash(), exits = StatsTests.exits()
        stats.add([crash, exits], now: now)
        try readOnlyFolder()

        let result = await stats.send(now: now)
        XCTAssertEqual(result, .sent(rows: 2), "the server took them")
        XCTAssertEqual(stats.rows, [], "so they're off the screen")
        XCTAssertEqual(queue.load(), [crash, exits], "though still on the file")
        let mark = try XCTUnwrap(defaults.string(forKey: Stats.sentNotRemovedKey))
        XCTAssertEqual(mark, StatsCenter.sentMark([crash, exits]))
        XCTAssertNotNil(mark.wholeMatch(of: #/2 [0-9a-f]{64}/#), "a count and a hash, not the rows: the settings go into backups")
        XCTAssertTrue(lines.lines.contains { $0.hasPrefix("stats: couldn't take 2 sent rows off the queue") })

        let later = now.addingTimeInterval(2 * 86_400)
        stats.sendIfDue(now: later)
        let again = await stats.send(now: later)
        XCTAssertEqual(again, .notDue, "nothing goes while they're on the file")
        let relaunched = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15", transport: transport, now: later)
        XCTAssertEqual(relaunched.rows, [], "a relaunch doesn't bring them back")
        let afterRelaunch = await relaunched.send(now: later)
        XCTAssertEqual(afterRelaunch, .notDue)
        stats.add([crash], now: later)
        XCTAssertEqual(stats.rows, [], "a new row isn't put on top of them")
        XCTAssertEqual(transport.bodies.count, 1, "they went once")

        // Writable again: the next round takes them off first, and then a new row goes on its own.
        try writable()
        stats.expire(now: later)
        XCTAssertEqual(queue.load(), [])
        XCTAssertNil(defaults.string(forKey: Stats.sentNotRemovedKey))
        stats.add([exits], now: later)
        XCTAssertEqual(stats.rows, [exits])
        let next = await stats.send(now: later)
        XCTAssertEqual(next, .sent(rows: 1))
        let body = try XCTUnwrap(transport.bodies.last)
        XCTAssertEqual(try JSONDecoder().decode(Stats.Batch.self, from: body).rows, [exits])
    }

    func testRowsThatCantBeExpiredOnTheFileHoldBackTheSend() async throws {
        let transport = FakeStatsTransport(statuses: [200])
        let stats = center(transport)
        stats.markNoteShown()
        let old = StatsTests.crash(day: "2026-10-03"), fresh = StatsTests.crash()
        stats.add([old, fresh], now: now)
        try readOnlyFolder()

        let nextDay = now.addingTimeInterval(86_400)
        let held = await stats.send(now: nextDay)
        XCTAssertEqual(held, .notDue, "the file still starts with the expired row, so taking a batch off it would miss")
        XCTAssertEqual(stats.rows, [fresh], "though the screen no longer shows it")
        XCTAssertEqual(queue.load(), [old, fresh])
        let relaunched = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15", transport: transport, now: nextDay)
        XCTAssertEqual(relaunched.rows, [fresh])
        let afterRelaunch = await relaunched.send(now: nextDay)
        XCTAssertEqual(afterRelaunch, .notDue)
        XCTAssertEqual(transport.bodies.count, 0)

        try writable()
        let sent = await stats.send(now: nextDay)
        XCTAssertEqual(sent, .sent(rows: 1))
        let body = try XCTUnwrap(transport.bodies.first)
        XCTAssertEqual(try JSONDecoder().decode(Stats.Batch.self, from: body).rows, [fresh])
        XCTAssertEqual(queue.load(), [], "and it came off the file")
    }

    func testAQueueThatCantBeDeletedWhenTurnedOffIsntReadUntilItIs() throws {
        let lines = LogLines()
        let stats = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15", transport: FakeStatsTransport(),
                                now: now, log: { lines.lines.append($0) })
        let old = StatsTests.crash(), fresh = StatsTests.exits()
        stats.add([old], now: now)
        try readOnlyFolder()

        stats.setOn(false, now: now)
        XCTAssertEqual(stats.rows, [])
        XCTAssertEqual(queue.load(), [old], "the file couldn't go")
        XCTAssertTrue(defaults.bool(forKey: Stats.staleQueueKey))
        XCTAssertTrue(lines.lines.contains { $0.hasPrefix("stats: couldn't delete the queue") })

        stats.setOn(true, now: now)
        XCTAssertEqual(StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15", now: now).rows, [],
                       "a relaunch doesn't read it")
        stats.add([fresh], now: now)
        XCTAssertEqual(stats.rows, [], "and nothing new joins what's left of it")

        try writable()
        stats.add([fresh], now: now)
        XCTAssertEqual(stats.rows, [fresh], "the old file is gone first")
        XCTAssertEqual(queue.load(), [fresh])
        XCTAssertFalse(defaults.bool(forKey: Stats.staleQueueKey))
    }

    func testAQueueThatCantBeDeletedWhenTurnedOffIsDeletedAtALaterRoundWhileOff() throws {
        let lines = LogLines()
        let stats = StatsCenter(defaults: defaults, queue: queue, config: config, appVersion: "1.15", transport: FakeStatsTransport(),
                                now: now, log: { lines.lines.append($0) })
        stats.add([StatsTests.crash()], now: now)
        try readOnlyFolder()
        stats.setOn(false, now: now)
        XCTAssertTrue(stats.deletePending, "the screen says it's still to be deleted")

        stats.sendIfDue(now: now)
        XCTAssertTrue(stats.deletePending, "not while it still can't be")
        XCTAssertTrue(FileManager.default.fileExists(atPath: queue.url.path))

        try writable()
        stats.sendIfDue(now: now)
        XCTAssertFalse(stats.deletePending, "a round while off deletes it, without waiting for a relaunch")
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.url.path))
        XCTAssertTrue(lines.lines.contains("stats: the queue from before is deleted"))
        XCTAssertFalse(stats.isOn, "and stats stay off")
    }

    func testAQueueInAFolderThatCantBeLookedIntoIsntTakenAsGone() throws {
        try XCTSkipIf(getuid() == 0, "root reads anything")
        let stats = center()
        stats.add([StatsTests.crash()], now: now)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
        addTeardownBlock { [directory] in
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory!.path)
        }
        XCTAssertThrowsError(try queue.delete(), "the file is there, though it can't be seen")
        stats.setOn(false, now: now)
        XCTAssertTrue(stats.deletePending)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        stats.sendIfDue(now: now)
        XCTAssertFalse(stats.deletePending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.url.path))
    }

    func testDeletingAQueueThatIsntThereIsFine() throws {
        XCTAssertNoThrow(try queue.delete())
        let stats = center()
        stats.setOn(false, now: now)
        XCTAssertFalse(defaults.bool(forKey: Stats.staleQueueKey))
    }

    func testTheQueueLivesInApplicationSupport() {
        XCTAssertEqual(StatsQueue.defaultURL.lastPathComponent, "stats-queue.json")
        XCTAssertEqual(StatsQueue.defaultURL.deletingLastPathComponent().lastPathComponent, "Stats", "in a folder of its own, left out of backups")
        XCTAssertEqual(StatsQueue.defaultURL.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent, "Application Support")
        XCTAssertEqual(StatsQueue.oldURL.deletingLastPathComponent().lastPathComponent, "Application Support", "where test builds kept it")
    }
}

/// What a center logged.
@MainActor
final class LogLines {
    var lines: [String] = []
}

/// One plain HTTP server on the loopback, which keeps the request's head and answers 200.
private final class HeaderServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "HeaderServer")
    private var head = Data()
    var request: String { queue.sync { String(decoding: head, as: UTF8.self) } }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: queue)
            read(connection)
        }
    }

    private func read(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self else { return }
            head.append(data ?? Data())
            // The head, then the body's two bytes.
            if let end = head.range(of: Data("\r\n\r\n".utf8)), head.count >= end.upperBound + 2 {
                connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                                completion: .contentProcessed { _ in connection.cancel() })
            } else if !done, error == nil {
                read(connection)
            }
        }
    }

    func url() async throws -> URL {
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: continuation.resume(returning: listener.port?.rawValue ?? 0)
                case let .failed(error): continuation.resume(throwing: error)
                default: return
                }
                listener.stateUpdateHandler = nil
            }
            listener.start(queue: queue)
        }
        return URL(string: "http://127.0.0.1:\(port)/ingest")!
    }

    func stop() { listener.cancel() }
}
