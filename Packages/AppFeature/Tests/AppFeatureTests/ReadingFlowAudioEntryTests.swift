import AIFeature
import CoreKit
import LibraryFeature
import Foundation
import Models
import Persistence
import ReaderFeature
import Testing
@testable import AppFeature

// CL-021 — narration has an entry point in the reader, offered by one predicate.
//
// `AudioPlayerModel.play(bookId:chapterNumber:…)` had no in-app caller: nothing
// assigned `ReaderModel.onListen` (`ReadingFlowView` assigned `onTakeQuiz` only),
// so `ChapterEndCTA` never drew Listen and no other control existed. These tests
// drive the reader host's own wiring (`ReadingFlowView.wireNarration` /
// `startNarration`, which the toolbar's Listen and `ChapterEndCTA`'s both call)
// against a real `ReaderModel` and a real `AudioPlayerModel`.
//
// The plans served here have NO segments, so the actor never points an
// `AVQueuePlayer` at a network URL from inside the suite; what is asserted is the
// request the entry point makes, which is the thing that was missing.

@MainActor
@Suite("Reading flow audio entry (CL-021)", .serialized)
struct ReadingFlowAudioEntryTests {

    private static let bookId = "b-atomic-habits"

    private static func makeReader(chapter: Int) -> ReaderModel {
        let suite = "ReadingFlowAudioEntryTests.\(UUID().uuidString)"
        return ReaderModel(
            bookId: bookId,
            chapterNumber: chapter,
            variantFamily: .emh,
            repository: FakeReaderRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "a."),
            reachability: ReachabilityService(),
            connectivityCheck: { true }
        )
    }

    private static func makePlayer(
        repository: FakeAudioRepository,
        isPro: Bool
    ) -> AudioPlayerModel {
        let suite = "ReadingFlowAudioEntryTests.player.\(UUID().uuidString)"
        return AudioPlayerModel(
            player: AudioPlayer(repository: repository),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "a."),
            offersListen: { isPro }
        )
    }

    private static func emptyPlan(chapter: Int) -> AudioNarrationPlan {
        .makeFake(bookId: bookId, chapterNumber: chapter, segmentDurations: [])
    }

    /// Bounded wall-clock poll; the caller asserts the result (~2 s, never a hang).
    private static func settle(_ condition: @MainActor () async -> Bool) async -> Bool {
        for _ in 0..<2_000 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await condition()
    }

    // MARK: - A Pro reader starts narration of the chapter on screen

    @Test("Listen starts narration for the chapter on screen, from both controls", .timeLimit(.minutes(1)))
    func listenStartsNarrationForChapterOnScreen() async throws {
        let repository = FakeAudioRepository(plan: Self.emptyPlan(chapter: 3))
        let audio = Self.makePlayer(repository: repository, isPro: true)
        let reader = Self.makeReader(chapter: 3)
        var needsProShown = false

        ReadingFlowView.wireNarration(readerModel: reader, audio: audio) { needsProShown = true }

        // ChapterEndCTA draws Listen exactly when this is non-nil.
        let onListen = try #require(reader.onListen, "the reader host assigned no Listen action")
        onListen()
        #expect(
            await Self.settle {
                await repository.planFetchHistory.contains { $0.bookId == Self.bookId && $0.chapterNumber == 3 }
            },
            "the chapter-end Listen made no play request for the chapter on screen"
        )

        // The toolbar's Listen takes the same path.
        let before = await repository.fetchCallCount
        ReadingFlowView.startNarration(of: reader, with: audio) { needsProShown = true }
        #expect(
            await Self.settle { await repository.fetchCallCount == before + 1 },
            "the toolbar Listen made no play request"
        )
        #expect(await repository.planFetchHistory.allSatisfy { $0.bookId == Self.bookId && $0.chapterNumber == 3 })
        #expect(needsProShown == false)
        // A request the player made through `play(...)` is one it can retry.
        #expect(audio.canRetryPlayback)
        await audio.stopForSessionBoundary()
    }

    // MARK: - A reader who is not (confirmed) Pro never meets a generic error

    @Test("a non-Pro reader is offered no Listen, and a stale control states the Pro rule",
          .timeLimit(.minutes(1)))
    func nonProListenNeverShowsGenericAudioError() async {
        let repository = FakeAudioRepository(plan: Self.emptyPlan(chapter: 2))
        let audio = Self.makePlayer(repository: repository, isPro: false)
        let reader = Self.makeReader(chapter: 2)
        reader.onListen = {}  // a stale assignment the wiring must withdraw
        var needsProShown = false

        ReadingFlowView.wireNarration(readerModel: reader, audio: audio) { needsProShown = true }
        #expect(reader.onListen == nil, "Listen is offered to a reader who is not Pro")
        #expect(audio.offersListen == false)

        // A control drawn a moment before the entitlement changed.
        ReadingFlowView.startNarration(of: reader, with: audio) { needsProShown = true }
        for _ in 0..<50 { try? await Task.sleep(for: .milliseconds(1)) }

        #expect(needsProShown, "the non-Pro tap said nothing")
        #expect(await repository.fetchCallCount == 0, "a non-Pro tap sent a billable plan GET")
        #expect(audio.phase == .idle, "a non-Pro tap reached the audio error surface: \(audio.phase)")
        await audio.stopForSessionBoundary()
    }

    @Test("a plan-route 403 is stated as needing Pro, never as a load failure", .timeLimit(.minutes(1)))
    func planRouteForbiddenIsStatedAsNeedsPro() async {
        // The client believed Pro; the server's gate (`audio/route.ts:385-388`,
        // 403 `pro_required`, mapped to `.forbidden` by `ErrorEnvelope`) did not.
        let repository = FakeAudioRepository(errorToThrow: AppError.forbidden)
        let audio = Self.makePlayer(repository: repository, isPro: true)
        let reader = Self.makeReader(chapter: 1)

        ReadingFlowView.startNarration(of: reader, with: audio) {}
        #expect(await Self.settle { audio.phase != .idle && audio.phase != .loading })

        #expect(audio.phase == .requiresPro)
        #expect(audio.phase.statusMessage == "Listening to chapters is part of ChapterFlow Pro.")
        // Not a failure the listener is invited to retry into another billable 403.
        #expect(audio.canRetryPlayback == false)
        await audio.stopForSessionBoundary()
    }

    /// W6-STORE-INTEGRITY (V5-19, red-team B): the same gate as the server sends it
    /// once the W8 deploy guarantees the code, the typed 403 `pro_required`
    /// (`audio/route.ts:385-388` at backend f6c776d). The bare case above stays.
    @Test("a typed plan-route pro_required is stated as needing Pro", .timeLimit(.minutes(1)))
    func typedProRequiredShowsRequiresPro() async {
        let repository = FakeAudioRepository(errorToThrow: AppError.server(
            code: "pro_required",
            message: "Audio mode requires a Pro subscription",
            requestId: "req-typed4xx000000001",
            refusal: .forbidden
        ))
        let audio = Self.makePlayer(repository: repository, isPro: true)
        let reader = Self.makeReader(chapter: 1)

        ReadingFlowView.startNarration(of: reader, with: audio) {}
        #expect(await Self.settle { audio.phase != .idle && audio.phase != .loading })

        #expect(audio.phase == .requiresPro)
        #expect(audio.phase.statusMessage == "Listening to chapters is part of ChapterFlow Pro.")
        #expect(audio.canRetryPlayback == false)
        await audio.stopForSessionBoundary()
    }

    // MARK: - The predicate enters through the account scope

    @Test("Listen is offered only on the server-confirmed entitlement, and never by default")
    func offerListenIsTheConfirmedEntitlement() throws {
        // Unknown is not Pro: a player built without the predicate offers nothing.
        let suite = "ReadingFlowAudioEntryTests.default.\(UUID().uuidString)"
        let unconfigured = AudioPlayerModel(
            player: AudioPlayer(repository: FakeAudioRepository()),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "a.")
        )
        #expect(unconfigured.offersListen == false)

        // The account scope backs the predicate with `EntitlementService.isPro`,
        // which is false until the backend confirms Pro. A source pin: the
        // private graph that builds it needs a live session and persistence,
        // which no host test constructs.
        let scope = try String(contentsOf: Self.appFeatureSources.appending(path: "SessionScope.swift"), encoding: .utf8)
        // OD-19 composes the served `audio_narration` kill switch into the same
        // single predicate; the entitlement half is unchanged.
        #expect(scope.contains("offersListen: { [weak entitlementService] in RemoteKillSwitches.offersListen(isPro: entitlementService?.isPro ?? false, flags: RemoteKillSwitches.current) }"))
        #expect(scope.components(separatedBy: "offersListen:").count == 2, "a second Listen predicate entered the scope")
    }

    // MARK: - The cover's own content injects the player (no known-issue history)

    /// A second pin on CL-021, one that never sat inside `withKnownIssue`.
    /// `readerCoverInheritsTheAudioPlayerEnvironment` lost its wrapper in the
    /// same commit that added the `AppRootView` line (`1f693c6`), so reverting
    /// that whole commit brings the wrapper back and the missing line is
    /// recorded as a known issue, not a failure. This test has no wrapper to
    /// restore: deleting the line, or reverting `1f693c6`, fails it.
    ///
    /// It is anchored on the presentation, not on the view. The injections on
    /// the tab view and on the mini player sit BEFORE the cover's modifier and
    /// do not reach the cover, so only an injection between the
    /// `.fullScreenCover(` that builds `ReadingFlowView` and its `#endif`
    /// counts, and there must be exactly one.
    @Test("the reader cover's content injects the account's audio player exactly once")
    func readerCoverContentInjectsThePlayerOnce() throws {
        let root = try String(contentsOf: Self.appFeatureSources.appending(path: "AppRootView.swift"), encoding: .utf8)
        let reader = try #require(root.range(of: "ReadingFlowView("), "AppRootView no longer builds the reader")
        let cover = try #require(
            root.range(of: ".fullScreenCover(", options: .backwards, range: root.startIndex..<reader.lowerBound),
            "the reader is not built inside a .fullScreenCover"
        )
        let coverEnd = try #require(root.range(of: "#endif", range: reader.upperBound..<root.endIndex))
        let injections = root[cover.lowerBound..<coverEnd.lowerBound]
            .components(separatedBy: ".environment(model.sessionCoordinator.audioPlayerModel)").count - 1
        #expect(injections == 1, "the reader cover injects the account's audio player \(injections) time(s), not exactly once")
    }

    private static var appFeatureSources: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/AppFeature")
    }

    // MARK: - The reader cover receives the player

    /// `ReadingFlowView` reads the player from the environment instead of taking
    /// a new initializer argument. That is only sound where the reader cover
    /// takes its environment from, and a presentation takes it from the place
    /// its modifier sits — NOT from views nested inside that modifier.
    /// `AppRootView` injects the player on the tab view INSIDE `.fullScreenCover`
    /// (`:385`), so that alone does not reach the cover: the XCUI journey
    /// `AudioListenJourneyTests` at `86c6be2` found no Listen control, and the
    /// same journey passed once the line below was added (throwaway worktree,
    /// W1-AUDIO-DOWNLOADS report).
    ///
    /// The line was added at wave-1 integration (declared wiring, CL-021), so
    /// the expectation now holds outright: removing the line fails this test.
    @Test("the reader cover receives the audio player")
    func readerCoverInheritsTheAudioPlayerEnvironment() throws {
        let sources = Self.appFeatureSources
        let root = try String(contentsOf: sources.appending(path: "AppRootView.swift"), encoding: .utf8)
        let reader = try #require(root.range(of: "ReadingFlowView("))
        let coverEnd = try #require(root.range(of: "#endif", range: reader.upperBound..<root.endIndex))
        let coverContent = root[reader.lowerBound..<coverEnd.lowerBound]

        let flow = try String(contentsOf: sources.appending(path: "ReadingFlowView.swift"), encoding: .utf8)
        #expect(flow.contains("@Environment(AudioPlayerModel.self) private var audioPlayer"))

        #expect(
            coverContent.contains(".environment(model.sessionCoordinator.audioPlayerModel)"),
            "the reader cover is built without the account's audio player"
        )
    }
}

