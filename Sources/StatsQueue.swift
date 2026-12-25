import Foundation

/// The rows waiting to be sent (#431): one JSON file, `Stats/stats-queue-2.json` in Application Support,
/// readable after the first unlock so a background round can add to it, and left out of backups. At most 200 rows or 256 KB,
/// the oldest dropped first, and rows older than 14 days are dropped unsent.
struct StatsQueue {
    let url: URL
    /// Called before each write of the file, for the tests: what's kept beside it has to be right by then.
    var willSave: (() -> Void)?

    static let maxRows = 200
    static let maxBytes = 256 * 1024
    static let maxAgeDays = 14

    /// The file, in a folder of its own in Application Support, so the folder can be left out of
    /// backups along with it.
    static var defaultURL: URL { fileURL(in: support) }

    static func fileURL(in support: URL) -> URL {
        support.appendingPathComponent("Stats", isDirectory: true).appendingPathComponent("stats-queue-2.json")
    }

    /// Earlier files, which the app deletes unread: test builds kept one in Application Support
    /// itself, and the one in `Stats` could hold reports of an app Tether ran inside, such as
    /// LiveContainer, which its rows don't say.
    static func deleteEarlier(in support: URL = support) {
        for name in ["stats-queue.json", "Stats/stats-queue.json"] {
            try? FileManager.default.removeItem(at: support.appendingPathComponent(name))
        }
    }

    static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// The rows, oldest first. A file that can't be read is treated as empty, and a row in a form the
    /// server doesn't take is skipped.
    func load() -> [StatsRow] {
        read() ?? []
    }

    /// The rows, or nil when the file can't be read yet, as before the iPhone's first unlock after a
    /// restart. Only a file the error says isn't there is an empty queue, so a folder that can't be
    /// looked into isn't taken for one with nothing in it. A file in a form this app didn't write is
    /// an empty queue too.
    func read() -> [StatsRow]? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return Self.isMissing(error) ? [] : nil
        }
        guard let batch = try? JSONDecoder().decode(Stats.Batch.self, from: data) else { return [] }
        return batch.rows.filter(\.isValid)
    }

    /// The file can't be read yet, so nothing on it is changed.
    struct Unreadable: Error {}

    /// What every change to the file starts from: the rows as they're on it, never a file that can't
    /// be read taken as empty, which would write over or delete what's on it.
    private func snapshot() throws -> [StatsRow] {
        guard let rows = read() else { throw Unreadable() }
        return rows
    }

    /// Whether `error` says the file, or a folder on its way, isn't there.
    static func isMissing(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain,
           [CocoaError.fileNoSuchFile.rawValue, CocoaError.fileReadNoSuchFile.rawValue].contains(error.code) {
            return true
        }
        if error.domain == NSPOSIXErrorDomain, error.code == Int(ENOENT) { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(ENOENT) {
            return true
        }
        return false
    }

    /// Adds rows, then trims: too old, too many, too big. Returns what's kept. While a send is on its
    /// way nothing is trimmed (`trim: false`), so the rows it carries stay at the front until it returns.
    @discardableResult
    func append(_ rows: [StatsRow], now: Date, trim: Bool = true) throws -> [StatsRow] {
        let all = try snapshot() + rows.filter(\.isValid)
        let kept = trim ? Self.trim(all, now: now) : all
        try save(kept)
        return kept
    }

    /// Drops rows past 14 days from the file too, so none waits there or goes out after it expired,
    /// also with nothing new coming in. Returns what's kept.
    @discardableResult
    func expire(now: Date) throws -> [StatsRow] {
        let rows = try snapshot()
        let kept = Self.trim(rows, now: now)
        if kept != rows { try save(kept) }
        return kept
    }

    /// Takes every row `gone` picks off the file. Returns what's kept.
    @discardableResult
    func drop(where gone: (StatsRow) -> Bool) throws -> [StatsRow] {
        let kept = try snapshot().filter { !gone($0) }
        try save(kept)
        return kept
    }

    /// Takes away what was sent, then trims what waited behind it. It went out as the oldest rows, and
    /// nothing was trimmed while it was on its way, so it's still the front of the queue. Only as many
    /// rows at the front as are the sent ones, in order, go: a row that came in meanwhile, even one
    /// just like a sent one, is behind them and stays.
    @discardableResult
    func remove(_ sent: [StatsRow], now: Date) throws -> [StatsRow] {
        let kept = Self.trim(Self.after(sent, in: try snapshot()), now: now)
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
    /// can't be removed throws, so the caller doesn't take it as gone. Removed straight away rather
    /// than looked for first, since a folder that can't be looked into hides a file that's there.
    func delete() throws {
        try Self.delete(url)
    }

    static func delete(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error where isMissing(error) {
            return
        }
    }

    private func save(_ rows: [StatsRow]) throws {
        willSave?()
        guard !rows.isEmpty else {
            try delete()
            return
        }
        try Self.write(Stats.body(rows), to: url)
    }

    /// Writes the file whole, readable after the first unlock. `StatsRecorder` and `UsageHistoryStore` write theirs with it.
    static func write(_ data: Data, to url: URL) throws {
        // Not in the iPhone's backups: it stays on this iPhone, and is gone once it's deleted here, as
        // the queue is when it's sent or turned off. The folder is left out first, which leaves out
        // what's in it, so nothing is written when that fails. The file is left out too, after every
        // write, since an atomic write is a new file; the folder already covers it, so a failure there
        // doesn't fail the write.
        var folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
        var file = url
        try? file.setResourceValues(values)
    }

    /// Rows from within the last 14 days, at most 200, and at most 256 KB encoded: the newest kept.
    static func trim(_ rows: [StatsRow], now: Date) -> [StatsRow] {
        kept(rows, now: now).map { rows[$0] }
    }

    /// The first day a row can still be from.
    static func oldestDay(now: Date) -> String {
        Stats.day(now.addingTimeInterval(-Double(maxAgeDays) * 86_400))
    }

    /// The positions in `rows` that `trim` keeps, in order: by position, so two equal rows are told
    /// apart.
    static func kept(_ rows: [StatsRow], now: Date) -> [Int] {
        let oldest = oldestDay(now: now)
        // "yyyy-MM-dd" sorts as the dates do.
        let kept = Array(rows.indices.filter { rows[$0].day >= oldest }.suffix(maxRows))
        // Each row encoded once, the oldest taken off until the rest fit.
        let sizes = Stats.sizes(kept.map { rows[$0] })
        var first = 0
        while first < kept.count, Stats.bodySize(sizes[first...]) > maxBytes { first += 1 }
        return Array(kept[first...])
    }
}
