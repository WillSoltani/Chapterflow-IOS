import Foundation
import Persistence

// MARK: - What this account holds on the device
//
// The read-only half of `DownloadInfoProviding`, extracted from
// ``DownloadManager`` to keep that file inside the 600-line budget. Every
// answer here is re-derived from the verified inventory, so nothing reported
// to a screen can outlive the bytes behind it.

extension DownloadManager {

    /// Books that are fully downloaded and can be read offline right now.
    public func downloadedBooks(userId: String) async -> [DownloadedBookInfo] {
        guard lifecycleState == .active else { return [] }
        return await verifiedInventory(userId: userId)
            .filter { $0.status == .downloaded }
            .map(\.info)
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
        guard lifecycleState == .active else { return [] }
        return await verifiedInventory(userId: userId)
            .filter { $0.status == .downloaded || $0.totalBytes > 0 }
            .map(\.info)
    }

    /// Every byte this account is holding on the device, finished or not.
    ///
    /// Coupled to ``storedDownloads(userId:)`` — see the note there. This sums
    /// EVERY record; that method lists only the records that own bytes; the
    /// storage screens read the inventory once and rely on those two facts
    /// agreeing. `DownloadStorageTotalTests` pins the identity.
    public func totalUsedBytes(userId: String) async -> Int64 {
        guard lifecycleState == .active else { return 0 }
        return await verifiedInventory(userId: userId).reduce(0) { $0 + $1.totalBytes }
    }

    public func isDownloaded(bookId: String, userId: String) async -> Bool {
        await downloadAvailability(bookId: bookId, userId: userId) == .downloaded
    }

    func verifiedInventory(userId: String) async -> [VerifiedDownload] {
        let bg = BackgroundStore(modelContainer: container)
        return (try? await bg.reconcileDownloads(userId: userId, fileStore: fileStore)) ?? []
    }
}
