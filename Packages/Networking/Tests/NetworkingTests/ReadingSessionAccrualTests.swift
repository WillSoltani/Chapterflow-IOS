import Foundation
import Testing
@testable import Networking

// WP-CONTRACT-03 — the reading-time arithmetic behind "minutes read today".
// Every expectation here is about a number the product reports back to the user,
// so the suite is deliberately exhaustive about what must NOT be counted.

private let t0 = Date(timeIntervalSince1970: 1_700_000_000)
private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

@Suite("Reading-session accrual")
struct ReadingSessionAccrualTests {

    // MARK: - Measurement

    @Test("accrues the real interval between consecutive observations")
    func accruesRealInterval() {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(10))
        accrual.observeActivity(at: at(25))
        #expect(accrual.bankedMs == 25_000)
    }

    @Test("sub-second intervals are measured, not rounded away")
    func subSecondIntervals() {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(0.4))
        accrual.observeActivity(at: at(0.9))
        #expect(accrual.bankedMs == 900)
    }

    @Test("a fresh accrual with no start anchor measures nothing")
    func noAnchorMeasuresNothing() {
        var accrual = ReadingSessionAccrual()
        accrual.observeActivity(at: at(60))
        #expect(accrual.bankedMs == 0)
        // The first observation only sets the reference point.
        accrual.observeActivity(at: at(80))
        #expect(accrual.bankedMs == 20_000)
    }

    // MARK: - What must never be counted

    @Test("a gap longer than the counted ceiling contributes nothing")
    func longGapContributesNothing() {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        let overCeiling = ReadingSessionContract.maxCountedGapSeconds + 1
        accrual.observeActivity(at: at(overCeiling))
        #expect(accrual.bankedMs == 0)
        // …and the clock re-anchors, so the next real interval still counts.
        accrual.observeActivity(at: at(overCeiling + 10))
        #expect(accrual.bankedMs == 10_000)
    }

    @Test("a gap exactly at the ceiling still counts")
    func gapAtCeilingCounts() {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(ReadingSessionContract.maxCountedGapSeconds))
        #expect(accrual.bankedMs == Int(ReadingSessionContract.maxCountedGapSeconds) * 1000)
    }

    @Test("a backgrounded stretch between park and resume is never counted")
    func parkedGapIsNotCounted() {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(20))       // 20 s of real reading
        accrual.park(at: at(25))                  // + 5 s, then the app goes away
        #expect(accrual.bankedMs == 25_000)

        accrual.resume(at: at(4_000))             // an hour later
        #expect(accrual.bankedMs == 25_000)       // the hour away is not reading

        accrual.observeActivity(at: at(4_010))
        #expect(accrual.bankedMs == 35_000)
    }

    @Test("a backwards clock step contributes nothing and re-anchors")
    func backwardsClockContributesNothing() {
        var accrual = ReadingSessionAccrual(startedAt: at(100))
        accrual.observeActivity(at: at(40))
        #expect(accrual.bankedMs == 0)
        accrual.observeActivity(at: at(45))
        #expect(accrual.bankedMs == 5_000)
    }

    @Test("banked time is bounded")
    func bankedTimeIsBounded() {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        var cursor: TimeInterval = 0
        // 30 h of back-to-back 60 s observations, all individually legitimate.
        for _ in 0..<(30 * 60) {
            cursor += 60
            accrual.observeActivity(at: at(cursor))
        }
        #expect(accrual.bankedMs == ReadingSessionContract.maxBankedMs)
    }

    // MARK: - Posting

    @Test("nothing to post when no time has been measured")
    func noPostWithoutTime() {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        #expect(accrual.beginPost(at: t0) == nil)
    }

    @Test("a post carries the banked interval and empties the bank")
    func postCarriesBankedInterval() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(30))
        let offered = accrual.beginPost(at: at(30))
        let post = try #require(offered)
        #expect(post.deltaMs == 30_000)
        #expect(post.occurredAt == at(30))
        #expect(accrual.bankedMs == 0)
        // Not yet confirmed, so the time is still unrecorded.
        #expect(accrual.unconfirmedMs == 30_000)
    }

    @Test("beginPost folds in the time elapsed since the last observation")
    func beginPostFoldsElapsed() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        let offered = accrual.beginPost(at: at(30))
        let post = try #require(offered)
        #expect(post.deltaMs == 30_000)
    }

    @Test("a post is clamped to the deployed ceiling and keeps the remainder banked")
    func postClampedWithRemainder() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        var cursor: TimeInterval = 0
        // 70 minutes of continuous reading in 60 s observations.
        for _ in 0..<70 {
            cursor += 60
            accrual.observeActivity(at: at(cursor))
        }
        #expect(accrual.bankedMs == 70 * 60_000)

        let offered = accrual.beginPost(at: at(cursor))
        let post = try #require(offered)
        #expect(post.deltaMs == ReadingSessionContract.maxDeltaMs)
        // The extra 10 minutes are real; they wait for the next post.
        #expect(accrual.bankedMs == 10 * 60_000)
        accrual.confirmPost(post.token)

        let nextOffered = accrual.beginPost(at: at(cursor))
        let next = try #require(nextOffered)
        #expect(next.deltaMs == 10 * 60_000)
        #expect(next.token != post.token)
    }

    @Test("every post is inside the range the deployed validator accepts")
    func postsAreAlwaysInRange() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        var cursor: TimeInterval = 0
        for _ in 0..<200 {
            cursor += 45
            accrual.observeActivity(at: at(cursor))
        }
        while let post = accrual.beginPost(at: at(cursor)) {
            #expect(throws: Never.self) {
                try ReadingSessionContract.validate(deltaMs: post.deltaMs)
            }
            accrual.confirmPost(post.token)
        }
    }

    // MARK: - Retry / double-count safety

    @Test("a retry re-offers the SAME interval under the SAME token")
    func retryReusesTheSamePost() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(30))
        let firstOffered = accrual.beginPost(at: at(30))
        let first = try #require(firstOffered)

        // The post failed: the sender reports it, freeing the single-flight
        // latch. More reading happens, then we retry.
        _ = accrual.releasePost(first.token)
        accrual.observeActivity(at: at(60))
        let retryOffered = accrual.beginPost(at: at(60))
        let retry = try #require(retryOffered)
        #expect(retry == first)
        #expect(retry.token == first.token)
        #expect(retry.deltaMs == 30_000)
        // The newly measured 30 s waits its turn — it is not merged into the
        // in-flight interval, which would silently resize an identified post.
        #expect(accrual.bankedMs == 30_000)
    }

    @Test("an interval already being transmitted is never handed to a second sender")
    func inFlightIntervalIsSingleFlight() throws {
        // The deployed route is an unconditional ADD with no Idempotency-Key
        // (book-metrics-repo.ts:111): a second transmission of the same interval
        // inflates the user's reported minutes. Two concurrent senders — a slow
        // heartbeat and teardown — must not both get the same post.
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(30))
        let heartbeatOffered = accrual.beginPost(at: at(30))
        let heartbeat = try #require(heartbeatOffered)
        #expect(accrual.isTransmitting)

        // Teardown runs while that request is still on the wire.
        #expect(accrual.beginPost(at: at(35)) == nil)
        // …and it is still nil even after more reading is observed: the newly
        // measured time waits, it does not become a second copy of the post.
        accrual.observeActivity(at: at(60))
        #expect(accrual.beginPost(at: at(60)) == nil)
        #expect(accrual.bankedMs == 30_000)

        // The heartbeat finally succeeds. Exactly one interval was transmitted.
        accrual.confirmPost(heartbeat.token)
        #expect(!accrual.isTransmitting)
        let nextOffered = accrual.beginPost(at: at(60))
        let next = try #require(nextOffered)
        #expect(next.token != heartbeat.token)
        #expect(next.deltaMs == 30_000)
        accrual.confirmPost(next.token)
        #expect(accrual.unconfirmedMs == 0)
    }

    @Test("a released post is offered again verbatim, exactly once at a time")
    func releasedPostIsRetriableOnce() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(30))
        let firstOffered = accrual.beginPost(at: at(30))
        let first = try #require(firstOffered)
        // No hand-off has run, so the accrual keeps the interval itself.
        #expect(accrual.releasePost(first.token) == nil)
        #expect(!accrual.isTransmitting)
        #expect(accrual.unconfirmedMs == 30_000)   // kept, not lost

        let retryOffered = accrual.beginPost(at: at(30))
        let retry = try #require(retryOffered)
        #expect(retry == first)
        #expect(accrual.beginPost(at: at(30)) == nil)   // still single-flight
        // A release from a sender that no longer owns the post changes nothing.
        _ = accrual.releasePost(first.token &+ 99)
        #expect(accrual.isTransmitting)
    }

    @Test("confirming twice does not release time twice")
    func confirmIsIdempotent() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(30))
        let offered = accrual.beginPost(at: at(30))
        let post = try #require(offered)
        accrual.confirmPost(post.token)
        accrual.confirmPost(post.token)
        accrual.confirmPost(post.token)
        #expect(accrual.unconfirmedMs == 0)
        #expect(accrual.beginPost(at: at(30)) == nil)
    }

    @Test("confirming a stale token cannot clear the current post")
    func staleConfirmIsIgnored() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(30))
        let firstOffered = accrual.beginPost(at: at(30))
        let first = try #require(firstOffered)
        accrual.confirmPost(first.token)

        accrual.observeActivity(at: at(60))
        let secondOffered = accrual.beginPost(at: at(60))
        let second = try #require(secondOffered)
        accrual.confirmPost(first.token)          // stale
        #expect(accrual.unconfirmedMs == second.deltaMs)
        accrual.confirmPost(second.token)
        #expect(accrual.unconfirmedMs == 0)
    }

    @Test("a whole failed-then-retried session accounts for exactly the time read")
    func failedRetriedSessionTotalsExactly() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        var accepted = 0
        var cursor: TimeInterval = 0

        // Six 30 s stretches. The 2nd and 3rd posts "fail" (never confirmed).
        for index in 0..<6 {
            cursor += 30
            accrual.observeActivity(at: at(cursor))
            guard let post = accrual.beginPost(at: at(cursor)) else { continue }
            if index == 1 || index == 2 {
                _ = accrual.releasePost(post.token)    // transient failure: retry it later
                continue
            }
            accepted += post.deltaMs
            accrual.confirmPost(post.token)
        }
        // Drain whatever remains.
        while let post = accrual.beginPost(at: at(cursor)) {
            accepted += post.deltaMs
            accrual.confirmPost(post.token)
        }

        #expect(accepted == 6 * 30_000)       // exactly what was read
        #expect(accrual.unconfirmedMs == 0)
    }

    @Test("a discarded post is dropped without re-banking or double-counting")
    func discardDropsTheInterval() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(30))
        let offered = accrual.beginPost(at: at(30))
        let post = try #require(offered)
        accrual.discardPost(post.token)
        #expect(accrual.unconfirmedMs == 0)
        #expect(accrual.beginPost(at: at(30)) == nil)
    }

    // MARK: - Terminal hand-off

    @Test("a hand-off takes every measurable interval out of the accrual at once")
    func handOffClaimsEverything() {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(45))
        accrual.park(at: at(45))

        let claimed = accrual.claimAllForHandOff(at: at(45))

        #expect(claimed.map(\.deltaMs) == [45_000])
        // Taken out for good: the accrual is no longer a sender for it, so the
        // hand-off cannot race whatever the model does next.
        #expect(accrual.unconfirmedMs == 0)
        #expect(accrual.beginPost(at: at(45)) == nil)
        #expect(accrual.claimAllForHandOff(at: at(45)).isEmpty)
    }

    @Test("a hand-off past the deployed ceiling claims every chunk, not just the first")
    func handOffClaimsBeyondTheCeiling() {
        // 90 minutes banked in one sitting: one post cannot carry it, and the
        // remainder must leave with the hand-off rather than die in the bank.
        var accrual = ReadingSessionAccrual(startedAt: t0)
        for minute in 1...90 { accrual.observeActivity(at: at(Double(minute) * 60)) }
        accrual.park(at: at(5_400))

        let claimed = accrual.claimAllForHandOff(at: at(5_400))

        #expect(claimed.map(\.deltaMs) == [3_600_000, 1_800_000])
        #expect(claimed.reduce(0) { $0 + $1.deltaMs } == 5_400_000)
        #expect(accrual.unconfirmedMs == 0)
    }

    @Test("a hand-off never steals an interval another sender is transmitting")
    func handOffLeavesTheInFlightPostAlone() throws {
        // The deployed route adds every delivery it receives
        // (book-metrics-repo.ts:111), so two senders holding one interval is
        // invented reading time.
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(30))
        let offered = accrual.beginPost(at: at(30))
        let inFlight = try #require(offered)

        #expect(accrual.claimAllForHandOff(at: at(30)).isEmpty)
        // Still owned by its sender, which confirms or releases it.
        #expect(accrual.unconfirmedMs == 30_000)
        accrual.confirmPost(inFlight.token)
        #expect(accrual.unconfirmedMs == 0)
    }

    @Test("a hand-off claims the bank even while another interval is transmitting")
    func handOffClaimsTheBankBehindAnInFlightPost() throws {
        // A hanging post is the ONLY thing a hand-off may leave behind. The
        // bank measured behind it is on no wire, so withholding it does not
        // prevent a double-add — it just strands real reading in an accrual
        // whose owner is being deallocated.
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(30))
        let offered = accrual.beginPost(at: at(30))
        let inFlight = try #require(offered)
        #expect(inFlight.deltaMs == 30_000)

        // The link hangs; the reader keeps reading for another 20 s.
        accrual.observeActivity(at: at(50))
        #expect(accrual.bankedMs == 20_000)

        let claimed = accrual.claimAllForHandOff(at: at(50))

        #expect(claimed.map(\.deltaMs) == [20_000])
        // A disjoint mint, not a steal: the transmitting interval keeps both
        // its identity and its sender.
        #expect(claimed.first?.token != inFlight.token)
        #expect(accrual.isTransmitting)
        #expect(accrual.bankedMs == 0)
        #expect(accrual.unconfirmedMs == 30_000)
        // And the bank is not offered a second time.
        #expect(accrual.claimAllForHandOff(at: at(50)).isEmpty)
    }

    @Test("an interval released after a hand-off is given up, not re-banked")
    func releaseAfterHandOffTransfersOwnership() throws {
        // `releasePost` is not an answer once the bank is going away: it is a
        // hand-back to storage about to be freed. After a hand-off the accrual
        // gives the interval to its sender, which must record it durably.
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(30))
        let offered = accrual.beginPost(at: at(30))
        let inFlight = try #require(offered)
        accrual.observeActivity(at: at(50))
        #expect(accrual.claimAllForHandOff(at: at(50)).map(\.deltaMs) == [20_000])

        let orphaned = accrual.releasePost(inFlight.token)

        #expect(orphaned == inFlight)
        #expect(orphaned?.deltaMs == 30_000)
        // Gone from here for good — one owner, so it cannot be sent twice.
        #expect(accrual.unconfirmedMs == 0)
        #expect(!accrual.isTransmitting)
        #expect(accrual.beginPost(at: at(50)) == nil)
        #expect(accrual.claimAllForHandOff(at: at(50)).isEmpty)
    }

    @Test("an accepted post after a hand-off is confirmed, never given up twice")
    func confirmAfterHandOffKeepsOwnership() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(30))
        let offered = accrual.beginPost(at: at(30))
        let inFlight = try #require(offered)
        _ = accrual.claimAllForHandOff(at: at(30))

        accrual.confirmPost(inFlight.token)
        #expect(accrual.unconfirmedMs == 0)
        // The server took it, so a late release must not resurrect it as a
        // second copy for someone else to record.
        #expect(accrual.releasePost(inFlight.token) == nil)
        #expect(accrual.unconfirmedMs == 0)
    }

    @Test("time nothing would take is returned to the bank, not reported as recorded")
    func returningUnrecordedTimeKeepsIt() throws {
        var accrual = ReadingSessionAccrual(startedAt: t0)
        accrual.observeActivity(at: at(20))
        accrual.park(at: at(20))
        let claimed = accrual.claimAllForHandOff(at: at(20))
        let post = try #require(claimed.first)
        #expect(accrual.unconfirmedMs == 0)

        // Refused by both the server and the outbox.
        accrual.returnUnrecorded(post)
        #expect(accrual.unconfirmedMs == 20_000)

        // And it is offered again as one interval, once — not two.
        let reoffered = accrual.beginPost(at: at(20))
        let retried = try #require(reoffered)
        #expect(retried.deltaMs == 20_000)
        #expect(accrual.beginPost(at: at(20)) == nil)
    }

    @Test("returned time stays inside the banked ceiling")
    func returnedTimeIsBounded() {
        var accrual = ReadingSessionAccrual()
        let huge = ReadingSessionAccrual.PendingPost(
            token: 1, deltaMs: ReadingSessionContract.maxDeltaMs, occurredAt: t0
        )
        for _ in 0..<40 { accrual.returnUnrecorded(huge) }
        #expect(accrual.bankedMs == ReadingSessionContract.maxBankedMs)
    }

    // MARK: - Contract bounds

    @Test("contract bounds mirror the deployed validator")
    func contractBounds() {
        #expect(ReadingSessionContract.minDeltaMs == 1)
        #expect(ReadingSessionContract.maxDeltaMs == 3_600_000)
        #expect(throws: ReadingSessionContractError.deltaOutOfRange(0)) {
            try ReadingSessionContract.validate(deltaMs: 0)
        }
        #expect(throws: ReadingSessionContractError.deltaOutOfRange(-5)) {
            try ReadingSessionContract.validate(deltaMs: -5)
        }
        #expect(throws: ReadingSessionContractError.deltaOutOfRange(3_600_001)) {
            try ReadingSessionContract.validate(deltaMs: 3_600_001)
        }
        #expect((try? ReadingSessionContract.validate(deltaMs: 1)) == 1)
        #expect((try? ReadingSessionContract.validate(deltaMs: 3_600_000)) == 3_600_000)
    }

    @Test("incremental seconds convert, clamp, and refuse a non-increment")
    func incrementalSecondsConversion() throws {
        #expect(try ReadingSessionContract.deltaMs(fromIncrementalSeconds: 30) == 30_000)
        #expect(try ReadingSessionContract.deltaMs(fromIncrementalSeconds: 0.0006) == 1)
        #expect(try ReadingSessionContract.deltaMs(fromIncrementalSeconds: 7_200) == 3_600_000)
        #expect(throws: ReadingSessionContractError.self) {
            try ReadingSessionContract.deltaMs(fromIncrementalSeconds: nil)
        }
        #expect(throws: ReadingSessionContractError.self) {
            try ReadingSessionContract.deltaMs(fromIncrementalSeconds: 0)
        }
        #expect(throws: ReadingSessionContractError.self) {
            try ReadingSessionContract.deltaMs(fromIncrementalSeconds: -30)
        }
        #expect(throws: ReadingSessionContractError.self) {
            try ReadingSessionContract.deltaMs(fromIncrementalSeconds: .nan)
        }
    }
}
