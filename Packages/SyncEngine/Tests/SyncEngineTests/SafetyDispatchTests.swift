import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

/// WP-SAFE-02 — SyncEngine half.
///
/// Blocks and moderation reports are durable user work. These prove that a
/// queued safety row (1) drains to its route stamping the stable journal
/// identity as the idempotency key, (2) is retained rather than discarded when
/// the server refuses it, (3) has its settled outcome written where the safety
/// surfaces read it — so a refused report can never be shown as received — and
/// (4) is ordered per person, so one target the server keeps refusing cannot
/// stall the user's other safety work.
@Suite("Safety mutation dispatch", .serialized)
struct SafetyDispatchTests {

    // MARK: - Wire contract

    @Test("a block drains to POST /book/me/blocks with the journal identity as the key")
    @MainActor
    func blockDrainsToBlocksRoute() async throws {
        let context = try freshSafetyContext()
        insertBlock(id: "safety-block.acct-a.u-1.i.1", userID: "u-1", blocked: true, in: context)
        try context.save()

        let client = SafetyClient()
        await SyncEngine(apiClient: client, container: safetyContainer)
            .drainAndWait(userId: "acct-a")

        #expect(await client.callCount == 1)
        let endpoint = try #require(await client.lastEndpoint)
        #expect(endpoint.path == "/book/me/blocks")
        #expect(endpoint.method == .post)
        #expect(await client.lastIdempotencyKey == "safety-block.acct-a.u-1.i.1")
        #expect(fetchSafetyMutation("safety-block.acct-a.u-1.i.1", from: context) == nil)
    }

    @Test("an unblock drains to DELETE /book/me/blocks/{userId}")
    @MainActor
    func unblockDrainsToDeleteRoute() async throws {
        let context = try freshSafetyContext()
        insertBlock(id: "safety-block.acct-a.u-1.i.2", userID: "u-1", blocked: false, in: context)
        try context.save()

        let client = SafetyClient()
        await SyncEngine(apiClient: client, container: safetyContainer)
            .drainAndWait(userId: "acct-a")

        let endpoint = try #require(await client.lastEndpoint)
        #expect(endpoint.path == "/book/me/blocks/u-1")
        #expect(endpoint.method == .delete)
    }

    @Test("a report drains to POST /book/moderation/reports")
    @MainActor
    func reportDrainsToModerationRoute() async throws {
        let context = try freshSafetyContext()
        insertReport(id: "safety-report.acct-a.report.i.1", key: "report.i.1", in: context)
        try context.save()

        let client = SafetyClient()
        await SyncEngine(apiClient: client, container: safetyContainer)
            .drainAndWait(userId: "acct-a")

        let endpoint = try #require(await client.lastEndpoint)
        #expect(endpoint.path == "/book/moderation/reports")
        #expect(endpoint.method == .post)
        #expect(await client.lastIdempotencyKey == "safety-report.acct-a.report.i.1")
    }

    // MARK: - Durability

    @Test("a refused report is retained, never dropped")
    @MainActor
    func refusedReportIsRetained() async throws {
        let context = try freshSafetyContext()
        insertReport(id: "safety-report.acct-a.report.i.2", key: "report.i.2", in: context)
        try context.save()

        // `.forbidden` is non-retryable at transport: one attempt, no backoff.
        let failing = SafetyClient(failWith: .forbidden)
        await SyncEngine(apiClient: failing, container: safetyContainer)
            .drainAndWait(userId: "acct-a")

        let row = try #require(
            fetchSafetyMutation("safety-report.acct-a.report.i.2", from: context)
        )
        #expect(row.status != .quarantined)
        #expect(row.kind == .safetyReport)

