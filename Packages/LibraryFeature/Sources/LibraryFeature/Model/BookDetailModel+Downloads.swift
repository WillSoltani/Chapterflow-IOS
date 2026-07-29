import Foundation
import Models

// MARK: - Offline download actions

/// Extracted from ``BookDetailModel`` to keep that file inside the 600-line
/// budget; behaviour is unchanged.
@MainActor
extension BookDetailModel {

    // MARK: - Download actions

    /// Checks the stored download state and updates `downloadState`.
    public func refreshDownloadState() async {
        guard let manager = downloadManager, let accountID else { return }
        let isOffline = await manager.isDownloaded(bookId: bookId, userId: accountID)
        downloadState = isOffline ? .downloaded : .notDownloaded
    }

    /// Begins or resumes a download, updating `downloadState` as events arrive.
    public func startDownload() {
        guard hasAuthoritativeStartedState,
              let manager = downloadManager,
              let accountID else { return }
        downloadTask?.cancel()
        let bid = bookId
        let uid = accountID
        downloadTask = Task { [weak self] in
            guard let self else { return }
            let stream = await manager.downloadBook(bookId: bid, userId: uid)
            for await progress in stream {
                guard !Task.isCancelled else { break }
                switch progress.phase {
                case .fetchingManifest, .downloadingChapters, .downloadingAudio:
                    self.downloadState = .inProgress(fraction: progress.fractionCompleted)
                case .complete:
                    self.downloadState = .downloaded
                case .failed(let msg):
                    self.downloadState = .failed(msg)
                }
            }
        }
    }

    /// Cancels an in-progress download.
    public func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        downloadState = .notDownloaded
        guard let manager = downloadManager, let accountID else { return }
        Task { await manager.cancelDownload(bookId: bookId, userId: accountID) }
    }

    /// Deletes the stored download.
    public func deleteDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        downloadState = .notDownloaded
        guard let manager = downloadManager, let accountID else { return }
        Task {
            try? await manager.deleteBookDownload(bookId: bookId, userId: accountID)
        }
    }
}
