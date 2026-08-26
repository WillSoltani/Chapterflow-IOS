import SwiftUI
import Testing
import Foundation
import Models
import Persistence
@testable import ReaderFeature

// MARK: - What immersion actually removes from the screen

/// WP-READER-03 round 3 — immersion hides *all* the chrome, and keeps the one
/// thing that is not chrome.
///
/// DESIGN_LANGUAGE_SPEC §Reader is binding here and states both halves: entering
/// immersion hides *"chrome (nav bar, progress, controls)"*, and the progress
/// line is shown *"while chrome visible"*. What shipped hid the navigation bar,
/// the status bar and the toolbar — and left the progress line, the completion
/// badges and the floating chapter-end panel on the page. The reading column was
/// never alone on it.
///
/// **Why this file exists at all, next to the lanes that were already green.**
/// Every existing immersion lane was blind to that:
///
/// - `ReaderCraftTests` grades ``ReaderTapAction`` and `toggleFocusMode`, which
///   are statements about a `Bool`.
/// - `ReaderCraftSnapshotTests.chromeHiddenDiffersFromChromeVisible` renders
///   `ReaderControlSurface`, which does not contain the progress chrome — the
///   two states differ by the toolbar alone, so it stays green with the progress
///   line pinned on screen forever.
/// - The XCUI journey asserted on the position scrubber, which lives in the
///   toolbar; the same blind spot, on a device.
///
/// So the claim is made where the composition is: the view tree `ReaderView` and
/// ``ReaderProgressHeader`` actually build. `ReaderCraftJourneyTests` makes the
/// on-device half of it, on the real chrome, through a real tap.
///
/// **And the half that must not move.** ``ReaderProgressHeader`` carries the
/// reader's one position observation as well as drawing the progress chrome, so
/// the obvious fix — not building the header at all while immersed — would stop
/// the reader banking their position, read percentage and reading time for as
/// long as they stayed in immersion. That is a worse defect than the one being
/// fixed and it is invisible from a snapshot, so it is pinned here in both
/// chrome states.
///
/// The walk reads built view values, which is what makes it honest: a chrome
/// state that is only a `Bool` cannot satisfy it, and a view that stops being
/// built turns it red. Nothing here rasterises anything, so this suite costs the
/// main actor nothing and cannot starve its neighbours.
///
/// ## Red proof, measured rather than asserted
///
/// A lane written alongside the fix it guards is worth nothing until somebody
/// has seen it fail, so it was made to. In a throwaway copy of this worktree the
/// `!controlsModel.isFocusModeActive` guard was deleted from
/// ``ReaderProgressHeader``, restoring exactly the shipped defect — the progress
/// chrome drawn in both chrome states. Result, `swift test --filter
/// ReaderImmersionChromeTests`, 5 tests:
///
/// - `progressChromeIsGoneInImmersion` — **red**, and on the value rather than
///   on a `nil`: `ReadingProgressBar(readPercent: 0.0, timeLeftMinutes: 9)` was
///   found in the immersed tree.
/// - `completionBadgesAreGoneInImmersion` — **red**, the second child of the same
///   header.
/// - `progressChromeIsDrawnOutsideImmersion` — **green**, which is the point: the
///   mutation is caught by the negative assertions and not by a positive control
///   that would have gone red for any breakage at all.
/// - `positionObservationSurvivesImmersion` and `chapterEndPanelFollowsTheChrome`
///   — **green**, correctly: neither is a claim about the guard that was removed.
///
/// The copy and its `.build` were deleted. What is **not** claimed: the on-device
/// half — `ReaderCraftJourneyTests` — was not run against the mutated build, so
/// its ability to fail is argued from its own positive assertion (it requires
/// ``JourneyRobot/progressChrome`` to exist *before* the tap) rather than
/// observed.
@MainActor
@Suite("Immersion leaves the reading column alone on the page")
struct ReaderImmersionChromeTests {

    // MARK: - The progress chrome

