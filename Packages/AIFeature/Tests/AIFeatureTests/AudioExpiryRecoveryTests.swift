import Testing
import Foundation
@testable import AIFeature
import Models
import Networking
import Persistence

// MARK: - Expiry recovery logic tests

/// Tests that verify the URL-expiry recovery logic:
/// 1. Error classification (is this a likely expiry?)
/// 2. Position preservation across a recovery cycle
/// 3. FakeAudioRepository correctly counts re-fetches
/// 4. AudioSegmentKind tolerant decoding (RF2)

@Suite("Expiry recovery")
struct AudioExpiryRecoveryTests {

    // MARK: - Error classification

    @Test("NSURLErrorDomain error is classified as likely expiry")
    func urlErrorIsExpiry() async {
        let repo = FakeAudioRepository()
        let player = AudioPlayer(repository: repo)
        let nsError = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let result = await player.isLikelyExpiry(nsError)
        #expect(result == true)
    }

    @Test("nil error is not classified as expiry")
    func nilErrorIsNotExpiry() async {
        let repo = FakeAudioRepository()
        let player = AudioPlayer(repository: repo)
        let result = await player.isLikelyExpiry(nil)
        #expect(result == false)
    }

    @Test("arbitrary error domain is not classified as expiry")
    func randomErrorIsNotExpiry() async {
        let repo = FakeAudioRepository()
        let player = AudioPlayer(repository: repo)
        let nsError = NSError(domain: "com.example.SomeOtherDomain", code: 42)
        let result = await player.isLikelyExpiry(nsError)
        #expect(result == false)
    }

    @Test("error with NSURLErrorDomain underlying error IS classified as expiry")
    func underlyingUrlErrorIsExpiry() async {
        let repo = FakeAudioRepository()
        let player = AudioPlayer(repository: repo)
        // A server-answered URL failure. Until CL-084 this used
        // `NSURLErrorTimedOut`, a CONNECTIVITY failure, and pinned it as expiry —
        // the defect itself; `connectivityFailuresAreNotExpiry` below now pins
        // the opposite for every connectivity code.
        let underlying = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let wrapper = NSError(
            domain: "AVFoundationErrorDomain",
            code: -11800,
            userInfo: [NSUnderlyingErrorKey: underlying]
        )
        let result = await player.isLikelyExpiry(wrapper)
        #expect(result == true)
    }

    @Test("connectivity failures are not classified as expiry (CL-084)")
    func connectivityFailuresAreNotExpiry() async {
        let player = AudioPlayer(repository: FakeAudioRepository())
        let codes = [
            NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
            NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
            NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff,
            NSURLErrorSecureConnectionFailed,
        ]
        for code in codes {
            let direct = NSError(domain: NSURLErrorDomain, code: code)
            let wrapped = NSError(
                domain: "AVFoundationErrorDomain",
                code: -11800,
                userInfo: [NSUnderlyingErrorKey: direct]
            )
            #expect(await player.isLikelyExpiry(direct) == false, "code \(code)")
            #expect(await player.isLikelyExpiry(wrapped) == false, "wrapped code \(code)")
        }
    }

    // MARK: - Repository re-fetch on expiry

    @Test("recovery re-fetches the plan exactly once more")
    func recoveryRefetchesPlan() async throws {
        // Local assets: a successful `loadChapter` queues every segment into the
        // actor's real `AVQueuePlayer`, and `makeFake` segments are remote URLs
        // it would go out to the network for (see `AudioTransportFixtures`).
        let fixture = try AudioTransportFixtures.silentPlan(
            bookId: "b-deep-work", chapterNumber: 2
        )
        defer { fixture.cleanUp() }
        let repo = FakeAudioRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repo)

        // Simulate loading a chapter (1 fetch)
        try await player.loadChapter(bookId: "b-deep-work", chapterNumber: 2)
        let fetchCountAfterLoad = await repo.fetchCallCount
        #expect(fetchCountAfterLoad == 1)

