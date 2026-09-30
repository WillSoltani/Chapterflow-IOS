import SwiftUI
import Models
import DesignSystem

/// A horizontal book card showing the cover, title, author, and optional progress.
///
/// Used in list rows across HomeView, LibraryView and CategoryDetailView. A tap
/// anywhere on the card except the bookmark calls `onTap` (``openBook()``); the
/// bookmark and the context-menu save call `onSave` (``bookmarkAction``) and
/// never open the book. Pass `nil` for `onSave` to hide the bookmark affordance.
///
/// The card's context menu is the only one its rows carry: a second
/// `.contextMenu` on a `List` row replaces this one (measured on the Library
/// catalog, where it offered a "Start Reading" that only opened Book Detail).
///
/// **P8.6 additions:** rich context-menu preview thumbnail, ShareLink, drag
/// (`chapterflow://book/{id}` URL), and drop support (drops any chapterflow
/// book URL and calls `onSave` to save this card's book).
public struct BookCardView: View {

    let book: BookCatalogItem
    let progress: ProgressOverviewItem?
    let isSaved: Bool
    let onSave: (() -> Void)?
    let onTap: (() -> Void)?

    public init(
        book: BookCatalogItem,
        progress: ProgressOverviewItem? = nil,
        isSaved: Bool = false,
        onSave: (() -> Void)? = nil,
        onTap: (() -> Void)? = nil
    ) {
        self.book = book
        self.progress = progress
        self.isSaved = isSaved
        self.onSave = onSave
        self.onTap = onTap
    }

    public var body: some View {
        Button(action: openBook) {
            HStack(spacing: .cfSpacing12) {
                BookCoverView(cover: book.cover, coverImageURL: book.coverImageURL, size: 56)

                VStack(alignment: .leading, spacing: .cfSpacing4) {
                    Text(book.title)
                        .font(.cfHeadline)
                        .foregroundStyle(Color.cfLabel)
                        .lineLimit(2)

                    Text(book.author)
                        .font(.cfSubheadline)
                        .foregroundStyle(Color.cfSecondaryLabel)
                        .lineLimit(1)

                    if let p = progress {
                        progressRow(p)
                    } else {
                        categoryRow
                    }
                }

                Spacer(minLength: 0)

                if let bookmarkAction {
                    Button(action: bookmarkAction) {
                        Image(systemName: isSaved ? "bookmark.fill" : "bookmark")
                            .foregroundStyle(isSaved ? Color.cfAccent : Color.cfTertiaryLabel)
                            .font(.body)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isSaved ? "Remove from saved" : "Save book")
                }
            }
            .padding(.vertical, .cfSpacing8)
            // The whole card opens the book, including the `Spacer` between the
            // text and the bookmark. A `.plain` button hit-tests only what its
            // label draws, and a `.contentShape` applied OUTSIDE the button does
            // not widen that: at 440 pt (iPhone 17 Pro Max) and on every iPad
            // the middle of the card is that empty run, so a tap there did
            // nothing while the cover and the title still opened the book.
            // The nested bookmark stays its own, deeper hit target.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .contextMenu {
            contextMenuItems
        } preview: {
            contextMenuPreview
        }
        .draggable(bookURL)
        .dropDestination(for: URL.self) { urls, _ in
            guard let onSave, !isSaved else { return false }
            let isBookURL = urls.contains {
                $0.scheme?.lowercased() == "chapterflow" && $0.host?.lowercased() == "book"
            }
            guard isBookURL else { return false }
            onSave()
            return true
        }
    }

    // MARK: - Actions

    /// What the card does when tapped, when VoiceOver activates it, and when
    /// its menu's Open Book is chosen: open the book, nothing else.
    func openBook() {
        onTap?()
    }

    /// The bookmark's own action: save or unsave, and never open the book.
    /// `nil` when the presenting screen offered no save, so the control is
    /// absent rather than inert.
    var bookmarkAction: (() -> Void)? {
        onSave
    }

    // MARK: - Subviews

    /// What the progress row says. Over a known total: "x of y ch." and its
    /// ring, exactly as before. Over an unknown one (the deployed progress rows
    /// carry no total, and the catalog may have no `chapterCount`): the current
    /// chapter, and no ring, because "of 0" and an empty ring would be a
    /// measurement nobody made.
    enum ProgressCaption: Equatable {
        case completedOfTotal(completed: Int, total: Int, fraction: Double)
        case currentChapter(Int)
    }

