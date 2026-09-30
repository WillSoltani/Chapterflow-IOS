import AuthKit
import CoreKit
import Fixtures
import Foundation
import Models
import Networking
import os
import Persistence
import Testing
@testable import AppFeature

/// CR1-contract-decode-exhaustive-01 (START), post-sign-in replay.
///
/// A guest who taps Start Reading signs in, and `SessionCoordinator.replayPendingIntent`
/// replays `.startBook`. The deployed `POST /book/me/books/{bookId}/start`
/// answers `200 {bookId, entitlement, progress}` with no `state`
/// (`app/app/api/book/me/books/[bookId]/start/route.ts:37-51`, backend-ref
/// ef6f6a7ee). Before the fix the replay decoded that as `BookStateResponse`,
/// failed with `keyNotFound("state")`, and fell back to the Library tab for a
/// book the server had just started; on success it always opened chapter 1.
///
/// These run the REAL production graph (`DefaultSessionScopeFactory`, the live
/// `SessionScopedAPIClient` → `APIClient` → `LiveBookDetailRepository`) against a
/// URL protocol that answers with the deployed shapes.
@Suite("Post-sign-in Start Reading replay on the deployed contract")
@MainActor
struct StartIntentReplayTests {

    @Test("a replayed start answered with the deployed body sets a ReadingFlow at the server-named chapter and does not switch to the Library tab")
    func deployedStartOpensServerChapter() async throws {
        let model = try await activeModel(routes: [
            "POST /book/me/books/b-atomic-habits/start": (200, DeployedStartWire.startBody),
            // `…/state/route.ts:52-170`: started, cursor on chapter 3.
            "GET /book/me/books/b-atomic-habits/state": (200, DeployedStartWire.startedState(currentChapterId: "ch-ah-3")),
            "GET /book/books/b-atomic-habits": (200, try DeployedStartWire.manifest()),
        ])

        let flow = await replay(model)

        #expect(flow?.bookId == "b-atomic-habits")
        #expect(flow?.chapterNumber == 3, "the state's currentChapterId resolved against the manifest")
        #expect(model.selectedTab != .library)
        #expect(model.pendingAuthIntent.isNone)
    }

    @Test("when the state cannot be re-read, the replay opens the start reply's progress.currentChapterNumber")
    func failedRereadUsesStartReplyChapter() async throws {
        let model = try await activeModel(routes: [
            "POST /book/me/books/b-atomic-habits/start": (200, DeployedStartWire.startBody(currentChapterNumber: 2)),
            "GET /book/me/books/b-atomic-habits/state": (500, DeployedStartWire.errorBody("internal_error")),
        ])

        let flow = await replay(model)

        #expect(flow?.chapterNumber == 2)
        #expect(model.selectedTab != .library)
    }

    @Test("a confirmed start that names no chapter opens nothing and still never falls back to the Library tab")
    func unnamedChapterOpensNothing() async throws {
        let model = try await activeModel(routes: [
            "POST /book/me/books/b-atomic-habits/start": (200, Data()),
            "GET /book/me/books/b-atomic-habits/state": (500, DeployedStartWire.errorBody("internal_error")),
        ])

        let flow = await replay(model)

        #expect(flow == nil, "never a chapter the server did not name")
        #expect(model.selectedTab != .library)
        #expect(model.pendingAuthIntent.isNone)
    }

    @Test("a 402 start keeps the Library fallback and opens nothing")
    func paywallKeepsLibraryFallback() async throws {
        let model = try await activeModel(routes: [
            "POST /book/me/books/b-atomic-habits/start": (402, DeployedStartWire.errorBody("paywall_book_limit")),
        ])

        let flow = await replay(model)

        #expect(flow == nil)
        #expect(model.selectedTab == .library)
    }

    // MARK: - Helpers

    private func replay(_ model: AppModel) async -> ReadingFlow? {
        model.pendingAuthIntent = .startBook(bookId: "b-atomic-habits", variantFamily: .emh)
        var flow: ReadingFlow?
        await model.replayPendingIntent { flow = $0 }
        return flow
    }

