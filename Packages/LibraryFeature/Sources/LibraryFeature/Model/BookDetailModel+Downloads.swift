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
        await refreshDownloadState(observedFailure: nil)
    }

    /// Re-reads verified state, keeping a failure this screen watched happen
    /// when the durable record has nothing to say about it.
    ///
    /// A run can fail with nothing durable behind it. A tap that lands on a
    /// torn-down session is refused before any record is opened, and a run whose
    /// failure write does not land leaves none either; in both cases the manager
    /// has nothing to say afterwards and re-reading would demote the reason to
    /// "not downloaded" on the same run loop that produced it — the tap then
    /// reads as having silently done nothing. An absent record does not
    /// contradict an observed failure, and neither does a manager that could
    /// not be read, so the observed one stands; any record that IS there
    /// outranks it.
    ///
    /// Until the read answers, a screen showing "not downloaded" — the
    /// unconfirmed default — shows `checking` instead, so it never offers a
    /// download it has not ruled out (CL-089). A state this screen already
    /// measured stays until the new answer replaces it.
    func refreshDownloadState(observedFailure: String?) async {
        guard let manager = downloadManager, let accountID else { return }
        if downloadState == .notDownloaded { downloadState = .checking }
        let availability = await manager.downloadAvailability(bookId: bookId, userId: accountID)
        var verified = DownloadButtonState(availability)
        // "Downloaded" states which chapters it covers when it is not the
        // whole book (CR2-…-02), and otherwise whether some narration is still
        // to come (V8-03). A partial-chapter download keeps its own state.
        if verified == .downloaded,
           let coverage = await manager.downloadCoverage(bookId: bookId, userId: accountID) {
            if let total = coverage.bookChapterCount, !coverage.coversWholeBook {
                verified = .downloadedChapters(covered: coverage.coveredChapterCount, total: total)
            } else if coverage.narrationPending {
                verified = .downloadedNarrationPending
            }
        }
        if verified == .notDownloaded || verified == .unavailable, let observedFailure {
            downloadState = .failed(observedFailure)
        } else {
            downloadState = verified
        }
        await followRunningDownload(manager: manager)
    }

    /// A screen re-entered while a transfer is running follows that run, so the
    /// row keeps moving instead of freezing at the fraction it read once.
    ///
    /// Joining never starts work: with nothing in flight there is nothing to
    /// follow, so a re-appearance can never become a download the user did not
    /// ask for. A model that already owns a LIVE observer keeps it — an
    /// observer that has already ended is not one, and treating the slot it
    /// still occupies as "already following" is exactly how a row ends up
    /// frozen at the fraction it read once.
    private func followRunningDownload(manager: DownloadManager) async {
        switch downloadState {
        case .queued, .inProgress:
            break
        case .notDownloaded, .paused, .downloaded, .downloadedChapters, .downloadedNarrationPending, .failed,
             .checking, .unavailable:
            return
        }
        guard !downloadObserver.isLive,
              let stream = await manager.observeDownload(bookId: bookId) else { return }
        downloadObserver.start { [weak self] in
            var observedFailure: String?
            for await progress in stream {
                guard let self, !Task.isCancelled else { break }
                let state = DownloadButtonState(progress)
                if case .failed(let message) = state { observedFailure = message }
                self.downloadState = state
            }
            guard let self, !Task.isCancelled else { return }
            await self.refreshDownloadState(observedFailure: observedFailure)
        }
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
            var observedFailure: String?
            for await progress in stream {
                if Task.isCancelled { break }
                let state = DownloadButtonState(progress)
                if case .failed(let message) = state { observedFailure = message }
                self.downloadState = state
            }
            // The stream ends when the run ends, when this screen stops
            // observing, or when the session is torn down. Only the durable
            // record can say which, so re-read it instead of guessing — but a
            // failure this screen actually watched is not erased by a record
            // that does not exist.
            guard !Task.isCancelled else { return }
            await self.refreshDownloadState(observedFailure: observedFailure)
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
        case .unavailable:
            self = .unavailable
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
