import CoreKit
import Foundation
import Models
import Observation

/// The owner of the account's "saved for later" set for one composition.
///
/// Every screen handed the same instance — a shelf and each ``BookDetailView``
/// pushed from it — reads this object and writes through it, so within that
/// composition one server fact has exactly one owner: a save made on Book Detail
/// is reflected on the shelf immediately, without a refresh.
///
/// Scope, precisely (do not over-read it): ``HomeView``, ``LibraryView`` and
/// ``DiscoverView`` each construct their OWN store by default, so the guarantee
/// delivered today is one owner per navigation stack, and separate tabs converge
/// when their `.task` re-reads the lane. Pass a single instance to those views'
/// `savedBooks:` parameter to hoist one app-wide owner. Note also that
/// `EngagementFeature`'s `NotebookRepository` talks to `/book/me/saved` for the
/// (currently unmounted) notebook hub; it is not part of this owner.
///
/// Screens keep their own lane state (loading / error / retry copy) because each
/// presents the failure differently; only the *value* lives here.
@Observable
@MainActor
public final class SavedBooksStore {

    /// How a write settled. Never silently dropped: every terminal outcome is
    /// something the calling screen can render.
    public enum WriteOutcome: Sendable, Equatable {
        /// The server answered; this is the value it now holds for the book.
        case confirmed(Bool)
        /// The write failed and the display rolled back to the confirmed value.
        case failed(UserFacingError)
        /// The account session was revoked mid-write (sign-out / account switch),
        /// so the write was refused and the display rolled back.
        case sessionUnavailable
        /// Nothing was ever confirmed, so there is no value to flip.
        case notLoaded
        /// A write for this book was already running; it adopted the new desired
        /// value and will settle it.
        case coalesced
        /// The write was cancelled (the screen went away). A benign stop, never
        /// a user-facing failure (AGENTS §9).
        case cancelled
    }

    /// How many writes one `setSaved` call may issue before giving up. A write
    /// is re-issued only when a concurrent refresh superseded the previous one
    /// AND the refreshed truth still disagrees with the user's tap.
    private static let maxWriteAttempts = 4

    // MARK: - State

    /// The last set the server confirmed.
    public private(set) var confirmedBookIds: Set<String> = []
    /// `true` once the server has confirmed the set at least once. Until then no
    /// screen may render a bookmark — "not saved" would be a guess.
    public private(set) var hasConfirmedSet = false
    /// Desired values the user asked for that the server has not answered yet.
    public private(set) var pendingBookIds: [String: Bool] = [:]
    /// Books with a write in flight.
    public private(set) var writingBookIds: Set<String> = []

    private let repository: any LibraryRepository
    private let workPermit: SessionWorkPermit
    /// Bumped whenever the confirmed set is replaced by a *read* (a refresh, a
    /// reset, an account change) so an in-flight write can never commit its
    /// older answer over newer truth.
    private var generation: UInt64 = 0

    // MARK: - Init

    public init(
        repository: any LibraryRepository,
        workPermit: SessionWorkPermit = SessionWorkPermit()
    ) {
        self.repository = repository
        self.workPermit = workPermit
    }

    // MARK: - Reading

    /// The set to display: what the server confirmed with any in-flight desire
    /// applied on top, so a tap flips the bookmark on every screen at once.
    public var savedBookIds: Set<String> {
        guard !pendingBookIds.isEmpty else { return confirmedBookIds }
        var ids = confirmedBookIds
        for (bookId, saved) in pendingBookIds {
            if saved { ids.insert(bookId) } else { ids.remove(bookId) }
        }
        return ids
    }

    /// The value to display for one book, or `nil` when nothing was confirmed.
    public func isSaved(_ bookId: String) -> Bool? {
        if let pending = pendingBookIds[bookId] { return pending }
        guard hasConfirmedSet else { return nil }
        return confirmedBookIds.contains(bookId)
    }

    /// The last value the SERVER confirmed for one book — no optimism applied.
    public func confirmedValue(_ bookId: String) -> Bool? {
        guard hasConfirmedSet else { return nil }
        return confirmedBookIds.contains(bookId)
    }

    /// `true` when a write for this book is in flight.
    public func isWriting(_ bookId: String) -> Bool { writingBookIds.contains(bookId) }

    // MARK: - Loading

    /// Re-reads the account's saved set. The repository error is rethrown
    /// unchanged so each screen keeps mapping it into its own lane state.
    ///
    /// A FAILED read is **unknown, never empty**: the error propagates before
    /// any state is touched, so ``confirmedBookIds``, ``hasConfirmedSet`` and
    /// every pending desire survive it untouched and the bookmarks already on
    /// screen stay exactly as they were (AGENTS §15). Only a set the server
    /// actually answered with reaches ``adopt(_:)`` — including a legitimately
    /// empty one for an account that has saved nothing. This holds whatever the
    /// transport does: a repository that cannot reach the server must throw,
    /// never return a fabricated empty success.
    public func load() async throws {
        let ids = try await repository.getSaved()
        adopt(ids)
    }

