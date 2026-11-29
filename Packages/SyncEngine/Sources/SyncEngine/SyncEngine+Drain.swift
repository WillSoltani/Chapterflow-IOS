import CoreKit
import Foundation
import Persistence

// MARK: - Drain pass (CL-076)
//
// One pass drains the account's whole outbox. It walks the journal in
// `createdAt` order, page by page, on a keyset cursor (``SyncDrainCursor``) that
// only moves forward, so a page of held rows cannot be fetched twice and rows
// past the first page are always reached. `blockedStreams` lives for the whole
// pass, so causal order holds across page boundaries.
//
// A sweep ends on an empty page. A clean sweep that leaves drainable rows (a row
// written behind the cursor while the pass ran, or the dependents of a row this
// sweep quarantined) is followed by another; a sweep that reached no row ends the
// pass. A failure ends it too: a failed row waits for the re-trigger
// (`SyncEngine+Retrigger.swift`), so it cannot spend a second attempt here.

/// How a pass ended, for the re-trigger.
enum DrainPassEnd: Sendable, Equatable {
    /// The pass was cancelled before it could say. Nothing is scheduled.
    case cancelled
    /// Nothing drainable is left.
    case drained
    /// The pass stopped on the sign-in, which only the user can repair.
    case paused
    /// Drainable rows remain and another pass can land them.
    case owesRetry
}

/// What one row's dispatch came to.
struct ProcessedRow: Sendable {
    let outcome: DispatchOutcomeClass
    /// The closed failure code for a row that was not applied, when it has one.
    let failure: MutationFailureCode?
}

/// What a pass has learned so far.
private struct DrainPass {
    var blockedStreams: Set<String> = []
    /// Drainable rows left, by this pass's own arithmetic on the count it read at
    /// the start of the sweep. A progress hint only: the final status reads the
    /// journal. `nil` when that read failed: unknown, never a page size (V5-38).
    var remaining: Int?
    var appliedCount = 0
    /// The latest failure that left a row drainable or held.
    var failure: MutationFailureCode?
    var paused = false
    /// Connectivity-class failures in a row, with nothing landing between them.
    var passWideFailures = 0

    /// A pause, or a server nothing can reach: walking the rest of the outbox
    /// would only spend attempts and time.
    var isStopped: Bool { paused || passWideFailures >= SyncEngine.passWideFailureLimit }

    /// Nothing went wrong that a later pass has to settle.
    var isClean: Bool { !isStopped && failure == nil }
}

extension SyncEngine {

    /// The pass-level budget: N rows of D each (`snapshotDispatchDeadline`) has no
    /// bound of its own now that a pass reaches every row. When this many rows
    /// in a row fail with a code that says nothing about the row
    /// (``MutationFailureCode/isPassWide``), the pass ends and the re-trigger
    /// takes over, so an unreachable server costs at most this many times D and
    /// the untouched rows spend no attempt. A row that applies resets the count,
    /// and failures specific to a row never add to it, so failed rows at the head
    /// cannot starve the rows behind them.
    static let passWideFailureLimit = 3

    /// Runs one pass to its end and publishes the final status.
    func drain(userId: String) async -> DrainPassEnd {
        var pass = DrainPass()
        do {
            while try await sweep(userId: userId, pass: &pass), pass.isClean {
                guard try await store.countDrainableMutations(userId: userId) > 0 else { break }
                pass.blockedStreams.removeAll()
            }
        } catch is CancellationError {
            return .cancelled
        } catch {
            let failureCode = MutationFailureCode(error: error)
            logger.error(
                "SyncEngine: failed to read pending mutations: \(failureCode.rawValue, privacy: .public)"
            )
            pass.failure = failureCode
        }
        return await publishFinalDrainStatus(userId: userId, pass: pass)
    }

