import CoreKit
import Foundation
import Fixtures
import Models
import Networking
import Persistence
import SwiftData
import Testing
import os
@testable import LibraryFeature

// H5 (CR2-unaudited-surfaces-and-residual-contract-05, client half; invariants 40-43).
//
// The contract is W1-BE-NOTEBOOK's, read at backend `f6c776d` (the owning branch is
// the authority, preamble §12):
//   chapters/[chapterNumber]/route.ts:31-56 and quiz/route.ts:65-92 — `?prefetch=1`
//     skips `ensureUserBookStarted` and calls `assertReadOnlyBookAccess`;
//   _lib/ensure-book-started-core.ts:131-143 — `1`/`true` select it, any other value
//     than `0`/`false` is 400 `invalid_input`;
//   _lib/ensure-book-started-core.ts:111-120 — the refusals, verbatim below;
//   lib/api/error-envelope.ts:43-67 — the `{"error":{code,message,requestId}}` envelope.
// The deployed server (`ef6f6a7ee`) ignores the parameter, so the no-cursor-move
// guarantee starts at the W8 backend deploy.
@MainActor
@Suite("Downloads read in the read-only prefetch mode", .serialized)
struct DownloadPrefetchModeTests {

    nonisolated static let account = "account-a"
    nonisolated static let prefetchOne = [URLQueryItem(name: "prefetch", value: "1")]

    /// `ensure-book-started-core.ts:112` through `error-envelope.ts:55-66`.
    nonisolated static let bookNotStartedBody = #"{"error":{"code":"book_not_started","message":"Open this book before downloading its chapters.","requestId":"req-h5-1"}}"#
    /// `ensure-book-started-core.ts:117`.
    nonisolated static let bookNotUnlockedBody = #"{"error":{"code":"book_not_unlocked","message":"Unlock this book before downloading its chapters.","requestId":"req-h5-2"}}"#
    /// `ensure-book-started-core.ts:120`.
    nonisolated static let chapterLockedBody = #"{"error":{"code":"chapter_locked","message":"This chapter is locked.","requestId":"req-h5-3"}}"#
    /// `ensure-book-started-core.ts:138-142`: a prefetch value the route does not accept.
    nonisolated static let invalidInputBody = #"{"error":{"code":"invalid_input","message":"prefetch must be given once as 1, true, 0 or false.","requestId":"req-h5-4"}}"#

