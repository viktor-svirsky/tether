import Foundation

// Anonymous stats (#430, #431): what Tether keeps on the iPhone and sends about once a day, to get
// more stable. Only what's here can be sent: each row is a struct of enums, small numbers and a
// version, plus a crash's call stack cut down to binaries and offsets. Nothing that names a device,
// an address, a site or a person, and no ID: a batch goes with a random token of its own, in a header,
// so the server takes it once however often it's sent (#446), and nothing ties two batches together. Foundation only, so `swift test` covers it; the
// MetricKit side, which fills it, is StatsMetricKit.swift.

/// The switch and what goes with it, in the settings' UserDefaults.
enum Stats {
    /// On unless turned off: absent reads as on.
    static let onKey = "stats.on"
    /// Home's note was on screen once. Nothing is sent before (#431).
    static let noteShownKey = "stats.noteShown"
    /// The same for the note that tells of session summaries and daily rows: nothing about sharing is
    /// recorded before. A key of its own, so an update shows the note again to who saw the old one.
    static let sharingNoteShownKey = "stats.sharingNoteShown"
    /// That note was answered: Got it, or Turn off.
    static let sharingNoteDismissedKey = "stats.sharingNoteDismissed"
    /// The UTC days a daily row was recorded for, the last 31, kept while stats are off too.
    static let dayRowsKey = "stats.dayRows"
    /// `staleQueueKey`'s like for `StatsRecorder`'s file.
    static let staleSessionKey = "stats.staleSession"
    /// When the last batch went, and how many rows it had.
    static let lastSentKey = "stats.lastSent"
    static let lastSentRowsKey = "stats.lastSentRows"
    /// When the next send may go, and how many failed in a row, for the backoff.
    static let nextSendKey = "stats.nextSend"
    static let failuresKey = "stats.failures"
    /// How many rows at the queue's front are still owed by the day's send, while it takes more than
    /// one request. Rows that came in after it began wait for the next day.
    static let owedKey = "stats.owed"
    /// When stats were last turned on, or first seen on. A report about time before it is dropped, so
    /// nothing from while they were off goes out (#431).
    static let onSinceKey = "stats.onSince"
    /// A batch the server took, while taking it off the queue's file failed: its row count and SHA-256,
    /// never the rows themselves, see `StatsCenter.sentMark`.
    /// Until they're off, nothing is sent, so they don't go twice.
    static let sentNotRemovedKey = "stats.sentNotRemoved"
    /// A request that went out and came back with no answer that settles it, so it's tried again
    /// (#446): its row count, its body's SHA-256 and the random token it carried, never the rows. The
    /// retry carries the same token and the same rows, less any trimmed since, so the server, which
    /// keeps the token of a batch it took, takes the batch once.
    static let pendingKey = "stats.pending"
    /// The queue's file should be gone, since stats were turned off, and deleting it failed. Until it's
    /// gone, it isn't read, so nothing kept from before goes out.
    static let staleQueueKey = "stats.staleQueue"

