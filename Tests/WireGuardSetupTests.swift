import CryptoKit
import Security
import XCTest
@testable import TetherCore

final class WireGuardSetupTests: XCTestCase {
    func testANewSetupHasAServerKeyAndNoDevices() {
        let setup = WireGuardSetup.new()
        XCTAssertEqual(setup.serverPrivateKey.count, 32)
        XCTAssertEqual(setup.serverPublicKey.count, 32)
        XCTAssertTrue(setup.peers.isEmpty)
        XCTAssertNotEqual(WireGuardSetup.new().serverPrivateKey, setup.serverPrivateKey)
    }

    func testThePublicKeyIsTheX25519OfThePrivateOne() throws {
        let setup = WireGuardSetup.new()
        let expected = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: setup.serverPrivateKey).publicKey.rawRepresentation
        XCTAssertEqual(setup.serverPublicKey, expected)
    }

    func testDevicesGetTheLowestFreeAddress() throws {
        var setup = WireGuardSetup.new()
        let a = try XCTUnwrap(setup.addPeer(name: "iPad"))
        let b = try XCTUnwrap(setup.addPeer(name: "Mac"))
        XCTAssertEqual(a.address, "10.7.0.2")
        XCTAssertEqual(b.address, "10.7.0.3")
        setup.removePeer(a.id)
        XCTAssertEqual(setup.addPeer(name: "Phone")?.address, "10.7.0.2")
        XCTAssertNotEqual(a.publicKey, b.publicKey)
    }

    func testTheSubnetFillsUp() {
        var setup = WireGuardSetup.new()
        for i in 0..<253 { XCTAssertNotNil(setup.addPeer(name: "d\(i)")) }
        XCTAssertNil(setup.addPeer(name: "one too many"))
    }

    func testAnEmptyNameGetsADefault() {
        var setup = WireGuardSetup.new()
        XCTAssertEqual(setup.addPeer(name: "  ")?.name, "Device")
        XCTAssertEqual(setup.addPeer(name: "")?.name, "Device 2")
    }

    func testTheReadyDevicesConfig() throws {
        var setup = WireGuardSetup.new()
        setup.prepareReady()
        let ready = try XCTUnwrap(setup.ready)
        XCTAssertEqual(WireGuardSetup.publicKey(of: ready.privateKey), ready.publicKey)
        let config = setup.clientConfig(for: ready)
        XCTAssertEqual(config, """
            [Interface]
            PrivateKey = \(ready.privateKey.base64EncodedString())
            Address = 10.7.0.2/32
            DNS = 10.7.0.1
            MTU = 1420

            [Peer]
            PublicKey = \(setup.serverPublicKey.base64EncodedString())
            Endpoint = 172.20.10.1:51820
            AllowedIPs = 0.0.0.0/0, ::/0
            PersistentKeepalive = 25

            """)
    }

    func testAnIPv6EndpointIsInBrackets() throws {
        var setup = WireGuardSetup.new()
        setup.prepareReady()
        let ready = try XCTUnwrap(setup.ready)
        XCTAssertTrue(setup.clientConfig(for: ready, host: "2607:fb91::1").contains("\nEndpoint = [2607:fb91::1]:51820\n"))
        XCTAssertTrue(setup.clientConfig(for: ready, host: "172.20.10.1").contains("\nEndpoint = 172.20.10.1:51820\n"))
    }

    /// The QR code holds a config that names the iPhone without the fallback comment, so it stays as
    /// dense as one with an address; the file keeps the comment for a Linux laptop or a router (#65).
    func testTheQRCodeLeavesTheFallbackCommentOut() throws {
        var setup = WireGuardSetup.new()
        setup.prepareReady()
        let ready = try XCTUnwrap(setup.ready)
        let file = setup.clientConfig(for: ready, host: "tether-0078.local", fallback: "2607:fb91:88a2:e822::a")
        XCTAssertTrue(file.contains("\n# Where .local names don't work: Endpoint = [2607:fb91:88a2:e822::a]:51820\nEndpoint = tether-0078.local:51820\n"))
        let qr = WireGuardSetup.qrText(file)
        XCTAssertEqual(qr, setup.clientConfig(for: ready, host: "tether-0078.local"), "the same config, less the comment")
        XCTAssertLessThanOrEqual(qr.utf8.count, setup.clientConfig(for: ready, host: "172.20.10.1").utf8.count + 8,
                                 "no denser than a code with 172.20.10.1")
        let plain = setup.clientConfig(for: ready, host: "2607:fb91::1")
        XCTAssertEqual(WireGuardSetup.qrText(plain), plain, "nothing to leave out")
    }

    func testAKeyThatIsNotAKeyHasNoPublicKey() {
        XCTAssertEqual(WireGuardSetup.publicKey(of: Data([1, 2, 3])), Data())
        XCTAssertEqual(WireGuardSetup.publicKey(of: Data()), Data())
    }

    func testADefaultNameSkipsOneAlreadyTaken() {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "Device")
        _ = setup.addPeer(name: "Device 2")
        _ = setup.addPeer(name: "Device 4")
        XCTAssertEqual(setup.addPeer(name: "")?.name, "Device 3")
        XCTAssertEqual(setup.addPeer(name: "")?.name, "Device 5")
    }

    func testRenamingKeepsAnythingButABlankName() throws {
        var setup = WireGuardSetup.new()
        let peer = try XCTUnwrap(setup.addPeer(name: ""))
        setup.renamePeer(peer.id, to: "  Kitchen iPad ")
        XCTAssertEqual(setup.peers[0].name, "Kitchen iPad")
        setup.renamePeer(peer.id, to: "   ")
        XCTAssertEqual(setup.peers[0].name, "Kitchen iPad", "a blank name leaves the old one")
        setup.renamePeer(peer.id, to: String(repeating: "x", count: 100))
        XCTAssertEqual(setup.peers[0].name.count, 40)
    }

    // MARK: the ready device behind the QR code on the main screen

    func testTheReadyDeviceIsLetInButNotListed() throws {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "iPad")
        setup.prepareReady()
        let ready = try XCTUnwrap(setup.ready)
        XCTAssertEqual(ready.address, "10.7.0.3", "the next free address")
        XCTAssertEqual(setup.peers.map(\.name), ["iPad"], "nobody has used it yet")
        XCTAssertEqual(setup.serverPeers.map(\.address), ["10.7.0.2", "10.7.0.3"], "but whoever scans it can connect")
        let again = ready
        setup.prepareReady()
        XCTAssertEqual(setup.ready, again, "the same code until someone uses it")
    }

    func testUsingTheReadyDeviceListsItAndMakesANewOne() throws {
        var setup = WireGuardSetup.new()
        setup.prepareReady()
        let first = try XCTUnwrap(setup.ready)
        XCTAssertTrue(setup.claimReady(address: first.address, host: Hotspot.host))
        XCTAssertEqual(setup.peers.map(\.id), [first.id])
        XCTAssertEqual(setup.peers[0].name, "Device")
        let next = try XCTUnwrap(setup.ready)
        XCTAssertNotEqual(next.publicKey, first.publicKey)
        XCTAssertEqual(next.address, "10.7.0.3")
        XCTAssertTrue(setup.claimReady(address: next.address, host: Hotspot.host))
        XCTAssertEqual(setup.peers.map(\.name), ["Device", "Device 2"])
    }

    func testOnlyTheReadyDevicesAddressClaimsIt() {
        var setup = WireGuardSetup.new()
        setup.prepareReady()
        let ready = setup.ready
        XCTAssertFalse(setup.claimReady(address: "10.7.0.9", host: Hotspot.host))
        XCTAssertEqual(setup.ready, ready)
        XCTAssertTrue(setup.peers.isEmpty)
    }

    /// A device keeps where its config points, saved with it (#65).
    func testAClaimKeepsWhereTheConfigPoints() throws {
        var setup = WireGuardSetup.new()
        setup.prepareReady()
        let ready = try XCTUnwrap(setup.ready)
        XCTAssertNil(ready.host, "nobody has its config yet")
        XCTAssertTrue(setup.claimReady(address: ready.address, host: "2001:db8::1"))
        XCTAssertEqual(setup.peers.map(\.host), ["2001:db8::1"])
        XCTAssertNil(setup.ready?.host)
        XCTAssertEqual(try JSONDecoder().decode(WireGuardSetup.self, from: JSONEncoder().encode(setup)), setup)
    }

    /// Devices saved before Tether kept where their configs point have none, which isn't a reason to add them again.
    func testASetupSavedWithoutHostsStillLoads() throws {
        let setup = try JSONDecoder().decode(WireGuardSetup.self, from: oldSetup().data)
        XCTAssertEqual(setup.peers.map(\.name), ["iPad", "Mac"])
        XCTAssertEqual(setup.peers.map(\.host), [nil, nil])
        XCTAssertNil(setup.ready?.host)
    }

    /// Only a change is saved, since every sample of who is connected asks.
    func testPointingDevicesSavesOnlyAChange() throws {
        let secrets = FlakySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        let peer = try XCTUnwrap(devices.connectReady())
        let saves = secrets.saves
        XCTAssertFalse(devices.point([peer.address], at: Hotspot.host), "it points there already")
        XCTAssertTrue(devices.point([peer.address], at: "2001:db8::1"))
        XCTAssertTrue(devices.point([peer.address], at: Hotspot.host, overWiFi: true), "a Wi-Fi with the hotspot's address")
        XCTAssertEqual(devices.setup.peers[0].onHotspot, "2001:db8::1")
        XCTAssertTrue(devices.point([peer.address], at: Hotspot.host), "the same address, now on the hotspot")
        XCTAssertEqual(devices.setup.peers[0].onHotspot, Hotspot.host)
        XCTAssertFalse(devices.point(["10.7.0.9"], at: "2001:db8::2"), "no device there")
        XCTAssertEqual(secrets.saves, saves + 3, "only the three changes")
        XCTAssertTrue(devices.point([peer.address], at: "2001:db8::2"))
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.peers.map(\.host), ["2001:db8::2"], "saved")
        secrets.savesFail = true
        XCTAssertFalse(devices.point([peer.address], at: "2001:db8::3"))
        XCTAssertEqual(devices.setup.peers.map(\.host), ["2001:db8::2"], "not saved, not changed")
    }

    func testAFullSubnetHasNoReadyDevice() {
        var setup = WireGuardSetup.new()
        for i in 0..<253 { _ = setup.addPeer(name: "d\(i)") }
        setup.prepareReady()
        XCTAssertNil(setup.ready)
        XCTAssertFalse(setup.claimReady(address: "10.7.0.2", host: Hotspot.host))
    }

    func testTheStorePreparesAReadyDeviceForAnOlderSetup() throws {
        let secrets = InMemorySecrets()
        var old = WireGuardSetup.new()
        _ = old.addPeer(name: "UTR")
        secrets.data = try JSONEncoder().encode(old) // saved before ready devices existed: no "ready" key
        XCTAssertFalse(String(decoding: try XCTUnwrap(secrets.data), as: UTF8.self).contains("\"ready\""))
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertEqual(devices.setup.peers.map(\.name), ["UTR"])
        let ready = try XCTUnwrap(devices.setup.ready)
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.ready, ready, "saved, so the QR code stays the same after a relaunch")
    }

    func testAClaimIsSaved() throws {
        let secrets = InMemorySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        let ready = try XCTUnwrap(devices.setup.ready)
        XCTAssertTrue(devices.claimReady(address: ready.address, host: Hotspot.host))
        let reloaded = WireGuardDevices(secrets: secrets).setup
        XCTAssertEqual(reloaded.peers.map(\.id), [ready.id])
        XCTAssertNotNil(reloaded.ready)
    }

    func testAClaimThatCantBeSavedChangesNothing() throws {
        let secrets = FlakySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        let ready = try XCTUnwrap(devices.setup.ready)
        secrets.savesFail = true
        XCTAssertFalse(devices.claimReady(address: ready.address, host: Hotspot.host))
        XCTAssertEqual(devices.setup.ready, ready)
        XCTAssertTrue(devices.setup.peers.isEmpty)
    }

    /// A new config for a listed device (M1): the code's key and address take its place in the list,
    /// with its id, name, limit and pause, and the old key is gone in the same save.
    func testAClaimCanGiveADeviceANewConfig() throws {
        let secrets = InMemorySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        let pc = try XCTUnwrap(devices.connectReady())
        devices.rename(pc.id, to: "Windows PC")
        let ipad = try XCTUnwrap(devices.connectReady())
        XCTAssertTrue(devices.limit(pc.id, 5_000_000_000))
        XCTAssertTrue(devices.pause(pc.id, .byYou))
        let ready = try XCTUnwrap(devices.setup.ready)
        XCTAssertTrue(devices.claimReady(address: ready.address, host: "172.20.10.1", replacing: pc.id))
        let reloaded = WireGuardDevices(secrets: secrets).setup
        XCTAssertEqual(reloaded.peers.map(\.id), [pc.id, ipad.id], "in its place, no new device")
        let peer = try XCTUnwrap(reloaded.peers.first)
        XCTAssertEqual(peer.name, "Windows PC")
        XCTAssertEqual(peer.limit, 5_000_000_000)
        XCTAssertEqual(peer.paused, .byYou)
        XCTAssertEqual(peer.publicKey, ready.publicKey)
        XCTAssertEqual(peer.address, ready.address)
        XCTAssertEqual(peer.host, "172.20.10.1")
        XCTAssertFalse(reloaded.serverPeers.contains { $0.publicKey == pc.publicKey }, "the old key")
        XCTAssertNotNil(reloaded.ready, "a new code for the next one")
        XCTAssertNotEqual(reloaded.ready?.address, pc.address,
                          "not at the old config's address, where the server still carries what it counted")
    }

    /// A device removed while its new config waited isn't there to replace, and the code must not
    /// become a new device: a guest whose time was up would stay for good (#525).
    func testAClaimForARemovedDeviceClaimsNothing() throws {
        let devices = WireGuardDevices(secrets: InMemorySecrets())
        let pc = try XCTUnwrap(devices.connectReady())
        XCTAssertTrue(devices.remove(pc.id))
        let ready = try XCTUnwrap(devices.setup.ready)
        XCTAssertFalse(devices.claimReady(address: ready.address, host: Hotspot.host, replacing: pc.id))
        XCTAssertEqual(devices.setup.peers, [])
    }

    func testANewConfigThatCantBeSavedChangesNothing() throws {
        let secrets = FlakySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        let pc = try XCTUnwrap(devices.connectReady())
        let before = devices.setup
        let ready = try XCTUnwrap(before.ready)
        secrets.savesFail = true
        XCTAssertFalse(devices.claimReady(address: ready.address, host: Hotspot.host, replacing: pc.id))
        XCTAssertEqual(devices.setup, before)
        XCTAssertEqual(devices.setup.peers.first?.publicKey, pc.publicKey, "the old config still works")
    }

    func testReplacingTheReadyDeviceSavesANewKey() throws {
        let secrets = InMemorySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        let old = try XCTUnwrap(devices.setup.ready)
        XCTAssertTrue(devices.replaceReady())
        let new = try XCTUnwrap(devices.setup.ready)
        XCTAssertNotEqual(new.publicKey, old.publicKey)
        XCTAssertNotEqual(new.privateKey, old.privateKey)
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.ready, new, "saved")
    }

    /// The old code is gone even when the new one can't be saved, until a later try saves one.
    func testAReplacementThatCantBeSavedLeavesNoReadyDevice() throws {
        let secrets = FlakySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        let old = try XCTUnwrap(devices.setup.ready)
        secrets.savesFail = true
        XCTAssertFalse(devices.replaceReady())
        XCTAssertNil(devices.setup.ready)
        XCTAssertNotNil(devices.readyError)
        XCTAssertTrue(devices.setup.serverPeers.isEmpty)
        secrets.savesFail = false
        XCTAssertTrue(devices.prepareReady())
        let new = try XCTUnwrap(devices.setup.ready)
        XCTAssertNotEqual(new.publicKey, old.publicKey)
        XCTAssertNil(devices.readyError)
    }

    func testNothingIsReplacedBeforeTheSetupIsLoaded() {
        let secrets = FlakySecrets()
        secrets.failing = true
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertFalse(devices.replaceReady())
        XCTAssertEqual(secrets.saves, 0)
    }

    // MARK: private keys: only the ready device keeps one, for its QR code

    func testAClaimedDeviceKeepsNoPrivateKey() throws {
        var setup = WireGuardSetup.new()
        setup.prepareReady()
        let ready = try XCTUnwrap(setup.ready)
        XCTAssertTrue(setup.claimReady(address: ready.address, host: Hotspot.host))
        let saved = try savedJSON(JSONEncoder().encode(setup))
        XCTAssertEqual(saved.peers[0]["privateKey"] as? String, "", "the device has its own copy, and the server only needs the public key")
        XCTAssertEqual(setup.peers[0].publicKey, ready.publicKey)
        XCTAssertEqual(setup.peers[0].address, ready.address)
        XCTAssertNotNil(saved.ready?["privateKey"], "the next QR code needs one")
    }

    func testAnAddedDeviceKeepsNoPrivateKey() throws {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "iPad")
        XCTAssertEqual(try savedJSON(JSONEncoder().encode(setup)).peers[0]["privateKey"] as? String, "")
    }

    /// Versions before this one kept every device's private key. Loading drops them and saves that.
    func testAnOlderSetupLosesItsDevicesPrivateKeysOnLoad() throws {
        let secrets = InMemorySecrets()
        let old = try oldSetup()
        secrets.data = old.data
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertTrue(devices.loaded)
        XCTAssertEqual(devices.setup.peers.map(\.name), ["iPad", "Mac"])
        XCTAssertEqual(devices.setup.serverPeers.map(\.publicKey), old.serverPeerKeys, "the server lets in the same devices")
        XCTAssertEqual(devices.setup.ready?.privateKey, old.readyKey, "the same QR code")
        let saved = try savedJSON(XCTUnwrap(secrets.data))
        XCTAssertEqual(saved.peers.count, 2)
        XCTAssertTrue(saved.peers.allSatisfy { $0["privateKey"] as? String == "" }, "saved without them")
        XCTAssertEqual(saved.ready?["privateKey"] as? String, old.readyKey.base64EncodedString())
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup, devices.setup, "the migrated setup loads again")
    }

    /// The old setup stays in the Keychain until a save works, and nothing is lost meanwhile.
    func testAnOlderSetupThatCantBeSavedLosesNothing() throws {
        let secrets = FlakySecrets()
        let old = try oldSetup()
        secrets.data = old.data
        secrets.savesFail = true
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertTrue(devices.loaded, "the devices still connect")
        XCTAssertEqual(secrets.data, old.data, "the old setup stays")
        XCTAssertEqual(devices.setup.serverPeers.map(\.publicKey), old.serverPeerKeys)
        XCTAssertEqual(devices.setup.ready?.privateKey, old.readyKey)
        secrets.savesFail = false
        XCTAssertTrue(devices.rename(devices.setup.peers[0].id, to: "Kitchen iPad"))
        let saved = try savedJSON(XCTUnwrap(secrets.data))
        XCTAssertTrue(saved.peers.allSatisfy { $0["privateKey"] as? String == "" }, "the next save drops them")
        XCTAssertEqual(saved.ready?["privateKey"] as? String, old.readyKey.base64EncodedString())
    }

    /// An older release installed over this one still reads the setup: it needs a private key on
    /// every device, and only uses the ready device's.
    func testAnOlderVersionStillReadsTheSetup() throws {
        var setup = WireGuardSetup.new()
        setup.prepareReady()
        let claimed = try XCTUnwrap(setup.ready)
        XCTAssertTrue(setup.claimReady(address: claimed.address, host: Hotspot.host))
        let ready = try XCTUnwrap(setup.ready)
        setup.peers[0].expires = Date(timeIntervalSince1970: 1_800_000_000)
        setup.expiredGuests = [.init(id: UUID(), publicKey: Data([1]))]
        let old = try JSONDecoder().decode(OldWireGuardSetup.self, from: JSONEncoder().encode(setup))
        XCTAssertEqual(old.serverPrivateKey, setup.serverPrivateKey)
        XCTAssertEqual(old.peers.map(\.id), [claimed.id])
        XCTAssertEqual(old.peers[0].privateKey, Data())
        XCTAssertEqual(old.peers[0].publicKey, claimed.publicKey)
        XCTAssertEqual(old.peers[0].address, claimed.address)
        XCTAssertEqual(old.ready?.id, ready.id)
        XCTAssertEqual(old.ready?.privateKey, ready.privateKey, "its QR code still works")
        XCTAssertEqual(old.ready?.publicKey, ready.publicKey)
    }

    /// The setup as versions before this one decoded it.
    private struct OldWireGuardSetup: Decodable {
        struct Peer: Decodable {
            var id: UUID
            var name: String
            var privateKey: Data
            var publicKey: Data
            var address: String
        }
        var serverPrivateKey: Data
        var peers: [Peer]
        var ready: Peer?
    }

    /// Dropped keys are saved empty, which isn't an old key to drop again.
    func testASetupWithoutOldKeysIsntSavedOnLoad() throws {
        let secrets = FlakySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertNotNil(devices.connectReady())
        let saves = secrets.saves
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup, devices.setup)
        XCTAssertEqual(secrets.saves, saves)
    }

    /// A setup as versions before this one saved it: every device with its private key.
    private func oldSetup() throws -> (data: Data, serverPeerKeys: [Data], readyKey: Data) {
        let keys = (0..<3).map { _ in Curve25519.KeyAgreement.PrivateKey() }
        func device(_ i: Int, _ name: String) -> [String: Any] {
            ["id": UUID().uuidString, "name": name, "address": "10.7.0.\(i + 2)",
             "privateKey": keys[i].rawRepresentation.base64EncodedString(),
             "publicKey": keys[i].publicKey.rawRepresentation.base64EncodedString()]
        }
        let json: [String: Any] = [
            "serverPrivateKey": Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString(),
            "peers": [device(0, "iPad"), device(1, "Mac")],
            "ready": device(2, ""),
        ]
        return (try JSONSerialization.data(withJSONObject: json), keys.map(\.publicKey.rawRepresentation), keys[2].rawRepresentation)
    }

    /// The saved JSON of the listed devices and of the ready one.
    private func savedJSON(_ data: Data) throws -> (peers: [[String: Any]], ready: [String: Any]?) {
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (try XCTUnwrap(json["peers"] as? [[String: Any]]), json["ready"] as? [String: Any])
    }

    func testAnUnreadableSetupHasAReasonToShow() {
        XCTAssertEqual("\(WireGuardDevices.Unreadable())", "the saved WireGuard setup can't be read")
    }

    func testTheConfigFileNameIsSafe() {
        XCTAssertEqual(WireGuardSetup.fileName(for: "Viktor's iPad"), "Tether-Viktorsi.conf")
        XCTAssertEqual(WireGuardSetup.fileName(for: "///"), "Tether.conf")
        XCTAssertEqual(WireGuardSetup.fileName(for: ""), "Tether.conf")
        // At most 15 characters, the longest tunnel name wg-quick and WireGuard for Android take.
        XCTAssertEqual(WireGuardSetup.fileName(for: "Device 9"), "Tether-Device-9.conf")
        XCTAssertEqual(WireGuardSetup.fileName(for: "Device 10"), "Tether-Device10.conf")
        XCTAssertEqual(WireGuardSetup.fileName(for: "Device 100"), "Tether-Devic100.conf")
        XCTAssertEqual(WireGuardSetup.fileName(for: "Device 101"), "Tether-Devic101.conf")
        XCTAssertEqual(WireGuardSetup.fileName(for: "Viktor's MacBook Pro"), "Tether-ViktorsM.conf")
        XCTAssertEqual(WireGuardSetup.fileName(for: "Айпад 2"), "Tether-2.conf", "wg-quick takes ASCII only")
    }

    func testItSurvivesARoundTrip() throws {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "iPad")
        setup.prepareReady()
        let data = try JSONEncoder().encode(setup)
        XCTAssertEqual(try JSONDecoder().decode(WireGuardSetup.self, from: data), setup)
    }

    func testASetupSavedWithRoutersAndKindsStillLoads() throws {
        var setup = WireGuardSetup.new()
        _ = setup.addPeer(name: "UTR")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(setup)) as? [String: Any])
        json["peers"] = try XCTUnwrap(json["peers"] as? [[String: Any]]).map {
            var p = $0
            p["kind"] = "router"
            p["isRouter"] = true
            return p
        }
        let old = try JSONDecoder().decode(WireGuardSetup.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old, setup, "the router switch and the kind of older versions are ignored, the server finds a router itself")
    }

    func testANameIsSaved() {
        let secrets = InMemorySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        let peer = devices.connectReady()!
        XCTAssertTrue(devices.rename(peer.id, to: "Kitchen iPad"))
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.peers.map(\.name), ["Kitchen iPad"])
    }

    func testANameThatCantBeSavedIsntChanged() {
        let secrets = FlakySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        let peer = devices.connectReady()!
        secrets.savesFail = true
        XCTAssertFalse(devices.rename(peer.id, to: "Kitchen iPad"))
        XCTAssertEqual(devices.setup.peers[0].name, "Device", "not shown, since it wouldn't be there after a relaunch")
    }

    func testTheStoreCreatesASetupOnceAndKeepsIt() {
        let secrets = InMemorySecrets()
        let first = WireGuardDevices(secrets: secrets)
        _ = first.connectReady()
        let second = WireGuardDevices(secrets: secrets)
        XCTAssertEqual(second.setup, first.setup)
        XCTAssertEqual(second.setup.peers.map(\.name), ["Device"])
        second.remove(second.setup.peers[0].id)
        XCTAssertTrue(WireGuardDevices(secrets: secrets).setup.peers.isEmpty)
    }

    func testAKeychainErrorNeverReplacesTheSavedKey() throws {
        let secrets = FlakySecrets()
        let saved = WireGuardDevices(secrets: secrets).setup
        secrets.failing = true
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertFalse(devices.loaded)
        XCTAssertNil(devices.connectReady(), "no device can connect before the setup is read")
        XCTAssertEqual(secrets.saves, 1, "nothing saved over the real setup")
        secrets.failing = false
        devices.load()
        XCTAssertTrue(devices.loaded)
        XCTAssertEqual(devices.setup.serverPrivateKey, saved.serverPrivateKey)
        XCTAssertNotNil(devices.connectReady())
    }

    func testASetupThatDoesntDecodeIsKeptUntilReset() {
        let secrets = InMemorySecrets()
        secrets.data = Data("from a newer version".utf8)
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertTrue(devices.needsReset)
        XCTAssertNil(devices.connectReady())
        XCTAssertEqual(secrets.data, Data("from a newer version".utf8), "not overwritten")
        devices.reset()
        XCTAssertTrue(devices.loaded)
        XCTAssertNotNil(devices.connectReady())
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup, devices.setup)
    }

    func testResetThatCantBeSavedLeavesTheSetupUnloadedUntilItCanBe() {
        let secrets = FlakySecrets()
        secrets.data = Data("from a newer version".utf8)
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertTrue(devices.needsReset)
        secrets.savesFail = true
        devices.reset()
        XCTAssertFalse(devices.loaded)
        XCTAssertFalse(devices.needsReset, "the failure is the Keychain's now, not the setup's")
        XCTAssertTrue(devices.loadError is WireGuardDevices.Unsaved)
        XCTAssertNil(devices.setup.ready, "no QR code for keys that aren't saved")
        XCTAssertNil(devices.connectReady())
        secrets.savesFail = false
        devices.reset()
        XCTAssertTrue(devices.loaded)
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.ready, devices.setup.ready)
    }

    /// A device that scanned a code that was never saved could never connect: the next launch makes another.
    func testANewSetupThatCantBeSavedHasNoQRCode() throws {
        let secrets = FlakySecrets()
        secrets.savesFail = true
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertFalse(devices.loaded)
        XCTAssertFalse(devices.needsReset)
        XCTAssertTrue(devices.loadError is WireGuardDevices.Unsaved, "its own reason, not a Keychain that can't be read")
        XCTAssertNil(devices.setup.ready)
        secrets.savesFail = false
        devices.load()
        XCTAssertTrue(devices.loaded)
        let ready = try XCTUnwrap(devices.setup.ready)
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.ready, ready, "saved")
    }

    func testAnUnsavedSetupSaysWhy() {
        XCTAssertEqual("\(WireGuardDevices.Unsaved(reason: KeychainSecrets.Failure(status: -34018)))",
                       "the new WireGuard keys can't be saved: Keychain error -34018")
    }

    func testAnOlderSetupWhoseReadyDeviceCantBeSavedKeepsItsDevicesButHasNoQRCode() throws {
        let secrets = FlakySecrets()
        var old = WireGuardSetup.new()
        _ = old.addPeer(name: "UTR")
        secrets.data = try JSONEncoder().encode(old) // no ready device
        secrets.savesFail = true
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertTrue(devices.loaded, "the devices it has still connect")
        XCTAssertEqual(devices.setup.peers.map(\.name), ["UTR"])
        XCTAssertNil(devices.setup.ready)
        XCTAssertNotNil(devices.readyError)
        XCTAssertFalse(devices.prepareReady(), "still can't be saved")
        XCTAssertNil(devices.setup.ready)
        secrets.savesFail = false
        XCTAssertTrue(devices.prepareReady())
        let ready = try XCTUnwrap(devices.setup.ready)
        XCTAssertNil(devices.readyError)
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.ready, ready, "saved")
        XCTAssertFalse(devices.prepareReady(), "there's one already")
    }

    /// With all 253 addresses taken there's no ready device, and removing one makes room for it.
    func testARemovalOnAFullSubnetMakesRoomForTheQRCode() throws {
        let secrets = InMemorySecrets()
        var full = WireGuardSetup.new()
        for i in 0..<253 { _ = full.addPeer(name: "d\(i)") }
        secrets.data = try JSONEncoder().encode(full)
        let devices = WireGuardDevices(secrets: secrets)
        XCTAssertNil(devices.setup.ready)
        XCTAssertNil(devices.readyError, "full isn't a failure")
        XCTAssertFalse(devices.prepareReady())
        devices.remove(devices.setup.peers[0].id)
        XCTAssertTrue(devices.prepareReady())
        XCTAssertEqual(devices.setup.ready?.address, "10.7.0.2")
    }

    func testNothingIsRemovedBeforeTheSetupIsLoaded() {
        let secrets = FlakySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        let peer = devices.connectReady()!
        secrets.failing = true
        let locked = WireGuardDevices(secrets: secrets)
        XCTAssertFalse(locked.remove(peer.id))
        secrets.failing = false
        XCTAssertEqual(WireGuardDevices(secrets: secrets).setup.peers.map(\.id), [peer.id], "still saved")
    }

    /// It would come back with the next launch, so it stays now too, like a rename that can't be saved.
    func testARemovalThatCantBeSavedKeepsTheDevice() {
        let secrets = FlakySecrets()
        let devices = WireGuardDevices(secrets: secrets)
        let peer = devices.connectReady()!
        secrets.savesFail = true
        XCTAssertFalse(devices.remove(peer.id))
        XCTAssertEqual(devices.setup.peers.map(\.id), [peer.id])
    }
}

