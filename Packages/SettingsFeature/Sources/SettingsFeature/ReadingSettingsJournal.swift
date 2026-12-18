import Foundation
import OSLog
import Persistence
import SwiftData

private let journalLog = Logger(subsystem: "com.chapterflow.settings", category: "reading-settings-journal")

// MARK: - Seam

/// Durable write seam for reading-preference changes (WP-WIRE-01, CF2-026).
///
/// `SettingsModel` enqueues the latest reading settings through this seam instead
/// of firing a fire-and-forget repository `PATCH` whose failure was silently
/// discarded (no journal row, no failed state). The write lands in the offline
/// outbox as a retryable ``PendingMutation`` and drains through the SyncEngine, so
/// no preference change is lost when the network is down or the PATCH fails.
public protocol ReadingSettingsJournaling: Sendable {
    /// Durably queues `settings` for `userId` as a retryable outbox mutation, then
    /// requests a sync drain. Each call appends a distinct row; the account-wide
    /// `settings` causal stream serialises them FIFO so the newest write wins.
    func enqueueReadingSettings(_ settings: UserReadingSettings, userId: String) async
}

// MARK: - Live implementation

/// Writes reading-settings changes into the account-scoped ``PendingMutation``
/// outbox and triggers a drain.
///
/// Every call appends a **fresh-UUID** row — the same last-write-wins pattern as
/// `progressCursor` — rather than overwriting a single stable-id row. Overwriting
/// was unsafe: the journal writes on `SettingsModel`'s MainActor debounce task via
/// one `ModelContext` while the `SyncEngine` drains on its actor via another
/// context on the same container, and nothing serialises them. A coalescing
/// overwrite could reset a row the drain had already marked `.inflight` and
/// snapshotted, so when that in-flight write applied and its row was deleted by
/// `mutationId`, the newer overwritten value was destroyed with no journal row and
/// no failed state (silent mutation loss, AGENTS §13). It also reused one
/// idempotency key across distinct payloads, which an idempotency-honouring backend
/// would collapse into the first write. Appending a distinct row per write closes
/// both: the account-wide `settings` causal stream drains these in `createdAt`
/// order so the newest preference wins server-side, and each row carries its own
/// idempotency key.
public struct PendingMutationReadingSettingsJournal: ReadingSettingsJournaling {
    private let container: ModelContainer
    private let triggerSync: @Sendable (String) async -> Void

    public init(
        container: ModelContainer,
        triggerSync: @escaping @Sendable (String) async -> Void
    ) {
        self.container = container
        self.triggerSync = triggerSync
    }

    public func enqueueReadingSettings(_ settings: UserReadingSettings, userId: String) async {
        let payload = ReadingSettingsPayload(
            defaultDepth: settings.defaultDepth,
            readingTone: settings.readingTone,
            fontScale: settings.fontScale,
            audioSpeed: settings.audioSpeed
        )
        do {
            let context = ModelContext(container)
            // Fresh-UUID row per write (default `mutationId`): never mutate a row a
            // concurrent drain may have already marked inflight. The `settings`
            // causal stream orders these last-write-wins; the distinct id is also
            // the per-write idempotency key stamped by the SyncEngine dispatch.
            let mutation = try PendingMutation.make(
                userId: userId,
                kind: .readingSettings,
                payload: payload
            )
            context.insert(mutation)
            try context.save()
        } catch {
            journalLog.warning("Failed to enqueue reading-settings mutation")
            return
        }
        await triggerSync(userId)
    }
}

// MARK: - No-op implementation

/// A journal that durably records nothing. **Previews and tests only** — the
/// production composition root must inject ``PendingMutationReadingSettingsJournal``
/// so reading-preference changes are actually persisted and drained.
public struct NoopReadingSettingsJournal: ReadingSettingsJournaling {
    public init() {}
    public func enqueueReadingSettings(_ settings: UserReadingSettings, userId: String) async {}
}
