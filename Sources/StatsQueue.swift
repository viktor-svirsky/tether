import Foundation

/// The rows waiting to be sent (#431): one JSON file, `stats-queue.json` in Application Support,
/// readable after the first unlock so a background round can add to it. At most 200 rows or 256 KB,
/// the oldest dropped first, and rows older than 14 days are dropped unsent.
struct StatsQueue {
    let url: URL

    static let maxRows = 200
    static let maxBytes = 256 * 1024
    static let maxAgeDays = 14

    /// The file in Application Support.
    static var defaultURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("stats-queue.json")
    }

    /// The rows, oldest first. A file that can't be read is treated as empty, and a row in a form the
    /// server doesn't take is skipped.
    func load() -> [StatsRow] {
        guard let data = try? Data(contentsOf: url),
              let batch = try? JSONDecoder().decode(Stats.Batch.self, from: data) else { return [] }
        return batch.rows.filter(\.isValid)
    }

    /// Adds rows, then trims: too old, too many, too big. Returns what's kept.
    @discardableResult
    func append(_ rows: [StatsRow], now: Date) throws -> [StatsRow] {
        let kept = Self.trim(load() + rows.filter(\.isValid), now: now)
        try save(kept)
        return kept
    }

    /// Drops rows past 14 days from the file too, so none waits there or goes out after it expired,
    /// also with nothing new coming in. Returns what's kept.
    @discardableResult
    func expire(now: Date) throws -> [StatsRow] {
        let rows = load()
        let kept = Self.trim(rows, now: now)
        if kept != rows { try save(kept) }
        return kept
    }

    /// Takes away what was sent, each row once, leaving what came in meanwhile.
    @discardableResult
    func remove(_ sent: [StatsRow]) throws -> [StatsRow] {
        var rows = load()
        for row in sent {
            if let index = rows.firstIndex(of: row) { rows.remove(at: index) }
        }
        try save(rows)
        return rows
    }

    /// The file goes, when stats are turned off.
    func delete() {
        try? FileManager.default.removeItem(at: url)
    }

    private func save(_ rows: [StatsRow]) throws {
        guard !rows.isEmpty else {
            delete()
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try Stats.body(rows).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try Stats.body(rows).write(to: url, options: .atomic)
        #endif
    }

    /// Rows from within the last 14 days, at most 200, and at most 256 KB encoded: the newest kept.
    static func trim(_ rows: [StatsRow], now: Date) -> [StatsRow] {
        let oldest = Stats.day(now.addingTimeInterval(-Double(maxAgeDays) * 86_400))
        // "yyyy-MM-dd" sorts as the dates do.
        var kept = Array(rows.filter { $0.day >= oldest }.suffix(maxRows))
        while kept.count > 1, ((try? Stats.body(kept).count) ?? 0) > maxBytes {
            kept.removeFirst()
        }
        if kept.count == 1, ((try? Stats.body(kept).count) ?? 0) > maxBytes { kept.removeAll() }
        return kept
    }
}
