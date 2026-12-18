import CoreKit
import Foundation
import Models
import Networking
import Testing
@testable import EngagementFeature

// WP-LIVEACTIVITY-01 — the streak countdown.
//
// RED PROOF (base `e833198`): `StreakAtRiskActivityManager` had zero callers,
// so `startIfNeeded`, `markStreakSaved` and `dismissAtMidnight` were three
// methods nothing in the product could ever reach.
//
// "Your 12-day streak ends at midnight" is the strongest claim this app makes.
// It is also the easiest one to leave lying: the reader reads, the streak is
// safe, and a countdown nobody withdrew keeps threatening them.

@MainActor
final class RecordingStreakPresenter: StreakActivityPresenting {
    var areActivitiesPermitted = true
    private(set) var liveClaim: StreakActivityClaim?
    private(set) var claims: [StreakActivityClaim] = []
    private(set) var ends: [StreakActivityEndReason] = []

    func present(_ claim: StreakActivityClaim) { claims.append(claim); liveClaim = claim }
    func end(reason: StreakActivityEndReason) { ends.append(reason); liveClaim = nil }
}

/// ActivityKit's shape, as `StreakAtRiskActivityManager` had it: ONE streak
/// activity at a time, and a `present` while one is live does nothing.
@MainActor
private final class OneActivityPresenter: StreakActivityPresenting {
    var areActivitiesPermitted = true
    private(set) var liveClaim: StreakActivityClaim?
    private(set) var swallowed: [StreakActivityClaim] = []
    private(set) var ends: [StreakActivityEndReason] = []

    func present(_ claim: StreakActivityClaim) {
        guard liveClaim == nil else { return swallowed.append(claim) }
        liveClaim = claim
    }

    func end(reason: StreakActivityEndReason) {
        guard liveClaim != nil else { return }
        liveClaim = nil
        ends.append(reason)
    }
}

@MainActor
@Suite("Streak-at-risk lock-screen countdown")
struct StreakActivityHookTests {

    private static let evening = Date(timeIntervalSince1970: 1_700_000_000)
    private static let midnight = Date(timeIntervalSince1970: 1_700_010_000)

    private func makeHook(
        _ presenter: RecordingStreakPresenter
    ) -> StreakActivityHook {
        StreakActivityHook(surface: StreakActivitySurface(presenter: presenter))
    }

    private func truth(
        days: Int = 12,
        atRisk: Bool = true,
        deadline: Date = StreakActivityHookTests.midnight,
        readToday: Bool = false
    ) -> StreakActivityHook.Truth {
        StreakActivityHook.Truth(streakDays: days, isAtRisk: atRisk, deadline: deadline, readToday: readToday)
    }

    @Test("an at-risk streak is claimed once, however often the model refreshes")
    func claimedOnce() {
        let presenter = RecordingStreakPresenter()
        let hook = makeHook(presenter)

        hook.observe(truth(), at: Self.evening)
        hook.observe(truth(), at: Self.evening.addingTimeInterval(60))
        hook.observe(truth(), at: Self.evening.addingTimeInterval(120))

        #expect(presenter.claims.count == 1)
        #expect(presenter.claims.first?.streakDays == 12)
        #expect(presenter.claims.first?.deadline == Self.midnight)
        #expect(presenter.ends.isEmpty)
    }

    @Test("reading withdraws the warning")
    func readingWithdrawsTheWarning() {
        let presenter = RecordingStreakPresenter()
        let hook = makeHook(presenter)

        hook.observe(truth(), at: Self.evening)
        // V0-01: "saved" now needs the server's confirmation of today's
        // reading, which the truth carries explicitly.
        hook.observe(truth(atRisk: false, readToday: true), at: Self.evening.addingTimeInterval(600))

        #expect(presenter.ends == [.saved])
        #expect(hook.liveClaim == nil)
    }

    @Test("a countdown that has run out is withdrawn, not left counting")
    func expiredCountdownIsWithdrawn() {
        let presenter = RecordingStreakPresenter()
        let hook = makeHook(presenter)

        hook.observe(truth(), at: Self.evening)
        hook.observe(truth(), at: Self.midnight)

        #expect(presenter.ends == [.expired])
        #expect(hook.liveClaim == nil)
    }

