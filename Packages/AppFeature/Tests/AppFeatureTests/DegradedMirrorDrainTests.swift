@testable import AuthKit
import CoreKit
import Foundation
import Networking
import os
import Persistence
import SwiftData
@testable import SyncEngine
import Testing
@testable import AppFeature

/// DEGRADED (CL-010), red-team J, on the production-composed stack
/// (W4-SESSION-NETWORK Invariant 12).
///
/// When the local token mirror is corrupt, `SessionManager.validToken` throws
/// `LocalAuthDegraded`, a non-`AppError`. Before this package `APIClient`
/// propagated it unclassified, the outbox recorded `sync.failure.unknown`, and
/// every queued write was quarantined after its 8-attempt budget. Through the
/// whole stack (`SessionManager` → `AccountBoundSessionTokenProvider` →
/// `APIClient` → `SessionScopedAPIClient` → the scope's `SyncEngine`) the
/// failure is now a typed local-auth pause: no attempt is spent, nothing is
/// quarantined, no refresh runs, and the mirror is never touched.
@Suite("Degraded mirror drain — production stack", .serialized)
@MainActor
struct DegradedMirrorDrainTests {
    private let subject = "degraded-a"

    /// A Keychain mirror whose item cannot be decoded. Every write path counts,
    /// so the test can prove nothing reset, replaced or deleted it.
    private final class CorruptTokenStore: TokenStoring, @unchecked Sendable {
        private let counts = OSAllocatedUnfairLock(initialState: (saves: 0, deletes: 0, resets: 0))
        var saveCount: Int { counts.withLock { $0.saves } }
        var deleteCount: Int { counts.withLock { $0.deletes } }
        var resetCount: Int { counts.withLock { $0.resets } }

        func save(_ tokens: StoredTokens) throws { counts.withLock { $0.saves += 1 } }
        func load() throws -> StoredTokens? { throw PersistenceError.invalidTokenData }
        func delete() throws { counts.withLock { $0.deletes += 1 } }
        func inspectHealth() -> LocalAuthStateHealth { .degradedReadOnly(.corruptTokenData) }
        func resetWithConsent(_ consent: LocalResetConsent) throws -> Bool {
            counts.withLock { $0.resets += 1 }
            return false
        }
    }

    private actor Transport {
        private(set) var requestCount = 0
        func answer(_ request: URLRequest) -> ScriptedHTTPReply {
            requestCount += 1
            return ScriptedHTTPReply(status: 200, body: Data(#"{"bookState":{}}"#.utf8))
        }
    }

    @Test("nine drain passes over a degraded mirror leave attemptCount 0, the row unquarantined, a closed non-unknown code, 0 refreshes and the mirror untouched")
    func degradedMirrorPausesWithoutSpendingAttempts() async throws {
        let identity = try makeStackIdentity(subject)
        let store = CorruptTokenStore()
        let refresher = CountingStackRefresher(subject: subject)
        let session = SessionManager(tokenStore: store, refresher: refresher, hermeticIdentity: identity)
        let transport = Transport()
        let host = makeStackHost()
        let urlSession = ScriptedStackURLProtocol.session(host: host) { await transport.answer($0) }
        let scope = try await makeProductionSessionScope(
            session: session, identity: identity, host: host, urlSession: urlSession
        )
        let graph = try #require(scope.graph)
        let context = ModelContext(graph.persistence.controller.container)
        context.insert(PendingMutation(
            mutationId: "degraded-cursor",
            userId: subject,
            kindRaw: MutationKind.progressCursor.rawValue,
            payloadJSON: #"{"bookId":"b-atomic-habits","chapterId":"ch-1"}"#,
            createdAt: Date(timeIntervalSince1970: 1_000)
        ))
        try context.save()

        for _ in 0..<9 {
            await graph.syncEngine.drainAndWait(userId: subject)
        }

        let reader = ModelContext(graph.persistence.controller.container)
        let row = try #require(try reader.fetch(FetchDescriptor<PendingMutation>(
            predicate: #Predicate { $0.mutationId == "degraded-cursor" }
        )).first)
        #expect(row.attemptCount == 0, "a local-auth pause spends no attempt")
        #expect(row.status != .quarantined)
        #expect(await graph.syncEngine.quarantinedMutationCount(userId: subject) == 0)
        #expect(row.lastError != MutationFailureCode.unknown.rawValue)
        #expect(row.lastError == MutationFailureCode.localAuthUnavailable.rawValue)
        #expect(await refresher.callCount == 0, "a degraded mirror never triggers a refresh")
        #expect(store.saveCount == 0 && store.deleteCount == 0 && store.resetCount == 0,
                "the corrupt mirror is retained: no save, delete or reset")
        #expect(await transport.requestCount == 0, "no request left without a token")
        #expect(session.authState == .signedIn(identity), "no sign-out")
        #expect(session.localAuthDegrade == .corruptTokenData)
    }
}
