import CoreKit
import Foundation

/// A save write that did not settle, paired with the book it was for.
///
/// A shelf carries many bookmarks at once, so the failure has to name its book:
/// the retry must re-drive THAT write, and the reader must be able to tell which
/// tap the notice is answering.
public struct ShelfSaveFailure: Equatable, Sendable {

    /// The book whose save failed.
    public let bookId: String
    /// The closed, privacy-safe reason to render.
    public let error: UserFacingError

    public init(bookId: String, error: UserFacingError) {
        self.bookId = bookId
        self.error = error
    }
}

public extension SavedBooksStore.WriteOutcome {

    /// The failure this outcome represents for the reader, or `nil` when nothing
    /// failed.
    ///
    /// One mapping for every screen, so Book Detail and the three shelves cannot
    /// drift into disagreeing about what a failed save looks like.
    ///
    /// Not failures: `.coalesced` (the write already running adopted this tap and
    /// reports for both), `.cancelled` (a benign stop — the screen went away,
    /// AGENTS §9), and `.notLoaded` (there was no value to flip, which every
    /// caller prevents by gating the control on `canToggleSaved`; a control that
    /// cannot write is not rendered at all rather than explained after the fact).
    var userFacingFailure: UserFacingError? {
        switch self {
        case .confirmed, .notLoaded, .coalesced, .cancelled:
            nil
        case .failed(let error):
            error
        case .sessionUnavailable:
            // The account session was revoked mid-write. Say so rather than
            // letting the bookmark snap back with no explanation.
            UserFacingError(category: .authentication)
        }
    }

    /// Whether the bookmark confirm haptic may play for this outcome.
    ///
    /// Only a server-confirmed write earns it: a haptic fired on the tap claims a
    /// success that has not happened yet and still plays when the write is about
    /// to fail (AGENTS §14 — "success follows real success"). The optimistic flip
    /// is what answers the tap immediately; the haptic answers the server.
    var playsSaveConfirmationHaptic: Bool {
        if case .confirmed = self { return true }
        return false
    }
}
