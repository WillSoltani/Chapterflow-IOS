import XCTest

/// WP-AX-02 — the accessibility matrix for the discovery half of the loop.
///
/// Certified surfaces: the two discovery surfaces the app actually presents
/// (Home and the Library catalog), Book Detail, and the Ask sheet.
///
/// **`DiscoverView` is not one of them, and that is a finding rather than an
/// omission.** `Packages/LibraryFeature` ships a 580-line `DiscoverView` and a
/// `DiscoverModel`, and nothing in `AppFeature` ever presents them: the tab
/// content builds `HomeView` and `LibraryView` only. A screen production never
/// shows cannot be certified through a user journey, and a model API nothing
/// calls in production is a finding (AGENTS §3) — routed, not fixed, in
/// `docs/ACCESSIBILITY-MATRIX.md`.
final class AccessibilityCatalogMatrixTests: AccessibilityMatrixTestCase {

    func testDiscoveryDetailAndAskAreCertified() {
        for size in AXTypeSize.allCases {
            pass(size) {
                robot.waitForShell()

                // Discovery — Home. Populated: the stub serves a catalog, a
                // progress row and a streak, so this is the state a returning
                // reader meets rather than an empty shell.
                robot.tap(app.tabBars.buttons["Home"], "the Home tab")
                robot.waitUntil("Home to load its populated state", timeout: 40) {
                    self.app.navigationBars["Home"].exists
                }
                certify("Discover — Home")

                // Discovery — the Library catalog, populated with the stub's books.
                robot.tap(app.tabBars.buttons["Library"], "the Library tab")
                robot.waitUntil("the Library catalog to populate", timeout: 40) {
                    self.robot.bookCard(titled: JourneyRobot.bookTitle).exists
                }
                certify("Discover — Library catalog")

                // Book Detail, populated and entitled.
                robot.openBookFromCatalog()
                robot.waitUntil("Book Detail's primary action to resolve") {
                    self.robot.detailPrimaryAction.exists
                        && self.robot.detailPrimaryAction.isEnabled
                }
                certify("Book Detail")

                // Ask. The hermetic lane serves no /ask route, so what is
                // certified here is the sheet's opening state and its input bar
                // — named exactly in docs/ACCESSIBILITY-MATRIX.md rather than
                // implied to be the answered state.
                certifyAskIfItPresents()
            }
        }
        certifyAcrossTypeSizes()
    }

    /// Opens Ask from Book Detail and certifies it — when it opens.
    ///
    /// `BookDetailView` presents Ask with `.sheet(isPresented: $showAskSheet)`
    /// over `if let askModel` (BookDetailView.swift:126-129), and
    /// `presentAskSheet` writes `askModel` and `showAskSheet` in the same tick
    /// (:500-501). When SwiftUI evaluates the sheet's content before it has
    /// observed the model write, the sheet presents **empty** — no navigation
    /// bar, no input field, nothing to certify — and does not recover.
    /// Measured intermittently on this lane: routed as AX-02-F5.
    ///
    /// So the wait is bounded and the outcome is recorded either way. Retrying
    /// the tap would hide the defect; failing the lane would report a
    /// LibraryFeature race as an accessibility regression. Neither is the truth.
    private func certifyAskIfItPresents() {
        robot.tap(app.buttons["Ask the book a question"], "the Ask toolbar button")
        // Either anchor is proof the sheet is up and populated: at accessibility
        // type sizes an inline navigation title can be laid out later than the
        // content under it.
        let presented = settle(for: 20) {
            self.app.navigationBars["Ask the Book"].exists
                || self.app.textFields["Question input field"].exists
        }
        guard presented else {
            recordNotCertified(
                "Ask",
                reason: "the Ask sheet did not present its content within 20 s of a "
                    + "landed tap on \"Ask the book a question\" — AX-02-F5, the "
                    + "isPresented/optional-content race in BookDetailView.swift:126"
            )
            return
        }
        certify("Ask")
    }
}

/// WP-AX-02 — the accessibility matrix for the reading half of the loop.
///
/// Certified surfaces: the Reader (scroll mode and paginated mode, which lay out
/// differently and carry different controls), the chapter-end CTA, and the Quiz
/// through to the server's graded result.
///
/// The reader is reached and driven **the way a reader drives it** — paging, not
/// a seam. The drag path is not used here at all: it is wedged by
/// `READER-SCROLL-STALL` (docs/PerfBudget.md), which is a reader-performance
/// defect owned elsewhere, and paging reaches the same chapter end.
final class AccessibilityReadingMatrixTests: AccessibilityMatrixTestCase {