    static func isChapterOrQuizGet(_ endpoint: Endpoint) -> Bool {
        endpoint.path.range(of: #"/chapters/\d+(/quiz)?$"#, options: .regularExpression) != nil
    }

    // MARK: - Q. Every background read sends prefetch=1

    @Test("an explicit download and a background prefetch pass send prefetch=1 on every chapter and quiz GET")
    func downloadAndBackgroundPrefetchSendPrefetchOne() async throws {
        let stack = try await DownloadDeployedPlanTests.makeStack(namespace: "h5-download-\(UUID().uuidString)")
        let outcome = await DownloadDeployedPlanTests.run(stack)
        #expect(outcome.completed, "the download failed: \(outcome.failure ?? "")")
        let downloadReads = await stack.api.recordedEndpoints.filter(Self.isChapterOrQuizGet)
        // Two chapters, each a chapter GET and a quiz GET.
        #expect(downloadReads.count == 4)
        #expect(downloadReads.allSatisfy { $0.query == Self.prefetchOne }, "\(downloadReads.map(\.query))")
        await stack.manager.cancelAll()

        let prefetch = try await BackgroundPrefetchHarness.make(serving: .mock)
        let prefetched = await prefetch.manager.prefetchNextChaptersTallied(userId: Self.account)
        #expect(prefetched == BackgroundPrefetchTally(prefetched: 1, refused: 0, failed: 0))
        let prefetchReads = await prefetch.mock.recordedEndpoints.filter(Self.isChapterOrQuizGet)
        #expect(prefetchReads.map(\.path) == [
            "/book/books/\(BackgroundPrefetchHarness.bookId)/chapters/3",
            "/book/books/\(BackgroundPrefetchHarness.bookId)/chapters/3/quiz",
        ])
        #expect(prefetchReads.allSatisfy { $0.query == Self.prefetchOne })
    }

    @Test("the reader's own chapter open and quiz open never carry prefetch")
    func readerAndQuizOpenNeverSendPrefetch() {
        let opens = [
            Endpoints.getChapter(bookId: "b", n: 2),
            Endpoints.getChapter(bookId: "b", n: 2, mode: "deep"),
            Endpoints.getQuiz(bookId: "b", n: 2),
            Endpoints.getQuiz(bookId: "b", n: 2, tone: "direct"),
        ]
        for open in opens {
            #expect(!open.query.contains { $0.name == "prefetch" }, "\(open.path) \(open.query)")
        }
        #expect(Endpoints.getChapterForDownload(bookId: "b", chapterNumber: 2).query == Self.prefetchOne)
        #expect(Endpoints.getQuizForDownload(bookId: "b", chapterNumber: 2).query == Self.prefetchOne)
    }

    /// The flag is set only by the two download factories; the only callers of
    /// those factories are the download files; the reader's and the quiz's opens
    /// are the only callers of the recording reads; and the background prefetch
    /// reaches the server only through `downloadChapter`.
    @Test("source guard: only the download factories set prefetch, and every background read goes through them")
    func onlyTheDownloadFactoriesSetPrefetch() throws {
        let packages = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = try SourceScan.swiftSources(under: packages)
        #expect(sources.count > 100, "the scan found \(sources.count) source files: it did not run")

        func files(containing needle: String) -> [String] {
            sources.filter { $0.text.contains(needle) }.map(\.relativePath).sorted()
        }
        #expect(files(containing: #"name: "prefetch""#) == ["Networking/Sources/Networking/Endpoint+Downloads.swift"])
        #expect(files(containing: "downloadPrefetchQuery") == ["Networking/Sources/Networking/Endpoint+Downloads.swift"])
        #expect(files(containing: "getChapterForDownload(") == [
            "LibraryFeature/Sources/LibraryFeature/Download/DownloadManager+Orchestration.swift",
            "Networking/Sources/Networking/Endpoint+Downloads.swift",
        ])
        #expect(files(containing: "getQuizForDownload(") == [
            "LibraryFeature/Sources/LibraryFeature/Download/DownloadManager+Orchestration.swift",
            "Networking/Sources/Networking/Endpoint+Downloads.swift",
        ])
        #expect(files(containing: "Endpoints.getChapter(") == [
            "ReaderFeature/Sources/ReaderFeature/Repository/LiveReaderRepository.swift",
        ])
        #expect(files(containing: "Endpoints.getQuiz(") == [
            "QuizFeature/Sources/QuizFeature/Repository/LiveQuizRepository.swift",
        ])
        let prefetch = try #require(sources.first {
            $0.relativePath == "LibraryFeature/Sources/LibraryFeature/Download/DownloadManager+BackgroundPrefetch.swift"
        })
        #expect(!prefetch.text.contains("apiClient"), "the background prefetch must reach the server only through downloadChapter")
        #expect(prefetch.text.contains("try await downloadChapter("))
    }

    // MARK: - R. Refusals end honestly, once, never as offline

    @Test(
        "an explicit download refused by the read-only mode ends with the reason, after one request, and is never retried",
        arguments: [
            (bookNotStartedBody, DownloadRefusal.bookNotStarted),
            (bookNotUnlockedBody, DownloadRefusal.bookNotUnlocked),
            (chapterLockedBody, DownloadRefusal.chapterLocked),
            (invalidInputBody, DownloadRefusal.requestRejected),
        ]
    )
    func notStartedAndNotUnlockedEndHonestlyWithoutRetry(body: String, expected: DownloadRefusal) async throws {
        let bookId = "h5-refused-\(UUID().uuidString)"
        let status = expected == .requestRejected ? 400 : 403
        let stack = try await RefusalHarness.make(bookId: bookId) { routes in
            routes.serve("/book/books/\(bookId)/chapters/1", status: status, body: body)
        }

        var failure: String?
        var completed = false
        for await event in await stack.manager.downloadBook(bookId: bookId, userId: Self.account) {
            if case .failed(let message) = event.phase { failure = message }
            if case .complete = event.phase { completed = true }
        }
        #expect(!completed)
        let expectedCopy = try #require(expected.errorDescription)
        #expect(failure == expectedCopy)
        #expect(failure != AppError.offline.errorDescription)
        #expect(failure != DownloadError.wifiRequired.errorDescription)

        // Nothing re-runs a refused download: the run left it failed, not interrupted.
        await stack.manager.resumeInterruptedDownloads(userId: Self.account)
        let requests = RefusalRoutes.shared.requests(under: "/book/books/\(bookId)")
        let chapterReads = requests.filter { $0.path.hasSuffix("/chapters/1") }
        #expect(chapterReads.count == 1, "sent \(requests.map(\.path))")
        #expect(chapterReads.allSatisfy { $0.query == "prefetch=1" })
        #expect(!requests.contains { $0.path.hasSuffix("/quiz") || $0.path.hasSuffix("/audio") })
        // Never compensated for by a request that starts the book.
        #expect(!RefusalRoutes.shared.requests(under: "/book/me").contains { $0.path.contains(bookId) })
        await stack.manager.cancelAll()
    }

    @Test("a quiz refusal is the server's word about the chapter, not 'no quiz'")
    func quizRefusalPropagates() async throws {
        let bookId = "h5-quiz-refused-\(UUID().uuidString)"
        let stack = try await RefusalHarness.make(bookId: bookId) { routes in
            let chapter = try DownloadDeployedPlanTests.chapterResponse(number: 1, unlockedThrough: 1)
            routes.serve("/book/books/\(bookId)/chapters/1", status: 200, body: try JSONCoding.encoder.encode(chapter))
            routes.serve("/book/books/\(bookId)/chapters/1/quiz", status: 403, body: Self.bookNotUnlockedBody)
        }
        var failure: String?
        for await event in await stack.manager.downloadBook(bookId: bookId, userId: Self.account) {
            if case .failed(let message) = event.phase { failure = message }
        }
        #expect(failure == DownloadRefusal.bookNotUnlocked.errorDescription)
        let quizReads = RefusalRoutes.shared.requests(under: "/book/books/\(bookId)").filter { $0.path.hasSuffix("/quiz") }
        #expect(quizReads.count == 1)
        await stack.manager.cancelAll()
    }

    @Test("a background prefetch skips a refused chapter with one request and stores nothing")
    func backgroundPrefetchSkipsRefusedBooksWithoutRetry() async throws {
        let harness = try await BackgroundPrefetchHarness.make(serving: .refusal(Self.bookNotStartedBody))
        let tally = await harness.manager.prefetchNextChaptersTallied(userId: Self.account)

        // Counted as a refusal (the one count-only line), never as a failed
        // prefetch with its own per-book warning.
        #expect(tally == BackgroundPrefetchTally(prefetched: 0, refused: 1, failed: 0))

        let requests = RefusalRoutes.shared.requests(under: "/book/books/\(harness.bookIdServed)")
        #expect(requests.map(\.path) == ["/book/books/\(harness.bookIdServed)/chapters/3"])
        #expect(requests.allSatisfy { $0.query == "prefetch=1" })
        #expect(!RefusalRoutes.shared.requests(under: "/book/me").contains { $0.path.contains(harness.bookIdServed) })
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        let cached = try await bg.isChapterCached(bookId: harness.bookIdServed, chapterNumber: 3, userId: Self.account)
        #expect(!cached)
    }

    @Test("only a bare 403 on these GETs reads as not-unlocked; other errors are not refusals")
    func refusalClassification() {
        #expect(DownloadRefusal(readOnlyReadError: AppError.forbidden) == .bookNotUnlocked)
        #expect(DownloadRefusal(readOnlyReadError: AppError.offline) == nil)
        #expect(DownloadRefusal(readOnlyReadError: AppError.notFound) == nil)
        #expect(DownloadRefusal(readOnlyReadError: AppError.server(
            code: "account_deleted", message: "", requestId: nil, refusal: .forbidden
        )) == nil)
        #expect(DownloadRefusal(readOnlyReadError: AppError.server(
            code: "internal", message: "", requestId: nil
        )) == nil)
        #expect(DownloadRefusal(readOnlyReadError: CancellationError()) == nil)
    }

    // W6-STORE-INTEGRITY (V5-19, red-team D): the typed 403 `book_not_unlocked`
    // (`_lib/ensure-book-started-core.ts:117` at backend f6c776d) is the unlock
    // refusal itself, and the plan route's typed `pro_required` is not a
    // download refusal at all. The bare-403 inference above stays until the W8 deploy.
    @Test("a typed book_not_unlocked is the unlock refusal; a typed pro_required is not a download refusal")
    func typedBookNotUnlockedIsTheUnlockRefusal() {
        #expect(DownloadRefusal(readOnlyReadError: AppError.server(
            code: "book_not_unlocked",
            message: "Unlock this book before downloading its chapters.",
            requestId: "req-typed4xx000000001",
            refusal: .forbidden
        )) == .bookNotUnlocked)
        #expect(DownloadRefusal(readOnlyReadError: AppError.server(
            code: "pro_required",
            message: "Audio mode requires a Pro subscription",
            requestId: "req-typed4xx000000001",
            refusal: .forbidden
        )) == nil)
        // The same codes without the 403 refusal are not refusals.
        #expect(DownloadRefusal(readOnlyReadError: AppError.server(
            code: "book_not_unlocked", message: "", requestId: nil
        )) == nil)
    }
}

