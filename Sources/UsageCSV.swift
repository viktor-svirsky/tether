import Foundation

/// What each device used each day as a CSV file (#348), to check against the carrier's bill. Foundation
/// only, so `swift test` covers it.
///
/// RFC 4180: a comma between fields, CR LF after each line, and a field with a comma, quote or line
/// break in quotes. The byte order mark in front is for Excel, which reads a name's letters wrong
/// without it.
enum UsageCSV {
    /// Settings' row, which shares the file or says why there's none.
    enum Row: Equatable {
        case ready, empty, unreadable

        init(_ history: UsageHistory?) {
            self = history.map { $0.devices.isEmpty ? .empty : .ready } ?? .unreadable
        }

        var note: String {
            switch self {
            case .ready: String(localized: "A CSV file with the bytes each device used each day, removed devices too.", bundle: Copy.bundle)
            case .empty: String(localized: "Nothing to export yet. Each day a device uses Tether from now on counts.", bundle: Copy.bundle)
            case .unreadable: UsageDays.unreadable
            }
        }
    }

    static var title: String { String(localized: "Export data per day", bundle: Copy.bundle) }

    /// A line for each device's day, in the order of `UsageHistory.rows`, the bytes as whole numbers.
    /// Two devices with one name have a line each.
    static func text(_ history: UsageHistory) -> String {
        "\u{FEFF}" + (["date,device,down_bytes,up_bytes"]
            + history.rows.map { "\($0.day),\(field($0.name)),\($0.used.bytesDown),\($0.used.bytesUp)" })
            .map { $0 + "\r\n" }.joined()
    }

    /// "Tether data per day 2026-10-17.csv", the last day in it.
    static func fileName(at date: Date, in timeZone: TimeZone) -> String {
        "Tether data per day \(Stats.day(date, in: timeZone)).csv"
    }

    /// A name as one field. Looks at Unicode scalars: Swift takes CR LF, or a comma with an accent over
    /// it, as one character that's neither.
    private static func field(_ name: String) -> String {
        let text = (startsAFormula(name) ? "'" : "") + name
        guard text.unicodeScalars.contains(where: { ",\"\r\n".unicodeScalars.contains($0) }) else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
    }

    /// Whether a spreadsheet may run the cell instead of showing it (OWASP, CSV Injection): one that
    /// starts with a sign a formula does, the full-width ones too, or with a tab or a line break. Spaces
    /// and characters that don't show may be dropped before it looks.
    private static func startsAFormula(_ name: String) -> Bool {
        if let first = name.unicodeScalars.first, "\t\r\n".unicodeScalars.contains(first) { return true }
        let start = name.unicodeScalars.first { !$0.properties.isWhitespace && ![.control, .format].contains($0.properties.generalCategory) }
        return start.map { "=+-@＝＋－＠".unicodeScalars.contains($0) } ?? false
    }

    // MARK: The file

    private static var folder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("TetherUsage", isDirectory: true) }

    /// Written when the share sheet asks for it, and only readable while the iPhone is unlocked. The
    /// sheet takes a copy, see `UsageFile`. It may ask twice, so a new file replaces the last one in one
    /// step and never takes it away from under a copy.
    static func write(_ text: String, named name: String) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }

    /// When Settings closes, and at launch for one left by a crash.
    static func removeFile() {
        try? FileManager.default.removeItem(at: folder)
    }
}
