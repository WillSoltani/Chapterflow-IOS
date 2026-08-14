// Rendered evidence for the safety and partner states whose entire job is to
// not be mistaken for each other.
//
// What is here, and why it is not a model test
// --------------------------------------------
// `SafetyDeliveryLifecycleTests` already proves the *model* reaches queued,
// confirmed, and failed for the right reasons, and `BlockedPeopleSurfaceTests`
// already proves the empty-because-blocked sentence says the right words.
// Neither can prove the thing a user actually experiences: that "we'll send it"
// and "the safety team has it" arrive as two different pictures. A person
// deciding whether they are safe reads the shape of the banner before the
// sentence. If queued ever renders as confirmed, every model assertion in this
// package still passes.
//
// So these tests assert two things a model cannot:
//
// 1. **Distinctness** — every pair of states diverges by real pixels, in light
//    and in dark. No committed image is involved, so this can never drift with
//    an OS point release; the states are compared against each other in the
//    same run.
// 2. **Reference pinning** — the designed composition is fixed by a committed
//    PNG, so a silent restyle of a safety banner has to be approved rather than
//    noticed later.
//
// What the committed PNGs are NOT
// -------------------------------
// They are not the shipped appearance. Every lane that reaches this suite runs
// it on macOS through `swift test` — `pr.yml` and `pr-v2.yml` on macos-26,
// `contract-drift.yml` on macos-15 (it runs this package unfiltered) — and
// every semantic colour token resolves through the non-UIKit branch of
// `Color+CF.swift` there:
// `cfSecondaryBackground` is `.underPageBackgroundColor` in these images and
// `.secondarySystemBackground` on the phone, and the same substitution applies
// to `cfLabel`, `cfSecondaryLabel`, `cfGroupedBackground`, `cfFill` and
// `cfSeparator`. So a reference here pins composition, symbols, spacing and copy
// layout — **not** colour, and not contrast. A regression confined to the
// `canImport(UIKit)` branch moves zero pixels in either reference test. The full
// statement, and what closing it would take, is docs/VISUAL-QA.md §3b.
//
// Two macOS majors run this package, and they do not paint from the same
// colours: `contract-drift.yml` has no *Select Xcode 26* step, so it reaches
// these two reference tests on macos-15. `NSColor.windowBackgroundColor` under
// `.aqua` is a measured 255,255,255 on the host that drew these files; what it
// is on macos-15 is not something this checkout can measure, and the guard does
// not guess — it compares that host's palette against the one recorded here
// (`__Snapshots__/recording-host.json`). Two backgrounds are ~96% of
// `safety-delivery-stack-light.png`, so a repainted background is not noise
// inside the 2% tolerance; it is the whole image moving.
//
// What the two reference tests below do with that is the part worth reading:
// they ask `referenceEvidence`, not `assertMatchesReference`. On the recording
// host that is the same strict gate it has always been — a changed picture
// fails, a missing reference fails. On a host with a different palette the
// comparison is refused and recorded as a KNOWN ISSUE naming the moved colours,
// because the alternative is a CI lane with no green path, and a lane that can
// never be green loses its reference coverage to the first person who tires of
// the red. Those two references are therefore *uncovered* on macos-15, said out
// loud rather than ticked. `ReferencePixelClaimsTests` is the part of §3b that
// lane does enforce: it decodes these files instead of rendering them.
//
// Determinism: fixed locale, calendar, time zone, layout direction, colour
// scheme and render scale come from `CFSnapshotVariant`; the fixtures below use
// no clock, no dates, no network, and no repository I/O.

import DesignSystem
import DesignSystemSnapshotSupport
import SwiftUI
import Testing
@testable import SocialFeature

@MainActor
@Suite("Safety and partner states are visually distinct")
struct SafetyStateSnapshotTests {

    private let bannerSize = CGSize(width: 360, height: 200)
    private let bannerStackSize = CGSize(width: 360, height: 460)
    private let emptyStateSize = CGSize(width: 360, height: 380)
    private let emptyStackSize = CGSize(width: 360, height: 720)

    private func runner() throws -> CFSnapshotRunner {
        try CFSnapshotRunner()
    }

    // MARK: - Fixtures

