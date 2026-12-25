import Foundation

// The rows Tether makes itself (#430): a summary of each sharing session, and one row a day it runs.
// `StatsRecorder` fills them. Ranges, small counts, yes or no, and fixed words only. Foundation only.

/// A sharing session, from the server's start until sharing stopped.
struct StatsSession: Codable, Equatable, Sendable {
    enum Length: String, Codable, CaseIterable, Sendable {
        case under5Minutes = "lt5m"
        case from5To30Minutes = "5-30m"
        case thirtyMinutesTo2Hours = "30m-2h"
        case from2To6Hours = "2-6h"
        case over6Hours = "gt6h"

        init(seconds: TimeInterval) {
            self = switch seconds {
            case ..<300: .under5Minutes
            case ..<1_800: .from5To30Minutes
            case ..<7_200: .thirtyMinutesTo2Hours
            case ..<21_600: .from2To6Hours
            default: .over6Hours
            }
        }
    }

    enum EndReason: String, Codable, CaseIterable, Sendable {
        case hotspotOff = "hotspot_off"
        case idle
        case lowBattery = "low_battery"
        case byYou = "by_you"
        case unplugged
        /// Found unfinished at the next launch: iOS ended Tether, or it was swiped away, or the iPhone restarted.
        case iosEnded = "ios_ended"
        /// WireGuard stopped with a problem, or a session found at launch from another version of Tether or iOS.
        case unknown
    }

    enum Devices: String, Codable, CaseIterable, Sendable {
        case none = "0"
        case one = "1"
        case two = "2"
        case threeToFive = "3-5"
        case sixOrMore = "6+"

        init(count: Int) {
            self = switch count {
            case ..<1: .none
            case 1: .one
            case 2: .two
            case ..<6: .threeToFive
            default: .sixOrMore
            }
        }
    }

    enum FailedShare: String, Codable, CaseIterable, Sendable {
        case none
        case under1 = "lt1"
        case from1To10 = "1-10"
        case over10 = "gt10"

        init(failed: UInt64, tried: UInt64) {
            guard failed > 0, tried > 0 else {
                self = .none
                return
            }
            let share = Double(failed) / Double(tried)
            self = share < 0.01 ? .under1 : share <= 0.1 ? .from1To10 : .over10
        }
    }

    /// The server's words for `DNSChoice`: never an address or a profile.
    enum DNS: String, Codable, CaseIterable, Sendable {
        case cloudflare
        case cloudflareMalware = "cloudflare_malware"
        case quad9
        case adGuard = "adguard"
        case controlD = "controld"
        case other

        init(_ choice: DNSChoice) {
            self = switch choice {
            case .cloudflare: .cloudflare
            case .cloudflareMalware: .cloudflareMalware
            case .quad9: .quad9
            case .adGuard: .adGuard
            case .controlD: .controlD
            case .other: .other
            }
        }
    }

    /// Both ways, in the decimal gigabytes `Format.bytes` shows.
    enum DataUsed: String, Codable, CaseIterable, Sendable {
        case under1GB = "lt1g"
        case from1To10GB = "1-10g"
        case from10To50GB = "10-50g"
        case over50GB = "gt50g"

        init(bytes: UInt64) {
            self = switch bytes {
            case ..<1_000_000_000: .under1GB
            case ..<10_000_000_000: .from1To10GB
            case ..<50_000_000_000: .from10To50GB
            default: .over50GB
            }
        }
    }

    /// The most a count can be, as the server checks.
    static let maxCount = 50

    var day: String
    var appVersion: String
    var iosMajor: Int
    var iphoneFamily: String
    var length: Length
    var endReason: EndReason
    var devicesPeak: Devices
    var drops: Int
    var dropsInCall: Int
    var dropsInBackground: Int
    var audioInterruptions: Int
    var keepaliveFailed: Bool
    var serverRestarts: Int
    /// Any message the server turned away, not only a handshake.
    var handshakesRejected: Bool
    var tcpFailedShare: FailedShare
    var udpSendFailed: Bool
    /// Data went through the proxy, not only a connection to it.
    var proxyUsed: Bool
    var ipv6Only: Bool
    var vpnRule: Bool
    var dns: DNS
    var data: DataUsed