    static func isOn(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: onKey) as? Bool ?? true
    }

    /// "1.15" or "1.15.2": the only free text a row has, so anything else isn't sent.
    static func isVersion(_ text: String) -> Bool {
        text.range(of: #"^\d{1,3}\.\d{1,3}(\.\d{1,3})?$"#, options: .regularExpression) != nil
    }

    /// The day a row is from, in UTC: nothing finer than the day is kept. `UsageHistory` has its days in
    /// the iPhone's time zone, and asks for one `days` later, or earlier.
    static func day(_ date: Date, in timeZone: TimeZone = TimeZone(identifier: "UTC")!, adding days: Int = 0) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day], from: calendar.date(byAdding: .day, value: days, to: date) ?? date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Whether a MetricKit report from the process `bundle` is about the app `app`: its own process
    /// or one of its extensions'. Run inside another app, such as LiveContainer, MetricKit reports
    /// on that app, and its call stacks aren't Tether's to send. With either unknown, not sent.
    static func reportsOn(_ bundle: String, app: String?) -> Bool {
        guard let app, !app.isEmpty else { return false }
        return bundle == app || bundle.hasPrefix(app + ".")
    }

    /// Whether the app at `path` is one iOS installed. Run inside another app, such as LiveContainer,
    /// Tether is loaded from that app's own folders, and what MetricKit reports is about the host.
    static func isInstalled(at path: String) -> Bool {
        path.range(of: "/containers/bundle/application/", options: .caseInsensitive) != nil
    }

    static func isDay(_ text: String) -> Bool {
        text.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil
    }

    /// iOS 26 to 40, the range the server takes. MetricKit says "iPhone OS 26.1 (23B85)".
    static func iosMajor(_ osVersion: String) -> Int? {
        guard let match = osVersion.range(of: #"\d+"#, options: .regularExpression), let major = Int(osVersion[match]),
              (26...40).contains(major) else { return nil }
        return major
    }

    /// "iPhone17,1" is "iPhone17": the family, not the model. Anything else, like a simulator, is "other".
    static func iphoneFamily(_ deviceType: String) -> String {
        guard deviceType.range(of: #"^iPhone\d{1,2},\d{1,2}$"#, options: .regularExpression) != nil,
              let comma = deviceType.firstIndex(of: ",") else { return "other" }
        return String(deviceType[..<comma])
    }

    static func isFamily(_ text: String) -> Bool {
        text == "other" || text.range(of: #"^iPhone\d{1,2}$"#, options: .regularExpression) != nil
    }

    /// The one encoder for what's sent and what the Stats screen shows, so the two are the same bytes.
    /// Compact: a deep call stack, pretty-printed, would be mostly spaces.
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// A request's body: `{"rows": [...]}`.
    static func body(_ rows: [StatsRow]) throws -> Data {
        try encoder().encode(Batch(rows: rows))
    }

    struct Batch: Codable, Equatable, Sendable {
        var rows: [StatsRow]
    }

    /// Each row's size in a body, encoded once, so trimming to a size doesn't encode the whole body
    /// again for each row it takes off. A row that can't be encoded counts as too big for any body.
    static func sizes(_ rows: [StatsRow]) -> [Int] {
        let encoder = encoder()
        return rows.map { (try? encoder.encode($0).count) ?? Int(Int32.max) }
    }

    /// The size of `{"rows":[...]}` holding rows of these sizes: the same as `body(rows).count`.
    static func bodySize(_ sizes: some Collection<Int>) -> Int {
        // `{"rows":[` and `]}`, and a comma between rows.
        11 + sizes.reduce(0, +) + max(sizes.count - 1, 0)
    }
}

/// One MetricKit report's rows and when the time it covers began.
struct StatsDelivery: Sendable {
    var rows: [StatsRow]
    var begin: Date
}

/// What every row says about where it's from: the version, the iOS major and the iPhone family.
struct StatsSource: Codable, Equatable, Sendable {
    var appVersion: String
    var iosMajor: Int
    var iphoneFamily: String

    /// Nil when one of them isn't in the form the server takes.
    init?(appVersion: String, osVersion: String, deviceType: String) {
        guard Stats.isVersion(appVersion), let major = Stats.iosMajor(osVersion) else { return nil }
        self.appVersion = appVersion
        iosMajor = major
        iphoneFamily = Stats.iphoneFamily(deviceType)
    }

    var isValid: Bool { Stats.isVersion(appVersion) && (26...40).contains(iosMajor) && Stats.isFamily(iphoneFamily) }
}

/// A row waiting to be sent: a MetricKit diagnostic, a day's exits, a sharing session, or the row
/// for a day Tether ran. Encoded flat, with `type`.
enum StatsRow: Codable, Equatable, Sendable {
    case diagnostic(StatsDiagnostic)
    case dailyExits(StatsDailyExits)
    case session(StatsSession)
    case day(StatsDay)

    private enum TypeKey: String, CodingKey { case type }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: TypeKey.self)
        switch self {
        case let .diagnostic(row):
            try container.encode("diagnostic", forKey: .type)
            try row.encode(to: encoder)
        case let .dailyExits(row):
            try container.encode("daily_exits", forKey: .type)
            try row.encode(to: encoder)
        case let .session(row):
            try container.encode("session", forKey: .type)
            try row.encode(to: encoder)
        case let .day(row):
            try container.encode("day", forKey: .type)
            try row.encode(to: encoder)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: TypeKey.self)
        switch try container.decode(String.self, forKey: .type) {
        case "diagnostic": self = try .diagnostic(StatsDiagnostic(from: decoder))
        case "daily_exits": self = try .dailyExits(StatsDailyExits(from: decoder))
        case "session": self = try .session(StatsSession(from: decoder))
        case "day": self = try .day(StatsDay(from: decoder))
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "unknown row type \(other)")
        }
    }

    /// About sharing or a day Tether ran, which only Home's later note tells of.
    var needsSharingNote: Bool {
        switch self {
        case .session, .day: true
        case .diagnostic, .dailyExits: false
        }
    }

    var day: String {
        switch self {
        case let .diagnostic(row): row.day
        case let .dailyExits(row): row.day
        case let .session(row): row.day
        case let .day(row): row.day
        }
    }

    /// Every field in the form the server takes. A row that isn't is never kept.
    var isValid: Bool {
        switch self {
        case let .diagnostic(row): row.isValid
        case let .dailyExits(row): row.isValid
        case let .session(row): row.isValid
        case let .day(row): row.isValid
        }
    }
}

