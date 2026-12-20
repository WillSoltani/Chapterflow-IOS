import XCTest

/// Drives the real central loop for the WP-JOURNEY-01 hermetic journeys.
///
/// This file is the robot's **core vocabulary**: the fixture strings, the
/// bounded waiting primitive, the budget check, and the two interactions every
/// surface is driven through. The surfaces themselves live next to it —
/// `JourneyRobot+Catalog.swift` (Discover → Detail),
/// `JourneyRobot+Reader.swift` (the reading surface and its position) and
/// `JourneyRobot+Annotations.swift` (notes and the highlights list) — so that
/// adding a surface adds a file rather than lengthening this one.
///
/// Every wait in these files is a **bounded expectation that fails on timeout**.
/// There is no `sleep`, no unbounded gate, and — critically — no helper that
/// silently does nothing when its target never appears. `AppRobot.tapBook` does
/// exactly that (`Support/AppRobot.swift:63`: `if match.waitForExistence { tap }`),
/// which is why a suite built on it can go green having tapped nothing; this
/// robot fails instead.
///
/// It also never selects content by position. Books are reached by filtering the
/// catalog to a known title, so a catalog re-ordering cannot change which book a
/// journey opened.
///
/// Main-actor isolated because every member here drives `XCUIApplication` /
/// `XCUIElement`, which the Xcode 26 SDK isolates to the main actor, and the
/// XCTest cases that own the robot are `@MainActor` for the same reason. The
/// isolation is declared rather than assumed so the compiler — not a comment —
/// is what keeps the driving on the executor the SDK requires. The extensions
/// in `JourneyRobot+Catalog/Reader/Annotations/IPad.swift` inherit it.
@MainActor
struct JourneyRobot {
    let app: XCUIApplication
    /// The journey's wall-clock bound. Checked before every wait and every
    /// interaction so an unresponsive app fails here rather than inside XCTest's
    /// own multi-minute interaction retries.
    let budget: JourneyBudget
    /// The note body for this run, unique per test — see
    /// ``JourneyTestCase/noteBody``.
    let noteBody: String

    // MARK: - Fixture vocabulary
    //
    // Kept next to the flow that asserts on it. These strings come from
    // `ChapterFlow/TestSupport/CFStubJourneyFixtures.swift`.

    static let bookTitle = "Atomic Habits"
    static let otherBookTitle = "Deep Work"
    static let chapterTitle = "The Surprising Power of Atomic Habits"
    static let readerParagraph =
        "Atomic journey paragraph: small habits compound remarkably over time."
    /// The first key-takeaway card. It sits after the "Key Takeaways" heading,
    /// so in paginated mode it is the start of page two — i.e. it is on screen
    /// only once the reader has really been moved off the chapter opening.
    static let firstTakeaway =
        "Atomic journey takeaway one: a 1% gain is invisible on the day it is made."
    /// The chapter's **last** block. `ReaderContentBuilder` emits the reflection
    /// prompts last (… → recap → activation → self-check → reflect), and this is
    /// the third and final one, so it is the text that has to still be on screen
    /// once the reading column has run out of scroll — the end of the chapter as
    /// the reader sees it.
    static let lastChapterBlock = "Atomic journey reflection three."

    // MARK: - A production constant this target cannot import

    /// `ReaderEndGutter.readingLineMargin`, in points.
    ///
    /// The end-of-chapter gutter brings the last block to rest **one margin
    /// above** the reading line, and the position rule wants a block to
    /// *straddle* that line — so the guarantee that a chapter's tail can be read
    /// carries a precondition: the last block must be **taller than this**.
    /// Shorter, and it comes to rest wholly above the line and is never
    /// reported, so the reader can never reach 100 percent no matter how far
    /// they scroll.
    ///
    /// A UI test runs in its own process against the installed app and cannot
    /// import `ReaderFeature`, so the number is carried here rather than asked
    /// for. The two copies are interlocked from the other side:
    /// `ReaderEndGutterTests.theMarginIsTheNumberTheJourneyChecksAgainst` fails
    /// — naming this property — if the margin ever changes.
    static let readingLineMarginPoints: CGFloat = 12

    // MARK: - Bounded waiting

