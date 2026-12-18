import Foundation
import Persistence
import os

// MARK: - What this account holds on the device, and the cap on it
//
// The read-only half of `DownloadInfoProviding`, the storage cap and the
// session activation, extracted from ``DownloadManager`` to keep that file
// inside the 600-line budget. Every answer here is re-derived from the
// verified inventory, so nothing reported to a screen can outlive the bytes
// behind it.

extension DownloadManager {

    // MARK: - Measured or unavailable (CL-089)

    /// This account's verified inventory, or `unavailable` when it cannot be
    /// read: a manager that is paused or ended, or a store that threw. Never an
    /// empty list standing in for "could not read".
    func readVerifiedInventory(userId: String) async -> VerifiedInventoryRead {
        guard lifecycleState == .active else { return .unavailable }
        await adoptLandedSegments(userId: userId)
        let bg = BackgroundStore(modelContainer: container)
        do {
            if let inventoryReadFault { throw inventoryReadFault }
            return .measured(try await bg.reconcileDownloads(userId: userId, fileStore: fileStore))
        } catch {
            logger.error("Download inventory could not be read: \(error.localizedDescription)")
            return .unavailable
        }
    }

    /// ``storedDownloads(userId:)`` as a measurement. One inventory pass; the
    /// rows are exactly the ones `storedDownloads` lists, so their sum is the
    /// total (P-3).
    public func readStoredDownloads(userId: String) async -> DownloadInventoryReading {
        switch await readVerifiedInventory(userId: userId) {
        case .measured(let inventory):
            return .measured(inventory.filter(Self.ownsBytes).map(\.info))
        case .unavailable:
            return .unavailable
        }
    }

    // MARK: - The legacy reads
    //
    // These cannot say "unknown": an unreadable inventory comes back empty or
    // zero. Every screen that renders storage reads ``readStoredDownloads(userId:)``
    // instead; these remain for the protocol's other callers.

    /// Books that are fully downloaded and can be read offline right now.
    public func downloadedBooks(userId: String) async -> [DownloadedBookInfo] {
        guard case .measured(let inventory) = await readVerifiedInventory(userId: userId) else { return [] }
        return inventory.filter { $0.status == .downloaded }.map(\.info)
    }

    /// Every book this account is holding bytes for — finished, interrupted or
    /// failed — as the rows a storage screen can list and remove.
    ///
    /// ``totalUsedBytes(userId:)`` counts a partial or failed transfer's bytes
    /// too, because they really are on the device. Listing only the finished
    /// downloads would therefore report storage with no control that reclaims
    /// it: the number would never reach zero however many rows the user
    /// deleted. Records that own no bytes (a refusal that failed before it
    /// wrote anything) are left out — there is nothing there to reclaim.
    ///
    /// ## This filter is coupled to `totalUsedBytes`, and a screen depends on it
    ///
    /// `SettingsModel.loadDownloads` and `DownloadsSettingsModel.load` read the
    /// inventory ONCE and sum the rows this method returns, instead of paying a
    /// second full on-disk re-derivation for ``totalUsedBytes(userId:)`` —
    /// budget **P-3** in `docs/PerfBudget.md`. That sum is exact only while
    /// every record this filter omits contributes zero to it, which is true of
    /// `status == .downloaded || totalBytes > 0` and of nothing weaker.
    ///
    /// Narrow this to `status == .downloaded` — the change the paragraph above
    /// openly debates — and both storage screens silently stop reporting the
    /// bytes held by partial and failed transfers, with no row offered to
    /// reclaim them. Before the one-pass change that drift would at least have
    /// shown up as `total > sum(rows)`; summing the rows makes it invisible by
    /// construction, which is the opposite of AGENTS §15.
    ///
    /// `DownloadStorageTotalTests` (LibraryFeatureTests) calls **both** methods
    /// on a real `DownloadManager` over a real store and fails when they
    /// diverge. Run it before changing either filter.
    public func storedDownloads(userId: String) async -> [DownloadedBookInfo] {
        guard case .measured(let rows) = await readStoredDownloads(userId: userId) else { return [] }
        return rows
    }