/// A crash, hang, CPU or disk-write exception, or a slow launch, from MetricKit.
struct StatsDiagnostic: Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case crash, hang, cpu
        case diskWrite = "disk_write"
        case launch
    }

    enum HangLength: String, Codable, CaseIterable, Sendable {
        case under1s = "lt1s"
        case oneTo3s = "1-3s"
        case threeTo10s = "3-10s"
        case over10s = "gt10s"

        init(seconds: Double) {
            self = switch seconds {
            case ..<1: .under1s
            case ..<3: .oneTo3s
            case ..<10: .threeTo10s
            default: .over10s
            }
        }
    }

    var day: String
    var appVersion: String
    var iosMajor: Int
    var iphoneFamily: String
    var kind: Kind
    var exceptionType: Int?
    var exceptionCode: Int64?
    var signal: Int?
    var hangLength: HangLength?
    var callStack: StatsCallStack?

    enum CodingKeys: String, CodingKey {
        case day, kind, signal
        case appVersion = "app_version"
        case iosMajor = "ios_major"
        case iphoneFamily = "iphone_family"
        case exceptionType = "exception_type"
        case exceptionCode = "exception_code"
        case hangLength = "hang_length"
        case callStack = "call_stack"
    }

    /// What MetricKit gives, before it's cut down. Typed: the app maps MetricKit's own classes into it.
    struct Input {
        var kind: Kind
        var end: Date
        var appVersion: String
        var osVersion: String
        var deviceType: String
        var exceptionType: Int64?
        var exceptionCode: Int64?
        var signal: Int64?
        var hangSeconds: Double?
        /// `MXCallStackTree.jsonRepresentation()`.
        var callStackJSON: Data?
    }

    /// Nil when the version or iOS isn't one the server takes.
    init?(_ input: Input) {
        guard let source = StatsSource(appVersion: input.appVersion, osVersion: input.osVersion, deviceType: input.deviceType) else {
            return nil
        }
        day = Stats.day(input.end)
        appVersion = source.appVersion
        iosMajor = source.iosMajor
        iphoneFamily = source.iphoneFamily
        kind = input.kind
        exceptionType = input.exceptionType.flatMap { Int32(exactly: $0) }.map(Int.init)
        exceptionCode = input.exceptionCode
        signal = input.signal.flatMap { Int32(exactly: $0) }.map(Int.init)
        // Only a hang has a length: the server refuses one on anything else.
        hangLength = kind == .hang ? input.hangSeconds.map(HangLength.init(seconds:)) : nil
        callStack = input.callStackJSON.flatMap { StatsCallStack(json: $0) }
    }

    /// Also for a row read back from the queue's file, which skips `init`: every field as `init` makes
    /// it and the server takes it, the call stack included, so nothing on the file goes out unchecked.
    var isValid: Bool {
        let int32 = Int(Int32.min)...Int(Int32.max)
        return Stats.isDay(day) && StatsSource.valid(appVersion, iosMajor, iphoneFamily)
            && (exceptionType.map(int32.contains) ?? true) && (signal.map(int32.contains) ?? true)
            && (hangLength == nil || kind == .hang) && (callStack?.isValid ?? true)
    }
}