    /// One safety banner on the surface it is shown on. No dates, no clock.
    private func banner(_ state: SafetyDeliveryState) -> some View {
        panel {
            SafetyDeliveryBanner(state: state, subject: "Report", onRetry: {})
        }
    }

    /// The empty state renders inside a `NavigationStack` because that is where
    /// it lives in production: outside one, the "See Blocked People" link —
    /// the whole route back out of a block — renders disabled, and a reference
    /// image showing a dead control would pin the wrong picture.
    private func emptyState(hiddenByBlockCount: Int) -> some View {
        NavigationStack {
            panel {
                PairsEmptyStateView(
                    hiddenByBlockCount: hiddenByBlockCount,
                    repository: FakeSocialRepository(),
                    onInvite: {}
                )
            }
        }
    }

    private func panel(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(.cfSpacing16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color.cfGroupedBackground)
    }

    // MARK: - Delivery states must not look alike

    @Test(
        "queued, confirmed, failed and nothing-recorded render as four different pictures",
        arguments: [CFSnapshotVariant.light, .dark]
    )
    func deliveryStatesAreDistinct(variant: CFSnapshotVariant) async throws {
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("nothing-recorded") { banner(.unknown) },
                CFSnapshotCase("queued") { banner(.queued) },
                CFSnapshotCase("confirmed") { banner(.confirmed) },
                CFSnapshotCase("failed") { banner(.failed) },
            ],
            variant: variant,
            size: bannerSize,
            // 1% of a 360x200 banner is ~720 pixels at @2x — far more than
            // antialiasing noise, far less than any real difference in symbol,
            // copy, or the presence of a retry button.
            minimumDivergence: 0.01
        )
    }

    /// Pins the designed *composition*: three banners, their symbols, their
    /// spacing, and how their copy lays out. Not colour — the reference was
    /// drawn with the AppKit substitutions of the semantic tokens (file header,
    /// docs/VISUAL-QA.md §3b), so approving this image is not approving what the
    /// phone draws, and a change confined to the iOS colour branch will not move
    /// it.
    ///
    /// Asked through `referenceEvidence` rather than `assertMatchesReference`,
    /// because two runner images reach this suite and only one of them can
    /// answer: see `report(_:sourceLocation:)` below.
    @Test("the safety delivery stack matches its approved reference", arguments: [
        CFSnapshotVariant.light, .dark,
    ])
    func deliveryStackMatchesReference(variant: CFSnapshotVariant) throws {
        let stack = panel {
            VStack(spacing: .cfSpacing16) {
                SafetyDeliveryBanner(state: .queued, subject: "Report", onRetry: {})
                SafetyDeliveryBanner(state: .confirmed, subject: "Report", onRetry: {})
                SafetyDeliveryBanner(state: .failed, subject: "Report", onRetry: {})
            }
        }
        let evidence = try runner().referenceEvidence(
            stack,
            named: "safety-delivery-stack",
            variant: variant,
            size: bannerStackSize,
            // SF Symbols and multi-line text antialias slightly differently
            // between render environments; 2% absorbs that. A changed symbol,
            // a lost retry button, or a copy edit moves far more than 2%.
            tolerance: 0.02
        )
        report(evidence)
    }

    // MARK: - Empty-because-blocked is not "no partners yet"

    @Test(
        "an empty partner list looks different when it is empty because of a block",
        arguments: [CFSnapshotVariant.light, .dark]
    )
    func emptyStatesAreDistinct(variant: CFSnapshotVariant) async throws {
        try await runner().assertRendersDistinctly(
            // Only the two *facts* belong here. One block vs three blocks is
            // the same designed state with a different number in it, and its
            // singular/plural copy is already asserted by
            // `BlockedPeopleSurfaceTests` — a snapshot of it would be
            // duplicated coverage that fails on a wording change twice.
            [
                CFSnapshotCase("no-partners-yet") { emptyState(hiddenByBlockCount: 0) },
                CFSnapshotCase("hidden-by-block") { emptyState(hiddenByBlockCount: 1) },
            ],
            variant: variant,
            size: emptyStateSize,
            minimumDivergence: 0.01
        )
    }

    /// Same contract as the delivery stack: this pins the two empty states'
    /// composition, symbols, spacing and copy layout, and says nothing about
    /// shipped colour or its contrast (file header, docs/VISUAL-QA.md §3b).
    @Test("the partner empty states match their approved reference")
    func emptyStatesMatchReference() throws {
        let stack = NavigationStack {
            panel {
                VStack(spacing: .cfSpacing24) {
                    PairsEmptyStateView(
                        hiddenByBlockCount: 0,
                        repository: FakeSocialRepository(),
                        onInvite: {}
                    )
                    PairsEmptyStateView(
                        hiddenByBlockCount: 2,
                        repository: FakeSocialRepository(),
                        onInvite: {}
                    )
                }
            }
        }
        let evidence = try runner().referenceEvidence(
            stack,
            named: "pairs-empty-states",
            variant: .light,
            size: emptyStackSize,
            tolerance: 0.02
        )
        report(evidence)
    }

    /// Turns a reference verdict into the right kind of outcome, exactly as
    /// `report(_ evidence: CFSnapshotDynamicTypeEvidence)` does below for the
    /// other axis this suite cannot always measure.
    ///
    /// A changed picture is still a failure: `referenceEvidence` throws for
    /// that, and for a missing or unreadable reference, so nothing about the
    /// design gets softened here. The one verdict handed back is
    /// `.unanswerableOnThisHost` — this host does not paint from the palette
    /// the references were recorded with, so its pixels measure the OS.
    ///
    /// That is not hypothetical for this package.
    /// `.github/workflows/contract-drift.yml` runs
    /// `swift test --package-path Packages/SocialFeature` on **macos-15**,
    /// unfiltered, while the references here were recorded on macos-26. If
    /// macOS 15 resolves any of the nine AppKit colours the tokens alias
    /// differently, a strict comparison there can never be green — and a lane
    /// with no green path does not get fixed, it gets its reference coverage
    /// deleted by whoever is tired of the red. So the honest outcome on that
    /// host is a **known issue naming the moved colours**: visible in the run
    /// output, not a silent pass, and not an accusation that the design changed.
    /// The comparison itself is delivered by the macos-26 lanes (`pr.yml`,
    /// `pr-v2.yml`), which run on the recording host.
    private func report(
        _ evidence: CFSnapshotReferenceEvidence,
        sourceLocation: SourceLocation = #_sourceLocation
    ) {
        switch evidence {
        case .matchedReference:
            return
        case .recorded:
            // Only reachable locally: SNAPSHOT_RECORD=1 is refused when CI is
            // set (`CFSnapshotMode.fromEnvironment`).
            print("[snapshot] \(evidence.report)")
        case .unanswerableOnThisHost:
            withKnownIssue(
                "This host does not paint from the palette these references were recorded with",
                sourceLocation: sourceLocation
            ) {
                Issue.record(Comment(rawValue: evidence.report), sourceLocation: sourceLocation)
            }
        }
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
    /// `.github/workflows/contract-drift.yml` shells out to `swift test` for
    /// `Models`, `Networking` and this package on macos-15, the only simulator
    /// job is `-only-testing:ChapterFlowUITests`, and `release.yml` runs no
    /// tests.
    ///
    /// So the honest result here is a **known issue naming five uncovered
    /// states**, not a green tick. The earlier form of this test asserted
    /// `!outcome.isDefect`, which is true both for a state that grew and for a
    /// host that measured nothing — it would have passed for a banner whose
    /// every label was nailed to 11 pt. On a host that scales text, the same
    /// call now fails, by name, for any state that refuses to grow.
    @Test("no safety or partner state refuses to grow at accessibility sizes")
    func statesScaleWithDynamicType() async throws {
        let evidence = try await runner().dynamicTypeEvidence(
            for: [
                CFSnapshotCase("queued") { banner(.queued) },
                CFSnapshotCase("confirmed") { banner(.confirmed) },
                CFSnapshotCase("failed") { banner(.failed) },
                CFSnapshotCase("no-partners-yet") { emptyState(hiddenByBlockCount: 0) },
                CFSnapshotCase("hidden-by-block") { emptyState(hiddenByBlockCount: 1) },
            ],
            width: bannerSize.width
        )
        report(evidence)
    }

    /// Turns a sweep verdict into the right kind of outcome: a failure when a
    /// state refuses to grow or when nothing was handed to the sweep, and a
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
