import AIFeature
import CoreKit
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
        #expect(scope.contains("offersListen: { [weak entitlementService] in entitlementService?.isPro ?? false }"))
        #expect(scope.components(separatedBy: "offersListen:").count == 2, "a second Listen predicate entered the scope")
    }

    private static var appFeatureSources: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/AppFeature")
    }

    // MARK: - The reader cover inherits the player

    /// `ReadingFlowView` reads the player from the environment instead of taking
    /// a new initializer argument, which is only sound while `AppRootView`
    /// injects it ABOVE the `.fullScreenCover` that builds the reader. A source
    /// pin, because an environment object missing at runtime is found by no
    /// host test: the optional read would silently offer no narration.
    @Test("the reader cover inherits the audio player from AppRootView's environment")
    func readerCoverInheritsTheAudioPlayerEnvironment() throws {
        let sources = Self.appFeatureSources
        let root = try String(contentsOf: sources.appending(path: "AppRootView.swift"), encoding: .utf8)
        // The cover that builds the reader, then the injection that precedes it
        // in the same modifier chain (the view has other covers above it).
        let reader = try #require(root.range(of: "ReadingFlowView("))
        let cover = try #require(root.range(of: ".fullScreenCover(", options: .backwards, range: root.startIndex..<reader.lowerBound))
        // Same indentation as the cover: a modifier on the same chain, not the
        // copy handed to the root mini-player inside its `safeAreaInset` closure.
        let lineStart = try #require(root.range(of: "\n", options: .backwards, range: root.startIndex..<cover.lowerBound))
        let indent = root[lineStart.upperBound..<cover.lowerBound]
        #expect(!indent.isEmpty && indent.allSatisfy { $0 == " " })
        let injection = try #require(
            root.range(
                of: "\n\(indent).environment(model.sessionCoordinator.audioPlayerModel)\n",
                options: .backwards,
                range: root.startIndex..<cover.lowerBound
            ),
            "no audio-player injection precedes the reader cover on its modifier chain"
        )
        let between = root[injection.upperBound..<cover.lowerBound]
        #expect(between.count < 600, "the injection is not on the reader cover's modifier chain")
        #expect(!between.contains("var body"), "the injection is in a different view")

        let flow = try String(contentsOf: sources.appending(path: "ReadingFlowView.swift"), encoding: .utf8)
        #expect(flow.contains("@Environment(AudioPlayerModel.self) private var audioPlayer"))
    }
}
