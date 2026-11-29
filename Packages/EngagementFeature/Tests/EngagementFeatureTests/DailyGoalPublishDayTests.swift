import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import CoreKit
import Persistence

// W6-HONEST-SURFACES: the DailyGoalTests cases of red-team targets G (V4-05,
// publish side) and I (V4-02 remainder). A new file by PARENT RULING S63 (b):
// DailyGoalTests.swift is 11 lines short of SwiftLint's 600-line limit.
@Suite("DailyGoal — publish day and cancellation (V4-05, V4-02)")
@MainActor
struct DailyGoalPublishDayTests {

    // MARK: - Target G: setGoal publishes only minutes the device day owns

    @Test("minutes for another zone's reading day publish as unknown")
    func minutesForAnotherZonesReadingDayPublishAsUnknown() async throws {
        let cases: [PublishCase] = [
            // Controls: the device zone is the reading-day zone.
            PublishCase("UTC interim, device in UTC", .utcInterim(["2026-07-15": 720_000]),
             .fixed("2026-07-15T12:00:00Z", zone: "UTC"), 12),
            PublishCase("zone-bucketed, device in that zone", .zoneBucketed(zone: "America/Toronto", today: "2026-09-26"),
             .fixed("2026-09-27T02:30:00Z", zone: "America/Toronto"), 12),
            // The same date in both zones, but the reading day ends at another instant.
            PublishCase("UTC interim, device in London (UTC+1)", .utcInterim(["2026-07-15": 720_000]),
             .fixed("2026-07-15T12:00:00Z", zone: "Europe/London"), nil),
            PublishCase("Los Angeles reading day, device in New York", .zoneBucketed(zone: "America/Los_Angeles", today: "2026-09-26"),
             .fixed("2026-09-26T18:00:00Z", zone: "America/New_York"), nil),
            // London equals UTC at 00:30Z on 29 March but is UTC+1 by the end of its day.
            PublishCase("UTC interim, London on its clock-change day", .utcInterim(["2026-03-29": 720_000]),
             .fixed("2026-03-29T00:30:00Z", zone: "Europe/London"), nil),
        ]
        for testCase in cases {
            let recorder = GoalUpdateRecorder()
            let store = DailyGoalStore(defaults: UserDefaults(suiteName: "cf-goal-publish-\(UUID().uuidString)"), keyPrefix: "a.")
            store.dailyGoalMinutes = 20
            let model = DailyGoalModel(
                repository: EngagementRepository(apiClient: testCase.client, modelContainer: nil, readingDayClock: testCase.clock),
                store: store,
                sharedState: recorder,
                readingDayClock: testCase.clock
            )
            await model.refresh()
            #expect(model.currentState != nil, "\(testCase.name): not loaded: \(model.loadState)")
            model.setGoal(30)
            let update = try #require(await recorder.firstUpdate(), "\(testCase.name): nothing was published")
            #expect(update.goal == 30, "\(testCase.name)")
            #expect(update.progress == testCase.expected, "\(testCase.name): published \(String(describing: update.progress))")
        }
    }

    /// One publish case: the server's body, the device's clock and zone, and what may be published.
    private struct PublishCase {
        let name: String
        let client: GoalStubClient
        let clock: ReadingDayClock
        let expected: Int?

        init(_ name: String, _ client: GoalStubClient, _ clock: ReadingDayClock, _ expected: Int?) {
            self.name = name
            self.client = client
            self.clock = clock
            self.expected = expected
        }
    }

    // MARK: - Target I: a wrapped cancellation is a superseded load

    enum CancelShape: String, CaseIterable, Sendable {
        case cancellationError, urlErrorCancelled, bridgedNSError

        var error: any Error {
            switch self {
            case .cancellationError: CancellationError()
            case .urlErrorCancelled: URLError(.cancelled)
            case .bridgedNSError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
            }
        }
    }

    @Test("a wrapped cancellation shows no error and keeps the loaded data", arguments: CancelShape.allCases)
    func wrappedCancellationShowsNoErrorAndKeepsTheLoadedData(_ shape: CancelShape) async throws {
        let clock = ReadingDayClock.fixed("2026-07-15T12:00:00Z", zone: "UTC")
        let client = GoalStubClient.utcInterim(["2026-07-15": 720_000])
        let model = DailyGoalModel(
            repository: EngagementRepository(apiClient: client, modelContainer: nil, readingDayClock: clock),
            store: DailyGoalStore(defaults: UserDefaults(suiteName: "cf-goal-cancel-\(UUID().uuidString)"), keyPrefix: "a."),
            sharedState: GoalUpdateRecorder(),
            readingDayClock: clock
        )
        // Cancelled before any answer: no error is shown.
        client.cancellation = shape.error
        await model.refresh()
        if case .error(let error) = model.loadState {
            Issue.record("a cancellation rendered as an error (\(shape)): \(error)")
        }
        // Answered, then a cancelled refresh: the loaded minutes stay.
        client.cancellation = nil
        await model.refresh()
        #expect(model.currentState?.todayMinutes == 12)
        client.cancellation = shape.error
        await model.refresh()
        #expect(model.currentState?.todayMinutes == 12, "the loaded data stays (\(shape))")
    }
}

// MARK: - Doubles

/// Records the goal writes `setGoal` sends to the App Group.
private actor GoalUpdateRecorder: SharedAppStatePublishing {
    private var updates: [(goal: Int, progress: Int?)] = []

    func publish(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async {}
    func publishNow(_ snapshot: SharedAppStateSnapshot, seal: (any SharedStateWriteSeal)?) async {}
    func updateGoalState(goalMinutes: Int, progressMinutes: Int?, seal: (any SharedStateWriteSeal)?) async {
        updates.append((goalMinutes, progressMinutes))
    }

    /// The first write, once the model's write task has run (or `nil` after 5 s).
    func firstUpdate() async -> (goal: Int, progress: Int?)? {
        for _ in 0..<1_000 {
            if let first = updates.first { return first }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return updates.first
    }
}

/// The dashboard as the deployed route (UTC interim, `DeployedEngagementBody`)
/// or W2-BE-READING-DAY's zone-bucketed body (`f6c776d`,
/// `_contracts/native-contract-registry.ts:3400-3420`) sends it; throws
/// `cancellation` while it is set.
private final class GoalStubClient: APIClientProtocol, @unchecked Sendable {
    // concurrency-invariant: test-only; `stored` is guarded by `lock`.
    private let lock = NSLock()
    private let dashboard: Data
    private var stored: (any Error)?

    private init(dashboard: Data) { self.dashboard = dashboard }

    static func utcInterim(_ readingDays: [String: Int]) -> GoalStubClient {
        GoalStubClient(dashboard: DeployedEngagementBody.dashboard(readingDays: readingDays))
    }

    static func zoneBucketed(zone: String, today: String) -> GoalStubClient {
        GoalStubClient(dashboard: Data(("""
        {"settings":{"privacy":{"saveReadingHistory":true}},"progress":[],"readingDays":[],"insightPointsBalance":140,
        "readingDayTimezone":"\(zone)","readingDayToday":"\(today)","todayReadingMinutes":12,"partial":false,"warnings":[]}
        """).utf8))
    }

    var cancellation: (any Error)? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if let cancellation { throw cancellation }
        guard endpoint.path == "/book/me/dashboard" else { throw AppError.notFound }
        return try JSONCoding.decoder.decode(T.self, from: dashboard)
    }
}
