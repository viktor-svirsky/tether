import Foundation

/// Whether Add a device's QR code shows (#427). The code holds a working config, and iOS takes the app
/// switcher's snapshot as the scene leaves the active phase, so the code shows only while the scene
/// is active. Inactive, as when the app switcher or Control Center opens, and background both blank it.
enum QRCodeVisibility {
    /// The code's opacity. Blank, not removed, so the white card keeps its size and nothing moves.
    static func opacity(sceneActive: Bool) -> Double {
        sceneActive ? 1 : 0
    }
}
