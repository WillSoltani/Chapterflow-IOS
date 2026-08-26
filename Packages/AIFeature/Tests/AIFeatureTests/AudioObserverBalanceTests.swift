import Foundation
import Testing
@testable import AIFeature

/// The PR #105 regression guard required by WP-CONC-AUDIT-01 acceptance 3.
///
/// `AudioPlayer` keeps ONE `AVQueuePlayer` for its whole life and rebuilds the
/// queue underneath it, so the periodic time observer must be taken exactly
/// once and given back exactly once. Both halves are load-bearing and neither
/// is visible from the token itself, which is `Any`:
///
/// - taking it twice leaves two timers firing into one player, each hopping
///   onto the actor with a position the other is about to contradict;
/// - leaving one registered when the player deallocates traps AVFoundation
///   (signal 5) — the crash PR #105 fixed, which no test has pinned since.
///
/// These tests assert the balance through the real load and teardown paths
/// rather than by calling the binder directly, so the guard fails if a future
/// queue rebuild starts re-binding, or if teardown stops releasing.
@Suite("AVPlayer time-observer balance", .serialized)
struct AudioObserverBalanceTests {

    @Test("a player that has loaded nothing holds no observer", .timeLimit(.minutes(1)))
    func freshPlayerHoldsNoObserver() async {
        let player = AudioPlayer(repository: FakeAudioRepository())

        #expect(await player.timeObserverBalanceForTest == 0)
    }

    @Test("a second load rebuilds the queue without taking a second observer", .timeLimit(.minutes(1)))
    func queueRebuildDoesNotTakeASecondObserver() async throws {
        // Local assets: the loads below really do reach the AVQueuePlayer, so
        // the balance is measured on the path production takes.
        let fixture = try AudioTransportFixtures.silentPlan(
            bookId: "b-observer-balance",
            chapterNumber: 1,
            segmentDurations: [10, 10]
        )
        defer { fixture.cleanUp() }

        let player = AudioPlayer(repository: FakeAudioRepository(plan: fixture.plan))

        try await player.loadChapter(bookId: fixture.plan.bookId, chapterNumber: 1)
        #expect(await player.timeObserverBalanceForTest == 1, "the first load never bound the observer")

        // A second load runs the whole apply-plan path again and rebuilds the
        // queue under the SAME `AVQueuePlayer`. A second registration here is
        // the two-timers bug.
        try await player.loadChapter(bookId: fixture.plan.bookId, chapterNumber: 1)

        #expect(await player.timeObserverBalanceForTest == 1)
    }

    @Test("session-boundary teardown gives back the observer it took", .timeLimit(.minutes(1)))
    func teardownReleasesTheObserver() async throws {
        let fixture = try AudioTransportFixtures.silentPlan(
            bookId: "b-observer-teardown",
            chapterNumber: 1,
            segmentDurations: [10]
        )
        defer { fixture.cleanUp() }

        let player = AudioPlayer(repository: FakeAudioRepository(plan: fixture.plan))
        try await player.loadChapter(bookId: fixture.plan.bookId, chapterNumber: 1)
        #expect(await player.timeObserverBalanceForTest == 1)

        await player.stopForSessionBoundary()

        // Zero is the number that keeps `deinit` from trapping: whatever else a
        // torn-down player still holds, it holds no live observer.
        #expect(await player.timeObserverBalanceForTest == 0)

        // Teardown is documented idempotent, and an idempotent teardown that
        // removed the token twice would be the same crash from the other side.
        await player.stopForSessionBoundary()
        #expect(await player.timeObserverBalanceForTest == 0)
    }
}
