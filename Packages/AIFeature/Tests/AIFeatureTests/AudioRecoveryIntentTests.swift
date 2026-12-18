import Testing
import Foundation
@testable import AIFeature
import Models
import Networking

// WP-AUDIO-02 — a recovery answers the listener's LATEST instruction.
//
// Every failure below is expiry-shaped (`NSURLErrorBadServerResponse`, a URL
// failure the server answered): since CL-084 a connectivity code no longer
// reaches the refetch at all.
//
// `handleItemFailure` has to STOP the transport (a failed segment does not stop
// the segments queued behind it) without destroying what the listener asked for,
// so the stop it makes is `suspendTransport()`: the transport request is cleared
// and announced, `playbackIntent` is not. The actor then SUSPENDS across the
// refetch (a dead link makes that window tens of seconds long) with both
// transports live in it and no phase guard — the mini-player shows a PLAY glyph
// while "Reconnecting…" is up, since `.recovering` sets `isPlaying = false`, the
// lock-screen targets call straight through, and an interruption ending
// `.shouldResume` calls `play()` too — so every instruction given in the window
// writes straight into that intent, and the close of the window reconciles the
// transport to it. Nothing is snapshotted, so nothing can go stale.
//
// Dropping what is said in that window fails in both directions, and neither is
// cosmetic:
//
//  • A PLAY made in the window really starts the old queue, and then
//    `rebuildQueue`'s raw `player.pause()` silently stops it. Gated on the
//    captured `false`, the recovery never calls `play()`: the run ends with an
//    `AVQueuePlayer` at rate 0, `isPlaybackRequested == true`, a model showing
//    playback with `phase == .ready`, a lock screen reporting playing, and the
//    30 s heartbeat posting invented listening to a route that adds every
//    millisecond it is handed (`book-metrics-repo.ts:111`) until the listener
//    happens to tap the inverted glyph.
//  • A PAUSE made in the window is undone by the resume, tens of seconds later —
//    a control that did nothing.
//
// Both are asserted at the ACTOR, against a real `AVQueuePlayer` playing real
// local audio, with the refetch held open so the assertions land INSIDE the
// window rather than racing it. The fixtures (`AudioTransportFixtures`,
// `AudioTransportLog`, `GatedRecoveryRepository`) live in
// `AudioTransportTruthTests.swift`; these tests are in their own file because
// that one is near the 600-line budget.

@MainActor
@Suite("Audio recovery intent")
struct AudioRecoveryIntentTests {

    // MARK: - Intent formed inside the window is honoured

    @Test("a recovery resumes the play the listener made while it was reconnecting")
    func recoveryResumesAPlayMadeInsideTheWindow() async throws {
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = GatedRecoveryRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        // Asserted, not merely awaited: without a subscriber the ordering below
        // would be about a stream nobody was listening to.
        #expect(await player.awaitSubscriberForTest())

        // The listener is PAUSED when the asset expires — the captured intent is
        // `false`, which is what makes this the branch no other test reaches.
        #expect(await player.isPlaybackRequestedForTest == false)

        await repository.armGate()
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let recovery = Task { await player.handleItemFailure(error: failure) }

        // Hold the test inside the window: the refetch is in flight and
        // `.recovering` has been announced. Bounded so a gate that never opens
        // FAILS the run instead of hanging a parallel suite.
        var turns = 0
        while await repository.recoveryFetchStarted == false, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(await repository.recoveryFetchStarted, "the recovery refetch never started")

        // The listener taps the play glyph the mini-player is showing them. The
        // queue still holds the expired plan's items, so this really plays.
        await player.play()
        #expect(
            await AudioTransportFixtures.awaitRate(1, on: player),
            "the play made during the recovery never started the queue"
        )

        await repository.openGate()
        await recovery.value
        #expect(await repository.gateTimedOut == false, "the gate timed out instead of opening")

