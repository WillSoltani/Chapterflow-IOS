import Foundation

/// Metadata about a book this account is holding bytes for.
public struct DownloadedBookInfo: Sendable, Identifiable, Equatable {
    public let id: String           // bookId
    public let bookId: String
    public let title: String
    public let totalBytes: Int64
    public let downloadedAt: Date?
    /// Whether the whole book is on the device and readable offline.
    ///
    /// A partial or failed transfer still owns storage, so a screen that counts
    /// its bytes must be able to list it — while saying plainly that it is not
    /// available offline.
    public let isComplete: Bool
    /// For a complete download, how many of the book's chapters it holds — the
    /// ones the server had unlocked when it ran. `nil` when not complete, or
    /// from a provider that does not measure it.
    public let coveredChapterCount: Int?
    /// For a complete download, whether narration was stored with the text.
    /// `nil` when not complete, or from a provider that does not measure it.
    public let includesNarration: Bool?

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }

    public init(
        bookId: String,
        title: String,
        totalBytes: Int64,
        downloadedAt: Date?,
        isComplete: Bool = true,
        coveredChapterCount: Int? = nil,
        includesNarration: Bool? = nil
    ) {
        self.id = bookId
        self.bookId = bookId
        self.title = title
        self.totalBytes = totalBytes
        self.downloadedAt = downloadedAt
        self.isComplete = isComplete
        self.coveredChapterCount = coveredChapterCount
        self.includesNarration = includesNarration
    }
}

/// One read of the inventory a storage screen lists: what was measured, or
/// the fact that it could not be read (CL-089).
///
/// `unavailable` is a paused or ended manager, or a store that threw. A screen
/// renders it as "couldn't read your downloads", never as an empty list or
/// "0 bytes" — unknown is not empty. The measured rows are the SAME rows
/// ``DownloadInfoProviding/storedDownloads(userId:)`` lists, so their sum is
/// the total (budget P-3: one inventory pass per screen load).
public enum DownloadInventoryReading: Sendable, Equatable {
    case measured([DownloadedBookInfo])
    case unavailable
}

/// What a storage-cap pass did, so a screen can name what it removed (CL-088).
///
/// Declared here, beside the protocol, so the Settings screens — which hold an
/// `any DownloadInfoProviding`, never the download manager — can ask for the
/// limit to be enforced and read the answer (CL-087).
public enum StorageCapOutcome: Sendable, Equatable {
    /// Nothing needed removing, or no limit is set.
    case withinLimit
    /// These downloads were removed, oldest-completed first.
    case evicted([DownloadedBookInfo])
    /// The inventory could not be read, so nothing was measured or removed.
    case unmeasured
}

/// Exposes read-only download inventory and deletion for UI/Settings layers
/// that don't need the full `DownloadManager` (no network dependency).
public protocol DownloadInfoProviding: AnyObject, Sendable {
    /// Returns info about all fully-downloaded books for `userId`.
    func downloadedBooks(userId: String) async -> [DownloadedBookInfo]
    /// Every book holding bytes for `userId`, including partial and failed
    /// transfers. This is what a storage screen lists, so that every byte
    /// ``totalUsedBytes(userId:)`` reports has a row the user can delete.
    func storedDownloads(userId: String) async -> [DownloadedBookInfo]
    /// Aggregated on-disk bytes for all downloads owned by `userId`.
    func totalUsedBytes(userId: String) async -> Int64
    /// Whether the given book is fully downloaded for `userId`.
    func isDownloaded(bookId: String, userId: String) async -> Bool
    /// Deletes the download for `bookId`, removing content from SwiftData and
    /// audio files from the FileStore.
    func deleteBookDownload(bookId: String, userId: String) async throws
    /// Deletes all downloads for `userId`.
    func deleteAllBookDownloads(userId: String) async throws
    /// ``storedDownloads(userId:)`` as a measurement: the rows, or
    /// `unavailable` when they could not be read. One inventory pass.
    func readStoredDownloads(userId: String) async -> DownloadInventoryReading
    /// The storage limit in preferences just changed: enforce it now and say
    /// what that removed (CL-087, CL-088).
    func storageLimitDidChange(userId: String) async -> StorageCapOutcome
}

public extension DownloadInfoProviding {
    /// For a provider with no failure mode of its own (an in-memory double),
    /// its answer is the measurement. `DownloadManager` implements this
    /// itself and answers `unavailable` when it cannot read.
    func readStoredDownloads(userId: String) async -> DownloadInventoryReading {
        .measured(await storedDownloads(userId: userId))
    }

    /// A provider that enforces no limit of its own measured nothing and
    /// removed nothing. `DownloadManager` implements this itself.
    func storageLimitDidChange(userId: String) async -> StorageCapOutcome {
        .unmeasured
    }
}