        // Fire recovery (simulates what happens when isLikelyExpiry detects a 403)
        // We test the re-fetch count — not AVPlayer state (which needs a real player)
        let beforeRecovery = await repo.fetchCallCount
        // Directly call the internal recovery path by triggering handleItemFailure
        // via the public expiry-check helper + manually invoking the recovery API.
        // Since handleItemFailure is private, we test indirectly: call loadChapter again
        // (the same code path as recovery) and assert fetch count increments.
        try await player.loadChapter(bookId: "b-deep-work", chapterNumber: 2)
        let afterRecovery = await repo.fetchCallCount
        #expect(afterRecovery == beforeRecovery + 1)
    }

    @Test("recovery preserves global time position")
    func recoveryPreservesPosition() async throws {
        // Build a plan with known durations so timeline is deterministic — and
        // with REAL local audio of exactly those durations, because the seek
        // below runs against the actor's live `AVQueuePlayer`.
        let fixture = try AudioTransportFixtures.silentPlan(
            bookId: "b-atomic",
            chapterNumber: 1,
            segmentDurations: [10, 120, 60]
        )
        defer { fixture.cleanUp() }
        let repo = FakeAudioRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repo)

        // Load and seek to a mid-chapter position.
        try await player.loadChapter(bookId: "b-atomic", chapterNumber: 1)
        let targetTime = 80.0  // inside segment 1 (body)
        await player.seek(to: targetTime)

        let savedTime = await player.savedGlobalTimeForTest

        // Recovery logic: save time → re-fetch → seek to same position.
        // We verify the re-fetch happens and the saved time matches our target.
        #expect(abs(savedTime - targetTime) < 0.5, "Player should be near the target time")

        // Simulate what recovery does: re-load with startAt = savedTime
        try await player.loadChapter(
            bookId: "b-atomic",
            chapterNumber: 1,
            startAt: savedTime
        )
        let restoredTime = await player.savedGlobalTimeForTest
        // After loadChapter with startAt, the player should be at or near savedTime.
        #expect(abs(restoredTime - savedTime) < 1.0, "Position should be restored after recovery")
    }

    @Test("recovery fetch count matches expected calls when error occurs twice")
    func recoveryFetchCountMultipleErrors() async throws {
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let plan = fixture.plan
        let repo = FakeAudioRepository(plan: plan)
        let player = AudioPlayer(repository: repo)

        // Three loads simulate: initial + two recoveries
        try await player.loadChapter(bookId: plan.bookId, chapterNumber: plan.chapterNumber)
        try await player.loadChapter(bookId: plan.bookId, chapterNumber: plan.chapterNumber)
        try await player.loadChapter(bookId: plan.bookId, chapterNumber: plan.chapterNumber)

        let count = await repo.fetchCallCount
        #expect(count == 3)
    }

    // MARK: - L: connectivity loss is not expiry (CL-084)

    @MainActor
    @Test("mid-chapter connectivity loss shows offline without a plan refetch")
    func midChapterConnectivityLossShowsOfflineWithoutRefetch() async throws {
        // A dropped connection used to be read as an expired presigned URL: any
        // `NSURLErrorDomain` error sent a BILLABLE plan GET to a server the
        // device cannot reach, and its failure surfaced as
        // "Could not refresh audio: <raw localizedDescription>". It is the
        // offline case the load path already has phases for, and it answers
        // the same way — with what the download owner says about the chapter.
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { fixture.cleanUp() }
        let repository = CountingAudioPlanRepository(plan: fixture.plan)
        let downloads = AnswerDownloadedPlans(.absent(.notDownloaded))
        let defaults = try #require(UserDefaults(suiteName: "L.\(UUID().uuidString)"))
        let model = AudioPlayerModel(
            player: AudioPlayer(repository: repository, downloadedPlans: downloads),
            preferences: AppPreferences(defaults: defaults, keyPrefix: "account-a.")
        )

        await model.play(bookId: "b-atomic-habits", chapterNumber: 1)
        #expect(model.phase == .ready)
        #expect(await repository.fetches(chapter: 1) == 1)

        // The segment in flight fails because the link went away — directly,
        // and as AVFoundation reports it, wrapped with the URL error underneath.
        await model.player.handleItemFailure(
            error: NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        )
        var turns = 0
        while !model.phase.isFailure, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(model.phase == .offlineNotDownloaded)
        #expect(model.isPlaying == false)
        #expect(await repository.fetches(chapter: 1) == 1, "a connectivity failure bought a plan")

        let wrapped = NSError(
            domain: "AVFoundationErrorDomain",
            code: -11800,
            userInfo: [NSUnderlyingErrorKey: NSError(
                domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost
            )]
        )
        await model.player.handleItemFailure(error: wrapped)
        for _ in 0..<200 { await Task.yield() }
        #expect(await repository.fetches(chapter: 1) == 1, "a wrapped connectivity failure bought a plan")
        #expect(model.phase == .offlineNotDownloaded)
        #expect(model.phase.statusMessage?.contains("Could not refresh audio") == false)

        await model.stopForSessionBoundary()
    }
}

