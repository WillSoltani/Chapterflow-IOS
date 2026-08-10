import Foundation

extension AudioPlayer {
    /// Downloads all segments of the current plan to `directory` for offline playback.
    /// Re-fetches a fresh plan first to refresh the presigned URLs.
    public func downloadChapter(
        bookId: String,
        chapterNumber: Int,
        to directory: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        guard acceptsRemoteWork() else { throw CancellationError() }
        let generation = remoteGeneration
        let freshPlan = try await remoteRepository.fetchPlan(
            bookId: bookId,
            chapterNumber: chapterNumber
        )
        try Task.checkCancellation()
        guard acceptsRemoteWork(generation) else { throw CancellationError() }
        let total = Double(freshPlan.segments.count)
        for (index, segment) in freshPlan.segments.enumerated() {
            try Task.checkCancellation()
            guard acceptsRemoteWork(generation) else { throw CancellationError() }
            _ = try await remoteRepository.downloadSegment(
                remoteURL: segment.url,
                segmentId: segment.segmentId,
                to: directory
            )
            guard acceptsRemoteWork(generation) else { throw CancellationError() }
            progress?(Double(index + 1) / total)
        }
    }

    /// Posts one measured listening increment.
    ///
    /// - Returns: `true` when the increment must be RETIRED — either the server
    ///   accepted it, or it was cancelled in flight and may already have been
    ///   applied. The deployed route performs an unconditional
    ///   `ADD totalActiveMs :delta`
    ///   (`app/app/api/book/_lib/book-metrics-repo.ts:111`) and reads no
    ///   `Idempotency-Key`, so a `false` result must leave the increment banked
    ///   for a verbatim retry rather than being counted as sent — and a `true`
    ///   result must release it exactly once.
    public func postListeningSession(
        event: String,
        sessionId: String?,
        listeningSeconds: Double?
    ) async -> Bool {
        guard acceptsRemoteWork(), let context = remoteListeningContext else { return false }
        // Nothing has gone on the wire yet, so this increment is provably
        // unrecorded: hand it back rather than treating it as possibly recorded.
        guard !Task.isCancelled else { return false }
        do {
            try await remoteRepository.postAudioSessionEvent(
                event: event,
                bookId: context.bookId,
                chapterNumber: context.chapterNumber,
                sessionId: sessionId,
                listeningSeconds: listeningSeconds
            )
            return true
        } catch is CancellationError {
            // **Cancellation is not rejection.** `AudioPlayerModel` cancels these
            // tasks at every session boundary (`pauseForSessionBoundary()`), and a
            // cancelled sign-out resumes on the SAME accrual. `APIClient`
            // normalises a cancelled transport into `CancellationError`, and the
            // server may already have committed the request — the route reads no
            // idempotency key, so re-offering the interval would credit the same
            // minutes twice on the daily total the listener is shown.
            //
            // Answering "retire it" is the same trade `LiveReaderRepository`
            // makes for reading time: losing the tail of one window is a smaller
            // lie than inflating the number. The residual hole — a response lost
            // AFTER the server committed it — needs server-side dedupe and is an
            // OPEN backend drift in the ledger (reading-sessions.post, dimension
            // idempotency).
            return true
        } catch let error as URLError where error.code == .cancelled {
            // Defensive: a client that does not normalise cancellation.
            return true
        } catch {
            return false
        }
    }

    /// Heuristic: is this error likely a presigned URL expiry (HTTP 403)?
    func isLikelyExpiry(_ error: NSError?) -> Bool {
        guard let error else { return false }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSURLErrorDomain {
            return true
        }
        return false
    }
}
