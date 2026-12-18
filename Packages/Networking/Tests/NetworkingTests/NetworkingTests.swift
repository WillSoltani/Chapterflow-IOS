import Testing
import Foundation
import CoreKit
@testable import Networking

/// Serialized because ``StubURLProtocol`` uses process-wide statics to record
/// requests and vend canned responses.
@Suite("Networking", .serialized)
struct NetworkingTests {

    // MARK: Envelope decode (success)

    @Test("2xx body decodes directly into the requested type")
    func decodesSuccessBody() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 200, body: #"{"loggedIn":true}"#.data(using: .utf8)!)
        }
        let (client, _) = TestFactory.client()

        let session: SessionResponse = try await client.send(Endpoints.getSession())
        #expect(session == SessionResponse(loggedIn: true))
    }

    @Test("array-bearing success body decodes")
    func decodesCollectionBody() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 200, body: #"{"books":["a","b"]}"#.data(using: .utf8)!)
        }
        let (client, _) = TestFactory.client()

        let books: BooksResponse = try await client.send(Endpoints.getBooks())
        #expect(books.books == ["a", "b"])
    }

    @Test("a malformed success body throws .decoding")
    func malformedBodyThrowsDecoding() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 200, body: #"{"unexpected":1}"#.data(using: .utf8)!)
        }
        let (client, _) = TestFactory.client()

        await #expect(throws: AppError.self) {
            let _: SessionResponse = try await client.send(Endpoints.getSession())
        }
        do {
            let _: SessionResponse = try await client.send(Endpoints.getSession())
        } catch let error as AppError {
            #expect(error.code == "decoding")
        }
    }

    // MARK: Error-code mapping (one per case)

    @Test("401 (no reauth) → .unauthenticated")
    func maps401Unauthenticated() async throws {
        // Uses a no-auth endpoint so no refresh/retry masks the mapping.
        try await expectError(
            status: 401,
            code: "unauthenticated",
            endpoint: Endpoints.getBooks()
        ) { #expect($0 == .unauthenticated) }
    }

    @Test("401 with details.reauth → .reauthRequired")
    func maps401ReauthDetails() async throws {
        try await expectError(
            status: 401,
            code: "unauthenticated",
            reauth: true,
            endpoint: Endpoints.getBooks()
        ) { #expect($0 == .reauthRequired) }
    }

    @Test("401 with code reauth_required → .reauthRequired")
    func maps401ReauthCode() async throws {
        try await expectError(
            status: 401,
            code: "reauth_required",
            endpoint: Endpoints.getBooks()
        ) { #expect($0 == .reauthRequired) }
    }

    @Test("403 forbidden_origin → .forbidden")
    func maps403Forbidden() async throws {
        try await expectError(
            status: 403,
            code: "forbidden_origin",
            endpoint: Endpoints.getBooks()
        ) { #expect($0 == .forbidden) }
    }

    /// W1 invariant 20, end to end through the client. Fixture: be-moderation-01
    /// `app/app/api/book/_lib/safety-core.ts:44-56`, the authority for this
    /// refusal (the deployed backend sends no `blocked` 403 yet).
    @Test("403 blocked → .server(blocked) carrying the server's symmetric message")
    func forbiddenBlockedMapsToNeutralCopyThroughTheClient() async throws {
        try await expectError(
            status: 403,
            code: "blocked",
            message: "This action isn't available between these accounts.",
            endpoint: Endpoints.getBooks()
        ) { error in
            #expect(error == .server(
                code: "blocked",
                message: "This action isn't available between these accounts.",
                requestId: "req-123"
            ))
            #expect(error.code == "blocked")
            #expect(error.errorDescription != AppError.forbidden.errorDescription)
        }
    }

    @Test("404 → .notFound")
    func maps404NotFound() async throws {
        try await expectError(
            status: 404,
            code: "not_found",
            endpoint: Endpoints.getBook(id: "missing")
        ) { #expect($0 == .notFound) }
    }

    @Test("429 → .rateLimited with parsed Retry-After")
    func maps429RateLimited() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(
                statusCode: 429,
                body: TestFactory.errorEnvelope(code: "rate_limited"),
                headers: ["Retry-After": "30"]
            )
        }
        let (client, _) = TestFactory.client()

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected an error")
        } catch let error as AppError {
            #expect(error == .rateLimited(retryAfter: 30))
        }
        // No auto-retry on 429 — one request only.
        #expect(StubURLProtocol.requestCount == 1)
    }

    @Test("503 verifier_unavailable → .verifierUnavailable (after backoff)")
    func maps503Verifier() async throws {
        try await expectError(
            status: 503,
            code: "verifier_unavailable",
            endpoint: Endpoints.getBooks()
        ) { #expect($0 == .verifierUnavailable) }
    }

    @Test("400 invalid_* → .invalidInput(message)")
    func maps400InvalidInput() async throws {
        try await expectError(
            status: 400,
            code: "invalid_email",
            message: "Email is not valid.",
            endpoint: Endpoints.getBooks()
        ) { #expect($0 == .invalidInput("Email is not valid.")) }
    }

    @Test("unmapped status → .server(code:message:requestId:)")
    func mapsGenericServer() async throws {
        try await expectError(
            status: 500,
            code: "internal_error",
            message: "Boom",
            endpoint: Endpoints.getBooks()
        ) {
            #expect($0 == .server(code: "internal_error", message: "Boom", requestId: "req-123"))
        }
    }

    // MARK: Auth injection

    @Test("requiresAuth injects Bearer token")
    func injectsBearerToken() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 200, body: #"{"loggedIn":true}"#.data(using: .utf8)!)
        }
        let (client, _) = TestFactory.client(token: "abc-123")

        let _: SessionResponse = try await client.send(Endpoints.getSession())
        let auth = StubURLProtocol.recordedRequests.first?.value(forHTTPHeaderField: "Authorization")
        #expect(auth == "Bearer abc-123")
    }

    @Test("requiresAuth with no token throws .unauthenticated before any request")
    func missingTokenShortCircuits() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 200) }
        let (client, _) = TestFactory.client(token: nil)

        do {
            let _: SessionResponse = try await client.send(Endpoints.getSession())
            Issue.record("expected .unauthenticated")
        } catch let error as AppError {
            #expect(error == .unauthenticated)
        }
        #expect(StubURLProtocol.requestCount == 0)
    }

    @Test("public endpoint sends no Authorization header")
    func publicEndpointHasNoAuth() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 200, body: #"{"books":[]}"#.data(using: .utf8)!)
        }
        let (client, _) = TestFactory.client()

        let _: BooksResponse = try await client.send(Endpoints.getBooks())
        let auth = StubURLProtocol.recordedRequests.first?.value(forHTTPHeaderField: "Authorization")
        #expect(auth == nil)
    }

    // MARK: B1 — Bearer-only, no CSRF origin headers

    /// Native iOS clients never set an Origin or Sec-Fetch-Site header.
    /// B1 (deployed) exempts Bearer-authenticated requests from the CSRF guard.
    /// This test verifies the client never injects these headers so a PATCH
    /// (or any mutating call) cannot be rejected by that guard.
    @Test("mutating Bearer request carries no Origin or Sec-Fetch-Site headers")
    func mutatingBearerRequestNoCsrfHeaders() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 200, body: #"{"loggedIn":true}"#.data(using: .utf8)!)
        }
        let (client, _) = TestFactory.client(token: "bearer-token")

        // Use a PATCH endpoint; any auth'd method would do.
        let patchEndpoint = Endpoint(method: .patch, path: "/user/settings", requiresAuth: true)
        let _: SessionResponse = try await client.send(patchEndpoint)
        let req = try #require(StubURLProtocol.recordedRequests.first)
        #expect(req.value(forHTTPHeaderField: "Origin") == nil,
                "native clients must never send Origin")
        #expect(req.value(forHTTPHeaderField: "Sec-Fetch-Site") == nil,
                "native clients must never send Sec-Fetch-Site")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer bearer-token")
    }

    // MARK: WP-IDEMPOTENCY-01 — stable mutation identity on the wire

    @Test("an idempotency key is emitted as the Idempotency-Key header")
    func idempotencyKeyEmittedAsHeader() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 200, body: #"{"savedBookIds":[]}"#.data(using: .utf8)!)
        }
        let (client, _) = TestFactory.client(token: "bearer-token")

        let endpoint = try Endpoints.toggleSaved(bookId: "book-a", saved: true)
        let _: [String: [String]] = try await client.send(endpoint, idempotencyKey: "mutation-uuid-123")

        let req = try #require(StubURLProtocol.recordedRequests.first)
        #expect(req.value(forHTTPHeaderField: "Idempotency-Key") == "mutation-uuid-123")
    }

    @Test("a request without an idempotency key sends no Idempotency-Key header")
    func noIdempotencyKeyMeansNoHeader() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 200, body: #"{"savedBookIds":[]}"#.data(using: .utf8)!)
        }
        let (client, _) = TestFactory.client(token: "bearer-token")

        let _: [String: [String]] = try await client.send(
            try Endpoints.toggleSaved(bookId: "book-a", saved: true)
        )

        let req = try #require(StubURLProtocol.recordedRequests.first)
        #expect(req.value(forHTTPHeaderField: "Idempotency-Key") == nil)
    }

    // MARK: 401 refresh + retry

    @Test("401 unauthenticated triggers one refresh then retries and succeeds")
    func refreshesAndRetriesOn401() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            index == 0
                ? .init(statusCode: 401, body: TestFactory.errorEnvelope(code: "unauthenticated"))
                : .init(statusCode: 200, body: #"{"loggedIn":true}"#.data(using: .utf8)!)
        }
        let (client, provider) = TestFactory.client(token: "stale")

        let session: SessionResponse = try await client.send(Endpoints.getSession())
        #expect(session == SessionResponse(loggedIn: true))
        #expect(await provider.currentRefreshCount() == 1)
        #expect(StubURLProtocol.requestCount == 2)
        // The retry carried the refreshed token.
        let retryAuth = StubURLProtocol.recordedRequests.last?.value(forHTTPHeaderField: "Authorization")
        #expect(retryAuth == "Bearer refreshed-token")
    }

    @Test("persistent 401 refreshes only once then throws .unauthenticated")
    func refreshesOnlyOnce() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 401, body: TestFactory.errorEnvelope(code: "unauthenticated"))
        }
        let (client, provider) = TestFactory.client(token: "stale")

        do {
            let _: SessionResponse = try await client.send(Endpoints.getSession())
            Issue.record("expected .unauthenticated")
        } catch let error as AppError {
            #expect(error == .unauthenticated)
        }
        #expect(await provider.currentRefreshCount() == 1)
        #expect(StubURLProtocol.requestCount == 2) // original + one retry
    }

    // MARK: Backoff

    @Test("verifier_unavailable retries up to maxRetries then throws")
    func backsOffOnVerifierUnavailable() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 503, body: TestFactory.errorEnvelope(code: "verifier_unavailable"))
        }
        let (client, _) = TestFactory.client(maxRetries: 3)

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected .verifierUnavailable")
        } catch let error as AppError {
            #expect(error == .verifierUnavailable)
        }
        #expect(StubURLProtocol.requestCount == 4) // initial + 3 retries
    }

    @Test("verifier_unavailable then success recovers within retry budget")
    func backoffRecovers() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            index < 2
                ? .init(statusCode: 503, body: TestFactory.errorEnvelope(code: "verifier_unavailable"))
                : .init(statusCode: 200, body: #"{"books":["x"]}"#.data(using: .utf8)!)
        }
        let (client, _) = TestFactory.client(maxRetries: 3)

        let books: BooksResponse = try await client.send(Endpoints.getBooks())
        #expect(books.books == ["x"])
        #expect(StubURLProtocol.requestCount == 3)
    }

    @Test("transient URLError retries then succeeds")
    func retriesTransientURLError() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { index in
            if index == 0 { throw URLError(.timedOut) }
            return .init(statusCode: 200, body: #"{"books":[]}"#.data(using: .utf8)!)
        }
        let (client, _) = TestFactory.client()

        let books: BooksResponse = try await client.send(Endpoints.getBooks())
        #expect(books.books.isEmpty)
        #expect(StubURLProtocol.requestCount == 2)
    }

    @Test("non-transient URLError maps to .offline without retry")
    func nonTransientURLErrorIsOffline() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in throw URLError(.notConnectedToInternet) }
        let (client, _) = TestFactory.client()

        do {
            let _: BooksResponse = try await client.send(Endpoints.getBooks())
            Issue.record("expected .offline")
        } catch let error as AppError {
            #expect(error == .offline)
        }
        #expect(StubURLProtocol.requestCount == 1)
    }

    // MARK: URL construction

    @Test("path and query items are composed onto the base URL")
    func buildsURLWithQuery() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 200, body: #"{"chapter":"c1"}"#.data(using: .utf8)!)
        }
        let (client, _) = TestFactory.client()

        let _: ChapterResponse = try await client.send(
            Endpoints.getChapter(bookId: "b1", n: 3, mode: "hard")
        )
        let url = StubURLProtocol.recordedRequests.first?.url
        #expect(url?.path() == "/book/books/b1/chapters/3")
        #expect(url?.query() == "mode=hard")
    }

    // MARK: - Helper

    /// Stubs a single error response and asserts the mapped `AppError`.
    private func expectError(
        status: Int,
        code: String,
        message: String = "Something went wrong.",
        reauth: Bool? = nil,
        endpoint: Endpoint,
        _ assert: (AppError) -> Void
    ) async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(
                statusCode: status,
                body: TestFactory.errorEnvelope(code: code, message: message, reauth: reauth)
            )
        }
        let (client, _) = TestFactory.client()

        do {
            let _: BooksResponse = try await client.send(endpoint)
            Issue.record("expected an error for status \(status)")
        } catch let error as AppError {
            assert(error)
        }
    }
}