    /// Every byte this account is holding on the device, finished or not.
    ///
    /// Coupled to ``storedDownloads(userId:)`` — see the note there. This sums
    /// EVERY record; that method lists only the records that own bytes; the
    /// storage screens read the inventory once and rely on those two facts
    /// agreeing. `DownloadStorageTotalTests` pins the identity.
    public func totalUsedBytes(userId: String) async -> Int64 {
        guard case .measured(let inventory) = await readVerifiedInventory(userId: userId) else { return 0 }
        return inventory.reduce(0) { $0 + $1.totalBytes }
    }

    public func isDownloaded(bookId: String, userId: String) async -> Bool {
        await downloadAvailability(bookId: bookId, userId: userId) == .downloaded
    }

    /// The filter ``storedDownloads(userId:)`` documents: a record that owns
    /// bytes, or a finished one.
    static func ownsBytes(_ download: VerifiedDownload) -> Bool {
        download.status == .downloaded || download.totalBytes > 0
    }

    /// Which chapters this book's download holds, or `nil` when there is no
    /// finished download to describe (CR2-…-02).
    public func downloadCoverage(bookId: String, userId: String) async -> DownloadChapterCoverage? {
        guard lifecycleState == .active else { return nil }
        let bg = BackgroundStore(modelContainer: container)
        guard let verified = try? await bg.reconcileDownload(bookId: bookId, userId: userId, fileStore: fileStore),
              verified.status == .downloaded else { return nil }
        let manifest = try? await bg.cachedManifest(bookId: bookId, userId: userId)
        return DownloadChapterCoverage(
            coveredChapterCount: verified.chapterTarget,
            bookChapterCount: manifest?.chapters.count,
            includesNarration: verified.audioSegmentCount > 0,
            narrationPending: verified.narrationPending
        )
    }

    /// The download owner's answer to the audio player's one question: could
    /// this account hold a download of the book? `unavailable` answers YES —
    /// the player then says it cannot tell, never "download it" about a book
    /// that may be on the device (unknown is not empty).
    public func couldHoldDownload(bookId: String, userId: String) async -> Bool {
        switch await downloadAvailability(bookId: bookId, userId: userId) {
        case .notDownloaded:
            return false
        case .unavailable, .queued, .inProgress, .interrupted, .failed, .downloaded:
            return true
        }
    }

    // MARK: - Segments that finished with no run alive (CL-023)

    /// Records the segments a background transfer stored after its run was
    /// gone, so the read that follows counts them and a resume skips them.
    func adoptLandedSegments(userId: String) async {
        let bg = BackgroundStore(modelContainer: container)
        do {
            try await bg.adoptLandedSegments(userId: userId, fileStore: fileStore)
        } catch {
            logger.error("Landed segments could not be recorded yet: \(error.localizedDescription)")
        }
    }

    // MARK: - Session activation

    /// What the account scope does when it becomes active: claim the system's
    /// background-session events for this account (CL-023), remember which
    /// book the audio player holds (eviction never takes it, CL-088), and
    /// enforce the storage limit (CL-087) — a limit lowered while this account
    /// was signed out, or never enforced by an older build, holds from here —
    /// and prune the stale browse cache (CL-136).
    public func activateForSession(
        userId: String,
        audioHeldBooks: @escaping @MainActor @Sendable () -> Set<String>
    ) async {
        guard lifecycleState == .active else { return }
        self.audioHeldBooks = audioHeldBooks
        isClaimingBackgroundEvents = true
        claimBackgroundEvents()
        await enforceStorageCap(userId: userId)
        await pruneStaleBrowseCache(userId: userId)
    }

    /// One bounded pass of ``BrowseCachePrune`` (CL-136), sparing the book the
    /// audio player holds. `nil` when the manager is not active or the store
    /// threw: nothing was measured, and nothing is claimed as removed.
    @discardableResult
    func pruneStaleBrowseCache(userId: String, now: Date = Date()) async -> BrowseCachePruneResult? {
        guard lifecycleState == .active else { return nil }
        let held = await audioHeldBooks?() ?? []
        let bg = BackgroundStore(modelContainer: container)
        do {
            return try await bg.pruneStaleBrowseCache(
                userId: userId,
                cachedBefore: now.addingTimeInterval(-BrowseCachePrune.timeToLive),
                sparing: held,
                limit: BrowseCachePrune.batchLimit
            )
        } catch {
            logger.error("Browse-cache prune failed: \(error.localizedDescription)")
            return nil
        }
    }

