import XCTest
@testable import TetherCore

final class AppExpiryTests: XCTestCase {
    private let utc: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private let us = Locale(identifier: "en_US")
    private func at(_ day: Int, _ hour: Int = 12) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour))!
    }
    private func warning(_ expires: Date, installed: Date? = nil, at now: Date) -> String? {
        AppExpiry.warning(expires: expires, created: installed, now: now, calendar: utc, locale: us)
    }

    /// A provisioning profile is a signed blob with the plist in clear text inside it.
    private func profile(expiring date: String, created: String? = nil) -> Data {
        let creation = created.map { "<key>CreationDate</key><date>\($0)</date>" } ?? ""
        return Data([0x30, 0x82, 0x0F, 0x00, 0x06, 0x09]) + Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>Name</key><string>Tether</string>\(creation)
        <key>ExpirationDate</key><date>\(date)</date></dict></plist>
        """.utf8) + Data([0xA0, 0x82, 0x03, 0x00])
    }

    func testTheExpiryDateIsReadFromTheProfile() {
        XCTAssertEqual(AppExpiry.date(fromProfile: profile(expiring: "2026-10-26T12:00:00Z")), at(26))
    }

    func testTheInstallDayIsReadFromTheProfile() {
        XCTAssertEqual(AppExpiry.profile(from: profile(expiring: "2026-10-26T12:00:00Z", created: "2026-10-19T12:00:00Z")),
                       AppExpiry.Profile(expires: at(26), created: at(19)))
        XCTAssertEqual(AppExpiry.profile(from: profile(expiring: "2026-10-26T12:00:00Z")),
                       AppExpiry.Profile(expires: at(26), created: nil), "a profile without CreationDate still has its expiry")
    }

    func testDataWithoutAPlistHasNoDate() {
        XCTAssertNil(AppExpiry.date(fromProfile: Data()))
        XCTAssertNil(AppExpiry.date(fromProfile: Data("<?xml no end".utf8)))
        XCTAssertNil(AppExpiry.date(fromProfile: Data("<?xml version=\"1.0\"?><plist><dict></dict></plist>".utf8)))
    }

    /// #424: SideStore and AltStore refresh by installing a new profile, and the bundle keeps the
    /// one Tether was installed with. Launched after that one ended, iOS found a later one, so
    /// Tether no longer knows the date and shows none.
    func testALaunchPastTheDateKnowsNoDate() {
        let installed = AppExpiry.Profile(expires: at(26, 9), created: at(19, 9))
        XCTAssertEqual(AppExpiry.known(installed, launched: at(25)), installed)
        XCTAssertNil(AppExpiry.known(installed, launched: at(26, 10)), "it opened after the bundle's profile ended: refreshed")
        XCTAssertNil(AppExpiry.known(nil, launched: at(25)))
    }

    func testNoWarningWhileMoreThanThreeDaysAreLeft() {
        XCTAssertNil(warning(at(26), at: at(19)))
        XCTAssertNil(warning(at(26, 12), at: at(23, 11)))
    }

    /// The date is only right if Tether wasn't refreshed since this copy was signed, so the warning says so (#424).
    func testTheWarningSaysWhenInDaysAndSinceWhichDay() {
        XCTAssertEqual(warning(at(26), installed: at(19), at: at(23, 12)),
                       "Tether stops opening in 3 days if it hasn't been refreshed since Oct 19. Refresh it in SideStore or AltStore, or reinstall it, before then.")
        XCTAssertEqual(warning(at(26, 9), installed: at(19, 9), at: at(24, 20)),
                       "Tether stops opening in 2 days if it hasn't been refreshed since Oct 19. Refresh it in SideStore or AltStore, or reinstall it, before then.", "counted in calendar days")
        XCTAssertEqual(warning(at(26, 9), installed: at(19, 9), at: at(25, 22)),
                       "Tether stops opening tomorrow if it hasn't been refreshed since Oct 19. Refresh it in SideStore or AltStore, or reinstall it, before then.")
        XCTAssertEqual(warning(at(26, 20), installed: at(19, 20), at: at(26, 8)),
                       "Tether stops opening today if it hasn't been refreshed since Oct 19. Refresh it in SideStore or AltStore, or reinstall it, before then.")
    }

    func testAProfileWithoutItsDaySaysSinceItWasInstalled() {
        XCTAssertEqual(warning(at(26, 9), at: at(25, 22)),
                       "Tether stops opening tomorrow if it hasn't been refreshed since this copy was signed. Refresh it in SideStore or AltStore, or reinstall it, before then.")
    }

    func testTheInstallDayFollowsTheRegion() {
        XCTAssertEqual(AppExpiry.signedDay(at(19), calendar: utc, locale: us), "Oct 19")
        XCTAssertEqual(AppExpiry.signedDay(at(19), calendar: utc, locale: Locale(identifier: "en_GB")), "19 Oct")
    }

    func testWhenIsNilWhileMoreThanThreeDaysAreLeft() {
        XCTAssertNil(AppExpiry.when(expires: at(26), now: at(19), calendar: utc))
        XCTAssertEqual(AppExpiry.when(expires: at(26, 9), now: at(24, 20), calendar: utc), "in 2 days")
    }

    /// Home, the notification and Settings > About say the same thing to do (L8), and that a refresh
    /// since the install day moved the date out of Tether's sight.
    func testEveryPlaceSaysTheSameWayOut() {
        XCTAssertEqual(AppExpiry.refresh, "Refresh it in SideStore or AltStore, or reinstall it, before then.")
        XCTAssertEqual(AppExpiry.about(created: at(19), calendar: utc, locale: us),
                       "With a free Apple ID, Tether stops opening after 7 days. Refresh it in SideStore or AltStore, or reinstall it, before then. That date counts from Oct 19, when this copy of Tether was signed. A refresh in SideStore or AltStore since then moves it later, and Tether can't see the new date.")
        XCTAssertEqual(AppExpiry.about(created: nil, calendar: utc, locale: us),
                       "With a free Apple ID, Tether stops opening after 7 days. Refresh it in SideStore or AltStore, or reinstall it, before then. That date counts from when this copy of Tether was signed. A refresh in SideStore or AltStore since then moves it later, and Tether can't see the new date.")
        let notice = AppExpiry.notice(when: "tomorrow", created: at(19), calendar: utc, locale: us)
        XCTAssertEqual(notice.title, "Tether may stop opening tomorrow")
        XCTAssertEqual(notice.body, "It will if it hasn't been refreshed since Oct 19. Refresh it in SideStore or AltStore, or reinstall it, before then.")
    }

    /// Still running after the moment it expired, with no later launch: it won't open again once
    /// closed, unless it was refreshed.
    func testPastTheDateItSaysToday() {
        XCTAssertEqual(warning(at(26, 8), installed: at(19, 8), at: at(26, 9)),
                       "Tether stops opening today if it hasn't been refreshed since Oct 19. Refresh it in SideStore or AltStore, or reinstall it, before then.")
    }
}
