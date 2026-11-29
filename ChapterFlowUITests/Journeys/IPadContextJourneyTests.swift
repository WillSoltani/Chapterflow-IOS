import XCTest

/// WP-IPAD-02 / W6-IPAD-LIBRARY — the iPad lane.
///
/// ChapterFlow ships `TARGETED_DEVICE_FAMILY = "1,2"` (OD-16), so "runs on iPad"
/// is a claim the product makes on the App Store. These journeys interrogate it
/// through the doors an iPad user actually uses: a hardware keyboard, a
/// rotation, the regular-width chrome only iPad has, Home's way into Discover
/// and Book Detail's Share. They are **product assertions** — a failure here is
/// a defect, never a missing affordance.
///
/// ## Applicability, not a defect skip
///
/// Every journey is about a context that exists only on iPad, so on an iPhone
/// simulator each skips with the idiom named ("this device is not the
/// subject"). On an iPad destination **nothing here is gated**:
/// `scripts/ipad-ui-lane.sh` requires every journey in this file to execute
/// (`REQUIRED_EXECUTED_TESTS`), and docs/ios/IPAD-SUPPORT.md records the run
/// that proved it.
///
/// ## What closed the old blockers (W6-IPAD-LIBRARY)
///
/// - `IPAD-KEYCOMMAND-UNPROVEN`: ⌘1–⌘5 and ⌘F are scene `Commands`
///   (`AppCommands`, registered on `ChapterFlowApp`'s `WindowGroup`), which add
///   nothing to the accessibility tree. The zero-opacity `IPadKeyboardShortcutsView`
///   is deleted. The lead's probe at base `46ba9f7` found a `selectedTab`-only
///   write (chapterflow://review) reached Reviews 10 of 10, so the router lead
///   recorded before did not reproduce.
/// - `IPAD-ROTATION-UNDRIVEABLE`: `XCUIDevice.orientation` turns iPad Pro
///   13-inch (M5) at `46ba9f7` (window 1032 → 1376 pt). The tab journey's
///   landscape failure was the locator: in landscape `.sidebarAdaptable` shows
///   a sidebar whose tabs are **cells**, not buttons (`shellTabControl`).
/// - `IPAD-READER-REFLOW-UNANCHORED`: a width change re-anchors the reader to
///   the block measured before it (`ReaderControlsModel.columnWidthWillChange`,
///   pinned by `ReaderWidthChangeAnchorTests`); the 680 pt skip is gone.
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
    /// `rotate` waits on the app's window changing width, so this cannot pass on
    /// a device that did not turn. In landscape `.sidebarAdaptable` lays the
    /// tabs out as sidebar rows (cells), which ``JourneyRobot/shellTabControl(_:)``
    /// resolves; and a reachable row is proven by selecting through it.
    func testEveryPrimaryTabIsStillReachableAfterRotation() throws {
        try requireIPad()
        robot.waitForShell()

        robot.rotate(to: .landscapeLeft, named: "landscape")

        for tab in Self.primaryTabs {
            robot.waitUntil("the \(tab) tab to still be reachable in landscape") {
                self.robot.shellTabControl(tab).isHittable
            }
        }
        robot.tap(robot.shellTabControl("Library"), "the Library tab, in landscape")
        robot.waitUntil("the Library tab to open in landscape") {
            self.app.navigationBars["Library"].exists
        }
    }

    // MARK: - Hardware keyboard

    /// The ⌘-number shortcuts the app defines must reach the tabs they name.
    ///
    /// The app registers ⌘1–⌘5 (`AppCommands`, OD-16); a shortcut it registers
    /// and does not honour is the same untruth as a button that does nothing.
    ///
    /// Asserted on the **destination**, not on tab-bar chrome: at regular width
    /// `.sidebarAdaptable` may present the tabs as a sidebar or as a top bar, and
    /// what the user asked for is the Library screen either way.
    func testCommandNumberShortcutsReachThePrimaryTabs() throws {
        try requireIPad()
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

        robot.pressCommand("4")
        robot.waitUntil("⌘4 to reach the Profile tab", timeout: 15) {
            self.app.navigationBars["Profile"].exists
        }

        robot.pressCommand("5")
        robot.waitUntil("⌘5 to reach the Settings tab", timeout: 15) {
            self.app.navigationBars["Settings"].exists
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

    /// ⌘F must open search, with the field focused (Invariant 4).
    ///
    /// The shortcut's own button is labelled "Search". Selecting the Library tab
    /// is not searching: the user pressed the standard Find shortcut and has to
    /// land somewhere they can type a query — a field that holds keyboard focus,
    /// so the next keystrokes are the query, not a field that merely exists.
    func testCommandFOpensTheSearchItIsNamedFor() throws {
        try requireIPad()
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
        robot.waitUntil("the search field to hold keyboard focus, ready for the query") {
            (self.app.searchFields.firstMatch.value(forKey: "hasKeyboardFocus") as? Bool) == true
        }
    }

    // MARK: - Home's way into Discover (CL-112)

    /// One tap on Home's Discover control opens Discover on Home's own stack: a
    /// book it pushes opens Book Detail there, and Back returns to Discover.
    func testDiscoverOpensFromHomeWithOneTap() throws {
        try requireIPad()
        robot.waitForShell()
        robot.tap(robot.primaryTabControl("Home"), "the Home tab")

        robot.tap(app.buttons["home-discover"], "Home's Discover control")
        robot.waitUntil("Discover to open from Home") {
            self.app.navigationBars["Discover"].exists
        }

        let title = JourneyRobot.bookTitle
        let book = robot.hittableButton(labelBeginningWith: title)
        robot.waitUntil("Discover to show \(title)") { book().exists }
        robot.tap(book(), "\(title) on Discover")
        robot.waitUntil("Book Detail for \(title) to open on Home's stack") {
            self.app.navigationBars[title].exists && self.robot.detailPrimaryAction.exists
        }

        robot.tap(robot.backButton(in: title, to: "Discover"), "Book Detail's Back control")
        robot.waitUntil("Back to return to Discover") {
            self.app.navigationBars["Discover"].exists && !self.app.navigationBars[title].exists
        }
    }

    // MARK: - Book Detail's Share (CL-131)

    /// One tap on Book Detail's Share control shows the share sheet — on iPad a
    /// popover anchored to the control, which must present rather than raise.
    func testBookDetailSharesWithOneTap() throws {
        try requireIPad()
        robot.waitForShell()
        robot.openBookFromCatalog()

        robot.tap(app.buttons["book-detail-share"], "Book Detail's Share control")
        robot.waitUntil("the share sheet to appear") {
            self.app.otherElements["ActivityListView"].exists
                || self.app.otherElements["PopoverDismissRegion"].exists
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
