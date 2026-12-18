import CoreKit
import Foundation
import Testing
@testable import AIFeature
import Models
import Networking
import Persistence

// MARK: - Failure visibility

// WP-AUDIO-02 — the failure that used to be silent.
//
// When `loadChapter` failed, `plan` stayed nil, the mini-player gated ITSELF off
// on that nil plan, and a tapped Listen produced NOTHING: no message, no retry,
// no explanation (AGENTS §14). The bar now shows on the phase instead — which
// makes a second obligation: a state the user cannot leave is not a fix, so the
// failure must also be dismissable.

@MainActor
@Suite("Audio failure visibility")
struct AudioFailureVisibilityTests {

    private static let bookId = "b-atomic-habits"

    @Test("a load that fails offline is visible, named and retryable")
    func failedLoadIsVisible() async throws {
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(errorToThrow: URLError(.notConnectedToInternet))
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)

        await model.play(bookId: Self.bookId, chapterNumber: 1)

        // The bar appears at all — its old gate required a loaded plan, which a
        // failed load never produces.
        #expect(model.showMiniPlayer)
        #expect(model.phase == .offline)
        #expect(model.phase.statusMessage?.isEmpty == false)
        #expect(model.phase.statusSymbolName != nil)
        #expect(model.canRetryPlayback)

