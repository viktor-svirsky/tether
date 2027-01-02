import UIKit
import XCTest

/// The fake app states a test can launch (`-TetherDemo <name>`, see Sources/DemoMode.swift).
/// Their fixed values are described there.
enum Scenario: String {
    case waiting, localNetworkIntro, wireGuardLockedWaiting, noDevices, sharing, wireGuardLocked, wireGuardNeedsReset, wireGuardUnsaved, qrCodeUnsaved, expiring, notificationsOff, notifying, settingsScreen, addDeviceScreen, addDeviceComputer, addDeviceComputerIPv6, addDeviceNoAddress, addDeviceWaiting, addDeviceDone, addDeviceDoneUnsaved, localNetworkDenied, staleConfig, oldAddress, nameNotAnswered, paused, notUsingTether, vpnIPv4Only, proxy, proxyIPv6, addDeviceProxy, addDeviceProxyWorking, addDeviceConnects,
         vpnBlocked, stoppedIdle, stoppedBattery, limits, totalNear, totalBlocked, manyWarnings, addDeviceProxyOff, askNotifications, replaceDevice, linkNoReply, restoreBackup, restoreBackupNewer, restoreBackupNewDevice, restoreOpenedFile, stats, historyUnreadable,
         wifiWaiting, wifiSharing, wifiNamed, wifiInternet, wifiCellular, wifiCellularVPN, wifiCellularUnknownVPN, wifiNoCellular, wifiLeft, wifiAddressChanged, wifiInterrupted,
         disconnected, proxyOnly, wifiDisconnected, manyNotes, restoreBackupLong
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
    /// and the Home button leaves the app on screen. Simulators only: SIMULATOR_MODEL_IDENTIFIER isn't
    /// set on a device, so there this is always false.
    var onIPhoneDuo: Bool { ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] == "iPhone19,4" }

    enum AddDeviceKind {
        case phone, android, computer

        var label: String {
            switch self {
            case .phone: "iPhone, iPad"
            case .android: "Android"
            case .computer: "Computer"
            }
        }

        var identifier: String { "add.kind.\(self)" }
    }

    func addDeviceKind(_ kind: AddDeviceKind) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", kind.identifier, kind.label)).firstMatch
    }

    /// How far the screen's content stops short of the window's right edge: the iPhone Duo keeps its
    /// clock in a column there, over the window, so the app lays out 64 points narrower on that side (#449).
    /// Open and upright, the clock is along the top instead.
    var trailingInset: CGFloat {
        guard onIPhoneDuo else { return 0 }
        let window = app.windows.firstMatch.frame
        return window.width > 600 && window.height > window.width ? 0 : 64
    }

    /// The screen's pixels, upright and matching the window's frame. On the iPhone Duo `XCUIScreen.main`
    /// is the outer display, black while the phone is open, so this takes the screen of the window's size.
    /// Its pixels are still sideways in landscape until drawn.
    func screenImage() -> CGImage? {
        var match: UIImage?
        if onIPhoneDuo {
            let window = app.windows.firstMatch.frame.size
            // Lazy, so no screen after the right one is captured.
            match = XCUIScreen.screens.lazy.map { $0.screenshot().image }
                .first { abs($0.size.width - window.width) < 2 && abs($0.size.height - window.height) < 2 }
        }
        let shot = match ?? XCUIScreen.main.screenshot().image
        guard shot.imageOrientation != .up else { return shot.cgImage }
        return UIGraphicsImageRenderer(size: shot.size).image { _ in shot.draw(at: .zero) }.cgImage
    }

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

    /// An alert's Cancel, not a popover's tap outside.
    func cancelAlert(file: StaticString = #filePath, line: UInt = #line) {
        let cancel = app.alerts.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "no alert with Cancel", file: file, line: line)
        cancel.tap()
    }

    /// Kept with the results, to look at. Of the app: on the iPhone Duo the main screen can be the
    /// other, black one.
    func screenshot(_ name: String) -> XCTAttachment {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        return shot
    }

    /// The static text with this identifier. A `WarningLabel`'s icon carries the identifier too.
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
    var list: XCUIElement {
        // A sheet over Home's two lists: its own comes after them, and theirs are too short to drag it by.
        // One without a list, over the laptop layout, fills the lower pane: Home's lower list marks where to drag.
        if onIPhoneDuo, app.navigationBars.count > 0, case let count = app.collectionViews.count, count > 1 {
            let last = app.collectionViews.element(boundBy: count - 1)
            if count > 2 || last.frame.minY >= app.collectionViews.firstMatch.frame.maxY { return last }
        }
        // `firstMatch` stops at the first, which every iPhone's scrolling would otherwise pay for.
        return pane == 0 ? app.collectionViews.firstMatch : app.collectionViews.element(boundBy: pane)
    }

    /// Which of Home's two lists `list` is, while `reveal` or `assertNowhere` looks through them.
    private var pane = 0

    /// Home has two lists on the iPhone Duo's open display, side by side in landscape and one above the
    /// other when folded like a laptop. Every other screen has a navigation bar.
    var paneCount: Int {
        onIPhoneDuo && app.navigationBars.count == 0 && app.collectionViews.count == 2 ? 2 : 1
    }

    /// Scrolls until the element is fully on screen, clear of the navigation bar and the home indicator, so a tap lands on it.
    /// A List only keeps rows near the screen, so an element can exist and still be off screen: `isHittable` is not enough.
    /// Looks down the list first, then back up. Once the element exists, one drag moves it to the middle of the screen.
    /// Stops when two drags in a row don't move the element (an end of the list), and then accepts an element that is at least
    /// tappable. Not after one: on the iOS 26.5 runner a drag once moved nothing on a sheet that had room to scroll.
    @discardableResult
    func reveal(_ element: XCUIElement, maxSwipes: Int = 14, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let window = app.windows.firstMatch.frame
        // With the keyboard up, what it covers can't be tapped: the screen ends at its top.
        let top: CGFloat = 110, bottom = keyboardFrame.map { $0.minY - 8 } ?? window.maxY - 50
        // With two lists, a row its own list cuts off, as at the fold, isn't in place either.
        let lists = paneCount > 1 ? app.collectionViews.allElementsBoundByIndex.map(\.frame) : []
        func inPlace() -> Bool {
            guard element.exists else { return false }
            // The frame first: asking whether a far off-screen element is tappable can itself fail the test.
            let frame = element.frame
            return frame.minY >= top && frame.maxY <= bottom
                && !lists.contains { $0.intersects(frame) && (frame.minY < $0.minY - 1 || frame.maxY > $0.maxY + 1) }
                && element.isHittable
        }
        // With two lists, one that doesn't have the element doesn't move it, so the other one is next.
        let panes = inPlace() ? 0 : paneCount
        for index in 0..<panes {
            pane = index
            // With two lists, aim within this one: the middle of the window can lie outside it.
            var high = top, low = bottom
            if panes > 1 {
                let frame = list.frame
                high = max(top, frame.minY)
                low = min(bottom, frame.maxY)
            }
            let page = (low - high) * 0.8
            var lastFrame: CGRect?
            var stalls = 0
            var pagesDown = 0
            var turns = 0
            while !inPlace() && turns < 3 * maxSwipes {
                turns += 1
                if element.exists {
                    let frame = element.frame
                    stalls = frame == lastFrame ? stalls + 1 : 0
                    if stalls == 2 { break }
                    lastFrame = frame
                    // A row taller than the space lines up its top, so its first line is on screen.
                    let target = frame.height > low - high ? high + frame.height / 2 : (high + low) / 2
                    scroll(by: min(max(frame.midY - target, -page), page))
                } else if panes > 1 {
                    // Each list's ends are near, so turn around at one rather than drag on against it.
                    let down = pagesDown < maxSwipes
                    if !drag(by: down ? page : -page) {
                        if !down { break }
                        pagesDown = maxSwipes
                    } else if down {
                        pagesDown += 1
                    }
                } else if pagesDown < maxSwipes {
                    pagesDown += 1
                    scroll(by: page)
                } else {
                    scroll(by: -page)
                }
            }
            if inPlace() { break }
        }
        pane = 0
        XCTAssertTrue(element.exists && element.isHittable, "\(element) could not be scrolled into view", file: file, line: line)
        waitUntilStill(element)
        return element
    }

    /// Moves the list's content up by `distance` points (down for a negative one), with a slow drag that holds still at the end,
    /// so the list doesn't keep going. A swipe flings it, and on a small screen with large text a fling jumps right past a row.
    /// The drag starts near the edge it moves away from and covers at most 60% of the list, so it stays on screen.
    func scroll(by distance: CGFloat) {
        // Once: on the iPhone Duo finding it takes queries of its own.
        let list = self.list
        let limit = list.frame.height * 0.6
        let distance = min(max(distance, -limit), limit)
        // In the list's left margin, clear of the rows and buttons: a drag that starts on a button can press it. At
        // the largest text size, one from the middle pressed Computer or router on the Add a device sheet, which then
        // had no QR code to scroll to. At least 8 points from the screen's edge, where a
        // drag on a full-width list didn't scroll it.
        // On the iPhone Duo a sheet is narrower than the screen, and `list` can be the one behind it: its
        // navigation bar says where it starts. A drag left of that moves nothing.
        let bars = onIPhoneDuo ? app.navigationBars.allElementsBoundByIndex : []
        let x = max(list.frame.minX + 2, 8, (bars.last?.frame.minX ?? 0) + 8) - list.frame.minX
        // Above the keyboard when it's up: a drag that starts on a key moves nothing.
        var bottom = keyboardFrame.map { min(list.frame.maxY, $0.minY) } ?? list.frame.maxY
        // Nor does one on the bar Done is pinned in, which fills much of the Duo's lower pane.
        if onIPhoneDuo, app.navigationBars.count > 0 {
            let done = app.buttons.matching(NSPredicate(format: "identifier IN {'add.done', 'add.proxy.done'}")).firstMatch
            if done.exists { bottom = min(bottom, done.frame.minY - 8) }
        }
        let y = distance > 0 ? (bottom - list.frame.minY) * 0.8 : list.frame.height * 0.2
        let start = list.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: y))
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
        defer { pane = 0 }
        for index in 0..<paneCount {
            pane = index
            // Most screens fit, and two page-long drags that hit both ends took about 11 s a call. Short ones say the same,
            // but not with the keyboard up: a drag up starts on it, and a short one lifts on a key and types it.
            if !app.keyboards.firstMatch.exists, !drag(by: 40), !drag(by: -40) { continue }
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
    }

    /// Scrolls the list and says whether it moved. At an end it doesn't, or a screen without a list.
    private func drag(by distance: CGFloat) -> Bool {
        let list = self.list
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

    /// From the main screen to the Settings sheet, through the ⋯ button.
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
    /// after the screen it goes back to. On iOS 27 it can say only Back (seen on the iPhone 18 Pro),
    /// and on the iPhone Duo it floats beside the screen, outside the bar: both have the identifier
    /// BackButton. That fallback waits for BackButton to go, so it's only for going back to a
    /// screen without a back button: Home, or the first screen of a sheet.
    func goBack(to title: String, file: StaticString = #filePath, line: UInt = #line) {
        let inBar = app.navigationBars.buttons[title]
        let back = inBar.exists ? inBar : app.buttons["BackButton"]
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
        // Above the bar: scrolled past it, on a sheet up to the dimmed screen behind.
        guard frame.intersects(bar.frame) else { return frame.maxY <= bar.frame.minY }
        let mine = element.identifier.isEmpty
            ? bar.descendants(matching: .any).matching(NSPredicate(format: "label == %@", element.label))
            : bar.descendants(matching: .any).matching(identifier: element.identifier)
        return mine.count == 0
    }

    /// The keyboard covers the bottom of the screen, so the audit reads whatever is behind it.
    private func underKeyboard(_ element: XCUIElement) -> Bool {
        keyboardFrame.map { element.frame.intersects($0) } ?? false
    }

    /// Where the keyboard is, or nil when it's down. From `snapshot()`, which throws when a closing keyboard has gone since `exists`;
    /// `frame` fails the test instead ("No matches found for … Keyboard" in `testBackUpAtALargeTextSize`, iOS 26.5 runner).
    /// `exists` first: `snapshot()` retries for 2 s when there's no keyboard, and alone it made the suite run 35% longer, past the job's 4 hours.
    var keyboardFrame: CGRect? {
        let keyboard = app.keyboards.firstMatch
        guard keyboard.exists else { return nil }
        return try? keyboard.snapshot().frame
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
                // measured again from the screen's pixels, and let through only if every colour its text is
                // drawn in reads at 4.5:1, see `ContrastReading.weakestText`: a faint word next to ink still fails.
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
        guard let px = pixels(of: element, inset: 0.25) else { return 0 }
        var counts: [UInt32: Int] = [:]
        for c in px.colours { counts[c, default: 0] += 1 }
        guard let fill = counts.max(by: { $0.value < $1.value })?.key else { return 0 }
        return counts.filter { $0.value >= px.colours.count / 100 }.keys.map { ContrastReading.contrast($0, fill) }.max() ?? 1
    }

    /// The weakest contrast of the colours an element's text is drawn in, from the screen's pixels over
    /// the whole element, see `ContrastReading.weakestText`.
    func weakestTextContrast(of element: XCUIElement) -> Double? {
        guard let px = pixels(of: element, inset: 0) else { return nil }
        return ContrastReading.weakestText(px.colours, width: px.width, height: px.height)
    }

    /// The element's pixels on the screen, inside `inset` (a fraction of its size) from each edge.
    private func pixels(of element: XCUIElement, inset: CGFloat) -> (colours: [UInt32], width: Int, height: Int)? {
        guard let image = screenImage() else { return nil }
        let scale = CGFloat(image.width) / app.windows.firstMatch.frame.width
        let f = element.frame
        let middle = CGRect(x: (f.minX + f.width * inset) * scale, y: (f.minY + f.height * inset) * scale,
                            width: f.width * (1 - 2 * inset) * scale, height: f.height * (1 - 2 * inset) * scale).integral
        guard let crop = image.cropping(to: middle), let colours = ContrastReading.pixels(crop) else { return nil }
        return (colours, crop.width, crop.height)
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
