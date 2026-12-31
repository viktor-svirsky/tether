import CryptoKit
import XCTest
@testable import TetherCore

/// The backup file (#372): the document inside, the encryption around it, the settings it carries,
/// and the words the sheets show. Restoring it into the session is in BackupRestoreTests.
@MainActor
final class BackupTests: XCTestCase {
    private let passphrase = "correct horse battery"
    private let made = Date(timeIntervalSince1970: 1_800_000_000)
    private let defaults: UserDefaults = {
        let defaults = UserDefaults(suiteName: "BackupTests")!
        defaults.removePersistentDomain(forName: "BackupTests")
        return defaults
    }()

    override func setUp() async throws {
        try await super.setUp()
        defaults.removePersistentDomain(forName: "BackupTests")
    }

    /// A quick stand-in for PBKDF2 that ignores the rounds, so only the header's authentication can
    /// catch a changed round count. Counts its calls.
    private final class CountingKDF {
        var calls = 0
        var fails = false
        func derive(_ passphrase: Data, _ salt: Data, _ rounds: UInt32) throws -> Data {
            calls += 1
            if fails { throw Backup.KDFFailure(status: -1) }
            return Data(SHA256.hash(data: passphrase + salt))
        }
    }

    /// Two devices, the iPad paused until a time and the Mac with a limit, and the proxy on and paused.
    private func setup() throws -> WireGuardSetup {
        var setup = WireGuardSetup.new()
        let ipad = try XCTUnwrap(setup.addPeer(name: "iPad", host: "172.20.10.1"))
        let mac = try XCTUnwrap(setup.addPeer(name: "MacBook", host: "2001:db8::1"))
        setup.pausePeer(ipad.id, .until(made.addingTimeInterval(3600)))
        setup.limitPeer(mac.id, 20_000_000_000)
        setup.turnProxy(on: true)
        setup.pausePeer(try XCTUnwrap(setup.proxy?.id), .byYou)
        setup.prepareReady()
        return setup
    }

    /// Every setting changed from its default.
    private var settings: TetherBackup.Settings {
        TetherBackup.Settings(idleStopAfter: 1800, lowBatteryStop: 20, onlyThroughVPN: true, resetDay: 15,
                              dns: DNSChoice.other.rawValue, dnsOther: "9.9.9.10", dnsControlD: "abc123", localNetworks: true,
                              wifiUseCellular: true,
                              notify: Dictionary(uniqueKeysWithValues: NoticeKind.allCases.map { ($0.rawValue, false) }))
    }

    private func document(_ setup: WireGuardSetup, settings: TetherBackup.Settings? = nil) -> TetherBackup {
        TetherBackup(setup: setup, settings: settings, made: made, app: "1.15.0 (812)")
    }

    private func sealed(_ backup: TetherBackup, passphrase: String? = nil, kdf: CountingKDF = CountingKDF()) throws -> Data {
        try Backup.seal(backup, passphrase: passphrase ?? self.passphrase, kdf: kdf.derive)
    }