        // A later healthy pass sends the retained report exactly once.
        let healthy = SafetyClient()
        await SyncEngine(apiClient: healthy, container: safetyContainer)
            .drainAndWait(userId: "acct-a")
        #expect(await healthy.callCount == 1)
        #expect(fetchSafetyMutation("safety-report.acct-a.report.i.2", from: context) == nil)
    }

    @Test("a report naming nobody is refused before transport, and held")
    @MainActor
    func targetlessReportIsQuarantinedNotSent() async throws {
        let context = try freshSafetyContext()
        let mutation = PendingMutation(
            mutationId: "safety-report.acct-a.report.i.3",
            userId: "acct-a",
            kindRaw: MutationKind.safetyReport.rawValue,
            payloadJSON: """
            {"reportKey":"report.i.3","targetUserId":null,"contentId":null,\
            "contentType":null,"reason":"spam","details":null}
            """
        )
        context.insert(mutation)
        try context.save()

        let client = SafetyClient()
        await SyncEngine(apiClient: client, container: safetyContainer)
            .drainAndWait(userId: "acct-a")

        #expect(await client.callCount == 0, "a report naming nobody reached the wire")
        let row = try #require(
            fetchSafetyMutation("safety-report.acct-a.report.i.3", from: context)
        )
        #expect(row.status == .quarantined, "the refused report was not held")
    }

    // MARK: - What the server said

    @Test("a settled report outcome is recorded where the reporting screen reads it")
    @MainActor
    func settledReportOutcomeIsRecorded() async throws {
        let context = try freshSafetyContext()
        insertReport(id: "safety-report.acct-a.report.i.4", key: "report.i.4", in: context)
        try context.save()

        await SyncEngine(apiClient: SafetyClient(), container: safetyContainer)
            .drainAndWait(userId: "acct-a")

        let record = MutationOutcomeLedger.record(
            for: MutationOutcomeSubject(
                userId: "acct-a", kind: .safetyReport, subjectId: "report.i.4"
            ),
            in: context
        )
        let settled = try #require(record, "the report's outcome was never written down")
        #expect(settled.wasApplied)
        #expect(settled.outcome == .applied)
    }

    @Test("a refused report is recorded as refused, not as an acknowledgement")
    @MainActor
    func refusedReportRecordsRefusal() async throws {
        let context = try freshSafetyContext()
        let mutation = PendingMutation(
            mutationId: "safety-report.acct-a.report.i.5",
            userId: "acct-a",
            kindRaw: MutationKind.safetyReport.rawValue,
            payloadJSON: """
            {"reportKey":"report.i.5","targetUserId":null,"contentId":null,\
            "contentType":null,"reason":"spam","details":null}
            """
        )
        context.insert(mutation)
        try context.save()

        await SyncEngine(apiClient: SafetyClient(), container: safetyContainer)
            .drainAndWait(userId: "acct-a")

        let record = try #require(MutationOutcomeLedger.record(
            for: MutationOutcomeSubject(
                userId: "acct-a", kind: .safetyReport, subjectId: "report.i.5"
            ),
            in: context
        ))
        #expect(record.wasApplied == false, "a refused report read as an acknowledgement")
        #expect(record.outcome == .quarantined)
    }

    @Test("block and unblock answers about one person do not overwrite each other")
    @MainActor
    func blockSubjectsAreDirectionQualified() throws {
        let blockRow = try PendingMutation.make(
            mutationId: "b-1", userId: "acct-a", kind: .safetyBlock,
            payload: SafetyBlockPayload(userId: "u-1", blocked: true)
        )
        let unblockRow = try PendingMutation.make(
            mutationId: "b-2", userId: "acct-a", kind: .safetyBlock,
            payload: SafetyBlockPayload(userId: "u-1", blocked: false)
        )
        #expect(SyncMutationSnapshot(from: blockRow).acknowledgementSubject == "block:u-1")
        #expect(SyncMutationSnapshot(from: unblockRow).acknowledgementSubject == "unblock:u-1")
        #expect(
            SyncMutationSnapshot(from: blockRow).acknowledgementSubject
                != SyncMutationSnapshot(from: unblockRow).acknowledgementSubject
        )
    }

    // MARK: - Causal ordering

    @Test("safety work is ordered per person and per report, never globally")
    @MainActor
    func safetyStreamsArePerSubject() throws {
        let blockOne = try PendingMutation.make(
            mutationId: "b-1", userId: "acct-a", kind: .safetyBlock,
            payload: SafetyBlockPayload(userId: "u-1", blocked: true)
        )
        let unblockOne = try PendingMutation.make(
            mutationId: "b-2", userId: "acct-a", kind: .safetyBlock,
            payload: SafetyBlockPayload(userId: "u-1", blocked: false)
        )
        let blockTwo = try PendingMutation.make(
            mutationId: "b-3", userId: "acct-a", kind: .safetyBlock,
            payload: SafetyBlockPayload(userId: "u-2", blocked: true)
        )
        let otherAccount = try PendingMutation.make(
            mutationId: "b-4", userId: "acct-b", kind: .safetyBlock,
            payload: SafetyBlockPayload(userId: "u-1", blocked: true)
        )

        let key = SyncMutationSnapshot(from: blockOne).streamKey
        #expect(key == "acct-a|safety-block:u-1")
        // Block then unblock of the SAME person share a stream, so order holds.
        #expect(SyncMutationSnapshot(from: unblockOne).streamKey == key)
        // A different person is independent work.
        #expect(SyncMutationSnapshot(from: blockTwo).streamKey != key)
        // And nothing crosses an account boundary.
        #expect(SyncMutationSnapshot(from: otherAccount).streamKey == "acct-b|safety-block:u-1")

        // Reports are independent of each other and of any block, so one report
        // the server keeps refusing cannot stall the next one the user files.
        let reportOne = try PendingMutation.make(
            mutationId: "r-1", userId: "acct-a", kind: .safetyReport,
            payload: SafetyReportPayload(
                reportKey: "report.a.1", targetUserId: "u-1", contentId: nil,
                contentType: "public_profile", reason: "harassment", details: nil
            )
        )
        let reportTwo = try PendingMutation.make(
            mutationId: "r-2", userId: "acct-a", kind: .safetyReport,
            payload: SafetyReportPayload(
                reportKey: "report.a.2", targetUserId: "u-1", contentId: nil,
                contentType: "public_profile", reason: "spam", details: nil
            )
        )
        let firstReportKey = SyncMutationSnapshot(from: reportOne).streamKey
        #expect(firstReportKey == "acct-a|safety-report:report.a.1")
        #expect(
            SyncMutationSnapshot(from: reportTwo).streamKey != firstReportKey,
            "a refused report would hold back every later report"
        )
        #expect(firstReportKey != key, "a report shares a stream with a block")
    }

    /// Sharing a stream key is only half the guarantee; this is the half a user
    /// feels. The blocked-people surface can lift a block while the block itself
    /// is still owed, so the two rows genuinely coexist in the queue — and a
    /// `DELETE /blocks/u-1` that reached the server before its `POST` would
    /// leave the person blocked on the server forever, with nothing left on the
    /// device that says so.
    @Test("an unblock never overtakes the block it lifts")
    @MainActor
    func unblockNeverOvertakesItsBlock() async throws {
        let context = try freshSafetyContext()
        insertBlock(
            id: "safety-block.acct-a.u-1.i.1", userID: "u-1", blocked: true,
            createdAt: Date(timeIntervalSince1970: 1_000), in: context
        )
        insertBlock(
            id: "safety-block.acct-a.u-1.i.2", userID: "u-1", blocked: false,
            createdAt: Date(timeIntervalSince1970: 2_000), in: context
        )
        try context.save()

        // Fails the first call it receives — the FIFO-earliest, which is the
        // block. The drain is serial, so this is deterministic.
        let client = FailFirstSafetyClient()
        await SyncEngine(apiClient: client, container: safetyContainer)
            .drainAndWait(userId: "acct-a")

        #expect(
            await client.callCount == 1,
            "the unblock was dispatched while the block it lifts was still owed"
        )
        #expect(await client.lastEndpoint?.method == .post, "the DELETE went first")
        let unblock = try #require(
            fetchSafetyMutation("safety-block.acct-a.u-1.i.2", from: context)
        )
        #expect(unblock.status == .pending)
        #expect(unblock.attemptCount == 0, "the unblock was attempted out of order")
        let block = try #require(fetchSafetyMutation("safety-block.acct-a.u-1.i.1", from: context))
        #expect(block.status == .failed, "the refused block was not retained")
    }
}

