@testable import AuthKit
import CoreKit
import Foundation
import Networking
import os
import Persistence
import SwiftUI
import Testing
@testable import AppFeature

// Shared by the W4-SESSION-NETWORK production-stack proofs (red-team N, J, K,
// D and G). Every request travels the stack `SessionScope` builds for a
// signed-in account (`SessionScope.swift:206-217`): `SessionManager` →
// `AccountBoundSessionTokenProvider` → `APIClient` (from the production
// `LiveAPIClientComposition`'s factory) → `SessionScopedAPIClient`. Only the
// URL transport is scripted.

// MARK: - Deployed error bodies

/// Bodies copied from the deployed route source, `~/cf-wt/backend-ref` @
/// ef6f6a7ee, `app/app/api/book/_lib/http.ts` (the `AuthError` catch in
/// `withBookApiErrors`; `bookErr` → `jsonErrorResponse`, `:141-153`):
///   :228-237  if (error.message === "VERIFIER_UNAVAILABLE") return bookErr(req, 503,
///             "verifier_unavailable", "Authentication is temporarily unavailable. Please retry.", undefined, requestId);
///   :270      return bookErr(req, 401, "unauthenticated", "Authentication is required.", undefined, requestId);
enum DeployedAuthWire {
    static let verifierUnavailable = envelope(
        code: "verifier_unavailable",
        message: "Authentication is temporarily unavailable. Please retry.",
        requestId: "req-503"
    )
    static let unauthenticated = envelope(
        code: "unauthenticated",
        message: "Authentication is required.",
        requestId: "req-401"
    )