/// A day's exits, from MetricKit's daily metrics: how many times iOS ended Tether, and why.
struct StatsDailyExits: Codable, Equatable, Sendable {
    var day: String
    var appVersion: String
    var iosMajor: Int
    var iphoneFamily: String
    var background: Background
    var foreground: Foreground

    enum CodingKeys: String, CodingKey {
        case day, background, foreground
        case appVersion = "app_version"
        case iosMajor = "ios_major"
        case iphoneFamily = "iphone_family"
    }

    /// `MXBackgroundExitData`'s counts.
    struct Background: Codable, Equatable, Sendable {
        var normal = 0
        var abnormal = 0
        var watchdog = 0
        var cpuLimit = 0
        var memoryLimit = 0
        var memoryPressure = 0
        var suspendedWithLockedFile = 0
        var badAccess = 0
        var illegalInstruction = 0
        var taskAssertionTimeout = 0

        enum CodingKeys: String, CodingKey {
            case normal, abnormal, watchdog
            case cpuLimit = "cpu_limit"
            case memoryLimit = "memory_limit"
            case memoryPressure = "memory_pressure"
            case suspendedWithLockedFile = "suspended_with_locked_file"
            case badAccess = "bad_access"
            case illegalInstruction = "illegal_instruction"
            case taskAssertionTimeout = "task_assertion_timeout"
        }

        var all: [Int] { [normal, abnormal, watchdog, cpuLimit, memoryLimit, memoryPressure, suspendedWithLockedFile, badAccess, illegalInstruction, taskAssertionTimeout] }
        var total: Int { all.reduce(0, +) }
        var unexpected: Int { total - normal }

        func clamped() -> Background {
            Background(normal: StatsDailyExits.clamp(normal), abnormal: StatsDailyExits.clamp(abnormal), watchdog: StatsDailyExits.clamp(watchdog),
                       cpuLimit: StatsDailyExits.clamp(cpuLimit), memoryLimit: StatsDailyExits.clamp(memoryLimit),
                       memoryPressure: StatsDailyExits.clamp(memoryPressure), suspendedWithLockedFile: StatsDailyExits.clamp(suspendedWithLockedFile),
                       badAccess: StatsDailyExits.clamp(badAccess), illegalInstruction: StatsDailyExits.clamp(illegalInstruction),
                       taskAssertionTimeout: StatsDailyExits.clamp(taskAssertionTimeout))
        }
    }

    /// `MXForegroundExitData`'s counts.
    struct Foreground: Codable, Equatable, Sendable {
        var normal = 0
        var abnormal = 0
        var watchdog = 0
        var memoryLimit = 0
        var badAccess = 0
        var illegalInstruction = 0

        enum CodingKeys: String, CodingKey {
            case normal, abnormal, watchdog
            case memoryLimit = "memory_limit"
            case badAccess = "bad_access"
            case illegalInstruction = "illegal_instruction"
        }

