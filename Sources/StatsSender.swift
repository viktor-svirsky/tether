import CryptoKit
import Foundation

/// Where stats go: the ingest function's address and its publishable key, from the build's
/// Info.plist, which release.yml fills from the repository's secrets. A build from source, a Debug
/// build or a demo has none, so it sends nothing.
struct StatsConfig: Equatable, Sendable {
    var url: URL
    var key: String

    static let urlKey = "TetherStatsURL"
    static let keyKey = "TetherStatsKey"

    /// Nil unless both are there: an https address with a host, and a key with no spaces.
    init?(info: [String: Any]?) {
        guard let text = info?[Self.urlKey] as? String, let key = info?[Self.keyKey] as? String else { return nil }
        self.init(url: text, key: key)
    }

    init?(url text: String, key: String) {
        guard let url = URL(string: text), url.scheme == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil,
              key.range(of: #"^[A-Za-z0-9_.-]{8,256}$"#, options: .regularExpression) != nil else { return nil }
        self.url = url
        self.key = key
    }
}

/// What a send came to.
enum StatsSendResult: Equatable {
    /// 2xx: the rows are deleted.
    case sent(rows: Int)
    /// 4xx other than 429: sending the same rows again won't help, so they're dropped.
    case dropped(rows: Int, status: Int)
    /// 429, 5xx or no answer: the rows stay, and the next try waits longer.
    case failed
    /// Nothing to do: off, no address, the note not seen yet, nothing waiting, or not time yet.
    case notDue
}

/// What became of rows given to `StatsCenter.add`.
enum StatsAddResult: Equatable {
    /// On the file.
    case stored
    /// The file can't be written now: they're to be given again.
    case retryLater
    /// Never kept: stats off, not a row the server takes, from before stats were on, or too old or
    /// too big for the queue.
    case discarded
}

/// One POST to the ingest function.
protocol StatsTransport: Sendable {
    /// The status code. `token` is the batch's, the same on every retry of it (#446).
    func post(_ body: Data, token: String, config: StatsConfig, userAgent: String) async throws -> Int
}

/// URLSession, ephemeral: no cookies, no cache, no credentials kept. Only the key, the content type,
/// the User-Agent, the batch's token and a fixed language go with the body.
struct URLSessionStatsTransport: StatsTransport, @unchecked Sendable {
    var configuration: URLSessionConfiguration = .ephemeral

    func post(_ body: Data, token: String, config: StatsConfig, userAgent: String) async throws -> Int {
        // A copy, so the one given is never changed. Only read here, so the struct is safe to share.
        let configuration = (configuration.copy() as? URLSessionConfiguration) ?? .ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 20
        // No redirect is followed: the body goes to the address in the build and nowhere else, and only
        // that address's own answer counts, so a redirect is a 3xx and the rows wait.
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (_, response) = try await session.upload(for: Self.request(config: config, userAgent: userAgent, token: token), from: body)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    /// Answers every redirect with no.
    final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            nil
        }
    }

