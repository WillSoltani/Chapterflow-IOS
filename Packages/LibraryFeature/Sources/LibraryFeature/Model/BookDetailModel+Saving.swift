import CoreKit
import Foundation
import Models

// MARK: - Saved ("save for later") lane

/// Book Detail does not own the saved set — ``SavedBooksStore`` does, and the
/// Home / Library / Discover shelves read the very same object. This screen only
/// tracks whether *its* view of that lane has been established, so a saved-books
/// outage can fail on its own without disturbing anything else here, and a save
/// made here is visible on every list screen with no refresh.
@MainActor
extension BookDetailModel {

    /// What this screen knows about the shared saved lane.
    enum SavedLaneStatus: Equatable {
        /// No private saved-books authority in this composition (guest / preview).
        case unsupported
        case loading
        /// The shared store holds a server-confirmed set.
        case confirmed
        /// The lane never established a value here.
        case unavailable
    }

    enum SavedOutcome: Sendable {
        case loaded
        /// The screen has no saved-books authority at all.
        case unsupported
        case failure(UserFacingError)
        case cancelled
    }

    // MARK: - Derived

    /// Account-scoped saved state, derived from the single shared owner.
    public var savedState: BookDetailSavedState {
        switch savedLaneStatus {
        case .unsupported:
            return .unsupported
        case .loading:
            return .loading
        case .unavailable:
            return .unavailable
        case .confirmed:
            guard let confirmed = savedBooks?.confirmedValue(bookId) else { return .unavailable }
            return .known(confirmed)
        }
    }

    /// The value the save control displays: the optimistic value while a write
    /// is in flight, otherwise the last value the server confirmed.
    public var isSaved: Bool? {
        guard case .confirmed = savedLaneStatus else { return nil }
        return savedBooks?.isSaved(bookId)
    }

    /// `true` once the account-scoped saved lane has a server-confirmed value.
    /// The control stays hidden only when nothing was ever confirmed — a bookmark
    /// with no backing authority would be an unwired control, and guessing "not
    /// saved" would be a false state. A confirmed value that merely failed to
    /// re-confirm keeps its control (AGENTS §15).
    public var canToggleSaved: Bool {
        if case .known = savedState { return true }
        return false
    }

    /// `true` while a saved-state write for this book is in flight.
    public var isSavingSaved: Bool { savedBooks?.isWriting(bookId) ?? false }

    // MARK: - Load

    func fetchSavedOutcome() async -> SavedOutcome {
        guard let savedBooks else { return .unsupported }
        do {
            try await savedBooks.load()
            return .loaded
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failure(UserFacingError.mapping(error)
                ?? UserFacingError(category: .serviceUnavailable))
        }
    }

    func applySaved(_ outcome: SavedOutcome) {
        switch outcome {
        case .loaded:
            savedLaneStatus = .confirmed
            savedRefreshError = nil
        case .unsupported:
            savedLaneStatus = .unsupported
            savedRefreshError = nil
        case .failure(let error):
            if savedBooks?.hasConfirmedSet == true {
                // A transient failure never erases a value the server confirmed,
                // and never removes the control from the toolbar (AGENTS §15).
                savedLaneStatus = .confirmed
                savedRefreshError = error
            } else {
                savedLaneStatus = .unavailable
            }
        case .cancelled:
            break
        }
    }

    // MARK: - Toggle

    /// Flips the saved state through the shared owner, then reports how it settled.
    ///
    /// - The UI flips on tap — everywhere at once, because every screen reads the
    ///   same store — and rolls back to the last confirmed value if the write
    ///   fails, with the failure surfaced in `saveError`.
    /// - A denial by the session permit is reported, never swallowed: a bookmark
    ///   that silently springs back is indistinguishable from a bug.
    ///
    /// The outcome is returned (and shared with the shelves through
    /// ``SavedBooksStore/WriteOutcome/userFacingFailure``) so the caller can also
    /// hold the confirm haptic until the server has actually taken the write.
    @discardableResult
    public func toggleSaved() async -> SavedBooksStore.WriteOutcome {
        guard canToggleSaved, let savedBooks else { return .notLoaded }
        saveError = nil

        let outcome = await savedBooks.toggle(bookId)
        if case .confirmed = outcome {
            savedLaneStatus = .confirmed
            savedRefreshError = nil
        }
        saveError = outcome.userFacingFailure
        return outcome
    }
}
