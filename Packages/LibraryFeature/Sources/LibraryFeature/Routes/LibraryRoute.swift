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
    /// Discover: Home's way into the editorial catalog (CL-112). Only Home
    /// pushes it; every other stack resolves it to ``DiscoverRouteNotOfferedHere``.
    case discover
}

/// A category Discover pushes. Resolved by ``DiscoverView`` itself, which holds
/// the shelves it was derived from ("New & Updated" is Discover's own shelf).
enum DiscoverRoute: Routed {
    case category(String)
}
