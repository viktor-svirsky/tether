import XCTest
@testable import TetherCore

final class LimitRulesTests: XCTestCase {
    private let id = WireGuardSetup.Peer.ID()
    private let gb: UInt64 = 1_000_000_000

    private func device(paused: WireGuardSetup.Pause? = nil, limit: UInt64? = nil, used: UInt64 = 0,
                        resumedOver: Bool = false, nearTold: Bool = false) -> LimitRules.Device {
        LimitRules.Device(id: id, name: "iPad", paused: paused, limit: limit, used: used,
                          resumedOver: resumedOver, nearTold: nearTold)
    }

    func testNoLimitAsksForNothing() {
        XCTAssertNil(LimitRules.action(for: device(used: 50 * gb)))
    }

    func testUnderNinetyPercentAsksForNothing() {
        XCTAssertNil(LimitRules.action(for: device(limit: 10 * gb, used: 8 * gb)))
    }

    func testAtNinetyPercentTellsOnce() {
        XCTAssertEqual(LimitRules.action(for: device(limit: 10 * gb, used: 9 * gb)), .near)
        XCTAssertNil(LimitRules.action(for: device(limit: 10 * gb, used: 9 * gb, nearTold: true)))
    }

    func testAtTheLimitPauses() {
        XCTAssertEqual(LimitRules.action(for: device(limit: 10 * gb, used: 10 * gb)), .pauseAtLimit)
        XCTAssertEqual(LimitRules.action(for: device(limit: 10 * gb, used: 12 * gb, nearTold: true)), .pauseAtLimit)
    }

    func testResumedOverItsLimitStaysOn() {
        XCTAssertNil(LimitRules.action(for: device(limit: 10 * gb, used: 12 * gb, resumedOver: true)))
    }

    func testPausedAtItsLimitResumesUnderIt() {
        XCTAssertEqual(LimitRules.action(for: device(paused: .atLimit, limit: 10 * gb, used: 0)), .resume)
        XCTAssertNil(LimitRules.action(for: device(paused: .atLimit, limit: 10 * gb, used: 10 * gb)))
    }

    func testPausedAtItsLimitResumesWhenTheLimitGoes() {
        XCTAssertEqual(LimitRules.action(for: device(paused: .atLimit, used: 12 * gb)), .resume)
    }

    func testAPauseByThePersonOrForATimeKeepsItsPause() {
        XCTAssertNil(LimitRules.action(for: device(paused: .byYou, limit: 10 * gb, used: 12 * gb)))
        let until = Date(timeIntervalSince1970: 1_000)
        XCTAssertNil(LimitRules.action(for: device(paused: .until(until), limit: 10 * gb, used: 0)))
    }

    func testATimedPauseIsOverAtItsEndNotBefore() {
        let end = Date(timeIntervalSince1970: 1_000)
        let timed = device(paused: .until(end))
        XCTAssertEqual(LimitRules.timedPausesOver([timed], at: end.addingTimeInterval(-1)), [])
        XCTAssertEqual(LimitRules.timedPausesOver([timed], at: end), [id])
        XCTAssertEqual(LimitRules.timedPausesOver([timed], at: end.addingTimeInterval(3_600)), [id])
    }

    /// Over its limit, a timed pause stands until its end: only then does the round read it as not
    /// paused, see `timedPausesOver`.
    func testATimedPauseOverTheLimitStandsUntilItsEnd() {
        XCTAssertNil(LimitRules.action(for: device(paused: .until(Date(timeIntervalSince1970: 1_000)), limit: 10 * gb, used: 12 * gb)))
    }

    func testOnlyTimedPausesEnd() {
        let at = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(LimitRules.timedPausesOver([device(paused: .byYou), device(paused: .atLimit), device()], at: at), [])
    }

    // MARK: The total (#512)

    private func total(_ limit: UInt64?, used: UInt64, lifted: Bool = false, nearTold: Bool = false) -> LimitRules.Action? {
        LimitRules.total(limit: limit, used: used, lifted: lifted, nearTold: nearTold)
    }

    func testTheTotalGoesByADevicesArithmetic() {
        XCTAssertNil(total(nil, used: 50 * gb))
        XCTAssertNil(total(10 * gb, used: 9 * gb - 1))
        XCTAssertEqual(total(10 * gb, used: 9 * gb), .near)
        XCTAssertNil(total(10 * gb, used: 9 * gb, nearTold: true))
        XCTAssertEqual(total(10 * gb, used: 10 * gb - 1, nearTold: true), nil)
        XCTAssertEqual(total(10 * gb, used: 10 * gb, nearTold: true), .pauseAtLimit)
        XCTAssertEqual(total(10 * gb, used: 30 * gb), .pauseAtLimit, "straight past both")
    }

    func testALiftedTotalAsksForNothing() {
        XCTAssertNil(total(10 * gb, used: 12 * gb, lifted: true))
        XCTAssertNil(total(10 * gb, used: 9 * gb, lifted: true), "nor told it's near")
    }
}
