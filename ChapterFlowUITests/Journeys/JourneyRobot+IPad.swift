import XCTest

/// The iPad context a journey runs in: the window it is laid out in, the
/// orientation it is held at, the regular-width chrome only iPad has, and the
/// hardware keyboard.
///
/// Split out of ``JourneyRobot`` in the same way the reader and annotation
/// vocabularies are, so the iPad surface can grow without lengthening the core
/// robot. Every helper here obeys the same two rules as the rest of the robot:
/// it is bounded by ``JourneyRobot/waitUntil(_:timeout:file:line:_:)`` or by the
/// journey budget, and it never silently does nothing — an interaction that did
/// not land fails the journey rather than passing as one that did.
extension JourneyRobot {

    // MARK: - The window the app is actually laid out in

    /// The width, in points, of the window the app is currently laid out in.
    ///
    /// The one honest signal that a rotation, a split or a Stage Manager resize
    /// really reached the app: `XCUIDevice.orientation` is a request to the
    /// simulator, and an app that ignored it would leave this number unchanged.
    var windowWidth: CGFloat {
        let window = app.windows.firstMatch
        return window.exists ? window.frame.width : 0
    }

    // MARK: - The shell's tabs, in either shape

    /// A primary tab as the iPad shell publishes it: a tab-bar button in
    /// portrait, or — in landscape, where `.sidebarAdaptable` shows a sidebar —
    /// a sidebar row, which XCUI reports as a **cell**, not a button. Measured on
    /// iPad Pro 13-inch (M5) at `46ba9f7`: in landscape the five tabs were cells
    /// at x 26–264 and no button carried a tab's name, which is why
    /// ``primaryTabControl(_:)`` alone timed out there.
    func shellTabControl(_ title: String) -> XCUIElement {
        let button = primaryTabControl(title)
        if button.exists && button.isHittable { return button }
        let rows = app.cells.matching(NSPredicate(format: "label == %@", title))
        return rows.allElementsBoundByIndex.first { $0.isHittable } ?? button
    }

    // MARK: - Pushed screens

