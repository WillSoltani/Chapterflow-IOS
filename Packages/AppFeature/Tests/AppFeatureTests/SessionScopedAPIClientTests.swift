import AuthKit
import CoreKit
import Foundation
import Networking
import Persistence
import Testing
@testable import AppFeature

@Suite("Session-scoped API client")
@MainActor
struct SessionScopedAPIClientTests {
    @Test("signed-out state cannot start account work")
    func signedOutCannotStartWork() async throws {
        let session = SessionManager(tokenStore: InMemoryTokenStore())
        let client = SessionScopedAPIClient(
            base: MockAPIClient(),
            context: try makeContext(subject: "account-a"),
            session: session,
            permit: SessionWorkPermit()
        )

        let error = await #expect(throws: AppError.self) {
            let _: TestResponse = try await client.send(testEndpoint)
        }
        guard let error else { return }
        guard case .unauthenticated = error else {
            Issue.record("Expected a closed unauthenticated boundary")
            return
        }
    }

    @Test("active matching account accepts a response")
    func activeAccountAcceptsResponse() async throws {
        let (session, context) = try makeSignedInSession(subject: "account-a")
        let base = MockAPIClient()
        try await base.setStub(TestResponse(value: "accepted"), for: testEndpoint.path)
        let client = SessionScopedAPIClient(
            base: base,
            context: context,
            session: session,
            permit: SessionWorkPermit()
        )

        let response: TestResponse = try await client.send(testEndpoint)
        #expect(response.value == "accepted")
    }

    @Test("late A completion is rejected after its scope is invalidated")
    func lateCompletionCannotEnterNextSession() async throws {
        let (session, context) = try makeSignedInSession(subject: "account-a")
        let base = BlockingAPIClient(response: TestResponse(value: "late-a"))
        let permit = SessionWorkPermit()
        let client = SessionScopedAPIClient(
            base: base,
            context: context,
            session: session,
            permit: permit
        )
        let request = Task<TestResponse, Error> {
            try await client.send(testEndpoint)
        }
        await base.waitUntilStarted()

        permit.invalidate()
        await base.release()

        await #expect(throws: CancellationError.self) {
            _ = try await request.value
        }
    }

    @Test("work started before quiesce stays stale after resume")
    func resumedScopeRejectsPreQuiesceCompletion() async throws {
        let (session, context) = try makeSignedInSession(subject: "account-a")
        let base = BlockingAPIClient(response: TestResponse(value: "stale"))
        let permit = SessionWorkPermit()
        let client = SessionScopedAPIClient(
            base: base,
            context: context,
            session: session,
            permit: permit
        )
        let request = Task<TestResponse, Error> {
            try await client.send(testEndpoint)
        }
        await base.waitUntilStarted()

        permit.quiesce()
        permit.resume()
        await base.release()

        await #expect(throws: CancellationError.self) {
            _ = try await request.value
        }
    }

    @Test("quiesce during final account check rejects completion")
    func quiesceDuringFinalAccountCheck() async throws {
        let (session, context) = try makeSignedInSession(subject: "account-a")
        let base = MockAPIClient()
        try await base.setStub(TestResponse(value: "must-not-publish"), for: testEndpoint.path)
        let permit = SessionWorkPermit()
        let gate = BlockingSecondAccountCheck()
        let client = SessionScopedAPIClient(
            base: base,
            context: context,
            session: session,
            permit: permit,
            accountCheckHook: { await gate.check() }
        )
        let request = Task<TestResponse, Error> {
            try await client.send(testEndpoint)
        }

        await gate.waitUntilBlocked()
        permit.quiesce()
        await gate.release()

        await #expect(throws: CancellationError.self) {
            _ = try await request.value
        }
    }

    @Test("A mutation cannot acquire B token after wrapper authorization")
    func mutationCannotCrossTokenAcquisitionBoundary() async throws {
        let identityA = try makeIdentity(subject: "account-a")
        let identityB = try makeIdentity(subject: "account-b")
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: makeTokens(subject: identityA.subject)),
            refresher: StubTokenRefresher(),
            hermeticIdentity: identityA
        )
        let context = try makeContext(identity: identityA)
        let permit = SessionWorkPermit()
        let boundTokenProvider = AccountBoundSessionTokenProvider(
            context: context,
            session: session,
            permit: permit
        )
        let base = DelayedTokenAcquiringAPIClient(
            tokenProvider: boundTokenProvider,
            response: TestResponse(value: "must-not-send")
        )
        let client = SessionScopedAPIClient(
            base: base,
            context: context,
            session: session,
            permit: permit
        )
        let request = Task<TestResponse, Error> {
            try await client.send(Endpoint(method: .post, path: "/account-mutation"))
        }
        await base.waitUntilTokenAcquisitionCanBegin()

        try session.establishHermeticSession(
            identity: identityB,
            tokens: makeTokens(subject: identityB.subject)
        )
        await base.releaseTokenAcquisition()

        let error = await #expect(throws: AppError.self) {
            _ = try await request.value
        }
        guard let error else { return }
        guard case .unauthenticated = error else {
            Issue.record("Expected the account-bound provider to fail closed")
            return
        }
        #expect(await base.didSendRequest == false)
    }

    // MARK: - Event streams (W2-AI-ASK red-team D)

    @Test("stream forwards to base for the active account and is refused or stopped after an account switch: forwards")
    func streamForwardsToBaseForActiveAccount() async throws {
        let (session, context) = try makeSignedInSession(subject: "account-a")
        let base = MockAPIClient()
        let events = [
            ServerSentEvent(data: #"{"type":"token","text":"In Chapter 3, "}"#),
            ServerSentEvent(data: #"{"type":"done"}"#),
        ]
        await base.setStreamStub(events, for: streamEndpoint.path)
        let client = SessionScopedAPIClient(base: base, context: context, session: session, permit: SessionWorkPermit())

        var received: [ServerSentEvent] = []
        for try await event in client.streamEvents(streamEndpoint) { received.append(event) }

        #expect(received == events, "the production wrapper streams through its base, not the protocol default")
        #expect(await base.streamedPaths == [streamEndpoint.path])
    }

    @Test("stream forwards to base for the active account and is refused or stopped after an account switch: refused before the request")
    func streamIsRefusedBeforeTheRequestForAnotherAccount() async throws {
        let (session, _) = try makeSignedInSession(subject: "account-b")
        let base = MockAPIClient()
        await base.setStreamStub([ServerSentEvent(data: #"{"type":"done"}"#)], for: streamEndpoint.path)
        let client = SessionScopedAPIClient(
            base: base,
            context: try makeContext(subject: "account-a"),
            session: session,
            permit: SessionWorkPermit()
        )

        let received = StreamedEventLog()
        let stream = client.streamEvents(streamEndpoint)
        let error = await #expect(throws: AppError.self) {
            for try await event in stream { received.append(event) }
        }
        guard case .unauthenticated? = error else {
            Issue.record("Expected the stream to be refused for account A while B is signed in")
            return
        }
        #expect(received.isEmpty)
        #expect(await base.streamedPaths.isEmpty, "no request leaves for the wrong account")
    }

    @Test("stream forwards to base for the active account and is refused or stopped after an account switch: stopped mid-stream")
    func streamStopsAfterAnAccountSwitch() async throws {
        let identityA = try makeIdentity(subject: "account-a")
        let identityB = try makeIdentity(subject: "account-b")
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: makeTokens(subject: identityA.subject)),
            refresher: StubTokenRefresher(),
            hermeticIdentity: identityA
        )
        let base = ScriptedStreamClient()
        let client = SessionScopedAPIClient(
            base: base,
            context: try makeContext(identity: identityA),
            session: session,
            permit: SessionWorkPermit()
        )
        let received = StreamedEventLog()
        let stream = client.streamEvents(streamEndpoint)
        let consumer = Task { () -> (any Error)? in
            do {
                for try await event in stream { received.append(event) }
                return nil
            } catch {
                return error
            }
        }
        #expect(try await eventually { base.isStarted })

        base.yield(ServerSentEvent(data: #"{"type":"token","text":"for A"}"#))
        #expect(try await eventually { received.count == 1 })

        try session.establishHermeticSession(identity: identityB, tokens: makeTokens(subject: identityB.subject))
        base.yield(ServerSentEvent(data: #"{"type":"token","text":"late for A"}"#))
        base.yield(ServerSentEvent(data: #"{"type":"done"}"#))
        let error = await consumer.value

        #expect(received.count == 1, "no event for account A is delivered after the switch to B")
        guard case .unauthenticated? = error as? AppError else {
            Issue.record("Expected the stream to end unauthenticated, got \(String(describing: error))")
            return
        }
        #expect(try await eventually { base.isTerminated }, "the base stream (its URL task) is cancelled")
    }

    @Test("stream forwards to base for the active account and is refused or stopped after an account switch: scope invalidated mid-stream")
    func streamStopsWhenTheScopeIsInvalidated() async throws {
        let (session, context) = try makeSignedInSession(subject: "account-a")
        let base = ScriptedStreamClient()
        let permit = SessionWorkPermit()
        let client = SessionScopedAPIClient(base: base, context: context, session: session, permit: permit)
        let received = StreamedEventLog()
        let stream = client.streamEvents(streamEndpoint)
        let consumer = Task { () -> (any Error)? in
            do {
                for try await event in stream { received.append(event) }
                return nil
            } catch {
                return error
            }
        }
        #expect(try await eventually { base.isStarted })

        permit.invalidate()
        base.yield(ServerSentEvent(data: #"{"type":"token","text":"after sign-out"}"#))
        base.finish()
        let error = await consumer.value

        #expect(received.isEmpty)
        #expect(error is CancellationError)
        #expect(try await eventually { base.isTerminated })
    }

    // MARK: - Token-bound refresh and the success signal (W4-SESSION-NETWORK)

    @Test("the account-bound provider forwards the token-bound refresh: a rejected token the mirror already replaced costs no refresh, and another account's is refused")
    func providerForwardsTokenBoundRefresh() async throws {
        let identity = try makeIdentity(subject: "account-a")
        let newer = makeStackTokens(subject: "account-a", issuedAgo: 60, marker: "newer")
        let refresher = CountingStackRefresher(subject: "account-a")
        let session = SessionManager(tokenStore: InMemoryTokenStore(tokens: newer), refresher: refresher, hermeticIdentity: identity)
        let provider: any TokenProviding = AccountBoundSessionTokenProvider(
            context: try makeContext(identity: identity), session: session, permit: SessionWorkPermit()
        )
        let otherAccount: any TokenProviding = AccountBoundSessionTokenProvider(
            context: try makeContext(subject: "account-b"), session: session, permit: SessionWorkPermit()
        )

        let replay = try await provider.refresh(replacing: makeStackIDToken(subject: "account-a", issuedAgo: 600, marker: "old"))
        await #expect(throws: AppError.self) {
            _ = try await otherAccount.refresh(replacing: makeStackIDToken(subject: "account-b", marker: "b"))
        }

        #expect(replay == newer.idToken)
        #expect(await refresher.callCount == 0, "the provider fell through to the unbound protocol default")
    }

    @Test("the account-bound provider forwards the authenticated-success signal for its own live scope only")
    func providerForwardsSuccessSignalForItsAccount() async throws {
        let identity = try makeIdentity(subject: "account-a")
        let tokens = makeStackTokens(subject: "account-a", marker: "a")
        let session = SessionManager(tokenStore: InMemoryTokenStore(tokens: tokens), hermeticIdentity: identity)
        let deadPermit = SessionWorkPermit()
        let stale: any TokenProviding = AccountBoundSessionTokenProvider(
            context: try makeContext(identity: identity), session: session, permit: deadPermit
        )
        let live: any TokenProviding = AccountBoundSessionTokenProvider(
            context: try makeContext(identity: identity), session: session, permit: SessionWorkPermit()
        )
        await session.reportSessionError(.verifierUnavailable, forAccountID: "account-a")
        try #require(session.authState == .reconnecting)

        await live.authenticatedRequestSucceeded(with: makeStackIDToken(subject: "account-b", marker: "b"))
        #expect(session.authState == .reconnecting, "another account's token vouches for nothing")
        deadPermit.invalidate()
        await stale.authenticatedRequestSucceeded(with: tokens.idToken)
        #expect(session.authState == .reconnecting, "an invalidated scope's late success changes nothing")

        await live.authenticatedRequestSucceeded(with: tokens.idToken)
        #expect(session.authState == .signedIn(identity), "the provider fell through to the no-op protocol default")
    }

    private var streamEndpoint: Endpoint {
        Endpoint(method: .post, path: "/book/books/b-atomic-habits/ask", requiresAuth: true)
    }

    /// Polls `condition` for up to five seconds of real time.
    private func eventually(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<1_000 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    private var testEndpoint: Endpoint {
        Endpoint(method: .get, path: "/account-test", requiresAuth: true)
    }

    private func makeSignedInSession(
        subject: String
    ) throws -> (SessionManager, AccountContext) {
        let identity = try #require(SessionIdentity(
            subject: subject,
            username: nil,
            email: nil,
            source: .cognitoUserPool
        ))
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(),
            refresher: StubTokenRefresher(),
            hermeticIdentity: identity
        )
        return (session, try makeContext(identity: identity))
    }

    private func makeContext(subject: String) throws -> AccountContext {
        let identity = try makeIdentity(subject: subject)
        return try makeContext(identity: identity)
    }

    private func makeIdentity(subject: String) throws -> SessionIdentity {
        try #require(SessionIdentity(
            subject: subject,
            username: nil,
            email: nil,
            source: .cognitoUserPool
        ))
    }

    private func makeTokens(subject: String) -> StoredTokens {
        let payload = Data(
            "{\"sub\":\"\(subject)\",\"exp\":9999999999}".utf8
        )
        .base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
        return StoredTokens(
            idToken: "eyJhbGciOiJub25lIn0.\(payload).signature",
            accessToken: "access-\(subject)",
            refreshToken: "refresh-\(subject)",
            expiresAt: Date().addingTimeInterval(3_600)
        )
    }

    private func makeContext(identity: SessionIdentity) throws -> AccountContext {
        let config = AppConfig(
            apiBaseURL: "https://api.chapterflow.test",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_ChapterFlowTests",
            cognitoClientID: "chapterflowtestsclient12345",
            cognitoDomain: "auth.chapterflow.test"
        )
        guard case let .valid(validated) = config.validate() else {
            throw TestSetupError.invalidConfiguration
        }
        return AccountContext(identity: identity, config: validated)
    }

    private enum TestSetupError: Error {
        case invalidConfiguration
    }
}

private actor BlockingSecondAccountCheck {
    private var callCount = 0
    private var isBlocked = false
    private var blockedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func check() async {
        callCount += 1
        guard callCount == 2 else { return }
        isBlocked = true
        let waiters = blockedWaiters
        blockedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            releaseWaiter = continuation
        }
    }

    func waitUntilBlocked() async {
        guard !isBlocked else { return }
        await withCheckedContinuation { continuation in
            blockedWaiters.append(continuation)
        }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private struct TestResponse: Codable, Sendable, Equatable {
    let value: String
}

private actor BlockingAPIClient: APIClientProtocol {
    private let data: Data
    private var didStart = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    init<Response: Encodable & Sendable>(response: Response) {
        data = try! JSONCoding.encoder.encode(response)
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        _ = endpoint
        didStart = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !isReleased {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        return try JSONCoding.decoder.decode(T.self, from: data)
    }

    func waitUntilStarted() async {
        guard !didStart else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func release() {
        isReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor DelayedTokenAcquiringAPIClient: APIClientProtocol {
    private let tokenProvider: any TokenProviding
    private let data: Data
    private var didReachTokenBoundary = false
    private var tokenBoundaryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false
    private(set) var didSendRequest = false

    init<Response: Encodable & Sendable>(
        tokenProvider: any TokenProviding,
        response: Response
    ) {
        self.tokenProvider = tokenProvider
        data = try! JSONCoding.encoder.encode(response)
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        _ = endpoint
        didReachTokenBoundary = true
        let waiters = tokenBoundaryWaiters
        tokenBoundaryWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !isReleased {
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }
        _ = try await tokenProvider.validToken()
        didSendRequest = true
        return try JSONCoding.decoder.decode(T.self, from: data)
    }

    func waitUntilTokenAcquisitionCanBegin() async {
        guard !didReachTokenBoundary else { return }
        await withCheckedContinuation { continuation in
            tokenBoundaryWaiters.append(continuation)
        }
    }

    func releaseTokenAcquisition() {
        isReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

/// A base client whose stream the test drives event by event.
private final class ScriptedStreamClient: APIClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<ServerSentEvent, any Error>.Continuation?
    private var terminated = false

    var isStarted: Bool { lock.withLock { continuation != nil } }
    var isTerminated: Bool { lock.withLock { terminated } }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        throw AppError.notFound
    }

    func streamEvents(_ endpoint: Endpoint) -> AsyncThrowingStream<ServerSentEvent, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: ServerSentEvent.self)
        continuation.onTermination = { [self] _ in lock.withLock { terminated = true } }
        lock.withLock { self.continuation = continuation }
        return stream
    }

    func yield(_ event: ServerSentEvent) {
        _ = lock.withLock { continuation }?.yield(event)
    }

    func finish() {
        lock.withLock { continuation }?.finish()
    }
}

/// Events a consumer task received, readable from the test.
private final class StreamedEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ServerSentEvent] = []

    var count: Int { lock.withLock { events.count } }
    var isEmpty: Bool { lock.withLock { events.isEmpty } }

    func append(_ event: ServerSentEvent) {
        lock.withLock { events.append(event) }
    }
}