// MARK: - A real APIClient over recorded routes

/// Serves per-path answers through a real `APIClient`, so the 403 and 400 bodies
/// above go through the production `ErrorEnvelope` mapping, and records each
/// request's path and query.
final class RefusalRoutes: @unchecked Sendable {
    static let shared = RefusalRoutes()

    struct Request: Sendable {
        let path: String
        let query: String?
    }

    private struct State {
        var answers: [String: (status: Int, body: Data)] = [:]
        var requests: [Request] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func serve(_ path: String, status: Int, body: String) {
        serve(path, status: status, body: Data(body.utf8))
    }

    func serve(_ path: String, status: Int, body: Data) {
        state.withLock { $0.answers[path] = (status, body) }
    }

    func requests(under prefix: String) -> [Request] {
        state.withLock { $0.requests.filter { $0.path.hasPrefix(prefix) } }
    }

    fileprivate func answer(for url: URL) -> (status: Int, body: Data) {
        state.withLock { state in
            state.requests.append(Request(path: url.path, query: url.query))
            return state.answers[url.path] ?? (404, Data(#"{"error":{"code":"not_found","message":"","requestId":"r"}}"#.utf8))
        }
    }

    func client() -> APIClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RefusalRouteURLProtocol.self]
        return APIClient(
            baseURL: URL(string: "https://api.chapterflow.test")!,
            tokenProvider: RefusalRouteToken(),
            session: URLSession(configuration: configuration),
            // The production retry budget stays on: a refusal must not spend it.
            maxRetries: 3,
            retryBaseDelay: .zero
        )
    }
}

final class RefusalRouteURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let answer = RefusalRoutes.shared.answer(for: url)
        let response = HTTPURLResponse(
            url: url, statusCode: answer.status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )
        if let response { client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed) }
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct RefusalRouteToken: TokenProviding {
    func validToken() async throws -> String? { "h5-token" }
    func refresh() async throws { throw AppError.unauthenticated }
    func stepUp() async throws { throw AppError.unauthenticated }
    func reportSessionError(_ error: AppError) async {}
}

