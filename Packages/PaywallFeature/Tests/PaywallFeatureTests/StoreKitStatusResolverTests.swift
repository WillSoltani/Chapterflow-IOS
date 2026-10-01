import Foundation
import Testing
@testable import PaywallFeature

// StoreKit 18.4 added `SubscriptionStatus` as a typealias — disambiguate explicitly.
private typealias SubscriptionStatus = PaywallFeature.SubscriptionStatus
private typealias Entry = StoreKitStatusResolver.RenewalEntry
private typealias Current = StoreKitStatusResolver.CurrentEntitlementEntry

/// CL-050 (LAPSED), red-team target G: the pure renewal-state mapping behind
/// `StoreKitService.currentSubscriptionStatus()`. Expired, revoked and billing-retry
/// states are reachable with NO current entitlement (StoreKit's `currentEntitlements`
/// omits them); unverified or unconfigured entries never yield a banner or win-back.
@Suite("StoreKit status resolver (CL-050)")
struct StoreKitStatusResolverTests {

    private let monthly = "com.chapterflow.pro.monthly"
    private let annual = "com.chapterflow.pro.annual"
    private var configured: Set<String> { [monthly, annual] }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func resolve(
        current: [Current] = [],
        statuses: [Entry] = [],
        statusReadFailed: Bool = false
    ) -> SubscriptionStatus {
        StoreKitStatusResolver.resolve(
            currentEntitlements: current,
            renewalStatuses: statuses,
            configuredProductIDs: configured,
            statusReadFailed: statusReadFailed,
            now: now
        )
    }

    @Test("no current entitlement + verified expired status for a configured product → .expired (lapsed, never Pro)")
    func expiredWithoutCurrentEntitlement() {
        let status = resolve(statuses: [Entry(productID: monthly, state: .expired, isVerified: true)])
        #expect(status == .expired(productID: monthly))
        #expect(status.isLapsed)
        #expect(!status.isPro)
    }

    @Test("no current entitlement + verified revoked status → .revoked (lapsed)")
    func revokedWithoutCurrentEntitlement() {
        let status = resolve(statuses: [Entry(productID: annual, state: .revoked, isVerified: true)])
        #expect(status == .revoked)
        #expect(status.isLapsed)
    }

    @Test("billing retry → .inBillingRetry (banner, never Pro)")
    func billingRetry() {
        let status = resolve(statuses: [Entry(productID: annual, state: .inBillingRetryPeriod, isVerified: true)])
        #expect(status == .inBillingRetry(productID: annual))
        #expect(status.requiresAttention)
        #expect(!status.isPro)
        #expect(!status.isLapsed)
    }

    @Test("grace period → .inGracePeriod with the current entitlement's expiry")
    func gracePeriod() {
        let expiry = now.addingTimeInterval(86_400)
        let status = resolve(
            current: [Current(productID: monthly, isVerified: true, expirationDate: expiry)],
            statuses: [Entry(productID: monthly, state: .inGracePeriod, isVerified: true)]
        )
        #expect(status == .inGracePeriod(productID: monthly, expirationDate: expiry))
    }

    @Test("subscribed → .subscribed; it outranks another member's expired status")
    func subscribedOutranksExpired() {
        let expiry = now.addingTimeInterval(30 * 86_400)
        let status = resolve(
            current: [Current(productID: annual, isVerified: true, expirationDate: expiry)],
            statuses: [
                Entry(productID: monthly, state: .expired, isVerified: true),
                Entry(productID: annual, state: .subscribed, isVerified: true),
            ]
        )
        #expect(status == .subscribed(productID: annual, expirationDate: expiry))
    }

    @Test("a verified current entitlement with no group status is subscribed; a revoked one is revoked")
    func currentEntitlementOnly() {
        let expiry = now.addingTimeInterval(86_400)
        #expect(resolve(current: [Current(productID: monthly, isVerified: true, expirationDate: expiry)])
            == .subscribed(productID: monthly, expirationDate: expiry))
        #expect(resolve(current: [Current(productID: monthly, isVerified: true, revocationDate: now)]) == .revoked)
    }

    @Test("an unconfigured product's expired or billing-retry status → neither (not subscribed)")
    func unconfiguredProductIsNeither() {
        let status = resolve(statuses: [
            Entry(productID: "com.other.app.pro", state: .expired, isVerified: true),
            Entry(productID: "com.other.app.pro", state: .inBillingRetryPeriod, isVerified: true),
        ])
        #expect(status == .notSubscribed)
        #expect(!status.isLapsed)
        #expect(!status.requiresAttention)
    }

    @Test("an unverified status → neither banner nor win-back (unknown, not empty)")
    func unverifiedIsNeither() {
        let status = resolve(statuses: [
            Entry(productID: monthly, state: .expired, isVerified: false),
            Entry(productID: annual, state: .inBillingRetryPeriod, isVerified: false),
        ])
        #expect(status == .unknown)
        #expect(!status.isLapsed)
        #expect(!status.requiresAttention)
    }

    @Test("an unrecognised renewal state → neither banner nor win-back")
    func unrecognisedIsNeither() {
        let status = resolve(statuses: [Entry(productID: monthly, state: .unrecognized, isVerified: true)])
        #expect(status == .unknown)
        #expect(!status.isLapsed)
        #expect(!status.requiresAttention)
    }

    @Test("an unreadable group status with nothing current is unknown, never not-subscribed")
    func unreadableStatusIsUnknown() {
        #expect(resolve(statusReadFailed: true) == .unknown)
    }

    @Test("nothing at all for the configured products → .notSubscribed")
    func nothingIsNotSubscribed() {
        #expect(resolve() == .notSubscribed)
    }
}