    private func activeModel(routes: [String: (Int, Data)]) async throws -> AppModel {
        let subject = "start-replay-\(UUID().uuidString)"
        let idToken = DeployedStartWire.idToken(subject: subject)
        DeployedStartURLProtocol.register(bearer: idToken, routes: routes)
        let identity = try #require(SessionIdentity(
            subject: subject,
            username: "Reader",
            email: nil,
            source: .cognitoUserPool
        ))
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: StoredTokens(
                idToken: idToken,
                accessToken: "access-\(subject)",
                refreshToken: "refresh-\(subject)",
                expiresAt: Date().addingTimeInterval(3_600)
            )),
            refresher: StubTokenRefresher(),
            hermeticIdentity: identity
        )
        let config = makeTestValidatedConfig()
        let factory = DefaultSessionScopeFactory(
            config: config,
            apiClientFactory: LiveAPIClientFactory(
                config: config.value,
                session: DeployedStartURLProtocol.session(),
                observer: NoopAPIClientObserver()
            ),
            session: session,
            persistenceLoader: InMemoryAccountPersistenceLoader(
                root: FileManager.default.temporaryDirectory
                    .appending(path: "cf-start-replay-\(UUID().uuidString)")
            ),
            reachability: ReachabilityService(),
            backgroundBroker: SessionBackgroundWorkBroker()
        )
        let model = makeTestAppModel(session: session) { context in
            try await factory.make(context: context)
        }
        await model.reconcileCurrentSession()
        try #require(model.hasActiveMatchingSessionScope)
        return model
    }
}

/// Deployed response bodies for the start replay.
private enum DeployedStartWire {
    /// `start/route.ts:37-51`, key for key.
    static var startBody: Data { startBody(currentChapterNumber: 1) }

    static func startBody(currentChapterNumber: Int) -> Data {
        Data(#"{"bookId":"b-atomic-habits","entitlement":{"plan":"FREE","proStatus":"inactive","freeBookSlots":1,"unlockedBookIds":["b-atomic-habits"]},"progress":{"pinnedBookVersion":3,"currentChapterNumber":\#(currentChapterNumber),"unlockedThroughChapterNumber":\#(currentChapterNumber),"completedChapters":[]}}"#.utf8)
    }

    /// `_lib/book-state-status-core.ts:10-26`: `{stateStatus, state, applicationStates}`.
    static func startedState(currentChapterId: String) -> Data {
        Data(#"{"stateStatus":"started","state":{"currentChapterId":"\#(currentChapterId)","completedChapterIds":[],"unlockedChapterIds":["ch-ah-1"],"chapterScores":{},"chapterCompletedAt":{},"lastReadChapterId":"\#(currentChapterId)","lastOpenedAt":"2026-09-30T00:00:00.000Z"},"applicationStates":{}}"#.utf8)
    }

    /// The fixture manifest (chapters `ch-ah-1`…`ch-ah-5`), in its canonical encoding.
    static func manifest() throws -> Data {
        try JSONCoding.encoder.encode(Fixtures.bookManifest)
    }

    /// `lib/api/error-envelope.ts:43-66`.
    static func errorBody(_ code: String) -> Data {
        Data(#"{"error":{"code":"\#(code)","message":"m","requestId":"req-start-replay"}}"#.utf8)
    }

    /// An unsigned JWT whose `sub` is `subject`, which is all the session reads
    /// before handing the token to the live client.
    static func idToken(subject: String) -> String {
        func encoded(_ json: String) -> String {
            Data(json.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return encoded(#"{"alg":"none","typ":"JWT"}"#) + "."
            + encoded(#"{"sub":"\#(subject)","name":"Reader"}"#) + ".unsigned"
    }
}

/// Answers each account's requests (keyed by its bearer token) from its own
/// route table, public routes from any table; everything else is a
/// deployed-style 404.
private final class DeployedStartURLProtocol: URLProtocol, @unchecked Sendable {
    // `@unchecked`: instances are driven by the URL loading system; the only
    // shared state is `tables`, guarded by its own lock.
    private static let tables = OSAllocatedUnfairLock(initialState: [String: [String: (Int, Data)]]())

    static func register(bearer token: String, routes: [String: (Int, Data)]) {
        tables.withLock { $0[token] = routes }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DeployedStartURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let token = request.value(forHTTPHeaderField: "Authorization")?
            .replacingOccurrences(of: "Bearer ", with: "") ?? ""
        let key = "\(request.httpMethod ?? "GET") \(url.path.replacingOccurrences(of: "/app/api", with: ""))"
        // Public routes (`requiresAuth: false`, e.g. `GET /book/books/{id}`)
        // carry no bearer: answer them from whichever table registered them.
        let answer = Self.tables.withLock { tables in
            tables[token]?[key] ?? (token.isEmpty ? tables.values.lazy.compactMap { $0[key] }.first : nil)
        } ?? (404, Data(#"{"error":{"code":"not_found","message":"m","requestId":"r"}}"#.utf8))
        if let response = HTTPURLResponse(
            url: url,
            statusCode: answer.0,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: answer.1)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
