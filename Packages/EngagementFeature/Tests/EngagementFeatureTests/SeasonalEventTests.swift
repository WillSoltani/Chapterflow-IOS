import Testing
import Foundation
@testable import EngagementFeature
import Models
import CoreKit
import Networking
import Persistence

// MARK: - SeasonalEventRepository tests

@Suite("SeasonalEventRepository")
struct SeasonalEventRepositoryTests {

    // MARK: - Fixtures

    private static func makeEvent(hasJoined: Bool = false) -> SeasonalEvent {
        testEvent(participation: hasJoined ? makeProgress() : nil)
    }

    private static func makeProgress(completed: Bool = false) -> EventProgress {
        testProgress(completed: completed)
    }

    // MARK: - fetchActiveEvent

    @Test("fetchActiveEvent returns event from server")
    func fetchActiveEventSuccess() async throws {
        let event = Self.makeEvent()
        let client = EventTestClient(event: event, progress: nil)
        let sut = SeasonalEventRepository(apiClient: client)
        let result = try await sut.fetchActiveEvent().value
        #expect(result?.eventId == "evt-1")
        #expect(result?.title == "Summer Challenge")
    }

    @Test("fetchActiveEvent returns nil when no event is active")
    func fetchActiveEventNone() async throws {
        let client = EventTestClient(event: nil, progress: nil)
        let sut = SeasonalEventRepository(apiClient: client)
        let result = try await sut.fetchActiveEvent().value
        #expect(result == nil)
    }

    @Test("fetchActiveEvent uses memory cache on second call")
    func fetchActiveEventCacheHit() async throws {
        let event = Self.makeEvent()
        let client = EventTestClient(event: event, progress: nil)
        let sut = SeasonalEventRepository(apiClient: client)
        _ = try await sut.fetchActiveEvent()
        _ = try await sut.fetchActiveEvent()
        // Should only have called the server once.
        #expect(client.activeEventCallCount == 1)
    }

    @Test("fetchActiveEvent bypasses cache when forceRefresh is true")
    func fetchActiveEventForceRefresh() async throws {
        let event = Self.makeEvent()
        let client = EventTestClient(event: event, progress: nil)
        let sut = SeasonalEventRepository(apiClient: client)
        _ = try await sut.fetchActiveEvent()
        _ = try await sut.fetchActiveEvent(forceRefresh: true)
        #expect(client.activeEventCallCount == 2)
    }

    // MARK: - joinEvent

    @Test("joinEvent updates cached event to hasJoined=true")
    func joinEventUpdatesCache() async throws {
        let event = Self.makeEvent(hasJoined: false)
        let client = EventTestClient(event: event, progress: nil)
        let sut = SeasonalEventRepository(apiClient: client)
        _ = try await sut.fetchActiveEvent()
        try await sut.joinEvent(eventId: "evt-1")
        // After join, cached event should reflect joined state.
        let cached = try await sut.fetchActiveEvent(forceRefresh: false).value
        #expect(cached?.hasJoined == true)
    }

    // MARK: - fetchEventProgress

    @Test("fetchEventProgress returns progress from server")
    func fetchEventProgressSuccess() async throws {
        let event = Self.makeEvent(hasJoined: true)
        let progress = Self.makeProgress()
        let client = EventTestClient(event: event, progress: progress)
        let sut = SeasonalEventRepository(apiClient: client)
        let result = try await sut.fetchEventProgress(eventId: "evt-1").value
        #expect(result?.totalChaptersCompleted == 5)
        #expect(result?.isCompleted == false)
    }

    @Test("fetchEventProgress uses memory cache")
    func fetchEventProgressCacheHit() async throws {
        let progress = Self.makeProgress()
        let client = EventTestClient(event: nil, progress: progress)
        let sut = SeasonalEventRepository(apiClient: client)
        _ = try await sut.fetchEventProgress(eventId: "evt-1")
        _ = try await sut.fetchEventProgress(eventId: "evt-1")
        #expect(client.progressCallCount == 1)
    }

    // MARK: - Progress is read, never posted (OD-07)

    @Test("a refreshed progress read returns the server's recorded completion")
    func progressReadReturnsServerCompletion() async throws {
        let event = Self.makeEvent(hasJoined: true)
        let progress = Self.makeProgress(completed: true)
        let client = EventTestClient(event: event, progress: progress)
        let sut = SeasonalEventRepository(apiClient: client)
        let result = try await sut.fetchEventProgress(eventId: "evt-1", forceRefresh: true).value
        #expect(result?.isCompleted == true)
        #expect(result?.totalChaptersCompleted == 20)
        #expect(client.postCount == 0)
    }

    // MARK: - serverTimeOffset

