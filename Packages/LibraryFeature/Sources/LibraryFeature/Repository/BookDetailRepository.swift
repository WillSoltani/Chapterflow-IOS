import Models
import CoreKit

/// Data contract for the Book Detail screen.
///
/// Concrete implementations: ``LiveBookDetailRepository`` (production) and
/// ``FakeBookDetailRepository`` (tests + previews).
public protocol BookDetailRepository: Sendable {
    /// Full manifest for a book (title, author, chapters ToC, etc.).
    /// Maps to `GET /book/books/{bookId}`.
    func getBook(id: String) async throws -> BookManifest

    /// Per-chapter reading state and authoritative started status for the current user.
    /// Maps to `GET /book/me/books/{bookId}/state`.
    func getBookState(id: String) async throws -> BookStateGetResponse

    /// Starts (or re-opens) a book for the current user, consuming a free slot.
    /// Maps to `POST /book/me/books/{bookId}/start`.
    func startBook(id: String) async throws -> BookStateResponse

    /// Current entitlement — used for gating.
    /// Maps to `GET /book/me/entitlements`.
    func getEntitlements() async throws -> EntitlementResponse

    /// Account-scoped "saved for later" flag for this book.
    /// Maps to `GET /book/me/saved`.
    ///
    /// Returns `nil` when the repository has no private saved-books authority
    /// (guest / public-catalog facades), in which case Book Detail shows no
    /// save control at all.
    func getSavedState(id: String) async throws -> Bool?

    /// Writes the saved flag and returns the server-authoritative result.
    /// Maps to `POST /book/me/saved`.
    ///
    /// - Parameter mutationKey: stable client mutation identity for this write
    ///   (WP-IDEMPOTENCY-01) so a transport retry cannot double-apply it.
    /// - Returns: `nil` when the lane is unsupported for this repository.
    func setSavedState(id: String, saved: Bool, mutationKey: String) async throws -> Bool?
}

public extension BookDetailRepository {
    /// Default: no private saved-books authority. Public/guest facades inherit
    /// this and the save control stays hidden rather than failing on tap.
    func getSavedState(id: String) async throws -> Bool? { nil }

    func setSavedState(id: String, saved: Bool, mutationKey: String) async throws -> Bool? { nil }
}