        await model.stopForSessionBoundary()
    }

    @Test("a server refusal is reported as itself, not as being offline")
    func serverRefusalIsNotCalledOffline() {
        // Telling a listener to check their connection when the server answered
        // and said no sends them to fix something that is not broken.
        #expect(AudioPlayerPhase.forFailure(AppError.offline) == .offline)
        #expect(AudioPlayerPhase.forFailure(URLError(.notConnectedToInternet)) == .offline)
        #expect(AudioPlayerPhase.isConnectivityFailure(AppError.notFound) == false)
        #expect(
            AudioPlayerPhase.isConnectivityFailure(
                AppError.server(code: "x", message: "y", requestId: nil)
            ) == false
        )
        if case .error = AudioPlayerPhase.forFailure(AppError.notFound) {} else {
            Issue.record("a server refusal must keep its own description")
        }
    }

    // W6-STORE-INTEGRITY (V5-19, red-team B): the plan route's typed 403
    // `pro_required` (`audio/route.ts:385-388` at backend f6c776d) is the Pro
    // gate as itself; the bare `.forbidden` arm stays until the W8 deploy.
    @Test("a typed pro_required plan refusal is requiresPro, as is the bare 403")
    func typedProRequiredIsRequiresPro() {
        let typed = AppError.server(
            code: "pro_required",
            message: "Audio mode requires a Pro subscription",
            requestId: "req-typed4xx000000001",
            refusal: .forbidden
        )
        #expect(AudioPlayerPhase.forFailure(typed) == .requiresPro)
        #expect(AudioPlayerPhase.forFailure(AppError.forbidden) == .requiresPro)
        // Another typed 403 is not the Pro gate.
        let locked = AppError.server(code: "chapter_locked", message: "m", requestId: nil, refusal: .forbidden)
        #expect(AudioPlayerPhase.forFailure(locked) != .requiresPro)
    }

    @Test("the offline message promises nothing about downloads")
    func offlineMessageMakesNoDownloadClaim() {
        // This app cannot yet play a chapter's audio without a connection
        // (drift ledger: audio-plan.get [offline_playback]). A message telling a
        // listener that downloaded chapters play offline would send them out of
        // range on a promise the device cannot keep.
        let message = AudioPlayerPhase.offline.statusMessage ?? ""
        #expect(message.isEmpty == false)
        #expect(message.lowercased().contains("download") == false)
    }

    @Test("a failed Listen can be dismissed, and does not come back")
    func failureIsDismissable() async throws {
        // The bar is owned by the ROOT tab view, so before this a single failed
        // Listen pinned "Audio unavailable" above every tab for the rest of the
        // session, with no control that could remove it.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(errorToThrow: URLError(.notConnectedToInternet))
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        await model.play(bookId: Self.bookId, chapterNumber: 1)
        #expect(model.showMiniPlayer)

        model.dismissPlaybackFailure()

        #expect(model.phase == .idle)
        #expect(model.showMiniPlayer == false)
        // Nothing left on screen to retry from, so nothing claims one is possible.
        #expect(model.canRetryPlayback == false)

        await model.stopForSessionBoundary()
    }

    @Test("dismiss is refused while a chapter is actually playing")
    func dismissCannotHideLivePlayback() async throws {
        // It is a way out of a failure, not a second stop button: hiding a bar
        // over audio that is still playing would be a lie in the other direction.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(plan: fixture.plan)
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)

        model.dismissPlaybackFailure()

        #expect(model.phase == .ready)
        #expect(model.showMiniPlayer)
        #expect(model.plan != nil)

        await model.stopForSessionBoundary()
    }

    @Test("a failed load over a playing chapter keeps its transport, its bar and its minutes")
    func failureOverLivePlaybackCannotHideOrLoseTheAudio() async throws {
        // Nothing pauses or clears the queue before the plan fetch — only a plan
        // that ARRIVES rebuilds it — so a load that fails leaves the PREVIOUS
        // chapter audible while the phase says failure. The failure surface then
        // got three things wrong at once: the play/pause button was replaced by
        // retry+dismiss, so the only in-app transport disappeared; dismiss hid
        // the whole bar (gated on `phase != .idle`) and cleared the lock screen
        // over audio that kept playing; and every millisecond of that audible
        // playback was measured as zero. Reachable in production from
        // `AppRootView`'s `pendingAudioPlay` handler, which fires while another
        // chapter is playing.
        let fixture = try AudioTransportFixtures.silentPlan(bookId: Self.bookId)
        defer { fixture.cleanUp() }
        let clock = AudioListeningClock()
        let repository = FlakyPlanRepository(isFailing: false, plan: fixture.plan)
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository, bookId: Self.bookId, chapterNumber: 1
        )
        AudioListeningHarness.beginSession(model)
        #expect(model.isPlaying)

        await repository.setFailing(true)
        await model.play(bookId: Self.bookId, chapterNumber: 2)

        #expect(model.phase == .offline)
        // Chapter 1 was never stopped: it is still coming out of the speaker.
        #expect(model.isPlaying)
        // So the bar refuses to be dismissed out from under it, and the X is not
        // offered at all — the view keys on the same property.
        #expect(model.canDismissPlaybackFailure == false)
        model.dismissPlaybackFailure()
        #expect(model.phase == .offline)
        #expect(model.showMiniPlayer)
        #expect(model.plan?.chapterNumber == 1)

        // The audible minutes are measured and reported — against the chapter
        // that is playing, not the one that failed to load.
        #expect(model.hasListeningHeartbeatForTest)
        clock.advance(60)
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()
        #expect(await repository.postedListeningSeconds() == [60.0])
        #expect(await repository.postedChapters() == [1])

        // The transport is still there and still works, and pausing is what
        // makes the bar dismissable.
        await model.togglePlayPause()
        model.handle(.playingChanged(false))
        #expect(model.isPlaying == false)
        #expect(model.canDismissPlaybackFailure)
        model.dismissPlaybackFailure()
        #expect(model.phase == .idle)
        #expect(model.showMiniPlayer == false)

        await model.stopForSessionBoundary()
    }

    @Test("retry replays the same chapter, and succeeds when the link returns")
    func retryReplaysTheSameChapter() async throws {
        // The retry SUCCEEDS below, so this load reaches the real
        // `AVQueuePlayer`: local assets, not `makeFake`'s remote URLs.
        let fixture = try AudioTransportFixtures.silentPlan(bookId: Self.bookId, chapterNumber: 4)
        defer { fixture.cleanUp() }
        let clock = AudioListeningClock()
        let repository = FlakyPlanRepository(plan: fixture.plan)
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)

        await model.play(bookId: Self.bookId, chapterNumber: 4, startAt: 90)
        #expect(model.phase == .offline)

        await repository.setFailing(false)
        await model.retryLastPlay()

        #expect(model.phase.isFailure == false)
        // The SAME chapter, not chapter 1 and not the last one that worked.
        #expect(await repository.requestedChapters.filter { $0 == 4 }.count == 2)

        await model.stopForSessionBoundary()
    }

    @Test("a retry after a finalized boundary does nothing")
    func retryIsRefusedAfterTeardown() async throws {
        let fixture = try AudioTransportFixtures.silentPlan(bookId: Self.bookId, chapterNumber: 4)
        defer { fixture.cleanUp() }
        let clock = AudioListeningClock()
        let repository = FlakyPlanRepository(plan: fixture.plan)
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        await model.play(bookId: Self.bookId, chapterNumber: 4)
        let attempts = await repository.requestedChapters.count

        await model.stopForSessionBoundary()
        await model.retryLastPlay()

        #expect(await repository.requestedChapters.count == attempts)
        #expect(model.phase == .idle)
    }

    @Test("a stopped player shows nothing")
    func stoppedPlayerIsIdle() async throws {
        // The looser mini-player gate must not resurrect a bar for an account
        // that has gone away.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(errorToThrow: URLError(.notConnectedToInternet))
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)
        await model.play(bookId: Self.bookId, chapterNumber: 1)
        #expect(model.showMiniPlayer)

        await model.stopForSessionBoundary()

        #expect(model.phase == .idle)
        #expect(model.showMiniPlayer == false)
        #expect(model.canRetryPlayback == false)
    }
}

