import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import CoreKit

// W6-HONEST-SURFACES, red-team target A (V2-06): the Streak screen says when its
// numbers come from the cache or a refresh failed, with `BadgesModel`'s
// semantics. A new file by PARENT RULING S63 (b): StreakModelTests.swift is at
// SwiftLint's 600-line limit.
@Suite("StreakModel — freshness (V2-06)")
@MainActor
struct StreakFreshnessTests {

    @Test("a cached streak shows As of and a failed refresh shows Couldn't refresh")
    func cachedStreakShowsAsOfAndFailedRefreshShowsCouldntRefresh() async throws {
        let server = StreakServer()
        let model = StreakModel(
            repository: EngagementRepository(apiClient: server, modelContainer: nil),
            celebrationPresenter: CelebrationPresenter()
        )
        func note() -> String? {
            EngagementFreshnessNote.text(freshness: model.freshness, refreshFailed: model.refreshFailure != nil)
        }

        // This call's network answer: nothing to say.
        await model.refresh()
        #expect(model.freshness?.isFromCache == false)
        #expect(model.refreshFailure == nil)
        #expect(note() == nil)

        // Inside the streak TTL a foreground re-read is the cache's answer: "As of".
        model.refreshForForeground()
        await waitUntil { model.freshness?.isFromCache == true }
        #expect(model.freshness?.isFromCache == true)
        #expect(note()?.hasPrefix("As of ") == true)
        #expect(server.requestCount == 1, "the foreground re-read asked the cache, not the server")

        // The server fails a refresh of the loaded streak: "Couldn't refresh", numbers unchanged.
        server.isDown = true
        await model.refresh()
        #expect(model.refreshFailure != nil, "the failed refresh was swallowed")
        #expect(note()?.hasPrefix("Couldn't refresh.") == true)
        guard case .loaded(let kept) = model.loadState else {
            Issue.record("the loaded streak must stay, got \(model.loadState)")
            return
        }
        #expect(kept.currentStreak == 5 && kept.longestStreak == 21)

        // A later network answer clears both.
        server.isDown = false
        await model.refresh()
        #expect(model.refreshFailure == nil)
        #expect(model.freshness?.isFromCache == false)
        #expect(note() == nil)
    }
}

/// `GET /book/me/streak`, until it is taken down.
private final class StreakServer: APIClientProtocol, @unchecked Sendable {
    // concurrency-invariant: test-only; the mutable fields are guarded by `lock`.
    private let lock = NSLock()
    private var down = false
    private var requests = 0

    var isDown: Bool {
        get { lock.withLock { down } }
        set { lock.withLock { down = newValue } }
    }

    var requestCount: Int { lock.withLock { requests } }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let failing: Bool = lock.withLock {
            requests += 1
            return down
        }
        guard endpoint.path == "/book/me/streak" else { throw AppError.notFound }
        if failing { throw AppError.server(code: "internal", message: "down", requestId: nil) }
        // No activity date: nothing here fires a celebration or writes a celebration day.
        let streak = StreakState(
            currentStreak: 5, longestStreak: 21, streakShieldsHeld: 2, lastActivityDate: nil,
            streakHistory: nil, consistencyLast30: nil, milestonesReached: nil
        )
        return try JSONCoding.decoder.decode(T.self, from: JSONCoding.encoder.encode(StreakResponse(streak: streak)))
    }
}