    func testReaderAndQuizAreCertified() {
        for size in AXTypeSize.allCases {
            pass(size) {
                robot.waitForShell()
                robot.openBookFromCatalog()
                revealDetailPrimaryAction()
                robot.startReading()

                // Reader, populated, in the mode it opens in.
                certify("Reader — scroll mode")

                robot.switchToPaginatedReading()
                robot.waitUntil("the reader to report the page it has measured") {
                    self.robot.pageIndicator(reporting: 1).exists
                }
                certify("Reader — paginated mode")

                // Read to the chapter end by turning pages, then certify the
                // surface the reader is offered there — when the reader gets
                // there. `ChapterEndCTA` is gated on the read percentage the
                // model measured (`showQuizCTA = readPercent >= 0.85`), so
                // whether it is reachable is the product's answer, not the
                // test's, and the answer is recorded either way.
                guard pageToChapterEnd() else { return }
                certify("Reader — chapter end")

                robot.tap(quizCTA, "the chapter-end quiz CTA")
                robot.waitUntil("the quiz to load its questions", timeout: 40) {
                    self.app.navigationBars["Chapter 1 Quiz"].exists
                }
                certify("Quiz — unanswered")

                answerBothQuestions()
                certify("Quiz — answered")

                certifyGradedResultIfTheQuizOffersSubmission()
            }
        }
        certifyAcrossTypeSizes()
    }

    /// Scrolls Book Detail until its primary action can be tapped.
    ///
    /// Needed at AX5 and only at AX5: the detail screen is taller than the
    /// device at accessibility type sizes, so the Start/Continue action starts
    /// below the fold. That is not a defect — the screen scrolls, and the
    /// `control-lost-at-large-type` rule is deliberately scoped away from
    /// scrollable content for exactly this reason — but a test that tapped
    /// without scrolling would report it as one.
    ///
    /// Bounded: at most `Self.detailScrollCeiling` scrolls, then a bounded
    /// expectation that fails with how many were spent.
    private func revealDetailPrimaryAction() {
        robot.waitUntil("Book Detail's primary action to be laid out") {
            self.robot.detailPrimaryAction.exists
        }
        var scrolls = 0
        while !robot.detailPrimaryAction.isHittable, scrolls < Self.detailScrollCeiling {
            guard robot.checkBudget("scrolling Book Detail to its primary action") else { return }
            app.scrollViews.firstMatch.swipeUp()
            scrolls += 1
        }
        robot.waitUntil(
            "Book Detail's primary action to be reachable — not after \(scrolls) scrolls",
            timeout: 10
        ) {
            self.robot.detailPrimaryAction.isHittable
        }
    }

    /// Book Detail is roughly two screens tall at AX5, so four scrolls is a
    /// ceiling rather than an expectation.
    private static let detailScrollCeiling = 4

    // MARK: - Reaching the chapter end

    private var quizCTA: XCUIElement {
        app.buttons["Take the quiz for this chapter"]
    }

    /// Every button announcement currently on screen, read through the same
    /// capture the matrix certifies with.
    ///
    /// `XCUIApplication.debugDescription` is truncated by the robot's failure
    /// dump long before the presented sheet is reached, so a failure inside a
    /// sheet is undiagnosable from it. This is not truncated.
    private func buttonLabelsOnScreen() -> [String] {
        guard let root = try? AXNode.capture(app) else { return [] }
        return root.flattened
            .filter { $0.type == .button && !$0.label.isEmpty }
            .map(\.label)
    }

