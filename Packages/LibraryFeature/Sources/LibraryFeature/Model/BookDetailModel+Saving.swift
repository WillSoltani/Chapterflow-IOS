import CoreKit
import Foundation
import Models

// MARK: - Saved ("save for later") lane

/// The saved lane is loaded and mutated independently of metadata, reading
/// state and entitlement: it can fail on its own without disturbing anything
/// else on the screen, and it never grants a saved state the server did not
/// confirm.
@MainActor
extension BookDetailModel {

    enum SavedOutcome: Sendable {
        case value(Bool)
        /// The repository has no private saved-books authority (guest/public).
        case unsupported
        case failure(UserFacingError)
        case cancelled
    }

    /// The value the save control displays: the optimistic value while a write
    /// is in flight, otherwise the last value the server confirmed.
    public var isSaved: Bool? {
        if let optimisticSaved { return optimisticSaved }
        guard case .known(let saved) = savedState else { return nil }
        return saved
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

    // MARK: - Load

    func fetchSavedOutcome() async -> SavedOutcome {
        do {
            guard let saved = try await repository.getSavedState(id: bookId) else {
                return .unsupported
            }
            return .value(saved)
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failure(UserFacingError.mapping(error)
                ?? UserFacingError(category: .serviceUnavailable))
        }
    }

    func applySaved(_ outcome: SavedOutcome) {
        switch outcome {
        case .value(let saved):
            confirmSaved(saved)
        case .unsupported:
            savedState = .unsupported
            savedRefreshError = nil
            optimisticSaved = nil
        case .failure(let error):
            optimisticSaved = nil
            if case .known = savedState {
                // A transient failure never erases a value the server confirmed,
                // and never removes the control from the toolbar (AGENTS §15).
                savedRefreshError = error
            } else {
                savedState = .unavailable
            }
        case .cancelled:
            break
        }
    }

    /// Commits a server-confirmed value and tells the list surface behind this
    /// screen about it, so both cannot disagree about the same account state.
    func confirmSaved(_ saved: Bool) {
        savedState = .known(saved)
        savedRefreshError = nil
        optimisticSaved = nil
        onSavedStateChanged?(bookId, saved)
    }

    // MARK: - Toggle

    /// Flips the saved state immediately, then reconciles with the server.
    ///
    /// - The UI flips on tap and rolls back to the last confirmed value if the
    ///   write fails, with the failure surfaced in `saveError` — never a silent
    ///   revert and never a phantom success.
    /// - Only one write is ever in flight. Taps that arrive while a write is
    ///   running only move the desired value; the running writer reconciles
    ///   towards it when the current write returns, so a double tap cannot
    ///   produce two concurrent writes.
    /// - Every write carries a client mutation key so a transport retry cannot
    ///   double-apply it (WP-IDEMPOTENCY-01).
    public func toggleSaved() async {
        guard case .known = savedState else { return }
        saveError = nil
        optimisticSaved = !(isSaved ?? false)

        guard !isSavingSaved else { return }
        isSavingSaved = true
        defer { isSavingSaved = false }

        let generation = savedGeneration
        while true {
            guard generation == savedGeneration else { return }
            guard case .known(let confirmed) = savedState,
                  let desired = optimisticSaved,
                  desired != confirmed else {
                // Desired and confirmed agree — nothing left to write.
                if generation == savedGeneration { optimisticSaved = nil }
                return
            }
            guard await writeSaved(desired, generation: generation) else { return }
        }
    }

    /// Performs one saved-state write. Returns `true` when the caller should
    /// re-evaluate (the desired value may have moved again meanwhile).
    private func writeSaved(_ desired: Bool, generation: Int) async -> Bool {
        guard let ticket = try? workPermit.begin() else {
            rollbackSaved(generation: generation)
            return false
        }

        let truth: Bool?
        do {
            truth = try await repository.setSavedState(
                id: bookId,
                saved: desired,
                mutationKey: UUID().uuidString
            )
        } catch is CancellationError {
            // The write may or may not have landed. Show the last confirmed
            // value rather than guessing.
            rollbackSaved(generation: generation)
            return false
        } catch {
            rollbackSaved(generation: generation)
            if generation == savedGeneration {
                saveError = UserFacingError.mapping(error)
            }
            return false
        }

        guard !Task.isCancelled else {
            rollbackSaved(generation: generation)
            return false
        }
        // A newer fetch (or an account change) superseded this write.
        guard generation == savedGeneration else { return false }

        let applied: Void? = try? workPermit.commit(ticket) {
            guard let truth else {
                savedState = .unsupported
                optimisticSaved = nil
                return
            }
            savedState = .known(truth)
            savedRefreshError = nil
            // This write answered for `desired`. Drop the optimistic value
            // unless the user has since asked for something else — so a server
            // answer that contradicts the request wins (and cannot provoke an
            // endless write loop), while a tap made mid-flight still applies.
            if optimisticSaved == desired { optimisticSaved = nil }
            onSavedStateChanged?(bookId, truth)
        }
        guard applied != nil else {
            rollbackSaved(generation: generation)
            return false
        }
        return truth != nil
    }

    private func rollbackSaved(generation: Int) {
        guard generation == savedGeneration else { return }
        optimisticSaved = nil
    }
}
