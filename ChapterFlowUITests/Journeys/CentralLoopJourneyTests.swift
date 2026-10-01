import XCTest

/// WP-JOURNEY-01 — the central loop, driven end to end.
///
/// Discover → Book Detail → Reader → a real reader action → Quiz → server-graded
/// pass and unlock. Every assertion here names something that is **only**
/// reachable by performing the step before it:
///
/// | Step | Assertion only reachable by doing it |
/// |---|---|
/// | Detail opened | `book-detail-primary-action` — exists on no other screen |
/// | Reader opened | the chapter title, which is in no catalog or detail row |
/// | Position moved | the scrubber's own read-percentage value |
/// | Read to the end | the chapter-end quiz CTA, gated on read percent ≥ 0.85 |
/// | Quiz submitted | the server's graded score and unlock banner |
///
/// Contrast with the suite this package was written against: the existing
/// `ReadQuizUnlockFlowTests.testTappingBookOpensDetail` asserts
/// `app.cells.firstMatch` — cells that are already on screen *before* the tap,
/// in the catalog it is tapping from. It passes whether or not detail opens.
/// That test is left exactly as it is; this file adds the depth it never had.
///
/// **Status: runs end to end, and this is the first revision at which it does.**
/// The reader steps were unblocked first — WP-READER-SEEK-01 fixed the position
/// defects and WP-READER-STALL-01 cleared `READER-SCROLL-STALL`, so the drag
/// carries the reader through the whole chapter, to the CTA at 85 percent read
/// and on to the chapter's last block. What remained was the **quiz**, and it
/// was never the quiz screen: **AX-02-F6** (docs/ACCESSIBILITY-MATRIX.md), the
/// hermetic stub serving a quiz session no client could submit. Its owner —
/// `ChapterFlow/TestSupport`, `CFStubRoutes` — has now made both quiz fixtures
/// contract-faithful to the deployed routes, so the attempt this journey
/// answers carries the server's own attempt identity and the grade it comes
/// back with carries the server's own counts. Nothing here is skipped, and
/// nothing here is trimmed to the part that passes.
final class CentralLoopJourneyTests: JourneyTestCase {

    /// First use: the server says this book has not been started, so the journey
    /// drives the real `POST .../start` path rather than a resume.
    override var journeyLaunchEnvironment: [String: String] {
        ["CF_STUB_BOOK_NOT_STARTED": "1"]
    }

    /// Populated first-use path: nothing has been read, so detail offers the
    /// start action, and the loop runs to a server-graded pass.
    func testDiscoverToDetailToReaderActionToGradedQuiz() throws {
        robot.waitForShell()
        robot.openBookFromCatalog()

        // Detail: populated, and its primary action is a real, enabled control.
        // Server authority: not-started, entitled, so the action is a real start
        // — not the disabled "Reading Status Unavailable" fail-closed state.
        robot.waitUntil("the detail primary action to offer a first-use start") {
            self.robot.detailPrimaryAction.exists
                && self.robot.detailPrimaryAction.isEnabled
                && self.robot.detailPrimaryAction.label == "Start Reading"
        }
        // Server authority, visible only on Detail: the manifest's two chapters
        // and their reading time, under an authoritative (not "unavailable")
        // progress reading. The fail-closed state renders "Reading progress
        // unavailable" here instead, so this distinguishes the two.
        XCTAssertTrue(
            app.descendants(matching: .any).matching(
                NSPredicate(
                    format: "label == %@",
                    "0 of 2 chapters completed. 38 minutes total reading time."
                )
            ).firstMatch.exists,
            "Book Detail must render the manifest under an authoritative progress reading"
        )

        robot.startReading()

        // A real reader action: the position the model derives from the block
        // actually on top, moved by actually scrolling — the path that banks
        // reading time and schedules the durable position write.
        let openedAt = robot.positionValue
        robot.readForward(swipes: 2)
        XCTAssertNotEqual(openedAt, robot.positionValue)

        // The quiz CTA is not on screen part-way through: it is gated on
        // readPercent ≥ 0.85, so an app that offered it here would be offering a
        // quiz for a chapter the reader has not reached the end of.
        let quizCTA = app.buttons["Take the quiz for this chapter"]
        XCTAssertFalse(
            quizCTA.exists,
            "The chapter-end CTA must not be offered from the middle of the chapter"
        )

        // Reading to the END is what unlocks the quiz CTA; it cannot be reached
        // without actually getting there. The loop stops on the reader's own
        // signal — the position no longer advancing — so a regression that
        // stalls the reader fails here rather than a constant running out.
        robot.readForward(until: "the chapter-end quiz CTA") { quizCTA.exists }
        XCTAssertGreaterThanOrEqual(
            robot.positionPercent,
            85,
            "The CTA must be gated on the read percentage the model measured, not on arrival"
        )
        robot.tap(quizCTA, "the chapter-end quiz CTA")

        answerAndSubmitQuiz()

        // The end state: the *server's* grade. `QuizResultView` combines the
        // whole score summary into one accessibility element, so this single
        // label carries score, correct count and unlock together — all of them
        // values only a completed submission can produce.
        let summary = app.descendants(matching: .any).matching(
            NSPredicate(
                format: "label == %@",
                "Quiz passed. Score: 100 percent. 2 of 2 correct. Next chapter unlocked"
            )
        ).firstMatch
        robot.waitUntil("the server-graded quiz result", timeout: 40) { summary.exists }
    }

