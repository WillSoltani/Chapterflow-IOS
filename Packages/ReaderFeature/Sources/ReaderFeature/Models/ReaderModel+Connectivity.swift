import Foundation
import CoreKit
import Models
import Persistence

// MARK: - Offline treatment

/// The reader's offline treatment for the half of the offline story that still
/// works.
///
/// `ReaderPhase.failed` covers the half where the chapter cannot be fetched.
/// This covers the other one: the chapter *is* cached, so it opens, reads and
/// scrolls with no connection at all, and the screen has to say so rather than
/// pass cached content off as live (AGENTS §13). The same treatment carries the
/// count of writes still waiting in this account's outbox — the reader's own
/// cursor advance and annotations among them — because the difference between
/// "held for you" and "gone" is whether anything shows it.
///
/// Split out of `ReaderModel.swift` so the orchestrator stays inside the
/// file-length budget; the state itself lives on the model because SwiftUI
/// observes it there.
@MainActor
extension ReaderModel {

    // MARK: - Production composition

    /// Production entry point.
    ///
    /// - Parameters:
    ///   - reachability: the shared reachability service the offline treatment
    ///     reads. Required rather than defaulted so a composition root cannot
    ///     silently build a reader that never admits to being offline.
    ///   - connectivityCheck: overrides the probe. Tests inject a deterministic
    ///     path status; production leaves it `nil`. Mirrors
    ///     `LiveLibraryRepository` / `LiveReaderRepository`.
    public convenience init(
        bookId: String,
        chapterNumber: Int,
        variantFamily: VariantFamily,
        repository: any ReaderRepository,
        preferences: AppPreferences,
        reachability: ReachabilityService,
        store: KeyValueStore = KeyValueStore(),
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        annotationRepository: (any AnnotationRepository)? = nil,
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        connectivityCheck: (@Sendable () -> Bool)? = nil
    ) {
        self.init(
            bookId: bookId,
            chapterNumber: chapterNumber,
            variantFamily: variantFamily,
            repository: repository,
            preferences: preferences,
            store: store,
            workPermit: workPermit,
            annotationRepository: annotationRepository,
            analytics: analytics,
            isConnected: connectivityCheck ?? { reachability.isConnectedSync }
        )
    }

    // MARK: - Treatment state

    /// Re-reads the connectivity probe and the outbox, and publishes both.
    ///
    /// The probe is a point-in-time read of the shared path monitor; the outbox
    /// count is a single count query, off the main actor. The count is kept
    /// current even while connected so the pill is right the instant the
    /// connection drops, rather than showing a bare "Offline" and then a count a
    /// moment later.
    public func refreshOfflineTreatment() async {
        isOffline = !isConnected()
        let queued = await repository.pendingWriteCount()
        // The screen may have been torn down across the await; publishing into a
        // released reader is harmless, publishing a stale count is not.
        guard !Task.isCancelled else { return }
        queuedWriteCount = queued
    }

    /// Starts watching connectivity while a chapter is on screen.
    ///
    /// The reader is the one screen a user can sit on for an hour without
    /// touching anything, so the treatment cannot wait for the next scroll or the
    /// next fetch to notice the connection went away. The poll is what makes the
    /// banner arrive on its own; it stops with the screen
    /// (``ReaderModel/onDisappear()``, ``ReaderModel/onEnterBackground()``) so no
    /// timer outlives the reader that created it.
    func startConnectivityWatch() {
        connectivityTask?.cancel()
        let interval = connectivityPollInterval
        connectivityTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                // The strong reference is scoped to the refresh and never held
                // across the sleep: a poll that keeps its owner alive between
                // ticks is a poll that outlives the screen, which is the exact
                // bug `no reading-time timer outlives the reader` guards.
                if let model = self {
                    await model.refreshOfflineTreatment()
                } else {
                    return
                }
                try? await Task.sleep(for: interval)
            }
        }
    }

    /// Stops the connectivity watch. Idempotent.
    func stopConnectivityWatch() {
        connectivityTask?.cancel()
        connectivityTask = nil
    }

    /// Re-reads the outbox after one of the reader's own writes settled.
    ///
    /// A cursor advance that had to be queued should show up when it is queued,
    /// not up to one poll interval later — the queued count is the reader's
    /// answer to "did that land?".
    func refreshQueuedWritesSoon() {
        Task { @MainActor [weak self] in
            await self?.refreshOfflineTreatment()
        }
    }
}
