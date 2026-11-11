@testable import AuthKit
import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import AppFeature

// CL-078: Settings' Try Again reaches the active account's own engine on a real
// graph-backed scope, and its rows are sent through that account's real stack.
@Suite("Held writes retry", .serialized)
@MainActor
struct HeldWritesRetryTests {
    private actor Transport {
        private(set) var paths: [String] = []
        func answer(_ request: URLRequest) -> ScriptedHTTPReply {
            paths.append(request.url?.path ?? "")
            return ScriptedHTTPReply(status: 200, body: Data(#"{"bookState":{}}"#.utf8))
        }
    }

    private struct SignedIn {
        let model: AppModel
        let graph: SessionPrivateGraph
        let transport: Transport
    }

    private func signedInModel(subject: String) async throws -> SignedIn {
        let identity = try makeStackIdentity(subject)
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: makeStackTokens(subject: subject, marker: "held-writes")),
            refresher: CountingStackRefresher(subject: subject),
            hermeticIdentity: identity
        )
        let transport = Transport()
        let host = makeStackHost()
        let urlSession = ScriptedStackURLProtocol.session(host: host) { await transport.answer($0) }
        let scope = try await makeProductionSessionScope(
            session: session, identity: identity, host: host, urlSession: urlSession
        )
        let model = makeTestAppModel(session: session) { _ in scope }
        await model.reconcileCurrentSession()
        let active = try #require(model.activeSessionScope)
        return SignedIn(model: model, graph: try #require(active.graph), transport: transport)
    }

    private func insertHeld(_ graph: SessionPrivateGraph, subject: String, id: String, reason: String) throws {
        let context = ModelContext(graph.persistence.controller.container)
        context.insert(PendingMutation(
            mutationId: id,
            userId: subject,
            kindRaw: MutationKind.progressCursor.rawValue,
            payloadJSON: #"{"bookId":"b-atomic-habits","chapterId":"ch-1"}"#,
            createdAt: Date(timeIntervalSince1970: 1_000),
            attemptCount: 8,
            lastError: reason,
            statusRaw: MutationStatus.quarantined.rawValue
        ))
        try context.save()
    }

    private func status(_ graph: SessionPrivateGraph, id: String) throws -> MutationStatus? {
        let reader = ModelContext(graph.persistence.controller.container)
        return try reader.fetch(FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.mutationId == id }
        )).first?.status
    }

    @Test("Try Again sends the active account's retry-exhausted row and leaves a structural row held")
    func retryReachesTheActiveEngine() async throws {
        let subject = "held-\(UUID().uuidString)"
        let app = try await signedInModel(subject: subject)
        let graph = app.graph
        try insertHeld(graph, subject: subject, id: "exhausted", reason: "sync.quarantine.terminal_retry_exhausted")
        try insertHeld(graph, subject: subject, id: "structural", reason: "sync.quarantine.malformed_payload")

        await app.model.sessionCoordinator.retryHeldWrites()

        #expect(try status(graph, id: "exhausted") == nil, "sent and removed")
        #expect(try status(graph, id: "structural") == .quarantined)
        #expect(await app.transport.paths.filter { $0.contains("b-atomic-habits") }.count == 1)
        #expect(graph.syncEngine.status.quarantinedCount == 1)
        #expect(graph.syncEngine.status.retryableQuarantinedCount == 0)
    }

    @Test("with no active account Try Again does nothing")
    func retryWithNoScopeDoesNothing() async {
        let model = makeTestAppModel(session: SessionManager(tokenStore: InMemoryTokenStore()))

        await model.sessionCoordinator.retryHeldWrites()

        #expect(model.activeSessionScope == nil)
    }
}
