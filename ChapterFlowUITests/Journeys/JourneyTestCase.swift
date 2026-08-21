import XCTest

/// The wall-clock budget one journey is allowed to spend.
///
/// XCUI **waits** are bounded by `XCTWaiter`, but XCUI **interactions** are not:
/// `tap`, `press(forDuration:thenDragTo:)` and `adjust` each carry XCTest's own
/// multi-minute internal retry budget (app-idle waits, "Find the Target
/// Application" retries, two 60 s accessibility-snapshot attempts). A journey
/// that hits an unresponsive app therefore burns minutes inside a single
/// interaction with nothing failing — measured at 364 s for one drag.
///
/// This is the explicit per-journey bound: the robot checks it before every wait
/// and every interaction, so the journey fails with what it was doing and how
/// long it had taken, rather than being killed by the harness or silently
/// consuming the lane's time. It is a floor, not a substitute, for
/// `XCTestCase.executionTimeAllowance` — see ``JourneyTestCase``.
final class JourneyBudget {
    let limit: TimeInterval
    private var startedAt = Date()

    init(limit: TimeInterval) {
        self.limit = limit
    }

    func start() {
        startedAt = Date()
    }

    var elapsed: TimeInterval { Date().timeIntervalSince(startedAt) }

    var isExhausted: Bool { elapsed > limit }
}

/// Base class for the WP-JOURNEY-01 journeys.
///
/// Adds two bounds the inherited `CFUITestCase` does not have:
///
/// 1. ``JourneyBudget`` — an in-test wall-clock bound the robot enforces around
///    every wait and interaction, so a stalled app fails the journey instead of
///    parking inside one XCUI interaction for minutes.
/// 2. `executionTimeAllowance` — the harness-level stop for the case the budget
///    cannot see, namely an interaction that never returns control to the test.
///    It only takes effect when the lane is run with `-test-timeouts-enabled
///    YES`, which is why both committed XCUITest lanes
///    (`.github/workflows/pr.yml`, `.github/workflows/pr-v2.yml`) pass that flag.
///    Without it in the lane this line is decoration, so the flag and this
///    setting have to be changed together.
///
/// It also puts every journey on **freshly reset account state** — see
/// `TestEnv.resetAccountState`. Journeys assert on durability, and durability
/// assertions are the ones a previous run can satisfy for free.
class JourneyTestCase: CFUITestCase {

    /// 240 s. The slowest journey here (write a note, relaunch, resume) is
    /// measured at ~70 s end to end on a warm simulator, so this is roughly 3×
    /// the real cost — loose enough not to fire on a slow machine, tight enough
    /// that a hang fails inside one lane rather than at the end.
    private(set) var budget = JourneyBudget(limit: 240)

    /// A note body unique to this run of this test.
    ///
    /// Not a shared literal, and the reason is a real vacuity rather than
    /// tidiness: the container is not reinstalled between runs, so a fixed body
    /// makes "the note survived relaunch" satisfiable by the note the *previous*
    /// run wrote — the journey then passes against an app that persists nothing.
    /// Combined with the account reset this is belt and braces, and deliberately
    /// so: the assertion must be about work *this* run did even if the reset
    /// seam is ever removed.
    private(set) var noteBody = ""

    /// Journey-specific launch environment.
    ///
    /// Subclasses override this instead of `extraLaunchEnvironment`, which this
    /// class owns so the account reset cannot be dropped by an override that
    /// simply forgot about it.
    var journeyLaunchEnvironment: [String: String] { [:] }

    override var extraLaunchEnvironment: [String: String] {
        var environment = journeyLaunchEnvironment
        environment[TestEnv.resetAccountState] = "1"
        return environment
    }

    var robot: JourneyRobot { JourneyRobot(app: app, budget: budget, noteBody: noteBody) }

    override func setUp() {
        // Enforced by the lanes' `-test-timeouts-enabled YES`.
        executionTimeAllowance = 300
        noteBody = "Journey note \(UUID().uuidString.prefix(8))"
        super.setUp()
        budget.start()
    }

    /// Flip to `true` to run the journey blocked by `QUIZ-SUBMIT-STATE-LABEL`.
    ///
    /// Everything this constant used to gate about the *reader* is fixed. The
    /// position defects went with WP-READER-SEEK-01, and the drag itself —
    /// `READER-SCROLL-STALL`, which wedged the app's main thread inside SwiftUI
    /// layout for a sustained drag — went with WP-READER-STALL-01. Reading a
    /// whole chapter with a finger, to the chapter-end CTA, now runs in this
    /// lane: ``ReaderPositionPathsJourneyTests/testReadingTheChapterByDraggingCarriesTheReaderToItsEnd()``.
    ///
    /// What is left blocked is one step further on, on the quiz, and it is named
    /// and measured below.
    static let runsJourneysBlockedByQuizSubmitState = false

    /// Skips a journey a product defect currently makes impossible, naming it.
    ///
    /// Never used to skip something that merely fails: `flow` must be blocked by
    /// a defect that is reported and reproducible, and the message has to carry
    /// enough for the next reader to reproduce it without this file.
    func skipBlockedByQuizSubmitState(_ flow: String) throws {
        guard !Self.runsJourneysBlockedByQuizSubmitState else { return }
        throw XCTSkip(
            """
            BLOCKED by product defect QUIZ-SUBMIT-STATE-LABEL \
            (docs/PerfBudget.md) — \(flow).

            Measured on iPhone 17 Pro / iOS 26.5, this lane, with the reader \
            fixed: the journey now reads the whole chapter by dragging, reaches \
            the chapter-end CTA at 85 percent read, opens the quiz and loads its \
            questions ("You become approximately 37× better" is on screen) — and \
            then fails at 28.2 s on "An unanswered quiz must not offer a \
            submittable action". The quiz's sticky control is not labelled \
            "Submit — 0 of 2 answered" on a freshly loaded, unanswered attempt, \
            which is the label `QuizView.submitAccessibilityLabel` gives it only \
            when its primary action is `.submit`. Which action it actually \
            offers in this lane, and whether that is right, is a QuizFeature \
            question and is NOT in WP-READER-STALL-01's write roots.

            The reader half of this journey is not skipped with it: the drag \
            path is read end to end by \
            ``ReaderPositionPathsJourneyTests/testReadingTheChapterByDraggingCarriesTheReaderToItsEnd()``, \
            which runs in this lane and asserts the same 85 percent gate.

            To reproduce: set `runsJourneysBlockedByQuizSubmitState = true` in \
            JourneyTestCase.swift and run this test.
            """
        )
    }

    /// Terminates and relaunches the app, keeping everything the user's account
    /// wrote in the previous process.
    ///
    /// Deliberately not a fresh install, and deliberately **not** another
    /// account reset: the reset is a first-launch-only seam, so it is dropped
    /// from the launch environment here. Leaving it in would wipe the very state
    /// the relaunch exists to interrogate — a resume journey would then be
    /// asserting against an app that had just been handed a blank disk.
    func relaunchApp() {
        app.launchEnvironment.removeValue(forKey: TestEnv.resetAccountState)
        app.terminate()
        robot.waitUntil("the app to terminate", timeout: 30) {
            self.app.state == .notRunning
        }
        app.launch()
        robot.waitUntil("the app to be running again", timeout: 60) {
            self.app.state == .runningForeground
        }
    }
}
