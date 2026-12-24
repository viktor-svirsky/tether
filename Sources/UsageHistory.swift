import Foundation

/// What each device used each day (#348), from what `MonthlyUsage.record` adds, so the two count the
/// same bytes. Foundation only, so `swift test` covers it.
///
/// Devices are kept by id, never by name, key or address. A new config keeps the device's id, and so
/// does a restore that brings a device back, so its days go on. A removed device keeps its days and
/// its last name, though its month is dropped. Added again, it's a new device. The proxy is a device of
/// its own, all its data together, as in the month. Two devices may have the same name: only the id
/// tells them apart.
struct UsageHistory: Codable, Equatable {
    struct Device: Codable, Equatable {
        /// Its last name.
        var name: String
        /// By day, "yyyy-MM-dd", see `Stats.day`: the Gregorian date where the iPhone was, whatever its
        /// calendar.
        var days: [String: TrafficTotals] = [:]
    }

    /// What one device used on one day, never nothing.
    struct Row: Equatable {
        let day: String
        let device: UUID
        let name: String
        let used: TrafficTotals
    }

    /// How many days are kept, today included.
    static let keptDays = 400

    private(set) var devices: [UUID: Device] = [:]

    /// The device's days, oldest first. A day it used nothing has no row.
    func days(of id: UUID) -> [Row] {
        guard let device = devices[id] else { return [] }
        return device.days.sorted { $0.key < $1.key }.map { Row(day: $0.key, device: id, name: device.name, used: $0.value) }
    }

    /// Every device's days, by day, then name, then id, so the order is always the same.
    var rows: [Row] {
        devices.keys.flatMap(days).sorted { ($0.day, $0.name, $0.device.uuidString) < ($1.day, $1.name, $1.device.uuidString) }
    }

    fileprivate mutating func add(_ used: TrafficTotals, to id: UUID, name: String, day: String) {
        devices[id, default: Device(name: name)].name = name
        devices[id]?.days[day, default: TrafficTotals()] += used
    }

    fileprivate mutating func rename(_ id: UUID, to name: String) {
        devices[id, default: Device(name: name)].name = name
    }

    /// Adds what came later. A device that's only a new name there has to be here already.
    fileprivate mutating func merge(_ later: UsageHistory) {
        for (id, device) in later.devices {
            if devices[id] != nil { rename(id, to: device.name) }
            for (day, used) in device.days { add(used, to: id, name: device.name, day: day) }
        }
    }

    /// Drops the days before `first`, and a device with none left. Days sort as their dates do.
    fileprivate mutating func drop(before first: String) {
        devices = devices.mapValues { Device(name: $0.name, days: $0.days.filter { $0.key >= first }) }.filter { !$0.value.days.isEmpty }
    }
}

/// Keeps the history in a file: `UsageHistory/usage-history.json` in Application Support, readable after
/// the first unlock and left out of backups, as `StatsQueue` keeps its own. What comes in waits in
/// memory until a save works, so a file that can't be read yet, or a full iPhone, loses nothing while
/// Tether runs, and is never written over.
///
/// It's saved at most once a minute, and when sharing stops or Tether leaves the screen. A crash loses up
/// to that minute, never counts anything twice.
@MainActor
final class UsageHistoryStore {
    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("UsageHistory", isDirectory: true).appendingPathComponent("usage-history.json")
    }

    /// Nil keeps it in memory only.
    private let url: URL?
    private let log: @MainActor (String) -> Void
    /// What's on the file, once it was read or written. Not for a file that isn't there: it's looked
    /// for again at each save.
    private var saved: UsageHistory?
    /// What came in since the last save that worked.
    private var unsaved = UsageHistory()
    private var triedAt: Date?
    /// The last reason it couldn't be read or saved, so a try every minute logs it once.
    private var problem: String?
    /// The last look at the file couldn't read it, so a screen drawn since then says so.
    private(set) var unreadable = false

    init(url: URL?, log: @escaping @MainActor (String) -> Void = { _ in }) {
        self.url = url
        self.log = log
    }

    /// The history as of now, saved or not. Nil while its file can't be read, which isn't an empty one.
    var history: UsageHistory? {
        guard var all = read() else { return nil }
        all.merge(unsaved)
        return all
    }

    /// Adds what a device used, to the day `date` is on in `timeZone`.
    func add(_ used: TrafficTotals, to id: UUID, name: String, at date: Date, in timeZone: TimeZone) {
        unsaved.add(used, to: id, name: name, day: Stats.day(date, in: timeZone))
    }

    /// The devices' names now. Only a device that used something is kept under its name.
    func rename(_ names: [UUID: String]) {
        let known = read()
        for (id, name) in names {
            // With no file read yet, any of them may be on it.
            let changed = known.map { $0.devices[id].map { $0.name != name } ?? false } ?? true
            if changed || unsaved.devices[id] != nil { unsaved.rename(id, to: name) }
        }
    }

    func saveIfDue(at now: Date, in timeZone: TimeZone) {
        // A clock set back gives less than nothing, and doesn't wait.
        if let triedAt, (0..<60).contains(now.timeIntervalSince(triedAt)) { return }
        save(at: now, in: timeZone)
    }

    /// Saves what came in, without the days past `UsageHistory.keptDays`, which go with nothing new too.
    /// When it can't be, it waits for the next try.
    func save(at now: Date, in timeZone: TimeZone) {
        triedAt = now
        guard var all = history else { return }
        all.drop(before: Stats.day(now, in: timeZone, adding: 1 - UsageHistory.keptDays))
        do {
            if all != saved ?? UsageHistory() {
                if let url { try StatsQueue.write(JSONEncoder().encode(all), to: url) }
                saved = all
            }
            unsaved = UsageHistory()
            problem = nil
        } catch {
            tell("Usage history: can't be saved, tries again", error)
        }
    }

    /// What's on the file: nothing when it isn't there, and nil when it can't be read yet, as before
    /// the iPhone's first unlock after a restart. One that reads as something else is set aside first,
    /// in place of any set aside before, and nil too while it can't be.
    private func read() -> UsageHistory? {
        if let saved { return saved }
        unreadable = false
        guard let url else { return UsageHistory() }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            if StatsQueue.isMissing(error) { return UsageHistory() }
            tell("Usage history: can't be read yet", error)
            unreadable = true
            return nil
        }
        do {
            saved = try JSONDecoder().decode(UsageHistory.self, from: data)
            return saved
        } catch {
            let aside = url.deletingPathExtension().appendingPathExtension("damaged.json")
            do {
                try? FileManager.default.removeItem(at: aside)
                try FileManager.default.moveItem(at: url, to: aside)
            } catch {
                tell("Usage history: damaged, and can't be set aside", error)
                unreadable = true
                return nil
            }
            tell("Usage history: damaged, starting a new one")
            return UsageHistory()
        }
    }

    /// With the error's code alone: its text has the file's path, and a new temporary name each time.
    private func tell(_ what: String, _ error: Error? = nil) {
        let line = what + (error.map { $0 as NSError }.map { " (\($0.domain) \($0.code))" } ?? "")
        if line != problem { log(line) }
        problem = line
    }
}
