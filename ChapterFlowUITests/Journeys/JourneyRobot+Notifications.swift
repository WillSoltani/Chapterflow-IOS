import XCTest

/// Settings → Notification Preferences, and Home → notification inbox
/// (W5-NOTIFY-PUSH).
///
/// Split out of ``JourneyRobot`` like the other surfaces; the waiting and budget
/// vocabulary lives in `JourneyRobot.swift`.
extension JourneyRobot {

    /// Opens Settings, then Notification Preferences, and waits until the
    /// preference rows the server's answer produced are drawn.
    func openNotificationPreferences(file: StaticString = #filePath, line: UInt = #line) {
        tap(primaryTabControl("Settings"), "the Settings tab", file: file, line: line)
        waitUntil("the Settings screen", timeout: 30, file: file, line: line) {
            self.app.navigationBars["Settings"].exists
        }
        let link = app.buttons["Open notification preferences"]
        scrollUntilHittable(link, "the Notification Preferences row", file: file, line: line)
        tap(link, "the Notification Preferences row", file: file, line: line)
        waitUntil("the Notification Settings screen", timeout: 30, file: file, line: line) {
            self.app.navigationBars["Notification Settings"].exists
        }
    }

    /// The switch whose accessibility label names its preference and state, for
    /// example `"Quiet hours on"`.
    func preferenceSwitch(_ label: String) -> XCUIElement {
        app.switches[label]
    }

    /// Flips a Form switch by tapping its control (a tap on the row's label does
    /// not toggle it), once the row has stopped
    /// moving: a tap that lands while a swipe's scroll is still decelerating only
    /// stops the scroll.
    func flip(_ toggle: XCUIElement, _ description: String, file: StaticString = #filePath, line: UInt = #line) {
        guard waitUntil("\(description) to be hittable", file: file, line: line, { toggle.exists && toggle.isHittable })
        else { return }
        // XCUI counts a row under the floating tab bar as hittable, but a tap
        // there lands on the bar: scroll until the row clears it.
        let bar = app.tabBars.firstMatch
        for _ in 0..<4 where bar.exists && toggle.frame.maxY > bar.frame.minY {
            guard checkBudget("scrolling \(description) clear of the tab bar", file: file, line: line) else { return }
            app.swipeUp()
        }
        var previous = CGRect.null
        guard waitUntil("\(description) to stop moving", timeout: 10, file: file, line: line, {
            let frame = toggle.frame
            defer { previous = frame }
            return frame == previous
        }), checkBudget("flipping \(description)", file: file, line: line) else { return }
        // The row's own switch control when it is exposed, else the row's trailing edge.
        let control = toggle.switches.firstMatch
        if control.exists && control.isHittable {
            control.tap()
        } else {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        }
    }

    /// Opens the notification inbox from the Home toolbar bell.
    func openNotificationInbox(file: StaticString = #filePath, line: UInt = #line) {
        tap(primaryTabControl("Home"), "the Home tab", file: file, line: line)
        let bell = app.buttons["Open notification inbox"]
        tap(bell, "the notification inbox bell", timeout: 30, file: file, line: line)
        waitUntil("the notification inbox", timeout: 30, file: file, line: line) {
            self.app.navigationBars["Notifications"].exists
        }
    }

    /// A row of the inbox, by the title the server sent.
    func inboxRow(titled title: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", title))
            .firstMatch
    }

    /// The inbox's Load More control.
    var inboxLoadMore: XCUIElement {
        app.buttons["notifications.loadMore"]
    }

    /// Swipes the current screen down (toward its top) until `element` is
    /// hittable, at most eight times, and fails the journey if it never is.
    func scrollDownUntilHittable(
        _ element: XCUIElement,
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for _ in 0..<8 {
            if element.exists && element.isHittable { return }
            guard checkBudget("scrolling to \(description)", file: file, line: line) else { return }
            app.swipeDown()
        }
        waitUntil("\(description) to be on screen", timeout: 5, file: file, line: line) {
            element.exists && element.isHittable
        }
    }

    /// Swipes the current screen up until `element` is hittable, at most eight
    /// times, and fails the journey if it never becomes so.
    func scrollUntilHittable(
        _ element: XCUIElement,
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for _ in 0..<8 {
            if element.exists && element.isHittable { return }
            guard checkBudget("scrolling to \(description)", file: file, line: line) else { return }
            app.swipeUp()
        }
        waitUntil("\(description) to be on screen", timeout: 5, file: file, line: line) {
            element.exists && element.isHittable
        }
    }
}