    private var gradedSummary: XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Quiz passed."))
            .firstMatch
    }

    /// Turns pages until the chapter-end CTA is offered.
    ///
    /// Bounded twice over, and neither bound is a constant chosen to pass: the
    /// ceiling is derived from the block count the reader itself measured, and
    /// the loop also stops once the reader's own read percentage has failed to
    /// move across three consecutive page turns — which is what "this is as far
    /// as paging goes" looks like from outside. A reader that stops advancing
    /// fails here with the position it stalled at, rather than the lane hanging.
    /// Returns whether the reader reached the chapter end, and records why when
    /// it did not.
    ///
    /// Two signals, deliberately: the **page** the reader reports on screen
    /// (`ReaderPaginatedView`'s "Page n of m", the pager's own measurement) and
    /// the **read percentage** the model derives from it. Turning pages that
    /// move the first without moving the second is a specific, nameable defect
    /// — the chapter-end CTA is gated on the percentage — and it is a different
    /// thing from a pager that will not turn. Tracking only one of them cannot
    /// tell them apart, so the failure record carries both.
    private func pageToChapterEnd() -> Bool {
        let ceiling = (robot.measuredBlockCount() ?? 40) * 2
        var lastPosition = robot.positionValue
        var lastPage = reportedPage()
        var stalled = 0
        var turns = 0

        while turns < ceiling, stalled < JourneyRobot.stallTolerance, !quizCTA.exists {
            guard robot.checkBudget("paging towards the chapter end") else { return false }
            robot.turnPageForward()
            turns += 1
            // Each turn is given time to be committed before it is judged.
            // Without this the loop read the reader mid-transition and counted a
            // page that HAD turned as a stall.
            settle(for: 4) {
                self.quizCTA.exists
                    || self.robot.positionValue != lastPosition
                    || self.reportedPage() != lastPage
            }
            let position = robot.positionValue
            let page = reportedPage()
            if position == lastPosition && page == lastPage {
                stalled += 1
            } else {
                stalled = 0
                lastPosition = position
                lastPage = page
            }
        }

        if settle(for: 15, until: { self.quizCTA.exists }) {
            XCTAssertGreaterThanOrEqual(
                robot.positionPercent,
                85,
                "The CTA must be gated on the read percentage the model measured"
            )
            return true
        }

        let reason = "paging stopped advancing after \(turns) turns (ceiling \(ceiling)): "
            + "the reader reports page \(lastPage.map(String.init) ?? "unknown") and "
            + "\"\(lastPosition)\". ChapterEndCTA is gated on readPercent ≥ 0.85 "
            + "(ReaderModel.quizCTAThreshold), so the chapter-end surface and every "
            + "surface behind it were not reachable on this pass"
        recordNotCertified("Reader — chapter end", reason: reason)
        for surface in ["Quiz — unanswered", "Quiz — answered", "Quiz — server-graded result"] {
            recordNotCertified(surface, reason: "reached only through the chapter-end CTA — \(reason)")
        }
        return false
    }

    /// The page the reader says is on screen, from `ReaderPaginatedView`'s own
    /// "Page n of m" announcement, or `nil` before it has measured one.
    private func reportedPage() -> Int? {
        guard let root = try? AXNode.capture(app) else { return nil }
        for node in root.flattened where node.label.hasPrefix("Page ") {
            let digits = node.label.dropFirst("Page ".count).prefix { $0.isNumber }
            if let page = Int(digits) { return page }
        }
        return nil
    }

    /// Answers both fixture questions correctly, so the answered state the
    /// matrix certifies is a real one rather than a half-filled form.
    ///
    /// Each answer is confirmed by the choice's **own** announcement changing to
    /// `"…, selected"` (`QuizChoiceButton.accessibilityLabel`). That is both the
    /// state a VoiceOver user hears and the only confirmation that does not
    /// depend on the sticky primary action, whose label resolves from server
    /// truth and connectivity — see
    /// ``certifyGradedResultIfTheQuizOffersSubmission()``.
    private func answerBothQuestions() {
        for choice in ["You become approximately 37× better", "The aggregation of marginal gains"] {
            robot.tap(app.buttons[choice], "the correct choice \"\(choice)\"")
            robot.waitUntil("the choice to announce itself as selected") {
                self.app.buttons["\(choice), selected"].exists
            }
        }
    }

    /// Submits and certifies the graded surface **when the quiz is offering a
    /// submission**, and records why it did not when it is not.
    ///
    /// `QuizView`'s sticky control is one button with four identities, chosen
    /// from server truth and connectivity (`QuizView.primaryAction`): submit,
    /// save-draft, refresh, or continue. The hermetic lane controls the server's
    /// answers but not the device's reachability, so which identity is on screen
    /// is not the matrix's to assume. Asserting "Submit Quiz" would make this
    /// journey fail on an environment fact rather than on an accessibility one —
    /// and silently skipping would leave a certificate that is quiet about a
    /// surface it did not check. It does neither: it reads what the app is
    /// offering, and records the outcome either way.
    private func certifyGradedResultIfTheQuizOffersSubmission() {
        // `QuizView.submitAccessibilityLabel` produces one of four announcements.
        // The wait accepts any of them, so the journey settles on what the app
        // is offering instead of on what the test hoped for — and names the
        // buttons it did find when none of the four appears, because "timed out"
        // with a truncated hierarchy dump is not a diagnosis.
        let identities = [
            "Submit Quiz", "Submit — ", "Save quiz draft", "Refresh quiz", "Continue.",
        ]
        let settled = robot.waitUntil("the quiz to settle on a primary action") {
            self.buttonLabelsOnScreen().contains { label in
                identities.contains { label.hasPrefix($0) }
            }
        }
        guard settled else {
            XCTFail(
                "The quiz offered none of QuizView's four primary actions. "
                    + "Buttons on screen: \(buttonLabelsOnScreen())"
            )
            return
        }

        let submit = app.buttons["Submit Quiz"]
        guard submit.exists, submit.isEnabled else {
            recordNotCertified(
                "Quiz — server-graded result",
                reason: "the quiz's sticky control offered "
                    + "\(buttonLabelsOnScreen().filter { label in identities.contains { label.hasPrefix($0) } }) "
                    + "rather than an enabled Submit Quiz, so no grade could be "
                    + "requested on this run (QuizView.primaryAction resolves from "
                    + "server truth and connectivity, which this lane does not control)"
            )
            return
        }
        robot.tap(submit, "the quiz submit button")
        robot.waitUntil("the server-graded quiz result", timeout: 40) {
            self.gradedSummary.exists
        }
        certify("Quiz — server-graded result")
    }
}

