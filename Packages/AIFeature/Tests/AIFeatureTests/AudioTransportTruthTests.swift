import Testing
import Foundation
@testable import AIFeature
import Models
import Networking

// WP-AUDIO-02 — a playback claim is only worth what the transport is doing.
//
// Every signal in this package is consumed as evidence: `.playingChanged(true)`
// starts the wall clock and the 30 s reporting loop, `.error` ENDS the session
// (`AudioPlayerModel.handle` parks the accrual, posts what was heard and kills
// the heartbeat), and the deployed route adds every millisecond it is handed
// (`app/app/api/book/_lib/book-metrics-repo.ts:111`). A signal the
// `AVQueuePlayer` does not actually back is therefore not a cosmetic bug: it is
// either invented reading time or audio playing out of the device with no
// transport anywhere in the app to stop it.
//
// These tests assert the two directions of that at the ACTOR, which is the only
// place the transport exists. They live in their own file because
// `AudioExpiryRecoveryTests` is at the 600-line budget.

@MainActor
@Suite("Audio transport truth")
struct AudioTransportTruthTests {

    // MARK: - A terminal failure really stops

    @Test("a failed item stops the player before it announces the failure")
    func itemFailureStopsThePlayerItAnnounces() async throws {
        // `handleItemFailure` answers every failure `isLikelyExpiry` rejects —
        // an AVFoundation-domain error, an item carrying no error at all — with
        // a terminal `.error`. It used to return there without touching
        // `AVQueuePlayer` or `isPlaybackRequested`, and a failed segment does
        // NOT stop the segments queued behind it: the model reported a stopped
        // player, the lock screen disagreed, listening stopped being credited,
        // and the failure bar (which offers dismiss once `!isPlaying`) let the
        // listener put away the only control that could have stopped the audio.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)

        // Real playback, driven through the actor rather than described to the
        // model: `rate` is read straight off the `AVQueuePlayer`, so this is the
        // baseline that makes the assertions below mean something.
        await model.player.play()
        #expect(await model.player.currentState.rate == 1)
        #expect(await model.player.isPlaybackRequestedForTest)

        // 30 s heard, then a segment fails with no error of its own — the
        // "Playback failed" case, which `isLikelyExpiry` rejects.
        clock.advance(30)
        await model.player.handleItemFailure(error: nil)

        // The transport is STOPPED, not merely described as stopped. Fails if
        // the actor stops pausing, whatever it goes on announcing.
        #expect(await model.player.currentState.rate == 0)
        #expect(await model.player.isPlaybackRequestedForTest == false)

        // …and the model was told. Bounded so a lost announcement FAILS the run
        // instead of hanging it: the model observes the actor through an
        // `AsyncStream`, so the delivery needs turns of the main actor.
        var turns = 0
        while !model.phase.isFailure, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(model.phase.isFailure, "the actor never announced the failure")
        #expect(model.phase == .error("Playback failed"))
        #expect(model.isPlaying == false)
        #expect(model.hasListeningHeartbeatForTest == false)
        await model.awaitSessionPosts()

        // Two further reporting windows of silence, offered exactly as a live
        // heartbeat would offer them.
        for _ in 0..<2 {
            clock.advance(30)
            model.postAccruedListening("heartbeat")
            await model.awaitSessionPosts()
        }

        // The 30 s that were audible are posted once, and nothing after them.
        #expect(await repository.postedListeningSeconds == [30.0])
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        await model.stopForSessionBoundary()
    }

    // MARK: - The other half of the play() guard

    @Test("play announces nothing when the queue holds nothing")
    func playRefusesAnEmptyQueue() async throws {
        // The `player.currentItem != nil` half of the guard in `play()`, which
        // `plan != nil` cannot stand in for: a plan can be loaded while the
        // queue holds no item — every segment dropped, a chapter whose segment
        // list came back empty, or a queue `AVQueuePlayer` has drained. An
        // announcement there starts the wall clock and the 30 s reporting loop
        // over silence, on a route that adds every millisecond it is handed
        // (`book-metrics-repo.ts:111`).
        //
        // A zero-segment plan is how that state is reached deterministically:
        // `rebuildQueue` inserts nothing, so `plan` is non-nil and
        // `currentItem` is nil — exactly the combination the second condition
        // exists for, and the one no other test puts the guard in.
        let repository = FakeAudioRepository(
            plan: .makeFake(bookId: "b-atomic-habits", chapterNumber: 1, segmentDurations: [])
        )
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)
        #expect(await player.currentState.plan?.segments.isEmpty == true)

        let updates = await player.updates()
        let collected = Task { () -> [String] in
            var seen: [String] = []
            for await update in updates {
                if case .playingChanged(let playing) = update {
                    seen.append("playing:\(playing)")
                }
            }
            return seen
        }
        // Asserted, not merely awaited: without a subscriber the emptiness
        // below would be about a stream nobody was listening to.
        #expect(await player.awaitSubscriberForTest())

        await player.play()
        // Neither the intent nor the transport moved.
        #expect(await player.isPlaybackRequestedForTest == false)
        #expect(await player.currentState.rate == 0)

        // Finishes every continuation so the collector terminates.
        await player.stopForSessionBoundary()
        let seen = await collected.value
        // Teardown announces `playing:false`; what never happened is an
        // announcement that this player STARTED.
        #expect(seen == ["playing:false"])
    }
}
