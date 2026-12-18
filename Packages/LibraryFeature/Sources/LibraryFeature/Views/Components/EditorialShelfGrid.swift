import SwiftUI
import Models
import DesignSystem

/// An artwork-forward editorial shelf laid out as an adaptive grid.
///
/// Realises CF-050's "real artwork prominence": covers lead at 2:3 with an 8pt
/// radius in a `LazyVGrid(.adaptive(minimum: 156))` (DESIGN_LANGUAGE_SPEC
/// §Spacing), the book title and author beneath. Used for the lead shelf on
/// Discover where the horizontal rails would bury the artwork.
public struct EditorialShelfGrid: View {

    let books: [BookCatalogItem]
    let onBookTapped: (String) -> Void

    public init(books: [BookCatalogItem], onBookTapped: @escaping (String) -> Void) {
        self.books = books
        self.onBookTapped = onBookTapped
    }

    private var columns: [GridItem] {
        [GridItem(.adaptive(minimum: CFCoverMetrics.shelfColumnMinimum), spacing: Space.md)]
    }

    public var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: Space.lg) {
            ForEach(books) { book in
                cell(book)
            }
        }
        .padding(.horizontal, Space.md)
    }

    private func cell(_ book: BookCatalogItem) -> some View {
        Button {
            onBookTapped(book.bookId)
        } label: {
            VStack(alignment: .leading, spacing: Space.xs) {
                BookCoverView(
                    cover: book.cover,
                    coverImageURL: book.coverImageURL,
                    aspect: CFCoverMetrics.editorialAspect,
                    fillsWidth: true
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
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(book.title) by \(book.author)")
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Editorial shelf grid", traits: .sizeThatFitsLayout) {
    ScrollView {
        EditorialShelfGrid(books: PreviewData.books) { _ in }
            .padding(.vertical, .cfSpacing16)
    }
}

#Preview("Editorial shelf grid — dark", traits: .sizeThatFitsLayout) {
    ScrollView {
        EditorialShelfGrid(books: PreviewData.books) { _ in }
            .padding(.vertical, .cfSpacing16)
    }
    .preferredColorScheme(.dark)
}
#endif
