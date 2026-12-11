import AIFeature
import Foundation
import Models

// MARK: - Ask access (W8-IOS-SERVER-PARITY, V8-01)

@MainActor
extension BookDetailModel {

    /// Whether Book Detail offers Ask for this book.
    ///
    /// The Ask route answers 403 `book_not_accessible` unless `entitlement.plan` is
    /// PRO or the book id is in `unlockedBookIds` (`books/[bookId]/ask/route.ts:113-125`
    /// and `_lib/initial-chapter-content-core.ts:42-44` at backend `220cc8ae`). Ask is
    /// hidden only where that refusal is known: a freshly verified entitlement whose
    /// plan is Free, on a book it has not unlocked and the server has not started. The
    /// plan is read, not an "is Pro active" helper, because the server accepts plan PRO
    /// whatever its status. Every unknown offers Ask: an entitlement loading,
    /// unavailable, leased (the last verified plan, not the current one) or not
    /// required; an unrecognised plan; a reading state not yet known. A refusal that
    /// still arrives is the sheet's not-accessible state.
    public var offersAskForAccess: Bool {
        guard case .available(let entitlement) = entitlementState,
              entitlement.plan == .free,
              !entitlement.unlockedBookIds.contains(bookId),
              case .notStarted = privateState,
              !isStartConfirmed
        else { return true }
        return false
    }

    /// The way forward the Ask sheet offers when its 403 arrives: Start Reading where
    /// the primary action starts the book, Unlock Book where it opens the paywall, and
    /// none otherwise (the sheet then shows its copy with no button).
    var askAccessKind: AskAccessRoute.Kind? {
        switch primaryAction {
        case .startReading: return .start
        case .showPaywall: return .unlock
        case .continueReading, .reread, .signInRequired, .disabled: return nil
        }
    }

    /// Runs the Ask sheet's way forward. Book Detail calls it from the sheet's
    /// `onDismiss`, never while the sheet is up. It runs the primary action only while
    /// that is still the one the sheet offered.
    func performAskHandOff(_ kind: AskAccessRoute.Kind) async {
        guard askAccessKind == kind else { return }
        await performPrimaryAction()
    }
}