/// Uses a Keychain item of its own, so the app's real setup is never touched. Where the Mac's
/// Keychain refuses a process without entitlements, the tests skip with the status.
final class KeychainSecretsTests: XCTestCase {
    private var service = ""
    private var secrets: KeychainSecrets!

    override func setUpWithError() throws {
        service = "tether.wireguard.tests.\(UUID().uuidString)"
        secrets = KeychainSecrets(service: service)
        // Reading can work where saving can't: a CI runner can be a background service with no
        // unlocked login keychain, and saving there fails with errSecInteractionNotAllowed
        // (-25308). So try both once, and skip where this Keychain isn't usable.
        do {
            _ = try secrets.load()
            try secrets.save(Data("probe".utf8))
            SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as CFDictionary)
        } catch let failure as KeychainSecrets.Failure {
            throw XCTSkip("the Keychain refuses this process: \(failure)")
        }
    }

    override func tearDown() {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                       kSecAttrService as String: service] as CFDictionary)
    }

    func testNothingSavedLoadsAsNil() throws {
        XCTAssertNil(try secrets.load())
    }

    func testWhatWasSavedComesBack() throws {
        try secrets.save(Data("setup".utf8))
        XCTAssertEqual(try secrets.load(), Data("setup".utf8))
        XCTAssertEqual(try KeychainSecrets(service: service).load(), Data("setup".utf8), "a new instance sees the same item")
    }

    func testSavingAgainReplacesTheItem() throws {
        try secrets.save(Data("first".utf8))
        try secrets.save(Data("second".utf8))
        XCTAssertEqual(try secrets.load(), Data("second".utf8))
    }

    func testAnotherServiceDoesNotSeeTheItem() throws {
        try secrets.save(Data("setup".utf8))
        XCTAssertNil(try KeychainSecrets(service: service + ".other").load())
    }

    func testAFailureCarriesTheKeychainStatus() {
        XCTAssertEqual(KeychainSecrets.Failure(status: -25308).description, "Keychain error -25308")
    }

    func testTheStoreKeepsItsSetupInTheKeychain() throws {
        let first = WireGuardDevices(secrets: secrets)
        try XCTSkipUnless(first.loaded, "the Keychain refuses this process")
        _ = first.connectReady()
        let second = WireGuardDevices(secrets: KeychainSecrets(service: service))
        XCTAssertEqual(second.setup, first.setup)
        XCTAssertEqual(second.setup.peers.map(\.name), ["Device"])
    }
}