    @Test("serverTimeOffset is zero when no Date header is present")
    func serverTimeOffsetDefault() async throws {
        let event = Self.makeEvent()
        let client = EventTestClient(event: event, progress: nil)
        let sut = SeasonalEventRepository(apiClient: client)
        _ = try await sut.fetchActiveEvent()
        let offset = await sut.serverTimeOffset
        #expect(offset == 0)
    }
}

// MARK: - SeasonalEventModel tests

@Suite("SeasonalEventModel")
@MainActor
struct SeasonalEventModelTests {

    // MARK: - countdownText formatting (via static formatCountdown)

    @Test("formatCountdown shows days when >= 1 day remaining")
    func countdownTextDays() {
        #expect(SeasonalEventModel.formatCountdown(seconds: 2 * 86_400 + 3 * 3_600 + 15 * 60) == "2d 3h 15m")
    }

    @Test("formatCountdown shows hours when < 1 day remaining")
    func countdownTextHours() {
        #expect(SeasonalEventModel.formatCountdown(seconds: 5 * 3_600 + 42 * 60 + 10) == "5h 42m 10s")
    }

    @Test("formatCountdown shows minutes and seconds when < 1 hour remaining")
    func countdownTextMinutes() {
        #expect(SeasonalEventModel.formatCountdown(seconds: 12 * 60 + 9) == "12m 9s")
    }

    @Test("formatCountdown shows 0m 0s when zero seconds remain")
    func countdownTextZero() {
        #expect(SeasonalEventModel.formatCountdown(seconds: 0) == "0m 0s")
    }

    @Test("formatCountdown clamps negative values to 0m 0s")
    func countdownTextNegative() {
        #expect(SeasonalEventModel.formatCountdown(seconds: -500) == "0m 0s")
    }

    // MARK: - Load states

    @Test("load transitions from .loading to .loaded")
    func loadTransitionsToLoaded() async throws {
        let event = testEvent()
        let client = EventTestClient(event: event, progress: nil)
        let repo = SeasonalEventRepository(apiClient: client)
        let model = SeasonalEventModel(
            repository: repo,
            celebrationPresenter: CelebrationPresenter()
        )
        model.load()
        await waitUntil { if case .loading = model.loadState { return false } else { return true } }
        guard case .loaded(let e, _) = model.loadState else {
            Issue.record("Expected .loaded, got \(model.loadState)")
            return
        }
        #expect(e?.eventId == "evt-1")
    }

    /// W2-SURFACES (invariants 18, 24): Profile lists the event, and an event
    /// link stays on it, only once the server said one is running; "none is
    /// running" is known only from the server's answer, never from a failure.
    @Test("whether an event is running is known only from the server's answer")
    func runningEventIsKnownOnlyFromTheServer() async throws {
        let running = SeasonalEventModel(
            repository: SeasonalEventRepository(apiClient: EventTestClient(event: testEvent(), progress: nil)),
            celebrationPresenter: CelebrationPresenter()
        )
        #expect(running.activeEvent == nil)
        #expect(!running.isKnownToHaveNoActiveEvent)
        running.load()
        await waitUntil { if case .loading = running.loadState { return false } else { return true } }
        #expect(running.activeEvent?.eventId == "evt-1")
        #expect(!running.isKnownToHaveNoActiveEvent)

        let none = SeasonalEventModel(
            repository: SeasonalEventRepository(apiClient: EventTestClient(event: nil, progress: nil)),
            celebrationPresenter: CelebrationPresenter()
        )
        none.load()
        await waitUntil { if case .loading = none.loadState { return false } else { return true } }
        #expect(none.activeEvent == nil)
        #expect(none.isKnownToHaveNoActiveEvent)

        let failed = SeasonalEventModel(
            repository: SeasonalEventRepository(apiClient: FailingEventTestClient()),
            celebrationPresenter: CelebrationPresenter()
        )
        failed.load()
        await waitUntil { if case .loading = failed.loadState { return false } else { return true } }
        #expect(failed.activeEvent == nil)
        #expect(!failed.isKnownToHaveNoActiveEvent, "a failed read is unknown, not 'no event'")
    }

    @Test("load transitions to .error on failure")
    func loadTransitionsToError() async throws {
        let client = FailingEventTestClient()
        let repo = SeasonalEventRepository(apiClient: client)
        let model = SeasonalEventModel(
            repository: repo,
            celebrationPresenter: CelebrationPresenter()
        )
        model.load()
        await waitUntil { if case .loading = model.loadState { return false } else { return true } }
        guard case .error = model.loadState else {
            Issue.record("Expected .error, got \(model.loadState)")
            return
        }
    }