        // THE CLAIM. The recovery finished on the listener's latest instruction,
        // so the transport is running — not merely an intent saying it is.
        #expect(
            await AudioTransportFixtures.awaitRate(1, on: player),
            "the recovery ended with a stopped player under a playing UI"
        )
        #expect(await player.isPlaybackRequestedForTest)

        // Finishes every continuation so the collector terminates.
        await player.stopForSessionBoundary()
        let seen = await collected.value

        let announced = try #require(seen.firstIndex(of: "recovering"))
        // The in-window play, then the recovery's own reload, then the resume.
        let restarted = try #require(seen[announced...].firstIndex(of: "playing:true"))
        let reloaded = try #require(seen[restarted...].firstIndex(of: "loaded"))
        _ = try #require(
            seen[reloaded...].firstIndex(of: "playing:true"),
            "the recovery never announced the playback it resumed"
        )
        // And the silent stretch in between is announced as the silence it is:
        // `rebuildQueue` discards the playing items with a raw `player.pause()`
        // that says nothing, so without a stop here the model would credit the
        // rebuild as listening and the lock screen would never flicker.
        _ = try #require(
            seen[restarted..<reloaded].firstIndex(of: "playing:false"),
            "the rebuild stopped the audio without saying so"
        )
    }

    // MARK: - A stop asked for inside the window stands

    @Test("a pause made while reconnecting is not undone by the recovery")
    func recoveryDoesNotUndoAPauseMadeInsideTheWindow() async throws {
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = GatedRecoveryRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        #expect(await player.awaitSubscriberForTest())

        // Playing when the asset expires: the captured intent is `true`, and on
        // its own it would resume whatever the listener did next.
        await player.play()
        #expect(await AudioTransportFixtures.awaitRate(1, on: player), "playback never started")

        await repository.armGate()
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let recovery = Task { await player.handleItemFailure(error: failure) }

        var turns = 0
        while await repository.recoveryFetchStarted == false, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(await repository.recoveryFetchStarted, "the recovery refetch never started")

        // The listener stops it — the lock-screen pause target, which calls the
        // actor with no phase guard, exactly as it does outside a recovery.
        await player.pause()
        #expect(await player.isPlaybackRequestedForTest == false)

        await repository.openGate()
        await recovery.value
        #expect(await repository.gateTimedOut == false, "the gate timed out instead of opening")

        // THE CLAIM. The stop stands: the recovery does not answer it with the
        // intent it captured before the listener spoke.
        #expect(
            await AudioTransportFixtures.awaitRate(0, on: player),
            "the recovery restarted audio the listener had stopped"
        )
        #expect(await player.isPlaybackRequestedForTest == false)

        await player.stopForSessionBoundary()
        let seen = await collected.value

        // Nothing after the recovery's own reload claims playback. Teardown's
        // `playing:false` is the only thing that may follow it.
        let reloaded = try #require(seen.firstIndex(of: "loaded"))
        #expect(
            seen[reloaded...].contains("playing:true") == false,
            "the recovery announced playback the listener had stopped"
        )
    }

    // MARK: - A position asked for inside the window stands too

    @Test("a seek made while reconnecting is where the recovery comes back")
    func recoveryHonoursASeekMadeInsideTheWindow() async throws {
        // A recovery restores the position it snapshotted before its refetch,
        // and a seek or a 15 s skip made inside the window moved the playhead
        // after that snapshot was taken. The restore then silently reverted it:
        // the listener skipped back over the sentence they had missed, watched
        // the time label move, and tens of seconds later the chapter resumed
        // exactly where it had been — with nothing anywhere saying the
        // instruction had been dropped. It is HONOURED, on the same rule as a
        // play or a pause given in the window: the window is invisible to the
        // person using the app, so the last instruction is the one answered.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let repository = GatedRecoveryRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        // The claim is about the position the recovery RESTORES TO, which is a
        // decision it announces (`seekInternal` emits `.timeUpdated`, and the
        // `.planLoaded` that follows it has no suspension in between). Reading
        // `currentGlobalTime` afterwards asserts something else: the periodic
        // time observer writes it too, and a queue just rebuilt reports the
        // start of the segment it landed in — which under parallel load lands
        // after the restore and hides it.
        let updates = await player.updates()
        let collected = Task { () -> [String] in
            var seen: [String] = []
            for await update in updates {
                switch update {
                case .timeUpdated(let globalTime, _): seen.append("time:\(Int(globalTime.rounded()))")
                case .planLoaded: seen.append("loaded")
                default: break
                }
            }
            return seen
        }
        // Asserted, not merely awaited: without a subscriber the log below would
        // be about a stream nobody was listening to.
        #expect(await player.awaitSubscriberForTest())

        // Paused, at 20 s: the position the recovery will snapshot.
        await player.seek(to: 20)

        await repository.armGate()
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let recovery = Task { await player.handleItemFailure(error: failure) }

        // Hold inside the window. Bounded so a gate that never opens FAILS the
        // run instead of hanging a parallel suite.
        var turns = 0
        while await repository.recoveryFetchStarted == false, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(await repository.recoveryFetchStarted, "the recovery refetch never started")

        // The listener scrubs forward while "Reconnecting…" is on screen — the
        // scrubber and the lock screen's position target both call straight
        // through, exactly as they do outside a recovery. 70 s is in the SECOND
        // segment, so this is a real cross-segment move, not a nudge.
        await player.seek(to: 70)

        await repository.openGate()
        await recovery.value
        #expect(await repository.gateTimedOut == false, "the gate timed out instead of opening")

        // The guard is released on the way out, as it is from every other exit —
        // which is also what clears the record of this seek, so a later recovery
        // restores its own snapshot rather than a stale instruction.
        #expect(await player.isRecoveringForTest == false, "the recovery kept its guard")

        // Finishes every continuation so the collector terminates.
        await player.stopForSessionBoundary()
        let seen = await collected.value

        // THE CLAIM. The recovery came back where the listener asked to be, not
        // where they were before they asked. The restore is the last position
        // announced before the recovery's own `.planLoaded`.
        let loaded = try #require(
            seen.firstIndex(of: "loaded"),
            "the recovery never announced the plan it fetched"
        )
        let restored = try #require(
            seen[..<loaded].last(where: { $0.hasPrefix("time:") }),
            "the recovery restored no position at all"
        )
        #expect(
            restored == "time:70",
            "the recovery silently reverted the seek the listener made (restored \(restored))"
        )
    }

    // MARK: - A boundary must not strand the recovery flag

    @Test("a failure still answers after a session boundary interrupted a recovery")
    func failuresAreStillAnsweredAfterABoundaryStrandsARecovery() async throws {
        // `isRecovering` is a re-entrancy guard, and a dismissed sign-out used to
        // leave it stuck ON: `pauseForSessionBoundary()` bumps the generation, so
        // the in-flight recovery returns at its first guard and the
        // generation-guarded `isRecovering = false` at the end of it never runs.
        // From then on `handleItemFailure` returned at its `!isRecovering` guard
        // for the REST OF THE SESSION — no refetch and no `.error`, over a queue
        // that keeps rolling into the segments behind the failed one. The whole
        // package's claim (a stopped player is stopped, and says so) would be
        // silently disabled by an account sheet the listener dismissed.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = GatedRecoveryRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        await player.play()
        await repository.armGate()
        let expiry = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let recovery = Task { await player.handleItemFailure(error: expiry) }

        var turns = 0
        while await repository.recoveryFetchStarted == false, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(await repository.recoveryFetchStarted, "the recovery refetch never started")

        // The account sheet opens mid-recovery, and the listener dismisses it.
        _ = await player.pauseForSessionBoundary()
        await player.resumeAfterSessionBoundary()

        await repository.openGate()
        await recovery.value
        #expect(await repository.gateTimedOut == false, "the gate timed out instead of opening")

        // Subscribed AFTER the stranded recovery, so the log below is only about
        // the failure that comes next.
        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        #expect(await player.awaitSubscriberForTest())

        await player.play()
        #expect(await AudioTransportFixtures.awaitRate(1, on: player), "playback never resumed")

        // A segment fails the way `isLikelyExpiry` rejects: terminal, and it must
        // still stop the transport and say so.
        await player.handleItemFailure(error: nil)
        #expect(
            await AudioTransportFixtures.awaitRate(0, on: player),
            "the failure was discarded by a stranded recovery flag"
        )
        #expect(await player.isPlaybackRequestedForTest == false)

        await player.stopForSessionBoundary()
        let seen = await collected.value
        let stopped = try #require(
            seen.firstIndex(of: "playing:false"),
            "the failure stopped nothing"
        )
        let announced = try #require(
            seen.firstIndex(where: { $0.hasPrefix("error:") }),
            "the failure was never announced"
        )
        #expect(stopped < announced, "the failure was announced over a running player")
    }

    // MARK: - The boundary releases the guard NOW, not eventually

    @Test("a failure answers while the recovery a boundary invalidated is still in flight")
    func failuresAreAnsweredWhileABoundaryInvalidatedRecoveryIsStillParked() async throws {
        // The test above releases the guard by letting the stranded recovery RUN
        // TO COMPLETION — which the `defer` in `handleItemFailure` now does on
        // its own, from every exit. That is not what
        // `discardRecoveryStrandedByBoundary()` is for, and with only that test
        // the call could be deleted with nothing going red.
        //
        // What it is for is the GAP: a recovery the boundary invalidated is
        // still parked inside its refetch, and against a dead link that is tens
        // of seconds. Its `defer` fires when the network finally answers, and
        // until then the `!isRecovering` guard at the top of `handleItemFailure`
        // discards every failure the resumed scope reports — while a failed
        // segment does NOT stop the segments queued behind it. So the resumed
        // listener would keep a rolling queue with nothing told to the model, the
        // lock screen or the accrual, for as long as the dead link takes.
        //
        // This test therefore never lets the stale recovery finish: the gate is
        // held open for the whole run and `gateTimedOut` is asserted false while
        // the claims are being made, which is what proves the refetch was still
        // in flight when the new failure was answered.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        // A longer hold than the default: the assertions below have wall-clock
        // bounds of their own, and a fixture that gave up underneath them would
        // release the recovery early and quietly test the other mechanism.
        let repository = GatedRecoveryRepository(plan: fixture.plan, holdBound: 10_000)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        await player.play()
        await repository.armGate()
        let expiry = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let recovery = Task { await player.handleItemFailure(error: expiry) }

        var turns = 0
        while await repository.recoveryFetchStarted == false, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(await repository.recoveryFetchStarted, "the recovery refetch never started")

        // The account sheet opens mid-recovery, and the listener dismisses it.
        // The recovery is now invalidated — its generation is stale twice over —
        // but it is still sitting in the refetch it started before the sheet.
        _ = await player.pauseForSessionBoundary()
        await player.resumeAfterSessionBoundary()

        // THE CLAIM, directly: the resumed scope does not carry an invalidated
        // recovery's guard, and does not have to wait for a dead link to time
        // out before it stops carrying it.
        #expect(
            await player.isRecoveringForTest == false,
            "the boundary left an invalidated recovery holding the re-entrancy guard"
        )

        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        #expect(await player.awaitSubscriberForTest())

        await player.play()
        #expect(await AudioTransportFixtures.awaitRate(1, on: player), "playback never resumed")

        // A segment of the resumed chapter fails the way `isLikelyExpiry`
        // rejects: terminal, and it must be answered NOW rather than discarded
        // until the parked refetch happens to return.
        await player.handleItemFailure(error: nil)
        #expect(
            await AudioTransportFixtures.awaitRate(0, on: player),
            "the failure was discarded by a recovery the boundary had invalidated"
        )
        #expect(await player.isPlaybackRequestedForTest == false)
        // Made while the stale refetch is demonstrably STILL in flight — the
        // whole point of the claim. Asserted before the gate is opened, because
        // afterwards it says nothing.
        #expect(
            await repository.gateTimedOut == false,
            "the stale recovery ended on its own before the claim was made"
        )

        // Let the abandoned recovery answer, and confirm it stays abandoned: its
        // generation is stale, so it touches neither the transport nor the guard
        // the resumed scope is using.
        await repository.openGate()
        await recovery.value
        #expect(await player.isPlaybackRequestedForTest == false)
        #expect(await player.isRecoveringForTest == false)

        await player.stopForSessionBoundary()
        let seen = await collected.value
        let stopped = try #require(
            seen.firstIndex(of: "playing:false"),
            "the failure stopped nothing"
        )
        let announced = try #require(
            seen.firstIndex(where: { $0.hasPrefix("error:") }),
            "the failure was never announced"
        )
        #expect(stopped < announced, "the failure was announced over a running player")
    }

    // MARK: - A cancelled recovery must not keep the guard either

    @Test("a failure still answers after a cancelled recovery whose refetch succeeded")
    func failuresAreStillAnsweredAfterACancelledRecoverySucceeded() async throws {
        // The other door to the same stranding, and no session boundary is
        // involved — so `discardRecoveryStrandedByBoundary()`, which only
        // `resumeAfterSessionBoundary()` calls, never runs.
        //
        // The recovery task is a CHILD of the `startNotificationObservers()`
        // group, and `applyPlan` restarts that group on every successful
        // `loadChapter`. So: the listener picks another chapter while
        // "Reconnecting…" is showing, the new plan lands and cancels the
        // recovery, and the recovery's own refetch then SUCCEEDS anyway — the
        // network answered, only the task that asked is gone. The guard on the
        // far side sees `!Task.isCancelled == false` and returns, skipping the
        // trailing cleanup, with the generation UNCHANGED.
        //
        // From then on the `!isRecovering` guard at the top of
        // `handleItemFailure` discards every later failure for the life of this
        // actor: no `pause()`, no `.error`, no recovery — over a queue that
        // keeps rolling into the segments behind the failed one.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = CancelledFetchRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        await player.play()
        await repository.armGate()
        let expiry = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let recovery = Task { await player.handleItemFailure(error: expiry) }

        var turns = 0
        while await repository.recoveryFetchStarted == false, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(await repository.recoveryFetchStarted, "the recovery refetch never started")

        // The new chapter's `applyPlan` cancels the observer group this recovery
        // is a child of. The refetch answers only AFTER that cancellation, so
        // the ordering under test cannot race.
        recovery.cancel()
        await recovery.value
        #expect(
            await repository.answeredAfterCancellation,
            "the refetch did not answer on the cancelled-but-successful path"
        )
        #expect(await repository.gaveUpWaiting == false, "the fetch timed out instead of answering")

        // Subscribed AFTER the stranded recovery, so the log below is only about
        // the failure that comes next.
        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        #expect(await player.awaitSubscriberForTest())

        await player.play()
        #expect(await AudioTransportFixtures.awaitRate(1, on: player), "playback never resumed")

        await player.handleItemFailure(error: nil)
        #expect(
            await AudioTransportFixtures.awaitRate(0, on: player),
            "the failure was discarded by a stranded recovery flag"
        )
        #expect(await player.isPlaybackRequestedForTest == false)

        await player.stopForSessionBoundary()
        let seen = await collected.value
        let stopped = try #require(
            seen.firstIndex(of: "playing:false"),
            "the failure stopped nothing"
        )
        let announced = try #require(
            seen.firstIndex(where: { $0.hasPrefix("error:") }),
            "the failure was never announced"
        )
        #expect(stopped < announced, "the failure was announced over a running player")
    }
}

