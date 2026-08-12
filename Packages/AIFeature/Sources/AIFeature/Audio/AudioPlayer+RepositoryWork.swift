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

    /// Releases a recovery that a session boundary left suspended.
    ///
    /// The guard is released by a `defer` in ``handleItemFailure(error:)``, so
    /// no exit can strand it any more — but "eventually" is not the same as
    /// "now": a recovery that a boundary invalidated is still parked inside its
    /// refetch, and against a dead link that is tens of seconds during which the
    /// `!isRecovering` guard would discard every failure the resumed scope
    /// reports. A failed segment does not stop the segments queued behind it, so
    /// those discarded failures are a queue rolling on with nothing told to the
    /// model, the lock screen or the accrual.
    ///
    /// Releasing early is safe in both directions: the parked recovery is
    /// generation-invalidated and cannot touch this scope again, and its own
    /// `defer` releases only the token it took, so it cannot clear the guard of
    /// a recovery that starts after this one.
    func discardRecoveryStrandedByBoundary() {
        activeRecoveryToken = nil
        // Nothing may carry a stranded recovery's business into the resumed
        // scope, the listener's in-window seek included: the recovery that
        // recorded it is invalidated and will never restore it.
        seekRequestedDuringRecovery = nil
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

        // The guard is taken with a token and released from a `defer`, so EVERY
        // exit below clears it — the two guard returns, the catch, the happy
        // path — rather than the one line at the end that a generation check
        // used to skip. It has been stranded through two different doors (a
        // session boundary, and a cancelled task whose refetch succeeded), and
        // both of them left the `!isRecovering` guard above discarding every
        // later failure for the life of this actor. The token is what lets the
        // release be unconditional without stealing the guard from a recovery
        // that started after this one was abandoned.
        let token = beginRecovery()
        defer { endRecovery(token) }

        // `.recovering` is the same kind of claim as `.error`, and it is made the
        // same way: stop first, announce second. ``AudioPlayerModel`` answers it
        // by reporting not-playing, parking the accrual and telling the lock
        // screen the same — but the failed segment does NOT stop the segments
        // queued behind it, and the refetch below is a network round trip. This
        // used to emit and then block on that fetch having touched neither
        // `AVQueuePlayer` nor the playback state: `isLikelyExpiry` accepts any
        // `NSURLErrorDomain` error, so a dropped connection on segment 3 left
        // segment 4 audible for the whole refetch — tens of seconds against a
        // dead link — while the app showed "Reconnecting…" with a play glyph,
        // the lock screen reported rate 0, and every second of that real
        // listening was dropped because the accrual parked at the failure.
        //
        // ``AudioPlayer/suspendTransport()``, not `pause()`: this stop is THIS
        // recovery's, not the listener's, so it clears the transport request and
        // announces it while leaving `playbackIntent` exactly as the listener
        // left it. The window then opens with the listener's standing
        // instruction intact and every later `play()`/`pause()` writing straight
        // into it — no snapshot to go stale, and nothing said in the window to
        // lose.
        suspendTransport()
        emit(.recovering)

        let generation = lifecycleGeneration
        let savedTime = currentGlobalTime
        do {
            let freshPlan = try await remoteRepository.fetchPlan(
                bookId: currentBookId,
                chapterNumber: currentChapterNumber
            )
            // Abandoned: a newer plan load cancelled this task (`applyPlan`
            // restarts the observer group this recovery is a child of), or a
            // session boundary invalidated the scope. Nothing is reconciled here
            // on purpose, and the reason is ownership rather than a claim about
            // the transport: the transport may well be RUNNING at this exit — a
            // `play()` in the window starts the queue, and the load that
            // cancelled this recovery starts the chapter it loaded — and it is
            // the scope that abandoned this one that owns it. Reconciling to an
            // intent this recovery is no longer answering for would stop a
            // chapter it does not own. What this exit does guarantee is that the
            // stop it made was ANNOUNCED when it was made, so nothing is left
            // believing in playback this recovery silently ended. The `defer`
            // above still releases the guard, so the next failure is answered.
            guard generation == lifecycleGeneration, !Task.isCancelled else { return }
            plan = freshPlan
            let hints = freshPlan.segments.map { $0.durationSeconds ?? 60.0 }
            timeline = AudioTimeline(durations: hints)
            // Stops and announces again if a play landed inside the window: the
            // queue still holds the expired plan's items, so such a play really
            // is audible, and these are the items being thrown away.
            await rebuildQueue(from: 0, localOffset: 0)
            guard generation == lifecycleGeneration, acceptsSessionWork else { return }
            // The listener's own seek wins over the snapshot, on the same rule
            // as their play or pause: the window is invisible to them, so the
            // LAST instruction is the one answered. Without it a skip made while
            // "Reconnecting…" was up was silently reverted here — the position
            // label moved, and tens of seconds later the chapter resumed exactly
            // where it had been, with nothing anywhere saying the instruction had
            // been dropped.
            await seekInternal(to: seekRequestedDuringRecovery ?? savedTime)
            guard generation == lifecycleGeneration, acceptsSessionWork else { return }
            emit(.planLoaded(freshPlan, timeline))
            // The window closes here, and the transport is brought back to what
            // the listener actually wants — which is the value they last set,
            // not a copy of it taken before this recovery stopped the player.
            // The refetch, the rebuild and the seek are all silent: the model
            // parks on `.recovering` and stays parked until this line, so the
            // network stretch is never credited as listening.
            //
            // Both directions matter. A listener who tapped play while
            // "Reconnecting…" was up gets audio rather than a stopped player
            // under a UI claiming playback (a heartbeat billing invented minutes
            // to a route that adds every millisecond it is handed); a listener
            // who tapped pause, or who was already paused when the asset
            // expired, is not resumed behind their back.
            reconcileTransportToIntent()
        } catch {
            // ABANDONED, exactly as on the success path above — and the guard is
            // symmetric with it for the same reason: cancellation of this
            // recovery is not a failure of the chapter, it is another load
            // taking ownership. `loadChapter` never bumps `lifecycleGeneration`,
            // so the generation alone cannot tell the two apart; `applyPlan`
            // restarts `startNotificationObservers()`, which cancels the group
            // this recovery is a child of, and on the live path the cancelled
            // fetch THROWS (`APIClient` normalises both `CancellationError` and
            // `URLError.cancelled` into `CancellationError`).
            //
            // Without `!Task.isCancelled` the listener who picks another chapter
            // while "Reconnecting…" is up loses it: the new plan lands, the model
            // calls `play()` and the new chapter starts, and then this catch —
            // for a chapter nobody is playing any more — clears the freshly
            // formed intent, stops the `AVQueuePlayer` and ends the session with
            // `.error`, leaving a healthy loaded chapter under "Audio
            // unavailable" with no transport at all (the failure bar offers
            // dismiss once `!isPlaying`). The `defer` above still releases the
            // guard, so the next failure is answered.
            guard generation == lifecycleGeneration, !Task.isCancelled else { return }
            // `pause()` rather than `suspendTransport()`, because this is
            // terminal: the session is over, and an intent left standing
            // would be an instruction with nothing left to carry it out.
            //
            // It is NOT made redundant by the stop that opened the recovery:
            // this actor suspended across the refetch, and `play()` is
            // reachable during that window — `AudioPlayerModel.togglePlayPause`
            // and the lock-screen play target call it with no phase guard, as
            // does an interruption that ends with `.shouldResume`. The queue
            // still holds the items the expired plan built, so such a play
            // really restarts audio. The refetch then failed, so nothing will
            // rebuild the queue, and announcing a terminal failure over a
            // running `AVQueuePlayer` would leave audio playing with no
            // transport anywhere in the app to stop it.
            pause()
            emit(.error("Could not refresh audio: \(error.localizedDescription)"))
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
