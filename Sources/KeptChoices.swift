import Foundation

/// A copy of three choices in the Keychain, next to the keys: local networks, Only share through a
/// VPN and anonymous stats. Installing Tether again can drop its settings while the Keychain keeps the
/// devices, and without the copy the defaults open what was closed: the devices reach the local
/// networks, get through without a VPN, and stats go out. UserDefaults stays where they're read and
/// set. Only what's missing there is put back, and while the Keychain can't be read, a missing choice
/// counts as closed. Foundation only, so `swift test` covers it.
final class KeptChoices {
    /// The Keychain service of the copy, apart from the setup's.
    static let service = "tether.choices"

    /// Nil is never chosen, which isn't the same as off.
    struct Choices: Codable, Equatable {
        var localNetworks: Bool?
        var onlyThroughVPN: Bool?
        var stats: Bool?
    }

    private let defaults: UserDefaults
    private let store: SecretStore
    private let log: (String) -> Void
    /// The copy as the Keychain has it.
    private var kept = Choices()
    /// The copy was read, or there is none, so what's missing in the settings was never chosen.
    private var known = false
    /// The last read or save failed, so it's logged once, not each round.
    private var failing = false

    init(defaults: UserDefaults, store: SecretStore, log: @escaping (String) -> Void = { _ in }) {
        self.defaults = defaults
        self.store = store
        self.log = log
    }

    /// Puts back what the settings miss, once: before anything reads one, or when the Keychain
    /// unlocks. What's there stays, so an old copy never undoes a change or a restored backup.
    private func restore() {
        guard !known else { return }
        let saved: Data?
        do { saved = try store.load() } catch {
            if !failing { log("settings: the choices kept in the Keychain can't be read yet: \(error)") }
            failing = true
            return
        }
        known = true
        failing = false
        guard let saved else { return }
        do { kept = try JSONDecoder().decode(Choices.self, from: saved) } catch {
            log("settings: the choices kept in the Keychain don't decode, so none is put back")
            return
        }
        var restored = false
        for (key, choice) in [(LocalNetworks.key, kept.localNetworks), (HotspotSession.onlyThroughVPNKey, kept.onlyThroughVPN), (Stats.onKey, kept.stats)] {
            guard let choice, defaults.object(forKey: key) == nil else { continue }
            defaults.set(choice, forKey: key)
            restored = true
        }
        if restored { log("settings: put back from the Keychain what this install didn't have") }
    }

    /// Copies the choices when one changed: at launch, when one is set, and each watcher round, for a
    /// restored backup and a copy that couldn't be saved. Never before the copy was read.
    func keep() {
        restore()
        guard known else { return }
        let now = Choices(localNetworks: saved(LocalNetworks.key) ?? kept.localNetworks,
                          onlyThroughVPN: saved(HotspotSession.onlyThroughVPNKey) ?? kept.onlyThroughVPN,
                          stats: saved(Stats.onKey) ?? kept.stats)
        guard now != kept else { return }
        do {
            try store.save(JSONEncoder().encode(now))
            kept = now
            failing = false
        } catch {
            if !failing { log("settings: the choices couldn't be copied to the Keychain: \(error)") }
            failing = true
        }
    }

    private func saved(_ key: String) -> Bool? { defaults.object(forKey: key) as? Bool }

    /// Only share through a VPN. On while it's missing and the copy can't be read, so no device gets
    /// through against a choice that was lost.
    var onlyThroughVPN: Bool {
        restore()
        return saved(HotspotSession.onlyThroughVPNKey) ?? !known
    }

    /// Whether the settings say if stats are on, a missing choice being on. Until then nothing is
    /// collected or sent, see `StatsCenter.waiting`.
    var statsKnown: Bool {
        restore()
        return known || saved(Stats.onKey) != nil
    }

    /// `LocalNetworks.settle`, which would open them on an install that lost the choice, so only once
    /// the copy was read. Until then they're blocked.
    func settleLocalNetworks(introduced: Bool, savedSetup: () throws -> Data?) {
        restore()
        guard known else { return }
        LocalNetworks.settle(in: defaults, introduced: introduced, savedSetup: savedSetup)
    }
}
