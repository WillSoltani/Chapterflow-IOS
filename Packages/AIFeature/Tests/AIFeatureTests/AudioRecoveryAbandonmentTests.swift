import Testing
import Foundation
@testable import AIFeature
import Models
import Networking

// WP-AUDIO-02 — an ABANDONED recovery owns nothing.
//
// A recovery is abandoned when the task running it is cancelled, and the way
// that happens in this app is a listener picking another chapter: `applyPlan`
// calls `startNotificationObservers()` on every successful `loadChapter`, which
// cancels the task group the in-flight recovery is a child of. `loadChapter`
// does NOT bump `lifecycleGeneration`, so the generation check the recovery
// makes on the far side of its refetch cannot tell that apart from a recovery
// that is still wanted.
//
// The success path already answers this (`guard generation ==
// lifecycleGeneration, !Task.isCancelled`). The catch did not: on the live path
// a cancelled fetch THROWS — `APIClient.performTransportAttempt` normalises both
// `CancellationError` and `URLError.cancelled` into `CancellationError` — so the
// catch ran with the generation unchanged and answered a chapter nobody was
// playing any more by stopping the transport and ending the session with
// `.error`. The listener is on a healthy, freshly loaded chapter and gets
// "Audio unavailable" over it, with the accrual parked, the heartbeat killed
// and — because the failure bar offers dismiss once `!isPlaying` — no transport
// control left at all.
//
// Every other fake in this suite RETURNS on cancellation, which is exactly why
// nothing reached this branch; `AbandonedFetchRepository` below throws instead,
// like the live client does.

@MainActor
@Suite("Audio recovery abandonment")
struct AudioRecoveryAbandonmentTests {

    @Test("a cancelled recovery whose refetch throws does not stop the chapter that replaced it")
    func abandonedRecoveryLeavesTheReplacingChapterPlaying() async throws {
        let fixture = try AudioTransportFixtures.silentPlan()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let repository = AbandonedFetchRepository(plan: fixture.plan)
        let player = AudioPlayer(repository: repository)
        try await player.loadChapter(bookId: "b-atomic-habits", chapterNumber: 1)

        let updates = await player.updates()
        let collected = Task { await AudioTransportLog.collect(updates) }
        // Asserted, not merely awaited: without a subscriber the log below would
        // be about a stream nobody was listening to.
        #expect(await player.awaitSubscriberForTest())

        await player.play()
        #expect(await AudioTransportFixtures.awaitRate(1, on: player), "playback never started")

        await repository.armGate()
        // Expiry-shaped: a URL failure the server answered. A connectivity code
        // no longer reaches the refetch at all (CL-084).
        let expiry = NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse)
        let recovery = Task { await player.handleItemFailure(error: expiry) }

        // Hold inside the window: the refetch is in flight and `.recovering` has
        // been announced. Bounded so a fixture that never starts FAILS the run
        // instead of hanging a parallel suite.
        var turns = 0
        while await repository.recoveryFetchStarted == false, turns < 10_000 {
            turns += 1
            await Task.yield()
        }
        #expect(await repository.recoveryFetchStarted, "the recovery refetch never started")

        // The listener picks another chapter. `applyPlan` restarts the observer
        // group this recovery is a child of — that cancellation — and the model
        // then starts what it loaded. Both halves are played out here, because
        // the defect is the second one being undone by the first.
        recovery.cancel()
        await player.play()
        #expect(
            await AudioTransportFixtures.awaitRate(1, on: player),
            "the chapter that replaced the recovery never started"
        )

        await recovery.value
        #expect(
            await repository.threwAfterCancellation,
            "the refetch did not throw on the cancelled path"
        )
        #expect(await repository.gaveUpWaiting == false, "the fetch timed out instead of answering")

        // THE CLAIM. The abandoned recovery touched neither the transport nor
        // the intent: the load that cancelled it owns what plays.
        #expect(
            await AudioTransportFixtures.awaitRate(1, on: player),
            "the abandoned recovery stopped the chapter that replaced it"
        )
        #expect(await player.isPlaybackRequestedForTest)
        #expect(await player.playbackIntentForTest)
        // …and the guard is still released on the way out, as it is from every
        // other exit. Left set it would discard every later failure for the life
        // of this actor.
        #expect(await player.isRecoveringForTest == false, "the abandoned recovery kept its guard")

        // Finishes every continuation so the collector terminates.
        await player.stopForSessionBoundary()
        let seen = await collected.value
        // Nothing was ANNOUNCED either, and this is the assertion that holds
        // whichever way the cancellation and the new chapter's `play()`
        // interleaved: `.error` ends the session in the model — accrual parked,
        // heartbeat killed, `postAccruedListening("end")`, a dismissable failure
        // bar — over a chapter that is loaded and playing.
        #expect(
            seen.contains(where: { $0.hasPrefix("error:") }) == false,
            "the abandoned recovery ended a session it no longer owned"
        )
        // The last thing claimed before teardown is the new chapter playing.
        let restarted = try #require(seen.lastIndex(of: "playing:true"))
        #expect(
            seen[restarted...].filter { $0 == "playing:false" }.count == 1,
            "the abandoned recovery stopped the chapter that replaced it"
        )
    }
}

// MARK: - Fixture

/// An ``AudioRepository`` whose recovery refetch answers only once the task that
/// asked for it has been cancelled — and then THROWS, the way the live client
/// does.
///
/// `CancelledFetchRepository` (in `AudioRecoveryIntentTests.swift`) is the same
/// shape and returns instead, which reaches the success guard. This one reaches
/// the CATCH, which is the branch no fake in this suite could reach: every other
/// one returns on cancellation, so the catch was only ever entered by a genuine
/// network failure with the task still alive.
///
/// The bound (~3 s of 1 ms polls) FAILS the run rather than hanging a parallel
/// suite, and `gaveUpWaiting` is asserted false by the caller so a fixture that
/// gave up quietly cannot pass the test on a false premise.
private actor AbandonedFetchRepository: AudioRepository {

    private let plan: AudioNarrationPlan
    private var gateArmed = false
    private(set) var recoveryFetchStarted = false
    private(set) var threwAfterCancellation = false
    private(set) var gaveUpWaiting = false

    init(plan: AudioNarrationPlan) {
        self.plan = plan
    }

    /// Arms AFTER the initial load, so only the recovery refetch waits.
    func armGate() { gateArmed = true }

    func fetchPlan(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        guard gateArmed else { return plan }
        recoveryFetchStarted = true
        var waited = 0
        while !Task.isCancelled, waited < 3_000 {
            waited += 1
            // Cancellation makes this throw immediately; the loop condition is
            // what ends the wait, so `try?` is the right answer to it here.
            try? await Task.sleep(for: .milliseconds(1))
        }
        guard Task.isCancelled else {
            gaveUpWaiting = true
            throw URLError(.timedOut)
        }
        threwAfterCancellation = true
        // What the live path produces: `APIClient` normalises a cancelled
        // transport — `CancellationError` or `URLError.cancelled` — into this.
        throw CancellationError()
    }

    nonisolated func localURL(for segmentId: String, in directory: URL) -> URL? { nil }

    func postAudioSessionEvent(
        event: String,
        bookId: String,
        chapterNumber: Int,
        sessionId: String?,
        increment: KeyedListeningIncrement
    ) async throws {}

    func enqueueUnpostedListeningSession(
        bookId: String,
        chapterNumber: Int,
        sessionId: String,
        post: ReadingSessionAccrual.PendingPost
    ) async -> Bool { true }
}
