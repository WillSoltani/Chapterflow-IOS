// Rendered evidence that the Reviews hub's four answers are four pictures.
//
// What is here, and why it is not a model test
// --------------------------------------------
// `ReviewsModelStateTests` already proves the model reaches `.loaded(0, _)`,
// `.offline`, and `.error` for the right reasons. None of that survives contact
// with the screen: if "all caught up" and "we couldn't load your cards" ever
// render as the same calm card, every one of those assertions still passes, and
// the user is told their deck is empty when the truth is the app has no idea.
// That confusion is the defect. It is visible only in pixels.
//
// No committed reference lives here, deliberately
// -----------------------------------------------
// Three of the four heroes are built on `CFEmptyState` / `CFErrorState`, which
// wrap `ContentUnavailableView` — a system view whose exact layout moves
// between OS point releases. A committed PNG of it would fail on an Xcode
// bump with no regression behind it, and a lane that cries wolf gets disabled
// and then rots. So the states are compared **against each other**, in the same
// process, in the same environment: OS drift moves all four identically and
// cancels out, while a state collapsing into another one does not. The
// reference-pinning half of this package covers the solid-token surfaces, in
// `DesignSystem` and `SocialFeature`, where a committed image is stable.
//
// Determinism: colour scheme, Dynamic Type, locale, calendar, time zone,
// layout direction and render scale are pinned by `CFSnapshotVariant`; every
// fixture below is a plain value with no clock, no network and no repository.
//
// One limit worth naming: every lane that reaches this suite runs it on macOS
// through `swift test` — `pr.yml` and `pr-v2.yml`, both on macos-26; the third
// `swift test` workflow, `contract-drift.yml`, runs on macos-15 but only for
// `Models`, `Networking` and `SocialFeature`, so it does not reach this
// package. So the semantic colour tokens resolve through the non-UIKit branch
// of `Color+CF.swift` here. These
// heroes are told apart by symbol, copy, composition and the presence of a retry
// button, all of which are identical on both platforms — but a difference that
// existed only in colour would be proved under the macOS palette, not the
// shipped one. docs/VISUAL-QA.md §3b states the axis in full.

import DesignSystem
import DesignSystemSnapshotSupport
import CoreKit
import SwiftUI
import Testing
@testable import EngagementFeature

@MainActor
@Suite("Reviews deck answers are visually distinct")
struct ReviewsHeroSnapshotTests {

    private let heroSize = CGSize(width: 360, height: 380)

    private func runner() throws -> CFSnapshotRunner {
        try CFSnapshotRunner()
    }

    /// One hero on the surface it is shown on.
    ///
    /// `nextDue` is deliberately `nil` in the caught-up fixture: the populated
    /// form renders `.relative(presentation: .named)`, which is derived from the
    /// wall clock and would change what the picture says depending on the day
    /// the suite runs. A snapshot that depends on today's date is a snapshot
    /// that fails on a Tuesday.
    ///
    /// The page is `cfSecondaryBackground`: on iOS that is the grouped page's own
    /// colour in Light, while macOS gives `cfGroupedBackground` the card's colour,
    /// and a card nobody can see hides how much taller one state is than another.
    private func hero(_ state: ReviewsModel.LoadState) -> some View {
        ReviewsHeroView(loadState: state, onRetry: {})
            .padding(.cfSpacing16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color.cfSecondaryBackground)
    }

    private var loadFailure: AppError {
        .server(code: "reviews_unavailable", message: "", requestId: nil)
    }

    // MARK: - The four answers

