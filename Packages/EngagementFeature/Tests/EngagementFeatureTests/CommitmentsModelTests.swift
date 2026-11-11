import Testing
import Foundation
@testable import EngagementFeature
import Models
import Networking
import CoreKit

// MARK: - CommitmentsModel tests

@Suite("CommitmentsModel")
@MainActor
struct CommitmentsModelTests {

    private func makeModel(commitments: [Commitment]) -> CommitmentsModel {
        let repo = CommitmentRepository(apiClient: StubAllCommitmentsClient(commitments: commitments))
        return CommitmentsModel(repository: repo)
    }

    @Test("activeCommitments filters to only active status")
    func activeCommitmentsFiltered() {
        let model = CommitmentsModel(repository: CommitmentRepository.previewEmpty)
        model.loadState = .loaded([.testActive, .testDone])
        #expect(model.activeCommitments.count == 1)
        #expect(model.activeCommitments[0].id == "test-001")
    }

    // V2-07: `doneCommitments` had no production caller and was removed; the
    // screen lists every non-active commitment through `pastCommitments`.
    @Test("pastCommitments holds the done commitment and not the active one")
    func doneCommitmentsFiltered() {
        let model = CommitmentsModel(repository: CommitmentRepository.previewEmpty)
        model.loadState = .loaded([.testActive, .testDone])
        #expect(model.pastCommitments.count == 1)
        #expect(model.pastCommitments[0].id == "test-002")
        #expect(model.pastCommitments[0].status == .done)
    }

    @Test("overdueCommitments returns active commitments past follow-up date")
    func overdueCommitmentsDetected() {
        let overdue = Commitment(
            id: "overdue-1",
            bookId: "book-x",
            chapterId: "ch-x",
            ifStatement: "trigger",
            thenStatement: "action",
            followUpDate: Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date(),
            status: .active,
            outcome: nil,
            reflection: nil,
            createdAt: Date()
        )
        let model = CommitmentsModel(repository: CommitmentRepository.previewEmpty)
        model.loadState = .loaded([overdue, .testActive])
        #expect(model.overdueCommitments.count == 1)
        #expect(model.overdueCommitments[0].id == "overdue-1")
    }

    @Test("overdueCommitments is empty when all active are in the future")
    func overdueCommitmentsEmptyWhenFuture() {
        let model = CommitmentsModel(repository: CommitmentRepository.previewEmpty)
        model.loadState = .loaded([.testActive])
        #expect(model.overdueCommitments.isEmpty)
    }

    @Test("completed, skipped, expired and unknown statuses are past, never active")
    func completedSkippedExpiredNeverRenderAsActive() {
        func item(_ id: String, _ status: CommitmentStatus) -> Commitment {
            Commitment(
                id: id, bookId: "b", chapterId: "b-ch01", ifStatement: "If a, then b", thenStatement: "",
                followUpDate: Date(timeIntervalSinceNow: -86_400), status: status, outcome: nil,
                reflection: nil, createdAt: Date(), chapterNumber: 1
            )
        }
        let model = CommitmentsModel(repository: CommitmentRepository.previewEmpty)
        model.loadState = .loaded([
            item("a", .active), item("c", .done), item("s", .skipped), item("e", .expired), item("u", .unknown("paused")),
        ])
        #expect(model.activeCommitments.map(\.id) == ["a"])
        #expect(model.overdueCommitments.map(\.id) == ["a"])
        #expect(model.pastCommitments.map(\.id) == ["c", "s", "e", "u"])
        #expect(model.pastCommitments.map(\.status) == [.done, .skipped, .expired, .unknown("paused")])
        #expect(model.activeCommitment(bookId: "b", chapterNumber: 1)?.id == "a")
    }

    @Test("a commitment's detail is derived from the list; no item GET is ever sent")
    func commitmentDetailDerivesFromListNeverRequestsItem() async throws {
        let client = StubAllCommitmentsClient(commitments: [.testActive, .testDone])
        let repo = CommitmentRepository(apiClient: client)
        let model = CommitmentsModel(repository: repo)
        model.load()
        await waitUntil { if case .loaded = model.loadState { return true } else { return false } }
        // V2-07: `commitment(id:)` on the model and the repository had no
        // production caller and were removed; the detail is read from the list.
        guard case .loaded(let loaded) = model.loadState else {
            Issue.record("the list did not load")
            return
        }
        #expect(loaded.first { $0.id == "test-002" }?.status == .done)
        #expect(try await repo.fetchCommitments(forceRefresh: true).value.first { $0.id == "test-001" }?.id == "test-001")
        #expect(client.requests.allSatisfy { $0 == "GET /book/me/commitments" })
        #expect(client.requests.count == 2)
    }

    @Test("an offline create is 'not saved', keeps the draft and shows no local- commitment")
    func offlineCommitmentCreateFailsKeepsDraftAndWritesNoOutboxRow() async throws {
        let client = StubAllCommitmentsClient(commitments: [], offlineWrites: true)
        let model = CommitmentsModel(repository: CommitmentRepository(apiClient: client))
        model.load()
        await waitUntil { if case .loaded = model.loadState { return true } else { return false } }
        let draft = CommitmentDraft(
            bookId: "b-atomic-habits", chapterNumber: 2, trigger: "I pour coffee", action: "I read one page"
        )
        let result = await model.create(draft)
        #expect(result == .notSavedOffline)
        guard case .loaded(let list) = model.loadState else {
            Issue.record("Expected the loaded list to stay")
            return
        }
        #expect(list.isEmpty)
        #expect(!list.contains { $0.id.hasPrefix("local-") })
        #expect(client.requests.filter { $0.hasPrefix("POST") }.count == 1)
    }

