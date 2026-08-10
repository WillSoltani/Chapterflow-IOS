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
    public func storedDownloads(userId: String) async -> [DownloadedBookInfo] {
        guard lifecycleState == .active else { return [] }
        return await verifiedInventory(userId: userId)
            .filter { $0.status == .downloaded || $0.totalBytes > 0 }
            .map(\.info)
    }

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
