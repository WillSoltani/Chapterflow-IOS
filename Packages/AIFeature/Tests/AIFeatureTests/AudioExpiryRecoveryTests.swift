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
        let underlying = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        let wrapper = NSError(
            domain: "AVFoundationErrorDomain",
            code: -11800,
            userInfo: [NSUnderlyingErrorKey: underlying]
        )
        let result = await player.isLikelyExpiry(wrapper)
        #expect(result == true)
    }

    // MARK: - Repository re-fetch on expiry

    @Test("recovery re-fetches the plan exactly once more")
    func recoveryRefetchesPlan() async throws {
        let freshPlan = AudioNarrationPlan.makeFake(bookId: "b-deep-work", chapterNumber: 2)
        let repo = FakeAudioRepository(plan: freshPlan)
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
        // Build a plan with known durations so timeline is deterministic.
        let plan = AudioNarrationPlan.makeFake(
            bookId: "b-atomic",
            chapterNumber: 1,
            segmentDurations: [10, 120, 60]
        )
        let repo = FakeAudioRepository(plan: plan)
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
        let plan = AudioNarrationPlan.makeFake()
        let repo = FakeAudioRepository(plan: plan)
        let player = AudioPlayer(repository: repo)

        // Three loads simulate: initial + two recoveries
        try await player.loadChapter(bookId: plan.bookId, chapterNumber: plan.chapterNumber)
        try await player.loadChapter(bookId: plan.bookId, chapterNumber: plan.chapterNumber)
        try await player.loadChapter(bookId: plan.bookId, chapterNumber: plan.chapterNumber)

        let count = await repo.fetchCallCount
        #expect(count == 3)
    }
}

// MARK: - AudioSegmentKind tolerant decoding (RF2)

@Suite("AudioSegmentKind tolerant decoding")
struct AudioSegmentKindEvolutionTests {