// MARK: - Harnesses

@MainActor
enum RefusalHarness {
    struct Stack {
        let manager: DownloadManager
        let resources: AccountPersistenceResources
    }

    /// A two-chapter book (unlocked through 1 as far as the device knows) whose
    /// manifest the real client serves; `routes` adds the chapter answers.
    static func make(bookId: String, routes: (RefusalRoutes) throws -> Void) async throws -> Stack {
        let root = FileManager.default.temporaryDirectory.appending(path: "DownloadPrefetchMode-\(UUID().uuidString)")
        let resources = try await InMemoryAccountPersistenceLoader(root: root)
            .load(storageNamespace: "h5-\(UUID().uuidString)")
        let preferences = AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard, keyPrefix: "h5.")
        preferences.downloadOverWifiOnly = false
        preferences.downloadStorageLimitGB = 0
        let manifest = BookManifest(
            bookId: bookId, title: "Refused Book", author: "Tester", categories: [], tags: [],
            cover: nil, variantFamily: .unknown(""),
            chapters: [1, 2].map {
                BookManifestChapter(
                    chapterId: "ch-\($0)", number: $0, title: "Chapter \($0)",
                    readingTimeMinutes: 5, chapterKey: nil, quizKey: nil
                )
            }
        )
        RefusalRoutes.shared.serve("/book/books/\(bookId)", status: 200, body: try JSONCoding.encoder.encode(manifest))
        // Narration is not under test: the plan route refuses, so the run ends on text.
        RefusalRoutes.shared.serve("/book/books/\(bookId)/chapters/1/audio", status: 403, body: #"{"error":{"code":"pro_required","message":"","requestId":"r"}}"#)
        try routes(RefusalRoutes.shared)
        let manager = DownloadManager(
            resources: resources,
            apiClient: RefusalRoutes.shared.client(),
            preferences: preferences,
            segmentSession: WritingSegmentDownloader(),
            downloadOperation: nil,
            isOnWifi: { true }
        )
        return Stack(manager: manager, resources: resources)
    }
}

