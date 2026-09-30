import XCTest

/// WP-IPAD-02 — the iPad lane.
///
/// ChapterFlow ships `TARGETED_DEVICE_FAMILY = "1,2"`, so "runs on iPad" is a
/// claim the product makes on the App Store. These journeys interrogate that
/// claim through the doors an iPad user actually uses and nothing else: a
/// hardware keyboard, a rotation, and the regular-width chrome that only exists
/// on iPad. They are **product assertions** — each one requires what the app
/// already says it does — so a failure here is a defect, never a missing
/// affordance.
///
/// ## Applicability, not a defect skip
///
/// Every journey below is about a context that exists only on iPad: `⌘`-key
/// shortcuts are hosted by `IPadKeyboardShortcutsView`, and the reader's
/// contents *sidebar* only exists at regular width. On an iPhone simulator
/// there is no such surface to assert against, so these skip with the idiom
/// named. That is the distinction a defect skip draws from the other side: this
/// means "this device is not the subject", not "the subject is broken" — and a
/// defect skip names a reproducible defect, so it goes when the defect does.
///
/// ## What was failing when this file was written
///
/// Measured on iPad Pro 11-inch (M5) / iOS 26.x, `-parallel-testing-enabled NO`,
/// reset account state, at base `d9f92d0`:
///
/// - `testCommandNumberShortcutsReachThePrimaryTabs` and
///   `testCommandFOpensTheSearchItIsNamedFor` both failed: the app defines
///   ⌘1–⌘5 and ⌘F in `IPadKeyboardShortcutsView`, and that view was mounted
///   **nowhere**, so every one of the six shortcuts was inert on a real iPad
///   keyboard. `⌘F`'s button was additionally labelled "Search" while doing
///   nothing but selecting the Library tab — a control that appears to do
///   something must actually do it (AGENTS §3, §14). ⌘F's routing was fixed and
///   the host was mounted; the mounting was then **reversed**, because it puts
///   six activatable duplicates of the tabs into the accessibility tree on
///   every idiom and no removal technique tried takes — see
///   ``testTheKeyboardShortcutHostIsNotInTheAccessibilityTree()`` and
///   ``skipBlockedByIntermittentTabSelection()``. The app ships no ⌘ shortcuts.
/// - `testTheContentsSidebarCanBeClosedAgain` failed, and the WP-IPAD-02 re-gate
///   established that it failed **before reaching its subject**: a tap on a
///   catalog card did not open the book, so no iPad journey reached the reader.
///   That was the card's hit area (W1-CATALOG-CONTRACT), and
///   ``testTappingACatalogCardOpensBookDetail()`` now holds the catalog tap.
///
///   The defect it was written for is nonetheless real and is a **code** fact,
///   not a measurement: `ReaderToolbar.tocButton` only ever wrote
///   `isToCPresented = true`. On iPhone that is harmless — the contents are a
///   sheet, and the sheet's own Done button writes the `false`. At regular width
///   they are a *sidebar* with no Done button and no dismiss gesture
///   (`ReaderView.loadedView`, `TableOfContentsView(isSheet: false)`), so an
///   iPad reader who opened the contents could not get them off the screen for
///   the rest of the reading session. The fix is enforced by
///   `ChapterNavToCPresentationTests` in ReaderFeature, which is a unit proof of
///   the state the control writes and NOT a proof that the control is wired to
///   it on iPad. That end-to-end proof is what this file still owes.
final class IPadContextJourneyTests: JourneyTestCase {

