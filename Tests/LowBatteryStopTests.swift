import XCTest
@testable import TetherCore

/// When the battery stops sharing (#311), or the charger going (#362). Sharing stopping, the notice and Start Tether are in
/// HotspotSessionTests, NotifierTests and ShortcutReplyTests.
final class LowBatteryStopTests: XCTestCase {
    private typealias Battery = LowBatteryStop.Battery

    func testTheMenuHasNeverThreeLevelsAndWhenUnplugged() {
        XCTAssertEqual(LowBatteryStop.Level.default, .never)
        XCTAssertEqual(LowBatteryStop.Level.allCases.map(\.label), ["Never", "At 10%", "At 20%", "At 30%", "When unplugged"])
        XCTAssertEqual(LowBatteryStop.Level.allCases.map(\.percent), [nil, 10, 20, 30, 100], "unplugged stops at any level")
    }

    func testTheLevelIsSaved() {
        let defaults = UserDefaults(suiteName: "LowBatteryStopTests")!
        defaults.removePersistentDomain(forName: "LowBatteryStopTests")
        XCTAssertEqual(LowBatteryStop.Level.saved(in: defaults), .never, "nothing saved")
        defaults.set(20, forKey: LowBatteryStop.Level.key)
        XCTAssertEqual(LowBatteryStop.Level.saved(in: defaults), .twenty)
        defaults.set(100, forKey: LowBatteryStop.Level.key)
        XCTAssertEqual(LowBatteryStop.Level.saved(in: defaults), .unplugged)
        defaults.set(15, forKey: LowBatteryStop.Level.key)
        XCTAssertEqual(LowBatteryStop.Level.saved(in: defaults), .never, "a value no menu has")
    }

    func testLowAtOrBelowTheLevel() {
        XCTAssertFalse(LowBatteryStop.low(Battery(percent: 21, charging: false), at: .twenty))
        XCTAssertTrue(LowBatteryStop.low(Battery(percent: 20, charging: false), at: .twenty), "at it, whatever steps iOS reports in")
        XCTAssertTrue(LowBatteryStop.low(Battery(percent: 5, charging: false), at: .twenty))
    }

    func testNeverLowWhileChargingUnknownOrOff() {
        XCTAssertFalse(LowBatteryStop.low(Battery(percent: 5, charging: true), at: .twenty), "charging or full")
        XCTAssertFalse(LowBatteryStop.low(.unknown, at: .thirty), "iOS can't say")
        XCTAssertFalse(LowBatteryStop.low(Battery(percent: 1, charging: false), at: .never))
    }

    /// When unplugged (#362): any level while not charging, never while charging or full.
    func testUnpluggedStopsAtAnyLevelWhileNotCharging() {
        XCTAssertTrue(LowBatteryStop.low(Battery(percent: 100, charging: false), at: .unplugged))
        XCTAssertTrue(LowBatteryStop.low(Battery(percent: 64, charging: false), at: .unplugged))
        XCTAssertFalse(LowBatteryStop.low(Battery(percent: 64, charging: true), at: .unplugged), "charging or full")
        XCTAssertFalse(LowBatteryStop.low(.unknown, at: .unplugged), "iOS can't say")
    }

    func testTheMainScreenLine() {
        XCTAssertEqual(BelowBatteryStop(percent: 15, level: .twenty).text,
                       "Battery is at 15%, at or below your 20% stop level. Sharing stops when you leave Tether.")
    }

    func testTheMainScreenLineWhenUnplugged() {
        XCTAssertEqual(BelowBatteryStop(percent: 64, level: .unplugged).text,
                       "The iPhone isn't charging. Sharing stops when you leave Tether.")
    }
}
