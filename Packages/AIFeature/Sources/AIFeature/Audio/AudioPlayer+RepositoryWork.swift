@preconcurrency import AVFoundation
import Foundation
import Models
import Networking

extension AudioPlayer {

    // MARK: - Auto-advance
    //
    // Relocated from `AudioPlayer.swift` (which is at its 600-line budget) with
    // behaviour unchanged apart from the two fixes noted below. It belongs next
    // to the expiry recovery: both are things this actor does in reaction to an
    // `AVPlayerItem` notification, and both re-enter the repository.

    /// Prefetches the next chapter's plan so auto-advance is seamless.
    /// Called by ``AudioPlayerModel`` after the current chapter loads successfully.
    public func prefetchNextChapter() async {
        guard acceptsSessionWork, let plan else { return }
        let generation = lifecycleGeneration
        let next = plan.chapterNumber + 1
        do {
            let fetchedPlan = try await remoteRepository.fetchPlan(
                bookId: plan.bookId,
                chapterNumber: next
            )
            guard generation == lifecycleGeneration, !Task.isCancelled else { return }
            nextChapterPlan = fetchedPlan
        } catch {
            if generation == lifecycleGeneration {
                nextChapterPlan = nil
            }
        }
    }

    func handleChapterEnd() async {
        guard acceptsSessionWork, !chapterEndReported else { return }
        let generation = lifecycleGeneration
        chapterEndReported = true
        sleepTimerTask?.cancel()
        emit(.chapterEnded(bookId: currentBookId, chapterNumber: currentChapterNumber))

        // "End of chapter" is a stop, and it is checked BEFORE the advance.
        // The option used to be recorded nowhere, so the boundary advanced
        // anyway: the listener's chosen stop never happened, and once the
        // advance began announcing playback (below) the lock screen reported a
        // chapter they had asked the app not to start.
        guard sleepTimerOption != .endOfChapter else {
            pause()
            return
        }

        // Auto-advance if next plan is ready.
        if let next = nextChapterPlan {
            plan = next
            currentChapterNumber = next.chapterNumber
            chapterEndReported = false
            let hints = next.segments.map { $0.durationSeconds ?? 60.0 }
            timeline = AudioTimeline(durations: hints)
            await rebuildQueue(from: 0, localOffset: 0)
            guard generation == lifecycleGeneration, acceptsSessionWork else { return }
            emit(.planLoaded(next, timeline))
            // `play()`, not `player.play()`. Starting the next chapter is a
            // playback intent this actor formed on its own, and the actor is the
            // sole authority for that intent: driving `AVQueuePlayer` directly
            // emitted no `.playingChanged(true)`, so the model kept a PARKED
            // accrual and a paused lock screen while audio played — every
            // auto-advanced chapter credited zero listening.
            play()
            // Schedule next-next prefetch so the chain continues.
            Task { await self.prefetchNextChapter() }
        } else {
            pause()
        }
    }

    // MARK: - Expiry recovery
    //
    // Relocated here from `AudioPlayer.swift` (which is at its 600-line budget)
    // because it IS repository work: a failed item is answered by refetching the
    // plan through the same repository this file already owns, next to the
    // `isLikelyExpiry` classifier it depends on. Behaviour is unchanged.

    /// Releases a recovery that a session boundary stranded.
    ///
    /// `pauseForSessionBoundary()` bumps `lifecycleGeneration`, so a recovery
    /// that was awaiting its refetch returns at its first generation guard — and
    /// the `isRecovering = false` at the end of that function is generation-
    /// guarded too, so it never runs. Left set, the `!isRecovering` guard at the
    /// top of ``handleItemFailure(error:)`` DISCARDS every later failure for the
    /// life of this scope: no refetch, and no `.error` either. A failed segment
    /// does not stop the segments queued behind it, so that is a queue rolling on
    /// with nothing told to the model, the lock screen or the accrual — the same
    /// unannounced playback the rest of this file exists to prevent, made
    /// permanent by a sign-out the listener dismissed.
    ///
    /// Clearing here is safe for the same reason it is needed: the stranded
    /// recovery is generation-invalidated and cannot touch this scope again.
    func discardRecoveryStrandedByBoundary() {
        isRecovering = false
        recoveryIntentOverride = nil
    }