    /// Waits until `condition` holds, failing the test when it does not.
    ///
    /// The only synchronisation primitive this file uses. It cannot hang: the
    /// waiter returns `.timedOut` and the assertion fails.
    ///
    /// On a timeout the whole element hierarchy is kept as an attachment on the
    /// running test (the failure message carries only its first 6000
    /// characters), and `onTimeout`, when given, is evaluated **after** the wait
    /// has failed — so the facts it reports describe the screen at the moment
    /// of the timeout, not the moment the wait began.
    @discardableResult
    func waitUntil(
        _ description: String,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: @escaping () -> Bool,
        onTimeout timeoutFacts: (() -> String)? = nil
    ) -> Bool {
        guard checkBudget(description, file: file, line: line) else { return false }
        if condition() { return true }
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in condition() },
            object: nil
        )
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        if result != .completed {
            // A journey that fails must say what was actually on screen, or the
            // next reader has to reproduce it to learn anything.
            let facts = timeoutFacts.map { "\($0())\n" } ?? ""
            let hierarchy = app.debugDescription
            keepHierarchy(hierarchy, named: "hierarchy at timeout: \(description)")
            XCTFail(
                "Timed out after \(Int(timeout))s waiting for: \(description)\n"
                    + facts
                    + "On screen was:\n\(String(hierarchy.prefix(6000)))",
                file: file,
                line: line
            )
        }
        return result == .completed
    }

    /// Adds the uncut element hierarchy to the running test as an attachment
    /// the result bundle keeps even when the test is not otherwise recorded.
    private func keepHierarchy(_ hierarchy: String, named name: String) {
        let attachment = XCTAttachment(string: hierarchy)
        attachment.name = name
        attachment.lifetime = .keepAlways
        XCTContext.runActivity(named: name) { $0.add(attachment) }
    }

    /// Fails the journey when its wall-clock budget is spent.
    ///
    /// Called before every wait and every interaction. Returns `false` after
    /// failing so the caller stops rather than entering another XCUI
    /// interaction, each of which can cost minutes against a stalled app.
    @discardableResult
    func checkBudget(
        _ step: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        guard budget.isExhausted else { return true }
        XCTFail(
            "Journey exceeded its \(Int(budget.limit))s budget "
                + "(\(Int(budget.elapsed))s elapsed) at: \(step)\n"
                + "On screen was:\n\(String(app.debugDescription.prefix(6000)))",
            file: file,
            line: line
        )
        return false
    }

    // MARK: - Interactions

    /// Waits for `element` to be hittable, then taps it. Fails if it never is —
    /// a tap that did not happen must never be mistaken for a tap that did.
    func tap(
        _ element: XCUIElement,
        _ description: String,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard waitUntil(
            "\(description) to be hittable",
            timeout: timeout,
            file: file,
            line: line,
            { element.exists && element.isHittable }
        ) else { return }
        guard checkBudget("tapping \(description)", file: file, line: line) else { return }
        element.tap()
    }

    /// Waits for `element`, then delivers **two** taps as one gesture.
    ///
    /// Used where the point of the step is that a second interaction really
    /// landed: `doubleTap()` cannot decay into a single tap the way a guarded
    /// second `tap()` can, and the two touches fall inside the system double-tap
    /// interval, so the second necessarily arrives while the first one's
    /// presentation is still animating in.
    func doubleTap(
        _ element: XCUIElement,
        _ description: String,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard waitUntil(
            "\(description) to be hittable",
            timeout: timeout,
            file: file,
            line: line,
            { element.exists && element.isHittable }
        ) else { return }
        guard checkBudget("double-tapping \(description)", file: file, line: line) else { return }
        element.doubleTap()
    }

    // MARK: - Refresh

    /// Pulls the current scrolling surface down far enough to trigger its
    /// `refreshable` action.
    ///
    /// The reader-driven way to make a screen re-read its own state. Used where
    /// a journey must assert on a value the screen recomputes on refresh rather
    /// than on one it happened to publish mid-flight.
    func pullToRefresh(file: StaticString = #filePath, line: UInt = #line) {
        guard checkBudget("pulling to refresh", file: file, line: line) else { return }
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        start.press(forDuration: 0.1, thenDragTo: end)
    }

    // MARK: - Shell

    /// The five names the shell publishes for its primary tabs.
    ///
    /// One list, shared with `IPadContextJourneyTests`, so a renamed tab cannot
    /// leave one file asserting on a name the other has stopped using.
    static let primaryTabTitles = ["Home", "Library", "Reviews", "Profile", "Settings"]

    /// The control that selects a primary tab, wherever this size class puts it.
    ///
    /// The shell is one `TabView(.sidebarAdaptable)`, and the *same* five tabs
    /// are published by iOS as two different accessibility shapes: a `TabBar`
    /// containing buttons on iPhone, and — measured on iPad Pro 11-inch (M5) /
    /// iOS 26.5 — a plain row of buttons beside a `Toggle sidebar` control at
    /// regular width, with **no `TabBar` element at all**.
    ///
    /// So a locator written as `app.tabBars.buttons[...]` is not a locator for
    /// the app's tabs, it is a locator for the iPhone layout of them: every
    /// journey built on it was silently iPhone-only, and on iPad it waited out
    /// its full timeout against a shell that was on screen and working.
    /// Resolving the tab bar first keeps the iPhone path exactly as it was.
    /// It resolves to a control the user can actually hit, not merely to the
    /// first element carrying the label: an app-wide key-command host, an
    /// off-screen row or a decorative label can all share a tab's name, and
    /// tapping one of those is a tap that goes nowhere.
    func primaryTabControl(_ title: String) -> XCUIElement {
        let inTabBar = app.tabBars.buttons[title]
        if inTabBar.exists { return inTabBar }
        let named = app.buttons.matching(NSPredicate(format: "label == %@", title))
        return named.allElementsBoundByIndex.first { $0.isHittable } ?? named.firstMatch
    }

    /// Waits for the app to reach its tab shell, in whichever shape this device
    /// publishes it.
    ///
    /// The tab bar is still tried first, so on a device that publishes one this
    /// is the gate it always was. The second disjunct exists because at regular
    /// width there is **no `TabBar` element at all** — waiting for one there is
    /// waiting for something the shell will never publish.
    ///
    /// It asks for **two** hittable primary tabs rather than one, and that is
    /// the difference between a shell signature and a label. A single button
    /// carrying a tab's name is not evidence of the shell: this app has been
    /// measured publishing six of them from a zero-opacity key-command host
    /// (see `IPadContextJourneyTests.testTheKeyboardShortcutHostIsNotInThe`
    /// `AccessibilityTree`), and any screen may carry one "Library" call to
    /// action. Requiring two distinct tab names, each resolving to a control a
    /// user could hit, makes the set of screens that can satisfy this gate by
    /// accident strictly smaller — it does not make it provably empty, and no
    /// lane here proves that.
    ///
    /// The earlier form of this fallback accepted `primaryTabControl("Library")`
    /// `.exists`, which is weaker than the tab-bar gate it was added beside:
    /// `primaryTabControl` falls back to `firstMatch` when nothing is hittable,
    /// so an **untouchable** phantom satisfied it. Measured on iPhone 17 Pro,
    /// 2026-08-14: it returned at t = 3.5 s against a "Library" button while
    /// `TabBar` did not yet exist, i.e. it changed iPhone behaviour in a file
    /// every committed journey suite shares.
    func waitForShell(file: StaticString = #filePath, line: UInt = #line) {
        waitUntil("the tab shell to appear", timeout: 60, file: file, line: line) {
            self.app.tabBars.firstMatch.exists || self.publishesPrimaryTabRow()
        }
    }

    /// Whether at least two distinct primary tabs are on screen as controls the
    /// user could hit — the regular-width shell's signature.
    ///
    /// Short-circuits at two so the poll costs at most two element queries once
    /// the shell is up.
    private func publishesPrimaryTabRow() -> Bool {
        var found = 0
        for title in Self.primaryTabTitles {
            let named = app.buttons.matching(NSPredicate(format: "label == %@", title))
            guard named.allElementsBoundByIndex.contains(where: { $0.isHittable }) else {
                continue
            }
            found += 1
            if found >= 2 { return true }
        }
        return false
    }
}