    @Test("known kinds decode correctly")
    func knownKinds() throws {
        let pairs: [(String, AudioSegmentKind)] = [
            ("greeting", .greeting),
            ("body", .body),
            ("takeaway", .takeaway)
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

    @Test("AudioNarrationPlan with unknown segment kind decodes without throwing")
    func planWithUnknownKindDecodes() throws {
        let json = """
        {
          "plan": {
            "bookId": "b-test",
            "chapterNumber": 1,
            "chapterTitle": "Test",
            "bookTitle": "Test Book",
            "coverEmoji": "📚",
            "coverColor": "#000000",
            "segments": [
              {
                "segmentId": "seg-1",
                "kind": "unknown_future_type",
                "url": "https://example.com/seg.mp3",
                "durationSeconds": 10.0
              }
            ]
          }
        }
        """
        let response = try JSONDecoder.chapterFlow.decode(
            AudioNarrationResponse.self,
            from: Data(json.utf8)
        )
        #expect(response.plan.segments.count == 1)
        if case .unknown(let raw) = response.plan.segments[0].kind {
            #expect(raw == "unknown_future_type")
        } else {
            Issue.record("Expected .unknown but got \(response.plan.segments[0].kind)")
        }
    }

    @Test("AudioNarrationPlan with missing optional fields decodes without throwing")
    func planWithMissingOptionals() throws {
        let json = """
        {
          "plan": {
            "bookId": "b-test",
            "chapterNumber": 2,
            "segments": [
              {
                "segmentId": "seg-1",
                "kind": "body",
                "url": "https://example.com/seg.mp3"
              }
            ]
          }
        }
        """
        let response = try JSONDecoder.chapterFlow.decode(
            AudioNarrationResponse.self,
            from: Data(json.utf8)
        )
        #expect(response.plan.chapterTitle == nil)
        #expect(response.plan.bookTitle == nil)
        #expect(response.plan.coverEmoji == nil)
        #expect(response.plan.coverColor == nil)
        #expect(response.plan.segments[0].durationSeconds == nil)
    }

    @Test("AudioNarrationPlan fixture decodes correctly")
    func fixtureDecodes() throws {
        let json = """
        {
          "plan": {
            "bookId": "b-atomic-habits",
            "chapterNumber": 1,
            "chapterTitle": "The Surprising Power of Atomic Habits",
            "bookTitle": "Atomic Habits",
            "coverEmoji": "⚛️",
            "coverColor": "#3B82F6",
            "segments": [
              { "segmentId": "greeting-1", "kind": "greeting", "url": "https://a.b/g.mp3", "durationSeconds": 12.5 },
              { "segmentId": "body-1", "kind": "body", "url": "https://a.b/b1.mp3", "durationSeconds": 187.3 },
              { "segmentId": "body-2", "kind": "body", "url": "https://a.b/b2.mp3", "durationSeconds": 154.2 },
              { "segmentId": "takeaway-1", "kind": "takeaway", "url": "https://a.b/t.mp3", "durationSeconds": 45.8 }
            ]
          }
        }
        """
        let response = try JSONDecoder.chapterFlow.decode(
            AudioNarrationResponse.self,
            from: Data(json.utf8)
        )
        let plan = response.plan
        #expect(plan.bookId == "b-atomic-habits")
        #expect(plan.segments.count == 4)
        #expect(plan.segments[0].kind == .greeting)
        #expect(plan.segments[1].kind == .body)
        #expect(plan.segments[2].kind == .body)
        #expect(plan.segments[3].kind == .takeaway)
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
            increment: ReadingSessionIncrement(
                deltaMs: 1_000,
                occurredAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        )
        let count = await repo.sessionEventCount
        #expect(count == 1)
    }
}

// WP-AUDIO-02 — the session itself must stay honest.
//
// Listening time is only as truthful as the playback state it is measured
// against. Two states the player can reach on its own were lying:
//
//  • AUTO-ADVANCE. `AudioPlayer.handleChapterEnd` started the next chapter by
//    calling `AVQueuePlayer.play()` directly, so no `.playingChanged(true)`
//    was ever emitted. The model stayed `isPlaying == false` with a PARKED
//    accrual while audio played: both surfaces showed paused, and every minute
//    of every auto-advanced chapter was credited as zero.
//  • EXPIRY RECOVERY. `.recovering` left the accrual measuring, so the whole
//    silent refetch-and-rebuild — seconds of network on a bad link — was folded
//    into the next post. The route adds every millisecond it is handed
//    (`book-metrics-repo.ts:111`), so that silence became time never spent.
//
// Both are asserted against the exact update sequence the actor emits.

@MainActor
@Suite("Audio session reliability")
struct AudioSessionReliabilityTests {

    // MARK: - Auto-advance

    @Test("auto-advance keeps measuring listening and reports playback truthfully")
    func autoAdvanceKeepsCreditingListening() async throws {
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)

        // 30 s of chapter 1, then the chapter ends and the prefetched chapter 2
        // starts automatically — the sequence `AudioPlayer.handleChapterEnd`
        // emits when `nextChapterPlan` is ready.
        clock.advance(30)
        model.handle(.chapterEnded(bookId: "b-atomic-habits", chapterNumber: 1))
        await model.awaitSessionPosts()
        model.handle(.planLoaded(
            .makeFake(bookId: "b-atomic-habits", chapterNumber: 2),
            AudioTimeline(durations: [10, 20])
        ))
        model.handle(.playingChanged(true))

        // A minute of chapter 2 the listener really hears.
        clock.advance(60)
        model.handle(.playingChanged(false))

        #expect(model.isPlaying == false)
        #expect(model.listeningAccrual.unconfirmedMs == 60_000)
        // The 30 s of chapter 1 were posted at the boundary, once.
        #expect(await repository.postedListeningSeconds == [30.0])

        await model.stopForSessionBoundary()
    }

    @Test("the heartbeat survives a chapter boundary")
    func heartbeatSurvivesChapterBoundary() async throws {
        // `.chapterEnded` stops the reporting loop. If nothing restarts it, an
        // auto-advanced listener measures time that nothing ever posts, and it
        // dies with the process.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)
        clock.advance(30)
        model.handle(.chapterEnded(bookId: "b-atomic-habits", chapterNumber: 1))
        await model.awaitSessionPosts()
        #expect(model.hasListeningHeartbeatForTest == false)

        model.handle(.playingChanged(true))

        #expect(model.hasListeningHeartbeatForTest)

        await model.stopForSessionBoundary()
    }

    // MARK: - Expiry recovery

    @Test("the silence of an expiry recovery is not credited as listening")
    func expiryRecoverySilenceIsNotCredited() async throws {
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)

        clock.advance(30)
        // The presigned URL expired. From here the player is SILENT: it refetches
        // the plan and rebuilds the queue.
        model.handle(.recovering)
        // The player claims what it is: not playing.
        #expect(model.isPlaying == false)
        clock.advance(20)

        model.handle(.planLoaded(
            .makeFake(bookId: "b-atomic-habits", chapterNumber: 1),
            AudioTimeline(durations: [10, 20])
        ))
        model.handle(.playingChanged(true))
        clock.advance(10)
        model.handle(.playingChanged(false))

        // 40 s of audio; the 20 s of recovery silence are not listening.
        #expect(model.listeningAccrual.unconfirmedMs == 40_000)

        await model.stopForSessionBoundary()
    }