    /// One walk over the journal, ending on an empty page or when the pass stops.
    /// - Returns: whether it reached any row.
    private func sweep(userId: String, pass: inout DrainPass) async throws -> Bool {
        var cursor: SyncDrainCursor?
        var reachedRows = false
        while true {
            try Task.checkCancellation()
            let page = try await store.fetchPendingMutations(userId: userId, after: cursor)
            try Task.checkCancellation()
            guard let last = page.last else { return reachedRows }
            if !reachedRows {
                // A failed count read publishes no count and leaves this pass's
                // remaining count unknown: the page size, a default or an earlier
                // pass's number is not a measurement (V5-38). The drain goes on and
                // ends on the journal's own counts.
                do {
                    let drainable = try await readDrainableCount(userId: userId)
                    pass.remaining = drainable
                    await updateStatus(phase: .syncing, pendingCount: drainable)
                    logger.info("SyncEngine: draining \(drainable) mutation(s)")
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    pass.remaining = nil
                    await updateStatus(phase: .syncing, pendingCount: nil, countUnmeasured: true)
                    logger.error(
                        "SyncEngine: could not count drainable mutations: \(MutationFailureCode(error: error).rawValue, privacy: .public)"
                    )
                }
                reachedRows = true
            }
            try await process(page, pass: &pass)
            guard !pass.isStopped else { return true }
            cursor = SyncDrainCursor(last)
        }
    }

    private func process(_ page: [SyncMutationSnapshot], pass: inout DrainPass) async throws {
        // Causal ordering: mutations that share a stream key (same account + same
        // entity/book scope) are causally dependent. Once an earlier mutation in a
        // stream does not apply, every later mutation in that same stream is held
        // — never dispatched out of order. Independent streams keep draining.
        for snapshot in page {
            try Task.checkCancellation()

            let streamKey = snapshot.streamKey
            if pass.blockedStreams.contains(streamKey) {
                // A causal predecessor in this stream did not apply. Leave the
                // dependent row durable and untouched (no inflight, no dispatch).
                logger.info("SyncEngine: holding a dependent mutation behind a blocked stream")
                continue
            }

            let row: ProcessedRow
            do {
                row = try await processSnapshot(snapshot)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // processSnapshot only rethrows cancellation; any other error is a
                // conservative hold so nothing is lost or dispatched out of order.
                pass.blockedStreams.insert(streamKey)
                pass.failure = MutationFailureCode(error: error)
                continue
            }

            switch row.outcome {
            case .applied, .alreadyApplied:
                // An unknown remaining count stays unknown: nil publishes nothing.
                pass.remaining = pass.remaining.map { $0 - 1 }
                pass.appliedCount += 1
                pass.passWideFailures = 0
                await updateStatus(phase: .syncing, pendingCount: pass.remaining)
                logger.info("SyncEngine: applied mutation")
            case .authPause:
                // Pause the whole drain until the sign-in works again.
                logger.warning("SyncEngine: auth failure during drain, pausing")
                pass.blockedStreams.insert(streamKey)
                pass.paused = true
                return
            case .retryable, .terminal, .quarantined:
                // Held (failed or quarantined). Block later dependents in this stream.
                pass.blockedStreams.insert(streamKey)
                if let failure = row.failure {
                    pass.failure = failure
                    pass.passWideFailures = failure.isPassWide ? pass.passWideFailures + 1 : 0
                    guard !pass.isStopped else { return }
                }
            }
        }
    }