    @Test("a create attempt's Idempotency-Key is reused only to retry that same attempt")
    func createAttemptKeyIsReusedOnlyOnRetryOfTheSameAttempt() async throws {
        let client = StubAllCommitmentsClient(commitments: [], offlineWrites: true)
        let counter = KeyCounter()
        let model = CommitmentsModel(repository: CommitmentRepository(apiClient: client), makeKey: { counter.next() })
        var draft = CommitmentDraft(bookId: "b", chapterNumber: 1, trigger: "I pour coffee", action: "I read a page")
        _ = await model.create(draft)
        _ = await model.create(draft) // retry of the same attempt
        draft.action = "I read two pages"
        _ = await model.create(draft) // a new attempt
        #expect(client.keys == ["key-1", "key-1", "key-2"])
        client.offlineWrites = false
        let saved = await model.create(draft) // retry of attempt 2, now answered
        #expect(client.keys.last == "key-2")
        if case .saved = saved { } else { Issue.record("Expected .saved, got \(saved)") }
        _ = await model.create(draft) // after a confirmed save, a send is a new attempt
        #expect(client.keys.last == "key-3")
    }

    @Test("an over-length plan is refused before anything is sent")
    func overLengthPlanIsRefusedNotTruncated() async {
        let client = StubAllCommitmentsClient(commitments: [])
        let model = CommitmentsModel(repository: CommitmentRepository(apiClient: client))
        let draft = CommitmentDraft(
            bookId: "b", chapterNumber: 1, trigger: String(repeating: "x", count: 490), action: "I read a page"
        )
        #expect(!draft.isSendable)
        let result = await model.create(draft)
        if case .failed = result { } else { Issue.record("Expected a refusal, got \(result)") }
        #expect(client.requests.isEmpty)
    }

    @Test("load transitions from idle to loaded")
    func loadTransitions() async throws {
        let model = makeModel(commitments: [.testActive])
        model.load()
        await waitUntil { if case .loaded = model.loadState { return true } else { return false } }
        guard case .loaded(let list) = model.loadState else {
            Issue.record("Expected .loaded state")
            return
        }
        #expect(list.count == 1)
    }

    @Test("load is idempotent — second call while loading is a no-op")
    func loadIsIdempotent() async throws {
        let model = makeModel(commitments: [.testActive])
        model.load()
        model.load() // Second call during loading should be ignored
        await waitUntil { if case .loaded = model.loadState { return true } else { return false } }
        guard case .loaded(let list) = model.loadState else {
            Issue.record("Expected .loaded state")
            return
        }
        #expect(list.count == 1)
    }
}

// MARK: - Stub

/// Plays the deployed commitments routes and records every request
/// (`"METHOD path"`) and every create's `Idempotency-Key`.
private final class StubAllCommitmentsClient: APIClientProtocol, @unchecked Sendable {
    // concurrency-invariant: test-only; the mutable fields are guarded by `lock`.
    private let lock = NSLock()
    private let commitments: [Commitment]
    private var _requests: [String] = []
    private var _keys: [String?] = []
    private var _offlineWrites: Bool

    init(commitments: [Commitment], offlineWrites: Bool = false) {
        self.commitments = commitments
        self._offlineWrites = offlineWrites
    }

    var requests: [String] { lock.withLock { _requests } }
    var keys: [String?] { lock.withLock { _keys } }
    var offlineWrites: Bool {
        get { lock.withLock { _offlineWrites } }
        set { lock.withLock { _offlineWrites = newValue } }
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let offline: Bool = lock.withLock {
            _requests.append("\(endpoint.method.rawValue.uppercased()) \(endpoint.path)")
            if endpoint.method == .post { _keys.append(endpoint.idempotencyKey) }
            return _offlineWrites && endpoint.method != .get
        }
        if offline { throw AppError.offline }
        let data: Data
        switch endpoint.method {
        case .get where endpoint.path == "/book/me/commitments":
            data = try JSONCoding.encoder.encode(CommitmentsResponse(commitments: commitments))
        case .post where endpoint.path == "/book/me/commitments":
            let created = commitments.first ?? .testActive
            data = try JSONCoding.encoder.encode(CommitmentResponse(commitment: created, created: true))
        case .patch:
            let updated = commitments.first ?? .testActive
            data = try JSONCoding.encoder.encode(CommitmentResponse(commitment: updated))
        default:
            throw AppError.notFound
        }
        do {
            return try JSONCoding.decoder.decode(T.self, from: data)
        } catch {
            throw AppError.decoding(error)
        }
    }
}

private final class KeyCounter: @unchecked Sendable {
    // concurrency-invariant: test-only; `count` is guarded by `lock`.
    private let lock = NSLock()
    private var count = 0
    func next() -> String { lock.withLock { count += 1; return "key-\(count)" } }
}
