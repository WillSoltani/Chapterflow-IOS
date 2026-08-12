import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

/// WP-WIRE-01 Finding B (CF2-026) — SyncEngine half.
///
/// The reading-settings write is a first-class durable outbox mutation. These
/// prove that a queued `readingSettings` row (1) drains to `PATCH /book/me/settings`
/// stamping the stable journal identity as the idempotency key with the same
/// `{ settings: {...} }` wire body the online repository sends, (2) is **retained
/// as retryable** when the PATCH fails and later drains once it succeeds — never
/// silently discarded — and (3) shares one account-wide `settings` causal stream
/// so rapid preference edits serialize last-write-wins.
@Suite("Reading-settings dispatch", .serialized)
struct ReadingSettingsDispatchTests {

    // MARK: - Red proof: failure is retryable and drains later

    @Test("a failed reading-settings PATCH is retained as retryable and drains on a later pass")
    @MainActor
    func failedReadingSettingsRemainsRetryableAndDrainsLater() async throws {
        let container = readingSettingsContainer
        let context = try freshReadingSettingsContext()
        insertReadingSettings(id: "reading-settings:account-a", in: context)
        try context.save()

        // `.forbidden` is non-retryable at transport, so the drain ends after one
        // wire attempt with no backoff sleep — the row must survive as `.failed`.
        let failing = ReadingSettingsClient(failWith: .forbidden)
        let firstEngine = SyncEngine(apiClient: failing, container: container)
        await firstEngine.drainAndWait(userId: "account-a")

        let afterFailure = try #require(
            fetchReadingSettingsMutation("reading-settings:account-a", from: context)
        )
        #expect(afterFailure.status == .failed)          // durable, not deleted
        #expect(afterFailure.status != .quarantined)     // still retryable, not terminal
        #expect(afterFailure.kind == .readingSettings)
        #expect(await failing.callCount == 1)

        // A later drain with a healthy server applies the retained write exactly once.
        let healthy = ReadingSettingsClient()
        let secondEngine = SyncEngine(apiClient: healthy, container: container)
        await secondEngine.drainAndWait(userId: "account-a")

        #expect(fetchReadingSettingsMutation("reading-settings:account-a", from: context) == nil)
        #expect(await healthy.callCount == 1)
    }

    // MARK: - Wire contract: idempotency key + PATCH body

    @Test("dispatch stamps the journal identity as the idempotency key and replays the settings body")
    @MainActor
    func dispatchStampsIdempotencyKeyAndSettingsBody() async throws {
        let payload = ReadingSettingsPayload(
            defaultDepth: "hard", readingTone: "competitive",
            fontScale: 1.25, audioSpeed: 1.5
        )
        // ReadingSettingsPayload round-trips losslessly (replayed verbatim).
        let roundTripped = try JSONDecoder().decode(
            ReadingSettingsPayload.self,
            from: JSONEncoder().encode(payload)
        )
        #expect(roundTripped == payload)

        let mutation = try PendingMutation.make(
            mutationId: "reading-settings:account-a",
            userId: "account-a",
            kind: .readingSettings,
            payload: payload
        )
        let client = ReadingSettingsClient()
        let engine = SyncEngine(apiClient: client, container: readingSettingsContainer)

        let outcome = try await engine.dispatchMutation(SyncMutationSnapshot(from: mutation))

        #expect(outcome == .applied)
        let endpoint = try #require(await client.lastEndpoint)
        #expect(endpoint.method == .patch)
        #expect(endpoint.path == "/book/me/settings")
        #expect(endpoint.idempotencyKey == "reading-settings:account-a")
        let bodyData = try #require(endpoint.httpBody)
        let bodyJSON = try #require(String(bytes: bodyData, encoding: .utf8))
        #expect(bodyJSON.contains("\"settings\""))
        #expect(bodyJSON.contains("\"defaultDepth\":\"hard\""))
        #expect(bodyJSON.contains("\"readingTone\":\"competitive\""))
    }

    // MARK: - Causal stream: account-wide settings scope

    @Test("reading-settings writes share one account-wide settings causal stream")
    @MainActor
    func readingSettingsSharesAccountSettingsStream() throws {
        let first = try PendingMutation.make(
            mutationId: "reading-settings:account-a",
            userId: "account-a",
            kind: .readingSettings,
            payload: ReadingSettingsPayload(defaultDepth: "medium")
        )
        let second = try PendingMutation.make(
            mutationId: "reading-settings:account-a",
            userId: "account-a",
            kind: .readingSettings,
            payload: ReadingSettingsPayload(defaultDepth: "hard")
        )
        let otherAccount = try PendingMutation.make(
            mutationId: "reading-settings:account-b",
            userId: "account-b",
            kind: .readingSettings,
            payload: ReadingSettingsPayload(defaultDepth: "easy")
        )
        let bookWrite = try PendingMutation.make(
            userId: "account-a",
            kind: .savedToggle,
            payload: SavedTogglePayload(bookId: "book-a", saved: true)
        )

        let firstKey = SyncMutationSnapshot(from: first).streamKey
        #expect(firstKey == "account-a|settings")
        #expect(SyncMutationSnapshot(from: second).streamKey == firstKey)      // same stream
        #expect(SyncMutationSnapshot(from: otherAccount).streamKey == "account-b|settings")
        #expect(SyncMutationSnapshot(from: otherAccount).streamKey != firstKey) // account-scoped
        #expect(SyncMutationSnapshot(from: bookWrite).streamKey != firstKey)    // distinct entity scope
    }
}

// MARK: - Test doubles & helpers

private actor ReadingSettingsClient: APIClientProtocol {
    private(set) var callCount = 0
    private(set) var lastEndpoint: Endpoint?
    private let failWith: AppError?

    init(failWith: AppError? = nil) {
        self.failWith = failWith
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        callCount += 1
        lastEndpoint = endpoint
        if let failWith {
            throw failWith
        }
        // The dispatcher decodes an empty settings response — any JSON object works.
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }
}

// swiftlint:disable:next force_try
private let readingSettingsContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV7.models)
    let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: configuration)
}()

@MainActor
private func freshReadingSettingsContext() throws -> ModelContext {
    let context = readingSettingsContainer.mainContext
    try context.delete(model: PendingMutation.self)
    try context.save()
    return context
}

@MainActor
@discardableResult
private func insertReadingSettings(
    id: String,
    userID: String = "account-a",
    in context: ModelContext
) -> PendingMutation {
    let mutation = PendingMutation(
        mutationId: id,
        userId: userID,
        kindRaw: MutationKind.readingSettings.rawValue,
        payloadJSON: "{\"defaultDepth\":\"medium\",\"readingTone\":\"direct\",\"fontScale\":1,\"audioSpeed\":1}"
    )
    context.insert(mutation)
    return mutation
}

@MainActor
private func fetchReadingSettingsMutation(
    _ mutationID: String,
    from context: ModelContext
) -> PendingMutation? {
    let descriptor = FetchDescriptor<PendingMutation>(
        predicate: #Predicate { $0.mutationId == mutationID }
    )
    return try? context.fetch(descriptor).first
}
