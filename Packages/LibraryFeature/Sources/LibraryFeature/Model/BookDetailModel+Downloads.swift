import Foundation
import Models

// MARK: - Offline download actions

/// Extracted from ``BookDetailModel`` to keep that file inside the 600-line
/// budget.
///
/// The manager is the single owner of download truth; this screen only mirrors
/// what it reports. Nothing here decides that a book is available offline.
@MainActor
extension BookDetailModel {

    // MARK: - Download actions

    /// Re-reads the verified download state and updates `downloadState`.
    public func refreshDownloadState() async {
        guard let manager = downloadManager, let accountID else { return }
        let availability = await manager.downloadAvailability(bookId: bookId, userId: accountID)
        downloadState = DownloadButtonState(availability)
    }

    /// Begins, resumes, or re-joins a download, updating `downloadState` as
    /// events arrive.
    ///
    /// The manager is single-flight per book, so a repeated tap attaches to the
    /// transfer already running rather than restarting it.
    public func startDownload() {
        guard hasAuthoritativeStartedState,
              let manager = downloadManager,
              let accountID else { return }
        let bid = bookId
        let uid = accountID
        downloadObserver.start { [weak self] in
            guard let self else { return }
            let stream = await manager.downloadBook(bookId: bid, userId: uid)
            for await progress in stream {
                if Task.isCancelled { break }
                self.downloadState = DownloadButtonState(progress)
            }
            // The stream ends when the run ends, when this screen stops
            // observing, or when the session is torn down. Only the durable
            // record can say which, so re-read it instead of guessing.
            guard !Task.isCancelled else { return }
            await self.refreshDownloadState()
        }
    }

    /// Stops the transfer at the user's explicit request. Whatever is already on
    /// the device stays there, so the row settles as resumable, not as a loss.
    public func cancelDownload() {
        downloadObserver.cancel()
        guard let manager = downloadManager, let accountID else { return }
        let bid = bookId
        Task { [weak self] in
            await manager.cancelDownload(bookId: bid, userId: accountID)
            await self?.refreshDownloadState()
        }
    }

    /// Deletes the stored download. The row only claims "removed" once the
    /// manager has confirmed what is actually left on the device.
    public func deleteDownload() {
        downloadObserver.cancel()
        guard let manager = downloadManager, let accountID else { return }
        let bid = bookId
        Task { [weak self] in
            try? await manager.deleteBookDownload(bookId: bid, userId: accountID)
            await self?.refreshDownloadState()
        }
    }
}

// MARK: - Mapping verified state onto the control

extension DownloadButtonState {

    init(_ availability: DownloadAvailability) {
        switch availability {
        case .notDownloaded:
            self = .notDownloaded
        case .queued:
            self = .queued
        case .inProgress(let fraction):
            self = .inProgress(fraction: fraction)
        case .interrupted(let fraction):
            self = .paused(fraction: fraction)
        case .failed(let message, _):
            self = .failed(message)
        case .downloaded:
            self = .downloaded
        }
    }

    init(_ progress: DownloadProgress) {
        switch progress.phase {
        case .queued:
            self = .queued
        case .fetchingManifest, .downloadingChapters, .downloadingAudio:
            self = .inProgress(fraction: progress.fractionCompleted)
        case .complete:
            self = .downloaded
        case .failed(let message):
            self = .failed(message)
        }
    }
}
