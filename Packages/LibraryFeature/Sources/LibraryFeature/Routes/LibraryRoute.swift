import CoreKit

/// Navigation destinations for the Library and Home tabs.
public enum LibraryRoute: Routed {
    case bookDetail(bookId: String)
    case globalSearch
    /// Browse all books in a single category.
    case categoryDetail(category: String)
    /// The account's notebook — every note, highlight and bookmark it owns.
    /// Rendered by `EngagementFeature`'s `NotebookView`.
    case notebook
}
