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
    ///
    /// Returns iff the server answered `2xx`, which confirms the start whatever
    /// the body holds. The reply carries no reading state: callers re-read
    /// ``getBookState(id:)`` for it. Throws for every non-`2xx` answer.
    func startBook(id: String) async throws -> StartBookResponse

    /// Current entitlement — used for gating.
    /// Maps to `GET /book/me/entitlements`.
    func getEntitlements() async throws -> EntitlementResponse
}

// NOTE: the account's "saved for later" set is deliberately NOT part of this
// contract. Book Detail reads and writes it through ``SavedBooksStore``, backed
// by ``LibraryRepository`` — the very object the shelf that pushed it uses — so
// a save made here is the same fact that shelf already reads and the two cannot
// drift. That store is per-navigation-stack today (see ``SavedBooksStore`` for
// the exact scope); adding a second saved lane to THIS protocol would break the
// guarantee even within one stack.
