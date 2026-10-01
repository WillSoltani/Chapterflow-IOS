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

// MARK: - Interruptions, route changes and media-services resets (CL-085)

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

// MARK: - The recording session double

/// A recording ``AudioSessionControlling``: every call the model makes, in
/// order, plus a way to inject a failure and to deliver system events.
///
/// This is what lets the host `swift test` lane EXECUTE the session rules
/// (CL-020, CL-085). The production controller's own work — forwarding to
/// `AVAudioSession` and decoding notification `userInfo` — is iOS-only and is
/// not evaluated here.
@MainActor
final class RecordingAudioSession: AudioSessionControlling {

    enum Call: Equatable, CustomStringConvertible {
        case setCategory
        case activate
        case deactivateNotifyingOthers

        var description: String {
            switch self {
            case .setCategory: return "setCategory(.playback, .spokenAudio)"
            case .activate: return "setActive(true)"
            case .deactivateNotifyingOthers: return "setActive(false, .notifyOthersOnDeactivation)"
            }
        }
    }

    struct Refused: Error, LocalizedError {
        var errorDescription: String? { "session refused (test)" }
    }

    private(set) var calls: [Call] = []
    var failsCategory = false
    var failsActivation = false
    private var continuations: [AsyncStream<AudioSessionEvent>.Continuation] = []

    func setSpokenAudioPlaybackCategory() throws {
        calls.append(.setCategory)
        if failsCategory { throw Refused() }
    }

    func activate() throws {
        calls.append(.activate)
        if failsActivation { throw Refused() }
    }

    func deactivateNotifyingOthers() throws {
        calls.append(.deactivateNotifyingOthers)
    }

    func events() -> AsyncStream<AudioSessionEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: AudioSessionEvent.self)
        continuations.append(continuation)
        return stream
    }

    /// Delivers `event` to every live subscriber, as the system would.
    func send(_ event: AudioSessionEvent) {
        continuations.forEach { $0.yield(event) }
    }

    var hasSubscriber: Bool { !continuations.isEmpty }

    /// Whether anything asked for the session to be taken.
    var activatedAnything: Bool { calls.contains(.setCategory) || calls.contains(.activate) }

    func forgetCalls() { calls.removeAll() }
}

/// Bounded waits shared by the session suites.
///
/// Wall-clock polls rather than yields, for the reason
/// `AudioListenEntryTruthTests.settle` gives: the model's stream consumer is a
/// main-actor task, and under `--parallel` a yield-bounded gate can spend its
/// whole budget without letting that task run. ~2 s, then the caller's
/// assertion fails — never a hang.
@MainActor
enum AudioSessionWait {
    static func until(_ condition: @MainActor () -> Bool, maxPolls: Int = 2_000) async -> Bool {
        for _ in 0..<maxPolls {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    /// Waits for the model's own actor subscription (see
    /// `AudioListenEntryTruthTests.awaitSubscriber`).
    static func subscriber(_ model: AudioPlayerModel) async -> Bool {
        for _ in 0..<2_000 {
            if await model.player.awaitSubscriberForTest(maxYields: 0) { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await model.player.awaitSubscriberForTest(maxYields: 0)
    }

    /// Lets tasks the model started in `init` (or a resume) run, so an eager
    /// activation scheduled there would be recorded before the assertion.
    static func quiesce() async {
        for _ in 0..<50 { try? await Task.sleep(for: .milliseconds(1)) }
    }
}