        var all: [Int] { [normal, abnormal, watchdog, memoryLimit, badAccess, illegalInstruction] }
        var total: Int { all.reduce(0, +) }
        var unexpected: Int { total - normal }

        func clamped() -> Foreground {
            Foreground(normal: StatsDailyExits.clamp(normal), abnormal: StatsDailyExits.clamp(abnormal), watchdog: StatsDailyExits.clamp(watchdog),
                       memoryLimit: StatsDailyExits.clamp(memoryLimit), badAccess: StatsDailyExits.clamp(badAccess),
                       illegalInstruction: StatsDailyExits.clamp(illegalInstruction))
        }
    }

    /// The most a count can be, as the server checks.
    static let maxCount = 100_000

    static func clamp(_ count: Int) -> Int { min(max(count, 0), maxCount) }

    /// Nil when the day spans more than one version of Tether, since its exits can't be told apart.
    init?(end: Date, appVersion: String, osVersion: String, deviceType: String, background: Background, foreground: Foreground,
          includesMultipleVersions: Bool = false) {
        guard !includesMultipleVersions, let source = StatsSource(appVersion: appVersion, osVersion: osVersion, deviceType: deviceType) else { return nil }
        day = Stats.day(end)
        self.appVersion = source.appVersion
        iosMajor = source.iosMajor
        iphoneFamily = source.iphoneFamily
        self.background = background.clamped()
        self.foreground = foreground.clamped()
    }

    var isValid: Bool {
        Stats.isDay(day) && StatsSource.valid(appVersion, iosMajor, iphoneFamily)
            && (background.all + foreground.all).allSatisfy { (0...Self.maxCount).contains($0) }
    }
}

extension StatsSource {
    static func valid(_ version: String, _ major: Int, _ family: String) -> Bool {
        Stats.isVersion(version) && (26...40).contains(major) && Stats.isFamily(family)
    }
}

/// A call stack tree in MetricKit's own layout, so the usual tools symbolicate it against the
/// release's dSYMs, but cut down to what that needs: each frame's binary UUID, its offset into the
/// binary's text segment, how many samples it had, and the binary's name when it's a plain one.
/// Addresses are left out (they carry where iOS put Tether in memory this run), and so is any key
/// MetricKit adds later.
struct StatsCallStack: Codable, Equatable, Sendable {
    var callStackPerThread: Bool
    var callStacks: [Thread]

    struct Thread: Codable, Equatable, Sendable {
        var threadAttributed: Bool
        var callStackRootFrames: [Frame]
    }

    struct Frame: Codable, Equatable, Sendable {
        var binaryName: String?
        var binaryUUID: String?
        var offsetIntoBinaryTextSegment: Int?
        var sampleCount: Int?
        var subFrames: [Frame]?
    }

    /// The most frames kept, the attributed thread's first.
    static let frameBudget = 300
    /// The deepest a frame can sit.
    static let maxDepth = 128
    /// The most a stack may take encoded. The server stores it as jsonb, which runs up to about a third
    /// bigger than the JSON, under a 64 KB cap, so a stack past this keeps fewer frames.
    static let maxBytes = 40 * 1024

    /// From `MXCallStackTree.jsonRepresentation()`, with or without its `callStackTree` wrapper: at
    /// most `frameBudget` frames, and fewer when that many would take more than `maxBytes`. Nil when it
    /// holds no frame.
    init?(json: Data, frameBudget: Int = StatsCallStack.frameBudget, maxBytes: Int = StatsCallStack.maxBytes) {
        guard let object = try? JSONSerialization.jsonObject(with: json), var root = object as? [String: Any] else { return nil }
        if let tree = root["callStackTree"] as? [String: Any] { root = tree }
        let stacks = (root["callStacks"] as? [[String: Any]] ?? [])
            // The thread the problem is in first, so it's the one kept when the budget runs out.
            .sorted { ($0["threadAttributed"] as? Bool ?? false) && !($1["threadAttributed"] as? Bool ?? false) }
        let perThread = root["callStackPerThread"] as? Bool ?? true
        var budget = frameBudget
        while budget > 0 {
            let threads = Self.threads(stacks, budget: budget)
            guard !threads.isEmpty else { return nil }
            let size = (try? Stats.encoder().encode(StatsCallStack(callStackPerThread: perThread, callStacks: threads)).count) ?? Int.max
            if size <= maxBytes {
                callStackPerThread = perThread
                callStacks = threads
                return
            }
            // Fewer frames, in proportion, and at least one fewer each time.
            budget = min(budget - 1, budget * maxBytes / size)
        }
        return nil
    }

