import Testing
import Foundation
@testable import Models

// Adversarial, deterministic tests for the offline entitlement lease (CF2-019).
// No sleeps: every "now" is a fixed injected instant.

@Suite("EntitlementLeasePolicy")
struct EntitlementLeaseTests {

    private let day: TimeInterval = 24 * 60 * 60
    private let verified = Date(timeIntervalSince1970: 1_000_000_000)

    private func policy() -> EntitlementLeasePolicy {
        EntitlementLeasePolicy() // default 7-day lease
    }

    @Test("default lease duration is seven days")
    func defaultDuration() {
        #expect(EntitlementLeasePolicy.defaultLeaseDuration == 7 * 24 * 60 * 60)
    }

    @Test("honored strictly before the boundary")
    func honoredBeforeBoundary() {
        let now = verified.addingTimeInterval(6.999 * day)
        let result = policy().evaluate(lastVerifiedAt: verified, highWaterMark: nil, now: now)
        #expect(result.verdict == .honored)
    }

    @Test("expired at exactly the 7-day boundary (half-open interval)")
    func expiredAtBoundary() {
        let now = verified.addingTimeInterval(7 * day)
        let result = policy().evaluate(lastVerifiedAt: verified, highWaterMark: nil, now: now)
        #expect(result.verdict == .expired)
    }

    @Test("expired after the boundary")
    func expiredAfterBoundary() {
        let now = verified.addingTimeInterval(8 * day)
        let result = policy().evaluate(lastVerifiedAt: verified, highWaterMark: nil, now: now)
        #expect(result.verdict == .expired)
    }

    @Test("missing lastVerifiedAt fails closed to expired")
    func missingTimestampFailsClosed() {
        let result = policy().evaluate(lastVerifiedAt: nil, highWaterMark: nil, now: verified)
        #expect(result.verdict == .expired)
    }

    @Test("clock rollback cannot extend an expired lease")
    func clockRollbackDoesNotExtend() {
        // A prior evaluation observed a "now" 8 days after verification -> expired,
        // and produced a high-water mark at that instant.
        let observed = verified.addingTimeInterval(8 * day)
        let first = policy().evaluate(lastVerifiedAt: verified, highWaterMark: nil, now: observed)
        #expect(first.verdict == .expired)
        #expect(first.highWaterMark == observed)

        // Attacker rolls the device clock back to 1 day after verification.
        let rolledBack = verified.addingTimeInterval(1 * day)
        let second = policy().evaluate(
            lastVerifiedAt: verified,
            highWaterMark: first.highWaterMark,
            now: rolledBack
        )
        // Age is measured against the high-water mark, not the rolled-back clock,
        // so the lease stays expired.
        #expect(second.verdict == .expired)
        #expect(second.highWaterMark == observed)
    }

    @Test("high-water mark advances with forward time")
    func highWaterMarkAdvances() {
        let later = verified.addingTimeInterval(3 * day)
        let result = policy().evaluate(
            lastVerifiedAt: verified,
            highWaterMark: verified,
            now: later
        )
        #expect(result.highWaterMark == later)
        #expect(result.verdict == .honored)
    }

    @Test("rollback within the lease still cannot borrow future freshness")
    func rollbackWithinLease() {
        // Observed at day 6 (honored), high-water mark at day 6.
        let observed = verified.addingTimeInterval(6 * day)
        let first = policy().evaluate(lastVerifiedAt: verified, highWaterMark: nil, now: observed)
        #expect(first.verdict == .honored)

        // Roll back to day 2: still measured at the day-6 high-water mark.
        let rolledBack = verified.addingTimeInterval(2 * day)
        let second = policy().evaluate(
            lastVerifiedAt: verified,
            highWaterMark: first.highWaterMark,
            now: rolledBack
        )
        #expect(second.verdict == .honored)
        #expect(second.highWaterMark == observed)
    }

    @Test("owner-tunable lease duration is respected")
    func customDuration() {
        let oneDay = EntitlementLeasePolicy(leaseDuration: day)
        let atTwoDays = verified.addingTimeInterval(2 * day)
        #expect(oneDay.evaluate(lastVerifiedAt: verified, highWaterMark: nil, now: atTwoDays).verdict == .expired)
        let atHalfDay = verified.addingTimeInterval(0.5 * day)
        #expect(oneDay.evaluate(lastVerifiedAt: verified, highWaterMark: nil, now: atHalfDay).verdict == .honored)
    }
}
