import Foundation

// MARK: - SyncPhase

/// The current operational phase of the sync engine.
public enum SyncPhase: String, Sendable, Equatable {
    /// No mutations are pending and no network activity is in progress.
    case idle
    /// The engine is actively uploading queued mutations.
    case syncing
    /// The latest pass left drainable rows because of a failure: a retryable
    /// failure, a pause on the sign-in, or a journal that could not be read.
    /// Held (quarantined) rows alone never produce this phase.
    case error
}

// MARK: - SyncStatus

/// Observable sync status, shown by the Settings sync section.
///
/// Updated on `@MainActor` by ``SyncEngine`` whenever the drain loop changes
/// state. Views bind directly; no extra adapters are needed.
///
/// All writes happen on `@MainActor` (via `MainActor.run` inside `SyncEngine`);
/// all reads happen on `@MainActor` (SwiftUI observation). The `@unchecked Sendable`
/// conformance is safe because writes and reads are serialised through the main actor.
@Observable
public final class SyncStatus: @unchecked Sendable {
    /// Current operational phase of the engine.
    public var phase: SyncPhase = .idle

    /// Number of drainable mutations: pending, in flight or failed. Rows held in
    /// quarantine are counted in ``quarantinedCount``, never here.
    ///
    /// Read it with ``isPendingCountMeasured``: until the engine publishes a count
    /// it read from the journal, this 0 is the initial value, not a measurement.
    public var pendingCount: Int = 0

    /// Whether ``pendingCount`` is a count the engine read from the journal (V5-39).
    ///
    /// `false` on a fresh status: nothing has been measured, so an empty outbox
    /// must not be claimed ("All synced") yet. The engine sets it with each counted
    /// publish (the pass's first count read, the per-row arithmetic on it, the
    /// end-of-pass counts) and clears it when a pass cannot read its count (V5-38),
    /// so ``pendingCount`` is then a number nobody measured for this pass and is
    /// not to be shown. Settable like every field here so previews and tests can
    /// stand in for the engine.
    public var isPendingCountMeasured = false

    /// Number of mutations held in quarantine: rows the engine will not retry on
    /// its own. Surfaced so the UI can show that writes are held, not lost.
    public var quarantinedCount: Int = 0

    /// How many of ``quarantinedCount`` a retry could land: the rows held at the
    /// retry ceiling (``SyncEngine/retryHeldWrites(userId:)``). The rest are held
    /// for a structural reason and cannot be sent.
    public var retryableQuarantinedCount: Int = 0

    /// The closed code (``SyncFailureVocabulary``) of the failure behind a
    /// ``SyncPhase/error`` phase; `nil` in every other phase. A code, never copy:
    /// a surface shows the sentence for it, not the code.
    public var lastError: String?

    /// The last time the outbox was fully drained to empty. `nil` before the first successful sync.
    public var lastSyncedDate: Date?

    public init() {}
}