// MARK: - AppError test equality

/// `AppError` isn't `Equatable` in CoreKit (its `.decoding` case wraps a
/// non-`Equatable` `Error`). These tests compare the cases they actually
/// produce, so a lightweight structural equality is defined here for assertions.
///
/// It compares the payload each case had before W2-AI-ASK. The additive,
/// defaulted payloads (`.rateLimited`'s `envelope`/`scope`, `.invalidInput`'s
/// `envelope`, `.server`'s `refusal`) are deliberately outside `==`, so every
/// pre-existing assertion keeps exactly its old meaning; the tests that own
/// those payloads assert them through `serverEnvelope`, `isDailyLimit`,
/// `clientRefusal` and `forbiddenReason`.
extension AppError: @retroactive Equatable {
    public static func == (lhs: AppError, rhs: AppError) -> Bool {
        switch (lhs, rhs) {
        case (.unauthenticated, .unauthenticated),
             (.reauthRequired, .reauthRequired),
             (.verifierUnavailable, .verifierUnavailable),
             (.forbidden, .forbidden),
             (.offline, .offline),
             (.notFound, .notFound):
            return true
        case let (.rateLimited(a, _, _), .rateLimited(b, _, _)):
            return a == b
        case let (.invalidInput(a, _), .invalidInput(b, _)):
            return a == b
        case let (.server(ca, ma, ra, _), .server(cb, mb, rb, _)):
            return ca == cb && ma == mb && ra == rb
        case let (.decoding(a), .decoding(b)):
            return (a as NSError) == (b as NSError)
        default:
            return false
        }
    }
}

