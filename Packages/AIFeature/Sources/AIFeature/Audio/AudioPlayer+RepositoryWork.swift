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

    // `prefetchNextChapter()` lives in `AudioPlayer+BillableFetch.swift`,
    // gated on real listening and capped (CL-083).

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
            endPlaybackWithNothingQueued()
            return
        }

        // Auto-advance if next plan is ready.
        if let next = nextChapterPlan {
            plan = next
            currentChapterNumber = next.chapterNumber
            // The hints belong to the plan being queued, so they move with it —
            // and a streamed next chapter clears the finished chapter's, rather
            // than inheriting hints for files it does not have.
            offlineMediaTypes = nextChapterMediaTypes
            chapterEndReported = false
            let hints = next.segments.map { $0.durationSeconds ?? 60.0 }
            timeline = AudioTimeline(durations: hints)
            currentGlobalTime = 0 // the finished chapter's end must not earn the next prefetch (CL-083)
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
            endPlaybackWithNothingQueued()
        }
    }

    // MARK: - Expiry recovery
    //
    // Relocated here from `AudioPlayer.swift` (which is at its 600-line budget)
    // because it IS repository work: a failed item is answered by refetching the
    // plan through the same repository this file already owns, next to the
    // `isLikelyExpiry` classifier it depends on. CL-084 changed who reaches it (see below).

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

        // A chapter playing off this device has no presigned URL to expire, so
        // there is nothing a refetch could refresh — and re-deriving the same
        // files would answer an item that just failed with the identical item,
        // forever. It is terminal, and the message says which of the two things
        // happened: the files went away, or they are here and would not play.
        if isPlayingFromDownload {
            await reportDownloadedChapterFailure(error)
            return
        }

        // A lost connection is not an expired URL (CL-084). A refetch cannot
        // reach the server either, and `?mode=plan` is billable, so it goes to
        // the offline phase the load path already uses, with ZERO plan GETs —
        // unless the plan's own `expiresAt` has passed, in which case the URLs
        // are dead whatever the link is doing and a refetch is the only remedy.
        let planExpired = plan?.expiresAt.map { now() >= $0 } ?? false
        if let connectivity = connectivityFailure(in: error), !planExpired {
            await reportConnectivityLoss(connectivity)
            return
        }
        // Detect likely presigned-URL expiry (HTTP 403 surfaces as a URL error).
        guard planExpired || isLikelyExpiry(error) else {
            pause()
            emit(.error(error?.localizedDescription ?? "Playback failed"))
            return
        }
        // The refetch is an AUTOMATIC plan GET: at most one per chapter per 60 s,
        // and none after one has failed (CL-083, CL-084). Refused, the failure
        // is surfaced rather than retried.
        let capKey = AudioPlanFetchCap.Key(bookId: currentBookId, chapterNumber: currentChapterNumber)
        guard planFetchCap.admitAutomatic(capKey, at: now()) else {
            pause()
            emit(.failed(.error(Self.refreshFailedMessage)))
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
        // `AVQueuePlayer` nor the playback state: `isLikelyExpiry` then accepted
        // any `NSURLErrorDomain` error, so a dropped connection on segment 3 left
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
            //
            // No further automatic refetch for this chapter until the listener
            // asks, and no raw `localizedDescription` on screen (CL-084). The
            // phase is settled FIRST, so nothing can land between the stop and
            // the announcement that relies on it.
            planFetchCap.exhaust(capKey)
            let phase = await refreshFailurePhase(for: error)
            guard generation == lifecycleGeneration, acceptsSessionWork, !Task.isCancelled else {
                return
            }
            pause()
            emit(.failed(phase))
        }
    }

    /// The one line a refresh that could not be made is shown as.
    static let refreshFailedMessage = "Couldn't refresh this audio. Try again."

    /// The phase a failed refresh lands in: an offline phase when the device
    /// could not reach the server — saying what the download owner knows about
    /// this chapter — and a plain, actionable failure otherwise.
    private func refreshFailurePhase(for error: any Error) async -> AudioPlayerPhase {
        guard AudioPlayerPhase.isConnectivityFailure(error) else {
            return .error(Self.refreshFailedMessage)
        }
        let availability = await downloadedAudio(
            bookId: currentBookId, chapterNumber: currentChapterNumber
        )
        return AudioPlayerPhase.forFailure(
            AudioChapterLoadFailure(underlying: error, absence: availability.absence)
        )
    }

    /// Ends a streamed chapter whose link went away, in the offline phase the
    /// download owner's answer selects — the same three a failed START uses
    /// (`AudioPlayerPhase.forFailure`). Stop first, announce second, as every
    /// terminal answer in this file does.
    private func reportConnectivityLoss(_ error: URLError) async {
        pause()
        let generation = lifecycleGeneration
        let availability = await downloadedAudio(
            bookId: currentBookId, chapterNumber: currentChapterNumber
        )
        guard acceptsSessionWork, generation == lifecycleGeneration else { return }
        // A play made while the download owner answered is stopped again: the
        // announcement below is a claim that nothing is audible.
        if isPlaybackRequested { pause() }
        emit(.failed(AudioPlayerPhase.forFailure(
            AudioChapterLoadFailure(underlying: error, absence: availability.absence)
        )))
    }

    /// The connectivity failure an item failed with — directly, or as the URL
    /// error AVFoundation wraps under `NSUnderlyingErrorKey` — classified by the
    /// same rule as a failed load (``AudioPlayerPhase/isConnectivityFailure(_:)``).
    func connectivityFailure(in error: NSError?) -> URLError? {
        guard let error else { return nil }
        for candidate in [error, error.userInfo[NSUnderlyingErrorKey] as? NSError] {
            guard let candidate, candidate.domain == NSURLErrorDomain else { continue }
            let urlError = URLError(URLError.Code(rawValue: candidate.code))
            if AudioPlayerPhase.isConnectivityFailure(urlError) { return urlError }
        }
        return nil
    }
    /// Whether the queue is playing files this device already holds.
    ///
    /// Read from the type hints a downloaded plan carries rather than from a
    /// flag someone has to remember to set: they are applied by the same
    /// assignment that installs the plan, so the two cannot disagree.
    var isPlayingFromDownload: Bool { !offlineMediaTypes.isEmpty }

    /// Ends a downloaded chapter that failed, and says which failure it was.
    ///
    /// The stop comes FIRST, on this file's standing rule: `.error` is a claim
    /// about the transport, and a failed segment does not stop the segments
    /// queued behind it. Only then is the download owner asked to classify —
    /// missing bytes and unplayable bytes are different problems, and the first
    /// one has a remedy the listener can carry out.
    private func reportDownloadedChapterFailure(_ error: NSError?) async {
        pause()
        let availability = await downloadedAudio(
            bookId: currentBookId,
            chapterNumber: currentChapterNumber
        )
        guard acceptsSessionWork else { return }
        switch availability {
        case .absent(.notDownloaded), .absent(.incomplete):
            emit(.error(
                "Part of this download is missing. Download the book again to listen offline."
            ))
        case .playable, .absent(.undetermined):
            emit(.error(error?.localizedDescription ?? "This download couldn't be played."))
        }
    }

    // `downloadChapter(bookId:chapterNumber:to:progress:)` used to live here and
    // has been removed, together with the `AudioRepository.downloadSegment` it
    // was the only caller of. It had no caller in production (AGENTS §3), and it
    // wrote audio assets into storage owned by `DownloadManager` — the single
    // owner that enforces the storage cap, its oldest-completed-first eviction,
    // the Wi-Fi-only policy and the records the Settings storage figure is
    // computed from. Files
    // written around that owner cannot be counted, evicted or deleted by it.
    //
    // Playing what that owner downloaded is closed by WP-AUDIO-OFFLINE-01, and
    // closed the way the ledger routed it: the plan metadata is written, sized
    // and reclaimed by `DownloadManager` / `DownloadInventory` like every other
    // downloaded byte, and AIFeature only READS it, through
    // ``DownloadedAudioPlanProviding``. Nothing in this package writes into the
    // download store, then or now.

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
        increment: ReadingSessionIncrement,
        identity: ListeningIntervalIdentity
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
                increment: KeyedListeningIncrement(increment, idempotencyKey: identity.key(playing: context))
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
    ///
    /// A URL-loading failure, directly or underneath AVFoundation's wrapper —
    /// but never a CONNECTIVITY one (CL-084): a device that cannot reach the
    /// network has not been told its URL expired, and a refetch could not reach
    /// the server anyway.
    func isLikelyExpiry(_ error: NSError?) -> Bool {
        guard let error, connectivityFailure(in: error) == nil else { return false }
        if error.domain == NSURLErrorDomain {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSURLErrorDomain {
            return true
        }
        return false
    }

    // MARK: - Loading a chapter
    //
    // Relocated from `AudioPlayer.swift` (which is at its 600-line budget) with
    // one rule added: WP-AUDIO-OFFLINE-01. It is repository work like the rest
    // of this file — it is the path that decides whether the repository is
    // entered at all.
    //
    // The download owner is asked BEFORE the network, and a chapter whose every
    // audio byte is already on this device is played from those bytes with no
    // request made at all. That ordering is the whole fix. `loadChapter` used to
    // fetch unconditionally, so a listener who downloaded a book and then went out
    // of range got "You're offline" over audio that was sitting on their phone —
    // and the route it was calling personalises the greeting by time of day and
    // answers with presigned URLs, so neither the response nor a cache of it is
    // replayable. An offline start has to be rebuilt from the files on disk, which
    // is exactly what the read-only provider does.

    /// Prepares a chapter for playback — from this device's downloads when it
    /// can, from the network when it must.
    ///
    /// - Parameters:
    ///   - bookId: The book identifier.
    ///   - chapterNumber: 1-based chapter number.
    ///   - offlineDirectory: Legacy per-directory segment override, kept for the
    ///     `AudioRepository.localURL(for:in:)` seam. The download owner's plan
    ///     above supersedes it and needs no directory from the caller.
    ///   - startAt: Global chapter time to seek to before beginning playback.
    /// - Throws: ``AudioChapterLoadFailure`` when the fetch fails, carrying what
    ///   the download owner said about this chapter so the surface can tell the
    ///   listener something they can act on. `CancellationError` is thrown bare:
    ///   a cancelled load is not a failure of the chapter and must not be
    ///   reported to anyone as one.
    public func loadChapter(
        bookId: String,
        chapterNumber: Int,
        offlineDirectory: URL? = nil,
        startAt: Double = 0
    ) async throws {
        guard acceptsSessionWork else { throw CancellationError() }
        let generation = lifecycleGeneration
        // Every caller is an explicit request (Listen, Try again), which is the
        // one thing allowed past the automatic cap (CL-083).
        planFetchCap.noteExplicitRequest(
            AudioPlanFetchCap.Key(bookId: bookId, chapterNumber: chapterNumber)
        )
        currentBookId = bookId
        currentChapterNumber = chapterNumber
        self.offlineDirectory = offlineDirectory
        chapterEndReported = false

        let availability = await downloadedAudio(bookId: bookId, chapterNumber: chapterNumber)
        try Task.checkCancellation()
        guard generation == lifecycleGeneration else { throw CancellationError() }
        if case .playable(let downloaded) = availability {
            await applyPlan(
                downloaded.plan,
                startAt: startAt,
                mediaTypes: downloaded.mediaTypes
            )
            guard generation == lifecycleGeneration else { throw CancellationError() }
            return
        }

        do {
            let fetchedPlan = try await remoteRepository.fetchPlan(
                bookId: bookId,
                chapterNumber: chapterNumber
            )
            try Task.checkCancellation()
            guard generation == lifecycleGeneration else { throw CancellationError() }
            await applyPlan(fetchedPlan, startAt: startAt, mediaTypes: [:])
            guard generation == lifecycleGeneration else { throw CancellationError() }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Wrapped ONLY when there is something to add. With nothing
            // established about this chapter's downloads the wrapper would carry
            // no information and would still change what every caller sees, so
            // the error is rethrown exactly as it arrived — which is also what
            // keeps a player with no download owner (previews, compile-only
            // compositions) behaving as it always did.
            guard availability.absence != .undetermined else { throw error }
            throw AudioChapterLoadFailure(underlying: error, absence: availability.absence)
        }
    }

    /// Applies a (possibly refreshed) plan to the queue, rebuilding from `startAt`.
    ///
    /// - Parameter mediaTypes: the per-segment type hints a DOWNLOADED chapter
    ///   needs, empty for a streamed one. Replaced wholesale rather than merged,
    ///   so a chapter that goes back to streaming cannot keep a previous
    ///   chapter's hints and hand `AVURLAsset` the wrong container.
    func applyPlan(
        _ newPlan: AudioNarrationPlan,
        startAt: Double = 0,
        mediaTypes: [String: String]
    ) async {
        guard acceptsSessionWork else { return }
        plan = newPlan
        offlineMediaTypes = mediaTypes

        // Build timeline from server hints (updated with real durations as assets load).
        let hints = newPlan.segments.map { $0.durationSeconds ?? 60.0 }
        timeline = AudioTimeline(durations: hints)
        // A new plan starts at 0 (then `startAt`), never at the previous plan's position (CL-083).
        currentGlobalTime = 0
        await rebuildQueue(from: 0, localOffset: 0)
        guard acceptsSessionWork else { return }

        // Now seek to desired start position.
        if startAt > 0 {
            await seekInternal(to: startAt)
            guard acceptsSessionWork else { return }
        }

        // Bind time observer once (it is stable across rebuilds because the player is stable).
        bindTimeObserverIfNeeded()

        // Observe failures for expiry recovery.
        startNotificationObservers()

        emit(.planLoaded(newPlan, timeline))
    }
}