    @Test("the progress chrome is on the page while the chrome is up")
    func progressChromeIsDrawnOutsideImmersion() async throws {
        let reader = try await Self.loadedReader(suite: "cf.test.immersion.progress.visible")
        #expect(
            Self.firstView(ReadingProgressBar.self, in: reader.header(immersed: false).body) != nil,
            "the reader shows no progress line even with its chrome up"
        )
    }

    @Test("immersion takes the progress chrome off the page")
    func progressChromeIsGoneInImmersion() async throws {
        let reader = try await Self.loadedReader(suite: "cf.test.immersion.progress.hidden")
        #expect(
            Self.firstView(ReadingProgressBar.self, in: reader.header(immersed: true).body) == nil,
            "immersion left the progress line on screen: the reading column is not alone on the page"
        )
    }

    /// The completion badges are progress too, and they go with it. Stated
    /// separately because they are a second child of the same header, so a fix
    /// that hid only the bar would leave a row of badges floating over an
    /// otherwise bare column.
    @Test("immersion takes the completion badges with the progress line")
    func completionBadgesAreGoneInImmersion() async throws {
        let reader = try await Self.loadedReader(
            suite: "cf.test.immersion.badges",
            applied: .committed
        )
        await waitUntil(timeout: .seconds(5)) { reader.model.applicationState != .none }
        try #require(
            reader.model.applicationState != .none,
            "the fixture never reached a state that draws a completion badge"
        )

        #expect(
            Self.firstView(
                ChapterCompletionBadgesView.self,
                in: reader.header(immersed: false).body
            ) != nil,
            "a chapter with an application state shows no badge even with its chrome up"
        )
        #expect(
            Self.firstView(
                ChapterCompletionBadgesView.self,
                in: reader.header(immersed: true).body
            ) == nil,
            "immersion left the completion badges on screen"
        )
    }

    // MARK: - The position observation, which is not chrome

    /// ``ReaderProgressHeader`` stays mounted in immersion.
    ///
    /// This is the guard on the fix, not on the defect. The header is the only
    /// view in the reader that observes `measuredPosition`, so a version of this
    /// change that gated the header itself at the call site would satisfy every
    /// assertion above and silently stop a reader in immersion from banking
    /// anything they read.
    @Test("the reader keeps its position observation mounted in both chrome states")
    func positionObservationSurvivesImmersion() async throws {
        for immersed in [false, true] {
            let reader = try await Self.loadedReader(suite: "cf.test.immersion.observe.\(immersed)")
            if immersed { reader.controls.toggleFocusMode() }
            #expect(reader.controls.isFocusModeActive == immersed)

            #expect(
                Self.firstView(
                    ReaderProgressHeader.self,
                    in: ReaderView(readerModel: reader.model).body
                ) != nil,
                "the reader stopped observing its own position (immersed: \(immersed)), so nothing read in immersion is banked"
            )
        }
    }

    // MARK: - The chapter-end panel

    /// The floating chapter-end panel is controls, and it occupies the same
    /// bottom slot as the toolbar — so in immersion it would also cover
    /// `ReaderControlSurface.focusModeHint`, the one way back out.
    @Test("the chapter-end panel is up with the chrome and gone in immersion")
    func chapterEndPanelFollowsTheChrome() async throws {
        let reader = try await Self.loadedReader(suite: "cf.test.immersion.cta")
        // The product's own path to the panel: read past the CTA threshold.
        reader.model.didScrollToBlock(
            8,
            blockCount: 10,
            chapterId: reader.controls.resolvedChapter.chapterId
        )
        try #require(reader.model.showQuizCTA, "the fixture never reached the chapter-end panel")

        #expect(
            Self.firstView(ChapterEndCTA.self, in: ReaderView(readerModel: reader.model).body) != nil,
            "a reader at the end of a chapter is offered nothing"
        )

        reader.controls.toggleFocusMode()
        #expect(
            Self.firstView(ChapterEndCTA.self, in: ReaderView(readerModel: reader.model).body) == nil,
            "immersion left the chapter-end panel floating over the page, on top of the way out of it"
        )
    }

    // MARK: - Helpers

    /// The first view of type `T` in `value`'s reflected tree, if any.
    ///
    /// Depth-bounded, so a failed search stays a failure rather than becoming a
    /// hang. The bound is **64** rather than the 24 `ReaderViewMountingTests`
    /// uses, and that is a measured number, not a bigger guess: the offline
    /// treatment that file looks for is stored by an `.overlay` near the top of
    /// `ReaderView.loadedView`'s modifier chain, while the progress header and
    /// the chapter-end panel sit under every one of that chain's ~10
    /// `ModifiedContent` wrappers and then two more containers. At 24 this walk
    /// returned `nil` for views that were demonstrably built — a bound that
    /// answers "absent" for something present would make every negative
    /// assertion in this file vacuous.
    static func firstView<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> T? {
        if let match = value as? T { return match }
        guard depth < 64 else { return nil }
        for child in Mirror(reflecting: value).children {
            if let match = firstView(type, in: child.value, depth: depth + 1) { return match }
        }
        return nil
    }

    /// A reader that has finished loading, paired with the controls model it
    /// loaded — the two halves `ReaderView` composes the screen from.
    struct LoadedReader {
        let model: ReaderModel
        let controls: ReaderControlsModel

        /// The progress header exactly as `ReaderView.readerContentStack` builds
        /// it, in one of the two chrome states, entered through the product's own
        /// `toggleFocusMode` rather than by writing the flag.
        @MainActor
        func header(immersed: Bool) -> ReaderProgressHeader {
            if controls.isFocusModeActive != immersed { controls.toggleFocusMode() }
            return ReaderProgressHeader(
                readerModel: model,
                controlsModel: controls,
                appearance: ReadingAppearance(
                    preferences: controls.preferences,
                    typeface: controls.typography.typeface
                )
            )
        }
    }

    /// A reader that has finished loading its chapter, so `ReaderView.body`
    /// builds the loaded composition rather than the spinner.
    static func loadedReader(
        suite: String,
        applied: ChapterApplicationState? = nil
    ) async throws -> LoadedReader {
        let repository = FakeReaderRepository()
        if let applied {
            repository.bookStateResponse = .success(BookStateResponse(
                state: BookUserBookState(
                    currentChapterId: "ch-ah-1",
                    completedChapterIds: [],
                    unlockedChapterIds: ["ch-ah-1"],
                    chapterScores: [:],
                    chapterCompletedAt: [:],
                    lastReadChapterId: nil,
                    lastOpenedAt: nil
                ),
                applicationStates: ["ch-ah-1": applied]
            ))
        }
        let model = ReaderModel(
            bookId: "atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: repository,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite))
        )
        model.load()
        await waitUntil(timeout: .seconds(5)) {
            if case .loading = model.phase { return false }
            return true
        }
        // Inspected, not lived in: stop the poll so the flags stay where the
        // test puts them.
        model.stopConnectivityWatch()
        guard case .loaded(let controls) = model.phase else {
            throw ImmersionFixtureError.readerNeverLoaded
        }
        return LoadedReader(model: model, controls: controls)
    }

    enum ImmersionFixtureError: Error { case readerNeverLoaded }
}
