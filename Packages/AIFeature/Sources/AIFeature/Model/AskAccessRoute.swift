import Foundation

/// The way forward a host offers when the Ask route refuses the book
/// (403 `book_not_accessible`, W8-IOS-SERVER-PARITY V8-01).
///
/// The server sends that refusal unless the plan is PRO or the book id is in the
/// reader's `unlockedBookIds` (`books/[bookId]/ask/route.ts:113-125` and
/// `_lib/initial-chapter-content-core.ts:42-44` at backend `220cc8ae`). Book Detail
/// can start or unlock the book; the reader's Ask host offers no route, so the
/// sheet shows the copy with no button.
///
/// The host hands the sheet a provider (``AskTheBookModel/accessRoute``) rather
/// than a route: the model reads it when the 403 arrives, so the route reflects
/// the book's state at that moment, not when the sheet opened.
public struct AskAccessRoute {
    /// What the route does. Client-side only; never decoded from the server.
    public enum Kind: Sendable, Equatable {
        /// The book can be started from a free slot ("Start Reading").
        case start
        /// The book must be unlocked first ("Unlock Book").
        case unlock
    }

    public let kind: Kind
    /// Records the hand-off. The host acts on it only after the sheet has
    /// dismissed, never while the sheet is up.
    public let action: @MainActor () -> Void

    public init(kind: Kind, action: @escaping @MainActor () -> Void) {
        self.kind = kind
        self.action = action
    }
}

extension AskTheBookModel {
    /// Reads the host's route as the 403 `book_not_accessible` arrives and keeps it
    /// for the sheet's button. `nil` (no host route, or none right now): no button.
    func readAccessRoute() -> AskAccessRoute.Kind? {
        offeredAccessRoute = accessRoute?()
        return offeredAccessRoute?.kind
    }

    /// Hands off to the route offered with the last 403 `book_not_accessible`, while
    /// the sheet shows that state with a route. The host acts once the sheet is gone.
    public func followAccessRoute() {
        guard case .notAccessible(route: .some) = phase else { return }
        offeredAccessRoute?.action()
    }
}