final class TrafficTotalsTests: XCTestCase {
    func testCarriedTotalsNeverGoBackwards() {
        var carried = CarriedTotals()
        let run1 = TrafficTotals(bytesUp: 10, bytesDown: 100)
        XCTAssertEqual(carried.apply(to: run1), run1)
        carried.absorb(run1) // the server restarts and its counters start again from zero
        XCTAssertEqual(carried.apply(to: TrafficTotals(bytesUp: 1, bytesDown: 5)), TrafficTotals(bytesUp: 11, bytesDown: 105))
        XCTAssertEqual(carried.apply(to: TrafficTotals()), run1, "a stopped server still counts what came before")
    }

    func testEachDeviceCarriesItsOwnCountsAcrossRestarts() {
        var carried = CarriedDevices()
        let ipad = PeerStats(traffic: TrafficTotals(bytesUp: 10, bytesDown: 100), connected: true)
        let mac = PeerStats(traffic: TrafficTotals(bytesUp: 1, bytesDown: 2))
        carried.absorb(["10.7.0.2": ipad, "10.7.0.3": mac]) // the server restarts
        let now = carried.apply(to: ["10.7.0.2": PeerStats(traffic: TrafficTotals(bytesUp: 5, bytesDown: 5), connected: true)])
        XCTAssertEqual(now["10.7.0.2"], PeerStats(traffic: TrafficTotals(bytesUp: 15, bytesDown: 105), connected: true))
        XCTAssertEqual(now["10.7.0.3"], mac, "a device the new run hasn't seen yet keeps what it used")
        XCTAssertEqual(now["10.7.0.3"]?.connected, false)
    }