// MARK: - Fixture

/// An ``AudioRepository`` whose recovery refetch answers ONLY once the task that
/// asked for it has been cancelled — and then SUCCEEDS.
///
/// That combination is the whole point: a fake that answers immediately would
/// race the cancellation, and one that threw on cancellation would take the
/// catch branch instead of the guard under test. Waiting for the cancellation
/// makes the ordering deterministic without a sleep, and the bound (~3 s of 1 ms
/// polls) FAILS the run rather than hanging a parallel suite — `gaveUpWaiting`
/// is asserted false by the caller so a fixture that gave up quietly cannot pass
/// the test on a false premise.
private actor CancelledFetchRepository: AudioRepository {

    private let plan: AudioNarrationPlan
    private var gateArmed = false
    private(set) var recoveryFetchStarted = false
    private(set) var answeredAfterCancellation = false
    private(set) var gaveUpWaiting = false

    init(plan: AudioNarrationPlan) {
        self.plan = plan
    }

    /// Arms AFTER the initial load, so only the recovery refetch waits.
    func armGate() { gateArmed = true }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        guard gateArmed else { return plan }
        recoveryFetchStarted = true
        var waited = 0
        while !Task.isCancelled, waited < 3_000 {
            waited += 1
            // Cancellation makes this throw immediately; the loop condition is
            // what ends the wait, so `try?` is the right answer to it here.
            try? await Task.sleep(for: .milliseconds(1))
        }
        guard Task.isCancelled else {
            gaveUpWaiting = true
            throw URLError(.timedOut)
        }
        answeredAfterCancellation = true
        return plan
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: KeyedListeningIncrement
    ) async throws {}

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool { true }
}
