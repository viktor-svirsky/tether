import XCTest
@testable import TetherCore

/// The CSV Settings exports (#348): its rows and units, a device's name kept as text whatever it holds,
/// and the file it's shared from.
@MainActor
final class UsageCSVTests: XCTestCase {
    private let newYork = TimeZone(identifier: "America/New_York")!
    private let first = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    private let second = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    private func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    /// The line a device with this name gets, after its date.
    private func line(_ name: String) throws -> String {
        let store = UsageHistoryStore(url: nil)
        store.add(TrafficTotals(bytesUp: 1, bytesDown: 2), to: first, name: name, at: date("2026-10-17T12:00:00-04:00"), in: newYork)
        let text = UsageCSV.text(try XCTUnwrap(store.history))
        let start = "\u{FEFF}date,device,down_bytes,up_bytes\r\n2026-10-17,"
        XCTAssertTrue(text.unicodeScalars.starts(with: start.unicodeScalars), text)
        return String(String.UnicodeScalarView(text.unicodeScalars.dropFirst(start.unicodeScalars.count)))
    }

    /// Whole bytes, by day, then name, then id, with the bytes in the order the header says. Two devices
    /// with one name stay two rows.
    func testItHasARowForEachDevicesDay() throws {
        let store = UsageHistoryStore(url: nil)
        store.add(TrafficTotals(bytesUp: 7, bytesDown: 8), to: second, name: "iPad", at: date("2026-10-17T12:00:00-04:00"), in: newYork)
        store.add(TrafficTotals(bytesUp: 5, bytesDown: 6), to: first, name: "iPad", at: date("2026-10-17T12:00:00-04:00"), in: newYork)
        store.add(TrafficTotals(bytesUp: 0, bytesDown: 3_000_000_000), to: second, name: "iPad", at: date("2026-10-16T12:00:00-04:00"), in: newYork)
        store.add(TrafficTotals(bytesUp: .max, bytesDown: 1), to: UUID(), name: "Proxy", at: date("2026-10-16T23:59:59-04:00"), in: newYork)
        let text = UsageCSV.text(try XCTUnwrap(store.history))
        XCTAssertEqual(text, "\u{FEFF}date,device,down_bytes,up_bytes\r\n"
            + "2026-10-16,Proxy,1,18446744073709551615\r\n"
            + "2026-10-16,iPad,3000000000,0\r\n"
            + "2026-10-17,iPad,6,5\r\n"
            + "2026-10-17,iPad,8,7\r\n")
        XCTAssertEqual(UsageCSV.text(try XCTUnwrap(store.history)), text, "the same each time")
    }

    func testANameIsQuotedOnlyWhenItHasTo() throws {
        XCTAssertEqual(try line("Viktor's iPad (2)"), "Viktor's iPad (2),2,1\r\n")
        XCTAssertEqual(try line("Ноутбук 💻"), "Ноутбук 💻,2,1\r\n")
        XCTAssertEqual(try line("iPad, old"), "\"iPad, old\",2,1\r\n")
        XCTAssertEqual(try line("13\" Mac"), "\"13\"\" Mac\",2,1\r\n")
        // Swift takes a return and a new line as one character.
        for end in ["\n", "\r", "\r\n"] { XCTAssertEqual(try line("a\(end)b"), "\"a\(end)b\",2,1\r\n") }
        // Or a comma, or a quote, with an accent over it.
        XCTAssertEqual(try line("a,\u{301}b"), "\"a,\u{301}b\",2,1\r\n")
        XCTAssertEqual(try line("a\"\u{301}b"), "\"a\"\"\u{301}b\",2,1\r\n")
    }

    /// A spreadsheet runs a cell that starts like this as a formula, whoever named the device. An
    /// apostrophe in front makes it text.
    func testANameIsNeverAFormula() throws {
        for start in ["=", "+", "-", "@", "＝", "＋", "－", "＠", " =", "\u{A0}=", "\u{200B}=", "=\u{301}"] {
            XCTAssertEqual(try line(start + "1+1"), "'\(start)1+1,2,1\r\n", start)
        }
        XCTAssertEqual(try line("\t=1"), "'\t=1,2,1\r\n")
        XCTAssertEqual(try line("\r=1"), "\"'\r=1\",2,1\r\n")
        XCTAssertEqual(try line("\tiPad"), "'\tiPad,2,1\r\n", "a tab first is enough")
        XCTAssertEqual(try line("=HYPERLINK(\"http://a.example\",\"b\")"), "\"'=HYPERLINK(\"\"http://a.example\"\",\"\"b\"\")\",2,1\r\n")
        XCTAssertEqual(try line("a=1"), "a=1,2,1\r\n", "only at the start")
        XCTAssertEqual(try line("iPad-2"), "iPad-2,2,1\r\n")
    }

