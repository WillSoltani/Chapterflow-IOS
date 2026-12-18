import CoreKit
import Foundation
import Testing
@testable import Networking

// W4-SESSION-NETWORK red-team H (WRITE401), K client half (STAGGER), the
// authenticated-success signal (RECONNECT) and token-acquisition classification
// (DEGRADED).
//
// Fixtures are copied from the deployed route source, `~/cf-wt/backend-ref`
// @ ef6f6a7ee, `app/app/api/book/_lib/http.ts:260-270` (the `AuthError` catch in
// `withBookApiErrors`):
//   :260-269  if (error.message === "INVALID_TOKEN") return bookErr(req, 401,
//             "invalid_token", "Your session is no longer valid. Please sign in again.", undefined, requestId);
//   :270      return bookErr(req, 401, "unauthenticated", "Authentication is required.", undefined, requestId);
private enum DeployedUnauthorized {
    static let messages = [
        "invalid_token": "Your session is no longer valid. Please sign in again.",
        "unauthenticated": "Authentication is required.",
    ]

    static func body(code: String) -> Data {
        TestFactory.errorEnvelope(code: code, message: messages[code] ?? "", requestId: "req-401")
    }
}

private let okBody = Data(#"{"books":["kept"]}"#.utf8)

private func bodyBytes(of request: URLRequest) -> Data? {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while stream.hasBytesAvailable {
        let read = stream.read(&buffer, maxLength: buffer.count)
        guard read > 0 else { break }
        data.append(buffer, count: read)
    }
    return data
}

private func headersWithoutAuthorization(_ request: URLRequest) -> [String: String] {
    (request.allHTTPHeaderFields ?? [:]).filter { $0.key.lowercased() != "authorization" }
}

private func keyedWrite(_ method: HTTPMethod) throws -> Endpoint {
    var endpoint = try Endpoint(method: method, path: "/me/notebook", body: ["text": "a kept note"], requiresAuth: true)
    endpoint.idempotencyKey = "mutation-7f3c"
    return endpoint
}

extension NetworkingTests {
    @Test(
        "a write meeting a curable 401 refreshes once and replays once with the new bearer and the same Idempotency-Key",
        arguments: [HTTPMethod.post, .patch, .put, .delete],
        ["unauthenticated", "invalid_token"]
    )
    func writeRefreshesAndReplaysOnce(method: HTTPMethod, code: String) async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            index == 0
                ? .init(statusCode: 401, body: DeployedUnauthorized.body(code: code))
                : .init(statusCode: 200, body: okBody)
        }
        let (client, provider) = TestFactory.client(token: "stale")

        let response: BooksResponse = try await client.send(try keyedWrite(method))

        #expect(response.books == ["kept"])
        #expect(StubURLProtocol.requestCount == 2)
        #expect(await provider.currentRefreshCount() == 1)
        #expect(await provider.currentRejectedTokens() == ["stale"])
        let first = try #require(StubURLProtocol.recordedRequests.first)
        let replay = try #require(StubURLProtocol.recordedRequests.last)
        #expect(first.value(forHTTPHeaderField: "Authorization") == "Bearer stale")
        #expect(replay.value(forHTTPHeaderField: "Authorization") == "Bearer refreshed-token")
        #expect(replay.value(forHTTPHeaderField: "Idempotency-Key") == "mutation-7f3c")
        #expect(first.value(forHTTPHeaderField: "Idempotency-Key") == "mutation-7f3c")
        // Otherwise byte-identical: method, URL, every other header, body bytes.
        #expect(replay.httpMethod == method.rawValue)
        #expect(replay.httpMethod == first.httpMethod)
        #expect(replay.url == first.url)
        #expect(headersWithoutAuthorization(replay) == headersWithoutAuthorization(first))
        #expect(bodyBytes(of: replay) == bodyBytes(of: first))
        #expect(bodyBytes(of: replay) == (try JSONCoding.encoder.encode(["text": "a kept note"])))
    }

    @Test(
        "a write whose replay meets a second 401 throws the auth failure with no third request",
        arguments: [HTTPMethod.post, .patch, .put, .delete],
        ["unauthenticated", "invalid_token"]
    )
    func writePersistentUnauthorizedStopsAtOneReplay(method: HTTPMethod, code: String) async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 401, body: DeployedUnauthorized.body(code: code)) }
        let (client, provider) = TestFactory.client(token: "stale")

        do {
            let _: BooksResponse = try await client.send(try keyedWrite(method))
            Issue.record("expected .unauthenticated")
        } catch let error as AppError {
            #expect(error == .unauthenticated)
        }

        #expect(StubURLProtocol.requestCount == 2)
        #expect(await provider.currentRefreshCount() == 1)
        #expect(await provider.currentStepUpCount() == 0)
    }

    @Test("a write's 401 with a code no refresh can cure is never replayed")
    func writeUnknownUnauthorizedCodeDoesNotReplay() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 401, body: TestFactory.errorEnvelope(code: "session_revoked"))
        }
        let (client, provider) = TestFactory.client(token: "stale")

        do {
            let _: BooksResponse = try await client.send(try keyedWrite(.post))
            Issue.record("expected .unauthenticated")
        } catch let error as AppError {
            #expect(error == .unauthenticated)
        }

        #expect(StubURLProtocol.requestCount == 1)
        #expect(await provider.currentRefreshCount() == 0)
    }

    @Test("a public write's 401 neither refreshes nor replays")
    func publicWriteDoesNotRefresh() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 401, body: DeployedUnauthorized.body(code: "unauthenticated"))
        }
        let (client, provider) = TestFactory.client(token: "stale")

        do {
            let _: BooksResponse = try await client.send(Endpoint(method: .post, path: "/public", requiresAuth: false))
            Issue.record("expected .unauthenticated")
        } catch let error as AppError {
            #expect(error == .unauthenticated)
        }

        #expect(StubURLProtocol.requestCount == 1)
        #expect(await provider.currentRefreshCount() == 0)
    }

    // MARK: - K, client half (STAGGER)

    @Test("staggered 401s for one token pass that token to the refresh, so only the first refreshes")
    func staggeredUnauthorizedCarriesTheSentToken() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            let request = StubURLProtocol.recordedRequests[index]
            return request.value(forHTTPHeaderField: "Authorization") == "Bearer token-T"
                ? .init(statusCode: 401, body: DeployedUnauthorized.body(code: "invalid_token"))
                : .init(statusCode: 200, body: okBody)
        }
        // Three requests acquired T before the first refresh replaced it with T'.
        let provider = FakeTokenProvider(
            token: "token-T",
            refreshedToken: "token-T-prime",
            scriptedTokens: ["token-T", "token-T-prime", "token-T", "token-T-prime", "token-T"],
            skipsRefreshForReplacedToken: true
        )
        let client = APIClient(
            baseURL: URL(string: "https://api.chapterflow.test")!,
            tokenProvider: provider,
            session: TestFactory.session(),
            retryBaseDelay: .zero,
            clock: FakeClock()
        )

        for method in [HTTPMethod.post, .get, .delete] {
            let _: BooksResponse = try await client.send(Endpoint(method: method, path: "/me/staggered", requiresAuth: true))
        }

        #expect(await provider.currentRejectedTokens() == ["token-T", "token-T", "token-T"])
        #expect(await provider.currentRefreshCount() == 1)
        let bearers = StubURLProtocol.recordedRequests.map { $0.value(forHTTPHeaderField: "Authorization") }
        #expect(bearers == [
            "Bearer token-T", "Bearer token-T-prime",
            "Bearer token-T", "Bearer token-T-prime",
            "Bearer token-T", "Bearer token-T-prime",
        ])
    }

    @Test("a 401 for the newest token does refresh again")
    func unauthorizedForTheNewestTokenRefreshes() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            index == 0
                ? .init(statusCode: 401, body: DeployedUnauthorized.body(code: "invalid_token"))
                : .init(statusCode: 200, body: okBody)
        }
        let provider = FakeTokenProvider(
            token: "token-T-prime",
            refreshedToken: "token-T-double-prime",
            skipsRefreshForReplacedToken: true
        )
        let client = APIClient(
            baseURL: URL(string: "https://api.chapterflow.test")!,
            tokenProvider: provider,
            session: TestFactory.session(),
            clock: FakeClock()
        )

        let _: BooksResponse = try await client.send(Endpoint(method: .post, path: "/me/newest", requiresAuth: true))

        #expect(await provider.currentRejectedTokens() == ["token-T-prime"])
        #expect(await provider.currentRefreshCount() == 1)
        #expect(StubURLProtocol.recordedRequests.last?.value(forHTTPHeaderField: "Authorization")
                == "Bearer token-T-double-prime")
    }

    // MARK: - RECONNECT: the authenticated-success signal

    @Test("a 2xx to an auth-required request reports exactly the token it carried")
    func authenticatedSuccessReportsTheSentToken() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 200, body: okBody) }
        let (client, provider) = TestFactory.client(token: "token-A")

        let _: BooksResponse = try await client.send(Endpoint(method: .get, path: "/me/books", requiresAuth: true))

        #expect(await provider.currentAcceptedTokens() == ["token-A"])
    }

    @Test("a public 2xx and an auth-required failure report nothing")
    func nonAuthenticatedOutcomesReportNothing() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            index == 0
                ? .init(statusCode: 200, body: okBody)
                : .init(statusCode: 503, body: TestFactory.errorEnvelope(code: "verifier_unavailable"))
        }
        let (client, provider) = TestFactory.client(token: "token-A", maxRetries: 0)

        let _: BooksResponse = try await client.send(Endpoints.getBooks())
        do {
            let _: BooksResponse = try await client.send(Endpoint(method: .post, path: "/me/write", requiresAuth: true))
            Issue.record("expected .verifierUnavailable")
        } catch let error as AppError {
            #expect(error == .verifierUnavailable)
        }

        #expect(await provider.currentAcceptedTokens().isEmpty)
    }

    @Test("a replay's 2xx reports the refreshed token, never the rejected one")
    func replaySuccessReportsTheRefreshedToken() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            index == 0
                ? .init(statusCode: 401, body: DeployedUnauthorized.body(code: "unauthenticated"))
                : .init(statusCode: 200, body: okBody)
        }
        let (client, provider) = TestFactory.client(token: "stale")

        let _: BooksResponse = try await client.send(try keyedWrite(.patch))

        #expect(await provider.currentAcceptedTokens() == ["refreshed-token"])
    }

    // MARK: - DEGRADED: token-acquisition classification

    @Test("a non-AppError token-acquisition failure is the typed local-auth failure and sends nothing")
    func nonAppErrorTokenFailureIsClassified() async throws {
        struct MirrorUnreadable: Error {}
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 200, body: okBody) }
        let provider = FakeTokenProvider(token: "unused", tokenError: MirrorUnreadable())
        let client = APIClient(
            baseURL: URL(string: "https://api.chapterflow.test")!,
            tokenProvider: provider,
            session: TestFactory.session(),
            clock: FakeClock()
        )

        do {
            let _: BooksResponse = try await client.send(try keyedWrite(.post))
            Issue.record("expected .localAuthUnavailable")
        } catch let error as AppError {
            #expect(error.isLocalAuthUnavailable)
            #expect(error.code == AppError.localAuthUnavailableCode)
            #expect(!error.isAuthenticationFailure)
            #expect(!(error.errorDescription ?? "").contains("signed out"))
        }

        #expect(StubURLProtocol.requestCount == 0)
        #expect(await provider.currentRefreshCount() == 0)
    }

    @Test("an AppError or a cancellation from token acquisition passes through unchanged")
    func appErrorAndCancellationPassThrough() async throws {
        StubURLProtocol.reset()
        let offline = APIClient(
            baseURL: URL(string: "https://api.chapterflow.test")!,
            tokenProvider: FakeTokenProvider(token: nil, tokenError: AppError.offline),
            session: TestFactory.session(),
            clock: FakeClock()
        )
        do {
            let _: BooksResponse = try await offline.send(Endpoints.getSession())
            Issue.record("expected .offline")
        } catch let error as AppError {
            #expect(error == .offline)
        }

        let cancelled = APIClient(
            baseURL: URL(string: "https://api.chapterflow.test")!,
            tokenProvider: FakeTokenProvider(token: nil, tokenError: CancellationError()),
            session: TestFactory.session(),
            clock: FakeClock()
        )
        do {
            let _: BooksResponse = try await cancelled.send(Endpoints.getSession())
            Issue.record("expected CancellationError")
        } catch is CancellationError {
            // Expected.
        }
        #expect(StubURLProtocol.requestCount == 0)
    }
}
