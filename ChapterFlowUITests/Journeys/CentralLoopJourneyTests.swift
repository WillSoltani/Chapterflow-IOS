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
        // One agreement covers every AI feature, so the sheet names each of them.
        for covered in ["Ask about a book", "Ask for feedback on a reflection", "Submit a scenario"] {
            XCTAssertTrue(element(containing: covered).exists, "The disclosure does not mention: \(covered)")
        }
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

// MARK: - W3-READER-LOOP: the loop closes inside the reader

/// W3-READER-LOOP, red-team B (CL-011 NAV, CL-034 QUIZ-CONT) and the V2-18 pin.
///
/// `CF_STUB_READER_LOOP=1` (`CFStubJourneyFixtures.readerLoopBody(for:)`) serves a
/// reader who has passed chapter 1: chapter 1 and the deployed-shape chapter 2 both
/// say chapter 2 is unlocked, so Next is a real control here. Every assertion
/// needs the step before it to have happened inside the SAME presented reader:
///
/// | Step | Assertion only reachable by doing it |
/// |---|---|
/// | Next | chapter 2's title in the reader, chapter 1's gone, `Close reader` still there |
/// | Contents → chapter 1 | chapter 1's title back in the same reader |
/// | Quiz pass → Continue | chapter 2's title in the reader, not the tab shell |
///
/// At the wave base Next and the contents rows fired into a `nil` hook, and the
/// quiz's Continue closed the reader (`quizContext = nil; onDismiss()`).
final class ReaderLoopJourneyTests: JourneyTestCase {

    /// `CFStubJourneyFixtures.chapterTwoTitle` and `identityBreakdown`: chapter 2's
    /// title and its opening paragraph, which is in no other fixture.
    static let chapterTwoTitle = "How Habits Shape Your Identity"
    static let chapterTwoParagraph = "Identity journey paragraph: lasting change starts with who you believe you are."

    override var journeyLaunchEnvironment: [String: String] {
        ["CF_STUB_READER_LOOP": "1"]
    }

    /// Next opens chapter 2 in place; a contents row opens chapter 1 again. On an
    /// iPad (the iPad lane) the contents are the regular-width sidebar, on an
    /// iPhone the sheet: the same rows, so the same journey covers both.
    func testNextAndContentsRowOpenTheChapter() {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        let next = app.buttons["Next chapter"]
        robot.waitUntil("Next to be offered for the unlocked chapter 2") { next.exists && next.isEnabled }
        robot.tap(next, "the reader's Next chapter control")
        requireChapterTwo("Next to open chapter 2 inside the reader")

        robot.tap(robot.tableOfContentsButton, "the reader's Table of Contents control")
        let chapterOneRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Chapter 1: \(JourneyRobot.chapterTitle)"))
            .firstMatch
        robot.tap(chapterOneRow, "chapter 1's row in the contents")
        requireChapter(
            JourneyRobot.chapterTitle,
            paragraph: JourneyRobot.readerParagraph,
            replacing: Self.chapterTwoParagraph,
            "the contents row to open chapter 1 inside the reader"
        )
    }

    /// A server-confirmed pass, then the quiz's Continue: chapter 2 opens in the
    /// reader that is already presented, never the tab shell behind it.
    func testPassingTheQuizAndContinuingOpensChapterTwo() {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        let quizCTA = app.buttons["Take the quiz for this chapter"]
        robot.readForward(until: "the chapter-end quiz CTA") { quizCTA.exists }
        robot.tap(quizCTA, "the chapter-end quiz CTA")
        ReaderLoopQuizSteps(app: app, robot: robot).answerAndSubmit()

        let graded = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@", "Quiz passed. Score: 100 percent. 2 of 2 correct. Next chapter unlocked")
        ).firstMatch
        robot.waitUntil("the server-graded pass", timeout: 40) { graded.exists }

        let continueToNext = app.buttons.matching(NSPredicate(format: "label == %@", "Continue to the next chapter"))
        var hittable: XCUIElement { continueToNext.allElementsBoundByIndex.first { $0.isHittable } ?? continueToNext.firstMatch }
        robot.waitUntil("Continue to be offered on the confirmed pass") { hittable.exists && hittable.isHittable }
        robot.tap(hittable, "Continue on the quiz result")