    /// In a calendar of the iPhone's own too, as the days in it are.
    func testTheFileIsNamedForItsDay() {
        let late = date("2026-10-18T03:59:00Z")
        XCTAssertEqual(UsageCSV.fileName(at: late, in: newYork), "Tether data per day 2026-10-17.csv")
        XCTAssertEqual(UsageCSV.fileName(at: late, in: TimeZone(identifier: "Europe/Kyiv")!), "Tether data per day 2026-10-18.csv")
    }

    /// Nothing to share is said in place of the row, and a history that can't be read isn't taken for none.
    func testTheRowSaysWhatItSharesOrWhyItCant() throws {
        let store = UsageHistoryStore(url: nil)
        XCTAssertEqual(UsageCSV.Row(store.history), .empty)
        XCTAssertEqual(UsageCSV.Row(nil), .unreadable)
        store.add(TrafficTotals(bytesUp: 1, bytesDown: 2), to: first, name: "iPad", at: date("2026-10-17T12:00:00-04:00"), in: newYork)
        XCTAssertEqual(UsageCSV.Row(store.history), .ready)
        XCTAssertEqual(Set([UsageCSV.Row.empty, .unreadable, .ready].map(\.note)).count, 3)
    }

    /// The file is there while the share sheet may ask for it again, gone once Settings closes and at the
    /// next launch.
    func testTheFileIsRemoved() throws {
        let probe = FileManager.default.temporaryDirectory.appendingPathComponent("probe-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: probe) }
        do { try Data().write(to: probe, options: [.atomic, .completeFileProtection]) } catch {
            throw XCTSkip("The Mac is locked: a file only readable while unlocked can't be written")
        }
        defer { UsageCSV.removeFile() }
        let yesterday = try UsageCSV.write("a", named: "a.csv")
        let old = try UsageCSV.write("b", named: "b.csv")
        let new = try UsageCSV.write("é", named: "b.csv")
        XCTAssertEqual(new, old)
        XCTAssertEqual(try Data(contentsOf: new), Data("é".utf8))
        XCTAssertEqual(try Data(contentsOf: yesterday), Data("a".utf8), "still being copied, maybe")
        UsageCSV.removeFile()
        XCTAssertFalse(FileManager.default.fileExists(atPath: new.deletingLastPathComponent().path))
        UsageCSV.removeFile() // nothing there
    }

    /// What the demo's Settings shares: the iPad's days, today's not saved yet, and those of a device
    /// removed since, which no screen shows any more.
    func testTheSessionsFileHasTheRemovedDevicesToo() throws {
        _ = DemoState(.sharing).settingsDefaults()
        let session = DemoState(.sharing).makeSession()
        let file = try session.usageFile()
        XCTAssertEqual(file.name, "Tether data per day 2026-10-17.csv")
        let lines = file.text.components(separatedBy: "\r\n")
        XCTAssertEqual(Array(lines.prefix(3)), ["\u{FEFF}date,device,down_bytes,up_bytes", "2026-10-01,Old laptop,350000000,25000000", "2026-10-01,iPad,90000000,3000000"])
        XCTAssertEqual(lines.suffix(2), ["2026-10-17,iPad,600000000,20000000", ""], "today's, and a line break at the end")
        XCTAssertFalse(session.wireGuardPeers.contains { $0.name == "Old laptop" })
        XCTAssertEqual(session.usageRow, .ready)
        XCTAssertEqual(DemoState(.waiting).makeSession().usageRow, .empty)
        let unreadable = DemoState(.historyUnreadable).makeSession()
        XCTAssertEqual(unreadable.usageRow, .unreadable)
        XCTAssertThrowsError(try unreadable.usageFile(), "not an empty file")
    }
}