    func progressCaption(_ p: ProgressOverviewItem) -> ProgressCaption {
        guard let total = p.knownTotalChapters(totalChapterHint: book.chapterCount),
              let fraction = p.knownCompletionFraction(totalChapterHint: book.chapterCount)
        else { return .currentChapter(p.currentChapterNumber) }
        return .completedOfTotal(completed: p.completedChapterCount, total: total, fraction: fraction)
    }

    private func progressRow(_ p: ProgressOverviewItem) -> some View {
        let caption = progressCaption(p)
        return HStack(spacing: .cfSpacing4) {
            if case let .completedOfTotal(_, _, fraction) = caption {
                ProgressRingView(progress: fraction, size: 16, lineWidth: 2)
            }
            // One styled label for both captions, so the row keeps the single
            // caption-font site it had before the unknown-total case existed.
            progressLabel(caption)
                .font(.cfCaption)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
    }

    private func progressLabel(_ caption: ProgressCaption) -> Text {
        switch caption {
        case let .completedOfTotal(completed, total, _):
            Text("\(completed) of \(total) ch.")
        case let .currentChapter(number):
            Text("Ch. \(number)")
        }
    }

    private var categoryRow: some View {
        Text(book.categories.prefix(2).joined(separator: " · "))
            .font(.cfCaption)
            .foregroundStyle(Color.cfTertiaryLabel)
            .lineLimit(1)
    }

    // MARK: - Context menu

    @ViewBuilder
    private var contextMenuItems: some View {
        Button(action: openBook) {
            Label("Open Book", systemImage: "book.open")
        }
        if let bookmarkAction {
            Button(action: bookmarkAction) {
                Label(
                    isSaved ? "Remove from Saved" : "Save",
                    systemImage: isSaved ? "bookmark.slash" : "bookmark"
                )
            }
        }
        ShareLink(item: bookURL) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        Button {
            let text = "\(book.title) by \(book.author)"
            #if canImport(UIKit)
            UIPasteboard.general.string = text
            #endif
        } label: {
            Label("Copy Title", systemImage: "doc.on.doc")
        }
    }

    /// Rich thumbnail shown while the context menu is open.
    private var contextMenuPreview: some View {
        VStack(alignment: .leading, spacing: .cfSpacing8) {
            BookCoverView(cover: book.cover, coverImageURL: book.coverImageURL, size: 120)
                .shadow(color: .black.opacity(0.15), radius: 8, x: 0, y: 4)
            VStack(alignment: .leading, spacing: .cfSpacing4) {
                Text(book.title)
                    .font(.cfHeadline)
                    .foregroundStyle(Color.cfLabel)
                    .lineLimit(2)
                Text(book.author)
                    .font(.cfSubheadline)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .lineLimit(1)
            }
        }
        .padding(.cfSpacing16)
        .frame(width: 200)
        .background(Color.cfBackground)
    }

    // MARK: - Helpers

    private var bookURL: URL {
        URL(string: "chapterflow://book/\(book.bookId)") ?? URL(string: "chapterflow://library")!
    }

    var accessibilityLabel: String {
        var parts = [book.title, "by \(book.author)"]
        if let p = progress {
            switch progressCaption(p) {
            case let .completedOfTotal(completed, total, _):
                parts.append("\(completed) of \(total) chapters complete")
            case let .currentChapter(number):
                parts.append("chapter \(number)")
            }
        }
        if isSaved { parts.append("Saved") }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Book card — with progress", traits: .sizeThatFitsLayout) {
    BookCardView(
        book: PreviewData.atomicHabits,
        progress: PreviewData.atomicHabitsProgress,
        isSaved: true,
        onSave: {}
    )
    .padding(.horizontal, 16)
}

#Preview("Book card — dark", traits: .sizeThatFitsLayout) {
    BookCardView(
        book: PreviewData.deepWork,
        isSaved: false,
        onSave: {}
    )
    .padding(.horizontal, 16)
    .preferredColorScheme(.dark)
}

#Preview("Book card — XXL type", traits: .sizeThatFitsLayout) {
    BookCardView(
        book: PreviewData.atomicHabits,
        progress: PreviewData.atomicHabitsProgress,
        isSaved: true,
        onSave: {}
    )
    .padding(.horizontal, 16)
    .dynamicTypeSize(.accessibility3)
}
#endif
