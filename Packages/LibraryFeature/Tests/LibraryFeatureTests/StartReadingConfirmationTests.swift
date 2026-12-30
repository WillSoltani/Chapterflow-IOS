import CoreKit
import Foundation
import Models
@testable import Networking
import os
import Testing
@testable import LibraryFeature

// MARK: - Start Reading confirms on the deployed contract (CR1-contract-decode-exhaustive-01)
//
// The deployed `POST /book/me/books/{bookId}/start` answers `200` with
// `{bookId, entitlement, progress}` and no `state`
// (`app/app/api/book/me/books/[bookId]/start/route.ts:37-51`, backend-ref
// ef6f6a7ee). The book is started once that 2xx arrives. What the reader opens
// at is read back from `GET /book/me/books/{bookId}/state`
// (`…/state/route.ts:52-170`, body from `_lib/book-state-status-core.ts:10-26`).

/// The deployed start body, key for key (`start/route.ts:37-51`).
private let deployedStartBody = Data(#"""
{"bookId":"b-atomic-habits","entitlement":{"plan":"FREE","proStatus":"inactive","freeBookSlots":1,"unlockedBookIds":["b-atomic-habits"]},"progress":{"pinnedBookVersion":3,"currentChapterNumber":1,"unlockedThroughChapterNumber":1,"completedChapters":[]}}
"""#.utf8)

// MARK: - The production seam

@Suite("Start reply through the production repository")
struct StartReplySeamTests {

    @Test("the deployed start body through LiveBookDetailRepository is a confirmed start, not a decode failure")
    func deployedBodyIsConfirmed() async throws {
        let client = MockAPIClient()
        await client.setStub(.success(deployedStartBody), for: "/book/me/books/b-atomic-habits/start")
        let repository = LiveBookDetailRepository(client: client)

        await #expect(throws: Never.self) {
            _ = try await repository.startBook(id: "b-atomic-habits")
        }
    }

    @Test("the deployed start body names the server's chapter")
    func deployedBodyNamesTheChapter() async throws {
        let client = MockAPIClient()
        await client.setStub(.success(deployedStartBody), for: "/book/me/books/b-atomic-habits/start")
        let reply = try await LiveBookDetailRepository(client: client).startBook(id: "b-atomic-habits")
        #expect(reply.currentChapterNumber == 1)
    }

    @Test(
        "a 2xx whose body cannot be read is still a confirmed start, through the real APIClient",
        arguments: [Data(), Data("OK".utf8), Data("<html></html>".utf8), Data(#"["started"]"#.utf8)]
    )
    func unreadableTwoHundredIsConfirmed(_ body: Data) async throws {
        let bookId = "b-unreadable-\(UUID().uuidString)"
        StartRouteURLProtocol.serve(path: "/book/me/books/\(bookId)/start", status: 200, body: body)
        let reply = try await StartRouteURLProtocol.repository().startBook(id: bookId)
        #expect(reply == .unreadableBody)
        #expect(reply.currentChapterNumber == nil)
    }

    @Test("the deployed 200 through the real APIClient names chapter 1")
    func deployedBodyThroughTheRealClient() async throws {
        let bookId = "b-deployed-\(UUID().uuidString)"
        StartRouteURLProtocol.serve(path: "/book/me/books/\(bookId)/start", status: 200, body: deployedStartBody)
        let reply = try await StartRouteURLProtocol.repository().startBook(id: bookId)
        #expect(reply.currentChapterNumber == 1)
    }

    @Test("402, 404 and 401 still throw their existing errors: a non-2xx is never a start")
    func nonSuccessStillThrows() async throws {
        // `lib/api/error-envelope.ts:43-66`; codes from `_lib/ensure-book-started.ts:164-213`.
        let cases: [(Int, String)] = [
            (402, #"{"error":{"code":"paywall_book_limit","message":"Upgrade","requestId":"r-1","details":{"unlockedBooksCount":1,"freeBookSlots":1}}}"#),
            (404, #"{"error":{"code":"book_not_found","message":"Missing","requestId":"r-2"}}"#),
            (401, #"{"error":{"code":"unauthenticated","message":"Sign in","requestId":"r-3"}}"#),
        ]
        for (status, body) in cases {
            let bookId = "b-\(status)-\(UUID().uuidString)"
            StartRouteURLProtocol.serve(path: "/book/me/books/\(bookId)/start", status: status, body: Data(body.utf8))
            do {
                _ = try await StartRouteURLProtocol.repository().startBook(id: bookId)
                Issue.record("HTTP \(status) must not be treated as a start")
            } catch let error as AppError {
                switch (status, error) {
                case (402, .server(let code, _, _, _)): #expect(code == "paywall_book_limit")
                case (404, .notFound), (401, .unauthenticated): break
                default: Issue.record("HTTP \(status) mapped to \(error)")
                }
            }
        }
    }
}

// MARK: - Book Detail's start flow

@Suite("Book Detail Start Reading confirms, re-reads state, and opens the server's chapter")
@MainActor
struct StartReadingConfirmationTests {

    private static let manifest = BookDetailModelTests.manifest
    /// `currentChapterId` = `ch-ah-2` (chapter 2) — deliberately NOT the start
    /// reply's chapter 1, so the tests can tell which source was used.
    private static let startedState = BookDetailModelTests.inProgressState

    private func makeRepository(
        startReply: Result<StartBookResponse, AppError>,
        statesAfterStart: [Result<BookStateGetResponse, AppError>],
        gateStart: Bool = false
    ) -> StartFlowRepository {
        StartFlowRepository(
            startReply: startReply,
            statesAfterStart: statesAfterStart,
            gateStart: gateStart,
            manifest: BookDetailModelTests.manifest,
            notStarted: BookDetailModelTests.notStartedState,
            entitlement: BookDetailModelTests.proEntitlement()
        )
    }

    private func model(_ repository: StartFlowRepository) async -> (BookDetailModel, OpenLog) {
        let model = BookDetailModel(bookId: "b-atomic-habits", repository: repository)
        let log = OpenLog()
        model.onOpenReader = { bookId, chapter, _ in log.opened.append(OpenedReader(bookId: bookId, chapterNumber: chapter, variantFamily: .emh)) }
        await model.fetch()
        #expect(model.primaryAction == .startReading)
        return (model, log)
    }

    @Test("a 2xx start re-reads state and opens the reader at the server's current chapter")
    func confirmedStartOpensServerChapter() async {
        let repository = makeRepository(
            startReply: .success(StartBookResponse(currentChapterNumber: 1)),
            statesAfterStart: [.success(Self.startedState)]
        )
        let (model, log) = await model(repository)

        await model.performPrimaryAction()

        #expect(log.opened.map(\.chapterNumber) == [2], "the state's currentChapterId (ch-ah-2), not a default")
        #expect(await repository.stateReadsAfterStart == 1, "the start is followed by exactly one state re-read")
        #expect(model.hasAuthoritativeStartedState)
        #expect(model.bookState?.currentChapterId == "ch-ah-2")
        #expect(model.primaryAction == .continueReading)
        #expect(model.startError == nil)
        #expect(!model.isStarting)
    }

    @Test("a failed re-read never marks the book started; it opens the start reply's chapter and keeps the refresh notice")
    func failedRereadNeverFabricatesStarted() async {
        let repository = makeRepository(
            startReply: .success(StartBookResponse(currentChapterNumber: 1)),
            statesAfterStart: [.failure(.offline)]
        )
        let (model, log) = await model(repository)

        await model.performPrimaryAction()

        #expect(log.opened.map(\.chapterNumber) == [1], "the start reply's progress.currentChapterNumber")
        #expect(!model.hasAuthoritativeStartedState, "started comes only from a state read")
        #expect(model.privateStateRefreshError?.category == .connection)
        #expect(model.primaryAction == .continueReading, "a confirmed start is never offered again as Start")
        #expect(!model.isStarting)
    }

    @Test("a re-read that is not started yet opens the start reply's chapter, never a state-derived one")
    func notStartedRereadUsesReplyChapter() async {
        let repository = makeRepository(
            startReply: .success(StartBookResponse(currentChapterNumber: 1)),
            statesAfterStart: [.success(BookDetailModelTests.notStartedState)]
        )
        let (model, log) = await model(repository)

        await model.performPrimaryAction()

        // notStartedState carries a synthesized currentChapterId (ch-ah-2); a
        // not-started status never makes it the server's cursor.
        #expect(log.opened.map(\.chapterNumber) == [1])
        #expect(!model.hasAuthoritativeStartedState)
        #expect(model.primaryAction == .continueReading)
    }

    @Test("with no readable chapter it does not navigate, shows the retryable notice, and Continue re-reads")
    func unreadableChapterDoesNotNavigate() async {
        let repository = makeRepository(
            startReply: .success(.unreadableBody),
            statesAfterStart: [.success(BookDetailModelTests.notStartedState), .success(Self.startedState)]
        )
        let (model, log) = await model(repository)

        await model.performPrimaryAction()

        #expect(log.opened.isEmpty, "no chapter the server did not name")
        #expect(!model.hasAuthoritativeStartedState)
        #expect(model.startError?.category == .unexpectedResponse)
        #expect(model.startError?.recovery == .retry)
        #expect(model.primaryAction == .continueReading)

        // The notice's retry (and the Continue button) re-read the state.
        await model.performPrimaryAction()

        #expect(log.opened.map(\.chapterNumber) == [2])
        #expect(await repository.startCalls == 1, "Continue never sends a second start")
        #expect(model.hasAuthoritativeStartedState)
        #expect(model.startError == nil)
    }

    @Test("an unreadable start body and a failed re-read: no navigation, the refresh notice stays")
    func unreadableBodyAndFailedReread() async {
        let repository = makeRepository(
            startReply: .success(.unreadableBody),
            statesAfterStart: [.failure(.offline)]
        )
        let (model, log) = await model(repository)

        await model.performPrimaryAction()

        #expect(log.opened.isEmpty)
        #expect(!model.hasAuthoritativeStartedState)
        #expect(model.privateStateRefreshError != nil, "the lane's existing refresh notice")
        #expect(model.primaryAction == .continueReading)
    }

    @Test(
        "a non-2xx start never navigates, never shows started, and keeps its mapping",
        arguments: [
            (AppError.server(code: "paywall_book_limit", message: "limit", requestId: nil), UserFacingError.Category.serviceUnavailable),
            (AppError.notFound, UserFacingError.Category.contentUnavailable),
            (AppError.unauthenticated, UserFacingError.Category.authentication),
        ]
    )
    func nonSuccessNeverNavigates(_ failure: AppError, _ category: UserFacingError.Category) async {
        let repository = makeRepository(
            startReply: .failure(failure),
            statesAfterStart: [.success(Self.startedState)]
        )
        let (model, log) = await model(repository)

        await model.performPrimaryAction()

        #expect(log.opened.isEmpty)
        #expect(!model.hasAuthoritativeStartedState)
        #expect(!model.isStartConfirmed)
        #expect(model.startError?.category == category)
        #expect(model.primaryAction == .startReading, "the control stays a live Start for a retry")
        #expect(await repository.stateReadsAfterStart == 0, "no state re-read without a confirmed start")
    }

    // `_lib/abuse.ts:232-246`: the free-book check in front of a first start.
    @Test(
        "a free-book refusal says what it is and never offers a retry",
        arguments: [
            (429, "free_access_review_required", "Free Book Not Opened"),
            (403, "email_verification_required", "Verify Your Email"),
        ]
    )
    func freeBookRefusalOffersNoRetry(_ status: Int, _ code: String, _ title: String) async throws {
        let body = Data(#"{"error":{"code":"\#(code)","message":"m","requestId":"r-1"}}"#.utf8)
        let repository = makeRepository(
            startReply: .failure(ErrorMapper.map(status: status, data: body, retryAfter: nil)),
            statesAfterStart: [.success(Self.startedState)]
        )
        let (model, log) = await model(repository)

        await model.performPrimaryAction()

        let error = try #require(model.startError)
        #expect(error.title == title)
        #expect(error.recovery == .none)
        #expect(BookDetailView.startErrorOffersSupport(error), "the copy names support, so the notice links to it")
        #expect(!BookDetailView.startErrorOffersSupport(UserFacingError(category: .serviceUnavailable)))
        #expect(log.opened.isEmpty)
        #expect(!model.isStartConfirmed)
    }

    @Test("one tap sends at most one start request while the start is in flight")
    func startGuardHolds() async {
        let repository = makeRepository(
            startReply: .success(StartBookResponse(currentChapterNumber: 1)),
            statesAfterStart: [.success(Self.startedState)],
            gateStart: true
        )
        let (model, log) = await model(repository)

        let first = Task { await model.performPrimaryAction() }
        await repository.waitForStart()
        #expect(model.isStarting)
        await model.performPrimaryAction()
        await repository.openStart()
        await first.value

        #expect(await repository.startCalls == 1)
        #expect(log.opened.map(\.chapterNumber) == [2])
    }
}

// MARK: - Test doubles

@MainActor
private final class OpenLog {
    var opened: [OpenedReader] = []
}

/// A Book Detail repository that answers the start from a script and the state
/// from `notStarted` until the start has been confirmed, then from
/// `statesAfterStart` in order (the last entry repeats).
private actor StartFlowRepository: BookDetailRepository {
    private let startReply: Result<StartBookResponse, AppError>
    private let statesAfterStart: [Result<BookStateGetResponse, AppError>]
    private let gateStart: Bool
    private let manifest: BookManifest
    private let notStarted: BookStateGetResponse
    private let entitlement: EntitlementResponse
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var gateContinuation: CheckedContinuation<Void, Never>?
    private var gateOpened = false
    private(set) var startCalls = 0
    private(set) var stateReadsAfterStart = 0

    init(
        startReply: Result<StartBookResponse, AppError>,
        statesAfterStart: [Result<BookStateGetResponse, AppError>],
        gateStart: Bool,
        manifest: BookManifest,
        notStarted: BookStateGetResponse,
        entitlement: EntitlementResponse
    ) {
        self.startReply = startReply
        self.statesAfterStart = statesAfterStart
        self.gateStart = gateStart
        self.manifest = manifest
        self.notStarted = notStarted
        self.entitlement = entitlement
    }

    func getBook(id: String) async throws -> BookManifest { manifest }

    func getEntitlements() async throws -> EntitlementResponse { entitlement }

    func getBookState(id: String) async throws -> BookStateGetResponse {
        guard started else { return notStarted }
        let index = min(stateReadsAfterStart, statesAfterStart.count - 1)
        stateReadsAfterStart += 1
        return try statesAfterStart[index].get()
    }

    func startBook(id: String) async throws -> StartBookResponse {
        startCalls += 1
        startWaiters.forEach { $0.resume() }
        startWaiters = []
        if gateStart, !gateOpened {
            await withCheckedContinuation { gateContinuation = $0 }
        }
        let reply = try startReply.get()
        started = true
        return reply
    }

    func waitForStart() async {
        guard startCalls == 0 else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func openStart() {
        gateOpened = true
        gateContinuation?.resume()
        gateContinuation = nil
    }
}

/// Serves `POST …/start` through a real `APIClient`, per unique path, so the
/// 2xx/non-2xx handling under test is the production client's own.
final class StartRouteURLProtocol: URLProtocol, @unchecked Sendable {
    private struct Answer { let status: Int; let body: Data }
    private static let answers = OSAllocatedUnfairLock(initialState: [String: Answer]())

    static func serve(path: String, status: Int, body: Data) {
        answers.withLock { $0[path] = Answer(status: status, body: body) }
    }

    static func repository() -> LiveBookDetailRepository {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StartRouteURLProtocol.self]
        let client = APIClient(
            baseURL: URL(string: "https://api.chapterflow.test")!,
            tokenProvider: StaticStartToken(),
            session: URLSession(configuration: configuration),
            maxRetries: 0,
            retryBaseDelay: .zero
        )
        return LiveBookDetailRepository(client: client)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let answer = Self.answers.withLock { $0[url.path] } ?? Answer(status: 404, body: Data())
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct StaticStartToken: TokenProviding {
    func validToken() async throws -> String? { "start-seam-token" }
    func refresh() async throws { throw AppError.unauthenticated }
    func stepUp() async throws { throw AppError.unauthenticated }
    func reportSessionError(_ error: AppError) async {}
}
