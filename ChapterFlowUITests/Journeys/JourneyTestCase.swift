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

    /// Flip to `true` to run the journeys blocked by the reader position defects.
    ///
    /// They are left off because they cannot pass: nothing available to a UI
    /// test can move this reader's measured read position, so every assertion
    /// downstream of "the reader has read some of the chapter" is unreachable.
    /// Off, they report as **skipped with the defects named**, which is the
    /// honest state — the assertions are here, whole and unweakened, and this
    /// constant is the only thing between the lane and the proof once the reader
    /// is fixed.
    static let runsJourneysBlockedByReaderPosition = false

    /// Skips a journey a product defect currently makes impossible, naming it.
    ///
    /// Never used to skip something that merely fails: `flow` must be blocked by
    /// a defect that is reported and reproducible, and the message has to carry
    /// enough for the next reader to reproduce it without this file.
    ///
    /// The enumeration below is bounded by the product's own structure, not by
    /// the list of things that happened to be tried. The read percentage is
    /// `(currentTopBlockIndex + 1) / blocks.count`, and `currentTopBlockIndex`
    /// has exactly **one** writer in the shipped app —
    /// `ReaderControlSurface`'s `.onChange(of: scrollPositionID)`. So a product
    /// path can only move the measured position by republishing that
    /// `.scrollPosition(id:)` binding, and each shipped path below was measured
    /// against that.
    func skipBlockedByReaderPosition(_ flow: String) throws {
        guard !Self.runsJourneysBlockedByReaderPosition else { return }
        throw XCTSkip(
            """
            BLOCKED by product defects READER-SCROLL-STALL, READER-SEEK-DEAD and \
            READER-PAGEMODE-POSITION-DEAD (docs/PerfBudget.md) — \(flow).

            Four product paths move this reader through a chapter. Every one of \
            them is broken, measured, not assumed:

            1. Dragging the reading column wedges the app's main thread inside \
            SwiftUI layout and it does not come back — 4½ minutes before the \
            harness gave up, 4 runs of 4 (READER-SCROLL-STALL).
            2. `positionScrubber.adjust(toNormalizedSliderPosition:)` dismisses \
            the reader: the failure dump shows Book Detail with no reader on \
            screen, 2 runs of 2.
            3. The scrubber's own seek path does nothing to the position. \
            Driving `ReaderControlsModel.pendingScrollAnchor` directly — the \
            exact value `ChapterScrubberView.onSeek` writes — leaves the read \
            percentage at the chapter-opening 4 % for 15 s, so \
            `didScrollToBlock` is never called and no position is banked \
            (READER-SEEK-DEAD). Measured with a temporary DEBUG control in \
            `ReaderToolbar`, which is why it is a product finding and not a \
            missing test seam: the seam worked and the product did not. The \
            annotations list's "jump to this note" is the same write reached \
            with no seam at all, and it banks nothing either — but there the \
            reader IS carried to the note: measured by frame, the chapter's \
            blocks move up 139.7 pt inside an unmoved reading column and the \
            noted block comes to rest 8 pt below its top, while the scrubber \
            holds 4 % for the full 15 s (2 runs of 2). A depth or tone switch \
            writes that anchor as well; that one is read off the code, not \
            measured here, so it is named and not counted.
            4. Paginated reading mode turns pages without banking anything: \
            `ReaderPaginatedView` is handed a page binding only, and nothing \
            maps a page back to a block, so `currentTopBlockIndex` is never \
            written while the reader pages through the chapter \
            (READER-PAGEMODE-POSITION-DEAD). See \
            ``ReaderPositionPathsJourneyTests`` for both measurements.

            To reproduce: set `runsJourneysBlockedByReaderPosition = true` in \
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