    func testADeviceThatLeavesDropsWhatItCarried() {
        var carried = CarriedDevices()
        carried.absorb(["10.7.0.2": PeerStats(traffic: TrafficTotals(bytesUp: 10, bytesDown: 100))])
        carried.keep(only: [])
        XCTAssertEqual(carried.apply(to: [:]), [:], "a device given its address later starts from zero, as on the server")
    }
}

final class FlakySecrets: SecretStore {
    var failing = false
    var savesFail = false
    /// That many more saves work, then every one fails.
    var savesLeft: Int?
    /// That many more saves fail, then they work again.
    var nextSavesFail = 0
    var saves = 0
    /// Every save asked for, a failed one too.
    var tries = 0
    var data: Data?
    /// Runs at each save, for what happens while the Keychain writes.
    var whileSaving: () -> Void = {}
    struct Locked: Error {}
    struct Full: Error {}
    /// What a failing save throws.
    var saveError: Error = Locked()
    func load() throws -> Data? {
        if failing { throw Locked() }
        return data
    }
    func save(_ data: Data) throws {
        tries += 1
        if nextSavesFail > 0 {
            nextSavesFail -= 1
            throw saveError
        }
        if savesFail || savesLeft == 0 { throw saveError }
        if let left = savesLeft { savesLeft = left - 1 }
        whileSaving()
        saves += 1
        self.data = data
    }
}

extension WireGuardDevices {
    /// What a device scanning the QR code does: it connects with the ready device, which is claimed.
    func connectReady() -> WireGuardSetup.Peer? {
        guard let ready = setup.ready, claimReady(address: ready.address, host: Hotspot.host) else { return nil }
        return setup.peers.last
    }
}
