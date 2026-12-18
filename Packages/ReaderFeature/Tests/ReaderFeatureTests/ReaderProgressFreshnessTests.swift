import Foundation
import SwiftData
import Testing
import CoreKit
import Models
import Networking
import Persistence
@testable import ReaderFeature

// MARK: - Reader progress freshness (READER-PROGRESS)

/// The reader opens a cached chapter immediately and, online, revalidates it with
/// the one `GET /book/books/{id}/chapters/{n}` that open makes
/// (`app/app/api/book/books/[bookId]/chapters/[chapterNumber]/route.ts:59-83`,
/// body `{ chapter, progress: { currentChapterNumber, unlockedThroughChapterNumber,
/// completedChapters } }`). Two defects lived on that path:
///
/// - the background answer's progress was thrown away, so a quiz pass the server
///   recorded stayed "not complete" until the chapter was reopened;
/// - a cached chapter with no cached progress was given a made-up one
///   (`currentChapterNumber = n`), which told the reader chapter `n`'s forward
///   cursor PATCH had already been sent, so it never was.
///
/// These tests drive the production `LiveReaderRepository` over an in-memory
/// store, with the server played by a mock client.
@Suite("Reader progress freshness", .serialized)
@MainActor
struct ReaderProgressFreshnessTests {

    private static let bookId = "test-book"
    private static let accountID = "account-a"

    // MARK: - Helpers

    private static func container() throws -> ModelContainer {
        let schema = Schema(PersistenceSchemaV8.models)
        return try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
    }