    /// The first hittable button whose label begins with `prefix`, re-resolved
    /// on every call (a screen pushed over another leaves the one behind in the
    /// tree, but not hittable).
    func hittableButton(labelBeginningWith prefix: String) -> () -> XCUIElement {
        {
            let matches = self.app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix))
            return matches.allElementsBoundByIndex.first { $0.isHittable } ?? matches.firstMatch
        }
    }

    /// The Back control of the screen titled `title`, which returns to `previous`.
    func backButton(in title: String, to previous: String) -> XCUIElement {
        let bar = app.navigationBars[title]
        let named = bar.buttons[previous]
        return named.exists ? named : bar.buttons.element(boundBy: 0)
    }

    // MARK: - Orientation

    /// Rotates the device and waits for the app's own layout to follow.
    ///
    /// The wait is on the **window width changing**, not on the orientation
    /// having been set: setting `XCUIDevice.shared.orientation` returns
    /// immediately and says nothing about whether the app re-laid out, so a
    /// journey that asserted straight afterwards would be asserting against the
    /// old geometry. It fails rather than hangs — `waitUntil` is bounded.
    func rotate(
        to orientation: UIDeviceOrientation,
        named description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard checkBudget("rotating to \(description)", file: file, line: line) else { return }
        let widthBefore = windowWidth
        XCUIDevice.shared.orientation = orientation
        waitUntil(
            "the app to re-lay out in \(description) — its window was "
                + "\(Int(widthBefore)) pt wide and has not changed",
            timeout: 30,
            file: file,
            line: line
        ) {
            self.windowWidth > 0 && self.windowWidth != widthBefore
        }
    }

    // MARK: - Hardware keyboard

    /// How long after a launch the simulator keeps hardware key events with
    /// SpringBoard. Measured on iPad Pro 13-inch (M5) / iOS 26.5 at `f393794`
    /// plus uncommitted probes (P1–P7, W6-IPAD-LIBRARY): no ⌘ press made
    /// ≤ 3.94 s after the test started (≈ 1 s after the shell appeared) ran the
    /// app's command — backboardd routed it to SpringBoard's `keyboardFocus`
    /// (`KCMD: match in pid:<SpringBoard>`, logged in P6) — 12 of 12, with the commands forced enabled,
    /// the menu rebuilt, the orientation set before launch, a tap first, or
    /// `activate()` first; every press ≥ 4.16 s reached the app's command — 8 of 8.
    static let keyboardFocusHandoff: TimeInterval = 3

    /// Waits out the simulator's keyboard-focus handoff after a launch, so the
    /// first ⌘ press reaches the app rather than SpringBoard. A fixed, bounded
    /// precondition (no condition to poll exists: the focused application is
    /// not exposed to XCUI) — it changes no assertion and no timeout; what a
    /// press inside that window does on a physical iPad is a W9 device item.
    func awaitKeyboardFocusHandoff(file: StaticString = #filePath, line: UInt = #line) {
        guard checkBudget("waiting for the keyboard-focus handoff", file: file, line: line) else { return }
        Thread.sleep(forTimeInterval: Self.keyboardFocusHandoff)
    }

    /// Presses a Command-key shortcut on the hardware keyboard.
    ///
    /// `typeKey` delivers a real HID key event to the app, so a shortcut that is
    /// not registered simply does nothing — which is exactly the failure this
    /// exists to expose. The caller supplies the bounded expectation for what
    /// the shortcut was supposed to do.
    func pressCommand(
        _ key: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard checkBudget("pressing ⌘\(key.uppercased())", file: file, line: line) else { return }
        app.typeKey(key, modifierFlags: .command)
    }

    // MARK: - The reader's regular-width contents sidebar

    /// The reader's Table of Contents control, in its own toolbar.
    var tableOfContentsButton: XCUIElement {
        app.buttons["Table of Contents"]
    }

    /// The header of the contents column `ReaderView` mounts **beside** the
    /// reading column at regular width (`TableOfContentsView(isSheet: false)`).
    ///
    /// Its presence is what tells an iPad journey it got the sidebar rather than
    /// the compact sheet, which is a different layout of the same content.
    var readerContentsSidebarHeader: XCUIElement {
        app.staticTexts["Contents"]
    }

    /// Opens the reader's contents beside the chapter — the regular-width
    /// layout change this package exists to keep the reader's place across.
    func openReaderContents(file: StaticString = #filePath, line: UInt = #line) {
        tap(
            tableOfContentsButton,
            "the reader's Table of Contents button",
            file: file,
            line: line
        )
        waitUntil(
            "the reader's contents to appear beside the chapter",
            file: file,
            line: line
        ) {
            self.readerContentsSidebarHeader.exists
        }
    }

    /// Puts the reader's contents away again.
    ///
    /// Driven through the reader's own controls, because that is the only way an
    /// iPad reader has: at regular width the contents are a sidebar, not a
    /// sheet, so there is no Done button and no swipe-to-dismiss. Whichever
    /// control the product offers, this asserts the contents actually left the
    /// screen rather than that a tap was delivered.
    func closeReaderContents(file: StaticString = #filePath, line: UInt = #line) {
        let dismiss = app.buttons["Hide Contents"]
        let control = dismiss.exists ? dismiss : tableOfContentsButton
        tap(control, "the reader's control for putting the contents away", file: file, line: line)
        waitUntil(
            "the reader's contents to leave the screen — an iPad reader has no "
                + "other way to get the reading column back",
            file: file,
            line: line
        ) {
            !self.readerContentsSidebarHeader.exists
        }
    }

    // MARK: - Holding an invariant open

    /// Requires `condition` to hold **continuously** for `duration`, failing at
    /// the first sample where it does not.
    ///
    /// A single read taken straight after a layout change is a race, not a
    /// measurement: SwiftUI can still be settling, and the wrong value that a
    /// regression produces may arrive a frame later. `waitUntil` is the wrong
    /// tool for the opposite reason — it passes the moment the condition is
    /// true once, so it cannot express "and it never stopped being true".
    ///
    /// Bounded by construction: the loop ends at its own deadline whatever
    /// happens, so it fails or returns but never hangs. The 0.25 s step is a
    /// **sampling interval** inside that window, not a synchronisation wait.
    func requireHolds(
        _ description: String,
        for duration: TimeInterval = 3,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) {
        guard checkBudget("holding: \(description)", file: file, line: line) else { return }
        let deadline = Date().addingTimeInterval(duration)
        repeat {
            if !condition() {
                XCTFail(
                    "Stopped holding after "
                        + "\(String(format: "%.1f", duration - deadline.timeIntervalSinceNow))s: "
                        + "\(description)\nOn screen was:\n"
                        + "\(String(app.debugDescription.prefix(6000)))",
                    file: file,
                    line: line
                )
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
    }
}