    /// Dispatches a single mutation and resolves its journal effect, returning the
    /// explicit outcome class. Only cancellation is rethrown; all failure classes
    /// are recorded durably here and reported via the return value.
    private func processSnapshot(_ snapshot: SyncMutationSnapshot) async throws -> ProcessedRow {
        // Best-effort inflight marking so a rapid retrigger does not double-drain.
        do {
            try Task.checkCancellation()
            try await store.markInflight(mutationId: snapshot.mutationId)
            try Task.checkCancellation()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning("SyncEngine: could not mark mutation inflight")
        }

        do {
            try Task.checkCancellation()
            let outcome = try await dispatchWithinDeadline(snapshot)
            try Task.checkCancellation()
            try await resolveDispatchOutcome(outcome, for: snapshot)
            try Task.checkCancellation()
            switch outcome {
            case .applied: return ProcessedRow(outcome: .applied, failure: nil)
            case .alreadyApplied: return ProcessedRow(outcome: .alreadyApplied, failure: nil)
            case .quarantined: return ProcessedRow(outcome: .quarantined, failure: nil)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AppError where error.isAuthenticationFailure || error.isLocalAuthUnavailable {
            // A pause, not a failed attempt (WRITE401 Invariant 11, DEGRADED
            // Invariant 12): the row keeps its attempt budget however many passes
            // pause on it, and the drain still stops here.
            pauseCode = MutationFailureCode(error: error)
            logger.warning("SyncEngine: mutation paused: \(self.pauseCode.rawValue, privacy: .public)")
            await recordPause(snapshot: snapshot, code: pauseCode)
            return ProcessedRow(outcome: .authPause, failure: nil)
        } catch let error as AppError where error.isIdempotencyInProgress {
            // CL-073: the server is still working on this very request. Nothing
            // was decided about the row, so it spends no attempt and earns no
            // outcome: it goes back to drainable and the re-trigger asks again,
            // past the window after which the server takes a dead reservation over.
            await releaseInProgress(snapshot)
            return ProcessedRow(outcome: .retryable, failure: .idempotencyInProgress)
        } catch {
            let didQuarantine = await recordFailure(snapshot: snapshot, error: error)
            return ProcessedRow(
                outcome: didQuarantine ? .terminal : .retryable,
                failure: MutationFailureCode(error: error)
            )
        }
    }

    private func releaseInProgress(_ snapshot: SyncMutationSnapshot) async {
        logger.info("SyncEngine: mutation still in progress on the server")
        guard !Task.isCancelled else { return }
        do {
            try await store.releaseInflight(mutationId: snapshot.mutationId)
        } catch {
            // The row stays inflight, which the next pass resets to pending.
            logger.warning("SyncEngine: could not release an in-progress mutation")
        }
    }

    /// The phase a pass ends in (invariant 3). `.error` only when drainable rows
    /// remain because of a failure (a retryable failure, an auth pause or a
    /// fetch error). Rows left with no failure, such as one written while the
    /// pass was finishing, are a backlog still draining: `.syncing`, and the
    /// re-trigger owes them a pass. Quarantined rows are not drainable, so an
    /// account holding only those is `.idle`.
    static func finalPhase(drainable: Int, failure: MutationFailureCode?) -> SyncPhase {
        guard drainable > 0 else { return .idle }
        return failure == nil ? .syncing : .error
    }

    /// Reads the journal and publishes what the pass left, on every exit but
    /// cancellation.
    ///
    /// `lastError` survives to the final status (the W4 hand-off): a `.error`
    /// phase carries the code of the failure that caused it, so the sync row has
    /// a real sentence. A count that cannot be read is unknown, never 0: the
    /// previous counts stay on screen beside a `.error` phase.
    private func publishFinalDrainStatus(userId: String, pass: DrainPass) async -> DrainPassEnd {
        guard !Task.isCancelled else { return .cancelled }
        let counts = try? await store.outboxCounts(userId: userId)
        guard !Task.isCancelled else { return .cancelled }
        return await publishPassEnd(
            counts: counts,
            failure: pass.paused ? pauseCode : pass.failure,
            paused: pass.paused,
            appliedCount: pass.appliedCount
        )
    }

    /// Publishes the end of a pass from the journal counts it read (`nil` when
    /// they could not be read): the one place the end-of-pass phase is decided.
    /// `DrainBacklogTests` drives it directly, because a pass that ends clean
    /// with drainable rows left (one written between the last sweep and the
    /// count read) cannot be staged deterministically through a whole pass.
    func publishPassEnd(
        counts: OutboxCounts?,
        failure: MutationFailureCode?,
        paused: Bool,
        appliedCount: Int
    ) async -> DrainPassEnd {
        guard let counts else {
            await updateStatus(
                phase: .error, pendingCount: nil, countUnmeasured: true, error: (failure ?? .unknown).rawValue
            )
            logger.error("SyncEngine: could not read the outbox counts")
            return paused ? .paused : .owesRetry
        }

        let finalPhase = Self.finalPhase(drainable: counts.drainable, failure: failure)
        await updateStatus(
            phase: finalPhase,
            pendingCount: counts.drainable,
            error: finalPhase == .error ? failure?.rawValue : nil,
            counts: counts
        )

        guard counts.drainable > 0 else {
            if appliedCount > 0 {
                let now = Date()
                await MainActor.run { status.lastSyncedDate = now }
            }
            logger.info("SyncEngine: drain complete — nothing drainable left")
            return .drained
        }
        logger.warning("SyncEngine: drain finished with \(counts.drainable) unsynced mutation(s)")
        return paused ? .paused : .owesRetry
    }

    // MARK: - Failure handling

    @discardableResult
    func resolveDispatchOutcome(
        _ outcome: MutationDispatchOutcome,
        for snapshot: SyncMutationSnapshot
    ) async throws -> Bool {
        try Task.checkCancellation()
        switch outcome {
        case .applied, .alreadyApplied:
            // The acknowledgement is written down HERE, by the party that
            // received it, in the same save that removes the row. Once the row is
            // gone nothing else can testify that the server took this work, and a
            // reader that inferred it from the row's absence could not tell an
            // acknowledgement from a quarantine.
            return try await store.deleteMutation(
                mutationId: snapshot.mutationId,
                outcome: outcome == .alreadyApplied ? .alreadyApplied : .applied,
                subjectId: snapshot.acknowledgementSubject
            )
        case .quarantined(let reason):
            try await store.markQuarantined(
                mutationId: snapshot.mutationId,
                reason: reason,
                subjectId: snapshot.acknowledgementSubject
            )
            logger.warning(
                "SyncEngine: quarantined mutation: \(reason.safeCode, privacy: .public)"
            )
            return false
        }
    }

    /// Records a durable failure under the terminal-error policy.
    /// - Returns: `true` when the row crossed the terminal retry ceiling and was
    ///   moved to quarantine (held, counted, no longer retried).
    @discardableResult
    private func recordFailure(snapshot: SyncMutationSnapshot, error: Error) async -> Bool {
        guard !(error is CancellationError), !Task.isCancelled else { return false }
        let failureCode = MutationFailureCode(error: error)
        logger.error(
            "SyncEngine: mutation failed: \(failureCode.rawValue, privacy: .public)"
        )
        do {
            try Task.checkCancellation()
            return try await store.markFailed(
                mutationId: snapshot.mutationId,
                failureCode: failureCode,
                subjectId: snapshot.acknowledgementSubject
            )
        } catch is CancellationError {
            return false
        } catch {
            logger.error("SyncEngine: could not record mutation failure")
            return false
        }
    }

    // MARK: - Status update

    /// - Parameters:
    ///   - pendingCount: `nil` leaves the published count alone. A count marks the
    ///     status measured (V5-39): every count passed here was read from the
    ///     journal or derived from such a read within the pass.
    ///   - countUnmeasured: the pass could not read its count, so the published
    ///     count is not this pass's measurement (V5-38).
    ///   - counts: the journal's held counts, published with the phase when read.
    private func updateStatus(
        phase: SyncPhase,
        pendingCount: Int?,
        countUnmeasured: Bool = false,
        error: String? = nil,
        counts: OutboxCounts? = nil
    ) async {
        let p = phase; let c = pendingCount; let e = error; let held = counts
        await MainActor.run {
            status.phase = p
            if let c {
                status.pendingCount = c
                status.isPendingCountMeasured = true
            } else if countUnmeasured {
                status.isPendingCountMeasured = false
            }
            status.lastError = e
            if let held {
                status.quarantinedCount = held.quarantined
                status.retryableQuarantinedCount = held.retryExhausted
            }
        }
    }
}

// MARK: - Drainable count read (V5-38)

extension SyncEngine {
    /// Test seam, internal: replaces the sweep's drainable-count read for the
    /// drain passes started inside `$drainableCountReadOverride.withValue`, so a
    /// test can make the read fail (`SyncStore` has no failure seam of its own).
    /// A task-local, because an extension cannot hold a stored property; the
    /// drain task inherits it. Production never binds it.
    @TaskLocal static var drainableCountReadOverride: (@Sendable (String) async throws -> Int)?

    /// The count the sweep publishes: the journal's, or the test seam's.
    fileprivate func readDrainableCount(userId: String) async throws -> Int {
        if let override = Self.drainableCountReadOverride {
            return try await override(userId)
        }
        return try await store.countDrainableMutations(userId: userId)
    }
}