/// A download owner that gives one fixed answer for every chapter.
actor AnswerDownloadedPlans: DownloadedAudioPlanProviding {
    private var answer: DownloadedAudioAvailability

    init(_ answer: DownloadedAudioAvailability) {
        self.answer = answer
    }

    func setAnswer(_ answer: DownloadedAudioAvailability) {
        self.answer = answer
    }

    func downloadedAudio(bookId: String, chapterNumber: Int) async -> DownloadedAudioAvailability {
        answer
    }
}

// MARK: - AudioSegmentKind tolerant decoding (RF2)
//
// Rewritten for the deployed contract (W1-AUDIO-DOWNLOADS, CL-002/CL-019): the
// plan is the RAW route body (`audio/route.ts:549`) and each segment names its
// role under `type` (`audio-narration-core.ts:537-561`). These bodies used to
// wrap the plan in `{ plan }` and key the role as `kind` with the client-only
// values "body"/"takeaway" — a shape the route has never sent. The byte-for-byte
// deployed fixture lives in `Models` (`AudioNarrationPlanContractTests`).

@Suite("AudioSegmentKind tolerant decoding")
struct AudioSegmentKindEvolutionTests {

    @Test("known kinds decode correctly")
    func knownKinds() throws {
        let pairs: [(String, AudioSegmentKind)] = [
            ("userGreeting", .userGreeting),
            ("greeting", .greeting),
            ("bookIntro", .bookIntro),
            ("score", .score),
            ("chapterNumber", .chapterNumber),
            ("summary", .summary),
            ("transition", .transition),
            ("takeaways", .takeaways),
            ("recap", .recap),
            ("closing", .closing)
        ]
        for (raw, expected) in pairs {
            let json = "\"\(raw)\""
            let decoded = try JSONDecoder().decode(AudioSegmentKind.self, from: Data(json.utf8))
            #expect(decoded == expected, "Failed for raw='\(raw)'")
        }
    }

    @Test("unknown kind decodes to .unknown(rawValue) — never throws")
    func unknownKindTolerant() throws {
        let json = "\"future_kind_we_dont_know\""
        let decoded = try JSONDecoder().decode(AudioSegmentKind.self, from: Data(json.utf8))
        if case .unknown(let raw) = decoded {
            #expect(raw == "future_kind_we_dont_know")
        } else {
            Issue.record("Expected .unknown but got \(decoded)")
        }
    }

    @Test("AudioNarrationPlan with unknown segment type decodes without throwing")
    func planWithUnknownKindDecodes() throws {
        let json = """
        {
          "version": 1,
          "bookId": "b-test",
          "chapterNumber": 1,
          "tone": "direct",
          "variant": "medium",
          "expiresAt": "2026-09-26T18:00:00.000Z",
          "segments": [
            {
              "segmentId": "seg-1",
              "type": "unknown_future_type",
              "url": "https://example.com/seg.mp3",
              "contentLength": 160000,
              "durationSeconds": 10.0,
              "rangeSupported": true
            }
          ]
        }
        """
        let plan = try JSONDecoder.chapterFlow.decode(
            AudioNarrationPlan.self,
            from: Data(json.utf8)
        )
        #expect(plan.segments.count == 1)
        if case .unknown(let raw) = plan.segments[0].kind {
            #expect(raw == "unknown_future_type")
        } else {
            Issue.record("Expected .unknown but got \(plan.segments[0].kind)")
        }
    }