// MARK: - 403 blocked (W1 invariant 20)

/// The 403 branch of ``ErrorMapper`` alone, byte for byte on the wire envelope.
///
/// Fixture: be-moderation-01 `app/app/api/book/_lib/safety-core.ts:44-56`
/// (`blockRefusalError()` → `new BookApiError(403, "blocked", BLOCK_REFUSAL_MESSAGE)`,
/// serialised by `bookErr` as `{"error":{"code","message","requestId"}}`). The
/// moderation branch is the authority: the deployed backend sends no `blocked`.
@Suite("ErrorMapper — 403 blocked refusal")
struct BlockedRefusalMappingTests {
    private static let symmetricMessage = "This action isn't available between these accounts."

    private static func map403(_ json: String) -> AppError {
        ErrorMapper.map(status: 403, data: Data(json.utf8), retryAfter: nil)
    }

    @Test("a blocked 403 keeps its code and shows the server's neutral, symmetric copy")
    func forbiddenBlockedMapsToNeutralCopy() {
        let error = Self.map403(
            #"{"error":{"code":"blocked","message":"This action isn't available between these accounts.","requestId":"req-1"}}"#
        )
        #expect(error == .server(code: "blocked", message: Self.symmetricMessage, requestId: "req-1"))
        #expect(error.code == "blocked")
        #expect(error.errorDescription == Self.symmetricMessage)
    }