    enum CodingKeys: String, CodingKey {
        case day, length, drops, dns, data
        case appVersion = "app_version"
        case iosMajor = "ios_major"
        case iphoneFamily = "iphone_family"
        case endReason = "end_reason"
        case devicesPeak = "devices_peak"
        case dropsInCall = "drops_in_call"
        case dropsInBackground = "drops_in_background"
        case audioInterruptions = "audio_interruptions"
        case keepaliveFailed = "keepalive_failed"
        case serverRestarts = "server_restarts"
        case handshakesRejected = "handshakes_rejected"
        case tcpFailedShare = "tcp_failed_share"
        case udpSendFailed = "udp_send_failed"
        case proxyUsed = "proxy_used"
        case ipv6Only = "ipv6_only"
        case vpnRule = "vpn_rule"
    }

    var isValid: Bool {
        let counts = 0...Self.maxCount
        return Stats.isDay(day) && StatsSource.valid(appVersion, iosMajor, iphoneFamily)
            && [drops, dropsInCall, dropsInBackground, audioInterruptions, serverRestarts].allSatisfy(counts.contains)
            && dropsInCall <= drops && dropsInBackground <= drops
    }
}

/// One row a day Tether runs, for rough counts of installs in use without an ID.
struct StatsDay: Codable, Equatable, Sendable {
    /// How close the build is to the day it stops opening, by the profile it was signed with. A
    /// SideStore or AltStore refresh doesn't change that profile, and a launch past its date reads none.
    enum Expiry: String, Codable, CaseIterable, Sendable {
        case from0To1 = "0-1"
        case from2To3 = "2-3"
        case from4To7 = "4-7"
        case over7 = "gt7"
        case unknown

        init(expires: Date?, now: Date) {
            let days = expires.map { $0.timeIntervalSince(now) / 86_400 } ?? 0
            self = switch days {
            case ...0: .unknown
            case ..<2: .from0To1
            case ..<4: .from2To3
            case ..<8: .from4To7
            default: .over7
            }
        }
    }

    var day: String
    var appVersion: String
    var iosMajor: Int
    var iphoneFamily: String
    var devicesSetUp: StatsSession.Devices
    var daysUntilExpiry: Expiry

    enum CodingKeys: String, CodingKey {
        case day
        case appVersion = "app_version"
        case iosMajor = "ios_major"
        case iphoneFamily = "iphone_family"
        case devicesSetUp = "devices_set_up"
        case daysUntilExpiry = "days_until_expiry"
    }

    var isValid: Bool { Stats.isDay(day) && StatsSource.valid(appVersion, iosMajor, iphoneFamily) }
}

extension StatsSession.Length {
    var words: String {
        switch self {
        case .under5Minutes: String(localized: "under 5 min", bundle: Copy.bundle)
        case .from5To30Minutes: String(localized: "5 to 30 min", bundle: Copy.bundle)
        case .thirtyMinutesTo2Hours: String(localized: "30 min to 2 h", bundle: Copy.bundle)
        case .from2To6Hours: String(localized: "2 to 6 h", bundle: Copy.bundle)
        case .over6Hours: String(localized: "over 6 h", bundle: Copy.bundle)
        }
    }
}

extension StatsSession.EndReason {
    var words: String {
        switch self {
        case .hotspotOff: String(localized: "hotspot off", bundle: Copy.bundle)
        case .idle: String(localized: "idle", bundle: Copy.bundle)
        case .lowBattery: String(localized: "low battery", bundle: Copy.bundle)
        case .byYou: String(localized: "by you", bundle: Copy.bundle)
        case .unplugged: String(localized: "unplugged", bundle: Copy.bundle)
        case .iosEnded: String(localized: "iOS ended it", bundle: Copy.bundle)
        case .unknown: String(localized: "unknown", bundle: Copy.bundle)
        }
    }
}

extension StatsSession.Devices {
    var words: String {
        switch self {
        case .none: String(localized: "no devices", bundle: Copy.bundle)
        case .one: String(localized: "1 device", bundle: Copy.bundle)
        case .two: String(localized: "2 devices", bundle: Copy.bundle)
        case .threeToFive: String(localized: "3 to 5 devices", bundle: Copy.bundle)
        case .sixOrMore: String(localized: "6 or more devices", bundle: Copy.bundle)
        }
    }
}

extension StatsSession.DNS {
    var words: String {
        switch self {
        case .cloudflare: "Cloudflare"
        case .cloudflareMalware: String(localized: "Cloudflare with malware blocking", bundle: Copy.bundle)
        case .quad9: "Quad9"
        case .adGuard: "AdGuard"
        case .controlD: "Control D"
        case .other: String(localized: "other", bundle: Copy.bundle)
        }
    }
}
