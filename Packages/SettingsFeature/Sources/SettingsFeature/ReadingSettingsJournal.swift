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
    /// Durably queues `settings` for `userId` as a retryable outbox mutation
    /// (last-write-wins per account), then requests a sync drain.
    func enqueueReadingSettings(_ settings: UserReadingSettings, userId: String) async
}

// MARK: - Live implementation

/// Writes reading-settings changes into the account-scoped ``PendingMutation``
/// outbox and triggers a drain. Rapid picker edits coalesce into a single durable
/// row per account (stable `mutationId`) so the outbox never accumulates one PATCH
/// per tick, matching the `settings` causal-stream, last-write-wins contract.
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
        let mutationId = Self.mutationId(userId: userId)
        let payload = ReadingSettingsPayload(
            defaultDepth: settings.defaultDepth,
            readingTone: settings.readingTone,
            fontScale: settings.fontScale,
            audioSpeed: settings.audioSpeed
        )
        do {
            let context = ModelContext(container)
            let json = try Self.encode(payload)
            let existing = try context.fetch(
                FetchDescriptor<PendingMutation>(
                    predicate: #Predicate { $0.mutationId == mutationId }
                )
            ).first
            if let existing {
                // Coalesce: overwrite the still-queued row with the newest values
                // and reset it to a fresh retryable state (last-write-wins).
                existing.payloadJSON = json
                existing.kindRaw = MutationKind.readingSettings.rawValue
                existing.statusRaw = MutationStatus.pending.rawValue
                existing.attemptCount = 0
                existing.lastError = nil
            } else {
                context.insert(PendingMutation(
                    mutationId: mutationId,
                    userId: userId,
                    kindRaw: MutationKind.readingSettings.rawValue,
                    payloadJSON: json
                ))
            }
            try context.save()
        } catch {
            journalLog.warning("Failed to enqueue reading-settings mutation")
            return
        }
        await triggerSync(userId)
    }

    /// Stable per-account outbox identity so repeated edits coalesce rather than
    /// accumulate, and every retry of one logical write reuses one idempotency key.
    static func mutationId(userId: String) -> String { "reading-settings:\(userId)" }

    private static func encode(_ payload: ReadingSettingsPayload) throws -> String {
        let data = try JSONEncoder().encode(payload)
        return String(bytes: data, encoding: .utf8) ?? "{}"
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