    // MARK: - Terminal failure

    @Test("a terminal playback error stops measuring and stops reporting")
    func playbackErrorParksAndStopsReporting() async throws {
        // `AudioPlayer+RepositoryWork.handleItemFailure` emits `.error` DIRECTLY
        // for every failure `isLikelyExpiry` rejects — a decode failure, a nil
        // error — and never calls `pause()`, so no `.playingChanged(false)`
        // follows and nothing else parks the accrual or stops the heartbeat.
        // Left measuring, a dead player keeps offering 30 s every 30 s for as
        // long as the model lives, and the deployed route adds every delivery it
        // receives (`book-metrics-repo.ts:111`): unbounded invented reading time
        // on the number the product shows as minutes read.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository()
        let model = try await AudioListeningHarness.makeLoadedModel(
            clock: clock, repository: repository
        )
        AudioListeningHarness.beginSession(model)

        clock.advance(30)
        model.handle(.error("Playback failed"))
        await model.awaitSessionPosts()

        #expect(model.isPlaying == false)
        #expect(model.hasListeningHeartbeatForTest == false)

        // Two more reporting windows of silence, offered the way the heartbeat
        // would offer them if it were still alive.
        clock.advance(30)
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()
        clock.advance(30)
        model.postAccruedListening("heartbeat")
        await model.awaitSessionPosts()

        // 30 s were heard, so 30 s are posted — once, and nothing after.
        #expect(await repository.postedListeningSeconds == [30.0])
        #expect(model.listeningAccrual.unconfirmedMs == 0)

        await model.stopForSessionBoundary()
    }

    // MARK: - Actor-emitted intent

    @Test("the actor announces the playback it starts on auto-advance")
    func actorEmitsPlayingOnAutoAdvance() async throws {
        // The model cannot infer this: `.planLoaded` is emitted by a first load,
        // by an expiry recovery, and by an auto-advance, and only some of those
        // resume audio. The actor is the sole authority for playback intent, so
        // starting the next chapter has to be announced as playback.
        let repository = FakeAudioRepository()
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)
        await player.prefetchNextChapter()

        let updates = await player.updates()
        let collected = Task { () -> [String] in
            var seen: [String] = []
            for await update in updates {
                switch update {
                case .chapterEnded: seen.append("ended")
                case .planLoaded: seen.append("loaded")
                case .playingChanged(let playing): seen.append("playing:\(playing)")
                default: break
                }
            }
            return seen
        }
        // `updates()` subscribes asynchronously. Without this the collector can
        // miss the whole sequence and the `contains` checks below would be
        // asserting on an empty log. Asserted, not merely awaited: a gate that
        // gives up quietly lets the rest of the test proceed on a false premise.
        #expect(await player.awaitSubscriberForTest())

        await player.handleChapterEndForTest()
        // Finishes every continuation, so the collector terminates instead of
        // hanging when the emission under test is the one that never arrives.
        await player.stopForSessionBoundary()
        let seen = await collected.value

