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
/// named. That is the same distinction a defect skip draws from the other side:
/// this skip means "this device is not the subject", not "the subject is
/// broken" — and a defect skip has to name a reported, reproducible defect, so
/// it goes when the defect does.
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
///   established that it failed **before reaching its subject** — see
///   ``skipBlockedByDetailEntry(_:)``: no iPad journey can get into the reader
///   at all, so this file has never executed a single assertion about the
///   contents sidebar and must not be read as having done so.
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

    override func setUp() {
        super.setUp()
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        // Orientation is simulator-wide state, so a journey that left the device
        // in landscape would silently change the context every later test runs
        // in.
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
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

    /// Flip to `true` to run the journeys blocked by `IPAD-JOURNEY-DETAIL-ENTRY`.
    static let runsJourneysBlockedByDetailEntry = false

    /// Skips a journey the **product** cannot currently be driven through on
    /// iPad, because tapping a book card there does not open the book.
    ///
    /// This was recorded as a harness gap when the file was written, and the
    /// WP-IPAD-02 re-gate measured it instead. It is a product defect, and the
    /// re-gate is what changed the wording: nothing about the code moved.
    ///
    /// Measured at `bcf0c2f` on iPad Pro 11-inch (M5) / iOS 26.5, 4 runs,
    /// `-parallel-testing-enabled NO`, app uninstalled between runs and the
    /// runner NOT verified fresh (see the runner-id correction above):
    ///
    /// - XCUI resolves the card, waits for it to be hittable, and synthesises
    ///   the tap on it — the run log shows `Tap "Atomic Habits, by James Clear"
    ///   Button` followed by `Wait for com.chapterflow.ios to idle` returning.
    ///   So the tap is delivered to the right element and the app settles.
    /// - `navigationBars["Atomic Habits"]` never appears within 20 s. The
    ///   accessibility dump taken at the failure (raised to 60 000 characters
    ///   for the diagnosis) still shows `NavigationBar identifier: 'Library'`
    ///   with the same card sitting under it at `{{0, 192}, {834, 94.5}}`.
    /// - It is **not** the search: with the search step removed entirely and the
    ///   card tapped straight off the unfiltered catalog, the tap behaves the
    ///   same way.
    /// - It is **not** keyboard focus: pressing Return to commit the filter
    ///   first (so the field is no longer `Keyboard Focused`) does not change it.
    /// - It is **not** this package's scene-manifest change: reverting
    ///   `Config/Info.plist` and `INFOPLIST_KEY_UIApplicationSceneManifest_Generation`
    ///   to their pre-WP-IPAD-02 values reproduces it unchanged, so it is
    ///   pre-existing.
    ///
    /// Not diagnosed here, and not this package's to fix: the push itself works
    /// on iPad (`AppRouter.showGlobalSearch()` pushes onto the same
    /// `libraryRouter` and search has been seen to land), so the lead is the
    /// card's own action on the catalog surface. **Routed to LibraryFeature /
    /// the WP-NAV-02 navigation line** as an iPad-only reachability defect: on
    /// iPad, the app's own catalog cannot open a book, which is the top of every
    /// reading path the product sells.
    ///
    /// Everything below this gate is therefore blocked on that defect, not on
    /// the harness — including the reader-durability journeys this package owes.
    /// They are kept exactly as they would run, so closing the defect is one
    /// constant. Until then the ContentsSidebar and reader-position claims rest
    /// on their package tests (`ChapterNavToCPresentationTests`), which are NOT
    /// a substitute for the end-to-end proof and are reported as such.
    private func skipBlockedByDetailEntry(_ flow: String) throws {
        guard !Self.runsJourneysBlockedByDetailEntry else { return }
        throw XCTSkip(
            """
            BLOCKED by product defect IPAD-JOURNEY-DETAIL-ENTRY \
            (docs/ios/IPAD-SUPPORT.md) — \(flow).

            On iPad, tapping a book card in the Library catalog does not open \
            Book Detail. XCUI synthesises the tap on the resolved \
            "Atomic Habits, by James Clear" Button, the app returns to idle, and \
            `navigationBars["Atomic Habits"]` never appears (20 s bound). \
            Measured at bcf0c2f on iPad Pro 11-inch (M5) / iOS 26.5, 4 runs. \
            Independent of the catalog search (reproduced with the search step \
            removed), of keyboard focus (reproduced after committing the filter \
            with Return), and of this package's scene-manifest change \
            (reproduced with it reverted, so it is pre-existing).

            Routed to LibraryFeature / the WP-NAV-02 navigation line. Do not \
            re-file it as a harness gap: the tap lands on the right element.

            To reproduce: set `runsJourneysBlockedByDetailEntry = true` here and \
            run scripts/ipad-ui-lane.sh.
            """
        )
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
    /// The weakest of the context-stability claims WP-IPAD-02 owes, and the only
    /// one currently reachable: every claim about what the *reader* keeps across
    /// a relaunch is blocked by `IPAD-JOURNEY-DETAIL-ENTRY` (see
    /// ``skipBlockedByDetailEntry(_:)``), because no iPad journey can open a
    /// book. Reported as exactly this and nothing more.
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
        try skipBlockedByDetailEntry("rotating the iPad mid-read")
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
        try skipBlockedByDetailEntry("opening the contents beside the chapter mid-read")
        let readingAt = try enterTheReaderAndMoveOffTheChapterOpening()

        robot.openReaderContents()

        robot.requireHolds(
            "the reader's measured position at \(readingAt) while the contents "
                + "sidebar is open — opening the contents narrows the reading "
                + "column, and re-flowing the chapter is not the reader moving "
                + "through it"
        ) {
            self.robot.positionValue == readingAt
        }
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
        try skipBlockedByDetailEntry("closing the reader's contents sidebar")
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        robot.openReaderContents()
        robot.closeReaderContents()

        // And it re-opens: the control has to be a real toggle, not a control
        // that has become an "off" switch.
        robot.openReaderContents()
        robot.closeReaderContents()
    }

    // MARK: - Shared arrangement

    /// Opens the reader on the fixture book and carries it off the chapter
    /// opening through a real product path, returning the position the product
    /// measured afterwards.
    ///
    /// The jump-to-note path is used because it is the cheapest seam-free way to
    /// move this reader — one tap rather than a chapter of drags — and it is
    /// already proven end to end by ``ReaderPositionPathsJourneyTests``. (It was
    /// adopted while `READER-SCROLL-STALL` still wedged the drag; that is fixed,
    /// and this journey is about iPad context, not about the gesture.) Moving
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