    /// Called when an `AVPlayerItem` fails — checks for expiry and recovers.
    ///
    /// Only the item's `error` decides anything here, so the work is done by
    /// ``handleItemFailure(error:)``: the classification and both answers are
    /// then reachable from a test, which an `AVPlayerItem` (not `Sendable`, and
    /// with no way to be put into `.failed` on demand) is not.
    func handleItemFailure(_ item: AVPlayerItem) async {
        await handleItemFailure(error: item.error as NSError?)
    }

    /// Answers a failed item: recover from a likely expiry, or stop.
    ///
    /// Stopping means STOPPING. A terminal `.error` is a claim about the
    /// transport — ``AudioPlayerModel`` answers it by reporting not-playing,
    /// parking the accrual, posting what was heard and killing the reporting
    /// loop — and this actor is the only thing that can make that claim true.
    /// It used to emit `.error` and return, touching neither `AVQueuePlayer`
    /// nor `isPlaybackRequested`: a failed segment leaves the QUEUE alive, so
    /// the player rolled on into the next one while the app showed a stopped
    /// player, the lock screen disagreed, the minutes stopped being counted,
    /// and the transport the listener would have used to stop it was gone.
    /// ``AudioPlayer/pause()`` is what makes the announcement honest, and it is
    /// made BEFORE the announcement so nothing observes the lie in between.
    func handleItemFailure(error: NSError?) async {
        guard acceptsSessionWork, !isRecovering else { return }

        // Detect likely presigned-URL expiry (HTTP 403 surfaces as a URL error).
        guard isLikelyExpiry(error) else {
            pause()
            emit(.error(error?.localizedDescription ?? "Playback failed"))
            return
        }

        // `.recovering` is the same kind of claim as `.error`, and it is made the
        // same way: stop first, announce second. ``AudioPlayerModel`` answers it
        // by reporting not-playing, parking the accrual and telling the lock
        // screen the same — but the failed segment does NOT stop the segments
        // queued behind it, and the refetch below is a network round trip. This
        // used to emit and then block on that fetch having touched neither
        // `AVQueuePlayer` nor `isPlaybackRequested`: `isLikelyExpiry` accepts any
        // `NSURLErrorDomain` error, so a dropped connection on segment 3 left
        // segment 4 audible for the whole refetch — tens of seconds against a
        // dead link — while the app showed "Reconnecting…" with a play glyph,
        // the lock screen reported rate 0, and every second of that real
        // listening was dropped because the accrual parked at the failure.
        //
        // The intent is captured BEFORE `pause()` clears it, because the resume
        // below has to restore what the listener asked for, not what this
        // recovery just did to it. It is only the STARTING intent, though: the
        // actor suspends across the refetch and `recoveryIntentOverride` records
        // anything the listener asks for in that window (see `AudioPlayer/play()`).
        let wasRequested = isPlaybackRequested
        isRecovering = true
        pause()
        // Cleared AFTER that pause, and the order is the whole point: the pause
        // is THIS recovery's, not the listener's, and `pause()` records an
        // override while `isRecovering` holds. Clearing first would let the
        // recovery's own stop masquerade as an instruction and leave every
        // recovered chapter silent — which is what the existing
        // `recoveryStopsThePlayerBeforeItAnnouncesRecovery` caught. The window
        // opens with nothing said in it.
        recoveryIntentOverride = nil
        emit(.recovering)

        let generation = lifecycleGeneration
        let savedTime = currentGlobalTime
        do {
            let freshPlan = try await remoteRepository.fetchPlan(
                bookId: currentBookId,
                chapterNumber: currentChapterNumber
            )
            guard generation == lifecycleGeneration, !Task.isCancelled else { return }
            // A play that landed inside the window is really playing — the queue
            // still holds the expired plan's items — and `rebuildQueue` below
            // throws those items away with a RAW `player.pause()` that announces
            // nothing. Stopping it here, through `pause()`, is what keeps the
            // announcement and the transport in step across the rebuild.
            //
            // The override is carried across that pause because it is THIS
            // recovery's pause, not the listener's: letting it record would turn
            // the listener's play into a stop and resume nothing.
            let carriedIntent = recoveryIntentOverride
            if isPlaybackRequested { pause() }
            recoveryIntentOverride = carriedIntent
            plan = freshPlan
            let hints = freshPlan.segments.map { $0.durationSeconds ?? 60.0 }
            timeline = AudioTimeline(durations: hints)
            await rebuildQueue(from: 0, localOffset: 0)
            guard generation == lifecycleGeneration, acceptsSessionWork else { return }
            await seekInternal(to: savedTime)
            guard generation == lifecycleGeneration, acceptsSessionWork else { return }
            emit(.planLoaded(freshPlan, timeline))
            // Recovery resumes only what was requested, and says so. The refetch
            // and rebuild above are SILENT: the model parks on `.recovering` and
            // stays parked until this announcement, so the network stretch is
            // never credited as listening — and a listener who was paused when
            // the asset expired is not resumed behind their back.
            //
            // The gate is the intent that is true when the recovery FINISHES,
            // not only the one it started with. Reading `isPlaybackRequested`
            // here would read the value this recovery's own `pause()` cleared,
            // so every recovery of a playing chapter would end in silence; the
            // captured value ALONE drops every instruction given during the
            // window, which is a long one by construction — the refetch, the
            // rebuild and the seek all suspend this actor, and both transports
            // (mini-player and lock screen) stay live throughout. So it is the
            // override when the listener gave one, the captured intent when they
            // did not. Resolved here, at the last suspension-free instant.
            //
            // There is no `else`, and that is not an oversight: reconciliation
            // happens ABOVE, before the rebuild, and nothing between there and
            // here can put the intent back out of step with the transport. Every
            // later `play()`/`pause()` — the two things that can — records an
            // override, and this line reads it. So "not resumed" is reached only
            // with `isPlaybackRequested` already false over a stopped player,
            // which is the agreement this path owes: an intent left set over a
            // player that is not running is this same defect in the direction
            // that bills invented minutes.
            let shouldResume = recoveryIntentOverride ?? wasRequested
            if shouldResume {
                play()
            }
        } catch {
            if generation == lifecycleGeneration {
                // The same rule as the terminal branch above, and it is NOT made
                // redundant by the `pause()` that opened the recovery: this actor
                // suspended across the refetch, and `play()` is reachable during
                // that window — `AudioPlayerModel.togglePlayPause` and the
                // lock-screen play target call it with no phase guard, as does an
                // interruption that ends with `.shouldResume`. The queue still
                // holds the items the expired plan built, so such a play really
                // restarts audio. The refetch then failed, so nothing will
                // rebuild the queue, and announcing a terminal failure over a
                // running `AVQueuePlayer` would leave audio playing with no
                // transport anywhere in the app to stop it.
                pause()
                emit(.error("Could not refresh audio: \(error.localizedDescription)"))
            }
        }
        if generation == lifecycleGeneration {
            isRecovering = false
            // Nothing outside a recovery window may read this, and a value left
            // behind would be answered by the NEXT recovery as if the listener
            // had spoken during it.
            recoveryIntentOverride = nil
        }
    }
    // `downloadChapter(bookId:chapterNumber:to:progress:)` used to live here and
    // has been removed, together with the `AudioRepository.downloadSegment` it
    // was the only caller of. It had no caller in production (AGENTS §3), and it
    // wrote audio assets into storage owned by `DownloadManager` — the single
    // owner that enforces the storage cap, LRU eviction, the Wi-Fi-only policy
    // and the records the Settings storage figure is computed from. Files
    // written around that owner cannot be counted, evicted or deleted by it.
    //
    // Playing what that owner downloaded is a real gap and is NOT closed here:
    // it is routed in the drift ledger (audio-plan.get, dimension
    // offline_playback), because the plan metadata a downloaded chapter needs to
    // start offline has to be owned, sized and reclaimed by `DownloadManager` /
    // `DownloadInventory` like every other downloaded byte.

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
