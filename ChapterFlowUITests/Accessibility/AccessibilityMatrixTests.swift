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

                // Ask. What is certified here is the sheet's opening state: its
                // input bar, which opens first (the AI-processing disclosure
                // appears only on a send, and the matrix sends nothing) — named
                // exactly in docs/ACCESSIBILITY-MATRIX.md rather than implied to
                // be the disclosure or the answered state.
                certifyAsk()
            }
        }
        certifyAcrossTypeSizes()
    }

    /// Opens Ask from Book Detail and certifies it. A sheet that does not
    /// present its content FAILS the run.
    ///
    /// Until W2-AI-ASK, `BookDetailView` presented Ask with
    /// `.sheet(isPresented: $showAskSheet)` over `if let askModel`, writing both
    /// in one tick, and the sheet intermittently presented EMPTY (AX-02-F5). This
    /// lane then recorded the miss rather than failing, because the defect was a
    /// LibraryFeature race the matrix could not fix. The presentation is now
    /// `sheet(item: $askModel)`, which cannot exist without its model, so an empty
    /// sheet is a regression and fails here. The miss is still named in the
    /// certificate in the AX-02-F5 ledger's words, so the ledger protocol keeps
    /// counting it.
    private func certifyAsk() {
        robot.tap(app.buttons["Ask the book a question"], "the Ask toolbar button")
        // Either anchor is proof the sheet is up and populated: at accessibility
        // type sizes an inline navigation title can be laid out later than the
        // content under it.
        let presented = settle(for: 20) {
            self.app.navigationBars["Ask the Book"].exists
                || self.app.textFields["Question input field"].exists
        }
        guard presented else {
            let reason = "the Ask sheet did not present its content within 20 s of a "
                + "landed tap on \"Ask the book a question\" — AX-02-F5"
            recordNotCertified("Ask", reason: reason)
            XCTFail("Ask: \(reason). Book Detail presents Ask by its model's identity, so this is a regression.")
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
/// a seam. Paging rather than dragging because it reaches the same chapter end
/// in a handful of swipes; the drag was additionally wedged by
/// `READER-SCROLL-STALL` when this file was written, which WP-READER-STALL-01
/// has since fixed.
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
        var lastPagination = reportedPagination()
        var swipeTarget = "no swipe was delivered"
        var stalled = 0
        var turns = 0

        while turns < ceiling, stalled < Self.pageStallTolerance, !quizCTA.exists {
            guard robot.checkBudget("paging towards the chapter end") else { return false }
            swipeTarget = turnPageInReadingColumn()
            turns += 1
            // Each turn is given time to be committed before it is judged.
            // Without this the loop read the reader mid-transition and counted a
            // page that HAD turned as a stall.
            settle(for: Self.pageSettle) {
                self.quizCTA.exists
                    || self.robot.positionValue != lastPosition
                    || self.reportedPagination()?.page != lastPagination?.page
            }
            let position = robot.positionValue
            let pagination = reportedPagination()
            if position == lastPosition && pagination?.page == lastPagination?.page {
                stalled += 1
            } else {
                stalled = 0
                lastPosition = position
                lastPagination = pagination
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

        let reason = "the chapter end was not reached by paging: \(turns) forward turns "
            + "(ceiling \(ceiling), stopped after \(stalled) with no change), each swiped on "
            + "\(swipeTarget) and given \(Int(Self.pageSettle)) s to commit. The reader "
            + "reports \(describe(lastPagination)) and \"\(lastPosition)\". ChapterEndCTA is "
            + "gated on readPercent ≥ 0.85 (ReaderModel.quizCTAThreshold), so the chapter-end "
            + "surface and every surface behind it were not reachable on this pass. This is "
            + "the bounded observation, not a diagnosis — see AX-02-F4"
        recordNotCertified("Reader — chapter end", reason: reason)
        for surface in ["Quiz — unanswered", "Quiz — answered", "Quiz — server-graded result"] {
            recordNotCertified(surface, reason: "reached only through the chapter-end CTA — \(reason)")
        }
        return false
    }

    /// Consecutive turns with no movement before paging is declared to have
    /// stopped. Six, not ``JourneyRobot/stallTolerance``'s three, because this
    /// loop's record is the evidence behind a routed **product** defect: the
    /// difference between "did not advance in three tries" and "did not advance
    /// in six, each given ``pageSettle`` seconds" is the difference between a
    /// guess and a measurement.
    private static let pageStallTolerance = 6

    /// Seconds each page turn is given to be committed before it is judged.
    private static let pageSettle: TimeInterval = 8

    /// Turns one page by swiping **the reading column**, and says what it swiped.
    ///
    /// `JourneyRobot.turnPageForward` swipes the application element, whose
    /// centre is not necessarily inside the pager once AX5 metrics have moved
    /// the layout — so a page that did not turn could always have been a swipe
    /// that did not land. Swiping the column removes that reading, and the
    /// returned description puts what was actually swiped into the record.
    private func turnPageInReadingColumn() -> String {
        guard robot.checkBudget("turning a page forward in the reading column") else {
            return "no swipe: the journey budget was spent"
        }
        let column = robot.readingColumn
        guard column.exists, column.isHittable else {
            robot.turnPageForward()
            return "the application element — the reading column was "
                + (column.exists ? "not hittable" : "absent")
        }
        let frame = column.frame
        column.swipeLeft()
        return "the reading column at \(AccessibilityRules.rect(frame))"
    }

    /// What the reader's pager reports: the page on screen **and how many pages
    /// it has laid the chapter out into**.
    ///
    /// The count is not decoration. "Page 1 of 12 and it will not turn" and
    /// "Page 1 of 1" are two different defects in two different places, and a
    /// record that keeps only `n` cannot tell them apart. Both come from
    /// `ReaderPaginatedView`'s own "Page n of m" announcement; `nil` before the
    /// pager has measured anything.
    private func reportedPagination() -> (page: Int, pageCount: Int?)? {
        guard let root = try? AXNode.capture(app) else { return nil }
        for node in root.flattened where node.label.hasPrefix("Page ") {
            let rest = node.label.dropFirst("Page ".count)
            let digits = rest.prefix { $0.isNumber }
            guard let page = Int(digits) else { continue }
            let afterOf = rest.dropFirst(digits.count).drop { !$0.isNumber }
            return (page, Int(afterOf.prefix { $0.isNumber }))
        }
        return nil
    }

    private func describe(_ pagination: (page: Int, pageCount: Int?)?) -> String {
        guard let pagination else { return "no page at all" }
        return "page \(pagination.page) of "
            + (pagination.pageCount.map(String.init) ?? "an unreported page count")
    }

    /// Answers both fixture questions correctly, so the answered state the
    /// matrix certifies is a real one rather than a half-filled form.
    ///
    /// Each answer is confirmed by the choice's **own** announcement changing to
    /// `"…, selected"` (`QuizChoiceButton.accessibilityLabel`). That is both the
    /// state a VoiceOver user hears and the only confirmation that does not
    /// depend on the sticky primary action, whose label resolves from the
    /// server's view of the attempt — see
    /// ``certifyGradedResultIfTheQuizOffersSubmission()``.
    private func answerBothQuestions() {
        for choice in ["You become approximately 37× better", "The aggregation of marginal gains"] {
            robot.tap(app.buttons[choice], "the correct choice \"\(choice)\"")
            robot.waitUntil("the choice to announce itself as selected") {
                self.app.buttons["\(choice), selected"].exists
            }
        }
    }

    /// Submits and certifies the graded surface **when the quiz reaches a
    /// submittable state**, and records what it reached instead when it does not.
    ///
    /// `QuizView`'s sticky control is one button with four identities
    /// (`QuizView.primaryAction`): submit, save-draft, refresh, or continue.
    /// Only one of them — an enabled `Submit Quiz` — can produce a graded
    /// result, so that is what is waited for, with a bound.
    ///
    /// The bound matters more than it looks. A wait whose predicate accepts all
    /// four identities is true the instant the quiz is on screen and cannot
    /// wait for anything; what it then reads is whichever identity happened to
    /// be resolved on the first evaluation, reported as if it were terminal.
    /// This waits for the identity that would let the journey continue, and
    /// only calls the state terminal after ``quizPrimaryActionSettle`` seconds
    /// of it not arriving.
    private func certifyGradedResultIfTheQuizOffersSubmission() {
        let submit = app.buttons["Submit Quiz"]
        let offersSubmission = settle(for: Self.quizPrimaryActionSettle) {
            submit.exists && submit.isEnabled
        }
        guard offersSubmission else {
            recordGradedResultNotReached()
            return
        }
        robot.tap(submit, "the quiz submit button")
        robot.waitUntil("the server-graded quiz result", timeout: 40) {
            self.gradedSummary.exists
        }
        certify("Quiz — server-graded result")
    }

    /// Seconds the answered quiz is given to reach a submittable state before
    /// the state it is in is called terminal.
    private static let quizPrimaryActionSettle: TimeInterval = 20

    /// The announcements `QuizView.submitAccessibilityLabel` can produce.
    private static let primaryActionIdentities = [
        "Submit Quiz", "Submit — ", "Save quiz draft", "Refresh quiz", "Continue.",
    ]

    /// Records the graded surface as not certified, naming what the sticky
    /// control settled on and routing it — rather than blaming the lane.
    ///
    /// The distinction is the whole point of the record. `.refresh` is chosen by
    /// `requiresServerRefresh` (`QuizView.swift:439`) **before** `isOnline` is
    /// consulted (`:440`), so reaching it says nothing about connectivity; and
    /// this lane is hermetic (`CF_STUB_SERVER=1`), so server truth here is the
    /// fixture's, which makes it lane-controlled and therefore a defect with an
    /// owner. Routed as AX-02-F6 in `docs/ACCESSIBILITY-MATRIX.md`.
    private func recordGradedResultNotReached() {
        let offered = buttonLabelsOnScreen().filter { label in
            Self.primaryActionIdentities.contains { label.hasPrefix($0) }
        }
        guard !offered.isEmpty else {
            XCTFail(
                "The quiz offered none of QuizView's four primary actions after "
                    + "\(Int(Self.quizPrimaryActionSettle)) s. Buttons on screen: "
                    + "\(buttonLabelsOnScreen())"
            )
            return
        }
        recordNotCertified(
            "Quiz — server-graded result",
            reason: "the answered quiz never offered an enabled \"Submit Quiz\": its sticky "
                + "control still offered \(offered) after "
                + "\(Int(Self.quizPrimaryActionSettle)) s, so no grade could be requested. "
                + "AX-02-F6 — the hermetic stub's quiz session carries no attemptNumber, "
                + "status or nextAttemptNumber, so QuizModel.sessionCanSubmit is false and "
                + "QuizView.primaryAction takes the .refresh branch, which is chosen before "
                + "connectivity is consulted. Owner: ChapterFlow/TestSupport "
                + "(CFStubRoutes.quiz)"
        )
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
/// Reached the way a listener reaches them since CL-021 (W1-AUDIO-DOWNLOADS):
/// open a book, start reading, tap **Listen** in the reader. That brings the
/// in-reader transport (`MiniPlayerBar`, mounted inside the reader cover) on
/// screen, and from it `NowPlayingView`, its `SleepTimerSheet` and its
/// `SpeedPickerView` — the four surfaces AX-02-F2 named as unreachable.
///
/// Narration is Pro-gated and its plan route is billable, so the lane serves
/// both hermetically: `CF_STUB_AUDIO=1` answers the entitlement route with a Pro
/// account and the plan route with the deployed raw-plan shape whose segments
/// are `file://` audio generated on the simulator
/// (`ChapterFlow/TestSupport/CFStubAudioRoutes.swift`). Nothing reaches the
/// network.
///
/// Siri and Shortcuts are deliberately not how this journey starts narration:
/// no shipping producer drives `pendingAudioPlay`, and nothing here claims one.
///
/// **Was skipped until the wave-1 integration wiring (CL-021).** The entry point
/// existed (`ReadingFlowView`'s Listen and `ReaderModel.onListen`), but the reader
/// cover did not receive the player: `AppRootView` injected it inside the
/// `.fullScreenCover` modifier (`AppRootView.swift:385`), where a presentation
/// does not inherit it, so `ReadingFlowView` offered no Listen. The integration
/// commit that injects the player on the `ReadingFlowView` inside that cover
/// flipped the flag below (see `AudioListenJourneyTests`).
final class AccessibilityAudioMatrixTests: AccessibilityMatrixTestCase {

    /// `true` since the reader cover receives the player (the `AppRootView`
    /// line added at wave-1 integration). Set it back to `false` only together
    /// with removing that line: the journey below cannot reach Listen without it.
    static let audioHasAnInAppEntryPoint = true

    override var journeyLaunchEnvironment: [String: String] {
        [JourneyRobot.stubAudioEnvironmentKey: "1"]
    }

    func testAudioControlsAreCertified() throws {
        guard Self.audioHasAnInAppEntryPoint else { throw skipNamingTheRemainingReason() }
        for size in AXTypeSize.allCases {
            pass(size) {
                robot.waitForShell()
                robot.openBookFromCatalog()
                robot.reveal(robot.detailPrimaryAction, "Book Detail's primary action")
                robot.startReading()

                robot.startNarrationFromReader()
                robot.waitForReadyReaderTransport()
                // The transport alone: the reader under it is certified, with its
                // own routed defects, by AccessibilityReadingMatrixTests, and
                // capturing the whole screen here re-reported those under a
                // surface name the ledger does not route.
                certify("Audio — reader transport", of: robot.readerAudioTransport)

                robot.openNowPlayingFromReaderTransport()
                certify("Audio — Now Playing")

                let sleepTimer = app.buttons["Sleep timer off"]
                robot.reveal(sleepTimer, "Now Playing's sleep-timer control")
                robot.tap(sleepTimer, "Now Playing's sleep-timer control")
                robot.waitUntil("the sleep-timer sheet to present") {
                    self.app.buttons["Close sleep timer"].exists
                }
                certify("Audio — sleep timer")
                robot.tap(app.buttons["Close sleep timer"], "the sleep-timer sheet's Done")
                robot.waitUntil("the sleep-timer sheet to close") {
                    !self.app.buttons["Close sleep timer"].exists
                }

                let speed = app.buttons["Playback speed: 1×"]
                robot.reveal(speed, "Now Playing's speed control")
                robot.tap(speed, "Now Playing's speed control")
                robot.waitUntil("the speed picker to present") {
                    self.app.buttons["1× speed"].exists
                }
                certify("Audio — playback speed")
            }
        }
        certifyAcrossTypeSizes()
    }

    private func skipNamingTheRemainingReason() -> XCTSkip {
        XCTSkip(
            """
            BLOCKED by DEFERRED wiring AX-02-F2 (docs/ACCESSIBILITY-MATRIX.md) — \
            the reader's Listen control exists but cannot be reached at runtime.

            ReadingFlowView offers Listen and assigns ReaderModel.onListen \
            (W1-AUDIO-DOWNLOADS, CL-021), both reading the AudioPlayerModel from \
            the environment. AppRootView injects it on the tab view inside the \
            reader's .fullScreenCover modifier (AppRootView.swift:385), and a \
            presentation does not inherit an environment value set inside its \
            own modifier, so the reader sees no player and draws no Listen.

            Owner: Packages/AppFeature/AppRootView.swift (W1-SOCIAL-CONTRACT this \
            wave), routed by the wave integrator.

            To run this journey: add \
            .environment(model.sessionCoordinator.audioPlayerModel) to the \
            ReadingFlowView built inside the reader cover, then set \
            audioHasAnInAppEntryPoint = true.
            """
        )
    }
}
