import XCTest
@testable import TetherCore

/// The shared config holds a private key, so no copy stays behind (#183).
final class ConfigFileTests: XCTestCase {
    private var folder: URL!
    private var before: URL!

    override func setUpWithError() throws {
        before = ConfigFile.directory
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        ConfigFile.directory = folder
    }

    override func tearDownWithError() throws {
        ConfigFile.directory = before
        try? FileManager.default.removeItem(at: folder)
    }

    private func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    /// CI's App job runs on a Mac that can be locked, where no file with complete protection can be written.
    private func skipOnALockedMac() throws {
        do { try Data().write(to: folder.appendingPathComponent("probe"), options: [.atomic, .completeFileProtection]) } catch {
            throw XCTSkip("The Mac is locked: a file only readable while unlocked can't be written")
        }
        try FileManager.default.removeItem(at: folder.appendingPathComponent("probe"))
    }

    func testRemovingLeavesNoConfigButOtherFilesStay() throws {
        try skipOnALockedMac()
        let url = try XCTUnwrap(ConfigFile.write("[Interface]\n", named: ""))
        XCTAssertEqual(url.lastPathComponent, "Tether.conf")
        try Data("old".utf8).write(to: folder.appendingPathComponent("Tether-Device-2.conf")) // left by a crash
        try Data("x".utf8).write(to: folder.appendingPathComponent("other.txt"))
        ConfigFile.removeAll()
        XCTAssertEqual(try files(), ["other.txt"])
    }

    /// #426: the file holds a private key, so it's written with complete protection, like the backup.
    func testTheFileIsWrittenWithCompleteProtection() throws {
        XCTAssertTrue(ConfigFile.writing.contains(.completeFileProtection))
        XCTAssertTrue(ConfigFile.writing.contains(.atomic))
        try skipOnALockedMac()
        let url = try XCTUnwrap(ConfigFile.write("[Interface]\nPrivateKey = x\n", named: "iPad"))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "[Interface]\nPrivateKey = x\n")
    }
}
