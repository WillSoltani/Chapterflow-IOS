import SwiftUI
import Models
import DesignSystem

/// A compact vertical card for the "Continue Reading" horizontal scroll rail.
///
/// Shows the book cover with an overlaid progress ring, the book title, and the
/// chapter the user is currently on.
///
/// A total nobody measured is not drawn: with no chapter total from the server
/// or the catalog there is no ring and the VoiceOver label names the current
/// chapter only, never "of 0" or "0%". A book the catalog does not list
/// (``BookCatalogItem/progressOnly(bookId:)``) shows a neutral label for its
/// missing title and still opens the book.
public struct ContinueReadingCard: View {

    let book: BookCatalogItem
    let progress: ProgressOverviewItem
    let onTap: () -> Void

    public init(
        book: BookCatalogItem,
        progress: ProgressOverviewItem,
        onTap: @escaping () -> Void
    ) {
        self.book = book
        self.progress = progress
        self.onTap = onTap
    }

    public var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: .cfSpacing8) {
                coverWithRing
                titleStack
            }
            .padding(.cfSpacing12)
            .frame(width: 148)
            .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }

    // MARK: - Subviews

    private var coverWithRing: some View {
        ZStack(alignment: .bottomTrailing) {
            BookCoverView(cover: book.cover, coverImageURL: book.coverImageURL, size: 72)
            if let ringFraction {
                ProgressRingView(progress: ringFraction, size: 26, lineWidth: 3)
                    .background(
                        Circle().fill(Color.cfBackground).padding(-3)
                    )
                    .offset(x: 4, y: 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleStack: some View {
        VStack(alignment: .leading, spacing: .cfSpacing2) {
            titleText
                .font(.cfSubheadline)
                .foregroundStyle(Color.cfLabel)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            Text("Ch. \(progress.currentChapterNumber)")
                .font(.cfCaption)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
    }

    /// The visible title: the catalog's title, or the neutral label for a book
    /// the catalog does not list (an empty title is never drawn).
    var titleText: Text {
        book.isUntitled ? Text("Book in progress") : Text(book.title)
    }

    /// The same neutral label for VoiceOver, resolved from the catalog key the
    /// visible title uses, so it is localized rather than verbatim.
    static let untitledAccessibilityTitle = String(localized: "Book in progress")

    /// The fraction the ring draws, or `nil` (no ring) when no total is known.
    var ringFraction: Double? {
        progress.knownCompletionFraction(totalChapterHint: book.chapterCount)
    }

    var accessibilityLabel: String {
        let title = book.isUntitled ? Self.untitledAccessibilityTitle : book.title
        guard let total = progress.knownTotalChapters(totalChapterHint: book.chapterCount),
              let fraction = ringFraction
        else {
            return "\(title), chapter \(progress.currentChapterNumber)"
        }
        return "\(title), chapter \(progress.currentChapterNumber) of \(total), " +
        "\(Int((fraction * 100).rounded()))% complete"
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Continue reading card", traits: .sizeThatFitsLayout) {
    HStack(spacing: 12) {
        ContinueReadingCard(
            book: PreviewData.atomicHabits,
            progress: PreviewData.atomicHabitsProgress,
            onTap: {}
        )
        ContinueReadingCard(
            book: PreviewData.deepWork,
            progress: PreviewData.deepWorkProgress,
            onTap: {}
        )
    }
    .padding()
}

#Preview("Dark mode", traits: .sizeThatFitsLayout) {
    ContinueReadingCard(
        book: PreviewData.atomicHabits,
        progress: PreviewData.atomicHabitsProgress,
        onTap: {}
    )
    .padding()
    .preferredColorScheme(.dark)
}
#endif
