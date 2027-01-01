// swift-tools-version:6.0
// Only for `swift test` on the Mac. The app itself builds from project.yml. TetherWG is the
// WireGuard server in Go: run scripts/build-wireguard.sh first (xcodegen runs it too).
import PackageDescription

let package = Package(
    name: "Tether",
    defaultLocalization: "en",
    platforms: [.macOS(.v14), .iOS("26.0")],
    targets: [
        .target(name: "TetherCore", dependencies: ["TetherWG"], path: "Sources", sources: ["Traffic.swift", "TrafficSampler.swift", "WireGuardSetup.swift", "WireGuardServer.swift", "AppExpiry.swift", "KeepAlivePolicy.swift", "IdleStop.swift", "LowBatteryStop.swift", "DNSChoice.swift", "LocalNetworks.swift", "KeptChoices.swift", "MonthlyUsage.swift", "UsageHistory.swift", "UsageDays.swift", "UsageCSV.swift", "ResetDay.swift", "DataLimit.swift", "Format.swift", "ShortcutReply.swift", "HotspotSession.swift", "AddWindow.swift", "ConfigPageHandler.swift", "ConfigPage.swift", "ConfigPageServer.swift", "ConnectionCheckPage.swift", "ConfigFile.swift", "Notices.swift", "AddDeviceProgress.swift", "AddDeviceFollow.swift", "QRCodeVisibility.swift", "LocalNetwork.swift", "LocalNetworkIntro.swift", "Fakes.swift", "DemoMode.swift", "LogRedaction.swift", "DebugLog.swift", "DeviceStatus.swift", "Diagnostics.swift", "CallWatch.swift", "HotspotNeighbors.swift", "HotspotKnocker.swift", "WidgetState.swift", "Copy.swift", "WidgetPublisher.swift", "Interfaces.swift", "WiFiMode.swift", "VPNText.swift", "HostName.swift", "LimitRules.swift", "Palette.swift", "SpeedLine.swift", "HomeStatus.swift", "LastStop.swift", "LinkQuality.swift", "CarrierQuality.swift", "Backup.swift", "Stats.swift", "StatsSession.swift", "StatsRecorder.swift", "StatsQueue.swift", "StatsSender.swift"], resources: [.process("Localizable.xcstrings")]),
        .binaryTarget(name: "TetherWG", path: "WireGuard/build/TetherWG.xcframework"),
        .testTarget(name: "TetherTests", dependencies: ["TetherCore"], path: "Tests"),
    ]
)