    /// Supabase's new keys go in `apikey`, never as a bearer token.
    static func request(config: StatsConfig, userAgent: String, token: String) -> URLRequest {
        var request = URLRequest(url: config.url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue(config.key, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        // Or URLSession puts the iPhone's languages there.
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        request.setValue(token, forHTTPHeaderField: "Idempotency-Key")
        return request
    }
}

/// When the next send may go: about once a day, and after a failure 1 hour, 4 hours, then a day.
enum StatsSchedule {
    static let day: TimeInterval = 86_400
    static let backoff: [TimeInterval] = [3_600, 4 * 3_600, 86_400]

    static func afterFailure(_ failures: Int) -> TimeInterval {
        backoff[min(max(failures, 1), backoff.count) - 1]
    }

    /// The most rows and bytes in one request, as the ingest function takes.
    static let maxRows = 50
    static let maxBytes = 512 * 1024

    /// The oldest rows that fit in one request.
    static func batch(_ rows: [StatsRow]) -> [StatsRow] {
        let batch = Array(rows.prefix(maxRows))
        let sizes = Stats.sizes(batch)
        var count = batch.count
        while count > 1, Stats.bodySize(sizes[..<count]) > maxBytes { count -= 1 }
        return Array(batch[..<count])
    }
}

/// Stats on the iPhone (#431): the switch, the queue, and the daily send. What the Stats screen
/// shows comes from here, and so does the request, with the same encoder.
@MainActor
final class StatsCenter {
    let defaults: UserDefaults
    let queue: StatsQueue
    /// Nil in a build that has nowhere to send: it still keeps rows, so the Stats screen shows them.
    let config: StatsConfig?
    let userAgent: String
    private let transport: StatsTransport
    private let log: @MainActor (String) -> Void
    /// Called before anything the screens show changes.
    var willChange: (() -> Void)?
    /// Called when the switch turns off, for what's kept beside the queue, see `StatsRecorder`.
    var onOff: (() -> Void)?

    private(set) var rows: [StatsRow]
    private var sending: Task<StatsSendResult, Never>?
    /// The body of the send under way: what the Stats screen shows while it's out, since rows that came
    /// in meanwhile go in a later request.
    private var sendingBody: Data?
    /// A send asked for by a round and not begun yet, so the next round doesn't ask again.
    private var starting = false
    /// Turning stats off moves this on, so a send that was under way changes nothing when it returns.
    private var generation = 0
    /// Rows past 14 days are off the screen but still on the file, since it couldn't be read, put right
    /// or rewritten. Nothing is sent until the file is trimmed too, since a send takes its batch off the
    /// file's front.
    private var expiryOwed = false
    /// While the file can't be trimmed: how many of the rows a day's send owes are off the screen and
    /// still on the file. The count kept in the settings goes by the file, and drops only once the file
    /// is trimmed, so it isn't taken off twice.
    private var owedOffScreen = 0
    /// The same for the rows of a request to be tried again (`Stats.pendingKey`).
    private var pendingOffScreen = 0
    /// The file is there but can't be read yet, as before the first unlock after a restart. Nothing is
    /// sent, and nothing is counted off what a day's send owes, until it can be; each round tries again.
    private var unread = false
    /// Whether stats are on can't be read yet, see `KeptChoices.statsKnown`. Nothing is kept or sent, and
    /// the queue's file is left alone, until `choiceIsKnown`.
    private(set) var waiting: Bool

    init(defaults: UserDefaults, queue: StatsQueue, config: StatsConfig?, appVersion: String, choiceKnown: Bool = true,
         transport: StatsTransport = URLSessionStatsTransport(), now: Date = Date(),
         log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.defaults = defaults
        self.queue = queue
        self.config = config
        userAgent = "Tether/\(Stats.isVersion(appVersion) ? appVersion : "0")"
        self.transport = transport
        self.log = log
        rows = []
        waiting = !choiceKnown
        if choiceKnown { begin(now: now) }
    }

    /// The settings say whether stats are on after all: what a launch does with that.
    func choiceIsKnown(now: Date = Date()) {
        guard waiting else { return }
        willChange?()
        waiting = false
        begin(now: now)
    }

    private func begin(now: Date) {
        if Stats.isOn(in: defaults) {
            if defaults.object(forKey: Stats.onSinceKey) == nil { defaults.set(now, forKey: Stats.onSinceKey) }
            if settle(now: now) {
                expireFile(now: now)
            } else {
                rows = unsettledRows
                trimShown(now: now)
            }
        } else {
            clearQueue()
        }
    }

    /// Whether a cleanup the file still owes is pending: a stale file, or a sent batch on it.
    private var unsettled: Bool {
        defaults.bool(forKey: Stats.staleQueueKey) || defaults.string(forKey: Stats.sentNotRemovedKey) != nil
    }

    /// What's waiting while the file can't be put right: nothing from a stale file, and a file's rows
    /// without the batch the server already took.
    private var unsettledRows: [StatsRow] {
        guard !defaults.bool(forKey: Stats.staleQueueKey) else { return [] }
        let rows = queue.load()
        return Array(rows.dropFirst(sentRows(in: rows)?.count ?? 0))
    }

    /// The mark for a batch the server took: its row count and its body's SHA-256. Not the rows, since
    /// the settings go into backups and the queue's file doesn't.
    static func sentMark(_ batch: [StatsRow]) -> String? {
        (try? Stats.body(batch)).map { "\(batch.count) \(digest($0))" }
    }

    /// A batch's token: 16 random bytes, in lowercase hex. Made for the batch, and nothing else.
    static func newToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The rows at the front of `rows` that the mark names, or nil when they aren't there.
    private func sentRows(in rows: [StatsRow]) -> [StatsRow]? {
        guard let mark = defaults.string(forKey: Stats.sentNotRemovedKey) else { return nil }
        let parts = mark.split(separator: " ")
        guard parts.count == 2 else { return nil }
        return Self.front(of: rows, count: parts[0], digest: parts[1])
    }

    /// The first `count` rows, if their body's SHA-256 is `digest`.
    private static func front(of rows: [StatsRow], count: Substring, digest: Substring) -> [StatsRow]? {
        guard let count = Int(count), count > 0, count <= rows.count else { return nil }
        let front = Array(rows.prefix(count))
        guard let body = try? Stats.body(front), Self.digest(body) == digest else { return nil }
        return front
    }

    /// The request to be tried again: how many rows it still has, and its token. Its rows are the
    /// front of the file's, since nothing goes in ahead of them.
    private var pending: (count: Int, token: Substring)? {
        guard let parts = defaults.string(forKey: Stats.pendingKey)?.split(separator: " "), parts.count == 3,
              let count = Int(parts[0]), count > 0 else { return nil }
        return (count, parts[2])
    }

    /// The rows of the request to be tried again, at the front of `rows`, and its token; nil when they
    /// aren't there, as after the settings were restored without the file.
    private func pendingBatch(in rows: [StatsRow]) -> (rows: [StatsRow], token: String)? {
        guard let parts = defaults.string(forKey: Stats.pendingKey)?.split(separator: " "), parts.count == 3,
              let front = Self.front(of: rows, count: parts[0], digest: parts[1]) else { return nil }
        return (front, String(parts[2]))
    }

    private func setPending(_ batch: [StatsRow], token: String) {
        if !batch.isEmpty, let mark = Self.sentMark(batch) {
            defaults.set("\(mark) \(token)", forKey: Stats.pendingKey)
        } else {
            defaults.removeObject(forKey: Stats.pendingKey)
        }
    }

    /// Does what the file still owes before anything reads it: deletes a stale one, and takes a sent
    /// batch off. False while it still can't.
    private func settle(now: Date) -> Bool {
        if defaults.bool(forKey: Stats.staleQueueKey) {
            guard deleteStale() else { return false }
        }
        if defaults.string(forKey: Stats.sentNotRemovedKey) != nil {
            // Not from a file that can't be read yet, which would look as if the sent rows weren't there.
            guard let file = queue.read() else { return false }
            if let sent = sentRows(in: file) {
                guard let kept = try? queue.remove(sent, now: now) else { return false }
                rows = kept
                trimOwed(Array(file.dropFirst(sent.count)), now: now)
                log("stats: the sent rows are off the queue")
            } else {
                // Only this center writes the file, and not while the mark stands, so this is a file
                // that changed under it. Nothing on it can be told apart as sent.
                log("stats: the sent rows weren't at the queue's front")
            }
            defaults.removeObject(forKey: Stats.sentNotRemovedKey)
        }
        return true
    }

    /// A file that couldn't be deleted when stats went off, deleted now if it can be. True once it's gone.
    @discardableResult
    private func deleteStale() -> Bool {
        guard (try? queue.delete()) != nil else { return false }
        willChange?()
        defaults.removeObject(forKey: Stats.staleQueueKey)
        log("stats: the queue from before is deleted")
        return true
    }

    /// Stats are off, but what was waiting couldn't be deleted yet: it's never read or sent, and each
    /// round tries again to delete it.
    var deletePending: Bool { defaults.bool(forKey: Stats.staleQueueKey) || defaults.bool(forKey: Stats.staleSessionKey) }

    /// Deletes the file, or marks it stale so it isn't read until it can be.
    private func clearQueue() {
        defaults.removeObject(forKey: Stats.sentNotRemovedKey)
        defaults.removeObject(forKey: Stats.pendingKey)
        do {
            try queue.delete()
            defaults.removeObject(forKey: Stats.staleQueueKey)
        } catch {
            defaults.set(true, forKey: Stats.staleQueueKey)
            log("stats: couldn't delete the queue: \(error)")
        }
    }

    /// The server took `batch`: off the file, or, when that fails, off the screen and remembered, so
    /// the next round takes it off the file before anything else is sent.
    /// True when it's off the file too, which trims what waited behind it.
    @discardableResult
    private func removeSent(_ batch: [StatsRow], now: Date) -> Bool {
        do {
            rows = try queue.remove(batch, now: now)
            return true
        } catch {
            defaults.set(Self.sentMark(batch), forKey: Stats.sentNotRemovedKey)
            rows = StatsQueue.after(batch, in: rows)
            log("stats: couldn't take \(batch.count) sent rows off the queue: \(error)")
            return false
        }
    }

    /// Rows past 14 days leave the screen and the file, before anything is sent.
    func expire(now: Date) {
        // Every row, since MetricKit can hand over an older report after a newer one.
        let oldest = StatsQueue.oldestDay(now: now)
        // Off, a file that couldn't be deleted is tried again each round rather than left until a relaunch.
        if !isOn, defaults.bool(forKey: Stats.staleQueueKey) {
            deleteStale()
            return
        }
        // Not while a send is on its way: its rows stay at the front until it returns.
        guard isOn, sending == nil else { return }
        if unsettled {
            willChange?()
            guard settle(now: now) else {
                trimShown(now: now)
                return
            }
        }
        guard expiryOwed || unread || rows.contains(where: { $0.day < oldest }) else { return }
        willChange?()
        expireFile(now: now)
    }

    /// Trims the file, and the screen with it. When the file can't be rewritten, the screen is trimmed
    /// alone, and nothing is sent until the file is.
    private func expireFile(now: Date) {
        guard let file = queue.read() else {
            if !unread { log("stats: the queue can't be read yet") }
            unread = true
            trimShown(now: now)
            return
        }
        unread = false
        let previous = trimPending(file, now: now)
        do {
            rows = try queue.expire(now: now)
            expiryOwed = false
            trimOwed(file, now: now)
        } catch {
            defaults.set(previous, forKey: Stats.pendingKey)
            rows = StatsQueue.trim(file, now: now)
            expiryOwed = rows != file
            owedOffScreen = owedRows.map { $0 - Self.owedKept(file, owed: $0, now: now) } ?? 0
            pendingOffScreen = pending.map { $0.count - Self.owedKept(file, owed: $0.count, now: now) } ?? 0
            log("stats: couldn't trim the queue: \(error)")
        }
    }

    /// While the file can't be read or put right: rows past 14 days leave the screen and the request
    /// it shows, and the file, and the count of what a day's send owes, stay as they are until it can be.
    /// By age only: rows over the file's limits are the file's trim to drop, which can keep some the
    /// screen's own rows, trimmed round by round, would lose.
    private func trimShown(now: Date) {
        let oldest = Stats.day(now.addingTimeInterval(-Double(StatsQueue.maxAgeDays) * 86_400))
        let kept = rows.indices.filter { rows[$0].day >= oldest }
        guard kept.count < rows.count else { return }
        if let owed = owedOnScreen { owedOffScreen += owed - kept.filter { $0 < owed }.count }
        if let count = pendingOnScreen { pendingOffScreen += count - kept.filter { $0 < count }.count }
        rows = kept.map { rows[$0] }
        expiryOwed = true
    }

    /// The queue was just trimmed from `untrimmed`, whose first rows are what a day's send still
    /// owes: it now owes those that were kept. By position, the way the trim keeps them, so a row that
    /// came in later stays later even when it's just like an owed one.
    /// Called only once the file is written, trimmed.
    private func trimOwed(_ untrimmed: [StatsRow], now: Date) {
        owedOffScreen = 0
        pendingOffScreen = 0
        guard let owed = owedRows else { return }
        let kept = Self.owedKept(untrimmed, owed: owed, now: now)
        setOwed(kept)
        if kept == 0 { closeDaysSend(now: now) }
    }

    /// For the request to be tried again, ahead of trimming the file from `untrimmed`: its retry
    /// carries only its rows the trim keeps, which become the file's front, with its token. None kept,
    /// or rows that aren't its, and it's over. Returns the mark as it was, for when the file can't be
    /// written. Before the file, not after: if the app ends between the two, a mark that matches the
    /// file's front still names only rows of the batch, which the server has, so nothing goes under
    /// its token that the server would count as in without keeping it.
    private func trimPending(_ untrimmed: [StatsRow], now: Date) -> String? {
        let previous = defaults.string(forKey: Stats.pendingKey)
        guard let batch = pendingBatch(in: untrimmed) else {
            defaults.removeObject(forKey: Stats.pendingKey)
            return previous
        }
        let kept = StatsQueue.kept(untrimmed, now: now).filter { $0 < batch.rows.count }
        if kept.count < batch.rows.count { setPending(kept.map { untrimmed[$0] }, token: batch.token) }
        return previous
    }

    /// The trim took the last of what a day's send owed, so that send is over: what's left waits for
    /// the next day, as it would after a send that went through, and not for the next request of this
    /// one or a failed request's retry.
    private func closeDaysSend(now: Date) {
        let next = defaults.object(forKey: Stats.nextSendKey) as? Date ?? .distantPast
        defaults.set(max(next, now.addingTimeInterval(StatsSchedule.day)), forKey: Stats.nextSendKey)
        defaults.set(0, forKey: Stats.failuresKey)
    }

    private static func owedKept(_ untrimmed: [StatsRow], owed: Int, now: Date) -> Int {
        StatsQueue.kept(untrimmed, now: now).filter { $0 < owed }.count
    }

    /// How many of the rows on the screen, from the front, a day's send owes, or nil between days.
    private var owedOnScreen: Int? {
        owedRows.map { min(max($0 - owedOffScreen, 0), rows.count) }
    }

    /// How many of the rows on the screen, from the front, the request to be tried again carries.
    private var pendingOnScreen: Int? {
        pending.map { min(max($0.count - pendingOffScreen, 0), rows.count) }
    }

    private func setOwed(_ owed: Int) {
        if owed > 0 {
            defaults.set(owed, forKey: Stats.owedKey)
        } else {
            defaults.removeObject(forKey: Stats.owedKey)
        }
    }

    var isOn: Bool { !waiting && Stats.isOn(in: defaults) }
    /// The rows still owed by a day's send under way over several requests, or nil between days.
    private var owedRows: Int? {
        let owed = defaults.integer(forKey: Stats.owedKey)
        return owed > 0 ? owed : nil
    }
    var noteShown: Bool { defaults.bool(forKey: Stats.noteShownKey) }
    var sharingNoteShown: Bool { defaults.bool(forKey: Stats.sharingNoteShownKey) }
    var noteDismissed: Bool { defaults.bool(forKey: Stats.sharingNoteDismissedKey) }
    var lastSent: Date? { defaults.object(forKey: Stats.lastSentKey) as? Date }
    var lastSentRows: Int { defaults.integer(forKey: Stats.lastSentRowsKey) }
    var onSince: Date? { defaults.object(forKey: Stats.onSinceKey) as? Date }

    /// Off: nothing more is kept, what was waiting is deleted, a send under way is cancelled, and the
    /// last send is forgotten. On again starts empty, and takes no report about time before it.
    func setOn(_ on: Bool, now: Date = Date()) {
        guard waiting || on != isOn else { return }
        willChange?()
        defaults.set(on, forKey: Stats.onKey)
        choiceIsKnown(now: now)
        if on {
            defaults.set(now, forKey: Stats.onSinceKey)
        } else {
            generation += 1
            sending?.cancel()
            sending = nil
            sendingBody = nil
            clearQueue()
            rows = []
            expiryOwed = false
            owedOffScreen = 0
            pendingOffScreen = 0
            unread = false
            for key in [Stats.lastSentKey, Stats.lastSentRowsKey, Stats.nextSendKey, Stats.failuresKey, Stats.owedKey, Stats.onSinceKey] {
                defaults.removeObject(forKey: key)
            }
            onOff?()
        }
        log("stats \(on ? "on" : "off")")
    }

    /// Home's note was on screen: from now on, rows can be sent, and sharing recorded.
    func markNoteShown() {
        guard !noteShown || !sharingNoteShown else { return }
        defaults.set(true, forKey: Stats.noteShownKey)
        defaults.set(true, forKey: Stats.sharingNoteShownKey)
    }

    /// Got it or Turn off on the note. Answered is seen, however quickly.
    func dismissNote() {
        markNoteShown()
        defaults.set(true, forKey: Stats.sharingNoteDismissedKey)
    }

    /// How long Home's note has to stay in sight to count as seen.
    static let noteSeenAfter: TimeInterval = 1
    /// On the clock the wait for `checkNoteSeen` sleeps on, so setting the iPhone's clock back or
    /// forward during that second doesn't change whether it's up.
    private var noteInSightSince: ContinuousClock.Instant?

    /// Home's note is in sight: on screen, with nothing over it and the app in front. Or it isn't any
    /// more. It counts as seen once it has stayed in sight for `noteSeenAfter`, which `checkNoteSeen`
    /// looks at, so a note under a sheet, behind the lock screen or there for a moment doesn't count.
    func noteInSight(_ inSight: Bool, now: ContinuousClock.Instant = .now) {
        if !inSight {
            noteInSightSince = nil
        } else if noteInSightSince == nil {
            noteInSightSince = now
        }
        checkNoteSeen(now: now)
    }

    /// Marks the note shown if it has been in sight long enough by `now`.
    func checkNoteSeen(now: ContinuousClock.Instant = .now) {
        guard let since = noteInSightSince, since.duration(to: now) >= .seconds(Self.noteSeenAfter) else { return }
        markNoteShown()
    }

    /// New rows, kept only while stats are on, in a build that has somewhere to send them: one from
    /// source may be installed over a release, which would send what it left. `begin` is when the time the report covers began:
    /// rows about time before stats were last turned on are dropped, since some of it was off.
    @discardableResult
    func add(_ new: [StatsRow], from begin: Date? = nil, now: Date = Date()) -> StatsAddResult {
        guard isOn, config != nil, !new.isEmpty else { return .discarded }
        if let begin, let onSince, begin < onSince {
            log("stats: \(new.count) rows from before stats were on, dropped")
            return .discarded
        }
        // Before the file is touched: rows that would never be kept aren't ones to try again.
        let oldest = StatsQueue.oldestDay(now: now)
        let new = new.filter { $0.isValid && (sharingNoteShown || !$0.needsSharingNote) }
        guard new.contains(where: { $0.day >= oldest }) else { return .discarded }
        willChange?()
        guard settle(now: now) else {
            log("stats: couldn't keep \(new.count) rows: the queue still owes a cleanup")
            return .retryLater
        }
        let trim = sending == nil
        // Not onto a file that can't be read yet, since writing would leave only the new rows on it.
        guard let file = queue.read() else {
            log("stats: couldn't keep \(new.count) rows: the queue can't be read yet")
            return .retryLater
        }
        let untrimmed = file + new
        let previous = trim ? trimPending(untrimmed, now: now) : defaults.string(forKey: Stats.pendingKey)
        do {
            rows = try queue.append(new, now: now, trim: trim)
            if trim { trimOwed(untrimmed, now: now) }
        } catch {
            defaults.set(previous, forKey: Stats.pendingKey)
            log("stats: couldn't keep \(new.count) rows: \(error)")
            return .retryLater
        }
        // By what a trim keeps, also when it waits for a send to return.
        return StatsQueue.kept(untrimmed, now: now).contains { $0 >= file.count } ? .stored : .discarded
    }

    /// The rows as the Stats screen lists them: by day, newest first, and on the same day the one that
    /// came in later first. MetricKit can hand over an older report after a newer one, so the order
    /// they came in, which is the order they're sent in, isn't the days' order.
    var newestFirst: [StatsRow] {
        rows.enumerated().sorted { ($0.element.day, $0.offset) > ($1.element.day, $1.offset) }.map(\.element)
    }

    /// The JSON of the request under way, or else the one the next request carries, as the Stats
    /// screen shows it.
    var nextBody: String {
        (sendingBody ?? (try? Stats.body(nextBatch))).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// What the next request takes. A day's send takes what was waiting when it began, in as many
    /// requests as that needs; rows that come in meanwhile, at the queue's end, wait for the next day.
    /// A request that's tried again takes what's left of its own rows and nothing more.
    private var nextBatch: [StatsRow] {
        if let count = pendingOnScreen, count > 0 { return Array(rows.prefix(count)) }
        return StatsSchedule.batch(Array(rows.prefix(owedOnScreen ?? rows.count)))
    }

    /// Whether a send may go now: on, somewhere to send, the note seen, rows waiting, and its time.
    func isDue(now: Date) -> Bool {
        guard isOn, config != nil, noteShown, !rows.isEmpty, sending == nil, !unsettled, !expiryOwed, !unread,
              sharingNoteShown || !rows.contains(where: \.needsSharingNote) else { return false }
        guard let next = defaults.object(forKey: Stats.nextSendKey) as? Date else { return true }
        return now >= next
    }

    /// Rows about sharing or a day, on the file before their note was seen, are taken off before a
    /// send: they're never sent, and the other rows don't wait behind them.
    private func dropUndisclosed() {
        guard isOn, config != nil, noteShown, !sharingNoteShown, sending == nil, !unsettled,
              let file = queue.read(), file.contains(where: \.needsSharingNote) else { return }
        // A request to be tried again keeps its token for the rows it still has, since the server may
        // have taken it (#446). Marked before the file, as `trimPending` does.
        let previous = defaults.string(forKey: Stats.pendingKey)
        if let batch = pendingBatch(in: file) { setPending(batch.rows.filter { !$0.needsSharingNote }, token: batch.token) }
        guard let kept = try? queue.drop(where: \.needsSharingNote) else {
            defaults.set(previous, forKey: Stats.pendingKey)
            return
        }
        willChange?()
        rows = kept
        if let owed = owedRows { setOwed(file.prefix(owed).filter { !$0.needsSharingNote }.count) }
        log("stats: rows about sharing from before their note are off the queue")
    }

    /// From each watcher round: starts a send when one is due.
    func sendIfDue(now: Date = Date()) {
        expire(now: now)
        dropUndisclosed()
        guard !starting, isDue(now: now) else { return }
        starting = true
        Task {
            await send(now: now)
            starting = false
        }
    }

    /// One request with the oldest rows. 2xx deletes them, 4xx other than 429 drops them, anything
    /// else keeps them and waits 1 hour, 4 hours, then a day.
    @discardableResult
    func send(now: Date = Date()) async -> StatsSendResult {
        expire(now: now)
        dropUndisclosed()
        guard isDue(now: now), let config else { return .notDue }
        let owed = owedOnScreen ?? rows.count
        // A batch tried again goes with its token, so the server, which keeps the token of a batch it
        // took, takes it once (#446). Not its rows, and it goes as a new one.
        let retry = pendingBatch(in: rows)
        if retry == nil { defaults.removeObject(forKey: Stats.pendingKey) }
        let batch = retry?.rows ?? nextBatch
        guard let body = try? Stats.body(batch) else { return .notDue }
        let token = retry?.token ?? Self.newToken()
        // What's waiting as a day's send begins is all it owes, and the batch and its token are what's
        // tried again. Kept in the settings before the request goes, so a retry after a failure, or
        // after a relaunch, takes no row that came in later, and goes as the same batch.
        setOwed(owed)
        setPending(batch, token: token)
        let started = generation
        let transport = transport
        let userAgent = userAgent
        let task = Task<StatsSendResult, Never> {
            guard let status = try? await transport.post(body, token: token, config: config, userAgent: userAgent) else { return .failed }
            switch status {
            case 200..<300: return .sent(rows: batch.count)
            case 429, 500...: return .failed
            case 400..<500: return .dropped(rows: batch.count, status: status)
            default: return .failed
            }
        }
        sending = task
        sendingBody = body
        let result = await task.value
        // Turned off while it was on its way: the rows and the dates are already gone.
        guard started == generation, isOn else { return .notDue }
        sending = nil
        sendingBody = nil
        willChange?()
        switch result {
        case let .sent(count):
            // The batch is the front of what the day's send owes; what's still owed is the rest of
            // that, less what the trim that comes with taking the batch off drops.
            let taken = rows.count - StatsQueue.after(batch, in: rows).count
            let behind = Array(rows.dropFirst(taken))
            setOwed(owed - taken)
            // Forgotten before the rows go: a crash between the two sends them again under a new token,
            // which keeps them twice, rather than leaves rows just like them to go under this one, which
            // loses them.
            defaults.removeObject(forKey: Stats.pendingKey)
            if removeSent(batch, now: now) { trimOwed(behind, now: now) }
            defaults.set(now, forKey: Stats.lastSentKey)
            defaults.set(count, forKey: Stats.lastSentRowsKey)
            defaults.set(0, forKey: Stats.failuresKey)
            // More waiting than one request takes: the next round sends the rest.
            if owedRows != nil, !rows.isEmpty {
                defaults.set(now, forKey: Stats.nextSendKey)
            } else {
                setOwed(0)
                defaults.set(now.addingTimeInterval(StatsSchedule.day), forKey: Stats.nextSendKey)
            }
            log("stats: sent \(count) rows")
        case let .dropped(count, status):
            defaults.removeObject(forKey: Stats.pendingKey)
            removeSent(batch, now: now)
            setOwed(0)
            defaults.set(0, forKey: Stats.failuresKey)
            defaults.set(now.addingTimeInterval(StatsSchedule.day), forKey: Stats.nextSendKey)
            log("stats: \(count) rows refused (\(status)), dropped")
        case .failed:
            let failures = defaults.integer(forKey: Stats.failuresKey) + 1
            defaults.set(failures, forKey: Stats.failuresKey)
            defaults.set(now.addingTimeInterval(StatsSchedule.afterFailure(failures)), forKey: Stats.nextSendKey)
            // What came in while it was on its way is trimmed now.
            expireFile(now: now)
            log("stats: send failed, try \(failures)")
        case .notDue:
            break
        }
        return result
    }
}