    @Test("a blocked 403 with an empty message still reads as the symmetric copy")
    func blockedWithEmptyMessageUsesTheSymmetricDefault() {
        let error = Self.map403(#"{"error":{"code":"blocked","message":"","requestId":"req-2"}}"#)
        #expect(error == .server(code: "blocked", message: Self.symmetricMessage, requestId: "req-2"))
        #expect(error.errorDescription == Self.symmetricMessage)
    }

    @Test("every other 403 still maps to .forbidden, exactly as before")
    func plainForbiddenStillMapsToForbidden() {
        let others = [
            #"{"error":{"code":"forbidden_origin","message":"Cross-origin request refused.","requestId":"r"}}"#,
            #"{"error":{"code":"forbidden","message":"No.","requestId":"r"}}"#,
            #"{"error":{"code":"BLOCKED","message":"Shouting.","requestId":"r"}}"#,
            #"{"error":{"code":"blocked_user","message":"Near miss.","requestId":"r"}}"#,
            #"{"error":{"message":"No code at all."}}"#,
            "not json",
            "",
        ]
        for body in others {
            let error = Self.map403(body)
            #expect(error == .forbidden, "403 body \(body) mapped to \(error)")
            #expect(error.errorDescription == "You don't have access to this.")
        }
    }
}
