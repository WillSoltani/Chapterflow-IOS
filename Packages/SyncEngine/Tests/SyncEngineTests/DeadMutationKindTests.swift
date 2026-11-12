import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import SyncEngine

// CL-074 (invariants 17, 18). `quizSubmit` and `commitment` have no producer, so
// their cases are gone. A row an earlier build left on disk under either raw
// value reads as `kind == nil` and is held as `unknown_kind`, as any unknown kind
// is: never deleted, never reported applied, never sent.
//
// `savedToggle` is NOT among them. It still has production producers at this
// base (`NotebookLegacyQueue` in `NotebookMutationOutbox.swift`), so invariant
// 17's rule keeps it; see `liveSavedToggleStillDispatches`.

private actor CountingClient: APIClientProtocol {
    private(set) var paths: [String] = []

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        paths.append(endpoint.path)
        return try JSONDecoder().decode(T.self, from: Data(#"{"savedBookIds":[]}"#.utf8))
    }
}

@Suite("Dead mutation kinds", .serialized)
struct DeadMutationKindTests {

    private static let legacyRows: [(raw: String, payload: String)] = [
        ("quizSubmit", #"{"bookId":"b","chapterNumber":1,"sessionId":"s","answers":{"q":"c"}}"#),
        ("commitment", #"{"bookId":"b","chapterId":"c","ifStatement":"if","thenStatement":"then","followUpDays":7}"#),
    ]

    @Test("rows with a dead raw kind are held as unknown_kind after a drain, and no request is sent")
    @MainActor
    func legacyDeadKindRowsAreHeldAsUnknownKind() async throws {
        let (container, context) = try makeBudgetContext()
        for (index, row) in Self.legacyRows.enumerated() {
            context.insert(PendingMutation(
                mutationId: "legacy-\(row.raw)",
                userId: "account-a",
                kindRaw: row.raw,
                payloadJSON: row.payload,
                createdAt: Date(timeIntervalSince1970: 1_000 + TimeInterval(index))
            ))
        }
        try context.save()
        let client = CountingClient()
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")

        for row in Self.legacyRows {
            let stored = try #require(fetchBudgetRow("legacy-\(row.raw)", from: context))
            #expect(stored.kind == nil)
            #expect(stored.status == .quarantined)
            #expect(stored.lastError == "sync.quarantine.unknown_kind")
            #expect(stored.payloadJSON == row.payload, "held verbatim")
            #expect(stored.attemptCount == 0)
        }
        #expect(await client.paths.isEmpty)
        #expect(engine.status.quarantinedCount == Self.legacyRows.count)
        #expect(engine.status.retryableQuarantinedCount == 0, "Try Again never claims them")
    }

    @Test("the deleted kinds are gone from the enum")
    func deadKindsAreNotCases() {
        let raw = Set(MutationKind.allCases.map(\.rawValue))
        #expect(!raw.contains("quizSubmit"))
        #expect(!raw.contains("commitment"))
    }

    @Test("savedToggle keeps its producer and its dispatch: it is not dead at this base")
    @MainActor
    func liveSavedToggleStillDispatches() async throws {
        let (container, context) = try makeBudgetContext()
        context.insert(PendingMutation(
            mutationId: "toggle",
            userId: "account-a",
            kindRaw: MutationKind.savedToggle.rawValue,
            payloadJSON: #"{"bookId":"book-a","saved":true}"#
        ))
        try context.save()
        let client = CountingClient()
        let engine = SyncEngine(apiClient: client, container: container)

        await engine.drainAndWait(userId: "account-a")

        #expect(fetchBudgetRow("toggle", from: context) == nil)
        #expect(await client.paths.count == 1)
    }
}
