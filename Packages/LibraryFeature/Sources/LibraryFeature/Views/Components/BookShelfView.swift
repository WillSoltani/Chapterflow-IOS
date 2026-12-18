import SwiftUI
import Models
import DesignSystem

/// A titled horizontal scroll shelf of ``ShelfCoverCard`` items.
///
/// Used on the Discover screen for curated shelves (New, Popular, For You, etc.)
/// An optional "See All" action appears in the header when provided.
public struct BookShelfView: View {

    let title: String
    let books: [BookCatalogItem]
    let savedBookIds: Set<String>
    let onSeeAll: (() -> Void)?
    /// `nil` when the presenting screen has no honest save control to offer —
    /// e.g. the saved lane never confirmed a set, so a tap would have nothing to
    /// flip. The cards then render no bookmark instead of an inert one (AGENTS §3).
    let onToggleSaved: ((String) -> Void)?
    let onBookTapped: (String) -> Void

    public init(
        title: String,
        books: [BookCatalogItem],
        savedBookIds: Set<String> = [],
        onSeeAll: (() -> Void)? = nil,
        onToggleSaved: ((String) -> Void)? = nil,
        onBookTapped: @escaping (String) -> Void
    ) {
        self.title = title
        self.books = books
        self.savedBookIds = savedBookIds
        self.onSeeAll = onSeeAll
        self.onToggleSaved = onToggleSaved
        self.onBookTapped = onBookTapped
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            shelfHeader
            booksScroll
        }
    }

    // MARK: - Header (titleXL section head — spec §Typography)

    private var shelfHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .cfTextStyle(.titleXL)
                .foregroundStyle(Color.cfContentPrimary)
                .accessibilityAddTraits(.isHeader)

            Spacer()

            if let onSeeAll {
                Button("See All", action: onSeeAll)
                    .cfTextStyle(.subhead)
                    .foregroundStyle(Color.cfAccent)
                    .accessibilityLabel("See all \(title) books")
            }
        }
        .padding(.horizontal, Space.md)
    }

    // MARK: - Books

    private var booksScroll: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: Space.sm) {
                ForEach(books) { book in
                    ShelfCoverCard(
                        book: book,
                        isSaved: savedBookIds.contains(book.bookId),
                        onSave: onToggleSaved.map { toggle in { toggle(book.bookId) } },
                        onTap: { onBookTapped(book.bookId) }
                    )
                }
            }
            .padding(.horizontal, Space.md)
        }
    }
}

// MARK: - Skeleton

/// Shimmer placeholder that matches the height of a ``BookShelfView``.
struct BookShelfSkeleton: View {

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var phase: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            // Header placeholder
            RoundedRectangle(cornerRadius: CFCornerRadius.badge, style: .continuous)
                .fill(shimmerFill)
                .frame(width: 140, height: 24)
                .padding(.horizontal, Space.md)

            // Card row — mirrors the 2:3 editorial cover (110 × 165).
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Space.sm) {
                    ForEach(0..<4, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: Space.xs) {
                            RoundedRectangle(cornerRadius: CFCornerRadius.cover, style: .continuous)
                                .fill(shimmerFill)
                                .frame(width: 104, height: 104 * CFCoverMetrics.editorialAspect)
                            RoundedRectangle(cornerRadius: CFCornerRadius.badge, style: .continuous)
                                .fill(shimmerFill)
                                .frame(width: 90, height: 12)
                            RoundedRectangle(cornerRadius: CFCornerRadius.badge, style: .continuous)
                                .fill(shimmerFill)
                                .frame(width: 60, height: 10)
                        }
                        .frame(width: 110)
                    }
                }
                .padding(.horizontal, Space.md)
            }
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) {
                phase = 1
            }
        }
        .accessibilityLabel("Loading")
        .accessibilityHidden(true)
    }

    private var shimmerFill: some ShapeStyle {
        if reduceMotion {
            return AnyShapeStyle(Color.cfSecondaryFill)
        }
        return AnyShapeStyle(
            LinearGradient(
                stops: [
                    .init(color: Color.cfSecondaryFill,      location: max(0, phase - 0.3)),
                    .init(color: Color.cfTertiaryBackground, location: phase),
                    .init(color: Color.cfSecondaryFill,      location: min(1, phase + 0.3)),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        )
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Book shelf", traits: .sizeThatFitsLayout) {
    BookShelfView(
        title: "New & Updated",
        books: PreviewData.books,
        savedBookIds: ["b-deep-work"],
        onSeeAll: {},
        onToggleSaved: { _ in },
        onBookTapped: { _ in }
    )
    .padding(.vertical)
}

#Preview("Shelf skeleton", traits: .sizeThatFitsLayout) {
    BookShelfSkeleton()
        .padding(.vertical)
}
#endif