// MARK: - Test doubles & helpers

private actor SafetyClient: APIClientProtocol {
    private(set) var callCount = 0
    private(set) var lastEndpoint: Endpoint?
    private(set) var lastIdempotencyKey: String?
    private let failWith: AppError?

    init(failWith: AppError? = nil) {
        self.failWith = failWith
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        callCount += 1
        lastEndpoint = endpoint
        lastIdempotencyKey = endpoint.idempotencyKey
        if let failWith { throw failWith }
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }
}

// swiftlint:disable:next force_try
private let safetyContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV8.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}()

@MainActor
private func freshSafetyContext() throws -> ModelContext {
    let context = safetyContainer.mainContext
    try context.delete(model: PendingMutation.self)
    try context.delete(model: CachedKeyValue.self)
    try context.save()
    return context
}

@MainActor
private func insertBlock(
    id: String,
    userID: String,
    blocked: Bool,
    accountID: String = "acct-a",
    createdAt: Date = Date(),
    in context: ModelContext
) {
    context.insert(
        PendingMutation(
            mutationId: id,
            userId: accountID,
            kindRaw: MutationKind.safetyBlock.rawValue,
            payloadJSON: "{\"userId\":\"\(userID)\",\"blocked\":\(blocked)}",
            createdAt: createdAt
        )
    )
}

/// Refuses only the first call of a drain, then succeeds — so a stream's
/// earliest row fails and anything ordered behind it can be seen not to run.
private actor FailFirstSafetyClient: APIClientProtocol {
    private(set) var callCount = 0
    private(set) var lastEndpoint: Endpoint?

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        callCount += 1
        lastEndpoint = endpoint
        if callCount == 1 { throw AppError.invalidInput("server rejected") }
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }
}

@MainActor
private func insertReport(
    id: String,
    key: String,
    accountID: String = "acct-a",
    in context: ModelContext
) {
    context.insert(
        PendingMutation(
            mutationId: id,
            userId: accountID,
            kindRaw: MutationKind.safetyReport.rawValue,
            payloadJSON: """
            {"reportKey":"\(key)","targetUserId":"u-1","contentId":null,\
            "contentType":"public_profile","reason":"harassment","details":null}
            """
        )
    )
}

@MainActor
private func fetchSafetyMutation(
    _ mutationID: String,
    from context: ModelContext
) -> PendingMutation? {
    let descriptor = FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.mutationId == mutationID }
    )
    return try? context.fetch(descriptor).first
}