    @Test("an unparseable or absent end date draws no countdown, never one from 1970")
    func unparseableEndDateHasNoCountdown() async throws {
        let event = SeasonalEvent(
            eventId: "evt-1", title: "Undated", description: nil, startsAt: "soon", endsAt: "later",
            targetChapters: 5, dailyTarget: 1, badge: nil, bonusIp: nil
        )
        let model = SeasonalEventModel(
            repository: SeasonalEventRepository(apiClient: EventTestClient(event: event, progress: nil)),
            celebrationPresenter: CelebrationPresenter()
        )
        model.load()
        await waitUntil { if case .loading = model.loadState { return false } else { return true } }
        #expect(model.secondsRemaining == nil)
        #expect(model.countdownText == nil)

        let dated = SeasonalEventModel(
            repository: SeasonalEventRepository(apiClient: EventTestClient(event: testEvent(), progress: nil)),
            celebrationPresenter: CelebrationPresenter()
        )
        dated.load()
        await waitUntil { if case .loading = dated.loadState { return false } else { return true } }
        #expect(dated.secondsRemaining != nil)
    }

    @Test("a server-confirmed completion celebrates once per account and event")
    func eventCompletionCelebratesOncePerAccount() async throws {
        let completed = testEvent(participation: testProgress(completed: true))
        // One store for every account: only the account inside the key separates them.
        let shared = KeyValueStore(defaults: UserDefaults(suiteName: "event-celebration.\(UUID().uuidString)")!)
        func makeModel(_ account: String, _ presenter: CelebrationPresenter) -> SeasonalEventModel {
            SeasonalEventModel(
                repository: SeasonalEventRepository(apiClient: EventTestClient(event: completed, progress: nil)),
                celebrationPresenter: presenter,
                celebrationStore: shared,
                accountKey: account
            )
        }
        let first = CelebrationPresenter()
        let modelA = makeModel("a", first)
        modelA.load()
        await waitUntil { first.currentEvent != nil }
        if case .eventComplete = first.currentEvent { } else {
            Issue.record("Expected the completion celebration, got \(String(describing: first.currentEvent))")
        }
        // Reopened for the same account: already celebrated.
        let again = CelebrationPresenter()
        let modelA2 = makeModel("a", again)
        modelA2.load()
        await waitUntil { if case .loading = modelA2.loadState { return false } else { return true } }
        #expect(again.currentEvent == nil)
        // Account B is not suppressed by account A's record.
        let other = CelebrationPresenter()
        let modelB = makeModel("b", other)
        modelB.load()
        await waitUntil { other.currentEvent != nil }
        #expect(other.currentEvent != nil)
        // Without an account store, nothing is celebrated.
        let none = CelebrationPresenter()
        let anonymous = SeasonalEventModel(
            repository: SeasonalEventRepository(apiClient: EventTestClient(event: completed, progress: nil)),
            celebrationPresenter: none
        )
        anonymous.load()
        await waitUntil { if case .loading = anonymous.loadState { return false } else { return true } }
        #expect(none.currentEvent == nil)
    }
}

// MARK: - Tolerant decoding

@Suite("SeasonalEvent tolerant decoding")
struct SeasonalEventDecodingTests {

    @Test("SeasonalEvent decodes successfully with all fields present")
    func decodesAllFields() throws {
        let json = """
        {
            "eventId": "evt-1",
            "title": "Summer Challenge",
            "description": "Read 20 chapters.",
            "startDate": "2026-07-01T00:00:00Z",
            "endDate": "2026-07-31T23:59:59Z",
            "targetChapters": 20,
            "dailyChapterTarget": 1,
            "badge": null,
            "bonusIP": 300,
            "books": []
        }
        """
        let event = try JSONDecoder.chapterFlow.decode(SeasonalEvent.self, from: Data(json.utf8))
        #expect(event.eventId == "evt-1")
        #expect(event.targetChapters == 20)
        #expect(event.badge == nil)
        #expect(event.hasJoined == false)
    }

    @Test("SeasonalEvent decodes with unknown extra fields (server evolution)")
    func decodesWithUnknownFields() throws {
        let json = """
        {
            "eventId": "evt-99",
            "title": "Future Event",
            "description": null,
            "startDate": "2027-01-01T00:00:00Z",
            "endDate": "2027-01-31T23:59:59Z",
            "targetChapters": 10,
            "dailyChapterTarget": 1,
            "badge": null,
            "bonusIP": 0,
            "newFieldFromFutureServer": "should be ignored",
            "anotherUnknownField": 42
        }
        """
        let event = try JSONDecoder.chapterFlow.decode(SeasonalEvent.self, from: Data(json.utf8))
        #expect(event.eventId == "evt-99")
    }