    /// Whether it's a stack `init?(json:)` could have made: at least one thread, each with frames,
    /// plain names, upper-case UUIDs, numbers in range, no frame deeper than `maxDepth`, at most
    /// `frameBudget` frames and `maxBytes` encoded. For one read back from the queue's file.
    var isValid: Bool {
        guard !callStacks.isEmpty else { return false }
        var budget = Self.frameBudget
        for thread in callStacks where !Self.valid(thread.callStackRootFrames, depth: 0, budget: &budget) { return false }
        return ((try? Stats.encoder().encode(self).count) ?? Int.max) <= Self.maxBytes
    }

    private static func valid(_ frames: [Frame], depth: Int, budget: inout Int) -> Bool {
        guard depth < maxDepth, !frames.isEmpty else { return false }
        for frame in frames {
            budget -= 1
            guard budget >= 0,
                  frame.binaryName.map({ binaryName($0) != nil }) ?? true,
                  frame.binaryUUID.map({ uuid($0) == $0 }) ?? true,
                  frame.offsetIntoBinaryTextSegment.map({ (0..<(1 << 40)).contains($0) }) ?? true,
                  frame.sampleCount.map({ (0..<1_000_000).contains($0) }) ?? true else { return false }
            if let sub = frame.subFrames, !valid(sub, depth: depth + 1, budget: &budget) { return false }
        }
        return true
    }

    private init(callStackPerThread: Bool, callStacks: [Thread]) {
        self.callStackPerThread = callStackPerThread
        self.callStacks = callStacks
    }

    private static func threads(_ stacks: [[String: Any]], budget frameBudget: Int) -> [Thread] {
        var budget = frameBudget
        var threads: [Thread] = []
        for stack in stacks {
            guard budget > 0 else { break }
            let frames = Self.frames(stack["callStackRootFrames"], depth: 0, budget: &budget)
            if !frames.isEmpty {
                threads.append(Thread(threadAttributed: stack["threadAttributed"] as? Bool ?? false, callStackRootFrames: frames))
            }
        }
        return threads
    }

    private static func frames(_ value: Any?, depth: Int, budget: inout Int) -> [Frame] {
        guard depth < maxDepth, let list = value as? [[String: Any]] else { return [] }
        var frames: [Frame] = []
        for item in list {
            guard budget > 0 else { break }
            budget -= 1
            let sub = Self.frames(item["subFrames"], depth: depth + 1, budget: &budget)
            frames.append(Frame(binaryName: (item["binaryName"] as? String).flatMap(binaryName),
                                binaryUUID: (item["binaryUUID"] as? String).flatMap(uuid),
                                offsetIntoBinaryTextSegment: number(item["offsetIntoBinaryTextSegment"], upTo: 1 << 40),
                                sampleCount: number(item["sampleCount"], upTo: 1_000_000),
                                subFrames: sub.isEmpty ? nil : sub))
        }
        return frames
    }

