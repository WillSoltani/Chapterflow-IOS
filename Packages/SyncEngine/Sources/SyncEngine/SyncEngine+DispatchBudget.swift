import CoreKit
import Foundation
import Persistence
import SwiftData

/// Thrown when one row's dispatch outlives ``SyncEngine/snapshotDispatchDeadline``.
/// The row is recorded as a retryable `sync.failure.deadline_exceeded` failure.
struct SnapshotDispatchDeadlineExceeded: Error {}

// What one row's dispatch may spend (W4-SESSION-NETWORK): a bounded share of
// the serialized pass (CLAMP, CL-080, Invariant 21), and no attempt budget at
// all when it only pauses on the sign-in (WRITE401 Invariant 11, DEGRADED
// Invariant 12).
extension SyncEngine {
    /// D: the longest one row's dispatch may take, every retry and wait
    /// included, before the pass records it retryable and moves on to rows in
    /// other streams. Above `RetryAfterPolicy.ceiling` (60 s) plus a request's
    /// own 30 s ceiling, so an honoured wait alone never trips it.
    static let snapshotDispatchDeadline: Duration = .seconds(120)

    /// Dispatches `snapshot` with the bounded retry the drain has always used,
    /// raced against ``snapshotDispatchDeadline`` on the injected clock. At the
    /// deadline the dispatch is cancelled and ``SnapshotDispatchDeadlineExceeded``
    /// is thrown; the row keeps its `mutationId`, so a later pass replays it
    /// under the same idempotency key.
    func dispatchWithinDeadline(_ snapshot: SyncMutationSnapshot) async throws -> MutationDispatchOutcome {
        let clock = self.clock
        return try await withThrowingTaskGroup(of: SnapshotDispatchRace.self) { group in
            group.addTask {
                let outcome = try await withAsyncRetry(
                    maxAttempts: 3,
                    initialDelay: .milliseconds(500),
                    multiplier: 2.0,
                    shouldRetry: Self.isRetryableDispatchFailure,
                    clock: clock
                ) { [self] in
                    try await self.dispatchMutation(snapshot)
                }
                return .finished(outcome)
            }
            group.addTask {
                try await sleep(on: clock, for: Self.snapshotDispatchDeadline)
                return .deadlineReached
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            switch first {
            case .finished(let outcome):
                return outcome
            case .deadlineReached:
                throw SnapshotDispatchDeadlineExceeded()
            }
        }
    }

    /// A pause retries nothing inside the pass: the sign-in has to work first.
    @Sendable
    static func isRetryableDispatchFailure(_ error: Error) -> Bool {
        guard let appError = error as? AppError else { return false }
        return appError.isRetryable && !appError.isLocalAuthUnavailable
    }

    /// Records a pause on `snapshot` with a closed code, spending no attempt.
    func recordPause(snapshot: SyncMutationSnapshot, code: MutationFailureCode) async {
        guard !Task.isCancelled else { return }
        try? await store.markPaused(mutationId: snapshot.mutationId, failureCode: code)
    }
}

/// Opens the injected clock so its own `Instant` type does the arithmetic.
private func sleep(on clock: some Clock<Duration>, for duration: Duration) async throws {
    try await clock.sleep(until: clock.now.advanced(by: duration), tolerance: nil)
}

enum SnapshotDispatchRace: Sendable {
    case finished(MutationDispatchOutcome)
    case deadlineReached
}

extension SyncStore {
    /// A pause on the sign-in (an authentication failure after the client's one
    /// refresh-and-replay, or an unusable local sign-in): the row is held as
    /// failed with `failureCode` and keeps its `attemptCount`, so pauses can
    /// never walk it into quarantine. Unlike ``markFailed(mutationId:failureCode:subjectId:maxAttempts:)``
    /// it records no settled outcome: nothing was decided about the work.
    func markPaused(mutationId: String, failureCode: MutationFailureCode) throws {
        let descriptor = FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.mutationId == mutationId }
        )
        guard let mutation = try modelContext.fetch(descriptor).first else { return }
        mutation.statusRaw = MutationStatus.failed.rawValue
        mutation.lastError = failureCode.rawValue
        try modelContext.save()
    }
}