    override func setUp() async throws {
        try await super.setUp()
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() async throws {
        // Orientation is simulator-wide state, so a journey that left the device
        // in landscape would silently change the context every later test runs
        // in. (`async` fixture pair — see ``CFUITestCase/setUp()``.)
        XCUIDevice.shared.orientation = .portrait
        try await super.tearDown()
    }

    /// Stops a journey whose subject does not exist on this device.
    private func requireIPad() throws {
        try XCTSkipUnless(
            UIDevice.current.userInterfaceIdiom == .pad,
            """
            WP-IPAD-02 journey — the subject is the iPad context (hardware \
            keyboard shortcuts, regular-width reader chrome, rotation between \
            two usable widths). This lane ran on \
            \(UIDevice.current.userInterfaceIdiom == .phone ? "iPhone" : "another idiom"), \
            where that context does not exist. Run it with a destination such \
            as 'platform=iOS Simulator,name=iPad Pro 11-inch (M5)' — \
            scripts/ipad-ui-lane.sh does exactly that.
            """
        )
    }

    /// Flip to `true` to run the journeys blocked by `IPAD-KEYCOMMAND-UNPROVEN`.
    ///
    /// These now fail by construction: the shortcut host is unmounted, so the
    /// app registers no ⌘ shortcuts at all. They are kept because the assertions
    /// are the ones the app owes if it ever advertises the keys again, and the
    /// gate below carries the whole reason it does not.
    static let runsJourneyBlockedByIntermittentTabSelection = false

    /// Skips the ⌘-number journey, naming the defect and its measurement.
    ///
    /// Never used to skip something that merely fails: this is reproduced,
    /// bounded and routed, and the journey below is preserved exactly as it
    /// would run so that re-enabling it is one constant rather than a rewrite.
    private func skipBlockedByIntermittentTabSelection() throws {
        guard !Self.runsJourneyBlockedByIntermittentTabSelection else { return }
        throw XCTSkip(
            """
            BLOCKED by IPAD-KEYCOMMAND-UNPROVEN (docs/ios/IPAD-SUPPORT.md) — the app \
            deliberately ships NO ⌘ shortcuts, so there is no key here to press.

            What is ESTABLISHED. `IPadKeyboardShortcutsView` is mounted \
            nowhere, so all six shortcuts are inert — a code fact, not a \
            measurement. It was mounted during WP-IPAD-02, and ⌘F reached the \
            Search screen and ⌘2 reached the Library screen on some runs \
            afterwards, which they could not have done before. The mounting was \
            then reversed: it puts six activatable duplicates of the five tabs \
            into the accessibility tree on every iOS idiom and no removal \
            technique tried takes, which is a measured harm bought with an \
            unproven benefit. See \
            testTheKeyboardShortcutHostIsNotInTheAccessibilityTree, which fails \
            if the host comes back.

            What was NOT established while it WAS mounted, and is the other half of why \
            it is not. On an APP-ONLY reinstall (the runner was NOT removed — the id in \
            use was wrong, see below) ⌘F and ⌘2 BOTH timed out at 15 s, iPad Pro 11-inch \
            (M5) / iOS 26.5. Across all runs ⌘F passed twice and failed three times with \
            the host unchanged. Two causes are in play and this package did not separate \
            them: key-command delivery from XCUI to this destination may itself be \
            unreliable, and — the stronger signal — an action whose ONLY effect is \
            writing `selectedTab` was seen not to change the displayed tab while ⌘F, \
            which writes the same `selectedTab` and ALSO pushes a route, landed. A probe \
            shortcut on a letter key (⌘L, same action) failed the same way, so the \
            system's own ⌘-digit handling is not the explanation.

            Do NOT cite the second signal as a diagnosed defect; it is a lead. If it \
            holds it is the navigation owner's, not the shortcut host's, and it is not \
            keyboard-only: every deep link that selects a tab without pushing a \
            destination (chapterflow://reviews, chapterflow://profile — \
            AppRouter.consumeNavigationRequest) writes exactly the same way. Routed to \
            the WP-NAV-02 / WP-ARCH-02 line with that surface named and that caveat \
            attached.

            An earlier round of measurements on this journey was taken against \
            a STALE test bundle (xcodebuild recompiled the file without \
            reinstalling the runner) and has been discarded. scripts/ipad-ui-lane.sh \
            now removes both bundles itself, so a LANE run is fresh; by hand — and \
            note the runner id, since ChapterFlowUITests.xctrunner, printed here \
            before, is not a bundle this project builds:
              xcrun simctl uninstall <udid> com.chapterflow.ios
              xcrun simctl uninstall <udid> com.chapterflow.ios.uitests.xctrunner

            To reproduce: set `runsJourneyBlockedByIntermittentTabSelection = \
            true` here and run scripts/ipad-ui-lane.sh.
            """
        )
    }

    // MARK: - The catalog at regular width

    /// A tap on a book card in the Library catalog opens Book Detail for that
    /// book, and a tap on the card's bookmark does not.
    ///
    /// `tap()` lands on the centre of the card, which at iPad widths is the
    /// empty run between the text and the bookmark: until the card's whole row
    /// was its hit area, that tap did nothing here and on iPhone 17 Pro Max
    /// (docs/ios/IPAD-SUPPORT.md, "The catalog opens a book"). The bookmark is
    /// found by frame, inside this card, so it cannot be another card's.
    func testTappingACatalogCardOpensBookDetail() throws {
        try requireIPad()
        let title = JourneyRobot.bookTitle
        robot.waitForShell()
        robot.tap(robot.primaryTabControl("Library"), "the Library tab")
        let card = robot.bookCard(titled: title)
        robot.waitUntil("the Library catalog to show \(title)") { card.exists && card.isHittable }

        let bookmark = try XCTUnwrap(
            app.buttons.matching(identifier: "bookmark").allElementsBoundByIndex.first {
                card.frame.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY))
            },
            "the \(title) card offers a bookmark (the saved set is confirmed by the stub)"
        )
        robot.tap(bookmark, "the \(title) card's bookmark")
        robot.requireHolds("Book Detail to stay closed — the bookmark saves, it does not open the book") {
            !self.app.navigationBars[title].exists
        }