    /// A binary's plain name, like "Tether", "UIKitCore" or "libswiftCore.dylib". Anything else, like
    /// a path or a name with dots that could read as a hostname, is left out: the UUID is what counts.
    static func binaryName(_ name: String) -> String? {
        name.range(of: #"^[A-Za-z0-9_+-]{1,64}(\.dylib)?$"#, options: .regularExpression) != nil ? name : nil
    }

    static func uuid(_ text: String) -> String? {
        UUID(uuidString: text)?.uuidString
    }

    private static func number(_ value: Any?, upTo limit: Int) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let int = number.int64Value
        guard Double(int) == number.doubleValue, int >= 0, int < Int64(limit) else { return nil }
        return Int(int)
    }
}

/// The Stats screen's words for a row: what it is and when, and a short line under it.
extension StatsRow {
    func title(now: Date, locale: Locale = .current) -> String {
        let when = { (day: String) in Self.when(day, now: now, locale: locale) }
        return switch self {
        case let .diagnostic(row): String(localized: "\(row.kind.word), \(when(row.day))", bundle: Copy.bundle)
        case let .dailyExits(row): String(localized: "Day's exits, \(when(row.day))", bundle: Copy.bundle)
        case let .session(row): String(localized: "Sharing session, \(when(row.day))", bundle: Copy.bundle)
        case let .day(row): String(localized: "Day row, \(when(row.day))", bundle: Copy.bundle)
        }
    }

    var summary: String {
        switch self {
        case let .diagnostic(row):
            var parts = ["Tether \(row.appVersion)", "iOS \(row.iosMajor)", row.iphoneFamily]
            if let hang = row.hangLength { parts.append(hang.words) }
            return parts.joined(separator: " · ")
        case let .dailyExits(row):
            let exits = row.background.total + row.foreground.total
            let unexpected = row.background.unexpected + row.foreground.unexpected
            return ["Tether \(row.appVersion)", "iOS \(row.iosMajor)", row.iphoneFamily,
                    Copy.listed(String(localized: "\(exits) exits", bundle: Copy.bundle), String(localized: "\(unexpected) unexpected", bundle: Copy.bundle))].joined(separator: " · ")
        case let .session(row):
            return [row.length.words, row.devicesPeak.words, String(localized: "stopped: \(row.endReason.words)", bundle: Copy.bundle),
                    String(localized: "\(row.drops) drops", bundle: Copy.bundle), String(localized: "DNS: \(row.dns.words)", bundle: Copy.bundle)].joined(separator: " · ")
        case let .day(row):
            return ["Tether \(row.appVersion)", "iOS \(row.iosMajor)", row.iphoneFamily,
                    String(localized: "\(row.devicesSetUp.words) set up", bundle: Copy.bundle)].joined(separator: " · ")
        }
    }

    /// "today", "yesterday" or "October 3", by the UTC day the row has.
    static func when(_ day: String, now: Date, locale: Locale = .current) -> String {
        if day == Stats.day(now) { return String(localized: "today", bundle: Copy.bundle) }
        if day == Stats.day(now.addingTimeInterval(-86_400)) { return String(localized: "yesterday", bundle: Copy.bundle) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let parts = day.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])) else { return day }
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        return date.formatted(style.month(.wide).day())
    }
}

extension StatsDiagnostic.Kind {
    var word: String {
        switch self {
        case .crash: String(localized: "Crash", bundle: Copy.bundle)
        case .hang: String(localized: "Hang", bundle: Copy.bundle)
        case .cpu: String(localized: "Too much CPU", bundle: Copy.bundle)
        case .diskWrite: String(localized: "Too many disk writes", bundle: Copy.bundle)
        case .launch: String(localized: "Slow launch", bundle: Copy.bundle)
        }
    }
}

extension StatsDiagnostic.HangLength {
    var words: String {
        switch self {
        case .under1s: String(localized: "under 1 s", bundle: Copy.bundle)
        case .oneTo3s: String(localized: "1 to 3 s", bundle: Copy.bundle)
        case .threeTo10s: String(localized: "3 to 10 s", bundle: Copy.bundle)
        case .over10s: String(localized: "over 10 s", bundle: Copy.bundle)
        }
    }
}
