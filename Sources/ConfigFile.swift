import Foundation

/// The config as a .conf file to share. WireGuard names the tunnel after the file. It holds a
/// private key, so it lives in the temporary directory, readable only while the iPhone is unlocked,
/// and only while Add a device needs it, see `ReadyCode.forget`. A launch removes any left by a
/// crash (#426).
enum ConfigFile {
    /// Where the files go. Tests use their own.
    nonisolated(unsafe) static var directory = FileManager.default.temporaryDirectory

    /// Complete protection, like the backup file: the key can't be read while the iPhone is locked (#426).
    static let writing: Data.WritingOptions = [.atomic, .completeFileProtection]

    static func write(_ config: String, named name: String) -> URL? {
        let url = directory.appendingPathComponent(WireGuardSetup.fileName(for: name))
        return (try? Data(config.utf8).write(to: url, options: writing)) == nil ? nil : url
    }

    /// Every config file in the folder, the ones from before a crash too. At each launch and when
    /// Add a device is done with the file.
    static func removeAll() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix("Tether") && name.hasSuffix(".conf") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}
