import Foundation
import Models
import Testing
@testable import AIFeature

// CL-085 — what an interruption, a route change and a media-services reset do,
// pinned by tests that EXECUTE on the host `swift test` lane.
//
// The handlers used to live inside `#if canImport(UIKit)` loops over
// `AVAudioSession` notifications, so every lane the gate runs compiled them out
// and no test at any level touched them. They now apply ``AudioSessionEvent``s
// from the session seam, and every event below is delivered the way the system
// delivers it — through the controller's stream, to the model's own observer —
// against a real chapter of local silence.
//
// Not evaluated here, and disclosed as such: `SystemAudioSessionController`'s
// decoding of the notifications' `userInfo` (`AVAudioSessionInterruptionTypeKey`,
// `…OptionKey`, `AVAudioSessionRouteChangeReasonKey`) is iOS-only. What would
// evaluate it is a device run: play narration, take a phone call (or start a
// Siri request), unplug wired headphones, and toggle "Reset Media Services" in
// Developer settings.

@MainActor
@Suite("Audio session interruptions (CL-085)", .serialized)
struct AudioSessionInterruptionTests {

    private static let bookId = "b-atomic-habits"

    private struct Playing {
        let model: AudioPlayerModel
        let session: RecordingAudioSession
        let clock: AudioListeningClock
        let fixture: AudioTransportFixtures.LocalAudio
    }

    /// A model playing a local chapter, with the session taken and the call log cleared.
    private static func playing() async throws -> Playing {
        let fixture = try AudioTransportFixtures.silentPlan(bookId: bookId)
        let session = RecordingAudioSession()
        let clock = AudioListeningClock()
        let model = AudioListeningHarness.makeModel(
            clock: clock, repository: FakeAudioRepository(plan: fixture.plan), audioSession: session
        )
        #expect(await AudioSessionWait.subscriber(model))
        #expect(session.hasSubscriber, "the model never subscribed to session events")
        await model.play(bookId: bookId, chapterNumber: 1)
        #expect(await AudioSessionWait.until { model.isPlaying }, "the chapter never started")
        #expect(model.listeningAccrual.isMeasuring)
        session.forgetCalls()
        return Playing(model: model, session: session, clock: clock, fixture: fixture)
    }

    @Test("an interruption pauses and parks the accrual; none of it is credited", .timeLimit(.minutes(1)))
    func beganPausesAndParksAccrual() async throws {
        let playing = try await Self.playing()
        defer { playing.fixture.cleanUp() }
        let model = playing.model

        playing.clock.advance(10)
        playing.session.send(.interruptionBegan)

        #expect(await AudioSessionWait.until { model.isPlaying == false }, "the interruption did not pause")
        #expect(await model.player.isPlaybackRequestedForTest == false)
        #expect(model.listeningAccrual.isMeasuring == false, "the accrual kept running through the call")
        let banked = model.listeningAccrual.unconfirmedMs

        // A five-minute call.
        playing.clock.advance(300)
        #expect(model.listeningAccrual.unconfirmedMs == banked, "the call was credited as listening")
        #expect(banked <= 10_000)
        await model.stopForSessionBoundary()
    }

    @Test("an interruption that ends with shouldResume re-takes the session, then plays",
          .timeLimit(.minutes(1)))
    func endedShouldResumeReactivatesThenPlays() async throws {
        let playing = try await Self.playing()
        defer { playing.fixture.cleanUp() }
        let (model, session) = (playing.model, playing.session)

        session.send(.interruptionBegan)
        #expect(await AudioSessionWait.until { model.isPlaying == false })
        session.send(.interruptionEnded(shouldResume: true))

        #expect(await AudioSessionWait.until { model.isPlaying }, "playback did not resume")
        #expect(await model.player.isPlaybackRequestedForTest)
        // Re-activated BEFORE the actor was asked to play: the first calls after
        // the interruption are the session's, and nothing else intervenes.
        #expect(session.calls == [.setCategory, .activate])
        #expect(model.listeningAccrual.isMeasuring)
        await model.stopForSessionBoundary()
    }

    @Test("an interruption that ends without shouldResume stays paused", .timeLimit(.minutes(1)))
    func endedWithoutShouldResumeStaysPaused() async throws {
        let playing = try await Self.playing()
        defer { playing.fixture.cleanUp() }
        let (model, session) = (playing.model, playing.session)

        session.send(.interruptionBegan)
        #expect(await AudioSessionWait.until { model.isPlaying == false })
        session.send(.interruptionEnded(shouldResume: false))
        // A later event proves the one before it was consumed.
        session.send(.routeChanged(.other))
        await AudioSessionWait.quiesce()

        #expect(model.isPlaying == false)
        #expect(await model.player.isPlaybackRequestedForTest == false)
        #expect(session.activatedAnything == false, "a non-resuming end took the session")
        #expect(model.listeningAccrual.isMeasuring == false)
        await model.stopForSessionBoundary()
    }

    @Test("the headphones going away pauses; any other route change changes nothing",
          .timeLimit(.minutes(1)))
    func oldDeviceUnavailablePauses() async throws {
        let playing = try await Self.playing()
        defer { playing.fixture.cleanUp() }
        let (model, session) = (playing.model, playing.session)

        session.send(.routeChanged(.other))
        await AudioSessionWait.quiesce()
        #expect(model.isPlaying, "an unrelated route change stopped playback")
        #expect(await model.player.isPlaybackRequestedForTest)

        session.send(.routeChanged(.oldDeviceUnavailable))
        #expect(await AudioSessionWait.until { model.isPlaying == false }, "unplugging did not pause")
        #expect(await model.player.isPlaybackRequestedForTest == false)
        #expect(model.listeningAccrual.isMeasuring == false)
        await model.stopForSessionBoundary()
    }

    @Test("a media-services reset pauses, rebuilds, and the next play works", .timeLimit(.minutes(1)))
    func mediaServicesResetPausesAndRebuilds() async throws {
        let playing = try await Self.playing()
        defer { playing.fixture.cleanUp() }
        let (model, session) = (playing.model, playing.session)
        let rebuildsBefore = await model.player.queueRebuildsForTest

        session.send(.mediaServicesReset)
        #expect(await AudioSessionWait.until { model.isPlaying == false }, "the reset did not stop playback")
        #expect(await model.player.isPlaybackRequestedForTest == false)
        #expect(model.listeningAccrual.isMeasuring == false)
        // Every item the old media server played is dead: the queue is rebuilt.
        var rebuilt = false
        for _ in 0..<2_000 where !rebuilt {
            rebuilt = await model.player.queueRebuildsForTest == rebuildsBefore + 1
            if !rebuilt { try? await Task.sleep(for: .milliseconds(1)) }
        }
        #expect(rebuilt, "the reset did not rebuild the queue from fresh items")
        // Nothing is re-taken on the system's word; the listener's next tap does it.
        await AudioSessionWait.quiesce()
        #expect(session.activatedAnything == false, "the reset re-took the session unasked: \(session.calls)")

        await model.togglePlayPause()

        // The old session is gone, so the category is set again, not just the
        // activation — and the rebuilt queue accepts the play.
        #expect(session.calls == [.setCategory, .activate])
        #expect(await model.player.isPlaybackRequestedForTest, "the rebuilt queue refused the next play")
        #expect(await AudioSessionWait.until { model.isPlaying })
        await model.stopForSessionBoundary()
    }
}