// MARK: - CL-023: the account scope claims its background-session events
//
// Kept in this file for the package's file ceiling; the suite stands alone. The
// app delegate's `handleEventsForBackgroundURLSession` is compiled only for
// iOS, so what runs here is the half it hands to: the process-wide store the
// delegate delivers into, and the REAL session graph whose activation claims
// this account's identifier.

@MainActor
@Suite("Background URLSession events reach only the active account (CL-023)", .serialized)
struct BackgroundURLSessionEventsTests {

    private final class Calls: @unchecked Sendable {
        var own = 0
        var foreign = 0
    }

    @Test("an active scope claims its own events and releases another account's", .timeLimit(.minutes(1)))
    func activeScopeClaimsOwnEventsAndReleasesForeign() async throws {
        let graph = try await makeEngagementSeamGraph()
        await graph.activate()
        let calls = Calls()
        let events = BackgroundURLSessionEvents.shared

        events.deliver(identifier: graph.downloadManager.backgroundSessionIdentifier) { calls.own += 1 }
        events.deliver(identifier: "com.chapterflow.ios.audio-segment-dl.v1.foreign-\(UUID().uuidString)") {
            calls.foreign += 1
        }
        await settleOnMain(reason: "the foreign handler released") { calls.foreign == 1 }
        #expect(calls.foreign == 1, "another account's handler was held by the active account")
        // Claimed by this account's session: it waits for that session's events.
        #expect(calls.own == 0, "the handler was released before its session's events were delivered")

        // Ending the scope ends the session, and a session that ends releases
        // what it was holding — once.
        await graph.invalidate()
        await settleOnMain(reason: "the own handler released") { calls.own == 1 }
        #expect(calls.own == 1)
    }
}