@MainActor
enum BackgroundPrefetchHarness {
    static let bookId = "h5-prefetch-book"

    enum Serving {
        case mock
        case refusal(String)
    }

    struct Stack {
        let manager: DownloadManager
        let resources: AccountPersistenceResources
        let mock: MockAPIClient
        let bookIdServed: String
    }

    /// A three-chapter book the reader is on chapter 2 of, unlocked through 3.
    static func make(serving: Serving) async throws -> Stack {
        let bookId: String
        switch serving {
        case .mock: bookId = Self.bookId
        case .refusal: bookId = "h5-prefetch-refused-\(UUID().uuidString)"
        }
        let account = DownloadPrefetchModeTests.account
        let root = FileManager.default.temporaryDirectory.appending(path: "DownloadPrefetchBG-\(UUID().uuidString)")
        let resources = try await InMemoryAccountPersistenceLoader(root: root)
            .load(storageNamespace: "h5-bg-\(UUID().uuidString)")
        let preferences = AppPreferences(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard, keyPrefix: "p.")
        preferences.downloadOverWifiOnly = false
        let manifest = BookManifest(
            bookId: bookId, title: "Prefetch Book", author: "Tester", categories: [], tags: [],
            cover: nil, variantFamily: .unknown(""),
            chapters: (1...3).map {
                BookManifestChapter(
                    chapterId: "ch-h5-\($0)", number: $0, title: "Chapter \($0)",
                    readingTimeMinutes: 5, chapterKey: nil, quizKey: nil
                )
            }
        )
        let context = ModelContext(resources.controller.container)
        context.insert(try CachedManifest.from(manifest, userId: account))
        context.insert(CachedBookState(
            rowId: "\(account):\(bookId)", userId: account, bookId: bookId,
            dataJSON: #"{"state":{"currentChapterId":"ch-h5-2","completedChapterIds":["ch-h5-1"],"#
                + #""unlockedChapterIds":["ch-h5-1","ch-h5-2","ch-h5-3"],"chapterScores":{},"#
                + #""chapterCompletedAt":{},"lastReadChapterId":"ch-h5-2","lastOpenedAt":"2024-01-16T09:00:00.000Z"}}"#
        ))
        context.insert(try CachedProgress.from(
            try DownloadDeployedPlanTests.chapterResponse(number: 2, unlockedThrough: 3).progress,
            userId: account, bookId: bookId
        ))
        try context.save()

        let mock = MockAPIClient()
        let client: any APIClientProtocol
        switch serving {
        case .mock:
            try await mock.setStub(
                DownloadDeployedPlanTests.chapterResponse(number: 3, unlockedThrough: 3),
                for: "/book/books/\(bookId)/chapters/3"
            )
            try await mock.setStub(Fixtures.quizSession, for: "/book/books/\(bookId)/chapters/3/quiz")
            client = mock
        case .refusal(let body):
            RefusalRoutes.shared.serve("/book/books/\(bookId)/chapters/3", status: 403, body: body)
            client = RefusalRoutes.shared.client()
        }
        let manager = DownloadManager(
            resources: resources, apiClient: client, preferences: preferences,
            segmentSession: WritingSegmentDownloader(), downloadOperation: nil,
            isOnWifi: { true }
        )
        return Stack(manager: manager, resources: resources, mock: mock, bookIdServed: bookId)
    }
}

/// Every production Swift source under `Packages/*/Sources`.
enum SourceScan {
    struct File {
        let relativePath: String
        let text: String
    }

    static func swiftSources(under packages: URL) throws -> [File] {
        let manager = FileManager.default
        var files: [File] = []
        for package in try manager.contentsOfDirectory(atPath: packages.path).sorted() {
            let sources = packages.appending(path: package).appending(path: "Sources")
            guard let walker = manager.enumerator(atPath: sources.path) else { continue }
            while let relative = walker.nextObject() as? String {
                guard relative.hasSuffix(".swift") else { continue }
                let url = sources.appending(path: relative)
                files.append(File(
                    relativePath: "\(package)/Sources/\(relative)",
                    text: try String(contentsOf: url, encoding: .utf8)
                ))
            }
        }
        return files
    }
}
