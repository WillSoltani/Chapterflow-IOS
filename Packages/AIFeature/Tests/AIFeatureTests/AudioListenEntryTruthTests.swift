import Testing
import Foundation
@testable import AIFeature
import Models
import Networking

// WP-AUDIO-02 — the Listen button may not credit what the actor refused.
//
// `AudioPlayer.play()` refuses to announce playback when there is nothing to
// play (`plan == nil || currentItem == nil`), precisely so silence is never
// billed. That refusal is worth nothing unless the CALLER honours it, and the
// primary Listen entry point —
// `AudioPlayerModel.play(bookId:chapterNumber:offlineDirectory:startAt:)` —
// used to follow `await player.play()` unconditionally with `beginListening()`
// and `startHeartbeat()`. The actor returned having emitted nothing; the model
// started the wall clock and the 30 s reporting loop anyway, and every tick
// added another interval to a route that performs an unconditional
// `ADD totalActiveMs :delta` (`app/app/api/book/_lib/book-metrics-repo.ts:111`)
// and reads no idempotency key — under a mini-player showing a PLAY glyph and a
// lock screen at rate 0.
//
// Both directions are pinned here. A refusal must credit nothing; an ACCEPTED
// play must still credit everything, or "fix" the first by never crediting at
// all would pass.
//
// The suite's own rule applies: a real `AVQueuePlayer` is never pointed at a
// remote URL, so the accepted-play test uses `AudioTransportFixtures.silentPlan()`
// local assets. Every wait below is bounded and asserted, so a signal that never
// arrives FAILS the run instead of hanging a parallel one.

@MainActor
@Suite("Audio listen-entry truth")
struct AudioListenEntryTruthTests {

    private static let bookId = "b-atomic-habits"

    /// Waits, bounded by WALL CLOCK, until `condition` holds. The caller ASSERTS
    /// the result.
    ///
    /// Sleeps rather than yields, and that is not a detail. Everything waited on
    /// here is delivered by a `@MainActor` task the model owns, and this suite is
    /// `@MainActor` too: under `--parallel` the main actor is shared with every
    /// other main-actor test, so a yield-bounded gate burns its whole budget in
    /// microseconds without giving that task a chance to run and then fails a
    /// correct player. A 1 ms sleep hands the main actor back. The bound is still
    /// a BOUND — ~2 s, after which the run FAILS rather than hanging a parallel
    /// suite — and it is the same shape `AudioTransportFixtures.awaitRate` uses.
    private static func settle(
        _ condition: @MainActor () -> Bool,
        maxPolls: Int = 2_000
    ) async -> Bool {
        for _ in 0..<maxPolls {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    /// Waits, bounded, for the model's own update subscription to be live.
    ///
    /// `AudioPlayerModel` subscribes from a task it starts in `init`, and
    /// `updates()` registers its continuation from a second task after that, so a
    /// test that emits immediately can observe NOTHING and still pass. Polled on
    /// the wall clock for the reason above: `awaitSubscriberForTest`'s own yields
    /// run on the audio actor and cannot make a main-actor task progress.
    private static func awaitSubscriber(_ model: AudioPlayerModel) async -> Bool {
        for _ in 0..<2_000 {
            if await model.player.awaitSubscriberForTest(maxYields: 0) { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await model.player.awaitSubscriberForTest(maxYields: 0)
    }

    // MARK: - A refused play credits nothing

    @Test("a Listen the actor refuses starts no clock and no reporting loop")
    func listenRefusedByTheActorCreditsNothing() async throws {
        // A zero-segment plan is the state `playRefusesAnEmptyQueue` describes —
        // "a chapter whose segment list came back empty" — driven through the
        // model's own entry point rather than through the actor directly, which
        // is where the invariant was still breakable. The load SUCCEEDS here:
        // this is not the failed-load case `playAfterAFailedLoadBillsNothing`
        // already covers. `plan` is non-nil, `currentItem` is nil, and the guard
        // in `AudioPlayer.play()` is the only thing standing between the
        // listener and invented minutes.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(
            plan: .makeFake(bookId: Self.bookId, chapterNumber: 1, segmentDurations: [])
        )
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        // Subscribed BEFORE anything is emitted: `updates()` registers its
        // continuation from a detached task, so without this the emptiness
        // asserted below could be an unsubscribed stream rather than a silent
        // actor.
        #expect(await Self.awaitSubscriber(model), "the model never subscribed to the actor")

        await model.play(bookId: Self.bookId, chapterNumber: 1)

        // Nothing is playing anywhere: not the transport, not the request.
        #expect(await model.player.isPlaybackRequestedForTest == false)
        #expect(await model.player.currentState.rate == 0)

        // The stream is demonstrably LIVE — the loaded plan really arrives — so
        // the absences below are absences and not an undrained queue.
        #expect(
            await Self.settle({ model.phase == .ready }),
            "the actor never announced the plan it loaded"
        )
        #expect(model.isPlaying == false)

        // The claim: no wall clock, no 30 s loop.
        #expect(
            model.listeningAccrual.isMeasuring == false,
            "a refused play started the listening clock"
        )
        #expect(
            model.hasListeningHeartbeatForTest == false,
            "a refused play started the 30 s reporting loop"
        )

        // And a reporting window of the app sitting there produces nothing —
        // the exact tick that used to post 45 s of invented listening.
        clock.advance(45)
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()
        #expect(await repository.postedListeningSeconds.isEmpty)
        #expect(await repository.sessionEventCount == 0)
        #expect(model.listeningAccrual.unconfirmedMs == 0)
        // Nothing was quietly filed away as durable either.
        #expect(await repository.durableListeningRows.isEmpty)

        await model.stopForSessionBoundary()
    }

