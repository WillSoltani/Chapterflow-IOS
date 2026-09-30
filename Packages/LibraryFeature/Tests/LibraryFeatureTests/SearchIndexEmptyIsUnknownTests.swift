import Foundation
import SwiftData
import Testing
import CoreKit
import Models
import Networking
import Persistence
@testable import LibraryFeature

// MARK: - Deployed search-index bodies

/// `GET /book/search-index` bodies exactly as the deployed backend produces them.
enum DeployedSearchIndex {

    /// A published index: a bare array of `SearchDocument`s
    /// (`lib/search-types.ts:2-14`) in the order
    /// `admin/books/[bookId]/versions/[version]/publish/search-index-builder.ts:58-168`
    /// writes them: a `book` document (:62-71), then per chapter a `chapter`
    /// document (:118-129, `chapterNumber` + `chapterTitle`, no `chapterId`)
    /// followed by its `takeaway` (:138-149) and `example` (:158-169) documents.
    /// Book ids match `Fixtures.books` so Spotlight can pair them with the catalog.
    static let documents = Data("""
    [
      {"id":"book:b-atomic-habits","type":"book","bookId":"b-atomic-habits","bookTitle":"Atomic Habits","author":"James Clear","text":"Atomic Habits by James Clear","tags":["habits"],"categories":["Productivity"]},
      {"id":"chapter:b-atomic-habits:1","type":"chapter","bookId":"b-atomic-habits","bookTitle":"Atomic Habits","author":"James Clear","chapterNumber":1,"chapterTitle":"The Surprising Power of Atomic Habits","text":"The Surprising Power of Atomic Habits Atomic Habits","tags":["habits"],"categories":["Productivity"]},
      {"id":"takeaway:b-atomic-habits:1:2","type":"takeaway","bookId":"b-atomic-habits","bookTitle":"Atomic Habits","author":"James Clear","chapterNumber":1,"chapterTitle":"The Surprising Power of Atomic Habits","text":"Small improvements compound into identity change.","tags":["habits"],"categories":["Productivity"]},
      {"id":"chapter:b-atomic-habits:2","type":"chapter","bookId":"b-atomic-habits","bookTitle":"Atomic Habits","author":"James Clear","chapterNumber":2,"chapterTitle":"How Your Habits Shape Your Identity","text":"How Your Habits Shape Your Identity Atomic Habits","tags":["habits"],"categories":["Productivity"]},
      {"id":"example:b-atomic-habits:2:4","type":"example","bookId":"b-atomic-habits","bookTitle":"Atomic Habits","author":"James Clear","chapterNumber":2,"chapterTitle":"How Your Habits Shape Your Identity","text":"The runner A vote for being a runner.","tags":["habits"],"categories":["Productivity"]},
      {"id":"book:b-deep-work","type":"book","bookId":"b-deep-work","bookTitle":"Deep Work","author":"Cal Newport","text":"Deep Work by Cal Newport","tags":["focus"],"categories":["Productivity"]},
      {"id":"chapter:b-deep-work:1","type":"chapter","bookId":"b-deep-work","bookTitle":"Deep Work","author":"Cal Newport","chapterNumber":1,"chapterTitle":"Deep Work Is Valuable","text":"Deep Work Is Valuable Deep Work","tags":["focus"],"categories":["Productivity"]},
      {"id":"chapter:b-deep-work:2","type":"chapter","bookId":"b-deep-work","bookTitle":"Deep Work","author":"Cal Newport","chapterNumber":2,"chapterTitle":"Deep Work Is Rare","text":"Deep Work Is Rare Deep Work","tags":["focus"],"categories":["Productivity"]}
    ]
    """.utf8)

    /// What the route answers on an empty OR failed S3 read
    /// (`app/app/api/book/search-index/route.ts:42-47`): `NextResponse.json([])`.
    static let degraded = Data("[]".utf8)