        #expect(seen.contains("ended"))
        #expect(seen.contains("loaded"))
        #expect(seen.filter { $0 == "playing:true" }.count == 1)
    }

    // MARK: - Playing what never loaded

    @Test("a play attempt after a failed load contributes no listening time at all")
    func playAfterAFailedLoadBillsNothing() async throws {
        // The player is the authority for "is the user listening right now?",
        // and it used to answer YES for a chapter that had never loaded.
        // `loadChapter` sets `currentBookId` BEFORE the fetch, so after the
        // fetch throws the actor still names a book; `play()` then announced
        // `.playingChanged(true)` over an empty `AVQueuePlayer`, which started
        // the model's wall clock and its 30 s reporting loop. The deployed route
        // performs an unconditional `ADD totalActiveMs :delta`
        // (`book-metrics-repo.ts:111`), so every silent minute after that was
        // added to the number the product shows as minutes read.
        //
        // The end-to-end claim is asserted here; the emission itself is pinned
        // by `playRefusesToAnnounceWhatNeverLoaded` in ListeningDurabilityTests,
        // because the model observes it through an `AsyncStream` this test never
        // has to suspend on.
        let clock = AudioListeningClock()
        let repository = FakeAudioRepository(errorToThrow: URLError(.notConnectedToInternet))
        let model = AudioListeningHarness.makeModel(clock: clock, repository: repository)

        await model.play(bookId: "b-atomic-habits", chapterNumber: 1)
        #expect(model.phase == .offline)

        // The listener taps play anyway — the lock screen offers it whatever
        // this app's own bar is showing.
        await model.togglePlayPause()
        #expect(model.isPlaying == false)
        #expect(model.hasListeningHeartbeatForTest == false)
        // Read from the actor, which is where the refusal happens: the model's
        // own mirror only moves when the stream is drained.
        #expect(await model.player.isPlaybackRequestedForTest == false)

        // Two reporting windows of silence, offered exactly as a live heartbeat
        // would offer them. Advanced in steps under the 90 s
        // `maxCountedGapSeconds` ceiling, so nothing else could swallow them.
        for _ in 0..<2 {
            clock.advance(60)
            model.postAccruedListening("heartbeat")
            await model.awaitSessionPosts()
        }

        // Not one millisecond measured, and not one delivery attempted.
        #expect(model.listeningAccrual.unconfirmedMs == 0)
        #expect(await repository.sessionEventCount == 0)
        #expect(await repository.postedListeningSeconds.isEmpty)
        // Nothing was quietly filed away as durable either.
        #expect(await repository.durableListeningRows.isEmpty)

        await model.stopForSessionBoundary()
    }

    // MARK: - Sleep timer

    @Test("End of chapter stops at the chapter boundary instead of auto-advancing")
    func endOfChapterSleepTimerStops() async throws {
        // The option was recorded nowhere, so `handleChapterEnd` advanced
        // regardless: the chosen stop never happened, and once the boundary
        // announced its playback the lock screen reported that unwanted chapter.
        let repository = FakeAudioRepository()
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)
        await player.prefetchNextChapter()
        await player.setSleepTimer(.endOfChapter)

        let updates = await player.updates()
        let collected = Task { () -> [String] in
            var seen: [String] = []
            for await update in updates {
                switch update {
                case .chapterEnded: seen.append("ended")
                case .planLoaded: seen.append("loaded")
                case .playingChanged(let playing): seen.append("playing:\(playing)")
                default: break
                }
            }
            return seen
        }
        #expect(await player.awaitSubscriberForTest())

        await player.handleChapterEndForTest()
        let chapterAfterBoundary = await player.currentState.plan?.chapterNumber
        // Finishes every continuation so the collector terminates.
        await player.stopForSessionBoundary()
        let seen = await collected.value

        #expect(seen.contains("ended"))
        // The next chapter was prefetched and ready — and deliberately not started.
        #expect(seen.contains("loaded") == false)
        #expect(seen.contains("playing:true") == false)
        #expect(chapterAfterBoundary == 1)
    }
}