    // MARK: - An accepted play still credits everything

    @Test("a Listen the actor accepts credits every second it measures")
    func listenAcceptedByTheActorStillCredits() async throws {
        // The other half of the gate. Refusing to credit a refused play is only
        // correct if a real one is still credited in full: a gate that always
        // said "no" would satisfy the test above and silently stop recording
        // the listening this whole package exists to protect.
        //
        // This asserts the OUTCOME — an accepted Listen is credited — which the
        // `.playingChanged(true)` handler can also deliver on its own. That the
        // model's own synchronous start is still load-bearing is pinned in
        // `ListeningTimeAccountingTests`: on a chapter change the handler sees
        // `isPlaying` already true and skips its `resumeListening()`, so forcing
        // this branch off drops both of that suite's 40 s assertions to 10 s.
        let fixture = try AudioTransportFixtures.silentPlan(bookId: Self.bookId)
        defer { fixture.cleanUp() }
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(plan: fixture.plan)
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        #expect(await Self.awaitSubscriber(model), "the model never subscribed to the actor")

        await model.play(bookId: Self.bookId, chapterNumber: 1)

        #expect(await model.player.isPlaybackRequestedForTest)
        #expect(
            model.listeningAccrual.isMeasuring,
            "an accepted play no longer starts the listening clock"
        )
        #expect(
            model.hasListeningHeartbeatForTest,
            "an accepted play no longer starts the 30 s reporting loop"
        )

        // The announcement re-anchors the accrual (`.playingChanged(true)` →
        // `resumeListening()`), so it is drained BEFORE the clock moves; a
        // re-anchor landing mid-interval would silently shorten the arithmetic
        // below rather than fail it.
        #expect(
            await Self.settle({ model.isPlaying }),
            "the actor never announced the playback it started"
        )

        clock.advance(45)
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()
        #expect(await repository.postedListeningSeconds == [45.0])
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        await model.stopForSessionBoundary()
    }

    // MARK: - The same rule at the session boundary

    @Test("a boundary resume the actor refuses claims nothing on any surface")
    func boundaryResumeRefusedByTheActorClaimsNothing() async throws {
        // `resumeAfterSessionBoundary` had the same unchecked assumption in a
        // narrower place: `isPlaying = true`, a lock screen repainted to
        // playing, `resumeListening()` and `startHeartbeat()`, all on the far
        // side of an `await player.play()` whose answer was never read. The
        // boundary pause keeps the plan and the queue, so it is normally
        // honoured — "normally" is what this test removes.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(
            plan: .makeFake(bookId: Self.bookId, chapterNumber: 1, segmentDurations: [])
        )
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        #expect(await Self.awaitSubscriber(model), "the model never subscribed to the actor")

        await model.play(bookId: Self.bookId, chapterNumber: 1)
        #expect(
            await Self.settle({ model.plan != nil }),
            "the actor never announced the plan it loaded"
        )

        _ = await model.pauseForSessionBoundary()
        // A caller that believes playback is owed — the sign-out sheet the user
        // dismissed — asking for audio the actor cannot produce.
        await model.resumeAfterSessionBoundary(shouldResumePlayback: true)

        #expect(await model.player.isPlaybackRequestedForTest == false)
        #expect(model.isPlaying == false, "a refused resume claimed playback")
        #expect(
            model.listeningAccrual.isMeasuring == false,
            "a refused resume started the listening clock"
        )
        #expect(
            model.hasListeningHeartbeatForTest == false,
            "a refused resume started the 30 s reporting loop"
        )

        clock.advance(45)
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()
        #expect(await repository.postedListeningSeconds.isEmpty)

        await model.stopForSessionBoundary()
    }
}