        robot.tap(card, "the \(title) card")
        robot.waitUntil("Book Detail for \(title) to appear") {
            self.app.navigationBars[title].exists && self.robot.detailPrimaryAction.exists
        }
    }

    // MARK: - The shell at regular width

    /// Every primary tab is reachable at both iPad widths.
    ///
    /// The one journey here that runs unconditionally, and the reason it is
    /// worth its seconds: the app ships universal, so "the five tabs are
    /// controls a finger can hit at 834 pt **and** at 1210 pt" is a claim it
    /// makes on every iPad. It is asserted on `isHittable`, not on existence —
    /// an element that is present but cannot be touched is exactly the failure
    /// this package is looking for, and it is the locator that survives whatever
    /// else ends up carrying a tab's name.
    ///
    /// It also guards the shell locator: `.sidebarAdaptable` publishes no
    /// `TabBar` element at regular width, and a regression to a tab-bar-only
    /// locator turns this red instead of silently making every iPad journey
    /// wait out its timeout.
    func testEveryPrimaryTabIsReachableAtRegularWidth() throws {
        try requireIPad()
        robot.waitForShell()

        for tab in Self.primaryTabs {
            robot.waitUntil("the \(tab) tab to be reachable at regular width") {
                self.robot.primaryTabControl(tab).isHittable
            }
        }
    }

    /// The five primary tabs — the robot's list, so the two cannot drift.
    static let primaryTabs = JourneyRobot.primaryTabTitles

    /// The labels `IPadKeyboardShortcutsView` puts on its zero-opacity buttons.
    static let shortcutHostLabels = primaryTabs + ["Search"]

    /// No untouchable control carrying a primary tab's name is in the
    /// accessibility tree — the check that keeps `IPadKeyboardShortcutsView`
    /// unmounted.
    ///
    /// Mounting that view registers ⌘1–⌘5 and ⌘F, and also puts six
    /// zero-opacity buttons carrying the five tab names plus "Search" into the
    /// tree. VoiceOver activation does not travel through hit testing, so
    /// `allowsHitTesting(false)` does not reach them: they are activatable
    /// duplicates of the tabs — on iPhone too, the host being `#if os(iOS)`
    /// behind both shells.
    ///
    /// **Seen red, not assumed.** With the host mounted and every documented
    /// removal technique applied (`accessibilityHidden` per button and on the
    /// group, `accessibilityElement(children: .ignore)` on the group), this
    /// failed on all six at ~(390, 600), iPad Pro 11-inch (M5) / iOS 26.5.
    ///
    /// Asserted by touchability, not by identifier: the labels are shared with
    /// the real tabs, and setting an `accessibilityIdentifier` on the host's
    /// buttons **puts them back into the tree**, so that probe measures itself.
    /// Every control the shell publishes for a user is hittable.
    ///
    /// The tab check first is deliberate — a query that returns nothing because
    /// the tree could not be read is not a pass.
    func testTheKeyboardShortcutHostIsNotInTheAccessibilityTree() throws {
        try requireIPad()
        robot.waitForShell()
        robot.waitUntil("the shell's own tabs to be readable before asserting an absence") {
            self.robot.primaryTabControl("Library").isHittable
        }

        var phantoms: [String] = []
        for label in Self.shortcutHostLabels {
            let matches = robot.app.buttons
                .matching(NSPredicate(format: "label == %@", label))
                .allElementsBoundByIndex
            for element in matches where !element.isHittable {
                phantoms.append("\(label) at \(element.frame)")
            }
        }

        XCTAssertEqual(
            phantoms,
            [],
            "Untouchable buttons carrying the primary tabs' own names are in the "
                + "accessibility tree: \(phantoms). VoiceOver activation does not "
                + "travel through hit testing, so these are activatable duplicates "
                + "of the tabs for a VoiceOver user — on iPhone as well as iPad, "
                + "since IPadKeyboardShortcutsView is #if os(iOS) and sits behind "
                + "both tab shells"
        )
    }

    /// The narrowest window iPadOS lays a full-screen iPad app out in.
    ///
    /// iPad Pro 11-inch portrait is 834 pt; the smallest iPad in the fleet this
    /// lane can select is 744 pt. Anything under this is a compact-width tile,
    /// which is a different subject and one this lane cannot ask for — so if a
    /// journey ever finds itself there, it must say so rather than report a
    /// regular-width pass it did not earn.
    static let narrowestFullScreenIPadWidth: CGFloat = 700

    /// The app comes back to a usable iPad shell after being killed and
    /// relaunched.
    ///
    /// The weakest of the context-stability claims WP-IPAD-02 owes: it says
    /// nothing about what the *reader* keeps across a relaunch, which no journey
    /// in this file asserts. Reported as exactly this and nothing more.
    ///
    /// It asserts the window width as well as the tabs, so it cannot be
    /// satisfied by an app that came back in a compact tile — which would make
    /// "the tabs are reachable at regular width" a sentence about a layout the
    /// journey never saw.
    func testTheIPadShellComesBackAtRegularWidthAfterRelaunch() throws {
        try requireIPad()
        robot.waitForShell()
        XCTAssertGreaterThan(
            robot.windowWidth,
            Self.narrowestFullScreenIPadWidth,
            "This journey's subject is the regular-width iPad shell, and the app "
                + "was laid out in a \(Int(robot.windowWidth)) pt window instead"
        )

        relaunchApp()

        robot.waitForShell()
        XCTAssertGreaterThan(
            robot.windowWidth,
            Self.narrowestFullScreenIPadWidth,
            "The app came back from a relaunch in a \(Int(robot.windowWidth)) pt "
                + "window — the iPad shell has to survive its own relaunch"
        )
        for tab in Self.primaryTabs {
            robot.waitUntil("the \(tab) tab to be reachable again after the relaunch") {
                self.robot.primaryTabControl(tab).isHittable
            }
        }
    }

    /// The same reachability, after the iPad has been turned.
    ///
    /// Gated on `IPAD-ROTATION-UNDRIVEABLE` rather than deleted: the assertion
    /// is the one this package owes, and it is preserved so that a harness that
    /// can turn the device runs it unchanged.
    func testEveryPrimaryTabIsStillReachableAfterRotation() throws {
        try requireIPad()
        try skipBlockedByUndriveableRotation()
        robot.waitForShell()

        robot.rotate(to: .landscapeLeft, named: "landscape")

        for tab in Self.primaryTabs {
            robot.waitUntil("the \(tab) tab to still be reachable in landscape") {
                self.robot.primaryTabControl(tab).isHittable
            }
        }
    }

    /// Flip to `true` to run the journeys blocked by `IPAD-ROTATION-UNDRIVEABLE`.
    static let runsJourneysBlockedByUndriveableRotation = false

    /// Skips a journey whose geometry change the harness cannot produce.
    ///
    /// Measured on iPad Pro 11-inch (M5) / iOS 26.5, clean install: setting
    /// `XCUIDevice.shared.orientation = .landscapeLeft` left the app's window
    /// at 834 pt wide for the full 30 s bound — the device did not turn, so
    /// there is nothing to assert about what survives the turn. This says
    /// nothing about the product: an unturned device is an unrun experiment,
    /// and reporting it as a pass would be the false success this campaign
    /// exists to remove.
    private func skipBlockedByUndriveableRotation() throws {
        guard !Self.runsJourneysBlockedByUndriveableRotation else { return }
        throw XCTSkip(
            """
            BLOCKED by harness gap IPAD-ROTATION-UNDRIVEABLE \
            (docs/ios/IPAD-SUPPORT.md) — XCUIDevice.orientation did not turn \
            this simulator: the app's window stayed 834 pt wide for the full \
            30 s bound after the request. Rotation behaviour on iPad is \
            therefore UNEVALUABLE on the lanes that exist, not passing.

            To reproduce: set `runsJourneysBlockedByUndriveableRotation = true` \
            here and run scripts/ipad-ui-lane.sh.
            """
        )
    }

    // MARK: - Hardware keyboard

    /// The ⌘-number shortcuts the app defines must reach the tabs they name.
    ///
    /// Not a new affordance: `IPadKeyboardShortcutsView` has advertised ⌘1–⌘5
    /// since it was written. A shortcut the app registers and does not honour is
    /// the same untruth as a button that does nothing. Currently gated — see
    /// ``skipBlockedByIntermittentTabSelection()`` for what is and is not known.
    ///
    /// Asserted on the **destination**, not on tab-bar chrome: at regular width
    /// `.sidebarAdaptable` may present the tabs as a sidebar or as a top bar, and
    /// what the user asked for is the Library screen either way.
    func testCommandNumberShortcutsReachThePrimaryTabs() throws {
        try requireIPad()
        try skipBlockedByIntermittentTabSelection()
        robot.waitForShell()
        robot.waitUntil("the app to open on Home") {
            self.app.navigationBars["Home"].exists
        }

        robot.pressCommand("2")
        robot.waitUntil(
            "⌘2 to reach the Library tab — the app registers that shortcut",
            timeout: 15
        ) {
            self.app.navigationBars["Library"].exists
        }

        robot.pressCommand("3")
        robot.waitUntil(
            "⌘3 to reach the Reviews tab — the app registers that shortcut",
            timeout: 15
        ) {
            self.app.navigationBars["Reviews"].exists
        }

        // And back, so the assertion above cannot be satisfied by a shell that
        // simply drifted forwards on its own.
        robot.pressCommand("1")
        robot.waitUntil(
            "⌘1 to bring the reader back to Home",
            timeout: 15
        ) {
            self.app.navigationBars["Home"].exists
        }
    }

    /// ⌘F must open search.
    ///
    /// The shortcut's own button is labelled "Search". Selecting the Library tab
    /// is not searching: the user pressed the standard Find shortcut and has to
    /// land somewhere they can type a query.
    func testCommandFOpensTheSearchItIsNamedFor() throws {
        try requireIPad()
        try skipBlockedByIntermittentTabSelection()
        robot.waitForShell()

        robot.pressCommand("f")
        robot.waitUntil(
            "⌘F to open the search screen the shortcut is named for",
            timeout: 15
        ) {
            self.app.navigationBars["Search"].exists
        }
        robot.waitUntil("the search screen to offer a field to type in") {
            self.app.searchFields.firstMatch.exists
        }
    }

    // MARK: - The learning context across a geometry change

    /// Rotating the iPad mid-read must not move the reader.
    ///
    /// The position asserted is the product's own measurement — the read
    /// percentage `ReaderModel` derived from the block actually rendered at the
    /// top reading line — and the reader is first carried **off** the chapter
    /// opening through a real product path (the highlights list's jump to a
    /// note), so the value being held is not the value a reader who never moved
    /// would have.
    ///
    /// `requireHolds` rather than `waitUntil`: the claim is that the position
    /// never left, which a one-shot read taken while SwiftUI is still settling
    /// cannot establish.
    func testTheReadersMeasuredPositionSurvivesRotation() throws {
        try requireIPad()
        try skipBlockedByUndriveableRotation()
        let readingAt = try enterTheReaderAndMoveOffTheChapterOpening()

        robot.rotate(to: .landscapeLeft, named: "landscape")

        robot.waitUntil("the reader to still be on screen after the rotation") {
            self.robot.positionScrubber.exists
        }
        robot.requireHolds(
            "the reader's measured position at \(readingAt) across the rotation "
                + "— rotating the iPad is not reading, so it must not move the "
                + "reader's place in the chapter"
        ) {
            self.robot.positionValue == readingAt
        }

        // The reader's own exit stays reachable in the new geometry: a position
        // that survived into a layout whose controls cannot be reached is not a
        // reader that survived.
        robot.closeReader()
    }

    /// Opening the reader's contents beside the chapter must not move the reader.
    ///
    /// This is the iPad-only half of the same durability: at regular width the
    /// contents take a 300 pt column out of the reading column instead of
    /// covering it with a sheet, so the chapter re-flows under the reader. The
    /// reader asked to look at the contents; they did not ask to be moved.
    func testTheReadersMeasuredPositionSurvivesOpeningTheContentsSidebar() throws {
        try requireIPad()
        robot.waitForShell()
        try skipBlockedByUnanchoredReflow()
        let readingAt = try enterTheReaderAndMoveOffTheChapterOpening()

        robot.openReaderContents()
        requireContentsSidebar(shown: true)

        robot.requireHolds(
            "the reader's measured position at \(readingAt) while the contents "
                + "sidebar is open — opening the contents narrows the reading "
                + "column, and re-flowing the chapter is not the reader moving "
                + "through it"
        ) {
            self.robot.positionValue == readingAt
        }
    }

    /// Skips the journey above where the 300 pt sidebar leaves a reading column
    /// under the 680 pt measure cap (`IPAD-READER-REFLOW-UNANCHORED`); on iPad
    /// Pro 13-inch (M5) the column stays above it and the journey runs.
    private func skipBlockedByUnanchoredReflow() throws {
        let column = robot.windowWidth - 300
        guard column < 680 else { return }
        throw XCTSkip(
            """
            BLOCKED by product defect IPAD-READER-REFLOW-UNANCHORED \
            (docs/ios/IPAD-SUPPORT.md) — the contents sidebar leaves a \
            \(Int(column)) pt reading column, under the 680 pt measure cap, so \
            the chapter re-flows and nothing re-anchors the reader. Measured at \
            1fb4736, 2 of 2 runs on iPad Pro 11-inch (M5): the position left \
            9 percent read within 0.5 s. Routed to ReaderFeature (the \
            WP-READER-SEEK line). On iPad Pro 13-inch (M5) this journey runs.
            """
        )
    }

    /// The contents the reader opened beside the chapter must be closable.
    ///
    /// At regular width the contents are not a sheet: there is no Done button
    /// and no dismiss gesture, so the only control that can put them away is the
    /// reader's own Contents control — and a control that only ever opens is
    /// half a control. Until it closed, an iPad reader who tapped Contents once
    /// read the rest of the chapter in a column 300 pt narrower with no way back.
    func testTheContentsSidebarCanBeClosedAgain() throws {
        try requireIPad()
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        robot.openReaderContents()
        requireContentsSidebar(shown: true)
        robot.tap(hideContentsControl, "the sidebar's Hide Contents control")
        requireContentsSidebar(shown: false)

        // And it re-opens, and the toolbar's Contents control puts it away too:
        // that control has to be a real toggle, not an "open" switch.
        robot.openReaderContents()
        requireContentsSidebar(shown: true)
        robot.tap(robot.tableOfContentsButton, "the reader's Contents control")
        requireContentsSidebar(shown: false)
    }

    /// The sidebar's own control, present only while the sidebar is up — so it,
    /// not `robot.readerContentsSidebarHeader`, is what says the sidebar is on
    /// screen. Measured on iPad Pro 13-inch (M5) at `cc202e9`: that header
    /// locator (`staticTexts["Contents"]`) also matches the reader toolbar's
    /// Contents button text, so it never leaves the screen and `openReaderContents`'
    /// own wait is met before the sidebar opens.
    private var hideContentsControl: XCUIElement { app.buttons["Hide Contents"] }

    private func requireContentsSidebar(shown: Bool) {
        robot.waitUntil(shown ? "the contents sidebar to be on screen" : "the contents sidebar to leave the screen") {
            self.hideContentsControl.exists == shown
        }
    }

    // MARK: - Shared arrangement

    /// Opens the reader on the fixture book and carries it off the chapter
    /// opening through a real product path, returning the position the product
    /// measured afterwards.
    ///
    /// The jump-to-note path is used because it is the cheapest seam-free way to
    /// move this reader — one tap, not a chapter of drags — and is already proven
    /// end to end by ``ReaderPositionPathsJourneyTests``. Moving
    /// first is what makes the durability assertions non-vacuous: a reader still
    /// at the chapter opening reports the opening percentage whether the app
    /// preserved anything or reset to the top.
    private func enterTheReaderAndMoveOffTheChapterOpening() throws -> String {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        let openedAt = robot.positionValue
        XCTAssertFalse(
            openedAt.isEmpty,
            "The reader must report a position it has actually measured"
        )

        robot.addNote()
        robot.openAnnotationsList()
        robot.jumpToNoteFromAnnotationsList()

        robot.waitUntil("the reader to be on screen again after the jump") {
            self.robot.positionScrubber.exists
        }
        robot.waitUntil(
            "the reader to have been carried off the chapter opening "
                + "(\(openedAt)) before its durability is asserted",
            timeout: 15
        ) {
            !self.robot.positionValue.isEmpty && self.robot.positionValue != openedAt
        }
        return robot.positionValue
    }
}
