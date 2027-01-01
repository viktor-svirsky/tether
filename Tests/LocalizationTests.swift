import XCTest
@testable import TetherCore

/// Runs `body` with `table` as the whole translation: any other key shows as its English text.
func withTranslation(_ table: [String: String], language: String = "xx", _ body: () throws -> Void) throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let lproj = folder.appendingPathComponent("\(language).lproj", isDirectory: true)
    try FileManager.default.createDirectory(at: lproj, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try PropertyListSerialization.data(fromPropertyList: table, format: .xml, options: 0)
        .write(to: lproj.appendingPathComponent("Localizable.strings"))
    try Copy.$bundle.withValue(XCTUnwrap(Bundle(url: folder)), operation: body)
}

/// What a translation needs of the code: every sentence looked up whole, and nothing read back from
/// the words on screen. The translations here are made up, so a test sees which strings were used.
final class LocalizationTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()
    private let us = Locale(identifier: "en_US")
    private let now = Date(timeIntervalSince1970: 1_800_000_000) // 2027-01-15 08:00 UTC

    /// The note on Home puts the day and time inside a sentence: its own words, not the row's "Today
    /// at ..." with the first one lowered.
    func testTheLastStopSaysWhenInItsOwnWords() throws {
        try withTranslation(["today at %@": "heute um %@", "yesterday at %@": "gestern um %@", "on %@ at %@": "am %1$@ um %2$@",
                        "Today at %@": "Heute, %@", "Yesterday at %@": "Gestern, %@"]) {
            let when = { LastStop.when($0, now: self.now, calendar: self.calendar, locale: self.us) }
            XCTAssertEqual(when(now.addingTimeInterval(-3600)), "heute um 7:00\u{202F}AM")
            XCTAssertEqual(when(now.addingTimeInterval(-86_400)), "gestern um 8:00\u{202F}AM")
            XCTAssertEqual(when(now.addingTimeInterval(-3 * 86_400)), "am January 12 um 8:00\u{202F}AM")
        }
    }

    /// A count since a calendar month and one since a reset day are two sentences, told apart by the
    /// period itself and not by its words.
    func testTheRunningCountIsAWholeSentenceForEachPeriod() throws {
        try withTranslation(["this month": "diesen Monat", "%@ this month": "diesen Monat %@", "%@ since %@": "%1$@ seit %2$@",
                        "%@ of %@ this month": "diesen Monat %1$@ von %2$@", "%@ of %@ since %@": "%1$@ von %2$@ seit %3$@",
                        "Not used this month": "Diesen Monat nicht genutzt", "Nothing used since %@": "Nichts seit %@",
                        "since %@": "seit %@"]) {
            XCTAssertEqual(Format.used(0, .thisMonth), "Diesen Monat nicht genutzt")
            XCTAssertEqual(Format.used(3_000_000_000, .thisMonth), "diesen Monat 3 GB")
            XCTAssertEqual(Format.used(3_000_000_000, .since("Nov 15"), limit: 10_000_000_000), "3 GB von 10 GB seit Nov 15")
            XCTAssertEqual(Format.used(0, .since("Nov 15")), "Nichts seit Nov 15")
            XCTAssertEqual(Format.amount(0, of: 10_000_000_000, .thisMonth), "diesen Monat Zero KB von 10 GB".replacingOccurrences(of: "Zero KB", with: Format.bytes(0)))
            XCTAssertEqual(Format.Period.since("Nov 15").label, "seit Nov 15")
        }
    }

    /// The widget words a problem itself, in its own language: the app stores which one, not a sentence.
    func testTheWidgetsProblemIsStoredAsACaseAndWordedWhereItShows() throws {
        let saved = try JSONEncoder().encode(WidgetState(problem: .portTaken(port: "51820")))
        let noGroup = WidgetState(problem: .noGroup)
        try withTranslation(["Port %@ is taken": "Port %@ ist belegt", "No data": "Keine Daten", "Not running": "Läuft nicht"]) {
            let read = try JSONDecoder().decode(WidgetState.self, from: saved)
            XCTAssertEqual(read.detail, "Port 51820 ist belegt")
            XCTAssertEqual(read.title, "Läuft nicht")
            XCTAssertEqual(noGroup.title, "Keine Daten")
        }
    }

    /// A state an older Tether left: its problem is a sentence, shown as it is. A state with none, and
    /// one with a problem only a newer Tether knows.
    func testAnOlderAndANewerStateStillRead() throws {
        func read(_ extra: String) throws -> WidgetState {
            try JSONDecoder().decode(WidgetState.self, from: Data("{\"sharing\":false,\"awake\":false,\"connected\":[],\"vpn\":false,\"blockedWithoutVPN\":false\(extra)}".utf8))
        }
        let old = try read(",\"problem\":\"Port 51820 is taken\"")
        XCTAssertEqual(old.problem, .words("Port 51820 is taken"))
        XCTAssertEqual(old.detail, "Port 51820 is taken")
        XCTAssertEqual(old.title, "Not running")
        XCTAssertNil(try read("").problem)
        XCTAssertNil(try read(",\"problem\":null").problem)
        let newer = try read(",\"problem\":{\"is\":\"somethingNew\",\"port\":\"1\"}")
        XCTAssertEqual(newer.title, "Not running")
        XCTAssertEqual(newer.detail, "Open Tether to check")
    }

    /// Every case survives the app group, and the one the app and the widgets share with the status card.
    func testEveryWidgetProblemReadsBack() throws {
        let all: [WidgetProblem] = [.keysLocked, .keysUnreadable, .keysUnsaved, .portTaken(port: "51820"), .couldNotStart, .cantStay, .noGroup, .unknown]
        for problem in all {
            XCTAssertEqual(try JSONDecoder().decode(WidgetProblem.self, from: JSONEncoder().encode(problem)), problem)
        }
        for problem in [WireGuardProblem.keysLocked, .keysUnreadable, .keysUnsaved, .portTaken, .couldNotStart] {
            XCTAssertEqual(problem.widget.text, problem.title)
        }
    }

    /// The screen draws the number big and the unit small, from the two, not from the words.
    func testTheSpeedIsANumberAndAUnit() throws {
        let german = Locale(identifier: "de_DE")
        XCTAssertEqual(Format.speedParts(3_200_000, locale: german).number, "3,2")
        XCTAssertEqual(Format.speedParts(3_200_000, locale: german).unit, "Mbit/s")
        try withTranslation(["Mbit/s": "Мбит в секунду"]) {
            let parts = Format.speedParts(3_200_000, locale: us)
            XCTAssertEqual(parts.number, "3.2")
            XCTAssertEqual(parts.unit, "Мбит в секунду")
            XCTAssertEqual(Format.speed(3_200_000, locale: us), "3.2 Мбит в секунду")
        }
    }

    /// The restore list's identifiers don't follow the language.
    @MainActor
    func testARestoreChangeKeepsItsNameInAnyLanguage() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "LocalizationTests"))
        defaults.removePersistentDomain(forName: "LocalizationTests")
        defer { defaults.removePersistentDomain(forName: "LocalizationTests") }
        try withTranslation(["Stop sharing when idle": "Im Leerlauf stoppen"]) {
            let changes = TetherBackup.Settings(idleStopAfter: 600).changes(from: defaults, vpn: true)
            XCTAssertEqual(changes.map(\.title), ["Im Leerlauf stoppen"])
            XCTAssertEqual(changes.map(\.id), ["Stop sharing when idle"])
        }
    }

    /// The proxy's notice says the proxy in the screen's words. A device the user named "Proxy" keeps its name.
    func testOnlyTheProxyItselfIsNamedByTheTranslation() throws {
        let november = DateInterval(start: now, duration: 30 * 86_400)
        func title(proxy: Bool) -> String {
            LimitAlert(device: UUID(), name: ProxyStatus.name, kind: .near, used: 9, limit: 10, period: november, proxy: proxy)
                .notice(calendar: calendar, locale: us).title
        }
        try withTranslation(["Proxy": "Stellvertreter", "%@ is near its limit": "%@ ist fast am Limit"]) {
            XCTAssertEqual(title(proxy: true), "Stellvertreter ist fast am Limit")
            XCTAssertEqual(title(proxy: false), "Proxy ist fast am Limit")
        }
    }

    /// The chart's words for the busiest day are their own, not the day's title lowered.
    @MainActor
    func testTheChartSummaryDoesNotLowerADaysTitle() throws {
        let id = UUID(), store = UsageHistoryStore(url: nil)
        store.add(TrafficTotals(bytesUp: 0, bytesDown: 5_000_000), to: id, name: "iPad", at: now, in: calendar.timeZone)
        let days = UsageDays(try XCTUnwrap(store.history), of: id, at: now, in: calendar.timeZone)
        try withTranslation(["Today": "Heute", "%@ in %lld days. Most today, %@.": "%1$@ in %2$lld Tagen. Am meisten heute, %3$@."]) {
            XCTAssertEqual(days.summary(calendar: calendar, locale: us), "5 MB in 31 Tagen. Am meisten heute, 5 MB.")
        }
    }

    /// The screen speaks its language, and what's copied for a bug report stays English.
    func testDiagnosticsAreCopiedInEnglish() throws {
        try withTranslation(["WireGuard port": "WireGuard-Port", "Listening on": "Hört auf", "Not listening": "Hört nicht"]) {
            let shown = Diagnostics.sections(ServerDiagnostics(), sharing: false)
            XCTAssertEqual(shown.first?.title, "WireGuard-Port")
            XCTAssertEqual(shown.first?.rows.first?.value, "Hört nicht")
            let copied = Diagnostics.all(Diagnostics.english(ServerDiagnostics(), sharing: false), header: "h")
            XCTAssertTrue(copied.hasPrefix("h\n\nWireGuard port\nListening on: Not listening\n"), copied)
        }
    }

    /// The ordinal follows the words' language: the catalog says which, so a sentence still in English
    /// has an English one.
    func testTheResetDaysOrdinalIsInTheWordsLanguage() throws {
        XCTAssertEqual(ResetDay(1)!.label, "1st")
        try withTranslation([:], language: "de") {
            XCTAssertEqual(ResetDay(1)!.label, "1st", "German iPhone, this one not translated yet")
        }
        try withTranslation(["ordinal.language": "de"]) {
            XCTAssertEqual(ResetDay(1)!.label, "1.")
        }
    }

    /// Where a day of the month takes a counter or nothing, it isn't numbered as a rank.
    func testTheResetDayIsWrittenAsADayWhereTheLanguageDoesntRankIt() throws {
        for (language, first) in [("ja", "1日"), ("zh-Hans", "1日"), ("zh-Hant", "1日"), ("ko", "1일"), ("id", "1"), ("vi", "1"), ("bn", "1")] {
            try withTranslation(["ordinal.language": language]) {
                XCTAssertEqual(ResetDay(1)!.label, first, language)
            }
        }
    }

    /// Space between letters pulls apart scripts that join them, and spreads ones without words.
    func testLettersAreSpacedOnlyInScriptsThatAllowIt() {
        for language in ["ar", "hi", "bn", "zh-Hans", "zh-Hant", "ja", "ko"] {
            XCTAssertEqual(Copy.letterSpacing(2, language: language), 0, language)
        }
        for language in ["en", "de", "ru", "pt-BR", "vi"] {
            XCTAssertEqual(Copy.letterSpacing(2, language: language), 2, language)
        }
    }

    /// A monospaced font cuts Arabic's joined letters apart, whatever their spacing.
    func testArabicCaptionsAreNotMonospaced() {
        XCTAssertFalse(Copy.monospaces(language: "ar"))
        XCTAssertTrue(Copy.monospaces(language: "en"))
        XCTAssertTrue(Copy.monospaces(language: "ru"))
    }

    /// The Home title shrinks before it breaks inside a word.
    func testATitleHasNoMoreLinesThanWords() {
        XCTAssertEqual(Copy.titleLines("Compartiendo"), 1)
        XCTAssertEqual(Copy.titleLines("Идет раздача"), 2)
        XCTAssertEqual(Copy.titleLines("共享中"), 1)
        XCTAssertEqual(Copy.titleLines("没有设备连接"), 1)
        XCTAssertEqual(Copy.titleLines("接続中のデバイスなし"), 2, "too long for one line at the largest text")
        XCTAssertEqual(Copy.titleLines("まだTetherを使っているデバイスはありません"), 3, "a long one without spaces wraps")
    }

    /// The Stats screen writes its dates as the region does.
    func testTheStatsDaysAreWrittenAsTheRegionWritesThem() {
        XCTAssertEqual(StatsRow.when("2026-10-03", now: now, locale: Locale(identifier: "de_DE")), "3. Oktober")
        XCTAssertEqual(StatsRow.when("2026-10-03", now: now, locale: us), "October 3")
    }

    /// The build that was never refreshed is a sentence of its own, not "since" plus a phrase.
    func testAProfileWithoutItsDayHasItsOwnSentence() throws {
        try withTranslation(["if it hasn't been refreshed since this copy was signed": "wenn diese Kopie nicht erneuert wurde",
                        "if it hasn't been refreshed since %@": "seit %@ nicht erneuert"]) {
            XCTAssertEqual(AppExpiry.unless(nil), "wenn diese Kopie nicht erneuert wurde")
        }
    }
}