    @Test("SeasonalEvent decodes optional description as nil when absent")
    func decodesOptionalDescriptionAbsent() throws {
        let json = """
        {
            "eventId": "evt-2",
            "title": "Minimal Event",
            "startDate": "2026-07-01T00:00:00Z",
            "endDate": "2026-07-31T23:59:59Z",
            "targetChapters": 5,
            "dailyChapterTarget": 1,
            "badge": null,
            "bonusIP": 0
        }
        """
        let event = try JSONDecoder.chapterFlow.decode(SeasonalEvent.self, from: Data(json.utf8))
        #expect(event.description == nil)
    }

    @Test("EventProgress decodes with unknown extra fields")
    func eventProgressDecodesWithUnknownFields() throws {
        let json = """
        {
            "userId": "u-1",
            "eventId": "evt-1",
            "totalChaptersCompleted": 7,
            "dailyProgress": {"2026-07-03": ["b1-ch1"]},
            "completed": false,
            "joinedAt": "2026-07-03T08:00:00Z",
            "completedAt": null,
            "newFieldFromFuture": "ignored"
        }
        """
        let progress = try JSONDecoder.chapterFlow.decode(EventProgress.self, from: Data(json.utf8))
        #expect(progress.totalChaptersCompleted == 7)
        #expect(progress.isCompleted == false)
    }

    @Test("ActiveEventResponse decodes nil event gracefully")
    func activeEventResponseNilEvent() throws {
        let json = """
        { "event": null }
        """
        let response = try JSONDecoder.chapterFlow.decode(ActiveEventResponse.self, from: Data(json.utf8))
        #expect(response.event == nil)
    }

    @Test("ActiveEventResponse with neither event nor events is a failure, never 'no event'")
    func activeEventResponseMissingEvent() throws {
        let json = """
        {}
        """
        // The server did not say whether an event is running: unknown ≠ none.
        #expect(throws: (any Error).self) {
            try JSONDecoder.chapterFlow.decode(ActiveEventResponse.self, from: Data(json.utf8))
        }
    }
}

// MARK: - Test doubles

func testEvent(participation: EventProgress? = nil) -> SeasonalEvent {
    SeasonalEvent(
        eventId: "evt-1",
        title: "Summer Challenge",
        description: "Read 20 chapters.",
        startsAt: "2026-07-01T00:00:00Z",
        endsAt: "2099-07-31T23:59:59Z",
        targetChapters: 20,
        dailyTarget: 1,
        badge: nil,
        bonusIp: 300,
        participation: participation
    )
}

func testProgress(completed: Bool = false) -> EventProgress {
    EventProgress(
        eventId: "evt-1",
        totalChaptersCompleted: completed ? 20 : 5,
        dailyProgress: ["2026-07-03": ["c1"]],
        completed: completed,
        joinedAt: "2026-07-03T08:00:00Z",
        completedAt: completed ? "2026-07-28T15:00:00Z" : nil
    )
}

// A simple class (not actor) to track call counts safely from tests. It plays
// the server: after a join, the active feed carries the participation item.
final class EventTestClient: APIClientProtocol, @unchecked Sendable {
    private var event: SeasonalEvent?
    private let progress: EventProgress?

    var activeEventCallCount = 0
    var progressCallCount = 0
    var postCount = 0

    init(event: SeasonalEvent?, progress: EventProgress?) {
        self.event = event
        self.progress = progress
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let data = try makeResponseData(for: endpoint)
        return try JSONDecoder.chapterFlow.decode(T.self, from: data)
    }

    private func makeResponseData(for endpoint: Endpoint) throws -> Data {
        if endpoint.method == .post { postCount += 1 }
        switch endpoint.path {
        case "/book/events/active":
            activeEventCallCount += 1
            return try JSONEncoder().encode(ActiveEventResponse(event: event))
        case let p where p.hasSuffix("/progress"):
            progressCallCount += 1
            guard let prog = progress ?? event?.participation else { throw AppError.notFound }
            return try JSONEncoder().encode(EventProgressResponse(progress: prog))
        case let p where p.hasSuffix("/join"):
            let participation = event?.participation ?? EventProgress(
                eventId: event?.eventId ?? "", totalChaptersCompleted: 0, dailyProgress: [:],
                completed: false, joinedAt: "2026-07-03T10:00:00Z", completedAt: nil
            )
            if let ev = event {
                event = SeasonalEvent(
                    eventId: ev.eventId, title: ev.title, description: ev.description,
                    startsAt: ev.startsAt, endsAt: ev.endsAt, targetChapters: ev.targetChapters,
                    dailyTarget: ev.dailyTarget, badge: ev.badge, bonusIp: ev.bonusIp,
                    isActive: ev.isActive, participation: participation
                )
            }
            return try JSONEncoder().encode(JoinEventResponse(participation: participation, isNew: true))
        default:
            throw AppError.notFound
        }
    }
}

final class FailingEventTestClient: APIClientProtocol, @unchecked Sendable {
    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        throw AppError.offline
    }
}