    /// The canonical empty envelope the hermetic XCUI stub serves
    /// (`ChapterFlow/TestSupport/CFStubRoutes.swift`, `searchIndex`).
    static let canonicalEmpty = Data(#"{"books":[]}"#.utf8)

    static func decodedDocuments() throws -> SearchIndexResponse {
        try JSONCoding.decoder.decode(SearchIndexResponse.self, from: documents)
    }
}

// MARK: - The repository never stores an empty index

/// SEARCH-EMPTY: the deployed route cannot tell "the index is empty" from "the
/// index could not be read"; both are `200 []`. An empty index is therefore
/// unknown, and unknown never replaces a good cached index.
@Suite("Search index — an empty index is unknown (repository)")
struct SearchIndexEmptyIsUnknownRepositoryTests {

    private static func container() throws -> ModelContainer {
        let schema = Schema([CachedKeyValue.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelStoreOpener.open(for: schema, configurations: [configuration])
    }

    private static func repository(
        _ client: MockAPIClient, _ container: ModelContainer, online: Bool
    ) -> LiveLibraryRepository {
        LiveLibraryRepository(client: client, container: container, isConnected: { online })
    }

    /// The index an offline read serves, i.e. what the disk cache holds.
    private static func cachedBookIds(_ client: MockAPIClient, _ container: ModelContainer) async -> [String]? {
        try? await repository(client, container, online: false).loadSearchIndex().value.books.map(\.bookId)
    }

    private static func searchIndexRequests(_ client: MockAPIClient) async -> Int {
        await client.recordedEndpoints.filter { $0.path == "/book/search-index" }.count
    }

    @Test("a 200 [] revalidation leaves a non-empty cached index untouched")
    func degradedRevalidationKeepsCache() async throws {
        let container = try Self.container()
        let client = MockAPIClient()
        await client.setStub(.success(DeployedSearchIndex.documents), for: "/book/search-index")
        let repo = Self.repository(client, container, online: true)
        _ = try await repo.loadSearchIndex()
        #expect(await Self.cachedBookIds(client, container) == ["b-atomic-habits", "b-deep-work"])

        // The backend's S3 read now fails; the route degrades to `200 []`.
        await client.setStub(.success(DeployedSearchIndex.degraded), for: "/book/search-index")
        let served = try await repo.loadSearchIndex()
        #expect(served.value.books.count == 2, "the cached index is served while revalidating")

        // Let the background revalidation land: it has been answered once the
        // request is recorded, and its store (if any) follows immediately.
        await waitUntil(timeout: .seconds(5)) { await Self.searchIndexRequests(client) == 2 }
        #expect(await Self.searchIndexRequests(client) == 2)
        for _ in 0..<50 {
            if await Self.cachedBookIds(client, container) != ["b-atomic-habits", "b-deep-work"] { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(
            await Self.cachedBookIds(client, container) == ["b-atomic-habits", "b-deep-work"],
            "a 200 [] replaced the cached index"
        )
    }

    @Test("a 200 [] with no cache is returned but never stored")
    func degradedFirstLoadIsNotStored() async throws {
        let container = try Self.container()
        let client = MockAPIClient()
        await client.setStub(.success(DeployedSearchIndex.degraded), for: "/book/search-index")

        let payload = try await Self.repository(client, container, online: true).loadSearchIndex()
        #expect(payload.value.books.isEmpty)

        // Offline with nothing stored fails closed, instead of serving `[]` as a cache.
        #expect(await Self.cachedBookIds(client, container) == nil, "a 200 [] was stored as the cache")
    }

    @Test("a stored empty envelope is not served as a cache")
    func storedEmptyIndexIsNotACache() async throws {
        let container = try Self.container()
        let ctx = ModelContext(container)
        ctx.insert(CachedKeyValue(
            key: "library.searchIndex.v1",
            value: try #require(String(bytes: DeployedSearchIndex.canonicalEmpty, encoding: .utf8))))
        try ctx.save()
        let client = MockAPIClient()
        await client.setStub(.success(DeployedSearchIndex.documents), for: "/book/search-index")

        #expect(await Self.cachedBookIds(client, container) == nil, "an empty stored index was served")

        // Online, the empty row does not short-circuit the fetch either.
        let payload = try await Self.repository(client, container, online: true).loadSearchIndex()
        #expect(payload.origin == .network)
        #expect(payload.value.books.map(\.bookId) == ["b-atomic-habits", "b-deep-work"])
    }
}

// MARK: - Search never turns [] into a verdict

@Suite("Search index — an empty index is unknown (search model)")
@MainActor
struct SearchIndexEmptyIsUnknownModelTests {

    private static let catalogJSON = Data("""
    {"books":[{"bookId":"b-catalog-only","title":"Catalog Only","author":"Fallback Author","categories":["Reference"],"tags":[],"variantFamily":"emh"}]}
    """.utf8)

    private static func liveModel(index body: Data) async throws -> (SearchModel, MockAPIClient) {
        let schema = Schema([CachedKeyValue.self])
        let container = try ModelStoreOpener.open(
            for: schema,
            configurations: [ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)])
        let client = MockAPIClient()
        await client.setStub(.success(body), for: "/book/search-index")
        await client.setStub(.success(catalogJSON), for: "/book/books")
        let repo = LiveLibraryRepository(client: client, container: container, isConnected: { true })
        return (model(repo), client)
    }

    private static func model(_ repository: any LibraryRepository) -> SearchModel {
        SearchModel(
            repository: repository,
            kvStore: KeyValueStore(defaults: UserDefaults(suiteName: UUID().uuidString) ?? .standard),
            debounceInterval: .zero
        )
    }

    @Test(
        "with no cache, [] falls back to the catalog and a catalog title is found",
        arguments: [DeployedSearchIndex.degraded, DeployedSearchIndex.canonicalEmpty]
    )
    func emptyIndexFallsBackToCatalog(body: Data) async throws {
        let (model, client) = try await Self.liveModel(index: body)

        await model.fetch()
        model.applyQueryNow("Catalog Only")

        #expect(await client.recordedEndpoints.contains { $0.path == "/book/books" },
                "the catalog fallback never ran")
        #expect(model.bookResults.map(\.book.bookId) == ["b-catalog-only"])
        #expect(!model.isShowingNoResults, "a no-results verdict was built on []")
        #expect(model.loadState == .loaded)
    }

    @Test("an [] answer never replaces an index already on screen")
    func emptyAnswerKeepsCommittedIndex() async {
        let repo = GatedSearchRepository(index: SearchFixtures.index)
        let model = Self.model(repo)
        await model.fetch()
        model.applyQueryNow("atomic")
        #expect(model.bookResults.map(\.book.bookId) == ["b-atomic-habits"])

        await repo.setIndex(SearchIndexResponse(books: []))
        await model.fetch()
        model.applyQueryNow("deep")

        #expect(model.isIndexReady)
        #expect(model.bookResults.map(\.book.bookId) == ["b-deep-work"], "[] replaced the committed index")
        #expect(model.chapterResults.isEmpty)
        #expect(!model.isShowingNoResults)
    }

    @Test("[] with no catalog either is an error, never a no-results verdict")
    func emptyIndexAndFailedCatalogIsAnError() async {
        let repo = GatedSearchRepository(
            index: SearchIndexResponse(books: []),
            catalogError: .server(code: "internal", message: "boom", requestId: nil)
        )
        let model = Self.model(repo)

        await model.fetch()
        if case .error = model.loadState {} else {
            Issue.record("expected the error treatment, got \(model.loadState)")
        }
        model.applyQueryNow("Catalog Only")

        #expect(!model.isIndexReady, "[] was committed as a ready index")
        #expect(!model.isShowingNoResults)
    }
}