/// The catalog's English plural forms, as `swift test` compiles them: one of something isn't "1 things",
/// wherever the count stands in the sentence.
final class PluralTests: XCTestCase {
    func testOneAndSeveral() {
        XCTAssertEqual(UsingTether.headline(devices: 1, proxy: false, paused: 0, added: true), "1 device connected")
        XCTAssertEqual(UsingTether.headline(devices: 2, proxy: true, paused: 0, added: true), "2 devices connected and the proxy in use")
        XCTAssertEqual(UsingTether.headline(devices: 0, proxy: false, paused: 1, added: true), "1 device paused")
        XCTAssertEqual(Backup.contents(devices: 1), "1 device and your settings.")
        XCTAssertEqual(Backup.contents(devices: 3), "3 devices and your settings.")
        XCTAssertEqual(AppExpiry.when(expires: Date(timeIntervalSince1970: 1_800_172_800), now: Date(timeIntervalSince1970: 1_800_000_000),
                                      calendar: Calendar(identifier: .gregorian)), "in 2 days")
        var link = LinkQuality()
        link.at = Date(timeIntervalSince1970: 1_800_000_000)
        link.sent = 1
        XCTAssertEqual(link.footer(name: "iPad")?.hasPrefix("iPad didn't answer 1 ping at "), true, "\(link.footer(name: "iPad") ?? "")")
        link.sent = 20
        XCTAssertEqual(link.footer(name: "iPad")?.hasPrefix("iPad didn't answer 20 pings at "), true)
    }
}