    static func ok(_ value: String) -> Data {
        Data(#"{"value":"\#(value)"}"#.utf8)
    }

    private static func envelope(code: String, message: String, requestId: String) -> Data {
        Data(#"{"error":{"code":"\#(code)","message":"\#(message)","requestId":"\#(requestId)"}}"#.utf8)
    }
}

/// The 2xx body the scripted routes answer with.
struct StackEcho: Decodable, Sendable, Equatable {
    let value: String
}

// MARK: - Scripted transport

/// One scripted HTTP answer.
struct ScriptedHTTPReply: Sendable {
    let status: Int
    let body: Data
    var headers: [String: String] = [:]
}

/// A URL transport whose answers a test scripts per host, so parallel suites
/// never share a script. Each request's handler runs asynchronously and may
/// suspend, which lets a test hold a response until it chooses to release it.
final class ScriptedStackURLProtocol: URLProtocol, @unchecked Sendable {
    // `@unchecked`: the URL loading system creates and drives instances; the
    // only shared state is the handler table and each instance's task, both
    // behind their own locks.
    typealias Handler = @Sendable (URLRequest) async -> ScriptedHTTPReply

    private static let handlers = OSAllocatedUnfairLock(initialState: [String: Handler]())
    private let loadingTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)

    /// A fresh session whose every request for `host` is answered by `handler`.
    static func session(host: String, handler: @escaping Handler) -> URLSession {
        handlers.withLock { $0[host] = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScriptedStackURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = request
        guard let url = request.url,
              let host = url.host,
              let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let loader = UncheckedLoader(protocolInstance: self)
        let loading = Task {
            let reply = await handler(request)
            guard !Task.isCancelled else { return }
            var headers = reply.headers
            headers["Content-Type"] = "application/json"
            guard let response = HTTPURLResponse(
                url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers
            ) else { return }
            loader.deliver(response, body: reply.body)
        }
        loadingTask.withLock { $0 = loading }
    }

    override func stopLoading() {
        loadingTask.withLock { $0?.cancel() }
    }

    /// Carries this instance into the reply task. The loading system tolerates
    /// client callbacks from any thread; nothing else touches the instance.
    private struct UncheckedLoader: @unchecked Sendable {
        let protocolInstance: ScriptedStackURLProtocol

        func deliver(_ response: HTTPURLResponse, body: Data) {
            let client = protocolInstance.client
            client?.urlProtocol(protocolInstance, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(protocolInstance, didLoad: body)
            client?.urlProtocolDidFinishLoading(protocolInstance)
        }
    }

    /// The bearer token a request carried, or `nil`.
    static func bearer(of request: URLRequest) -> String? {
        guard let value = request.value(forHTTPHeaderField: "Authorization"),
              value.hasPrefix("Bearer ") else { return nil }
        return String(value.dropFirst("Bearer ".count))
    }
}

// MARK: - Tokens

/// An unsigned Cognito-shaped id token. `iat` and `exp` are seconds relative
/// to now; `marker` keeps otherwise-equal tokens distinct.
func makeStackIDToken(subject: String, issuedAgo: TimeInterval = 60, expiresIn: TimeInterval = 3_600, marker: String) -> String {
    func encoded(_ json: String) -> String {
        Data(json.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    let now = Date().timeIntervalSince1970
    let iat = Int(now - issuedAgo)
    let exp = Int(now + expiresIn)
    return encoded(#"{"alg":"none","typ":"JWT"}"#) + "."
        + encoded(#"{"sub":"\#(subject)","iat":\#(iat),"exp":\#(exp),"name":"Reader","marker":"\#(marker)"}"#)
        + ".unsigned"
}

func makeStackTokens(subject: String, issuedAgo: TimeInterval = 60, expiresIn: TimeInterval = 3_600, marker: String) -> StoredTokens {
    StoredTokens(
        idToken: makeStackIDToken(subject: subject, issuedAgo: issuedAgo, expiresIn: expiresIn, marker: marker),
        accessToken: "access-\(marker)",
        refreshToken: "refresh-\(subject)",
        expiresAt: Date().addingTimeInterval(expiresIn)
    )
}

func makeStackIdentity(_ subject: String) throws -> SessionIdentity {
    try #require(SessionIdentity(subject: subject, username: "reader", email: nil, source: .cognitoUserPool))
}

// MARK: - Refresher

/// A Cognito refresh stand-in that hands out the scripted bundles in order and
/// counts every call. Past the end of the script it keeps minting new tokens.
actor CountingStackRefresher: TokenRefreshing {
    private var scripted: [StoredTokens]
    private let subject: String
    private(set) var callCount = 0

    init(subject: String, scripted: [StoredTokens] = []) {
        self.subject = subject
        self.scripted = scripted
    }

    func performRefresh() async throws -> StoredTokens {
        callCount += 1
        if !scripted.isEmpty { return scripted.removeFirst() }
        return makeStackTokens(subject: subject, issuedAgo: 0, marker: "minted-\(callCount)")
    }
}

// MARK: - Scripted Cognito client (for restoration from local evidence)

/// The AuthKit seam around Amplify, scripted for an offline device: every
/// session fetch (restore or refresh) fails with a transport `URLError`, and
/// `currentUser()` answers from the local store when `localUser` is set.
actor OfflineCognitoSessionClient: CognitoSessionClient {
    private let localUser: CognitoUserSnapshot?
    private var suspendFetchesFromCall: Int?
    private var heldFetches: [CheckedContinuation<CognitoSessionSnapshot, Error>] = []
    private(set) var fetchCallCount = 0
    private(set) var signOutCallCount = 0

    init(localUser: CognitoUserSnapshot?) {
        self.localUser = localUser
    }

    /// From fetch number `call` (1-based) on, fetches suspend until released.
    func suspendFetches(fromCall call: Int) {
        suspendFetchesFromCall = call
    }

    /// Fails every held fetch offline, so no task outlives the test.
    func releaseHeldFetches() {
        let held = heldFetches
        heldFetches.removeAll()
        held.forEach { $0.resume(throwing: URLError(.notConnectedToInternet)) }
    }

    func signIn(username: String, password: String) async throws -> CognitoSignInOutcome {
        throw URLError(.notConnectedToInternet)
    }

    func fetchSession(forceRefresh: Bool) async throws -> CognitoSessionSnapshot {
        fetchCallCount += 1
        if let from = suspendFetchesFromCall, fetchCallCount >= from {
            return try await withCheckedThrowingContinuation { heldFetches.append($0) }
        }
        throw URLError(.notConnectedToInternet)
    }

    func currentUser() async throws -> CognitoUserSnapshot {
        guard let localUser else { throw URLError(.notConnectedToInternet) }
        return localUser
    }

    func signOut() async -> CognitoSignOutOutcome {
        signOutCallCount += 1
        return .signedOutLocally
    }
}

// MARK: - The production-composed stack

/// A configuration whose API host is unique to one test, so its transport
/// script cannot answer another suite's requests.
func makeStackConfig(host: String) -> ValidatedAppConfig {
    let config = AppConfig(
        apiBaseURL: "https://\(host)",
        cognitoRegion: "us-east-1",
        cognitoUserPoolID: "us-east-1_ChapterFlowTests",
        cognitoClientID: "chapterflowtestsclient12345",
        cognitoDomain: "auth.chapterflow.test"
    )
    guard case let .valid(validated) = config.validate() else {
        preconditionFailure("stack test configuration must validate")
    }
    return validated
}

func makeStackHost() -> String {
    "stack-\(UUID().uuidString.lowercased()).chapterflow.test"
}

/// The real account graph for `identity`, built by the production
/// `DefaultSessionScopeFactory` over the production `LiveAPIClientComposition`.
@MainActor
func makeProductionSessionScope(
    session: SessionManager,
    identity: SessionIdentity,
    host: String,
    urlSession: URLSession
) async throws -> SessionScope {
    let config = makeStackConfig(host: host)
    let composition = LiveAPIClientComposition(
        config: config.value,
        tokenProvider: session,
        session: urlSession,
        reporter: NoopCrashReporter(),
        initialSessionState: .signedIn
    )
    let factory = DefaultSessionScopeFactory(
        config: config,
        apiClientFactory: composition.clientFactory,
        session: session,
        persistenceLoader: InMemoryAccountPersistenceLoader(
            root: FileManager.default.temporaryDirectory.appending(path: "cf-stack-\(UUID().uuidString)")
        ),
        reachability: ReachabilityService(),
        backgroundBroker: SessionBackgroundWorkBroker()
    )
    return try await factory.make(context: AccountContext(identity: identity, config: config))
}

/// Polls `condition` for up to five seconds of real time.
@MainActor
func stackEventually(_ condition: @MainActor () -> Bool) async -> Bool {
    for _ in 0..<1_000 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

// MARK: - What a container draws

/// The view types `view`'s `body` actually produces for its current state,
/// found by reflecting the evaluated body (through `Group`, `ModifiedContent`
/// and the `_ConditionalContent` branch a `switch` takes). A test can then pin
/// what a container DRAWS, not only what its resolver returns: a body that
/// resolves `.offline` and then draws `EmptyView()` fails it.
@MainActor
func drawnViewTypeNames(_ view: some View) -> [String] {
    var names: [String] = []
    collectTypeNames(view.body, into: &names, depth: 0)
    return names
}

private func collectTypeNames(_ value: Any, into names: inout [String], depth: Int) {
    names.append(String(describing: type(of: value)))
    guard depth < 32 else { return }
    for child in Mirror(reflecting: value).children {
        collectTypeNames(child.value, into: &names, depth: depth + 1)
    }
}

/// Whether `names` holds a value of exactly `type` (generic arguments ignored).
func drawn(_ names: [String], _ type: Any.Type) -> Bool {
    let base = String(describing: type).split(separator: "<").first.map(String.init) ?? ""
    return names.contains { $0 == base || $0.hasPrefix(base + "<") }
}
