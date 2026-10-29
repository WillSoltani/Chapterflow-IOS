@testable import AuthKit
import CoreKit
import Foundation
import Networking
import Persistence
import Testing
@testable import AppFeature

/// STAGGER (CR2-networking-auth-core-10), red-team K, production-stack
/// variant (W4-SESSION-NETWORK Invariant 13).
///
/// Three requests send token T. The server rejects them with the deployed 401
/// `unauthenticated` one at a time, each only after the previous request's
/// refresh finished and its replay arrived. Before this package each 401 called
/// an unconditional refresh, so three staggered 401s cost three Cognito
/// refreshes. A refresh is now tied to the token the rejected request sent:
/// once T′ replaced T, a 401 for T replays with T′ at no cost, while a 401 for
/// T′ itself refreshes again. The token-bound refresh must survive the
/// account-bound provider, which would otherwise fall back to the protocol's
/// unbound default.
@Suite("Staggered refresh — production stack")
@MainActor
struct StaggeredRefreshTests {
    private let subject = "stagger-a"

    /// Requests that carry T are held until all three have arrived, then
    /// rejected one by one: the first at once, each later one only after the
    /// previous rejection's replay arrived. Any other bearer gets a 200,
    /// except that the next request carrying `rejectOnce` gets one 401.
    private actor Server {
        let tokenT: String
        private var heldT: [CheckedContinuation<Void, Never>] = []
        private var rejectionsReleased = 0
        private var rejectOnce: String?
        private(set) var bearers: [String?] = []

        init(tokenT: String) { self.tokenT = tokenT }

        func answer(_ request: URLRequest) async -> ScriptedHTTPReply {
            guard request.url?.path == "/book/me/streak" else {
                return ScriptedHTTPReply(status: 404, body: Data(#"{"error":{"code":"not_found","message":"x"}}"#.utf8))
            }
            let bearer = ScriptedStackURLProtocol.bearer(of: request)
            bearers.append(bearer)
            if bearer == tokenT {
                await withCheckedContinuation { continuation in
                    heldT.append(continuation)
                    if heldT.count == 3, rejectionsReleased == 0 { releaseNextRejection() }
                }
                return ScriptedHTTPReply(status: 401, body: DeployedAuthWire.unauthenticated)
            }
            if let token = rejectOnce, bearer == token {
                rejectOnce = nil
                return ScriptedHTTPReply(status: 401, body: DeployedAuthWire.unauthenticated)
            }
            // A replay arrived: its rejection's refresh is over, so the next
            // held request may now be rejected.
            releaseNextRejection()
            return ScriptedHTTPReply(status: 200, body: DeployedAuthWire.ok(bearer ?? "none"))
        }

        func rejectNext(bearing token: String) {
            rejectOnce = token
        }

        private func releaseNextRejection() {
            guard !heldT.isEmpty else { return }
            rejectionsReleased += 1
            heldT.removeFirst().resume()
        }
    }

    @Test("three requests that sent T and are rejected one after another cause exactly one Cognito refresh; replays carry T′; a 401 for T′ refreshes again")
    func staggeredRejectionsShareOneRefresh() async throws {
        let identity = try makeStackIdentity(subject)
        let tokenT = makeStackTokens(subject: subject, issuedAgo: 600, marker: "t")
        let tokenTPrime = makeStackTokens(subject: subject, issuedAgo: 300, marker: "t-prime")
        let tokenTDoublePrime = makeStackTokens(subject: subject, issuedAgo: 0, marker: "t-double-prime")
        let refresher = CountingStackRefresher(subject: subject, scripted: [tokenTPrime, tokenTDoublePrime])
        let store = InMemoryTokenStore(tokens: tokenT)
        let session = SessionManager(tokenStore: store, refresher: refresher, hermeticIdentity: identity)
        let server = Server(tokenT: tokenT.idToken)
        let host = makeStackHost()
        let urlSession = ScriptedStackURLProtocol.session(host: host) { await server.answer($0) }
        let scope = try await makeProductionSessionScope(
            session: session, identity: identity, host: host, urlSession: urlSession
        )
        let client = try #require(scope.graph?.apiClient)
        let endpoint = Endpoint(method: .get, path: "/book/me/streak")

        let replies = try await withThrowingTaskGroup(of: StackEcho.self) { group in
            for _ in 0..<3 {
                group.addTask { try await client.send(endpoint) }
            }
            var replies: [StackEcho] = []
            for try await reply in group { replies.append(reply) }
            return replies
        }

        #expect(replies.map(\.value) == Array(repeating: tokenTPrime.idToken, count: 3),
                "every replay carries T′")
        #expect(await refresher.callCount == 1, "staggered 401s for one token cost one Cognito refresh")
        #expect(await server.bearers.filter { $0 == tokenT.idToken }.count == 3, "all three first attempts sent T")
        #expect(try store.load() == tokenTPrime)

        await server.rejectNext(bearing: tokenTPrime.idToken)
        let afterTPrime: StackEcho = try await client.send(endpoint)

        #expect(afterTPrime.value == tokenTDoublePrime.idToken)
        #expect(await refresher.callCount == 2, "a request that sent T′ and got 401 refreshes")
    }
}