// MARK: - The daily narration cap (W8-IOS-SERVER-PARITY V8-03, red-team H)

// The plan route reserves one unit of a per-reader daily allowance before it
// generates narration: 20 a UTC day, shared by listening and downloads
// (`audio/route.ts:313-322`, `audio-generation-limit-core.ts:8`), refused as 429
// `rate_limited` "You've reached today's limit for new chapter audio. Try again
// tomorrow." with NO `Retry-After` (`_lib/http.ts:443-448`; route and helper read
// at backend `220cc8ae`, live in production `e8ed5bbd6`). `ErrorEnvelope` maps
// that answer to a daily limit and a 429 with the header to a burst. Both
// values below are exactly what that mapping produces; nothing here is sent.
extension AudioFailureVisibilityTests {

    private static let dailyCapMessage =
        "You've reached today's limit for new chapter audio. Try again tomorrow."

    @Test("the daily narration cap shows the server's words, offers no retry, and can be put away")
    func dailyCapOffersNoRetry() async throws {
        let cap = AppError.rateLimited(
            retryAfter: nil,
            envelope: .init(code: "rate_limited", message: Self.dailyCapMessage, requestId: "req-audio-cap-1"),
            scope: .daily
        )
        let model = AudioListeningHarness.makeModel(
            clock: AudioListeningClock(), repository: FakeAudioRepository(errorToThrow: cap)
        )
        await model.play(bookId: Self.bookId, chapterNumber: 1)

        #expect(model.phase == .dailyLimitReached(Self.dailyCapMessage))
        #expect(model.phase.statusMessage == Self.dailyCapMessage)
        #expect(model.phase.statusSymbolName != nil)
        #expect(model.showMiniPlayer)
        // A Try again could only re-send a request the server refuses until its
        // day rolls over.
        #expect(model.canRetryPlayback == false)
        #expect(model.canDismissPlaybackFailure)
        model.dismissPlaybackFailure()
        #expect(model.phase == .idle)

        await model.stopForSessionBoundary()
    }

    @Test("a burst limit with Retry-After is not the daily cap and still offers Try again")
    func burstLimitStillOffersRetry() async throws {
        let burst = AppError.rateLimited(
            retryAfter: 30,
            envelope: .init(code: "rate_limited", message: "Too many requests.", requestId: "req-burst-1"),
            scope: .burst
        )
        let model = AudioListeningHarness.makeModel(
            clock: AudioListeningClock(), repository: FakeAudioRepository(errorToThrow: burst)
        )
        await model.play(bookId: Self.bookId, chapterNumber: 1)

        #expect(model.phase.isFailure)
        if case .dailyLimitReached = model.phase {
            Issue.record("a burst limit was read as the daily cap: \(model.phase)")
        }
        #expect(model.canRetryPlayback)

        await model.stopForSessionBoundary()
    }
}

/// A link that is down and then comes back, recording exactly what was asked for.
private actor FlakyPlanRepository: AudioRepository {
    private let base: FakeAudioRepository
    private var isFailing: Bool
    private(set) var requestedChapters: [Int] = []

    /// - Parameters:
    ///   - isFailing: whether the link is down to begin with. A test that needs
    ///     a chapter PLAYING before the link drops starts it up.
    ///   - plan: the plan a successful fetch answers with. Passed in so its
    ///     assets are REAL local files: a load that succeeds queues every
    ///     segment into a live `AVQueuePlayer` (see `AudioTransportFixtures`).
    init(isFailing: Bool = true, plan: AudioNarrationPlan) {
        self.isFailing = isFailing
        base = FakeAudioRepository(plan: plan)
    }

    func setFailing(_ failing: Bool) { isFailing = failing }

    /// What actually reached the transport, so a test can assert which chapter a
    /// measured increment was reported against.
    func postedListeningSeconds() async -> [Double?] {
        await base.postedListeningSeconds
    }

    func postedChapters() async -> [Int] {
        let history = await base.sessionEventHistory
        return history.map(\.chapterNumber)
    }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        requestedChapters.append(chapterNumber)
        if isFailing { throw URLError(.notConnectedToInternet) }
        return .makeFake(bookId: bookId, chapterNumber: chapterNumber)
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: KeyedListeningIncrement
    ) async throws {
        try await base.postAudioSessionEvent(
            event: event,
            bookId: bookId,
            chapterNumber: chapterNumber,
            sessionId: sessionId,
            increment: increment
        )
    }

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool {
        await base.enqueueUnpostedListeningSession(
            bookId: bookId, chapterNumber: chapterNumber,
            sessionId: sessionId, post: post
        )
    }
}