    /// The preview chapter the fake serves, renumbered to `n`.
    private static func chapter(_ n: Int) async throws -> Chapter {
        let base = try await FakeReaderRepository().getChapter(bookId: bookId, n: n, mode: nil).chapter
        var object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(base)) as? [String: Any])
        object["number"] = n
        object["chapterId"] = "ch-\(n)"
        return try JSONDecoder().decode(Chapter.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func progress(current: Int, unlocked: Int, completed: [Int]) -> BookProgress {
        BookProgress(
            currentChapterNumber: current, unlockedThroughChapterNumber: unlocked,
            completedChapters: completed, bestScoreByChapter: [:], preferredVariant: nil, progressRev: nil)
    }

    private static func chapterPath(_ n: Int) -> String {
        Endpoints.getChapter(bookId: bookId, n: n).path
    }

    /// Writes a cached chapter row (and, optionally, a cached progress row) the
    /// way `LiveReaderRepository.cacheChapterResponse` does.
    private static func seed(_ container: ModelContainer, chapter: Chapter, progress: BookProgress?) throws {
        let ctx = ModelContext(container)
        ctx.insert(CachedChapter(
            rowId: CachedChapter.makeRowId(userId: accountID, bookId: bookId, number: chapter.number),
            userId: accountID, bookId: bookId, number: chapter.number,
            dataJSON: try #require(String(bytes: try JSONEncoder().encode(chapter), encoding: .utf8))))
        if let progress {
            ctx.insert(CachedProgress(
                rowId: "\(accountID):\(bookId)", userId: accountID, bookId: bookId,
                dataJSON: try #require(String(bytes: try JSONEncoder().encode(progress), encoding: .utf8))))
        }
        try ctx.save()
    }

    private static func repository(
        _ client: any APIClientProtocol, _ container: ModelContainer,
        online: Bool, permit: SessionWorkPermit
    ) -> LiveReaderRepository {
        LiveReaderRepository(
            client: client,
            store: KeyValueStore(defaults: UserDefaults(suiteName: "freshness.\(UUID().uuidString)")!),
            container: container,
            isConnected: { online },
            accountID: accountID,
            workPermit: permit
        )
    }

    private static func model(
        _ repository: any ReaderRepository, chapter n: Int, online: Bool, permit: SessionWorkPermit
    ) -> ReaderModel {
        let model = ReaderModel(
            bookId: bookId,
            chapterNumber: n,
            variantFamily: .emh,
            repository: repository,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "freshness.\(UUID().uuidString)")),
            workPermit: permit,
            isConnected: { online }
        )
        model.scrollSaveDelay = .zero
        return model
    }

    private static func waitForLoaded(_ model: ReaderModel) async {
        await waitUntil(timeout: .seconds(5)) {
            if case .loaded = model.phase { return true }
            return false
        }
    }

    private static func pendingCursorMutations(_ container: ModelContainer) throws -> [PendingMutation] {
        try ModelContext(container).fetch(FetchDescriptor<PendingMutation>())
            .filter { $0.kindRaw == MutationKind.progressCursor.rawValue }
    }

    // MARK: - O. Fresh progress is published

    @Test("online, cached progress says not complete, server says complete → isKnowledgeComplete becomes true without reopening")
    func serverCompletionReachesTheOpenReader() async throws {
        let container = try Self.container()
        let permit = SessionWorkPermit()
        let chapter = try await Self.chapter(2)
        try Self.seed(container, chapter: chapter,
                      progress: Self.progress(current: 2, unlocked: 2, completed: [1]))
        let client = MockAPIClient()
        // The quiz for chapter 2 was passed on the server since the cache was written.
        try await client.setStub(
            ChapterResponse(chapter: chapter, progress: Self.progress(current: 3, unlocked: 3, completed: [1, 2])),
            for: Self.chapterPath(2))
        let repo = Self.repository(client, container, online: true, permit: permit)
        let model = Self.model(repo, chapter: 2, online: true, permit: permit)

        model.load()
        await Self.waitForLoaded(model)
        await waitUntil(timeout: .seconds(5)) { model.isKnowledgeComplete }

        #expect(model.isKnowledgeComplete, "the server's quiz pass never reached the open reader")
        #expect(model.lastPatchedChapterNumber == 3, "the server cursor was not adopted")
        let chapterGets = await client.recordedEndpoints.filter { $0.path == Self.chapterPath(2) }
        #expect(chapterGets.count == 1, "the open made \(chapterGets.count) chapter GETs; each one moves the server cursor")
    }

    // MARK: - P. No placeholder progress

    @Test("offline, a cached chapter with no progress opens and still sends chapter n's forward cursor PATCH")
    func unknownProgressStillAdvancesOffline() async throws {
        let container = try Self.container()
        let permit = SessionWorkPermit()
        let chapter = try await Self.chapter(3)
        try Self.seed(container, chapter: chapter, progress: nil)
        let client = MockAPIClient()
        let repo = Self.repository(client, container, online: false, permit: permit)
        let model = Self.model(repo, chapter: 3, online: false, permit: permit)

        model.load()
        await Self.waitForLoaded(model)
        #expect(!model.isKnowledgeComplete)
        model.didScrollToBlock(9, blockCount: 10, chapterId: chapter.chapterId)

        await waitUntil(timeout: .seconds(5)) { ((try? Self.pendingCursorMutations(container)) ?? []).count == 1 }
        let queued = try Self.pendingCursorMutations(container)
        #expect(queued.count == 1, "chapter 3's cursor advance was suppressed by made-up progress")
        let chapterGets = await client.recordedEndpoints.filter { $0.path == Self.chapterPath(3) }
        #expect(chapterGets.isEmpty, "an offline open requested the chapter")
    }

    @Test("online, a cached chapter with no progress sends chapter n's forward cursor PATCH")
    func unknownProgressStillAdvancesOnline() async throws {
        let container = try Self.container()
        let permit = SessionWorkPermit()
        let chapter = try await Self.chapter(3)
        try Self.seed(container, chapter: chapter, progress: nil)
        let client = MockAPIClient()
        try await client.setStub(
            ChapterResponse(chapter: chapter, progress: Self.progress(current: 1, unlocked: 3, completed: [1, 2])),
            for: Self.chapterPath(3))
        let repo = Self.repository(client, container, online: true, permit: permit)
        let model = Self.model(repo, chapter: 3, online: true, permit: permit)

        model.load()
        await Self.waitForLoaded(model)
        model.didScrollToBlock(9, blockCount: 10, chapterId: chapter.chapterId)

        let cursorPath = try Endpoints.patchBookCursor(bookId: Self.bookId, chapterId: chapter.chapterId).path
        await waitUntil(timeout: .seconds(5)) {
            await client.recordedEndpoints.contains { $0.method == .patch && $0.path == cursorPath }
        }
        #expect(await client.recordedEndpoints.contains { $0.method == .patch && $0.path == cursorPath },
                "chapter 3's cursor PATCH was never sent")
        let chapterGets = await client.recordedEndpoints.filter { $0.path == Self.chapterPath(3) }
        #expect(chapterGets.count == 1)
    }

    @Test("with no cached progress, the server's progress is what the reader adopts")
    func unknownProgressAdoptsTheServers() async throws {
        let container = try Self.container()
        let permit = SessionWorkPermit()
        let chapter = try await Self.chapter(2)
        try Self.seed(container, chapter: chapter, progress: nil)
        let client = MockAPIClient()
        try await client.setStub(
            ChapterResponse(chapter: chapter, progress: Self.progress(current: 4, unlocked: 4, completed: [1, 2, 3])),
            for: Self.chapterPath(2))
        let repo = Self.repository(client, container, online: true, permit: permit)
        let model = Self.model(repo, chapter: 2, online: true, permit: permit)

        model.load()
        await Self.waitForLoaded(model)
        await waitUntil(timeout: .seconds(5)) { model.isKnowledgeComplete }

        #expect(model.isKnowledgeComplete)
        #expect(model.lastPatchedChapterNumber == 4)
    }

    // MARK: - Late results never land where they no longer belong

    @Test("a late server answer never lands in a reader that was torn down")
    func lateAnswerAfterTeardownIsDropped() async throws {
        let container = try Self.container()
        let permit = SessionWorkPermit()
        let chapter = try await Self.chapter(2)
        try Self.seed(container, chapter: chapter, progress: Self.progress(current: 2, unlocked: 2, completed: [1]))
        let client = ParkingChapterClient(
            path: Self.chapterPath(2),
            answer: ChapterResponse(chapter: chapter, progress: Self.progress(current: 3, unlocked: 3, completed: [1, 2])))
        let repo = Self.repository(client, container, online: true, permit: permit)
        let model = Self.model(repo, chapter: 2, online: true, permit: permit)

        model.load()
        await Self.waitForLoaded(model)
        await client.waitUntilParked()
        model.onDisappear()
        await client.release()
        await client.waitUntilAnswered()
        await Self.settle()

        #expect(!model.isKnowledgeComplete, "a torn-down reader adopted a late answer")
    }

    @Test("a late server answer never lands in a reader whose account scope ended")
    func lateAnswerAfterScopeEndIsDropped() async throws {
        let container = try Self.container()
        let permit = SessionWorkPermit()
        let chapter = try await Self.chapter(2)
        try Self.seed(container, chapter: chapter, progress: Self.progress(current: 2, unlocked: 2, completed: [1]))
        let client = ParkingChapterClient(
            path: Self.chapterPath(2),
            answer: ChapterResponse(chapter: chapter, progress: Self.progress(current: 3, unlocked: 3, completed: [1, 2])))
        let repo = Self.repository(client, container, online: true, permit: permit)
        let model = Self.model(repo, chapter: 2, online: true, permit: permit)

        model.load()
        await Self.waitForLoaded(model)
        await client.waitUntilParked()
        permit.invalidate()
        await client.release()
        await client.waitUntilAnswered()
        await Self.settle()

        #expect(!model.isKnowledgeComplete, "a reader outside its account scope adopted a late answer")
    }

    @Test("a late server answer never lands in a reader that reloaded")
    func lateAnswerAfterReloadIsDropped() async throws {
        let container = try Self.container()
        let permit = SessionWorkPermit()
        let chapter = try await Self.chapter(2)
        try Self.seed(container, chapter: chapter, progress: Self.progress(current: 2, unlocked: 2, completed: [1]))
        let client = ParkingChapterClient(
            path: Self.chapterPath(2),
            answer: ChapterResponse(chapter: chapter, progress: Self.progress(current: 3, unlocked: 3, completed: [1, 2])),
            laterAnswer: ChapterResponse(chapter: chapter, progress: Self.progress(current: 2, unlocked: 2, completed: [1])))
        let repo = Self.repository(client, container, online: true, permit: permit)
        let model = Self.model(repo, chapter: 2, online: true, permit: permit)

        model.load()
        await Self.waitForLoaded(model)
        await client.waitUntilParked()
        // The reader reloads (retry, re-entry): the first open's load is superseded.
        model.load()
        await Self.waitForLoaded(model)
        await client.waitUntilAnswered(count: 1)
        await client.release()
        await client.waitUntilAnswered(count: 2)
        await Self.settle()

        #expect(!model.isKnowledgeComplete, "a superseded load adopted its late answer")
    }

    /// Lets any continuation already resumed by the answer run to completion.
    private static func settle() async {
        for _ in 0..<20 {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

// MARK: - A client that holds the first chapter GET

/// Parks the first request to `path` until ``release()`` and then answers it with
/// `answer`; later requests to `path` answer `laterAnswer` at once. Everything
/// else is not found, as an unconfigured `MockAPIClient` would say.
private actor ParkingChapterClient: APIClientProtocol {
    private let path: String
    private let answer: ChapterResponse
    private let laterAnswer: ChapterResponse?
    private var calls = 0
    private var answered = 0
    private var released = false
    private var parked: CheckedContinuation<Void, Never>?
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(path: String, answer: ChapterResponse, laterAnswer: ChapterResponse? = nil) {
        self.path = path
        self.answer = answer
        self.laterAnswer = laterAnswer
    }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        guard endpoint.path == path else { throw AppError.notFound }
        calls += 1
        let body = calls == 1 ? answer : (laterAnswer ?? answer)
        if calls == 1 && !released {
            await withCheckedContinuation { parked = $0; wake() }
        }
        answered += 1
        wake()
        return try JSONCoding.decoder.decode(T.self, from: JSONCoding.encoder.encode(body))
    }

    func sendData(_ endpoint: Endpoint) async throws -> Data { Data() }

    func release() {
        released = true
        parked?.resume()
        parked = nil
    }

    func waitUntilParked() async {
        while parked == nil { await withCheckedContinuation { waiters.append($0) } }
    }

    func waitUntilAnswered(count: Int = 1) async {
        while answered < count { await withCheckedContinuation { waiters.append($0) } }
    }

    private func wake() {
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}