        requireChapterTwo("Continue to open chapter 2 inside the reader")
    }

    /// V2-18: the Ask consent journey twice on one install, each launch with the
    /// hermetic account reset. The second launch is a fresh account, so the
    /// AI-processing disclosure must ask again. At the wave base the reset swept
    /// only the app-group defaults, the consent stayed granted in `.standard`, and
    /// the second Ask streamed an answer with no disclosure.
    func testAskConsentIsAskedAgainAfterAHermeticReset() {
        let ask = ReaderLoopAskSteps(app: app, robot: robot)
        ask.openAskFromDetail()
        ask.send("What does Clear say about small habits?")
        robot.waitUntil("the AI-processing disclosure on the first Ask") { ask.agree.exists }
        robot.tap(ask.agree, "Agree on the AI-processing disclosure")
        robot.waitUntil("the streamed answer after consent", timeout: 30) { ask.answer.exists }

        // Same install, a new launch WITH the reset seam (unlike `relaunchApp()`).
        app.launchEnvironment[TestEnv.resetAccountState] = "1"
        app.terminate()
        robot.waitUntil("the app to terminate", timeout: 30) { self.app.state == .notRunning }
        app.launch()
        robot.waitUntil("the app to be running again", timeout: 60) { self.app.state == .runningForeground }

        ask.openAskFromDetail()
        ask.send("What does Clear say about small habits?")
        robot.waitUntil("the disclosure to ask again for the reset account") { ask.agree.exists }
        XCTAssertFalse(ask.answer.exists, "No answer may arrive for a reset account before it agrees")
    }

    private func requireChapterTwo(_ description: String) {
        requireChapter(
            Self.chapterTwoTitle,
            paragraph: Self.chapterTwoParagraph,
            replacing: JourneyRobot.readerParagraph,
            description
        )
    }

    /// Chapter `title` and its opening `paragraph` are in a presented reader, and
    /// the other chapter's opening paragraph is not: the chapter was replaced in
    /// place. Paragraphs, not titles, carry the negative half — Book Detail stays
    /// in the hierarchy under the reader cover and lists every chapter's title.
    private func requireChapter(_ title: String, paragraph: String, replacing previous: String, _ description: String) {
        robot.waitUntil(description, timeout: 40) {
            self.app.staticTexts[title].exists
                && self.block(paragraph).exists
                && !self.block(previous).exists
                && self.robot.positionScrubber.exists
                && self.app.buttons["Close reader"].exists
        }
    }

    /// A reader block, which carries its text as identifier and label.
    private func block(_ text: String) -> XCUIElement {
        app.staticTexts.matching(NSPredicate(format: "identifier == %@ OR label == %@", text, text)).firstMatch
    }
}

/// The quiz steps `CentralLoopJourneyTests` takes, for the reader-loop journey.
@MainActor
struct ReaderLoopQuizSteps {
    let app: XCUIApplication
    let robot: JourneyRobot

    func answerAndSubmit() {
        robot.waitUntil("the quiz to load its questions", timeout: 40) {
            self.app.buttons["You become approximately 37× better"].exists
        }
        robot.tap(app.buttons["You become approximately 37× better"], "the correct choice for question one")
        robot.waitUntil("the first answer to be recorded") { self.app.buttons["Submit — 1 of 2 answered"].exists }
        robot.tap(app.buttons["The aggregation of marginal gains"], "the correct choice for question two")
        let submit = app.buttons["Submit Quiz"]
        robot.waitUntil("Submit Quiz to enable") { submit.exists && submit.isEnabled && submit.isHittable }
        submit.tap()
    }
}

/// Ask from Book Detail, as `CentralLoopJourneyTests.testAskStreamsAnAnswerAfterConsent` drives it.
@MainActor
struct ReaderLoopAskSteps {
    let app: XCUIApplication
    let robot: JourneyRobot

    var agree: XCUIElement { app.buttons["ai-disclosure-agree"] }

    /// The stubbed answer text (`CFStubAskRoutes.answerTokens`).
    var answer: XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "small habits compound into remarkable results"))
            .firstMatch
    }

    func openAskFromDetail() {
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.waitUntil("Book Detail's primary action to resolve") { self.robot.detailPrimaryAction.exists }
        robot.tap(app.buttons["Ask the book a question"], "the Ask toolbar button")
        robot.waitUntil("the Ask sheet to present its input") {
            self.app.descendants(matching: .any)["ask-input"].exists
        }
    }

    func send(_ question: String) {
        let input = app.descendants(matching: .any)["ask-input"].firstMatch
        robot.tap(input, "the Ask input")
        input.typeText(question)
        let send = app.buttons["ask-send"]
        robot.waitUntil("Send to enable") { send.exists && send.isEnabled }
        robot.tap(send, "Send")
    }
}

