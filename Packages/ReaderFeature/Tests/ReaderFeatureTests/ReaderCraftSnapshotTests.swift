// Rendered evidence for the reading surface's craft (WP-READER-03).
//
// What this file is, and what it is not
// -------------------------------------
// There are **no owner-approved reference images** for the reader. Recording a
// PNG here and calling it a design approval would be inventing an approval that
// nobody gave, and the reader's layout moves across OS releases anyway (system
// materials, safe-area insets, the toolbar's own metrics), which is exactly the
// surface SNAPSHOT-01 says must not be pinned by a committed bitmap. So every
// assertion below is a **self-consistency** one: states are compared against
// each other, in the same run, in the same environment, and no image is
// committed. A failure here means two things that must look different have
// stopped looking different — never that a picture drifted.
//
// Five questions, and the reason each is asked of pixels rather than a model:
//
// 1. **Four themes and two reading sizes, eight pictures.** `ReadingThemeTokens`
//    proves each theme is a distinct *token set* and `AppearanceTests` proves the
//    size multiplier reaches `ReadingAppearance`. Neither can prove either one
//    reaches the page: a block view that reached for `Color.cfLabel` instead of
//    `appearance.colors.primaryText`, or text pinned to a point size, passes
//    every one of those tests while rendering two states as one picture.
// 2. **Chrome hidden is chrome hidden.** `ReaderControlsModel` proves the flag
//    flips. It cannot prove the chrome actually left the screen — immersion that
//    changes a Bool and nothing else is precisely the unwired control AGENTS §3
//    forbids.
// 3. **The citation wash is visible.** `ReaderCitationJumpTests` proves the wash
//    is armed on the right block. Whether the reader can SEE it is a question
//    about ink, which is the whole product promise ("the user must SEE where
//    they landed").
// 4. **The chapter tail is designed.** `ReaderEndGutterTests` grades the gutter's
//    *size*, and says so. Nothing graded what the reader is looking AT once they
//    have scrolled into it. Shipped as `Color.clear`, that was a full column of
//    blank page at the end of every chapter — disclosed in `ReaderEndGutter`'s
//    own documentation as "Not reviewed against DESIGN_LANGUAGE_SPEC", and this
//    is the lane that closes it.
// 5. **And the mark is not drawn through the prose.** The first version of it was
//    an overlay centred in the gutter's frame, and the gutter starts at the same
//    y as the last block — so past a last block of about half a column the
//    asterism fell inside the paragraph, behind text that has no opaque
//    background of its own. `ReaderEndGutterTests` grades the placement rule that
//    replaced it; only pixels can say that the composition really calls it.
//
// Determinism: locale, calendar, time zone, layout direction, colour scheme and
// render scale all come from `CFSnapshotVariant`. No clock, no network, no
// repository I/O, no dates.

import DesignSystem
import DesignSystemSnapshotSupport
import CoreKit
import Persistence
import SwiftUI
import Testing
@testable import ReaderFeature

@MainActor
@Suite("Reader craft renders as designed")
struct ReaderCraftSnapshotTests {

    // MARK: - Frames
    //
    // Every frame here is deliberately small, and that is a measured decision
    // rather than a default.
    //
    // Rasterising is main-actor work. Written at iPhone size (390x720 columns of
    // a whole chapter, at the harness's 2x default) this suite held the main
    // actor for ~2.5 s per run, and the neighbour that pays for that is
    // `ReaderDurabilityTests.teardownWritesSurviveRelease`: it releases the
    // reader and waits a fixed 300 ms for the teardown continuation, so a main
    // actor monopolised for seconds fails it. Measured in this worktree:
    //
    // | this suite | `swift test --parallel` over the package |
    // |---|---|
    // | absent (base) | 3 of 3 green, ~1.0 s |
    // | 32 renders at 390x720 / 390x420, 2x | 0 of 4 green, ~4.5 s |
    // | 18 renders at the frames below, 1x | 8 of 8 green, ~1.2 s |
    //
    // The render count came down by consolidating sweeps that were rendering the
    // same views twice, not by dropping questions:
    // ``themesAndReadingSizesAllRenderDistinctly`` is one eight-render sweep
    // where three separate tests previously took sixteen, and it asserts MORE
    // pairs than they did.
    //
    // Nothing was weakened to get there — the suite still makes every assertion
    // it made at iPhone size, on the same views, with the same block kinds. A
    // distinctness comparison is two renders of the same size taken in the same
    // run, so the size is free to be the smallest one that still shows the
    // thing being compared. What a small frame WOULD hide is a layout that only
    // breaks at a real device measure, and nothing here claims to cover that;
    // the on-device lane is `ReaderCraftJourneyTests`.

