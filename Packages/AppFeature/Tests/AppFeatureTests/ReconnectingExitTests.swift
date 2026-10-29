@testable import AuthKit
import CoreKit
import Foundation
import Networking
import os
import Persistence
import Testing
@testable import AppFeature

/// RECONNECT (CR2-networking-auth-core-08) and RECONNECT-DUP
/// (CR2-unaudited-surfaces-and-residual-contract-11), red-team N, on the
/// production-composed stack (W4-SESSION-NETWORK Invariant 18).
///
/// A verifier outage (deployed 503 `verifier_unavailable`) moves account A to
/// `.reconnecting`. Before this package nothing in production called the exit
/// (`markReconnected()` had only its declaration), so the pill stayed until a
/// token refresh happened to succeed. The next 2xx to an auth-required request
/// made with A's token now returns A to `.signedIn(A)` with no refresh. The
/// signal travels `APIClient` → `AccountBoundSessionTokenProvider` →
/// `SessionManager`; a provider that left it to the protocol's no-op default
/// would keep A reconnecting.
@Suite("Reconnecting exit — production stack")
@MainActor
struct ReconnectingExitTests {
    private let subjectA = "reconnect-a"
    private let subjectB = "reconnect-b"

    /// Authenticated GETs to `/outage` answer 503 `verifier_unavailable`;
    /// every other path answers 200. `/held` waits until released.
    private actor Server {
        private(set) var requests: [(path: String, bearer: String?)] = []
        private var heldRelease: CheckedContinuation<Void, Never>?
        private var heldArrived: [CheckedContinuation<Void, Never>] = []
        private var heldIsWaiting = false

        func answer(_ request: URLRequest) async -> ScriptedHTTPReply {
            let path = request.url?.path ?? ""
            requests.append((path, ScriptedStackURLProtocol.bearer(of: request)))
            switch path {
            case "/outage":
                return ScriptedHTTPReply(status: 503, body: DeployedAuthWire.verifierUnavailable)
            case "/held":
                heldIsWaiting = true
                heldArrived.forEach { $0.resume() }
                heldArrived.removeAll()
                await withCheckedContinuation { heldRelease = $0 }
                return ScriptedHTTPReply(status: 200, body: DeployedAuthWire.ok("late-a"))
            default:
                return ScriptedHTTPReply(status: 200, body: DeployedAuthWire.ok("ok"))
            }
        }

        func waitUntilHeld() async {
            guard !heldIsWaiting else { return }
            await withCheckedContinuation { heldArrived.append($0) }
        }

        func releaseHeld() {
            heldRelease?.resume()
            heldRelease = nil
        }

        func count(path: String) -> Int {
            requests.filter { $0.path == path }.count
        }

        func lastBearer(path: String) -> String?? {
            requests.last { $0.path == path }.map(\.bearer)
        }
    }

    private struct Stack {
        let session: SessionManager
        let identityA: SessionIdentity
        let refresher: CountingStackRefresher
        let server: Server
        let client: any APIClientProtocol
        let tokensA: StoredTokens
    }

    private func makeStack() async throws -> Stack {
        let identityA = try makeStackIdentity(subjectA)
        let tokensA = makeStackTokens(subject: subjectA, marker: "a")
        let refresher = CountingStackRefresher(subject: subjectA)
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: tokensA),
            refresher: refresher,
            hermeticIdentity: identityA
        )
        let server = Server()
        let host = makeStackHost()
        let urlSession = ScriptedStackURLProtocol.session(host: host) { await server.answer($0) }
        let scope = try await makeProductionSessionScope(
            session: session, identity: identityA, host: host, urlSession: urlSession
        )
        let client = try #require(scope.graph?.apiClient)
        return Stack(session: session, identityA: identityA, refresher: refresher,
                     server: server, client: client, tokensA: tokensA)
    }

    /// Serves 503 `verifier_unavailable` (the GET's bounded retries included)
    /// until the session reports `.reconnecting`.
    private func driveIntoReconnecting(_ stack: Stack) async throws {
        await #expect(throws: AppError.self) {
            let _: StackEcho = try await stack.client.send(Endpoint(method: .get, path: "/outage"))
        }
        try #require(stack.session.authState == .reconnecting)
        #expect(await stack.server.count(path: "/outage") >= 1)
    }

    @Test("an authenticated 200 made with A's token returns A from reconnecting to signedIn(A) with no refresh")
    func authenticatedSuccessExitsReconnecting() async throws {
        let stack = try await makeStack()
        try await driveIntoReconnecting(stack)

        let echo: StackEcho = try await stack.client.send(Endpoint(method: .get, path: "/book/me/streak"))

        #expect(echo.value == "ok")
        #expect(stack.session.authState == .signedIn(stack.identityA))
        #expect(stack.session.currentIdentity == stack.identityA, "the same identity, not a new one")
        #expect(await stack.refresher.callCount == 0, "recovery did not wait for a token refresh")
        let bearer = await stack.server.lastBearer(path: "/book/me/streak")
        #expect(bearer == .some(stack.tokensA.idToken), "the success was earned by A's own token")
    }

    @Test("an authenticated write's 2xx exits reconnecting the same way")
    func authenticatedWriteSuccessExitsReconnecting() async throws {
        let stack = try await makeStack()
        try await driveIntoReconnecting(stack)

        let _: StackEcho = try await stack.client.send(
            Endpoint(method: .post, path: "/book/me/progress", httpBody: Data("{}".utf8))
        )

        #expect(stack.session.authState == .signedIn(stack.identityA))
        #expect(await stack.refresher.callCount == 0)
    }

    @Test("a 200 to a public (requiresAuth == false) request does not clear reconnecting")
    func publicSuccessDoesNotExitReconnecting() async throws {
        let stack = try await makeStack()
        try await driveIntoReconnecting(stack)

        let _: StackEcho = try await stack.client.send(
            Endpoint(method: .get, path: "/book/books", requiresAuth: false)
        )

        #expect(stack.session.authState == .reconnecting)
        let bearer = await stack.server.lastBearer(path: "/book/books")
        #expect(bearer == .some(nil), "a public request carried no token, so it proves nothing about A's")
    }

    @Test("a late 200 for A that lands after the session moved to B never changes B's state")
    func lateSuccessForAccountADoesNotChangeB() async throws {
        let stack = try await makeStack()
        let request = Task { () -> Result<StackEcho, any Error> in
            do {
                let echo: StackEcho = try await stack.client.send(Endpoint(method: .get, path: "/held"))
                return .success(echo)
            } catch {
                return .failure(error)
            }
        }
        await stack.server.waitUntilHeld()

        let identityB = try makeStackIdentity(subjectB)
        try stack.session.establishHermeticSession(
            identity: identityB,
            tokens: makeStackTokens(subject: subjectB, marker: "b")
        )
        await stack.session.reportSessionError(.verifierUnavailable, forAccountID: subjectB)
        try #require(stack.session.authState == .reconnecting)

        await stack.server.releaseHeld()
        let outcome = await request.value

        #expect(stack.session.authState == .reconnecting, "A's late success must not vouch for B")
        #expect(stack.session.currentIdentity == identityB)
        guard case .failure(let error) = outcome, case .unauthenticated? = error as? AppError else {
            Issue.record("A's late response must be refused after the switch to B, got \(outcome)")
            return
        }
    }
}
