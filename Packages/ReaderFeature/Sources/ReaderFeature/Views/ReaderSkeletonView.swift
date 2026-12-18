import SwiftUI
import DesignSystem

/// The reader's `.loading` phase: a skeleton of the block column it is about to
/// show (CL-129, DESIGN_LANGUAGE_SPEC §State treatments).
///
/// Built from ``CFSkeleton`` and nothing else, so its pulse and its Reduce
/// Motion behaviour are the design system's. It mirrors what replaces it:
///
/// - a hairline where ``ReadingProgressBar`` sits, at the bar's height and inset;
/// - a heading bar and paragraph bars in a column with the block list's own
///   measure (`.readableWidth()`), top inset and row gutters, so the page does
///   not jump sideways when the chapter arrives.
///
/// It claims nothing about the chapter: no title, no length, no progress. The
/// bars are placeholders, and the paragraph count is fixed rather than guessed
/// from a chapter that has not loaded.
///
/// VoiceOver meets one element, "Loading chapter", instead of a dozen unlabelled
/// shapes: the bars are decoration and the state is the information.
struct ReaderSkeletonView: View {

    /// Lines per placeholder paragraph. The last line of each is short, as the
    /// last line of real prose is, so the shape reads as text rather than as a
    /// table.
    static let paragraphLineCounts = [4, 5, 3]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            hairline
            column
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color.cfBackground)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading chapter")
    }

    /// Where the progress bar will be: same 3 pt height, same horizontal inset.
    private var hairline: some View {
        CFSkeleton(Capsule())
            .frame(height: 3)
            .padding(.horizontal, .cfSpacing16)
            .padding(.top, .cfSpacing4)
    }

    /// The block column at the block list's measure.
    private var column: some View {
        VStack(alignment: .leading, spacing: .cfSpacing24) {
            // The chapter heading: one bar, shorter than a line of prose.
            CFSkeleton()
                .frame(height: 28)
                .padding(.trailing, .cfSpacing64)

            ForEach(Self.paragraphLineCounts.indices, id: \.self) { paragraph in
                VStack(alignment: .leading, spacing: .cfSpacing8) {
                    let lines = Self.paragraphLineCounts[paragraph]
                    ForEach(0..<lines, id: \.self) { line in
                        CFSkeleton()
                            .frame(height: 14)
                            .padding(.trailing, line == lines - 1 ? .cfSpacing64 : 0)
                    }
                }
            }
        }
        .padding(.horizontal, .cfSpacing24)
        .padding(.vertical, ReaderTopBlockProbe.columnTopInset)
        .readableWidth()
    }
}

#if DEBUG
#Preview("Reader — loading") {
    ReaderSkeletonView()
}
#endif