    @Test("losing streak truth withdraws the claim — a signed-out or deleted account")
    func absentTruthWithdrawsClaim() {
        let presenter = RecordingStreakPresenter()
        let hook = makeHook(presenter)

        hook.observe(truth(), at: Self.evening)
        hook.observe(nil, at: Self.evening.addingTimeInterval(30))

        #expect(presenter.ends == [.scopeEnded])
        #expect(hook.liveClaim == nil)
    }

    @Test("no truth and no claim publishes nothing at all")
    func absentTruthWithNoClaimIsSilent() {
        let presenter = RecordingStreakPresenter()
        let hook = makeHook(presenter)

        hook.observe(nil, at: Self.evening)

        #expect(presenter.claims.isEmpty)
        #expect(presenter.ends.isEmpty)
    }

    @Test("a streak that is not at risk is never claimed")
    func safeStreakIsNotClaimed() {
        let presenter = RecordingStreakPresenter()
        let hook = makeHook(presenter)

        hook.observe(truth(atRisk: false), at: Self.evening)

        #expect(presenter.claims.isEmpty)
        #expect(presenter.ends.isEmpty)
    }

    @Test("a streak of zero days has nothing to lose and is never claimed")
    func zeroStreakIsNotClaimed() {
        let presenter = RecordingStreakPresenter()
        let hook = makeHook(presenter)

        hook.observe(truth(days: 0), at: Self.evening)

        #expect(presenter.claims.isEmpty)
    }

    @Test("a deadline already in the past is never claimed")
    func pastDeadlineIsNotClaimed() {
        let presenter = RecordingStreakPresenter()
        let hook = makeHook(presenter)

        hook.observe(truth(), at: Self.midnight.addingTimeInterval(60))

        #expect(presenter.claims.isEmpty)
    }

    @Test("no claim is made when Live Activities are switched off")
    func consentRefusedMakesNoClaim() {
        let presenter = RecordingStreakPresenter()
        presenter.areActivitiesPermitted = false
        let hook = makeHook(presenter)

        hook.observe(truth(), at: Self.evening)

        #expect(presenter.claims.isEmpty)
        #expect(hook.liveClaim == nil)
    }

    @Test("a new day's countdown replaces the previous one rather than stacking")
    func newDeadlineReplacesClaim() {
        let presenter = RecordingStreakPresenter()
        let hook = makeHook(presenter)
        let tomorrowNight = Self.midnight.addingTimeInterval(20 * 60 * 60)
        let tomorrowMidnight = Self.midnight.addingTimeInterval(24 * 60 * 60)

        hook.observe(truth(), at: Self.evening)
        hook.observe(
            truth(days: 13, deadline: tomorrowMidnight), at: tomorrowNight
        )

        #expect(presenter.ends == [.expired])
        #expect(presenter.claims.map(\.streakDays) == [12, 13])
    }

    @Test("a new scope's claim replaces the countdown still live on the lock screen (invariant 11)")
    func aNewClaimReplacesALiveCountdown() {
        // One lock screen, two scopes: account A's streak model put a 12-day
        // countdown up; account B's model — a NEW hook — now has a 5-day
        // streak at risk.
        let presenter = OneActivityPresenter()
        let surface = StreakActivitySurface(presenter: presenter)
        let accountA = StreakActivityHook(surface: surface)
        let accountB = StreakActivityHook(surface: surface)

        accountA.observe(truth(days: 12), at: Self.evening)
        accountB.observe(truth(days: 5), at: Self.evening)

        // B's claim is what the lock screen states — ended then requested,
        // never swallowed while B believes it is live.
        #expect(presenter.liveClaim?.streakDays == 5)
        #expect(presenter.swallowed.isEmpty)
        #expect(presenter.ends == [.expired])
        #expect(accountB.liveClaim == presenter.liveClaim)
        #expect(accountA.liveClaim == presenter.liveClaim)
    }

    @Test("scope end withdraws whatever countdown the lock screen shows")
    func scopeEndWithdrawsTheLiveCountdown() {
        let presenter = RecordingStreakPresenter()
        let hook = makeHook(presenter)

        hook.observe(truth(), at: Self.evening)
        hook.withdrawForScopeEnd()
        hook.withdrawForScopeEnd()

        #expect(presenter.ends == [.scopeEnded])
        #expect(hook.liveClaim == nil)
    }

