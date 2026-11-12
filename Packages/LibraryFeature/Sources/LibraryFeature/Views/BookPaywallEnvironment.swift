import SwiftUI

/// The paywall a book's primary action raises, naming the book (CL-169).
///
/// Set once, by the app shell (`AppRootView`), as an environment value — not a
/// closure threaded through every list that can push Book Detail — so Book
/// Detail opened from Home, Library, Search, a category, Discover or a deep link
/// reaches the same route. The shell maps the title to its book-titled paywall
/// context (`PaywallContext.bookDetail(bookTitle:)`, headline `Unlock "<title>"`).
/// Absent (`nil`) there is no paywall to raise, and Book Detail says so rather
/// than drawing a gate that opens nothing.
public struct BookPaywallAction: Sendable {
    private let present: @MainActor @Sendable (String) -> Void

    /// - Parameter present: presents the paywall for the book with this title.
    public init(present: @escaping @MainActor @Sendable (_ bookTitle: String) -> Void) {
        self.present = present
    }

    /// Presents the paywall for the book titled `bookTitle`.
    @MainActor
    public func callAsFunction(bookTitle: String) {
        present(bookTitle)
    }
}

private struct BookPaywallKey: EnvironmentKey {
    static let defaultValue: BookPaywallAction? = nil
}

public extension EnvironmentValues {
    /// The book-titled paywall route, set once by the app shell.
    var bookPaywall: BookPaywallAction? {
        get { self[BookPaywallKey.self] }
        set { self[BookPaywallKey.self] = newValue }
    }
}
