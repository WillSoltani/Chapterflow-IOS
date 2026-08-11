import Testing
import Foundation
@testable import AIFeature
import Models
import Networking

// WP-AUDIO-02 — a speed change is not a transport instruction.
//
// The rest of this round gave the actor one story about the transport: the
// listener's INTENT is formed and withdrawn only by `play()`/`pause()`, every
// stop this actor makes for its own reasons announces itself, and the transport
// is reconciled to the intent when a window closes. `setRate` was outside all of
// it — it assigned `player.rate` unconditionally, and assigning a non-zero rate
// to a PAUSED `AVQueuePlayer` holding an item starts it (verified against
// AVFoundation directly, and asserted here against a real player).
//
// So the third writer of the transport started audio with `playbackIntent`
// false, `isPlaybackRequested` false, `AudioPlayerModel.isPlaying` false, the
// lock screen reporting rate 0 and the accrual parked: real listening lost, on a
// mini-player showing a PLAY glyph — no control in the app matching what the
// device was doing. Two ordinary paths reach it, and both reduce to "the speed
// changed while the transport was not requested": the speed control in
// `NowPlayingView` used by a paused listener, and
// `AudioPlayerModel.resumeAfterSessionBoundary`, which sets the rate BEFORE it
// decides whether to resume — so dismissing a sign-out sheet while paused
// started audio by itself.
//
// Real local audio through a real `AVQueuePlayer` (`AudioTransportFixtures`,
// in `AudioTransportTruthTests.swift`), because a rate that AVFoundation applies
// on its own queue is the whole subject.

@MainActor
@Suite("Audio transport rate")
struct AudioTransportRateTests {

    // MARK: - A speed change starts nothing

    @Test("changing speed while paused does not start the audio")
    func changingSpeedWhilePausedStartsNothing() async throws {
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = GatedRecoveryRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        // Asserted, not merely awaited: without a subscriber the log below would
        // be about a stream nobody was listening to.
        #expect(await player.awaitSubscriberForTest())

        // A loaded, paused chapter — the state a listener is in when they open
        // the speed control without pressing play, and the state the actor is in
        // after `resumeAfterSessionBoundary()`.
        #expect(await player.isPlaybackRequestedForTest == false)
        #expect(await player.playbackIntentForTest == false)

        await player.setRate(1.5)

        // The bound runs the other way here: it gives AVFoundation ample time to
        // start (it applies a rate change on its own queue) and the claim is that
        // it never does. With the raw assignment this returns true almost at
        // once.
        #expect(
            await AudioTransportFixtures.awaitRate(1.5, on: player) == false,
            "changing speed started the audio behind a paused listener"
        )
        #expect(await player.currentState.rate == 0)
        // And nothing about the listener's standing instruction moved either.
        #expect(await player.isPlaybackRequestedForTest == false)
        #expect(await player.playbackIntentForTest == false)

        // Finishes every continuation so the collector terminates.
        await player.stopForSessionBoundary()
        let seen = await collected.value
        #expect(
            seen.contains("playing:true") == false,
            "a speed change announced playback"
        )
    }

    // MARK: - …but the speed is kept, and honoured when playback starts

    @Test("a chapter starts at the speed the listener chose")
    func playbackStartsAtTheChosenSpeed() async throws {
        // The other half of the fix, and not a bonus: if the choice were simply
        // dropped while paused, the listener's speed would be silently ignored
        // by the next `play()` — which is what `AudioPlayerModel.play(bookId:…)`
        // does on EVERY chapter (it sets the rate, then calls `play()`).
        // `defaultRate` is where the choice is kept: it starts nothing, and it is
        // what a start begins at.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = GatedRecoveryRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        await player.setRate(1.5)
        await player.play()

        #expect(
            await AudioTransportFixtures.awaitRate(1.5, on: player),
            "the chapter started at a speed the listener had not chosen"
        )
        #expect(await player.isPlaybackRequestedForTest)
        #expect(await player.playbackIntentForTest)

        await player.stopForSessionBoundary()
    }

    // MARK: - A speed change while playing still takes effect now

    @Test("changing speed while playing applies immediately")
    func changingSpeedWhilePlayingAppliesImmediately() async throws {
        // The transport IS requested here, so the speed the listener picks has
        // to reach the running player — `defaultRate` alone does not touch it
        // (AVFoundation applies it at the next start).
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = GatedRecoveryRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        await player.play()
        #expect(await AudioTransportFixtures.awaitRate(1, on: player), "playback never started")

        await player.setRate(1.5)
        #expect(
            await AudioTransportFixtures.awaitRate(1.5, on: player),
            "the speed the listener chose never reached the running player"
        )
        #expect(await player.isPlaybackRequestedForTest)

        await player.stopForSessionBoundary()
    }

    // MARK: - Zero is a stop, and stops do not come through here

    @Test("a zero speed does not silently stop the audio")
    func zeroSpeedIsRefusedRatherThanStoppingTheAudio() async throws {
        // `rate = 0` is a STOP, and every stop this actor makes announces itself
        // (`pause()`, `suspendTransport()`) because `.playingChanged(false)` is
        // what parks the accrual, kills the 30 s heartbeat and repaints the lock
        // screen. Passed through to the player it would stop the audio with all
        // three still claiming playback — and with `playbackIntent` still set, so
        // the next `reconcileTransportToIntent()` would find a "running"
        // transport it had no reason to restart.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = GatedRecoveryRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        await player.play()
        #expect(await AudioTransportFixtures.awaitRate(1, on: player), "playback never started")

        await player.setRate(0)

        #expect(
            await AudioTransportFixtures.awaitRate(0, on: player) == false,
            "a zero speed stopped the audio with nothing announced"
        )
        #expect(await player.isPlaybackRequestedForTest)

        await player.stopForSessionBoundary()
    }
}