    private func assertFails(_ expected: Backup.Failure, _ body: () throws -> Void, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertEqual(error as? Backup.Failure, expected, file: file, line: line)
        }
    }

    // MARK: The total limit (#512)

    /// The backup says the limit, or that there's none. One from before it says neither.
    func testTheTotalLimitAndItsBeingOffAreInTheBackup() throws {
        var setup = try setup()
        var backup = document(setup)
        XCTAssertEqual(backup.totalLimit, TetherBackup.TotalLimit(bytes: nil))
        XCTAssertNil(try Backup.open(sealed(backup), passphrase: passphrase, kdf: CountingKDF().derive).setup().totalLimit)
        setup.totalLimit = 20_000_000_000
        backup = document(setup)
        let opened = try Backup.open(sealed(backup), passphrase: passphrase, kdf: CountingKDF().derive)
        XCTAssertEqual(opened, backup)
        XCTAssertEqual(try opened.setup().totalLimit, 20_000_000_000)
        XCTAssertEqual(opened.format, 1)

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(backup)) as? [String: Any])
        json["totalLimit"] = [String: Any]()
        let off = try JSONDecoder().decode(TetherBackup.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(off.totalLimit, TetherBackup.TotalLimit(bytes: nil))
        json.removeValue(forKey: "totalLimit")
        let old = try JSONDecoder().decode(TetherBackup.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.totalLimit)
        XCTAssertNil(try old.setup().totalLimit)
    }

    /// The amounts `DataLimit` takes, and no other.
    func testATotalLimitNobodyCouldTypeIsRefused() throws {
        var backup = document(try setup())
        for bytes in [0, DataLimit.minBytes - 1, 100_001_000_000_000] {
            backup.totalLimit = TetherBackup.TotalLimit(bytes: bytes)
            assertFails(.unreadable) { _ = try backup.setup() }
        }
        for bytes in [DataLimit.minBytes, 100_000_000_000_000] {
            backup.totalLimit = TetherBackup.TotalLimit(bytes: bytes)
            XCTAssertEqual(try backup.setup().totalLimit, bytes)
        }
    }

    // MARK: Round trip

    /// Sealed with the real PBKDF2 and opened again: the same devices, proxy and settings come back.
    func testARoundTripGivesBackTheDevicesTheProxyAndTheSettings() throws {
        let setup = try setup()
        let backup = document(setup, settings: settings)
        let file = try Backup.seal(backup, passphrase: passphrase)
        let opened = try Backup.open(file, passphrase: passphrase)
        XCTAssertEqual(opened, backup)
        let restored = try opened.setup()
        XCTAssertEqual(restored.serverPrivateKey, setup.serverPrivateKey)
        XCTAssertEqual(restored.peers, setup.peers)
        XCTAssertEqual(restored.proxy, setup.proxy)
        XCTAssertNil(restored.ready)
        XCTAssertEqual(opened.settings, settings)
        XCTAssertEqual(opened.app, "1.15.0 (812)")
        XCTAssertEqual(opened.made, made)
    }

    /// A pause for a set time ends at a fraction of a second, which comes back from the file a hair
    /// off. The check after sealing still takes it as the same backup.
    func testABackupWithATimedPauseOfAnyFractionReadsBack() throws {
        let kdf = CountingKDF()
        for step in 0..<20 {
            var setup = try setup()
            let ipad = setup.peers[0].id
            setup.pausePeer(ipad, nil)
            setup.pausePeer(ipad, .until(Date().addingTimeInterval(3600.1 + Double(step) * 0.013)))
            let backup = document(setup)
            let file = try sealed(backup, kdf: kdf)
            XCTAssertTrue(Backup.readsBack(file, as: backup, passphrase: passphrase, kdf: kdf.derive), "step \(step)")
            setup.limitPeer(ipad, 1)
            XCTAssertFalse(Backup.readsBack(file, as: document(setup), passphrase: passphrase, kdf: kdf.derive))
            XCTAssertFalse(Backup.readsBack(file, as: backup, passphrase: "wrong passphrase", kdf: kdf.derive))
        }
    }

    /// A Back up closed, or started again, before its file is written writes nothing, so it can't
    /// replace the file another Back up offers.
    func testAnEndedBackupJobWritesNothing() throws {
        let probe = FileManager.default.temporaryDirectory.appendingPathComponent("BackupTests.probe")
        defer { try? FileManager.default.removeItem(at: probe) }
        do { try Data().write(to: probe, options: [.atomic, .completeFileProtection]) } catch {
            throw XCTSkip("The Mac is locked: a file only readable while unlocked can't be written")
        }
        let first = BackupExport.start()
        let second = BackupExport.start()
        XCTAssertNil(try BackupExport.write(Data("first".utf8), named: "a.tetherbackup", job: first))
        let url = try XCTUnwrap(try BackupExport.write(Data("second".utf8), named: "b.tetherbackup", job: second))
        XCTAssertEqual(try Data(contentsOf: url), Data("second".utf8))
        BackupExport.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(try BackupExport.write(Data("second".utf8), named: "b.tetherbackup", job: second), "the sheet closed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// The real KDF writes its round count into the header, at least 600,000.
    func testTheFileSaysItsRoundsAndTheyAreAtLeast600k() throws {
        XCTAssertGreaterThanOrEqual(Backup.rounds, 600_000)
        let file = try Backup.seal(document(try setup()), passphrase: passphrase)
        XCTAssertEqual(file.prefix(8), Data("TETHERBK".utf8))
        XCTAssertEqual(file[8], 1, "container version")
        XCTAssertEqual(file[9], 1, "PBKDF2-HMAC-SHA256")
        XCTAssertEqual(file[10..<14].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }, Backup.rounds)
    }

    /// The ready device and its private key stay out of the file: the only private key is the server's.
    func testTheFileHoldsNoReadyDeviceNorAnyDevicePrivateKey() throws {
        let setup = try setup()
        let ready = try XCTUnwrap(setup.ready)
        let file = try sealed(document(setup))
        let plaintext = try Backup.plaintext(of: file, passphrase: passphrase, kdf: CountingKDF().derive)
        // JSON writes a slash in base64 as \/.
        let json = try XCTUnwrap(String(data: plaintext, encoding: .utf8)).replacingOccurrences(of: "\\/", with: "/")
        XCTAssertFalse(json.contains(ready.privateKey.base64EncodedString()))
        XCTAssertFalse(json.contains(ready.publicKey.base64EncodedString()))
        XCTAssertFalse(json.contains("privateKey\""), "only serverPrivateKey: \(json)")
        XCTAssertTrue(json.contains(setup.serverPrivateKey.base64EncodedString()))
    }

    func testTwoSealsOfTheSameBackupDifferInSaltAndNonce() throws {
        let backup = document(try setup())
        let a = try sealed(backup)
        let b = try sealed(backup)
        XCTAssertNotEqual(a[14..<30], b[14..<30], "salt")
        XCTAssertNotEqual(a[30..<42], b[30..<42], "nonce")
    }

    /// "café" typed with é as one code point opens a file sealed with it as e and a combining accent.
    func testThePassphraseIsNormalizedBeforeTheKey() throws {
        let decomposed = "cafe\u{301} cafe\u{301} cafe\u{301}"
        let composed = "caf\u{e9} caf\u{e9} caf\u{e9}"
        XCTAssertNotEqual(Array(decomposed.utf8), Array(composed.utf8))
        let backup = document(try setup())
        let file = try Backup.seal(backup, passphrase: decomposed)
        XCTAssertEqual(try Backup.open(file, passphrase: composed), backup)
    }

    // MARK: What can't be opened

    func testAWrongPassphraseCantOpenIt() throws {
        let file = try sealed(document(try setup()))
        assertFails(.cannotOpen) { _ = try Backup.open(file, passphrase: "another passphrase", kdf: CountingKDF().derive) }
    }

    /// One changed byte anywhere, the header's salt and rounds included, gives the same error as a
    /// wrong passphrase: AES-GCM can't tell them apart.
    func testOneChangedByteAnywhereCantBeOpened() throws {
        let file = try sealed(document(try setup()))
        let places: [(name: String, offset: Int)] = [("salt", 20), ("nonce", 35), ("ciphertext", 60), ("tag", file.count - 1),
                                                     ("rounds", 13)]
        for place in places {
            var changed = file
            changed[place.offset] ^= 0x01
            assertFails(.cannotOpen) { _ = try Backup.open(changed, passphrase: passphrase, kdf: CountingKDF().derive) }
        }
    }

    /// The rounds are authenticated with the header: another count inside the accepted range fails,
    /// even with a KDF that ignores it.
    func testTheRoundsAreBoundToTheHeader() throws {
        var file = try sealed(document(try setup()))
        file.replaceSubrange(10..<14, with: [0x00, 0x0F, 0x42, 0x40]) // 1,000,000
        assertFails(.cannotOpen) { _ = try Backup.open(file, passphrase: passphrase, kdf: CountingKDF().derive) }
    }

    func testNotABackupWhenEmptyWrongMagicOrShorterThan58Bytes() throws {
        let kdf = CountingKDF()
        assertFails(.notABackup) { _ = try Backup.open(Data(), passphrase: passphrase, kdf: kdf.derive) }
        var wrong = try sealed(document(try setup()))
        wrong[0] = UInt8(ascii: "X")
        assertFails(.notABackup) { _ = try Backup.open(wrong, passphrase: passphrase, kdf: kdf.derive) }
        let file = try sealed(document(try setup()))
        for length in 30...57 {
            assertFails(.notABackup) { _ = try Backup.open(file.prefix(length), passphrase: passphrase, kdf: kdf.derive) }
        }
        XCTAssertEqual(kdf.calls, 0)
    }

    /// A container version or KDF from a newer Tether is refused before any key is derived.
    func testANewerContainerOrKDFSaysUpdateWithoutDerivingAKey() throws {
        let file = try sealed(document(try setup()))
        for offset in [8, 9] {
            var newer = file
            newer[offset] = 2
            let kdf = CountingKDF()
            assertFails(.newer) { _ = try Backup.open(newer, passphrase: passphrase, kdf: kdf.derive) }
            XCTAssertEqual(kdf.calls, 0)
        }
    }

    /// Version 0, KDF 0 and rounds outside 100,000 to 10,000,000 are damage, refused before deriving,
    /// so a crafted file can't freeze the app.
    func testZeroVersionsAndRoundsOutOfBoundsAreRefusedWithoutDeriving() throws {
        let file = try sealed(document(try setup()))
        var cases: [Data] = []
        for offset in [8, 9] {
            var zero = file
            zero[offset] = 0
            cases.append(zero)
        }
        for rounds: UInt32 in [99_999, 10_000_001, 0] {
            var changed = file
            changed.replaceSubrange(10..<14, with: withUnsafeBytes(of: rounds.bigEndian) { Data($0) })
            cases.append(changed)
        }
        for damaged in cases {
            let kdf = CountingKDF()
            assertFails(.cannotOpen) { _ = try Backup.open(damaged, passphrase: passphrase, kdf: kdf.derive) }
            XCTAssertEqual(kdf.calls, 0)
        }
    }

    /// Rounds below the floor aren't written either.
    func testSealingRefusesRoundsOutsideTheBounds() throws {
        let backup = document(try setup())
        assertFails(.couldNotMake) { _ = try Backup.seal(backup, passphrase: passphrase, rounds: 99_999, kdf: CountingKDF().derive) }
    }

    /// A KDF that fails throws, and nothing is sealed or opened with a key it didn't make.
    func testAFailingKDFThrows() throws {
        let kdf = CountingKDF()
        kdf.fails = true
        assertFails(.couldNotMake) { _ = try Backup.seal(document(try setup()), passphrase: passphrase, kdf: kdf.derive) }
        let file = try sealed(document(try setup()))
        assertFails(.cannotOpen) { _ = try Backup.open(file, passphrase: passphrase, kdf: kdf.derive) }
        XCTAssertThrowsError(try Backup.pbkdf2(Data("x".utf8), salt: Data(count: 16), rounds: 0))
    }

    /// Random bytes that can't be had stop the backup, with no fallback.
    func testNoRandomBytesNoBackup() throws {
        struct NoRandom: Error {}
        assertFails(.couldNotMake) {
            _ = try Backup.seal(document(try setup()), passphrase: passphrase, kdf: CountingKDF().derive, random: { _ in throw NoRandom() })
        }
    }

    /// A file that opens proves the passphrase right, so bad contents say so, not "check the passphrase".
    func testAFileThatOpensButIsntJSONIsUnreadable() throws {
        let kdf = CountingKDF()
        let file = try Backup.seal(plaintext: Data("not json".utf8), passphrase: passphrase, rounds: Backup.rounds, kdf: kdf.derive, random: Backup.randomBytes)
        assertFails(.unreadable) { _ = try Backup.open(file, passphrase: passphrase, kdf: kdf.derive) }
    }

    func testAnInnerFormatFromANewerTetherSaysUpdate() throws {
        let kdf = CountingKDF()
        var backup = document(try setup())
        backup.format = 2
        let file = try sealed(backup, kdf: kdf)
        assertFails(.newer) { _ = try Backup.open(file, passphrase: passphrase, kdf: kdf.derive) }
    }

    /// A newer minor version's extra fields are ignored and the file restores.
    func testUnknownFieldsAreIgnored() throws {
        let kdf = CountingKDF()
        let setup = try setup()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Backup.encoder.encode(document(setup))) as? [String: Any])
        json["somethingNew"] = ["a": 1]
        // In the settings too, where an older Tether finds the cellular data one (#507).
        json["settings"] = ["somethingNew": true]
        let file = try Backup.seal(plaintext: JSONSerialization.data(withJSONObject: json), passphrase: passphrase,
                                   rounds: Backup.rounds, kdf: kdf.derive, random: Backup.randomBytes)
        XCTAssertEqual(try Backup.open(file, passphrase: passphrase, kdf: kdf.derive).setup().peers, setup.peers)
    }

    func testAFileOver1MBIsRefusedBeforeItIsRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("BackupTests-big.tetherbackup")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(count: Backup.maxSize + 1).write(to: url)
        assertFails(.tooBig) { _ = try Backup.read(url) }
        assertFails(.couldNotRead) { _ = try Backup.read(url.appendingPathExtension("gone")) }
        try Data(count: Backup.maxSize).write(to: url)
        XCTAssertEqual(try Backup.read(url).count, Backup.maxSize)
    }

    /// A name is cut to 40 characters, but one character can carry any number of accents: a backup
    /// over the cap Restore reads isn't made, since it could never be restored.
    func testABackupTooBigToRestoreIsntMade() throws {
        var backup = document(try setup())
        backup.devices[0].name = "e" + String(repeating: "\u{301}", count: Backup.maxSize / 2)
        XCTAssertEqual(backup.devices[0].name.count, 1)
        let kdf = CountingKDF()
        assertFails(.tooBigToRestore) { _ = try Backup.seal(backup, passphrase: passphrase, kdf: kdf.derive) }
        XCTAssertEqual(kdf.calls, 0, "refused before the slow key derivation")
    }

    /// A file whose size says nothing, endless here, is read only to past the cap.
    func testAnEndlessFileIsReadOnlyPastTheCap() {
        assertFails(.tooBig) { _ = try Backup.read(URL(fileURLWithPath: "/dev/zero")) }
    }

    // MARK: Validation

    private func json(_ setup: WireGuardSetup, change: (inout [String: Any]) -> Void) throws -> TetherBackup {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Backup.encoder.encode(document(setup))) as? [String: Any])
        change(&json)
        let file = try Backup.seal(plaintext: JSONSerialization.data(withJSONObject: json), passphrase: passphrase,
                                   rounds: Backup.rounds, kdf: CountingKDF().derive, random: Backup.randomBytes)
        return try Backup.open(file, passphrase: passphrase, kdf: CountingKDF().derive)
    }

    func testMissingFieldsAreUnreadable() throws {
        let setup = try setup()
        assertFails(.unreadable) { _ = try json(setup) { $0["serverPrivateKey"] = nil } }
        assertFails(.unreadable) { _ = try json(setup) { setDevice(&$0, 0, "publicKey", nil) } }
    }

    func testBadValuesAreRefused() throws {
        let setup = try setup()
        let otherKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let changes: [(String, (inout [String: Any]) -> Void)] = [
            ("31-byte server key", { $0["serverPrivateKey"] = Data(count: 31).base64EncodedString() }),
            ("31-byte device key", { setDevice(&$0, 0, "publicKey", Data(count: 31).base64EncodedString()) }),
            ("the server's own public key", { setDevice(&$0, 0, "publicKey", setup.serverPublicKey.base64EncodedString()) }),
            ("address 10.7.0.1", { setDevice(&$0, 0, "address", "10.7.0.1") }),
            ("address 10.7.0.255", { setDevice(&$0, 0, "address", "10.7.0.255") }),
            ("address 10.7.1.2", { setDevice(&$0, 0, "address", "10.7.1.2") }),
            ("address 10.7.0.02", { setDevice(&$0, 0, "address", "10.7.0.02") }),
            ("duplicate address", { setDevice(&$0, 1, "address", setup.peers[0].address) }),
            ("duplicate key", { setDevice(&$0, 1, "publicKey", setup.peers[0].publicKey.base64EncodedString()) }),
            ("duplicate id", { setDevice(&$0, 1, "id", setup.peers[0].id.uuidString) }),
            ("the proxy's id on a device", { setDevice(&$0, 1, "id", setup.proxy!.id.uuidString) }),
            ("a host past 255 characters", { setDevice(&$0, 0, "host", String(repeating: "a", count: 256)) }),
            ("a hotspot host past 255 characters", { setDevice(&$0, 0, "hotspotHost", String(repeating: "a", count: 256)) }),
            ("a format below 1", { $0["format"] = 0 }),
        ]
        XCTAssertEqual(otherKey.count, 32)
        for (name, change) in changes {
            XCTAssertThrowsError(try json(setup, change: change), name) { error in
                XCTAssertEqual(error as? Backup.Failure, .unreadable, name)
            }
        }
    }

    func testAtMost253Devices() throws {
        var setup = WireGuardSetup.new()
        for i in 0..<253 { XCTAssertNotNil(setup.addPeer(name: "D\(i)")) }
        XCTAssertEqual(try document(setup).setup().peers.count, 253)
        // A 254th device, with its own id and key, on an address taken: refused, whichever rule catches it.
        assertFails(.unreadable) {
            _ = try json(setup) { json in
                var devices = json["devices"] as! [[String: Any]]
                var copy = devices[0]
                copy["id"] = UUID().uuidString
                copy["publicKey"] = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
                devices.append(copy)
                json["devices"] = devices
            }
        }
    }

    /// A long name is cut to 40, control characters go, and an empty name becomes Device.
    func testNamesAreCleanedUp() throws {
        let setup = try setup()
        let opened = try json(setup) {
            setDevice(&$0, 0, "name", String(repeating: "x", count: 60))
            setDevice(&$0, 1, "name", "Mac\u{0}\u{7}Book\n")
        }
        let peers = try opened.setup().peers
        XCTAssertEqual(peers[0].name, String(repeating: "x", count: 40))
        XCTAssertEqual(peers[1].name, "MacBook")
        let empty = try json(setup) { setDevice(&$0, 0, "name", " \u{1} ") }
        XCTAssertEqual(try empty.setup().peers[0].name, "Device")
    }

    // MARK: Settings

    func testEverySettingIsReadAndWrittenBack() throws {
        settings.apply(to: defaults)
        XCTAssertEqual(IdleStop.After.saved(in: defaults), .thirtyMinutes)
        XCTAssertEqual(LowBatteryStop.Level.saved(in: defaults), .twenty)
        XCTAssertTrue(defaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        XCTAssertEqual(ResetDay.saved(in: defaults).day, 15)
        XCTAssertEqual(DNSChoice.saved(in: defaults), .other)
        XCTAssertEqual(defaults.string(forKey: DNSChoice.otherKey), "9.9.9.10")
        XCTAssertEqual(defaults.string(forKey: DNSChoice.controlDKey), "abc123")
        XCTAssertTrue(LocalNetworks.allowed(in: defaults))
        XCTAssertTrue(defaults.bool(forKey: HotspotSession.useCellularKey))
        for kind in NoticeKind.allCases { XCTAssertFalse(kind.isOn(in: defaults), kind.rawValue) }
        XCTAssertEqual(TetherBackup.Settings(from: defaults), settings)
    }

    /// When unplugged (#362) is saved as 100, so a backup carries it like a level.
    func testWhenUnpluggedIsBackedUpAndRestored() {
        defaults.set(LowBatteryStop.Level.unplugged.rawValue, forKey: LowBatteryStop.Level.key)
        let backedUp = TetherBackup.Settings(from: defaults)
        XCTAssertEqual(backedUp.lowBatteryStop, 100)
        defaults.removeObject(forKey: LowBatteryStop.Level.key)
        XCTAssertEqual(backedUp.changes(from: defaults, vpn: true), [change("Stop sharing at low battery", "Never", "When unplugged")])
        backedUp.apply(to: defaults)
        XCTAssertEqual(LowBatteryStop.Level.saved(in: defaults), .unplugged)
    }

    /// Unknown values fall back the way each setting already reads one.
    func testUnknownValuesFallBack() {
        defaults.set(DNSChoice.quad9.rawValue, forKey: DNSChoice.key)
        defaults.set(LowBatteryStop.Level.ten.rawValue, forKey: LowBatteryStop.Level.key)
        TetherBackup.Settings(idleStopAfter: 42, lowBatteryStop: 15, resetDay: 40, dns: "somethingNew").apply(to: defaults)
        XCTAssertEqual(DNSChoice.saved(in: defaults), .cloudflare)
        XCTAssertEqual(IdleStop.After.saved(in: defaults), .never)
        XCTAssertEqual(LowBatteryStop.Level.saved(in: defaults), .never)
        XCTAssertEqual(ResetDay.saved(in: defaults), .default)
    }

    /// A missing setting, or a notification kind the file doesn't list, is left as it is.
    func testWhatTheFileLeavesOutStays() {
        defaults.set(true, forKey: HotspotSession.onlyThroughVPNKey)
        defaults.set(false, forKey: NoticeKind.limit.key)
        defaults.set(IdleStop.After.oneHour.rawValue, forKey: IdleStop.After.key)
        TetherBackup.Settings(notify: [NoticeKind.connected.rawValue: false, "aKindFromLater": false]).apply(to: defaults)
        XCTAssertTrue(defaults.bool(forKey: HotspotSession.onlyThroughVPNKey))
        XCTAssertEqual(IdleStop.After.saved(in: defaults), .oneHour)
        XCTAssertFalse(NoticeKind.limit.isOn(in: defaults))
        XCTAssertFalse(NoticeKind.connected.isOn(in: defaults))
        XCTAssertTrue(NoticeKind.disconnected.isOn(in: defaults))
        XCTAssertNil(defaults.object(forKey: "notify.aKindFromLater"))
    }

    /// A backup from before the cellular data switch (#507) says nothing about it: this iPhone's
    /// choice stays, on or off, and no row says it changes. Its format is the same, so an older
    /// Tether still reads a backup that has it.
    func testABackupFromBeforeTheCellularSwitchLeavesIt() throws {
        let old = try JSONDecoder().decode(TetherBackup.Settings.self, from: Data(#"{"onlyThroughVPN":false}"#.utf8))
        XCTAssertNil(old.wifiUseCellular)
        for on in [true, false] {
            defaults.set(on, forKey: HotspotSession.useCellularKey)
            XCTAssertEqual(old.changes(from: defaults, vpn: true), [], "\(on)")
            old.apply(to: defaults)
            XCTAssertEqual(defaults.bool(forKey: HotspotSession.useCellularKey), on)
        }
        XCTAssertEqual(TetherBackup.currentFormat, 1)
    }

    /// Off is a choice too, restored like on.
    func testTheCellularSwitchOffIsRestored() {
        defaults.set(true, forKey: HotspotSession.useCellularKey)
        let backup = TetherBackup.Settings(wifiUseCellular: false)
        XCTAssertEqual(backup.changes(from: defaults, vpn: true), [change("Use cellular data over Wi-Fi", "On", "Off")])
        backup.apply(to: defaults)
        XCTAssertFalse(defaults.bool(forKey: HotspotSession.useCellularKey))
        defaults.removeObject(forKey: HotspotSession.useCellularKey)
        XCTAssertEqual(backup.changes(from: defaults, vpn: true), [], "never set is off")
    }

    /// Nothing that belongs to this iPhone goes in: the carrier address, the counts, the last stop.
    func testOnlyTheChoicesAreRead() throws {
        defaults.set("2001:db8::5", forKey: "hotspot.ipv6Address")
        defaults.set(Data("counts".utf8), forKey: "usage.monthly")
        let json = try XCTUnwrap(String(data: Backup.encoder.encode(TetherBackup.Settings(from: defaults)), encoding: .utf8))
        XCTAssertFalse(json.contains("2001:db8::5"))
        XCTAssertFalse(json.contains("monthly"))
        XCTAssertFalse(json.contains("lastStop"))
    }

    // MARK: The settings a restore changes (#388)

    private func change(_ title: String, _ old: String, _ new: String, notice: Bool = false) -> TetherBackup.Settings.Change {
        TetherBackup.Settings.Change(title: title, old: old, new: new, notice: notice)
    }

    /// Every setting changed from its default gives a row each, in Settings' order and words, then
    /// each notification under Notify me when. DNS is one row, with what's typed for Other.
    func testEachChangedSettingIsARow() {
        let changes = settings.changes(from: defaults, vpn: true)
        XCTAssertEqual(changes, [
            change("Stop sharing when idle", "Never", "After 30 min"),
            change("Stop sharing at low battery", "Never", "At 20%"),
            change("Data counts reset on", "1st", "15th"),
            change("Only share through a VPN", "Off", "On"),
            change("Use cellular data over Wi-Fi", "Off", "On"),
            change("DNS", "Cloudflare (1.1.1.1, no filtering)", "Other server, 9.9.9.10"),
            change("Devices reach the iPhone's Wi-Fi and VPN networks", "Off", "On"),
        ] + NoticeKind.allCases.map { change($0.label, "On", "Off", notice: true) })
    }

    /// The titles are Settings' own.
    func testTheTitlesAreSettingsOwn() {
        XCTAssertEqual(Copy.idleStopSetting, "Stop sharing when idle")
        XCTAssertEqual(Copy.lowBatterySetting, "Stop sharing at low battery")
        XCTAssertEqual(Copy.resetDaySetting, "Data counts reset on")
        XCTAssertEqual(Copy.onlyThroughVPNSetting, "Only share through a VPN")
        XCTAssertEqual(Copy.useCellularSetting, "Use cellular data")
        XCTAssertEqual(Copy.dnsSetting, "DNS")
        XCTAssertEqual(Copy.localNetworksSetting, "Reach the iPhone's Wi-Fi and VPN networks")
        XCTAssertEqual(Copy.notifyMeWhen, "Notify me when")
    }

    /// Settings' local networks switch reads as one sentence only under its header, so the restore's
    /// row says what it is on its own.
    func testTheLocalNetworksRowSaysWhatItIs() {
        let changes = TetherBackup.Settings(localNetworks: true).changes(from: defaults, vpn: true)
        XCTAssertEqual(changes, [change("Devices reach the iPhone's Wi-Fi and VPN networks", "Off", "On")])
    }

    /// VoiceOver reads a row as words, not "right arrow".
    func testARowIsSpokenAsAChange() {
        XCTAssertEqual(change("Data counts reset on", "1st", "15th").spoken, "Data counts reset on, 1st, changes to 15th")
        XCTAssertEqual(change("Data counts reset on", "1st", "15th").shown, "1st → 15th")
    }

    /// Restored, nothing is left to change, an unknown value's fallback included.
    func testAfterApplyingNothingChanges() {
        settings.apply(to: defaults)
        XCTAssertEqual(settings.changes(from: defaults, vpn: false), [])
        let unknown = TetherBackup.Settings(idleStopAfter: 42, lowBatteryStop: 15, resetDay: 40, dns: "somethingNew",
                                            notify: ["aKindFromLater": false])
        unknown.apply(to: defaults)
        XCTAssertEqual(unknown.changes(from: defaults, vpn: false), [])
    }

    /// A value this version doesn't know shows as what it's saved as: the default.
    func testAnUnknownValueShowsAsItsFallback() {
        defaults.set(IdleStop.After.oneHour.rawValue, forKey: IdleStop.After.key)
        defaults.set(DNSChoice.quad9.rawValue, forKey: DNSChoice.key)
        let changes = TetherBackup.Settings(idleStopAfter: 42, dns: "somethingNew").changes(from: defaults, vpn: true)
        XCTAssertEqual(changes, [
            change("Stop sharing when idle", "After 1 hour", "Never"),
            change("DNS", "Quad9 (9.9.9.9, blocks malware)", "Cloudflare (1.1.1.1, no filtering)"),
        ])
    }

    /// A setting the file leaves out stays, so it isn't a change.
    func testAMissingSettingIsNoChange() {
        defaults.set(true, forKey: HotspotSession.onlyThroughVPNKey)
        XCTAssertEqual(TetherBackup.Settings().changes(from: defaults, vpn: false), [])
        XCTAssertEqual(TetherBackup.Settings(resetDay: 31).changes(from: defaults, vpn: false), [change("Data counts reset on", "1st", "Last day")])
    }

    /// Only share through a VPN turned on with no VPN up keeps the devices out, and the row says so.
    func testOnlyThroughAVPNOnWithoutOneSaysTheDevicesAreKeptOut() {
        let on = TetherBackup.Settings(onlyThroughVPN: true)
        XCTAssertEqual(on.changes(from: defaults, vpn: false), [change("Only share through a VPN", "Off", "On. Devices kept out")])
        XCTAssertEqual(Copy.keptOut, "Devices kept out", "the words the status card uses")
        XCTAssertEqual(on.changes(from: defaults, vpn: true), [change("Only share through a VPN", "Off", "On")])
    }

    /// DNS is one row from its three keys. What's typed for Other or Control D counts only while that's
    /// the choice: a backup that changes only the address typed under Other, with Cloudflare picked,
    /// changes nothing Tether asks.
    func testDNSIsOneRowAndATypedValueCountsOnlyWhileItsChoiceIsOn() {
        defaults.set("9.9.9.10", forKey: DNSChoice.otherKey)
        XCTAssertEqual(TetherBackup.Settings(dnsOther: "8.8.8.8", dnsControlD: "abc123").changes(from: defaults, vpn: true), [])
        defaults.set(DNSChoice.other.rawValue, forKey: DNSChoice.key)
        XCTAssertEqual(TetherBackup.Settings(dnsOther: "8.8.8.8").changes(from: defaults, vpn: true),
                       [change("DNS", "Other server, 9.9.9.10", "Other server, 8.8.8.8")])
        XCTAssertEqual(TetherBackup.Settings(dns: DNSChoice.controlD.rawValue, dnsControlD: "abc123").changes(from: defaults, vpn: true),
                       [change("DNS", "Other server, 9.9.9.10", "Control D (your profile, over HTTPS), abc123")])
        XCTAssertEqual(TetherBackup.Settings(dns: DNSChoice.cloudflare.rawValue).changes(from: defaults, vpn: true),
                       [change("DNS", "Other server, 9.9.9.10", "Cloudflare (1.1.1.1, no filtering)")])
        defaults.set("", forKey: DNSChoice.otherKey)
        XCTAssertEqual(TetherBackup.Settings(dns: DNSChoice.cloudflare.rawValue).changes(from: defaults, vpn: true),
                       [change("DNS", "Other server", "Cloudflare (1.1.1.1, no filtering)")], "nothing typed")
    }

    /// One notification switch the file turns off is one row, and one it doesn't list stays.
    func testANotificationSwitchIsARowUnderNotifyMeWhen() {
        defaults.set(false, forKey: NoticeKind.limit.key)
        let changes = TetherBackup.Settings(notify: [NoticeKind.connected.rawValue: false, NoticeKind.limit.rawValue: false])
            .changes(from: defaults, vpn: true)
        XCTAssertEqual(changes, [change("A device connects", "On", "Off", notice: true)])
    }

    // MARK: The passphrase and the words

    /// 12 characters at least, typed twice, only for making a backup.
    func testThePassphraseRule() throws {
        XCTAssertEqual(Backup.passphraseProblem("12345678901", again: "12345678901"), .tooShort)
        XCTAssertEqual(Backup.passphraseProblem("123456789012", again: "123456789013"), .different)
        XCTAssertEqual(Backup.passphraseProblem("123456789012", again: ""), .notAgain)
        XCTAssertNil(Backup.passphraseProblem("123456789012", again: "123456789012"))
        // Characters, not bytes: 12 accented letters count as 12.
        XCTAssertNil(Backup.passphraseProblem(String(repeating: "e\u{301}", count: 12), again: String(repeating: "\u{e9}", count: 12)))
        // A file made with a shorter one, by a later rule change say, still opens.
        let backup = document(try setup())
        let file = try Backup.seal(backup, passphrase: "short", kdf: CountingKDF().derive)
        XCTAssertEqual(try Backup.open(file, passphrase: "short", kdf: CountingKDF().derive), backup)
    }

    func testTheWords() {
        XCTAssertEqual(Backup.Failure.notABackup.text, "This isn't a Tether backup.")
        XCTAssertEqual(Backup.Failure.cannotOpen.text, "Tether can't open this backup. Check the passphrase. If it's right, the file is damaged.")
        XCTAssertEqual(Backup.Failure.newer.text, "This backup is from a newer Tether. Update Tether, then restore it.")
        XCTAssertEqual(Backup.Failure.unreadable.text, "Tether can't read this backup. It may come from another app or a broken Tether.")
        XCTAssertEqual(Backup.Failure.tooBig.text, "The backup is too big to be a Tether backup.")
        XCTAssertEqual(Backup.Failure.tooBigToRestore.text, "This backup would be too big to restore. Shorten long device names or DNS addresses, then try again.")
        XCTAssertEqual(Backup.Failure.couldNotRead.text, "Tether couldn't read the file. Try again.")
        XCTAssertEqual(Backup.Failure.couldNotMake.text, "The backup couldn't be made. Try again.")
        XCTAssertEqual(Backup.Failure.couldNotSave.text, "The backup couldn't be saved. Nothing changed.")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        let day = calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 23, minute: 30))!
        XCTAssertEqual(Backup.fileName(made: day, calendar: calendar), "Tether backup 2026-12-02.tetherbackup")
        XCTAssertEqual(Backup.contents(devices: 0), "Your settings, and no devices.")
        XCTAssertEqual(Backup.contents(devices: 1), "1 device and your settings.")
        XCTAssertEqual(Backup.contents(devices: 3), "3 devices and your settings.")
        let address = "A device set up with an address this iPhone doesn't have needs a new config, and its row says so."
        let all = "Connected devices drop and connect again by themselves. \(address)"
        let rest = "The rest drop and connect again by themselves. \(address)"
        func device(_ name: String) -> TetherBackup.CutOff { TetherBackup.CutOff(name: name, publicKey: Data(name.utf8), reason: .notInBackup) }
        let proxy = TetherBackup.CutOff(name: ProxyStatus.name, publicKey: nil, reason: .proxyOff)
        XCTAssertEqual(Backup.confirmation(cutOff: []), "Tether uses the backup's keys and settings. \(all)")
        XCTAssertEqual(Backup.confirmation(cutOff: [device("Pixel")]),
                       "Tether uses the backup's keys and settings. Pixel stops connecting. \(rest)")
        XCTAssertEqual(Backup.confirmation(cutOff: [device("Pixel"), device("iPad")]),
                       "Tether uses the backup's keys and settings. Pixel and iPad stop connecting. \(rest)")
        XCTAssertEqual(Backup.confirmation(cutOff: [device("A"), device("B"), device("C"), proxy]),
                       "Tether uses the backup's keys and settings. A, B and C stop connecting. The proxy turns off. \(rest)")
        XCTAssertEqual(Backup.confirmation(cutOff: [proxy]),
                       "Tether uses the backup's keys and settings. The proxy turns off. \(all)")
        // While Add a device's code works, a device that scanned it and hasn't connected can't be listed.
        let code = "Add a device's code stops working too. Tether can't see a device that scanned it but hasn't connected yet, so that device needs a new code."
        XCTAssertEqual(Backup.confirmation(cutOff: [device("Pixel")], codeWorks: true),
                       "Tether uses the backup's keys and settings. Pixel stops connecting. \(code) \(rest)")
        XCTAssertEqual(Backup.confirmation(cutOff: [], codeWorks: true), "Tether uses the backup's keys and settings. \(code) \(all)")
        XCTAssertEqual(Copy.restoreDevicesChanged, "The devices here changed. Check the list, then tap Restore again.")
        XCTAssertEqual(TetherBackup.CutOff.Reason.notInBackup.text, "Not in the backup. Stops connecting after the restore.")
        XCTAssertEqual(TetherBackup.CutOff.Reason.otherServerKey.text, "Set up with this iPhone's current keys, which the backup replaces. Give it a new config after the restore.")
        XCTAssertEqual(TetherBackup.CutOff.Reason.otherAddress.text, "The backup gives it another address. Give it a new config after the restore.")
        XCTAssertEqual(TetherBackup.CutOff.Reason.proxyOff.text, "The backup turns it off.")
    }

    // MARK: What a restore cuts off (#388)

    /// A device here that isn't in the backup, by its key, stops connecting.
    func testADeviceNotInTheBackupIsCutOff() throws {
        var here = try setup()
        let backup = document(here)
        let pixel = try XCTUnwrap(here.addPeer(name: "Pixel"))
        XCTAssertEqual(backup.cutOff(from: here), [TetherBackup.CutOff(name: "Pixel", publicKey: pixel.publicKey, reason: .notInBackup)])
    }

    /// The backup's own setup cuts off nothing, whatever the names, pauses, limits or hosts say.
    func testTheSameDevicesAreNotCutOff() throws {
        var here = try setup()
        let backup = document(here)
        here.renamePeer(here.peers[0].id, to: "Kitchen iPad")
        here.pausePeer(here.peers[1].id, .byYou)
        here.limitPeer(here.peers[0].id, nil)
        here.pointPeers([here.peers[0].address], at: "2001:db8::7")
        XCTAssertEqual(backup.cutOff(from: here), [])
    }

    /// With another server key, every device's config here has the wrong one: each in the backup by
    /// its key is cut off for that, and one that isn't in it for that.
    func testAnotherServerKeyCutsOffEveryDevice() throws {
        var here = try setup()
        let pixel = try XCTUnwrap(here.addPeer(name: "Pixel"))
        var other = here
        other.serverPrivateKey = WireGuardSetup.new().serverPrivateKey
        other.removePeer(pixel.id)
        XCTAssertEqual(document(other).cutOff(from: here).map(\.reason), [.otherServerKey, .otherServerKey, .notInBackup])
        XCTAssertEqual(document(other).cutOff(from: here).map(\.name), ["iPad", "MacBook", "Pixel"])
    }

    /// The same key at another address: its config's address isn't the one the server lets it use.
    func testTheSameKeyAtAnotherAddressIsCutOff() throws {
        let here = try setup()
        var backup = document(here)
        backup.devices[1].address = "10.7.0.50"
        XCTAssertEqual(backup.cutOff(from: here), [TetherBackup.CutOff(name: "MacBook", publicKey: here.peers[1].publicKey, reason: .otherAddress)])
    }

    /// The proxy on here goes off with a backup without one, or with it off. Off here, or on in the
    /// backup, it's not cut off.
    func testABackupWithoutTheProxyOnCutsItOff() throws {
        var here = try setup()
        here.turnProxy(on: true)
        let proxy = TetherBackup.CutOff(name: ProxyStatus.name, publicKey: nil, reason: .proxyOff)
        var backup = document(here)
        XCTAssertEqual(backup.cutOff(from: here), [])
        backup.proxy?.on = false
        XCTAssertEqual(backup.cutOff(from: here), [proxy])
        backup.proxy = nil
        XCTAssertEqual(backup.cutOff(from: here), [proxy])
        here.turnProxy(on: false)
        XCTAssertEqual(backup.cutOff(from: here), [])
        here.proxy = nil
        XCTAssertEqual(backup.cutOff(from: here), [])
    }

    // MARK: A file opened in another app (#383)

    /// A folder in the temporary directory for one test, standing in for Documents/Inbox, and the
    /// folder it's in, standing in for Documents. Deleted after the test.
    private func folders() throws -> (documents: URL, inbox: URL) {
        let documents = FileManager.default.temporaryDirectory.appendingPathComponent("BackupTests-\(UUID().uuidString)", isDirectory: true)
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: documents) }
        return (documents, inbox)
    }

    /// The same path through /private, as iOS may hand it over: /var and /tmp are links into it.
    private func throughPrivate(_ url: URL) -> URL {
        url.path.hasPrefix("/private/") ? url : URL(fileURLWithPath: "/private" + url.path)
    }

    /// Tapped in Files or Mail, a backup reaches Restore just as one picked there would: its name
    /// and its bytes, read in full.
    func testAFileOpenedInAnotherAppIsReadAsIfPicked() throws {
        let file = try sealed(document(try setup()))
        let (documents, inbox) = try folders()
        let url = documents.appendingPathComponent("Tether backup 2026-12-02.tetherbackup")
        try file.write(to: url)
        let opened = try XCTUnwrap(RestoreFile.opened(url, inbox: inbox))
        XCTAssertEqual(opened.name, "Tether backup 2026-12-02.tetherbackup")
        XCTAssertEqual(opened.contents, .success(file))
        XCTAssertEqual(RestoreFile.read(url).contents, opened.contents, "the same as the picker's")
    }

    /// A file in Files may belong to a file provider that still holds its latest bytes, as iCloud Drive
    /// does for a file it hasn't written or downloaded yet: the read is coordinated, so the provider
    /// writes them first and Restore gets the file as it is, picked or opened.
    func testAFileIsReadOnlyOnceItsProviderHasWrittenIt() throws {
        let file = try sealed(document(try setup()))
        let (documents, inbox) = try folders()
        let url = documents.appendingPathComponent("Tether backup.tetherbackup")
        try Data("not yet".utf8).write(to: url)
        let provider = PendingWriter(url: url, contents: file)
        NSFileCoordinator.addFilePresenter(provider)
        defer { NSFileCoordinator.removeFilePresenter(provider) }
        XCTAssertEqual(RestoreFile.read(url).contents, .success(file))
        try Data("not yet".utf8).write(to: url)
        provider.pending = true
        XCTAssertEqual(RestoreFile.opened(url, inbox: inbox)?.contents, .success(file))
    }

    /// iOS hands Tether a copy in Documents/Inbox, which would keep the locked key there, in the
    /// iPhone's backups too: it's deleted once read, also when it isn't a backup Tether can read and
    /// when the path comes through /private. A file anywhere else is someone's own and stays, also one
    /// in a folder whose name only starts like the inbox's.
    func testTheCopyIOSPutsInTheInboxIsDeletedOnceRead() throws {
        let file = try sealed(document(try setup()))
        let (documents, inbox) = try folders()
        let copy = inbox.appendingPathComponent("Tether backup.tetherbackup")
        try file.write(to: copy)
        XCTAssertEqual(RestoreFile.opened(copy, inbox: inbox)?.contents, .success(file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "the copy is gone")

        try file.write(to: copy)
        XCTAssertEqual(RestoreFile.opened(throughPrivate(copy), inbox: inbox)?.contents, .success(file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "the same copy, named through /private")

        try Data(count: Backup.maxSize + 1).write(to: copy)
        XCTAssertEqual(RestoreFile.opened(copy, inbox: inbox)?.contents, .failure(.tooBig))
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path), "deleted though it's no backup")

        let lookalike = documents.appendingPathComponent("Inbox 2", isDirectory: true)
        try FileManager.default.createDirectory(at: lookalike, withIntermediateDirectories: true)
        let own = lookalike.appendingPathComponent("Tether backup.tetherbackup")
        try file.write(to: own)
        XCTAssertEqual(RestoreFile.opened(own, inbox: inbox)?.contents, .success(file))
        XCTAssertTrue(FileManager.default.fileExists(atPath: own.path), "not in the inbox")
        let mine = documents.appendingPathComponent("Tether backup.tetherbackup")
        try file.write(to: mine)
        _ = RestoreFile.opened(mine, inbox: inbox)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.path), "beside the inbox, not in it")
    }

    /// One that can't be read says what the picker's would, under its name.
    func testAnOpenedFileThatCantBeReadSaysSoAsThePickerDoes() throws {
        let (_, inbox) = try folders()
        let gone = inbox.appendingPathComponent("gone.tetherbackup")
        let opened = try XCTUnwrap(RestoreFile.opened(gone, inbox: inbox))
        XCTAssertEqual(opened.name, "gone.tetherbackup")
        XCTAssertEqual(opened.contents, .failure(.couldNotRead))
        XCTAssertEqual(RestoreFile.read(gone).contents, .failure(.couldNotRead))
    }

    /// Only a file is a backup to restore. A link isn't Tether's to open, and it's left alone.
    func testALinkIsntAFileToRestore() throws {
        let (_, inbox) = try folders()
        XCTAssertNil(RestoreFile.opened(try XCTUnwrap(URL(string: "https://example.com/Tether%20backup.tetherbackup")), inbox: inbox))
        XCTAssertNil(RestoreFile.opened(try XCTUnwrap(URL(string: "tether://restore")), inbox: inbox))
    }

    /// The type the share sheet gives the file is the one Info.plist declares (project.yml), by the
    /// file's extension, with Tether as its owner, opened in place, which Files needs to open Tether
    /// on a tap.
    func testProjectYmlDeclaresTheBackupsType() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let yml = try String(contentsOf: root.appendingPathComponent("project.yml"), encoding: .utf8)
        for line in ["UTTypeIdentifier: \(Backup.typeIdentifier)", "UTTypeConformsTo: [public.data]",
                     "public.filename-extension: [\(Backup.fileExtension)]", "LSItemContentTypes: [\(Backup.typeIdentifier)]",
                     "LSHandlerRank: Owner", "LSSupportsOpeningDocumentsInPlace: true"] {
            XCTAssertTrue(yml.contains(line), line)
        }
    }

    /// Where iOS puts the copy: Documents/Inbox in Tether's own container.
    func testTheInboxIsInDocuments() throws {
        let documents = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
        XCTAssertEqual(Backup.inbox, documents.appendingPathComponent("Inbox", isDirectory: true))
    }

    // MARK: Time

    /// How long the real key derivation takes on this Mac, for the log. Not the iPhone's time.
    func testPBKDF2TimeOnThisMac() throws {
        let clock = ContinuousClock()
        let elapsed = try clock.measure {
            _ = try Backup.pbkdf2(Data(passphrase.utf8), salt: Data(count: 16), rounds: Backup.rounds)
        }
        print("BackupTests: PBKDF2-HMAC-SHA256 \(Backup.rounds) rounds took \(elapsed) on this Mac")
        XCTAssertLessThan(elapsed, .seconds(60), "a bound only for a KDF that hangs, not a speed check")
    }
}

/// Changes one field of one device in a backup's JSON.
private func setDevice(_ json: inout [String: Any], _ index: Int, _ key: String, _ value: Any?) {
    var devices = json["devices"] as! [[String: Any]]
    devices[index][key] = value
    json["devices"] = devices
}

/// A file provider with bytes it hasn't written yet, which it writes when a coordinated read asks.
private final class PendingWriter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()
    private let contents: Data
    var pending = true

    init(url: URL, contents: Data) {
        presentedItemURL = url
        self.contents = contents
    }

    func savePresentedItemChanges(completionHandler: @escaping (Error?) -> Void) {
        guard pending, let url = presentedItemURL else { return completionHandler(nil) }
        pending = false
        completionHandler(Result { try contents.write(to: url) }.failure)
    }
}

private extension Result {
    var failure: Failure? { if case let .failure(error) = self { error } else { nil } }
}
