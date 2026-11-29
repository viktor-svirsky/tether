import XCTest

/// The fake app states a test can launch (`-TetherDemo <name>`, see Sources/DemoMode.swift).
/// Their fixed values are described there.
enum Scenario: String {
    case waiting, localNetworkIntro, wireGuardLockedWaiting, noDevices, sharing, wireGuardLocked, wireGuardNeedsReset, wireGuardUnsaved, qrCodeUnsaved, expiring, notificationsOff, notifying, notificationsScreen, addDeviceScreen, addDeviceComputer, addDeviceComputerIPv6, addDeviceWaiting, addDeviceDone, addDeviceDoneUnsaved, localNetworkDenied, staleConfig, oldAddress, nameNotAnswered, paused, notUsingTether, vpnIPv4Only, proxy, proxyIPv6, addDeviceProxy, addDeviceProxyWorking, addDeviceConnects,
         vpnBlocked, stoppedIdle, stoppedBattery, limits, manyWarnings, addDeviceProxyOff, askNotifications, replaceDevice
}

/// Base class for the screen tests: launching, finding things by identifier, scrolling a List.
/// On the main actor, as XCUIApplication and XCUIElement are. Subclasses inherit it.
@MainActor
class TetherUITestCase: XCTestCase {
    var app: XCUIApplication!

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        // Every test starts light, whatever ran before it on this simulator: a test that ends in dark
        // would leave the next ones auditing dark only (#180).
        XCUIDevice.shared.appearance = .light
    }

    /// Launches Tether in a demo scenario, in English with US formats so every text is stable.
    /// Pass `scenario: nil` for a normal launch. It waits for `screen` to show, the main screen's title by default.
    @discardableResult
    func launch(_ scenario: Scenario?, arguments: [String] = [], locale: String = "en_US", screen: String = "status.title") -> XCUIApplication {
        let app = XCUIApplication()
        var args = ["-AppleLanguages", "(en)", "-AppleLocale", locale]
        if let scenario {
            args += ["-TetherDemo", scenario.rawValue]
        } else if !arguments.contains("-localNetworkIntroduced") {
            // A normal launch opens on the screen about Local Network until its Continue, and the
            // simulator keeps whether an earlier run tapped it. This launch counts it as tapped.
            args += ["-localNetworkIntroduced", "YES"]
        }
        app.launchArguments = args + arguments
        app.launch()
        self.app = app
        XCTAssertTrue(element(screen).waitForExistence(timeout: 10), "\(screen) did not appear")
        return app
    }

    /// The iPhone Duo simulator (model iPhone19,4, iOS 27.1). It doesn't turn, Home Screen included,
    /// and the Home button leaves the app on screen.
    var onIPhoneDuo: Bool { ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4" }

    // MARK: finding

    /// Any element with this accessibility identifier, whatever its type.
    /// SwiftUI puts an identifier on the children too (a Label's icon, the two layers of a ProgressView),
    /// so several elements can match. The first one is the outermost.
    func element(_ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    /// A List section header. Some iOS versions show headers in capitals and some don't, so the
    /// match ignores case.
    func sectionHeader(_ title: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label ==[c] %@", title)).firstMatch
    }

    /// Closes a confirmation dialog without choosing anything. Before iOS 26 it has a Cancel button.
    /// From iOS 26 it opens as a popover with no Cancel, and a tap outside it closes it.
    func cancelDialog() {
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.exists {
            cancel.tap()
        } else {
            app.otherElements["PopoverDismissRegion"].firstMatch.tap()
        }
    }

    /// The static text with this identifier.
    func staticText(_ id: String) -> XCUIElement {
        app.staticTexts.matching(identifier: id).firstMatch
    }

    /// A static text whose label starts with `prefix`. List rows merge several texts, so the full label is not always known.
    func text(startingWith prefix: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
    }

    func text(containing part: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", part)).firstMatch
    }

    /// The label of an element that must exist.
    func label(of id: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        let e = element(id)
        XCTAssertTrue(e.waitForExistence(timeout: 5), "\(id) not found", file: file, line: line)
        return e.label
    }

    /// The accessibility value of an element, as text.
    func value(of element: XCUIElement) -> String {
        (element.value as? String) ?? ""
    }

    // MARK: scrolling

    /// The main screen's List, or the List of whatever screen is showing.
    var list: XCUIElement { app.collectionViews.firstMatch }

    /// Scrolls until the element is fully on screen, clear of the navigation bar and the home indicator, so a tap lands on it.
    /// A List only keeps rows near the screen, so an element can exist and still be off screen: `isHittable` is not enough.
    /// Looks down the list first, then back up. Once the element exists, one drag moves it to the middle of the screen.
    /// Stops when a drag no longer moves the element (an end of the list), and then accepts an element that is at least tappable.
    @discardableResult
    func reveal(_ element: XCUIElement, maxSwipes: Int = 14, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let window = app.windows.firstMatch.frame
        let top: CGFloat = 110, bottom = window.maxY - 50
        let page = (bottom - top) * 0.8
        func inPlace() -> Bool {
            element.exists && element.isHittable && element.frame.minY >= top && element.frame.maxY <= bottom
        }
        var lastFrame: CGRect?
        var pagesDown = 0
        var turns = 0
        while !inPlace() && turns < 3 * maxSwipes {
            turns += 1
            if element.exists {
                let frame = element.frame
                if frame == lastFrame { break }
                lastFrame = frame
                // A row taller than the space lines up its top, so its first line is on screen.
                let target = frame.height > bottom - top ? top + frame.height / 2 : (top + bottom) / 2
                scroll(by: min(max(frame.midY - target, -page), page))
            } else if pagesDown < maxSwipes {
                pagesDown += 1
                scroll(by: page)
            } else {
                scroll(by: -page)
            }
        }
        XCTAssertTrue(element.exists && element.isHittable, "\(element) could not be scrolled into view", file: file, line: line)
        waitUntilStill(element)
        return element
    }

    /// Moves the list's content up by `distance` points (down for a negative one), with a slow drag that holds still at the end,
    /// so the list doesn't keep going. A swipe flings it, and on a small screen with large text a fling jumps right past a row.
    /// The drag starts near the edge it moves away from and covers at most 60% of the list, so it stays on screen.
    func scroll(by distance: CGFloat) {
        let limit = list.frame.height * 0.6
        let distance = min(max(distance, -limit), limit)
        // In the list's left margin, clear of the rows and buttons: a drag that starts on a button can press it. At
        // the largest text size, one from the middle pressed Computer or router on the Add a device sheet, which then
        // had no QR code to scroll to. At least 8 points from the screen's edge, where a
        // drag on a full-width list didn't scroll it.
        let x = max(list.frame.minX + 2, 8) - list.frame.minX
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: distance > 0 ? 0.8 : 0.2))
            .withOffset(CGVector(dx: x, dy: 0))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -distance)),
                    withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    /// Waits until the element stops moving (a scroll or an expanding group still settling), so a tap lands where it was aimed.
    func waitUntilStill(_ element: XCUIElement, timeout: TimeInterval = 3) {
        var last = CGRect.null
        let still = NSPredicate { _, _ in
            let frame = element.frame
            defer { last = frame }
            return frame == last
        }
        _ = XCTWaiter().wait(for: [expectation(for: still, evaluatedWith: element)], timeout: timeout)
    }

    /// Waits until the element exists and is on screen. For things that scroll or animate into place.
    func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval = 5, file: StaticString = #filePath, line: UInt = #line) {
        let done = expectation(for: NSPredicate(format: "exists == true AND hittable == true"), evaluatedWith: element)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: timeout), .completed, "\(element) never became tappable", file: file, line: line)
    }

    /// Fails if any of these elements is anywhere on the screen. A List only builds the rows near the screen, so `exists`
    /// is false for a row that is only scrolled away. It checks once, then tries two short drags: when neither moves the
    /// list, the whole list is on the screen and that check was enough. Otherwise it scrolls to the top of the list, then
    /// down to its end, and checks at every stop. Pass all the elements of a test at once: each call that scrolls goes
    /// through the whole list. Not on a sheet whose list is at its top: the drag down to the top closes the sheet.
    func assertNowhere(_ elements: XCUIElement..., message: String = "", file: StaticString = #filePath, line: UInt = #line) {
        func found() -> Bool {
            guard let e = elements.first(where: \.exists) else { return false }
            XCTFail("\(e) is on the screen. \(message)", file: file, line: line)
            return true
        }
        if found() { return }
        // Most screens fit, and two page-long drags that hit both ends took about 11 s a call. Short ones say the same,
        // but not with the keyboard up: a drag up starts on it, and a short one lifts on a key and types it.
        if !app.keyboards.firstMatch.exists, !drag(by: 40), !drag(by: -40) { return }
        let page = list.frame.height * 0.6
        var turns = 0
        while turns < 30, drag(by: -page) { turns += 1 }
        if turns == 30 { return XCTFail("the list never reached its top", file: file, line: line) }
        if found() { return }
        turns = 0
        while drag(by: page) {
            turns += 1
            if found() { return }
            if turns == 30 { return XCTFail("the list never ended", file: file, line: line) }
        }
    }

    /// Scrolls the list and says whether it moved. At an end it doesn't, or a screen without a list.
    private func drag(by distance: CGFloat) -> Bool {
        guard list.exists, list.cells.count > 0 else { return false }
        let before = listPosition()
        scroll(by: distance)
        waitUntilStill(list.cells.firstMatch)
        return listPosition() != before
    }

    /// Where the list's first and last built rows are, and how many there are. Any scroll changes one of them.
    private func listPosition() -> (rows: Int, first: CGRect, last: CGRect) {
        let cells = list.cells
        let count = cells.count
        guard count > 0 else { return (0, .zero, .zero) }
        return (count, cells.element(boundBy: 0).frame, cells.element(boundBy: count - 1).frame)
    }

    /// Waits until the element is gone.
    func waitUntilGone(_ element: XCUIElement, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        let done = expectation(for: NSPredicate(format: "exists == false"), evaluatedWith: element)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: timeout), .completed, "\(element) is still there", file: file, line: line)
    }

    // MARK: navigation

    /// From the main screen to the Add a device sheet's WireGuard steps, through its first question (#78).
    func openAddDevice(maxSwipes: Int = 14, file: StaticString = #filePath, line: UInt = #line) {
        openAddDeviceQuestion(maxSwipes: maxSwipes, file: file, line: line)
        // At the largest text size on a small iPhone the card runs past the screen's lower edge, where
        // reveal won't settle, but its top is there to tap.
        let way = element("add.way.wireGuard")
        if !way.isHittable { reveal(way, maxSwipes: maxSwipes, file: file, line: line) }
        way.tap()
        XCTAssertTrue(element("add.step1").waitForExistence(timeout: 5), "the WireGuard steps did not open", file: file, line: line)
    }

    /// From the main screen to the Add a device sheet's first question: WireGuard or the proxy (#78).
    func openAddDeviceQuestion(maxSwipes: Int = 14, file: StaticString = #filePath, line: UInt = #line) {
        reveal(element("add.open"), maxSwipes: maxSwipes, file: file, line: line).tap()
        XCTAssertTrue(element("add.question").waitForExistence(timeout: 5), "the sheet did not open", file: file, line: line)
    }

    /// From the main screen to the Settings sheet, through the gear.
    func openSettings(file: StaticString = #filePath, line: UInt = #line) {
        element("settings.open").tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), "the Settings sheet did not open", file: file, line: line)
    }

    /// From the main screen to one device's screen, through its row in the Devices section.
    func openDevice(_ name: String) {
        reveal(element("device.\(name)")).tap()
        XCTAssertTrue(app.navigationBars[name].waitForExistence(timeout: 5), "\(name)'s screen did not open")
    }

    /// Back to the screen named `title`, through the back button. That's on the navigation bar, named
    /// after the screen it goes back to. On the iPhone Duo (iOS 27.1) it floats beside the screen
    /// instead, outside the bar, named only by its identifier BackButton, and the bar's one button is
    /// then the title. That fallback waits for BackButton to go, so it's only for going back to a
    /// screen without a back button: Home, or the first screen of a sheet.
    func goBack(to title: String, file: StaticString = #filePath, line: UInt = #line) {
        let inBar = app.navigationBars.buttons[title]
        let back = onIPhoneDuo && !inBar.exists ? app.buttons["BackButton"] : inBar
        back.tap()
        waitUntilGone(back, file: file, line: line)
    }

    // MARK: accessibility audit

    /// The system accessibility audit on the screen that is showing, minus one known case (below).
    ///
    /// Left out of the audit entirely: Dynamic Type and clipped text. The audit flags text that certainly
    /// scales, so it cannot tell us anything here. The tests in
    /// AccessibilityTests launch at an accessibility text size and check the same screens directly.
    ///
    /// Let through, and listed in the test report (an attachment on the test): "Contrast nearly passed",
    /// iOS's own secondary text colour on the grouped background (section headers, footers, footnotes).
    /// It passes for large text only, and it is the system's colour, not ours. Only plain texts without an
    /// identifier qualify, plus the elements named in `checkedColours` and the system's Done and Cancel.
    /// Any other element and an issue with no element still fail the test, and so does a full contrast
    /// failure, except for an element whose every colour reads at 4.5:1 in the pixels (see the closure).
    ///
    /// `types` defaults to everything but Dynamic Type and clipped text. Contrast reads the pixels, so it is only right for what
    /// is fully on screen: a contrast issue on an element that isn't fully inside the window (a row under the home
    /// indicator, say) is let through and listed. After scrolling, use `structuralAudit` for the rest.
    /// `underSheet`: a half-height sheet, or any sheet on a short screen like the iPhone Duo's, leaves the
    /// screen behind it visible and dimmed. Its text is hidden
    /// from VoiceOver on purpose while the sheet is open, and the audit reports it as "Potentially
    /// inaccessible text" with no element. Only that exact case is let through.
    ///
    /// `only`, when set, judges just the elements whose identifier starts with it, for a screen that is
    /// scrolled so that other texts are cut off at the edges.
    /// iOS 26 fades whatever scrolls under the navigation bar, so the audit reads a text right below it
    /// (the first section header), or one that has scrolled behind the bar, as fainter than it is. The bar's
    /// own title and buttons are audited as usual: they are its descendants, the content is not.
    private func underBar(_ element: XCUIElement) -> Bool {
        let bar = app.navigationBars.firstMatch
        guard bar.exists else { return false }
        let frame = element.frame
        if frame.maxY > bar.frame.maxY { return frame.minY < bar.frame.maxY + 24 }
        guard frame.intersects(bar.frame) else { return false }
        let mine = element.identifier.isEmpty
            ? bar.descendants(matching: .any).matching(NSPredicate(format: "label == %@", element.label))
            : bar.descendants(matching: .any).matching(identifier: element.identifier)
        return mine.count == 0
    }

    /// The keyboard covers the bottom of the screen, so the audit reads whatever is behind it.
    private func underKeyboard(_ element: XCUIElement) -> Bool {
        let keyboard = app.keyboards.firstMatch
        return keyboard.exists && element.frame.intersects(keyboard.frame)
    }

    func audit(types: XCUIAccessibilityAuditType = XCUIAccessibilityAuditType.all.subtracting([.dynamicType, .textClipped]),
               underSheet: Bool = false, only prefix: String? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        var allowed: [String] = []
        try retryOnceOnAuditTimeout {
            allowed = []
            try app.performAccessibilityAudit(for: types) { issue in
                let element = issue.element
                if let prefix, !(element?.identifier.hasPrefix(prefix) ?? false) { return true }
                let systemText = element?.elementType == .staticText && element?.identifier.isEmpty == true
                let checked = Self.checkedColours.contains(element?.identifier ?? "") || self.isSystemButton(element)
                let offScreen = issue.auditType == .contrast
                    && element.map { !self.app.windows.firstMatch.frame.contains($0.frame) || self.underBar($0) || self.underKeyboard($0) } ?? false
                // Before iOS 26 the bar turns see-through grey once content scrolls under it, and its system
                // Done or Cancel in the system tint misses the audit there. It's Apple's button on Apple's bar.
                let systemBarButton = issue.auditType == .contrast && self.isSystemButton(element)
                    && self.app.navigationBars.firstMatch.frame.contains(element?.frame ?? .null)
                // The audit on iOS 26.5 and 27 fails some ink texts on paper that read at 17:1, like the Rename
                // button, a section header, a step and the scan line under the QR code. Such an element is
                // measured again from the screen's pixels, and let through only if every colour in it that
                // stands apart from its background reads at 4.5:1: a faint line next to ink still fails.
                let remeasured = issue.auditType == .contrast && !offScreen
                let measured = remeasured ? element.flatMap { self.weakestTextContrast(of: $0) } : nil
                let known = (issue.compactDescription == "Contrast nearly passed" && (systemText || checked))
                    || (underSheet && issue.compactDescription == "Potentially inaccessible text" && element == nil)
                    || offScreen || systemBarButton || (measured ?? 0) >= 4.5
                if known {
                    let ratio = measured.map { String(format: ", measured %.1f:1", $0) } ?? ""
                    allowed.append("\(issue.compactDescription): \(element?.label ?? "(no element)")\(ratio)")
                } else {
                    // The failure itself names no element, so the log does.
                    print("Audit issue: \(issue.compactDescription), id \(element?.identifier ?? "-"), label \(element?.label ?? "(no element)")")
                }
                return known
            }
        }
        let note = XCTAttachment(string: allowed.isEmpty ? "nothing let through" : allowed.joined(separator: "\n"))
        note.name = "Audit issues let through"
        note.lifetime = .keepAlways
        add(note)
    }

    /// Runs an audit, and once more if it ran out of time. The audit has a fixed time limit that a slow machine
    /// (GitHub's macOS runners) sometimes misses, and a timeout says nothing about the screen. A second timeout,
    /// or any other error, still fails the test. Findings never come through here: the audit records them as
    /// test failures, it doesn't throw them.
    private func retryOnceOnAuditTimeout(_ attempt: () throws -> Void) throws {
        do {
            try attempt()
        } catch let error as NSError where error.domain == "com.apple.xcode.xctest.accessibilityAudit" && error.code == -56 {
            print("Audit timed out, trying once more: \(error.localizedDescription)")
            try attempt()
        }
    }

    /// The contrast between a filled control's text and its fill, read from the screen's pixels, as
    /// WCAG computes it. Only the middle of the control counts, inside its rounded ends: the commonest
    /// colour there is the fill, and the colour furthest from it that covers at least 1% is the text.
    func textContrast(of element: XCUIElement) -> Double {
        guard let (counts, total) = colourCounts(of: element, inset: 0.25),
              let fill = counts.max(by: { $0.value < $1.value })?.key else { return 0 }
        return counts.filter { $0.value >= total / 100 }.keys.map { Self.contrast($0, fill) }.max() ?? 1
    }

    /// The weakest contrast of a text's own colours with its background, read from the screen's pixels
    /// over the whole element. The commonest colour is the background, and each colour that covers at
    /// least 1% and stands apart from it (1.5:1, which shadows and the dot grid's dots don't reach) is
    /// the text's. Nil when no colour stands apart.
    func weakestTextContrast(of element: XCUIElement) -> Double? {
        guard let (counts, total) = colourCounts(of: element, inset: 0),
              let fill = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        return counts.filter { $0.value >= total / 100 }.keys.map { Self.contrast($0, fill) }.filter { $0 >= 1.5 }.min()
    }

    /// How many pixels of each colour the element shows, inside `inset` (a fraction of its size) from each edge.
    private func colourCounts(of element: XCUIElement, inset: CGFloat) -> (counts: [UInt32: Int], total: Int)? {
        guard let image = XCUIScreen.main.screenshot().image.cgImage else { return nil }
        let scale = CGFloat(image.width) / app.windows.firstMatch.frame.width
        let f = element.frame
        let middle = CGRect(x: (f.minX + f.width * inset) * scale, y: (f.minY + f.height * inset) * scale,
                            width: f.width * (1 - 2 * inset) * scale, height: f.height * (1 - 2 * inset) * scale).integral
        guard let crop = image.cropping(to: middle) else { return nil }
        let w = crop.width, h = crop.height
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Void? = px.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?
                .draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        guard drawn != nil else { return nil }
        var counts: [UInt32: Int] = [:]
        for i in stride(from: 0, to: px.count, by: 4) {
            counts[UInt32(px[i]) << 16 | UInt32(px[i + 1]) << 8 | UInt32(px[i + 2]), default: 0] += 1
        }
        return (counts, w * h)
    }

    /// WCAG's contrast ratio of two colours as 0xRRGGBB.
    private static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func luminance(_ c: UInt32) -> Double {
            func channel(_ v: UInt32) -> Double {
                let s = Double(v & 0xFF) / 255
                return s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(c >> 16) + 0.7152 * channel(c >> 8) + 0.0722 * channel(c)
        }
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// Toolbar buttons, drawn by the system in its own tint.
    static let systemButtons: Set<String> = ["Cancel", "Done"]
    /// The system's own Done or Cancel. Tether's buttons have identifiers, like add.done, so they are judged as usual.
    private func isSystemButton(_ element: XCUIElement?) -> Bool {
        guard let element, element.elementType == .button, Self.systemButtons.contains(element.label) else { return false }
        return element.identifier.isEmpty || element.identifier == element.label
    }
    /// Tether's elements in `Theme.secondary` or `Theme.danger`, whose contrast PaletteTests checks on every background.
    static let checkedColours: Set<String> = ["device.remove", "add.airdrop", "add.router", "notices.footer", "sharing.footer", "data.footer", "vpn.footer", "settings.logFooter", "add.proxy.result", "proxy.off"]

    /// The audit without contrast, for a screen that is scrolled (see `audit`).
    var structuralAudit: XCUIAccessibilityAuditType {
        XCUIAccessibilityAuditType.all.subtracting([.contrast, .dynamicType, .textClipped])
    }
}
