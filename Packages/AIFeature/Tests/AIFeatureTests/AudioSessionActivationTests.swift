import Foundation
import Models
import Testing
@testable import AIFeature

// CL-020 — the audio session is taken on the listener's word, and given back.
//
// A `.playback` session is not mixable. `AudioPlayerModel.init` used to activate
// one from a task it started itself, and the model is built when the account
// scope opens (`SessionScope`), so launching the app silenced whatever the
// listener was playing in another app before they had touched anything. The
// session-boundary resume did the same with nothing playing, a setup failure was
// swallowed under a comment calling it harmless, and nothing ever gave the
// session back — so the other app's audio never resumed.
//
// Every test here drives the model through a ``RecordingAudioSession`` and so
// EXECUTES on the host `swift test` lane. The accepted-play cases load a real
// chapter of local silence (`AudioTransportFixtures.silentPlan`) — the actor's
// `AVQueuePlayer` is never pointed at a remote URL.

@MainActor
@Suite("Audio session activation (CL-020)", .serialized)
struct AudioSessionActivationTests {

    private static let bookId = "b-atomic-habits"

    // MARK: - Nothing is taken before the listener asks

    @Test("constructing the model never activates the session", .timeLimit(.minutes(1)))
    func constructingModelNeverActivatesSession() async {
        let session = RecordingAudioSession()
        let model = AudioListeningHarness.makeModel(clock: AudioListeningClock(), audioSession: session)

        // Whatever `init` scheduled has had its chance to run.
        await AudioSessionWait.quiesce()

        #expect(session.activatedAnything == false, "init took the session: \(session.calls)")
        // It did subscribe to the session's events — observing is not taking.
        #expect(session.hasSubscriber)
        await model.stopForSessionBoundary()
    }

    @Test("resuming a session boundary with nothing playing never activates", .timeLimit(.minutes(1)))
    func resumeWithNothingPlayingNeverActivates() async {
        let session = RecordingAudioSession()
        let model = AudioListeningHarness.makeModel(clock: AudioListeningClock(), audioSession: session)

        let shouldResume = await model.pauseForSessionBoundary()
        #expect(shouldResume == false)
        await model.resumeAfterSessionBoundary(shouldResumePlayback: shouldResume)
        await AudioSessionWait.quiesce()

        #expect(session.activatedAnything == false, "a resume took the session: \(session.calls)")
        await model.stopForSessionBoundary()
    }

    @Test("the first accepted play takes the session before anything plays", .timeLimit(.minutes(1)))
    func acceptedPlayActivatesBeforePlayback() async throws {
        let fixture = try AudioTransportFixtures.silentPlan(bookId: Self.bookId)
        defer { fixture.cleanUp() }
        let session = RecordingAudioSession()
        let repository = FakeAudioRepository(plan: fixture.plan)
        let model = AudioListeningHarness.makeModel(
            clock: AudioListeningClock(), repository: repository, audioSession: session
        )
        #expect(await AudioSessionWait.subscriber(model))

        await model.play(bookId: Self.bookId, chapterNumber: 1)

        #expect(session.calls == [.setCategory, .activate])
        #expect(await model.player.isPlaybackRequestedForTest)
        #expect(model.listeningAccrual.isMeasuring)
        await model.stopForSessionBoundary()
    }

    // MARK: - A failure to take it is surfaced, and credits nothing

    @Test(
        "a category or activation failure surfaces as a failure phase and starts no accrual",
        .timeLimit(.minutes(1)),
        arguments: [true, false]
    )
    func categoryFailureSurfacesAsFailurePhase(failsCategory: Bool) async throws {
        let fixture = try AudioTransportFixtures.silentPlan(bookId: Self.bookId)
        defer { fixture.cleanUp() }
        let session = RecordingAudioSession()
        session.failsCategory = failsCategory
        session.failsActivation = !failsCategory
        let repository = FakeAudioRepository(plan: fixture.plan)
        let model = AudioListeningHarness.makeModel(
            clock: AudioListeningClock(), repository: repository, audioSession: session
        )
        #expect(await AudioSessionWait.subscriber(model))

        await model.play(bookId: Self.bookId, chapterNumber: 1)
        await AudioSessionWait.quiesce()

        #expect(model.phase == .error(AudioPlayerModel.audioSessionUnavailableMessage))
        #expect(model.phase.statusMessage?.contains("try again") == true, "the text is not actionable")
        #expect(model.canRetryPlayback, "the failure offers no way to try again")
        #expect(model.isPlaying == false)
        #expect(model.listeningAccrual.isMeasuring == false, "a failed activation started the clock")
        #expect(model.hasListeningHeartbeatForTest == false)
        #expect(await model.player.isPlaybackRequestedForTest == false)
        // Nothing billable was asked for on the strength of a session it never got.
        #expect(await repository.fetchCallCount == 0)
        await model.stopForSessionBoundary()
    }