    func claimBackgroundEvents() {
        let session = segmentSession
        BackgroundURLSessionEvents.shared.register(identifier: backgroundSessionIdentifier) { completion in
            session.attachBackgroundEvents(completion)
        }
    }

    // MARK: - Storage accounting + eviction (CL-087, CL-088)

    /// The Settings limit changed: enforce it now, and say what it removed so
    /// the screen can name it.
    public func storageLimitDidChange(userId: String) async -> StorageCapOutcome {
        await enforceStorageCap(userId: userId)
    }

    /// Enforces the storage cap by evicting the downloads that COMPLETED
    /// earliest first (`completedAt` order — not least-recently-used: nothing
    /// records when a download was last read or played).
    ///
    /// Never evicted: a download with a run of its own, and the book the audio
    /// player holds. Deleting a download waits for that book's run to wind
    /// down, and this pass runs INSIDE the run whose completion triggered it:
    /// evicting a book that still owns a run would make one transfer wait on
    /// another — on itself, for the book that just finished — and neither would
    /// ever return. The rule is therefore structural rather than a special case
    /// for the current book. The held book would go silent mid-sentence.
    ///
    /// The book the user just downloaded is consequently not erased in the same
    /// breath it was reported complete; a later pass, once its run is gone, can
    /// evict it like any other. A cap smaller than what cannot be evicted leaves
    /// storage over the cap.
    @discardableResult
    public func enforceStorageCap(userId: String) async -> StorageCapOutcome {
        guard lifecycleState == .active else { return .unmeasured }
        guard let limitBytes = await MainActor.run(body: { preferences.downloadStorageLimitBytes })
        else { return .withinLimit }
        guard case .measured(let inventory) = await readVerifiedInventory(userId: userId) else {
            return .unmeasured
        }
        var remaining = inventory.reduce(Int64(0)) { $0 + $1.totalBytes }
        guard remaining > limitBytes else { return .withinLimit }
        let held = await audioHeldBooks?() ?? []
        let evictable = inventory
            .filter { $0.status == .downloaded && !hasRun(bookId: $0.bookId) && !held.contains($0.bookId) }
            .sorted { ($0.completedAt ?? .distantPast) < ($1.completedAt ?? .distantPast) }
        var evicted: [DownloadedBookInfo] = []
        for download in evictable {
            guard remaining > limitBytes else { break }
            do {
                try await deleteBookDownload(bookId: download.bookId, userId: userId)
            } catch {
                logger.error("Eviction of \(download.bookId) failed: \(error.localizedDescription)")
                continue
            }
            remaining -= download.totalBytes
            evicted.append(download.info)
            logger.info("Evicted \(download.bookId) (\(download.totalBytes) bytes) — cap enforcement")
        }
        return evicted.isEmpty ? .withinLimit : .evicted(evicted)
    }

    /// Free space on the volume holding this account's downloads, or `nil`
    /// when the system does not say.
    static func deviceCapacity(of fileStore: FileStore) -> Int64? {
        let values = try? fileStore.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}

// MARK: - Download errors

public enum DownloadError: LocalizedError, Sendable {
    case wifiRequired
    case inactive
    case incomplete
    /// The plan named audio with no source object, so nothing stored for it
    /// could be shown to be that chapter's. Refused rather than filed under a
    /// name that identifies nothing (see ``DownloadedSegmentIdentity``).
    case unidentifiableAudio
    /// The device cannot hold what this run planned to write, checked before
    /// any segment transferred (CL-087).
    case insufficientStorage(neededBytes: Int64, availableBytes: Int64)
    /// The server has not unlocked this chapter for this account yet.
    case notUnlocked

    public var errorDescription: String? {
        switch self {
        case .wifiRequired:
            return "Download over Wi-Fi required. Connect to Wi-Fi or disable the Wi-Fi-only setting."
        case .inactive:
            return "Downloads are unavailable for this session."
        case .incomplete:
            return "This book did not finish downloading. Tap to resume where it stopped."
        case .unidentifiableAudio:
            return "Some of this book's audio could not be identified, so it was not saved for offline use."
        case .insufficientStorage(let needed, let available):
            let formatter = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
            return "Not enough storage: this download needs \(formatter(needed)) and your device has "
                + "\(formatter(available)) free. Free up space or lower the download limit, then try again."
        case .notUnlocked:
            return "This chapter isn't unlocked yet."
        }
    }
}