    /// The frame the chapter-tail and chrome comparisons render in. Tall enough
    /// for `containerRelativeFrame` to resolve the gutter against, and for the
    /// control surface to lay its toolbar out.
    private static let columnSize = CGSize(width: 300, height: 480)

    /// The frame the theme sweeps render in — a page of a chapter rather than a
    /// whole one.
    private static let themeSize = CGSize(width: 280, height: 260)

    /// The opening blocks of the fixture chapter: enough block kinds for a theme
    /// that reached past the appearance tokens to give itself away (a heading,
    /// prose, and a key-takeaway card), few enough that a sweep is cheap.
    private static var sampleBlocks: [ReaderBlock] {
        Array(ReaderContentBuilder().build(from: previewChapterEMH).prefix(4))
    }

    /// The harness at **1x**, not its 2x default — see the frame note above.
    ///
    /// Nothing here compares against a committed image, so there is no reference
    /// whose scale has to be matched: every assertion in this file is two renders
    /// taken in the same run, at the same scale, in the same environment. The
    /// scale therefore costs nothing and buys a quarter of the rasterising work.
    private func runner() throws -> CFSnapshotRunner { try CFSnapshotRunner(scale: 1) }

    // MARK: - The chapter tail

    /// The end of a chapter must be a **designed** surface, not the absence of
    /// one.
    ///
    /// The comparison is the shipped composition — `ReaderLastRowLayout` over
    /// the gutter, the last block and the chapter-end mark — against the same
    /// composition with the mark left out, which reserves the identical height
    /// and draws nothing in it. Those two are the same picture exactly when the
    /// tail is blank, which is what `ReaderEndGutter` shipped as: `Color.clear`,
    /// a full column of empty page after the last word of every chapter.
    ///
    /// Deliberately stated as a *distinction from blank* rather than as a
    /// reference image: it survives a restyle of the mark, and it cannot be
    /// satisfied by anything except drawing something.
    @Test("the end of a chapter does not render as an empty column")
    func chapterTailIsDesignedRatherThanBlank() async throws {
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("chapter-tail-as-shipped") {
                    Self.chapterTail(drawsMark: true)
                },
                CFSnapshotCase("chapter-tail-as-blank-column") {
                    Self.chapterTail(drawsMark: false)
                },
            ],
            variant: .light,
            size: Self.columnSize,
            // The bar for "is anything drawn on this page at all" is not the bar
            // for "do two designed states look different", and using the latter
            // here would be asking a printer's mark to fill a percent of a full
            // page of paper — which would make it a graphic instead of a mark.
            //
            // The floor is still a real one, and the red proof is what says so:
            // before the mark existed, this exact comparison measured **0.000 %**
            // — the two renders were bit-identical. 0.05 % of this frame is
            // ~550 pixels at the harness's 2x scale, which nothing but drawn ink
            // produces. What this can no longer distinguish is one restrained
            // mark from another; that is ``theEndMarkHasRealInk()``'s job, and it
            // runs at the standard bar.
            minimumDivergence: 0.0005
        )
    }

    /// And the mark itself, at the harness's standard bar, in the band it
    /// occupies rather than spread over a whole page.
    ///
    /// The pair is deliberate: the test above proves the mark is **wired into
    /// the shipped composition** (a gutter that stopped drawing it fails there),
    /// and this one proves the mark **is really ink** (an ornament restyled down
    /// to nothing fails here). Neither is sufficient alone.
    @Test("the end-of-chapter mark is real ink, not an empty view")
    func theEndMarkHasRealInk() async throws {
        // The mark's own bounding box with a little margin — 96 pt of rule and
        // ~21 pt of stacked height — rather than a page it is a detail on. This
        // question is "is the ornament ink", so the ornament is the frame.
        let band = CGSize(width: 160, height: 48)
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("end-mark") {
                    ReaderChapterEndMark()
                        .frame(width: band.width, height: band.height)
                        .environment(\.readerAppearance, Self.appearance(for: .paper))
                        .background(ReadingThemeTokens.tokens(for: .paper).pageBg)
                },
                CFSnapshotCase("end-mark-absent") {
                    Color.clear
                        .frame(width: band.width, height: band.height)
                        .background(ReadingThemeTokens.tokens(for: .paper).pageBg)
                },
            ],
            variant: .light,
            size: band
        )
    }

    /// The shipped last row: the gutter that makes the tail reachable, and the
    /// chapter's last block over it, composed by the production `Layout`.
    ///
    /// **No `ScrollView`, deliberately and by measurement.** Wrapping this in
    /// one produced a render with nothing in it at all — not the mark, not the
    /// block's text — because `ImageRenderer` does not lay out a scroll view's
    /// content. A composition that renders nothing compares equal to anything,
    /// so a lane built on it would have passed on the day the mark was deleted.
    /// The fixed frame stands in for the scrolling column, and
    /// `containerRelativeFrame` resolves against it.
    private static func chapterTail(drawsMark: Bool) -> some View {
        ReaderLastRowLayout {
            ReaderEndGutter()
            Text(verbatim: "…and that is how a small habit compounds.")
                .padding(.horizontal, .cfSpacing24)
            if drawsMark { ReaderChapterEndMark() }
        }
        .frame(width: columnSize.width, height: columnSize.height)
        .environment(\.readerAppearance, appearance(for: .paper))
        .background(ReadingThemeTokens.tokens(for: .paper).pageBg)
    }

    // MARK: - A tall last block, and the prose the mark used to be drawn through

    /// A closing paragraph of a height a real one reaches at an accessibility
    /// text size: taller than half the column, which is the threshold past which
    /// a mark centred in the gutter's own frame falls inside the block.
    private static let tallLastBlockHeight: CGFloat = 300

    /// The shipped tail with a `tallLastBlockHeight` last block, and — when
    /// `markCentredInTheGutter` — the composition this replaced: the mark as an
    /// overlay on the gutter, centred in the gutter's frame, with the block laid
    /// over it from the same top edge.
    ///
    /// The second one is a **regression witness**, not a second design. It is
    /// here so the lane below has something to be different *from*: restore the
    /// overlay and the two stop differing.
    private static func tallChapterTail(markCentredInTheGutter: Bool) -> some View {
        Group {
            if markCentredInTheGutter {
                ZStack(alignment: .top) {
                    ReaderEndGutter().overlay { ReaderChapterEndMark() }
                    tallLastBlock
                }
            } else {
                ReaderLastRowLayout {
                    ReaderEndGutter()
                    tallLastBlock
                    ReaderChapterEndMark()
                }
            }
        }
        .frame(width: columnSize.width, height: columnSize.height, alignment: .top)
        .environment(\.readerAppearance, appearance(for: .paper))
        .background(ReadingThemeTokens.tokens(for: .paper).pageBg)
    }

    /// Prose that really fills its `tallLastBlockHeight`, rather than a spacer of
    /// that height: the defect is ink drawn *between the lines* of a paragraph,
    /// so the paragraph has to have lines.
    private static var tallLastBlock: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            ForEach(0 ..< 12, id: \.self) { line in
                Text(verbatim: "the closing paragraph, line \(line)")
            }
        }
        .frame(width: columnSize.width - CGFloat.cfSpacing24 * 2, height: tallLastBlockHeight, alignment: .top)
        .padding(.horizontal, .cfSpacing24)
    }

    /// A tall last block must not have the chapter-end mark drawn through it.
    ///
    /// **The defect, rendered.** `ReaderLastRowLayout` places the gutter and the
    /// block both at the row's top edge, so a mark centred in the gutter's own
    /// frame sits roughly `height(forColumnHeight:) / 2` below the last block's
    /// *top* — inside the block whenever the block is taller than about half a
    /// column, which a nine-line closing paragraph at an accessibility text size
    /// clears comfortably. Subview order draws it behind the prose, and blocks
    /// carry no opaque background (the page colour is on the column), so it shows
    /// through between the lines. This lane's acceptance names AX3 and "no
    /// clipped/overlapping text".
    ///
    /// **Why it is stated as a distinction from the old composition.** The frame
    /// is cropped to the prose band — the block's own `tallLastBlockHeight` — so
    /// what is compared is *what is drawn on the paragraph*. The shipped
    /// composition draws nothing there; the overlay composition draws the
    /// asterism and its rule there. Restore the overlay and the two become one
    /// picture.
    ///
    /// It is the rendered half. The exact half is
    /// `ReaderEndGutterTests.theEndMarkStaysBelowTheLastBlock`, which runs the
    /// production placement rule over a sweep of block heights; neither is
    /// sufficient alone, because arithmetic cannot see a composition change and
    /// two renders cannot cover every height.
    @Test("the chapter-end mark is not drawn through a tall last block")
    func theEndMarkStaysOffTheProseOfATallLastBlock() async throws {
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("tall-tail-prose-band-as-shipped") {
                    Self.tallChapterTail(markCentredInTheGutter: false)
                        .frame(width: Self.columnSize.width, height: Self.tallLastBlockHeight, alignment: .top)
                        .clipped()
                },
                CFSnapshotCase("tall-tail-prose-band-with-the-mark-over-it") {
                    Self.tallChapterTail(markCentredInTheGutter: true)
                        .frame(width: Self.columnSize.width, height: Self.tallLastBlockHeight, alignment: .top)
                        .clipped()
                },
            ],
            variant: .light,
            size: CGSize(width: Self.columnSize.width, height: Self.tallLastBlockHeight),
            // The same floor, and for the same reason, as
            // ``chapterTailIsDesignedRatherThanBlank``: what separates these two
            // is one printer's mark, ~130 px of ink at this harness's 1x scale,
            // and the standard bar would be asking an ornament to cover a percent
            // of a page.
            minimumDivergence: 0.0005
        )
    }

    /// And the other side of it: pushing the mark off the prose must not be a
    /// quiet way of deleting it. With the same tall block, the shipped tail still
    /// differs from a tail with no mark at all — so the mark is drawn, below the
    /// last line, inside the row.
    @Test("a tall last block still gets a chapter-end mark, below its last line")
    func theEndMarkIsStillDrawnBelowATallLastBlock() async throws {
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("tall-tail-as-shipped") {
                    Self.tallChapterTail(markCentredInTheGutter: false)
                },
                CFSnapshotCase("tall-tail-with-no-mark") {
                    ReaderLastRowLayout {
                        ReaderEndGutter()
                        Self.tallLastBlock
                    }
                    .frame(width: Self.columnSize.width, height: Self.columnSize.height, alignment: .top)
                    .environment(\.readerAppearance, Self.appearance(for: .paper))
                    .background(ReadingThemeTokens.tokens(for: .paper).pageBg)
                },
            ],
            variant: .light,
            size: Self.columnSize,
            minimumDivergence: 0.0005
        )
    }

    // MARK: - Four themes, two sizes, eight different pages

    /// One sweep that carries three claims, because it is the same eight renders
    /// either way and a snapshot suite's cost is its renders.
    ///
    /// Every pair of (theme x reading size) must reach the eye as a different
    /// picture. Read across the themes at one size, that is *the four themes are
    /// four pages*: `ReadingThemeTokens` proves each theme is a distinct **token
    /// set**, and cannot prove the tokens reach the page — a block view that
    /// reached for `Color.cfLabel` instead of `appearance.colors.primaryText`
    /// renders Light and Sepia identically with every token test still green.
    /// Read down one theme, it is *the reading size reaches the page*: text
    /// pinned to a size produces the same picture at both ends of the control,
    /// and pinned text at the largest step is not small, it is clipped.
    ///
    /// `system` is deliberately absent — see ``ReaderThemeCatalog``. It is a
    /// deferral to iOS, not a fifth page design, and it renders as one of two
    /// pictures depending on ambient state; a distinctness lane containing it
    /// would be comparing a design against a setting.
    @Test("every reader theme, at both ends of the size control, is its own page")
    func themesAndReadingSizesAllRenderDistinctly() async throws {
        var cases: [CFSnapshotCase] = []
        for scale in [1.0, FontSizeStep.xxl.scale] {
            let label = scale == 1.0 ? "default" : "largest"
            for theme in ReaderThemeCatalog.fixedThemes {
                cases.append(
                    CFSnapshotCase("\(theme.rawValue)-\(label)") {
                        Self.readingColumn(theme: theme, fontScale: scale)
                    }
                )
            }
        }
        try await runner().assertRendersDistinctly(
            cases,
            variant: .light,
            size: Self.themeSize
        )
    }

    /// The Dynamic Type half, said out loud rather than ticked.
    ///
    /// `\.dynamicTypeSize` is an iOS behaviour that macOS does not implement,
    /// and every lane this package runs in is a macOS host — so this reports
    /// through ``CFSnapshotDynamicTypeEvidence`` instead of claiming coverage it
    /// does not have. `.scaledEverywhere` and `.unmeasurableOnThisHost` are both
    /// acceptable outcomes; a **measured** refusal to scale is a defect, and
    /// measuring nothing at all is a vacuous run. Both of those fail.
    ///
    /// One theme, not four: Dynamic Type reaches the page through
    /// ``ReaderBodyText``'s `@ScaledMetric`, which is the same code in every
    /// theme. Measuring it four times would cost four times the main-actor work
    /// (see the frame note) to answer the same question once.
    @Test("the reading column does not refuse to scale with Dynamic Type")
    func dynamicTypeEvidenceIsReportedRatherThanAssumed() async throws {
        let evidence = await (try runner()).dynamicTypeEvidence(
            for: [
                CFSnapshotCase("reading-column") {
                    Self.readingColumn(theme: .paper, fontScale: 1.0)
                },
            ],
            width: Self.themeSize.width
        )
        switch evidence {
        case .scaledEverywhere, .unmeasurableOnThisHost:
            print("[reader-craft] Dynamic Type: \(evidence.report)")
        case .refusedToScale, .nothingMeasured:
            Issue.record("\(evidence.report)")
        }
    }

    // MARK: - Chrome hidden is chrome hidden

    /// Immersion has to remove the chrome from the screen, not just flip a flag.
    ///
    /// `ReaderControlsModelTests` proves `isFocusModeActive` toggles and takes
    /// the toolbar's visibility with it. Neither statement is about the screen:
    /// a surface that kept rendering its toolbar regardless would pass both and
    /// ship an immersion mode that does nothing, which is precisely the unwired
    /// control AGENTS §3 forbids.
    @Test("chrome-hidden and chrome-visible are two different screens")
    func chromeHiddenDiffersFromChromeVisible() async throws {
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("chrome-visible") { Self.surface(chromeHidden: false) },
                CFSnapshotCase("chrome-hidden") { Self.surface(chromeHidden: true) },
            ],
            variant: .light,
            size: Self.columnSize
        )
    }

    // MARK: - The citation wash

    /// The wash exists to be *seen* — "the user must SEE where they landed"
    /// (DESIGN_LANGUAGE_SPEC §Reader). A washed block that renders identically
    /// to an unwashed one is a jump with no answer.
    @Test("a washed block does not look like an unwashed one")
    func theCitationWashIsVisible() async throws {
        try await runner().assertRendersDistinctly(
            [
                CFSnapshotCase("block-unwashed") { Self.blockColumn(washedBlockIndex: nil) },
                CFSnapshotCase("block-washed") { Self.blockColumn(washedBlockIndex: 1) },
            ],
            variant: .light,
            size: CGSize(width: 280, height: 240)
        )
    }

    // MARK: - Helpers

    /// The reading column as the reader sees it: real chapter blocks, the
    /// theme's page background, the theme's tokens in the environment.
    static func readingColumn(theme: ReadingTheme, fontScale: Double) -> some View {
        let appearance = ReadingAppearance(
            colors: .tokens(for: theme),
            fontScale: fontScale,
            lineSpacing: 6,
            colorSchemeOverride: nil
        )
        return ReaderBlockListView(
            blocks: sampleBlocks,
            appearance: appearance
        )
        .environment(\.readerAppearance, appearance)
        .background(ReadingThemeTokens.tokens(for: theme).pageBg)
    }

    /// A short column used for the wash comparison, so the washed block is a
    /// large share of the frame rather than a detail in a full chapter.
    static func blockColumn(washedBlockIndex: Int?) -> some View {
        let appearance = appearance(for: .light)
        return ReaderBlockListView(
            blocks: Array(sampleBlocks.prefix(3)),
            appearance: appearance,
            wash: .fixed(washedBlockIndex)
        )
        .environment(\.readerAppearance, appearance)
        .background(ReadingThemeTokens.tokens(for: .light).pageBg)
    }

    /// The whole control surface, in one of its two chrome states.
    @MainActor
    static func surface(chromeHidden: Bool) -> some View {
        let suite = "craft.snapshot.chrome.\(chromeHidden)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        let model = ReaderControlsModel(
            chapter: previewChapterRaw,
            bookId: "atomic-habits",
            variantFamily: .emh,
            preferences: AppPreferences(defaults: defaults),
            store: KeyValueStore(defaults: defaults, keyPrefix: "account.snapshot.")
        )
        if chromeHidden { model.toggleFocusMode() }
        return ReaderControlSurface(model: model)
            .background(ReadingThemeTokens.tokens(for: .light).pageBg)
    }

    static func appearance(for theme: ReadingTheme) -> ReadingAppearance {
        ReadingAppearance(
            colors: .tokens(for: theme),
            fontScale: 1.0,
            lineSpacing: 6,
            colorSchemeOverride: theme == .dark ? .dark : .light
        )
    }
}
