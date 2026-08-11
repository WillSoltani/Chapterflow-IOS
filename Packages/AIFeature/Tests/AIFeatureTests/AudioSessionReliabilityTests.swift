import Foundation
import Models
import Networking
import Persistence
import Testing
@testable import AIFeature

// WP-AUDIO-02 — the session itself must stay honest.
//
// Listening time is only as truthful as the playback state it is measured
// against. Two states the player can reach on its own were lying:
//
//  • AUTO-ADVANCE. `AudioPlayer.handleChapterEnd` started the next chapter by
//    calling `AVQueuePlayer.play()` directly, so no `.playingChanged(true)`
//    was ever emitted. The model stayed `isPlaying == false` with a PARKED
//    accrual while audio was actually playing: the lock screen showed paused,
//    the mini-player showed paused, and every minute of every auto-advanced
//    chapter was credited as zero.
//  • EXPIRY RECOVERY. `.recovering` left the accrual measuring, so the whole
//    silent refetch-and-rebuild — seconds of network on a bad link — was folded
//    into the next post. The deployed route adds every millisecond it is handed
//    (`app/app/api/book/_lib/book-metrics-repo.ts:111`), so that silence became
//    reading time the listener never spent.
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
        // asserting on an empty log.
        await player.awaitSubscriberForTest()

        await player.handleChapterEndForTest()
        // Finishes every continuation, so the collector terminates instead of
        // hanging when the emission under test is the one that never arrives.
        await player.stopForSessionBoundary()
        let seen = await collected.value

        #expect(seen.contains("ended"))
        #expect(seen.contains("loaded"))
        #expect(seen.filter { $0 == "playing:true" }.count == 1)
    }
}
