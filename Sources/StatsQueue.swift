import Foundation

/// The rows waiting to be sent (#431): one JSON file, `stats-queue.json` in Application Support,
/// readable after the first unlock so a background round can add to it, and left out of backups. At most 200 rows or 256 KB,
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

    /// Adds rows, then trims: too old, too many, too big. Returns what's kept. While a send is on its
    /// way nothing is trimmed (`trim: false`), so the rows it carries stay at the front until it returns.
    @discardableResult
    func append(_ rows: [StatsRow], now: Date, trim: Bool = true) throws -> [StatsRow] {
        let all = load() + rows.filter(\.isValid)
        let kept = trim ? Self.trim(all, now: now) : all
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

    /// Takes away what was sent, then trims what waited behind it. It went out as the oldest rows, and
    /// nothing was trimmed while it was on its way, so it's still the front of the queue. Only as many
    /// rows at the front as are the sent ones, in order, go: a row that came in meanwhile, even one
    /// just like a sent one, is behind them and stays.
    @discardableResult
    func remove(_ sent: [StatsRow], now: Date) throws -> [StatsRow] {
        let kept = Self.trim(Self.after(sent, in: load()), now: now)
        try save(kept)
        return kept
    }

    /// `rows` without the sent ones at its front: only as many as match them there, in order.
    static func after(_ sent: [StatsRow], in rows: [StatsRow]) -> [StatsRow] {
        var count = 0
        while count < sent.count, count < rows.count, rows[count] == sent[count] { count += 1 }
        return Array(rows.dropFirst(count))
    }

    /// The file goes, when stats are turned off. No file is already gone; one that's there and
    /// can't be removed throws, so the caller doesn't take it as gone.
    func delete() throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    private func save(_ rows: [StatsRow]) throws {
        guard !rows.isEmpty else {
            try delete()
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try Stats.body(rows).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try Stats.body(rows).write(to: url, options: .atomic)
        #endif
        // Not in the iPhone's backups: what's waiting stays on this iPhone, and goes once it's sent or
        // turned off. Set after every write, since an atomic write is a new file. A failure here
        // doesn't undo the write, so it doesn't fail it.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var file = url
        try? file.setResourceValues(values)
    }

    /// Rows from within the last 14 days, at most 200, and at most 256 KB encoded: the newest kept.
    static func trim(_ rows: [StatsRow], now: Date) -> [StatsRow] {
        let oldest = Stats.day(now.addingTimeInterval(-Double(maxAgeDays) * 86_400))
        // "yyyy-MM-dd" sorts as the dates do.
        let kept = Array(rows.filter { $0.day >= oldest }.suffix(maxRows))
        // Each row encoded once, the oldest taken off until the rest fit.
        let sizes = Stats.sizes(kept)
        var first = 0
        while first < kept.count, Stats.bodySize(sizes[first...]) > maxBytes { first += 1 }
        return Array(kept[first...])
    }
}
