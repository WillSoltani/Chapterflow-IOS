import CoreKit
import Foundation
import Testing
@testable import Networking

// REMOTE-DELETE (CL-026), red-team R. The account guard's refusal for a deleted
// account is quoted from the deployed backend, `~/cf-wt/backend-ref` @
// ef6f6a7ee, `app/app/api/book/_lib/account-guard.ts:119-125`:
//   if (decideAccountAccess(status).action === "block") {
//     throw new BookApiError(403, "account_deleted",
//       "This account has been deleted and is no longer accessible.");
// in the envelope of `lib/api/error-envelope.ts:55-64`.
private let accountDeletedBody = Data(#"""
{"error":{"code":"account_deleted","message":"This account has been deleted and is no longer accessible.","requestId":"req-deleted"}}
"""#.utf8)

/// A provider that counts the account-deleted signal and nothing else.
private actor DeletionSignalRecorder: TokenProviding {
    private(set) var signals = 0
    func validToken() async throws -> String? { "token-a" }
    func refresh() async throws {}
    func stepUp() async throws { throw AppError.unauthenticated }
    func reportSessionError(_ error: AppError) async {}
    func accountDeletedByServer() async { signals += 1 }
    func signalCount() -> Int { signals }
}

private func makeClient(_ provider: DeletionSignalRecorder) -> APIClient {
    APIClient(
        baseURL: URL(string: "https://api.chapterflow.test")!,
        tokenProvider: provider,
        session: TestFactory.session(),
        maxRetries: 0,
        retryBaseDelay: .zero,
        clock: FakeClock()
    )
}

extension NetworkingTests {
    @Test("a 403 account_deleted reaches the provider as its own signal, and the thrown error is unchanged")
    func forbiddenAccountDeletedIsSignalled() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 403, body: accountDeletedBody) }
        let provider = DeletionSignalRecorder()
        let client = makeClient(provider)

        var thrown: AppError?
        do {
            let _: BooksResponse = try await client.send(Endpoint(method: .get, path: "/book/me/library", requiresAuth: true))
        } catch let error as AppError {
            thrown = error
        }

        #expect(await provider.signalCount() == 1)
        // What SocialFeature and the other surfaces read stays exactly as it was.
        guard case let .server(code, _, _, refusal) = thrown else {
            Issue.record("expected the typed account-status refusal, got \(String(describing: thrown))")
            return
        }
        #expect(code == "account_deleted")
        #expect(refusal == .forbidden)
        #expect(StubURLProtocol.recordedRequests.count == 1)
    }

    @Test("a generic 403, or another typed 403, emits no account-deleted signal", arguments: [
        "forbidden", "forbidden_origin", "chapter_locked", "pro_required",
    ])
    func otherForbiddenCodesAreNotSignalled(_ code: String) async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 403, body: TestFactory.errorEnvelope(code: code)) }
        let provider = DeletionSignalRecorder()
        let client = makeClient(provider)

        await #expect(throws: AppError.self) {
            let _: BooksResponse = try await client.send(Endpoint(method: .get, path: "/book/me/library", requiresAuth: true))
        }
        #expect(await provider.signalCount() == 0)
    }

    @Test("a request that carried no account's token signals nothing")
    func unauthenticatedRequestIsNotSignalled() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 403, body: accountDeletedBody) }
        let provider = DeletionSignalRecorder()
        let client = makeClient(provider)

        await #expect(throws: AppError.self) {
            let _: BooksResponse = try await client.send(Endpoint(method: .get, path: "/book/catalog", requiresAuth: false))
        }
        #expect(await provider.signalCount() == 0)
    }
}

// V5-17 (W6-WIRE-SAFETY): the streamed transport (`APIClient+Streaming.swift`
// `failHTTP`) mirrors `send`. Additions only; every row above is unchanged.
/// A streaming client: `ManualClock` never advances by itself, so the stream's
/// no-bytes watchdog cannot fire before the stubbed reply is read.
private func makeStreamingClient(_ provider: DeletionSignalRecorder) -> APIClient {
    APIClient(
        baseURL: URL(string: "https://api.chapterflow.test")!,
        tokenProvider: provider,
        session: TestFactory.session(),
        maxRetries: 0,
        retryBaseDelay: .zero,
        clock: ManualClock()
    )
}

extension NetworkingTests {
    private func drainStream(_ client: APIClient, _ endpoint: Endpoint) async -> (any Error)? {
        do {
            for try await _ in client.streamEvents(endpoint) {}
            return nil
        } catch {
            return error
        }
    }

    @Test("a streamed 403 account_deleted signals once, error unchanged")
    func streamedAccountDeletedIsSignalledOnce() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 403, body: accountDeletedBody) }
        let provider = DeletionSignalRecorder()
        let client = makeStreamingClient(provider)
        let endpoint = try Endpoints.askBook(bookId: "b-atomic-habits", question: "q")
        #expect(endpoint.requiresAuth)

        let thrown = await drainStream(client, endpoint)

        #expect(await provider.signalCount() == 1)
        guard case let .server(code, _, _, refusal)? = thrown as? AppError else {
            Issue.record("expected the typed account-status refusal, got \(String(describing: thrown))")
            return
        }
        #expect(code == "account_deleted")
        #expect(refusal == .forbidden)
        #expect(StubURLProtocol.recordedRequests.count == 1)
    }

    @Test("a streamed generic or other typed 403 emits no account-deleted signal", arguments: [
        "forbidden", "forbidden_origin", "chapter_locked", "pro_required",
    ])
    func streamedOtherForbiddenCodesAreNotSignalled(_ code: String) async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 403, body: TestFactory.errorEnvelope(code: code)) }
        let provider = DeletionSignalRecorder()
        let client = makeStreamingClient(provider)

        let thrown = await drainStream(client, try Endpoints.askBook(bookId: "b-atomic-habits", question: "q"))

        #expect(thrown is AppError)
        #expect(await provider.signalCount() == 0)
    }

    @Test("a streamed 503 verifier_unavailable still reports to the session and is not a deletion")
    func streamedVerifierUnavailableIsNotADeletion() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in
            .init(statusCode: 503, body: TestFactory.errorEnvelope(code: "verifier_unavailable"))
        }
        let provider = DeletionSignalRecorder()
        let client = makeStreamingClient(provider)

        let thrown = await drainStream(client, try Endpoints.askBook(bookId: "b-atomic-habits", question: "q"))

        #expect(thrown as? AppError == .verifierUnavailable)
        #expect(await provider.signalCount() == 0)
    }

    @Test("a streamed request that carried no account's token signals nothing")
    func streamedUnauthenticatedRequestIsNotSignalled() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.responder = { _ in .init(statusCode: 403, body: accountDeletedBody) }
        let provider = DeletionSignalRecorder()
        let client = makeStreamingClient(provider)
        let endpoint = Endpoint(method: .get, path: "/book/catalog", requiresAuth: false)

        let thrown = await drainStream(client, endpoint)

        #expect(thrown is AppError)
        #expect(await provider.signalCount() == 0)
    }
}
