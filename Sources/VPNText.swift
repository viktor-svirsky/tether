import Foundation

/// What Settings and the main screen say about Only share through a VPN. Foundation only, so `swift
/// test` covers it.
enum VPNText {
    /// Settings > VPN > Now. With the switch on and no VPN, the effect too (M8), in the Live
    /// Activity's words.
    static func now(vpn: Bool, onlyFamily: Interfaces.Family?, onlyThroughVPN: Bool) -> String {
        if vpn { return String(localized: "Through a VPN", bundle: Copy.bundle) }
        guard let family = onlyFamily?.rawValue else {
            return onlyThroughVPN ? String(localized: "No VPN, devices kept out", bundle: Copy.bundle) : String(localized: "No VPN", bundle: Copy.bundle)
        }
        return onlyThroughVPN ? String(localized: "VPN for \(family) only, devices kept out", bundle: Copy.bundle) : String(localized: "VPN for \(family) only", bundle: Copy.bundle)
    }

    /// The status card's line under "Devices kept out" (H1).
    static func keptOutLine(onlyFamily: Interfaces.Family?) -> String {
        onlyFamily.map { String(localized: "Your VPN carries only \($0.rawValue)", bundle: Copy.bundle) } ?? String(localized: "No VPN is on", bundle: Copy.bundle)
    }

    /// A kept-out device's row and the proxy's (H1): "Kept out, no VPN", or the VPN that carries one family.
    static func keptOutRow(onlyFamily: Interfaces.Family?) -> String {
        onlyFamily.map { String(localized: "Kept out, VPN for \($0.rawValue) only", bundle: Copy.bundle) } ?? String(localized: "Kept out, no VPN", bundle: Copy.bundle)
    }

    /// Under "Kept out" on a device's screen and the proxy's, in the status card's words.
    static func keptOutDetail(onlyFamily: Interfaces.Family?) -> String {
        guard let family = onlyFamily else { return String(localized: "No VPN is on, so nothing gets through. It works again when a VPN is on.", bundle: Copy.bundle) }
        return String(localized: "Your VPN carries only \(family.rawValue), so nothing gets through. It works again when it carries \(family.other.rawValue) too.", bundle: Copy.bundle)
    }

    /// The status card's text under that line while the devices are kept out (H1).
    static func blocked(onlyFamily: Interfaces.Family?) -> String {
        guard let family = onlyFamily else {
            return String(localized: "No device gets through until a VPN is on. Turn your VPN on, or turn off Only share through a VPN in Settings.", bundle: Copy.bundle)
        }
        let other = family.other.rawValue
        return String(localized: "This iPhone's \(other) goes around it, so no device gets through. Turn on \(other) in your VPN, or turn off Only share through a VPN in Settings.", bundle: Copy.bundle)
    }
}