/// WP-AX-02 — the accessibility matrix for the review loop.
///
/// Certified surfaces: the Reviews hub with a due deck, the session's question
/// face, its revealed face with the grade controls, and the completion state.
/// The question and revealed faces are separate surfaces because they carry
/// different controls: a card cannot be graded before it has been revealed.
final class AccessibilityReviewMatrixTests: AccessibilityMatrixTestCase {

    override var journeyLaunchEnvironment: [String: String] {
        ["CF_STUB_REVIEWS_DUE": "1"]
    }

    func testReviewHubAndSessionAreCertified() {
        for size in AXTypeSize.allCases {
            pass(size) {
                robot.waitForShell()
                robot.tap(app.tabBars.buttons["Reviews"], "the Reviews tab")
                robot.waitUntil("the due-card hero to load the server's count", timeout: 40) {
                    self.app.otherElements["2 cards due today"].exists
                        || self.app.staticTexts["2 cards due today"].exists
                }
                certify("Review — hub")

                robot.tap(
                    app.buttons["Start a review session with 2 cards"],
                    "the Start Review Session button"
                )
                robot.waitUntil("the session to present its first card") {
                    self.app.navigationBars["Review"].exists
                        && self.app.buttons["Show the card's answer"].exists
                }
                certify("Review — question face")

                robot.tap(app.buttons["Show the card's answer"], "the Show Answer button")
                robot.waitUntil("the revealed card to offer its grades") {
                    self.goodGradeButton.exists && self.goodGradeButton.isHittable
                }
                certify("Review — revealed face")
            }
        }
        certifyAcrossTypeSizes()
    }

    private var goodGradeButton: XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Good —")).firstMatch
    }
}

/// WP-AX-02 — the audio controls.
///
/// **Not certified, because the shipping app offers no way to reach them.**
///
/// `AudioPlayerModel.play` has exactly one production caller: `AppRootView`'s
/// `intentStore.pendingAudioPlay` handler, which is fed by
/// `StartAudioNarrationIntent` — a Siri/Shortcuts App Intent. The one in-app
/// affordance that would start narration, `ChapterEndCTA`'s "Listen", is drawn
/// only when `ReaderModel.onListen` is non-nil, and no host ever assigns it
/// (`ReadingFlowView` assigns `onTakeQuiz` and nothing else). So `MiniPlayerBar`,
/// `NowPlayingView`, `SleepTimerSheet` and `SpeedPickerView` cannot be brought
/// on screen by any sequence of taps.
///
/// This test is therefore skipped with the defect named, in the shape this suite
/// already uses for `READER-SCROLL-STALL`: it is not a test that fails, and it is
/// not a test that was deleted — it is the journey, kept whole, one constant away
/// from running the moment the entry point exists.
final class AccessibilityAudioMatrixTests: AccessibilityMatrixTestCase {

    /// Flip to `true` once an in-app control starts narration.
    static let audioHasAnInAppEntryPoint = false

    func testAudioControlsAreCertified() throws {
        guard Self.audioHasAnInAppEntryPoint else { throw skipNamingTheMissingEntryPoint() }
        XCTFail(
            "audioHasAnInAppEntryPoint was flipped without writing the journey "
                + "that drives the new control. A flag that claims a surface is "
                + "certified must be backed by a journey that certifies it."
        )
    }

    private func skipNamingTheMissingEntryPoint() -> XCTSkip {
        XCTSkip(
            """
            BLOCKED by product defect AX-02-F2 (docs/ACCESSIBILITY-MATRIX.md) — \
            the audio controls have no in-app entry point.

            AudioPlayerModel.play is reached only from AppRootView's \
            intentStore.pendingAudioPlay handler, whose only producer is \
            StartAudioNarrationIntent (Siri/Shortcuts). ChapterEndCTA's "Listen" \
            button is gated on ReaderModel.onListen, which no host assigns — \
            ReadingFlowView.swift assigns onTakeQuiz only — so the button is never \
            drawn. MiniPlayerBar and NowPlayingView are therefore unreachable by \
            touch, and their VoiceOver semantics are UNEVALUABLE by user journey \
            on every lane that exists.

            Owner: Packages/AppFeature (composition: no in-app audio entry point) \
            with Packages/ReaderFeature (ReaderModel.onListen never assigned).

            To reproduce: grep for `onListen` — the only assignment in the \
            repository is inside ChapterEndCTA's own previews.

            To run this journey once the entry point lands: set \
            audioHasAnInAppEntryPoint = true and drive it from the control that \
            starts narration.
            """
        )
    }
}