    /// Commits a server-confirmed set. A desire the server has now answered is
    /// settled; one the user has made since is kept so it can still be written.
    ///
    /// Call this ONLY with a value the server returned. A failed or unreachable
    /// read has no value to commit — leave the confirmed set alone.
    public func adopt(_ ids: some Sequence<String>) {
        generation &+= 1
        confirmedBookIds = Set(ids)
        hasConfirmedSet = true
        pendingBookIds = pendingBookIds.filter { $0.value != confirmedBookIds.contains($0.key) }
    }

    /// Drops everything: the private lane is absent (guest) or the account changed.
    public func reset() {
        generation &+= 1
        confirmedBookIds = []
        hasConfirmedSet = false
        pendingBookIds = [:]
    }

    // MARK: - Writing

    /// Flips the saved state for one book and reconciles with the server.
    ///
    /// Returns `.notLoaded` when nothing was ever confirmed — there is no value
    /// to flip. Screens must not render a save control in that state (see
    /// ``hasConfirmedSet``); a tap that lands there is reported, never silently
    /// swallowed.
    @discardableResult
    public func toggle(_ bookId: String) async -> WriteOutcome {
        guard let current = isSaved(bookId) else { return .notLoaded }
        return await setSaved(!current, for: bookId)
    }

    /// Asks the server for `saved` on `bookId`.
    ///
    /// - The display flips immediately and rolls back to the last confirmed
    ///   value if the write fails, with the reason returned rather than swallowed.
    /// - Only one write per book is ever in flight; a tap that arrives while one
    ///   is running only moves the desired value, which the running writer
    ///   settles.
    /// - Every write carries a client mutation key (WP-IDEMPOTENCY-01) so a
    ///   transport retry cannot double-apply it.
    @discardableResult
    public func setSaved(_ saved: Bool, for bookId: String) async -> WriteOutcome {
        guard hasConfirmedSet else { return .notLoaded }
        pendingBookIds[bookId] = saved
        guard !writingBookIds.contains(bookId) else { return .coalesced }
        writingBookIds.insert(bookId)
        defer { writingBookIds.remove(bookId) }
        return await drainPendingWrite(for: bookId)
    }

    /// Writes until the server's confirmed value matches what the user asked for
    /// (or the attempt budget runs out). Returns the last terminal outcome.
    private func drainPendingWrite(for bookId: String) async -> WriteOutcome {
        var attempts = 0
        var settled: WriteOutcome = .coalesced

        while let desired = pendingBookIds[bookId] {
            if confirmedBookIds.contains(bookId) == desired {
                // A concurrent refresh already carries the user's value.
                pendingBookIds[bookId] = nil
                return .confirmed(desired)
            }
            attempts += 1
            guard attempts <= Self.maxWriteAttempts else {
                // Refuse to drop the tap in silence: roll back and say it did
                // not settle so the screen can offer a retry.
                pendingBookIds[bookId] = nil
                return .failed(UserFacingError(category: .serviceUnavailable))
            }

            switch await performWrite(desired, for: bookId) {
            case .committed(let outcome):
                settled = outcome
                if pendingBookIds[bookId] == nil { return outcome }
            case .superseded:
                // A refresh replaced the confirmed truth while this write was in
                // flight. Its answer is older than what is on screen, so it is
                // discarded — but the user's tap survives and is re-driven
                // against the new truth instead of vanishing.
                continue
            case .terminal(let outcome):
                pendingBookIds[bookId] = nil
                return outcome
            }
        }
        return settled
    }

    private enum WriteAttempt {
        case committed(WriteOutcome)
        case superseded
        case terminal(WriteOutcome)
    }

    private func performWrite(_ desired: Bool, for bookId: String) async -> WriteAttempt {
        let generationAtStart = generation
        guard let ticket = try? workPermit.begin() else {
            return .terminal(.sessionUnavailable)
        }

        let ids: [String]
        do {
            ids = try await repository.toggleSaved(
                bookId: bookId,
                saved: desired,
                mutationKey: UUID().uuidString
            )
        } catch is CancellationError {
            return .terminal(.cancelled)
        } catch {
            return .terminal(.failed(
                UserFacingError.mapping(error) ?? UserFacingError(category: .serviceUnavailable)
            ))
        }

        guard !Task.isCancelled else { return .terminal(.cancelled) }
        guard generation == generationAtStart else { return .superseded }

        let applied: Void? = try? workPermit.commit(ticket) {
            confirmedBookIds = Set(ids)
            hasConfirmedSet = true
            // This write answered for `desired`. Settle it unless the user has
            // since asked for something else — so a server answer that
            // contradicts the request wins (and cannot provoke a write storm),
            // while a tap made mid-flight still applies.
            if pendingBookIds[bookId] == desired { pendingBookIds[bookId] = nil }
        }
        guard applied != nil else { return .terminal(.sessionUnavailable) }
        return .committed(.confirmed(confirmedBookIds.contains(bookId)))
    }
}