    /// Repeated action: tapping the primary action twice must not leave two
    /// readers stacked, and the second entry must still be a working reader.
    func testRepeatedStartTapsLandInOneWorkingReader() {
        robot.waitForShell()
        robot.openBookFromCatalog()

        // Server authority: not-started, entitled, so the action is a real start
        // — not the disabled "Reading Status Unavailable" fail-closed state.
        robot.waitUntil("the detail primary action to offer a first-use start") {
            self.robot.detailPrimaryAction.exists
                && self.robot.detailPrimaryAction.isEnabled
                && self.robot.detailPrimaryAction.label == "Start Reading"
        }
        // Both taps land, or the test fails.
        //
        // `doubleTap()` delivers two touches in one gesture, inside the system
        // double-tap interval, so the second one necessarily arrives while the
        // cover is still presenting. The earlier shape here —
        // `if action.exists && action.isHittable { action.tap() }` — is the
        // silent no-op `JourneyRobot`'s own contract forbids: the
        // activity log for the passing run showed one tap, an existence check,
        // and then the reader being closed, so the test reported green having
        // performed the single tap it was written to rule out.
        robot.doubleTap(robot.detailPrimaryAction, "the detail primary action")

        // Wait for the reader to have published its **position control**, not
        // merely its chapter title, before counting anything.
        //
        // `XCUIElementQuery.count` is an instantaneous sample. Unlike `exists`
        // it does not re-snapshot and does not wait, so it reports whatever the
        // accessibility hierarchy happened to hold at that microsecond. The
        // chapter title reaches that hierarchy *before* the reader's control bar
        // does, so gating on the title alone left this count sampling a reader
        // that was still arriving.
        //
        // Measured, 10 consecutive runs of this journey on iPhone 17 Pro /
        // iOS 26.5 with the counts instrumented at this exact point:
        // `app.sliders.count` read 0 in 4 of them and
        // `app.sliders.matching(identifier:)` read 0 in 2 — while in every one
        // of those runs `app.sliders["Chapter position"].exists` was `true`,
        // `matching(NSPredicate(label ==))` was 1, and the hierarchy dump taken
        // immediately afterwards showed exactly ONE scrubber, correctly
        // labelled and reporting `4 percent read`. So the reported
        // `("0") is not equal to ("1")` was a sample of an unsettled hierarchy;
        // the reader had presented once, and had presented correctly.
        //
        // This is the same gate `JourneyRobot.startReading` already waits on,
        // and it is strictly stronger than the one it replaces: it cannot be
        // satisfied by a reader that has not published its position control.
        // The assertion below is unchanged — still exactly one scrubber, so a
        // second stacked presentation still fails here.
        robot.waitUntil("the reader to load its chapter", timeout: 40) {
            self.app.staticTexts[JourneyRobot.chapterTitle].exists
                && self.robot.positionScrubber.exists
        }
        XCTAssertEqual(
            app.sliders.matching(identifier: "Chapter position").count,
            1,
            "Repeated start taps must not stack a second reader presentation"
        )

        robot.closeReader()
        robot.waitUntil("Book Detail to be on screen again") {
            self.app.navigationBars[JourneyRobot.bookTitle].exists
        }
    }

    // MARK: - Ask the Book