    @Test(
        """
        "cards due", "all caught up", "you're offline" and "we couldn't load \
        your cards" render as four different pictures
        """,
        arguments: [CFSnapshotVariant.light, .dark]
    )
    func deckAnswersAreDistinct(variant: CFSnapshotVariant) async throws {
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("cards-due") { hero(.loaded(dueCount: 7, nextDue: nil, dueCompleteness: .exact)) },
                CFSnapshotCase("caught-up") { hero(.loaded(dueCount: 0, nextDue: nil, dueCompleteness: .exact)) },
                CFSnapshotCase("offline-unknown") { hero(.offline) },
                CFSnapshotCase("load-failed") { hero(.error(loadFailure)) },
                CFSnapshotCase("loading") { hero(.loading) },
            ],
            variant: variant,
            size: heroSize,
            minimumDivergence: 0.01
        )
    }

    /// The single confusion this suite exists for, asserted on its own so a
    /// failure names it directly instead of being one pair among ten.
    ///
    /// "Nothing is due" is a finished state. "We could not load your cards" is
    /// an unknown one. Rendering them alike tells a user their work is done
    /// when the app has no idea whether it is.
    @Test("an empty deck never looks like a failed load", arguments: [
        CFSnapshotVariant.light, .dark,
    ])
    func caughtUpIsNotAFailedLoad(variant: CFSnapshotVariant) async throws {
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("caught-up") { hero(.loaded(dueCount: 0, nextDue: nil, dueCompleteness: .exact)) },
                CFSnapshotCase("load-failed") { hero(.error(loadFailure)) },
            ],
            variant: variant,
            size: heroSize,
            // A calm end state and a failure differ by symbol, colour, copy and
            // a retry button. If they are within 2% of each other they are the
            // same picture, whatever the code says.
            minimumDivergence: 0.02
        )
    }

    /// Offline is *unknown*, not empty. These two are the pair most likely to
    /// collapse, because both are "there is nothing to show you right now".
    @Test("an unknown deck never looks like an empty one", arguments: [
        CFSnapshotVariant.light, .dark,
    ])
    func offlineIsNotEmpty(variant: CFSnapshotVariant) async throws {
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("offline-unknown") { hero(.offline) },
                CFSnapshotCase("caught-up") { hero(.loaded(dueCount: 0, nextDue: nil, dueCompleteness: .exact)) },
            ],
            variant: variant,
            size: heroSize,
            minimumDivergence: 0.02
        )
    }

    // MARK: - A page is not the total (DUETOTAL)

    /// The server sends one page of due cards; its `count` is that page's
    /// length (`me/reviews/route.ts:68-71`, `:87`). When the server said more
    /// follow, "20" and "at least 20" are different claims, so they must be
    /// different pictures — otherwise a floor reads as the whole deck.
    @Test("an exact due figure and a lower bound of the same number render differently", arguments: [
        CFSnapshotVariant.light, .dark,
    ])
    func exactAndLowerBoundAreDistinct(variant: CFSnapshotVariant) async throws {
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("exact-20") { hero(.loaded(dueCount: 20, nextDue: nil, dueCompleteness: .exact)) },
                CFSnapshotCase("lower-bound-20") {
                    hero(.loaded(dueCount: 20, nextDue: nil, dueCompleteness: .lowerBound))
                },
            ],
            variant: variant,
            size: heroSize,
            minimumDivergence: 0.01
        )
    }

    /// "All caught up" is a claim only a complete read can make. A zero that
    /// nothing proves complete (a deck cached before the app recorded that) is
    /// its own picture, never the calm finished one.
    @Test("an unproven zero never looks caught up", arguments: [
        CFSnapshotVariant.light, .dark,
    ])
    func unprovenZeroIsNotCaughtUp(variant: CFSnapshotVariant) async throws {
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("caught-up") { hero(.loaded(dueCount: 0, nextDue: nil, dueCompleteness: .exact)) },
                CFSnapshotCase("unproven-zero") {
                    hero(.loaded(dueCount: 0, nextDue: nil, dueCompleteness: .unknown))
                },
            ],
            variant: variant,
            size: heroSize,
            minimumDivergence: 0.02
        )
    }

    // MARK: - Accessibility text size

    /// Measured, not assumed — and when the measurement is impossible, said out
    /// loud instead of passing.
    ///
    /// This suite reaches the runner only through `swift test`, which runs it
    /// on macOS, where text is laid out at the same size at `.large` and at
    /// `.accessibility5` (`CFSnapshotRunner.hostAppliesDynamicType` measures
    /// this rather than assuming it). No lane in this repository runs these
    /// package tests anywhere else — the whole list:
    /// `.github/workflows/pr.yml` and `.github/workflows/pr-v2.yml` shell out to
    /// `swift test` for every package on macos-26,
    /// `.github/workflows/contract-drift.yml` shells out to `swift test` on
    /// macos-15 for `Models`, `Networking` and `SocialFeature` only (not this
    /// package), the only simulator job is `-only-testing:ChapterFlowUITests`,
    /// and `release.yml` runs no tests.
    ///
    /// So the honest result here is a **known issue naming four uncovered
    /// states**, not a green tick. The earlier form of this test asserted
    /// `!outcome.isDefect`, which is true both for a hero that grew and for a
    /// host that measured nothing. On a host that scales text, the same call
    /// now fails, by name, for any hero that refuses to grow.
    @Test("no deck answer refuses to grow at accessibility sizes")
    func heroesScaleWithDynamicType() async throws {
        let evidence = try await runner().dynamicTypeEvidence(
            for: [
                CFSnapshotCase("cards-due") { hero(.loaded(dueCount: 7, nextDue: nil, dueCompleteness: .exact)) },
                CFSnapshotCase("caught-up") { hero(.loaded(dueCount: 0, nextDue: nil, dueCompleteness: .exact)) },
                CFSnapshotCase("offline-unknown") { hero(.offline) },
                CFSnapshotCase("load-failed") { hero(.error(loadFailure)) },
            ],
            width: heroSize.width
        )
        report(evidence)
    }

    /// Turns a sweep verdict into the right kind of outcome: a failure when a
    /// hero refuses to grow or when nothing was handed to the sweep, and a
    /// *known issue* — visible in the run output, never a silent pass — when
    /// this host cannot answer the question at all.
    private func report(
        _ evidence: CFSnapshotDynamicTypeEvidence,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        switch evidence {
        case .scaledEverywhere:
            return
        case .refusedToScale, .nothingMeasured:
            Issue.record(Comment(rawValue: evidence.report), sourceLocation: sourceLocation)
        case .unmeasurableOnThisHost:
            withKnownIssue(
                "Dynamic Type coverage is not delivered on this host",
                sourceLocation: sourceLocation
            ) {
                Issue.record(Comment(rawValue: evidence.report), sourceLocation: sourceLocation)
            }
        }
    }
}