    @Test("a hook with no surface installed is inert")
    func absentSurfaceIsInert() {
        let hook = StreakActivityHook(surface: StreakActivitySurface())

        hook.observe(truth(), at: Self.evening)

        #expect(hook.liveClaim == nil)
    }
}

// MARK: - Live wiring through StreakModel

private final class StubStreakClient: APIClientProtocol, Sendable {
    typealias Handler = @Sendable (Endpoint) async throws -> Data
    private let handler: Handler
    init(handler: @escaping Handler) { self.handler = handler }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        try JSONCoding.decoder.decode(T.self, from: try await handler(endpoint))
    }
}

@MainActor
@Suite("Streak truth drives the countdown", .serialized)
struct StreakActivityWiringTests {

    /// 8:30 pm local on the day the fixture's streak was last extended.
    private static func evening() -> Date {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: Date())
        return calendar.date(byAdding: .hour, value: 20, to: startOfToday)
            ?? startOfToday.addingTimeInterval(20 * 60 * 60)
    }

    private func makeModel(
        lastActivityDaysAgo: Int,
        presenter: RecordingStreakPresenter,
        at instant: Date
    ) -> StreakModel {
        let lastActivity = Calendar.current.date(
            byAdding: .day, value: -lastActivityDaysAgo, to: instant
        ) ?? instant
        let streak = StreakState(
            currentStreak: 12,
            longestStreak: 30,
            streakShieldsHeld: 0,
            lastActivityDate: StreakModel.iso8601String(from: lastActivity),
            streakHistory: nil,
            consistencyLast30: nil,
            milestonesReached: nil
        )
        let client = StubStreakClient { endpoint in
            guard endpoint.path == "/book/me/streak" else { throw AppError.notFound }
            return try JSONCoding.encoder.encode(StreakResponse(streak: streak))
        }
        let model = StreakModel(
            repository: EngagementRepository(apiClient: client, modelContainer: nil),
            celebrationPresenter: CelebrationPresenter(),
            userDefaults: UserDefaults(
                suiteName: "StreakActivityWiringTests.\(UUID().uuidString)"
            ) ?? .standard
        )
        model.now = { instant }
        model.activityHook = StreakActivityHook(
            surface: StreakActivitySurface(presenter: presenter)
        )
        return model
    }

    @Test("an evening with no reading yet puts the countdown on the lock screen")
    func atRiskEveningClaims() async {
        let presenter = RecordingStreakPresenter()
        let instant = Self.evening()
        let model = makeModel(lastActivityDaysAgo: 1, presenter: presenter, at: instant)

        model.load()
        await waitUntil { if case .loading = model.loadState { return false } else { return true } }

        #expect(model.isAtRisk)
        #expect(presenter.claims.count == 1)
        #expect(presenter.claims.first?.streakDays == 12)
        #expect(presenter.claims.first?.deadline == StreakModel.nextMidnight(after: instant))
    }

    @Test("a streak already saved today is never claimed")
    func savedStreakMakesNoClaim() async {
        let presenter = RecordingStreakPresenter()
        let model = makeModel(lastActivityDaysAgo: 0, presenter: presenter, at: Self.evening())

        model.load()
        await waitUntil { if case .loading = model.loadState { return false } else { return true } }

        #expect(!model.isAtRisk)
        #expect(presenter.claims.isEmpty)
    }

    @Test("reading later the same evening withdraws the countdown")
    func refreshAfterReadingWithdrawsCountdown() async {
        let presenter = RecordingStreakPresenter()
        let instant = Self.evening()
        let model = makeModel(lastActivityDaysAgo: 1, presenter: presenter, at: instant)

        model.load()
        await waitUntil { if case .loading = model.loadState { return false } else { return true } }
        #expect(presenter.claims.count == 1)

        // The reader read. The next refresh carries a streak that is no longer
        // at risk, and the warning must go with it.
        let saved = makeModel(lastActivityDaysAgo: 0, presenter: presenter, at: instant)
        saved.activityHook = model.activityHook
        saved.load()
        await waitUntil { if case .loading = saved.loadState { return false } else { return true } }

        #expect(presenter.ends == [.saved])
    }
}