// MARK: - Carried from W2-SOCIAL-SURFACES: the social surfaces, end to end

/// Invariants 35-36 (CL-114 / CL-115 evidence), red-team Y.
///
/// `CF_STUB_SOCIAL_SURFACES=1` serves one active pair, the partner's public
/// profile (`GET /book/users/{id}/profile`, the W1-BE-PROFILE-PREFS shape), an
/// examples-bearing chapter 1 and the reflections `GET`/`POST` (W1 shapes). The
/// `GET` serves `[]` until this launch's `POST` was answered, then the one item
/// the journey typed — so "Saved" after reopening the sheet is the server's read.
///
/// Elements with no accessibility identifier are queried by their visible label,
/// and listed for W7-A11Y-DESIGN in the W3-READER-LOOP report: the reflections
/// part's "Write a reflection" button, its "Your reflection" editor, its "Save
/// reflection" button and its rows.
final class SocialSurfacesJourneyTests: JourneyTestCase {

    /// `CFStubJourneyFixtures.socialPartnerName` / `socialReflectionText`.
    static let partnerName = "Riley Chen"
    static let reflectionText = "Journey reflection: I read one page with my morning coffee."

    override var journeyLaunchEnvironment: [String: String] {
        ["CF_STUB_SOCIAL_SURFACES": "1"]
    }

    func testPairDetailOpensPartnerProfile() {
        let steps = ProfileSocialSteps(app: app, robot: robot)
        steps.openLoadedProfile()
        robot.tap(steps.labelled("Reading Partners"), "the Reading Partners row")
        robot.waitUntil("the partners list", timeout: 30) { self.app.navigationBars["Reading Partners"].exists }

        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "\(Self.partnerName),"))
            .firstMatch
        robot.tap(row, "the active pair's row", timeout: 30)
        robot.waitUntil("the pair detail screen", timeout: 30) { self.app.navigationBars[Self.partnerName].exists }

        let viewProfile = app.descendants(matching: .any)["pairDetail.viewProfile"]
        steps.reveal(viewProfile, "the pair detail's View profile entry")
        robot.tap(viewProfile, "View profile (pairDetail.viewProfile)")

        robot.waitUntil("the partner's public profile, as the server sent it", timeout: 30) {
            steps.labelled("3 badges earned").exists && self.app.staticTexts[Self.partnerName].exists
        }
        XCTAssertFalse(app.descendants(matching: .any)["publicProfile.refusal"].exists, "The profile must not read as refused")
        XCTAssertFalse(steps.labelled("Profile not available").exists)
    }

    func testChapterEndReflectSavesAndReadsBack() {
        let steps = ProfileSocialSteps(app: app, robot: robot)
        robot.waitForShell()
        robot.openBookFromCatalog()
        robot.startReading()

        let reflect = app.buttons["Write a reflection on this chapter"]
        robot.readForward(until: "the chapter-end Reflect action") { reflect.exists }
        robot.tap(reflect, "the chapter-end Reflect action")
        robot.waitUntil("the chapter sheet", timeout: 30) { self.app.navigationBars["Apply this chapter"].exists }

        // Before the save the server lists nothing, so the example offers a first reflection.
        let write = steps.labelled("Write a reflection")
        steps.reveal(write, "the example's Write a reflection button")
        robot.tap(write, "Write a reflection")
        let editor = app.textViews["Your reflection"]
        robot.tap(editor, "the reflection editor")
        editor.typeText(Self.reflectionText)
        let save = steps.labelled("Save reflection")
        steps.reveal(save, "Save reflection")
        robot.tap(save, "Save reflection")

        let saved = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "Saved", Self.reflectionText))
            .firstMatch
        robot.waitUntil("the reflection to read Saved", timeout: 30) { saved.exists }

        // Read back: a new sheet loads the history from the server's GET.
        robot.tap(app.navigationBars["Apply this chapter"].buttons["Done"], "Done on the chapter sheet")
        robot.waitUntil("the chapter sheet to close") { !self.app.navigationBars["Apply this chapter"].exists }
        robot.tap(reflect, "the chapter-end Reflect action again")
        robot.waitUntil("the chapter sheet again", timeout: 30) { self.app.navigationBars["Apply this chapter"].exists }
        steps.reveal(saved, "the saved reflection")
        robot.waitUntil("the saved reflection read back from the server", timeout: 30) { saved.exists }
        XCTAssertTrue(steps.labelled("Write a new reflection").exists, "The example now has a reflection")
    }
}
