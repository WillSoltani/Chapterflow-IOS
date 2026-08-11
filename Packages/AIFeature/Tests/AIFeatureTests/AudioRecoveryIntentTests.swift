import Testing
import Foundation
@testable import AIFeature
import Models
import Networking

// WP-AUDIO-02 — a recovery answers the listener's LATEST instruction.
//
// `handleItemFailure` captures `isPlaybackRequested` before its own `pause()`
// clears it, and the resume on the far side of the plan refetch is gated on that
// captured value. The capture is necessary; alone it is not sufficient. The actor
// SUSPENDS across the refetch (a dead link makes that window tens of seconds
// long), and both transports stay live in it with no phase guard: the mini-player
// shows a PLAY glyph while "Reconnecting…" is up — `.recovering` sets
// `isPlaying = false` — the lock-screen targets call straight through, and an
// interruption ending `.shouldResume` calls `play()` too.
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
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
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
        let failure = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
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
        let expiry = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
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
}