    /// W2-AI-ASK (CL-006, NL-app-store-submission-07, CL-124, CR2-networking-auth-core-09),
    /// red-team T: Ask from Book Detail on the **deployed framing**.
    ///
    /// The hermetic server answers `POST /book/books/{id}/ask` with the route's own
    /// `text/event-stream` body (`CFStubAskRoutes`). Every assertion below needs the
    /// step before it to have really happened:
    ///
    /// | Step | Assertion only reachable by doing it |
    /// |---|---|
    /// | First send | the AI-processing disclosure naming Anthropic — nothing is sent before Agree |
    /// | Agree | the stubbed answer text, which only a client that reads the SSE stream can show |
    /// | History | a thread row, which only a completed answer in the account store can produce |
    /// | Relaunch, reopen | the same answer with no new send, read back from the account store |
    /// | Second send under a 429 | the server's daily-limit message, no disclosure again, no Try again |
    ///
    /// At the wave base the client JSON-decoded the stream, so no answer could
    /// appear; with the consent gate removed no disclosure appears; without the
    /// account container there is no History and nothing to reopen.
    func testAskStreamsAnAnswerAfterConsent() {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.waitUntil("Book Detail's primary action to resolve") {
            self.robot.detailPrimaryAction.exists
        }

        openAsk()
        robot.waitUntil("Ask to offer its History") { self.app.buttons["ask-history"].exists }
        ask("What does Clear say about small habits?")

        // Consent first: the disclosure names the processor, and nothing has been sent.
        let agree = app.buttons["ai-disclosure-agree"]
        robot.waitUntil("the AI-processing disclosure to ask before anything is sent") {
            agree.exists && self.element(containing: "Anthropic").exists
        }
        XCTAssertFalse(answerText.exists, "No answer may arrive before the reader agrees")
        robot.tap(agree, "Agree on the AI-processing disclosure")

        // The answer, streamed over the deployed framing and completed by `done`.
        robot.waitUntil("the streamed answer", timeout: 30) { self.answerText.exists }
        XCTAssertFalse(app.descendants(matching: .any)["ask-failure"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["ask-streaming"].exists)

        // History, one tap away: the thread this answer created, then its exchange.
        robot.tap(app.buttons["ask-history"], "the Ask History button")
        let thread = app.descendants(matching: .any)["ask-history-thread"].firstMatch
        robot.waitUntil("History to list this book's thread") {
            thread.exists && self.element(containing: JourneyRobot.bookTitle).exists
        }
        robot.tap(thread, "the Atomic Habits thread in History")
        robot.waitUntil("the thread to show its exchange") {
            self.answerText.exists && self.element(containing: "What does Clear say about small habits?").exists
        }

        // Relaunch with the server's daily cap switched on. The answer comes back
        // from the account store, consent is remembered, and the cap is shown as
        // the server's daily limit with no retry that cannot succeed.
        app.launchEnvironment["CF_STUB_ASK_LIMIT"] = "1"
        relaunchApp()
        robot.waitForShell()
        robot.openBookFromCatalog()
        openAsk()
        robot.waitUntil("the kept answer to reload with the sheet") { self.answerText.exists }
        ask("And what about identity?")
        let limit = app.descendants(matching: .any)["ask-daily-limit"]
        robot.waitUntil("the server's daily-limit message") {
            limit.exists && limit.label.contains("Daily question limit reached (5/day)")
        }
        XCTAssertFalse(agree.exists, "Consent is kept: the disclosure is not shown again")
        XCTAssertFalse(app.buttons["ask-try-again"].exists, "A daily cap offers no Try again")
        XCTAssertFalse(app.buttons["Try Again"].exists, "A daily cap offers no Try again")
        XCTAssertFalse(limit.label.contains("going a little fast"))
    }

    /// The stubbed answer text (`CFStubAskRoutes.answerTokens`).
    private var answerText: XCUIElement {
        element(containing: "small habits compound into remarkable results")
    }

    private func element(containing text: String) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", text))
            .firstMatch
    }

    private func openAsk() {
        robot.tap(app.buttons["Ask the book a question"], "the Ask toolbar button")
        robot.waitUntil("the Ask sheet to present its input") {
            self.app.descendants(matching: .any)["ask-input"].exists
        }
    }

    private func ask(_ question: String) {
        let input = app.descendants(matching: .any)["ask-input"].firstMatch
        robot.tap(input, "the Ask input")
        input.typeText(question)
        let send = app.buttons["ask-send"]
        robot.waitUntil("Send to enable") { send.exists && send.isEnabled }
        robot.tap(send, "Send")
    }

    // MARK: - Quiz

    /// Answers both fixture questions with their correct choices and submits.
    private func answerAndSubmitQuiz() {
        robot.waitUntil("the quiz to load its questions", timeout: 40) {
            self.app.navigationBars["Chapter 1 Quiz"].exists
                && self.app.buttons["You become approximately 37× better"].exists
        }
        // Nothing is answered yet, and the submit control says so rather than
        // sitting there enabled over an empty attempt.
        XCTAssertTrue(
            app.buttons["Submit — 0 of 2 answered"].exists,
            "An unanswered quiz must not offer a submittable action"
        )

        robot.tap(
            app.buttons["You become approximately 37× better"],
            "the correct choice for question one"
        )
        robot.waitUntil("the first answer to be recorded") {
            self.app.buttons["Submit — 1 of 2 answered"].exists
        }

        robot.tap(
            app.buttons["The aggregation of marginal gains"],
            "the correct choice for question two"
        )

        let submit = app.buttons["Submit Quiz"]
        robot.waitUntil("Submit Quiz to become enabled once both are answered") {
            submit.exists && submit.isEnabled && submit.isHittable
        }
        submit.tap()
    }
}
