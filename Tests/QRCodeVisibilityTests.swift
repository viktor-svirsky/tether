import XCTest
@testable import TetherCore

/// Add a device's QR code is blank while the scene isn't active, so the app switcher's snapshot holds
/// no config (#427). That it comes back is in the UI tests, and the snapshot itself is checked on an
/// iPhone, see TESTING.md.
final class QRCodeVisibilityTests: XCTestCase {
    func testTheCodeShowsWhileTheSceneIsActive() {
        XCTAssertEqual(QRCodeVisibility.opacity(sceneActive: true), 1)
    }

    /// Inactive and background both come here: the snapshot is taken on the way out of active.
    func testTheCodeIsBlankWhileTheSceneIsntActive() {
        XCTAssertEqual(QRCodeVisibility.opacity(sceneActive: false), 0)
    }
}
