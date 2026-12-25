import Foundation
import MetricKit

/// MetricKit's reports, turned into stats rows right away (#431): crashes, hangs, CPU and disk-write
/// exceptions and slow launches as they come (iOS 15 and later delivers them at once), and each
/// day's exits once a day. Only what `StatsDiagnostic` and `StatsDailyExits` keep is read: the
/// originals, with their process ID, region, bundle ID and build, are dropped. Added while stats are
/// on, removed when they go off. MetricKit only reports on a real iPhone.
final class StatsMetricKit: NSObject, MXMetricManagerSubscriber {
    /// Each report's rows with when its time began, so a report from before stats were on is dropped,
    /// and a line for the log that says what came, on the main actor.
    private let deliver: @MainActor @Sendable ([StatsDelivery], String) -> Void
    private var started = false

    init(deliver: @escaping @MainActor @Sendable ([StatsDelivery], String) -> Void) {
        self.deliver = deliver
    }

    func start() {
        guard !started else { return }
        started = true
        MXMetricManager.shared.add(self)
    }

    func stop() {
        guard started else { return }
        started = false
        MXMetricManager.shared.remove(self)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        var deliveries: [StatsDelivery] = []
        var counts: [StatsDiagnostic.Kind: Int] = [:]
        for payload in payloads {
            var rows: [StatsRow] = []
            let end = payload.timeStampEnd
            func add(_ kind: StatsDiagnostic.Kind, _ diagnostics: [MXDiagnostic]?) {
                for diagnostic in diagnostics ?? [] {
                    counts[kind, default: 0] += 1
                    guard Self.reportsOnTether(diagnostic.metaData) else { continue }
                    if let row = StatsDiagnostic(Self.input(kind, diagnostic, end: end)) { rows.append(.diagnostic(row)) }
                }
            }
            add(.crash, payload.crashDiagnostics)
            add(.hang, payload.hangDiagnostics)
            add(.cpu, payload.cpuExceptionDiagnostics)
            add(.diskWrite, payload.diskWriteExceptionDiagnostics)
            add(.launch, payload.appLaunchDiagnostics)
            deliveries.append(StatsDelivery(rows: rows, begin: payload.timeStampBegin))
        }
        let said = StatsDiagnostic.Kind.allCases.map { "\($0.rawValue) \(counts[$0, default: 0])" }.joined(separator: ", ")
        let kept = deliveries.reduce(0) { $0 + $1.rows.count }
        let line = "stats: MetricKit sent \(payloads.count) diagnostic reports (\(said)), \(kept) kept"
        let deliver = deliver
        Task { @MainActor in deliver(deliveries, line) }
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        var deliveries: [StatsDelivery] = []
        for payload in payloads {
            guard let exits = payload.applicationExitMetrics, let meta = payload.metaData, Self.reportsOnTether(meta) else { continue }
            let background = exits.backgroundExitData, foreground = exits.foregroundExitData
            let row = StatsDailyExits(
                end: payload.timeStampEnd, appVersion: payload.latestApplicationVersion,
                osVersion: meta.osVersion, deviceType: meta.deviceType,
                background: .init(normal: background.cumulativeNormalAppExitCount,
                                  abnormal: background.cumulativeAbnormalExitCount,
                                  watchdog: background.cumulativeAppWatchdogExitCount,
                                  cpuLimit: background.cumulativeCPUResourceLimitExitCount,
                                  memoryLimit: background.cumulativeMemoryResourceLimitExitCount,
                                  memoryPressure: background.cumulativeMemoryPressureExitCount,
                                  suspendedWithLockedFile: background.cumulativeSuspendedWithLockedFileExitCount,
                                  badAccess: background.cumulativeBadAccessExitCount,
                                  illegalInstruction: background.cumulativeIllegalInstructionExitCount,
                                  taskAssertionTimeout: background.cumulativeBackgroundTaskAssertionTimeoutExitCount),
                foreground: .init(normal: foreground.cumulativeNormalAppExitCount,
                                  abnormal: foreground.cumulativeAbnormalExitCount,
                                  watchdog: foreground.cumulativeAppWatchdogExitCount,
                                  memoryLimit: foreground.cumulativeMemoryResourceLimitExitCount,
                                  badAccess: foreground.cumulativeBadAccessExitCount,
                                  illegalInstruction: foreground.cumulativeIllegalInstructionExitCount),
                // A day across an update can't say which version's exits are which.
                includesMultipleVersions: payload.includesMultipleApplicationVersions)
            if let row { deliveries.append(StatsDelivery(rows: [.dailyExits(row)], begin: payload.timeStampBegin)) }
        }
        let kept = deliveries.reduce(0) { $0 + $1.rows.count }
        let line = "stats: MetricKit sent \(payloads.count) daily reports, \(kept) kept"
        let deliver = deliver
        Task { @MainActor in deliver(deliveries, line) }
    }

    private static func reportsOnTether(_ meta: MXMetaData) -> Bool {
        Stats.isInstalled(at: Bundle.main.bundlePath) && Stats.reportsOn(meta.bundleIdentifier, app: Bundle.main.bundleIdentifier)
    }

    /// The typed parts of one diagnostic. The call stack as MetricKit writes it, cut down later.
    private static func input(_ kind: StatsDiagnostic.Kind, _ diagnostic: MXDiagnostic, end: Date) -> StatsDiagnostic.Input {
        var input = StatsDiagnostic.Input(kind: kind, end: end, appVersion: diagnostic.applicationVersion,
                                          osVersion: diagnostic.metaData.osVersion, deviceType: diagnostic.metaData.deviceType)
        switch diagnostic {
        case let crash as MXCrashDiagnostic:
            input.exceptionType = crash.exceptionType?.int64Value
            input.exceptionCode = crash.exceptionCode?.int64Value
            input.signal = crash.signal?.int64Value
            input.callStackJSON = crash.callStackTree.jsonRepresentation()
        case let hang as MXHangDiagnostic:
            input.hangSeconds = hang.hangDuration.converted(to: .seconds).value
            input.callStackJSON = hang.callStackTree.jsonRepresentation()
        case let cpu as MXCPUExceptionDiagnostic:
            input.callStackJSON = cpu.callStackTree.jsonRepresentation()
        case let disk as MXDiskWriteExceptionDiagnostic:
            input.callStackJSON = disk.callStackTree.jsonRepresentation()
        case let launch as MXAppLaunchDiagnostic:
            input.callStackJSON = launch.callStackTree.jsonRepresentation()
        default:
            break
        }
        return input
    }
}
