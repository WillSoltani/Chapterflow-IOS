import SwiftUI
import DesignSystem

/// The designed end of a chapter (WP-READER-03, DESIGN_LANGUAGE_SPEC §Reader).
///
/// ## The debt this pays
///
/// `ReaderEndGutter` exists because the tail of a chapter was unreachable
/// (`READER-CHAPTER-TAIL-UNREACHABLE`): the reading column stops once the last
/// block's bottom edge is on screen, so everything still below the reading line
/// at that moment could never be measured. The fix gives the last row a
/// column's worth of extra height — and it shipped as `Color.clear`, with its
/// own documentation saying so out loud: *"Not reviewed against
/// DESIGN_LANGUAGE_SPEC … a chapter now ends with empty column below its last
/// block."* A full screen of blank page after the last word of every chapter is
/// a correctness fix that reads as a rendering bug.
///
/// This is the mark that occupies it. An asterism over a short rule: the
/// typographic convention for "the text has ended" in print, which is what this
/// space actually means. It is the *only* thing drawn there — restraint is the
/// spec's Identity rule (`chrome is monochrome + one accent`), and the reader's
/// own chapter-end call to action (`ChapterEndCTA`) is the affordance, so a
/// second competing button here would be two primary actions on one screen.
///
/// ## Why it carries no copy
///
/// The mark is **decorative and accessibility-hidden**, deliberately. The fact
/// it signals is already announced, twice and more precisely, by things
/// VoiceOver reaches: the progress control reports "100 percent read", and
/// `ChapterEndCTA` says the chapter is complete and offers the next step. A
/// third element speaking the same fact would make the end of every chapter
/// three announcements long, and an ornament that reads itself out is exactly
/// the decoration `AGENTS §14` asks to keep out of the accessibility tree.
///
/// ## What it must not do
///
/// **It must not touch the row's height, and it must not draw on the prose.**
///
/// The height first: the last row's height is the number
/// `READER-CHAPTER-TAIL-UNREACHABLE` and its over-corrected first fix both turn
/// on. This mark is a third subview of ``ReaderLastRowLayout``, and that layout
/// computes the row from the gutter and the block *by index* — the mark is not
/// an input to `sizeThatFits` at all, so it cannot grow the row, move the last
/// block, or change where that block comes to rest relative to the reading line.
/// `ReaderEndGutterTests` and `ReaderPositionPathsJourneyTests` both still hold.
///
/// The prose second, and this is why it is a sibling rather than the overlay on
/// the gutter it shipped as. `ReaderLastRowLayout` places the gutter and the
/// block **both at the row's top edge**, so a mark centred in the gutter's own
/// frame sat roughly half a column below the last block's *top* — inside the
/// block's vertical extent whenever the block was taller than about half a
/// column, which a long closing paragraph at an accessibility text size
/// comfortably is. Blocks carry no opaque background (the page colour is on the
/// column), so it showed through between the lines. Placed by the layout, the
/// mark starts ``ReaderEndGutter/markClearance`` below the block's measured
/// bottom edge instead — see
/// ``ReaderEndGutter/markTop(rowHeight:lastBlockHeight:markHeight:)``.
///
/// Every colour comes from the active ``ReadingAppearance``, so the mark is a
/// different mark in each of the reader's themes rather than one grey ornament
/// pasted over four pages — which is what `ReaderCraftSnapshotTests` compares.
struct ReaderChapterEndMark: View {

    @Environment(\.readerAppearance) private var appearance

    /// Diameter of one asterism dot. On the 4 pt grid's smallest step: this is
    /// a typographic mark, not a component, and it has to survive being the
    /// only ink on an otherwise empty page without becoming a graphic.
    private static let dotDiameter: CGFloat = 4

    /// The rule under the asterism. 96 pt is a little under a quarter of the
    /// measure at compact width, so it reads as a printer's mark rather than as
    /// a divider separating two pieces of content.
    private static let ruleWidth: CGFloat = 96

    var body: some View {
        VStack(spacing: .cfSpacing16) {
            asterism
            Capsule()
                .fill(appearance.colors.separator)
                .frame(width: Self.ruleWidth, height: 1)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, .cfSpacing24)
        // Decorative: see the type documentation. The chapter's end is announced
        // by the progress control and by `ChapterEndCTA`, both of which say it
        // in words.
        .accessibilityHidden(true)
    }

    /// Three dots in the theme's quote-bar tint — the same accent-derived tone
    /// the reader already uses to mark a pull quote, so the page's two
    /// non-prose marks belong to one another.
    private var asterism: some View {
        HStack(spacing: .cfSpacing16) {
            ForEach(0 ..< 3, id: \.self) { _ in
                Circle()
                    .fill(appearance.colors.quoteBar)
                    .frame(width: Self.dotDiameter, height: Self.dotDiameter)
            }
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Chapter end mark — every theme") {
    ScrollView {
        VStack(spacing: 0) {
            ForEach(ReaderThemeCatalog.fixedThemes, id: \.self) { theme in
                ReaderChapterEndMark()
                    .padding(.vertical, .cfSpacing48)
                    .background(ReadingThemeTokens.tokens(for: theme).pageBg)
                    .environment(
                        \.readerAppearance,
                        ReadingAppearance(
                            colors: .tokens(for: theme),
                            fontScale: 1,
                            lineSpacing: 6,
                            colorSchemeOverride: nil
                        )
                    )
            }
        }
    }
}
#endif