    // MARK: - Given back when nothing is left to play

    enum PlaybackEnd: String, CaseIterable, Sendable, CustomTestStringConvertible {
        case chapterEndWithoutAutoAdvance
        case endOfChapterSleepTimer
        case minutesSleepTimer
        case failureLeavingNothingAudible
        case sessionBoundaryStop

        var testDescription: String { rawValue }
    }

    @Test(
        "playback that ends with nothing queued gives the session back, notifying others",
        .timeLimit(.minutes(1)),
        arguments: PlaybackEnd.allCases
    )
    func playbackEndDeactivatesNotifyingOthers(_ end: PlaybackEnd) async throws {
        let fixture = try AudioTransportFixtures.silentPlan(bookId: Self.bookId)
        defer { fixture.cleanUp() }
        let session = RecordingAudioSession()
        // No next chapter can be prefetched: the chapter end below has nothing
        // to advance into.
        let repository = FakeAudioRepository(plan: fixture.plan)
        let model = AudioListeningHarness.makeModel(
            clock: AudioListeningClock(), repository: repository, audioSession: session
        )
        #expect(await AudioSessionWait.subscriber(model))
        await model.play(bookId: Self.bookId, chapterNumber: 1)
        #expect(session.calls == [.setCategory, .activate], "the play never took the session")
        #expect(model.isPlaying)

        switch end {
        case .chapterEndWithoutAutoAdvance:
            await model.player.handleChapterEndForTest()
        case .endOfChapterSleepTimer:
            await model.setSleepTimer(.endOfChapter)
            await model.player.handleChapterEndForTest()
        case .minutesSleepTimer:
            await model.player.sleepTimerFired()
        case .failureLeavingNothingAudible:
            // What the actor emits after it has stopped a failed item.
            await model.player.pause()
            model.handle(.failed(.offline))
        case .sessionBoundaryStop:
            await model.stopForSessionBoundary()
        }

        #expect(
            await AudioSessionWait.until { session.calls.last == .deactivateNotifyingOthers },
            "\(end.rawValue) did not give the session back: \(session.calls)"
        )
        #expect(session.calls.filter { $0 == .deactivateNotifyingOthers }.count == 1)
        #expect(model.isPlaying == false)
        #expect(model.listeningAccrual.isMeasuring == false)
        await model.stopForSessionBoundary()
        // Given back once: a second teardown does not deactivate a session it no longer holds.
        #expect(session.calls.filter { $0 == .deactivateNotifyingOthers }.count == 1)
    }

    @Test("a play with nothing queued takes no session", .timeLimit(.minutes(1)))
    func playWithNothingQueuedTakesNoSession() async {
        let session = RecordingAudioSession()
        let model = AudioListeningHarness.makeModel(clock: AudioListeningClock(), audioSession: session)

        // The mini-player / lock-screen play with no chapter loaded.
        await model.togglePlayPause()
        await AudioSessionWait.quiesce()

        #expect(session.calls.isEmpty, "a refused play took the session: \(session.calls)")
        #expect(await model.player.isPlaybackRequestedForTest == false)
        await model.stopForSessionBoundary()
    }

    @Test("a listener's own pause keeps the session, and playing again after an end re-takes it",
          .timeLimit(.minutes(1)))
    func pauseKeepsSessionAndReplayRetakesIt() async throws {
        let fixture = try AudioTransportFixtures.silentPlan(bookId: Self.bookId)
        defer { fixture.cleanUp() }
        let session = RecordingAudioSession()
        let model = AudioListeningHarness.makeModel(
            clock: AudioListeningClock(),
            repository: FakeAudioRepository(plan: fixture.plan),
            audioSession: session
        )
        #expect(await AudioSessionWait.subscriber(model))
        await model.play(bookId: Self.bookId, chapterNumber: 1)

        // Paused from the app: the lock screen must still be able to resume it.
        await model.togglePlayPause()
        await AudioSessionWait.quiesce()
        #expect(session.calls == [.setCategory, .activate])

        await model.togglePlayPause()
        await model.player.sleepTimerFired()
        #expect(await AudioSessionWait.until { session.calls.last == .deactivateNotifyingOthers })
        session.forgetCalls()

        // The session was given back, so this tap has to take it again first.
        await model.togglePlayPause()
        #expect(session.calls == [.setCategory, .activate])
        #expect(await model.player.isPlaybackRequestedForTest)
        await model.stopForSessionBoundary()
    }
}
