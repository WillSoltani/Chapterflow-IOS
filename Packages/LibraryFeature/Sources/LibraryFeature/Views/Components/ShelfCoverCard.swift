import SwiftUI
import Models
import DesignSystem

/// A vertical card used inside horizontal shelves on the Discover screen.
///
/// Renders a taller book cover with the title and author beneath it.
/// Tapping calls `onTap`; long-pressing shows a save/open context menu with a
/// rich thumbnail preview. The card is draggable — it exports the book's
/// `chapterflow://book/{id}` URL so it can be dropped into the library list
/// or shared to other apps.
public struct ShelfCoverCard: View {

    let book: BookCatalogItem
    let isSaved: Bool
    /// `nil` hides the save affordance entirely — used when the presenting
    /// screen has no confirmed saved set, so a tap would do nothing (AGENTS §3).
    let onSave: (() -> Void)?
    let onTap: () -> Void

    public init(
        book: BookCatalogItem,
        isSaved: Bool = false,
        onSave: (() -> Void)? = nil,
        onTap: @escaping () -> Void
    ) {
        self.book = book
        self.isSaved = isSaved
        self.onSave = onSave
        self.onTap = onTap
    }

    public var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: Space.xs) {
                BookCoverView(
                    cover: book.cover,
                    coverImageURL: book.coverImageURL,
                    size: 104,
                    aspect: CFCoverMetrics.editorialAspect
                )
                .cfCardShadow()

                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(book.title)
                        .cfTextStyle(.subhead)
                        .foregroundStyle(Color.cfContentPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(book.author)
                        .cfTextStyle(.caption)
                        .foregroundStyle(Color.cfContentSecondary)
                        .lineLimit(1)
                }
            }
            .frame(width: 110)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel("\(book.title) by \(book.author)")
        .contextMenu {
            Button { onTap() } label: {
                Label("Open Book", systemImage: "book.open")
            }
            if let onSave {
                Button(action: onSave) {
                    Label(
                        isSaved ? "Remove from Saved" : "Save",
                        systemImage: isSaved ? "bookmark.slash" : "bookmark"
                    )
                }
            }
            // Shared through the one builder (CL-131): an https link a recipient
            // without the app can open. The drag below keeps its app URL.
            if let payload = BookSharePayload(title: book.title, author: book.author) {
                BookShareLink(payload: payload) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
            }
        } preview: {
            contextMenuPreview
        }
        .draggable(bookURL)
    }

    // MARK: - Context menu preview

    private var contextMenuPreview: some View {
        VStack(spacing: Space.xs) {
            BookCoverView(
                cover: book.cover,
                coverImageURL: book.coverImageURL,
                size: 120,
                aspect: CFCoverMetrics.editorialAspect
            )
            .cfCardShadow()
            VStack(spacing: Space.xxs) {
                Text(book.title)
                    .cfTextStyle(.headline)
                    .foregroundStyle(Color.cfContentPrimary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text(book.author)
                    .cfTextStyle(.subhead)
                    .foregroundStyle(Color.cfContentSecondary)
                    .lineLimit(1)
            }
        }
        .padding(Space.md)
        .frame(width: 200)
        .background(Color.cfSurfacePrimary)
    }

    // MARK: - Helpers

    private var bookURL: URL {
        URL(string: "chapterflow://book/\(book.bookId)") ?? URL(string: "chapterflow://library")!
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Shelf cover card", traits: .sizeThatFitsLayout) {
    HStack(spacing: 16) {
        ShelfCoverCard(
            book: PreviewData.atomicHabits,
            isSaved: true,
            onSave: {},
            onTap: {}
        )
        ShelfCoverCard(
            book: PreviewData.deepWork,
            isSaved: false,
            onSave: {},
            onTap: {}
        )
    }
    .padding()
}

#Preview("Dark mode", traits: .sizeThatFitsLayout) {
    HStack(spacing: 16) {
        ShelfCoverCard(book: PreviewData.atomicHabits, onSave: {}, onTap: {})
        ShelfCoverCard(book: PreviewData.deepWork, onSave: {}, onTap: {})
    }
    .padding()
    .preferredColorScheme(.dark)
}

#Preview("XXL type", traits: .sizeThatFitsLayout) {
    HStack(spacing: 16) {
        ShelfCoverCard(book: PreviewData.atomicHabits, onSave: {}, onTap: {})
        ShelfCoverCard(book: PreviewData.deepWork, onSave: {}, onTap: {})
    }
    .padding()
    .dynamicTypeSize(.accessibility3)
}
#endif