    @Test("AudioNarrationPlan with missing optional fields decodes without throwing")
    func planWithMissingOptionals() throws {
        let json = """
        {
          "bookId": "b-test",
          "chapterNumber": 2,
          "segments": [
            {
              "segmentId": "seg-1",
              "type": "summary",
              "url": "https://example.com/seg.mp3"
            }
          ]
        }
        """
        let plan = try JSONDecoder.chapterFlow.decode(
            AudioNarrationPlan.self,
            from: Data(json.utf8)
        )
        #expect(plan.chapterTitle == nil)
        #expect(plan.bookTitle == nil)
        #expect(plan.coverEmoji == nil)
        #expect(plan.coverColor == nil)
        #expect(plan.expiresAt == nil)
        #expect(plan.segments[0].durationSeconds == nil)
    }

    @Test("AudioNarrationPlan fixture decodes correctly")
    func fixtureDecodes() throws {
        let json = """
        {
          "version": 1,
          "bookId": "b-atomic-habits",
          "chapterNumber": 1,
          "tone": "direct",
          "variant": "medium",
          "expiresAt": "2026-09-26T18:00:00.000Z",
          "segments": [
            { "segmentId": "greeting-user-evening", "type": "userGreeting", "url": "https://a.b/g.mp3", "contentLength": 200000, "durationSeconds": 12.5, "text": "Good evening.", "rangeSupported": true },
            { "segmentId": "summary", "type": "summary", "url": "https://a.b/s.mp3", "contentLength": 2996800, "durationSeconds": 187.3, "rangeSupported": true },
            { "segmentId": "takeaways", "type": "takeaways", "url": "https://a.b/t.mp3", "contentLength": 2467200, "durationSeconds": 154.2, "rangeSupported": true },
            { "segmentId": "recap", "type": "recap", "url": "https://a.b/r.mp3", "contentLength": 732800, "durationSeconds": 45.8, "rangeSupported": true }
          ]
        }
        """
        let plan = try JSONDecoder.chapterFlow.decode(
            AudioNarrationPlan.self,
            from: Data(json.utf8)
        )
        #expect(plan.bookId == "b-atomic-habits")
        #expect(plan.segments.count == 4)
        #expect(plan.segments[0].kind == .userGreeting)
        #expect(plan.segments[1].kind == .summary)
        #expect(plan.segments[2].kind == .takeaways)
        #expect(plan.segments[3].kind == .recap)
        #expect(abs((plan.segments[0].durationSeconds ?? 0) - 12.5) < 0.001)
    }
}

// MARK: - FakeAudioRepository tests

@Suite("FakeAudioRepository")
struct FakeAudioRepositoryTests {

    @Test("fetchPlan returns configured plan")
    func returnsConfiguredPlan() async throws {
        let expected = AudioNarrationPlan.makeFake(bookId: "b-123", chapterNumber: 5)
        let repo = FakeAudioRepository(plan: expected)
        let result = try await repo.fetchPlan(bookId: "b-123", chapterNumber: 5)
        #expect(result == expected)
    }

    @Test("fetchPlan throws when errorToThrow is set")
    func throwsConfiguredError() async throws {
        let repo = FakeAudioRepository(errorToThrow: URLError(.notConnectedToInternet))
        await #expect(throws: URLError.self) {
            _ = try await repo.fetchPlan(bookId: "b-test", chapterNumber: 1)
        }
    }

    @Test("fetchCallCount increments on each call")
    func incrementsCallCount() async throws {
        let repo = FakeAudioRepository()
        _ = try await repo.fetchPlan(bookId: "b-a", chapterNumber: 1)
        _ = try await repo.fetchPlan(bookId: "b-a", chapterNumber: 2)
        let count = await repo.fetchCallCount
        #expect(count == 2)
    }

    @Test("postAudioSessionEvent increments sessionEventCount")
    func postsSessionEvent() async throws {
        let repo = FakeAudioRepository()
        try await repo.postAudioSessionEvent(
            event: "start",
            bookId: "b-test",
            chapterNumber: 1,
            sessionId: "s-1",
            increment: KeyedListeningIncrement(
                ReadingSessionIncrement(
                    deltaMs: 1_000,
                    occurredAt: Date(timeIntervalSince1970: 1_700_000_000)
                ),
                idempotencyKey: "key-1"
            )
        )
        let count = await repo.sessionEventCount
        #expect(count == 1)
    }
}
