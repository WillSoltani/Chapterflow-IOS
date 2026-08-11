@preconcurrency import AVFoundation
import Foundation
import Networking

extension AudioPlayer {

    // MARK: - Expiry recovery
    //
    // Relocated here from `AudioPlayer.swift` (which is at its 600-line budget)
    // because it IS repository work: a failed item is answered by refetching the
    // plan through the same repository this file already owns, next to the
    // `isLikelyExpiry` classifier it depends on. Behaviour is unchanged.

    /// Called when an `AVPlayerItem` fails — checks for expiry and recovers.
    func handleItemFailure(_ item: AVPlayerItem) async {
        guard acceptsSessionWork, !isRecovering else { return }
        let error = item.error as NSError?

        // Detect likely presigned-URL expiry (HTTP 403 surfaces as a URL error).
        guard isLikelyExpiry(error) else {
            emit(.error(error?.localizedDescription ?? "Playback failed"))
            return
        }

        isRecovering = true
        emit(.recovering)

        let generation = lifecycleGeneration
        let savedTime = currentGlobalTime
        do {
            let freshPlan = try await remoteRepository.fetchPlan(
                bookId: currentBookId,
                chapterNumber: currentChapterNumber
            )
            guard generation == lifecycleGeneration, !Task.isCancelled else { return }
            plan = freshPlan
            // This plan came off the network, whatever the last one was. A
            // recovered chapter that still claimed "plays without a connection"
            // would be a promise the refetch just proved false.
            isCurrentChapterDownloaded = false
            let hints = freshPlan.segments.map { $0.durationSeconds ?? 60.0 }
            timeline = AudioTimeline(durations: hints)
            await rebuildQueue(from: 0, localOffset: 0)
            guard generation == lifecycleGeneration, acceptsSessionWork else { return }
            await seekInternal(to: savedTime)
            guard generation == lifecycleGeneration, acceptsSessionWork else { return }
            emit(.planLoaded(freshPlan, timeline, downloaded: isCurrentChapterDownloaded))
            // Recovery resumes only what was requested, and says so. The refetch
            // and rebuild above are SILENT: the model parks on `.recovering` and
            // stays parked until this announcement, so the network stretch is
            // never credited as listening — and a listener who was paused when
            // the asset expired is not resumed behind their back.
            if isPlaybackRequested {
                play()
            }
        } catch {
            if generation == lifecycleGeneration {
                emit(.error("Could not refresh audio: \(error.localizedDescription)"))
            }
        }
        if generation == lifecycleGeneration {
            isRecovering = false
        }
    }
    // `downloadChapter(bookId:chapterNumber:to:progress:)` used to live here and
    // has been removed. It had no caller in production (AGENTS §3), and it wrote
    // audio assets into storage owned by `DownloadManager` — the single owner
    // that enforces the storage cap, LRU eviction, the Wi-Fi-only policy and the
    // records the Settings storage figure is computed from. Files written around
    // that owner cannot be counted, evicted or deleted by it.
    //
    // Playback of what that owner downloaded is handled instead:
    // `loadChapter` prefers ``AudioRepository/downloadedPlan(bookId:chapterNumber:)``
    // over any fetch, and resolves each segment through
    // ``AudioRepository/localURL(for:in:)``, which reads `DownloadManager`'s own
    // `audio_<segmentId>` key.

    /// Posts one measured listening increment.
    ///
    /// The increment is taken BY VALUE, not as a bare duration, and that is the
    /// point: a ``ReadingSessionIncrement`` carries the instant the interval
    /// ended alongside its milliseconds, so the wire cannot silently lose the
    /// reading day it belongs to. The accrual keeps a refused interval banked
    /// for up to ``ReadingSessionContract/maxBankedMs`` (24 h) and re-offers the
    /// SAME interval verbatim, so a post first attempted at 23:58 and accepted
    /// at 00:05 would otherwise be credited to the wrong day — the deployed
    /// route buckets by `occurredAt`
    /// (`app/app/api/book/me/reading-sessions/route.ts:56-60`) and defaults to
    /// server now only when the key is absent. This mirrors
    /// `LiveReaderRepository.postReadingIncrement`, which passes the reading
    /// side's increment whole for the same reason.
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
        increment: ReadingSessionIncrement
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
                // Whole: wall-clock milliseconds already clamped to the deployed
                // 1…3_600_000 range by the accrual, plus the instant they ended.
                increment: increment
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
