import Foundation
import SwiftData
import Testing
import CoreKit
import Models
import Networking
import Persistence
@testable import LibraryFeature

/// Provenance contract for the production repository (WP-SEARCH-01).
///
/// This is the half the model-level suite cannot prove: that an offline read
/// which *succeeds* off the disk cache says so. Without it the search surface's
/// offline state is unreachable in production, because a cache-first repository
/// never throws when it has a cache to serve — the state would only exist for a
/// user who has nothing to show it over.
@Suite("LiveLibraryRepository — cache provenance")
struct LiveLibraryRepositoryProvenanceTests {

    private static func container() throws -> ModelContainer {
        let schema = Schema([CachedKeyValue.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        return try ModelStoreOpener.open(for: schema, configurations: [configuration])
    }

    private static let index = SearchIndexResponse(books: [
        SearchIndexBook(
            bookId: "b-cached", title: "Cached Book", author: "A. Author",
            categories: ["Focus"], tags: [], cover: nil, chapters: []
        ),
    ])

    /// Raw wire shape: `CatalogResponse` decodes lossily and has no
    /// memberwise initializer, so the stub is JSON rather than a value.
    private static let catalogJSON = Data("""
    {"books":[{"bookId":"b-cached","title":"Cached Book","author":"A. Author","categories":["Focus"],"tags":[],"variantFamily":"emh"}]}
    """.utf8)

    private static func client() async throws -> MockAPIClient {
        let client = MockAPIClient()
        try await client.setStub(index, for: "/book/search-index")
        await client.setStub(.success(catalogJSON), for: "/book/books")
        return client
    }

    private static func repository(
        client: MockAPIClient,
        container: ModelContainer,
        online: Bool
    ) -> LiveLibraryRepository {
        LiveLibraryRepository(
            client: client,
            container: container,
            isConnected: { online }
        )
    }

    @Test("a first online load reports network provenance")
    func firstOnlineLoadIsNetwork() async throws {
        let container = try Self.container()
        let repo = Self.repository(client: try await Self.client(), container: container, online: true)

        let payload = try await repo.loadSearchIndex()

        #expect(payload.origin == .network)
        #expect(payload.value.books.map(\.bookId) == ["b-cached"])
    }

    @Test("an offline read served off the warm cache reports offlineCache")
    func offlineReadFromCacheIsLabelled() async throws {
        let container = try Self.container()
        let client = try await Self.client()

        // Warm the disk cache exactly the way a normal online session would.
        let online = Self.repository(client: client, container: container, online: true)
        _ = try await online.loadSearchIndex()

        // The device then loses connectivity. The read still SUCCEEDS.
        let offline = Self.repository(client: client, container: container, online: false)
        let payload = try await offline.loadSearchIndex()

        #expect(payload.value.books.map(\.bookId) == ["b-cached"])
        #expect(
            payload.origin == .offlineCache,
            "an unrevalidated cache served with no network path must not look fresh"
        )
    }

    @Test("an online read off the cache is not labelled offline")
    func onlineReadFromCacheIsNotOffline() async throws {
        let container = try Self.container()
        let client = try await Self.client()
        let repo = Self.repository(client: client, container: container, online: true)

        _ = try await repo.loadSearchIndex()
        let second = try await repo.loadSearchIndex()

        #expect(second.origin == .cache)
    }

    @Test("an offline read with no cache still fails closed")
    func offlineWithoutCacheStillThrows() async throws {
        let container = try Self.container()
        let repo = Self.repository(
            client: try await Self.client(), container: container, online: false
        )

        do {
            _ = try await repo.loadSearchIndex()
            Issue.record("an offline read with no cache must fail closed")
        } catch let error as AppError {
            guard case .offline = error else {
                Issue.record("expected AppError.offline, got \(error)")
                return
            }
        } catch {
            Issue.record("expected AppError.offline, got \(error)")
        }
    }

    @Test("the catalog lane carries the same provenance")
    func catalogProvenanceMatches() async throws {
        let container = try Self.container()
        let client = try await Self.client()

        let online = Self.repository(client: client, container: container, online: true)
        #expect(try await online.loadCatalog().origin == .network)

        let offline = Self.repository(client: client, container: container, online: false)
        let cached = try await offline.loadCatalog()
        #expect(cached.origin == .offlineCache)
        #expect(cached.value.map(\.bookId) == ["b-cached"])
    }

    @Test("getSearchIndex stays behaviour-identical to the provenance read")
    func legacyAccessorUnchanged() async throws {
        let container = try Self.container()
        let repo = Self.repository(
            client: try await Self.client(), container: container, online: true
        )

        let plain = try await repo.getSearchIndex()
        let payload = try await repo.loadSearchIndex()

        #expect(plain.books.map(\.bookId) == payload.value.books.map(\.bookId))
    }

    // MARK: - Pull-to-refresh reaches the origin (CR1-thin-feature-correctness-07)

    private static func catalogRequests(_ client: MockAPIClient) async -> Int {
        await client.recordedEndpoints.filter { $0.path == "/book/books" }.count
    }

    /// A catalog body the origin answers with after the cache was warmed, so a
    /// refresh that returned the cached copy is visible in the value too.
    private static let refreshedCatalogJSON = Data("""
    {"books":[{"bookId":"b-cached","title":"Cached Book","author":"A. Author","categories":["Focus"],"tags":[],"variantFamily":"emh"},{"bookId":"b-new","title":"New Book","author":"B. Author","categories":["Focus"],"tags":[],"variantFamily":"emh"}]}
    """.utf8)

    @Test("refresh with a fresh cache issues GET /book/books, bypassing the HTTP cache, and returns origin .network")
    func refreshWithFreshCacheReachesOrigin() async throws {
        let container = try Self.container()
        let client = try await Self.client()
        let repo = Self.repository(client: client, container: container, online: true)

        // Warm the disk cache; a second cache-first read inside the TTL stays
        // cache-first and sends nothing (invariant 17).
        #expect(try await repo.loadCatalog().origin == .network)
        #expect(try await repo.loadCatalog().origin == .cache)
        #expect(await Self.catalogRequests(client) == 1)

        await client.setStub(.success(Self.refreshedCatalogJSON), for: "/book/books")
        let refreshed = try await repo.refreshCatalog()

        #expect(refreshed.origin == .network)
        #expect(refreshed.value.map(\.bookId) == ["b-cached", "b-new"], "the origin's answer, not the cached one")
        #expect(await Self.catalogRequests(client) == 2, "the refresh reached the client")
        #expect(
            await client.cacheBypassingPaths == ["/book/books"],
            "the refresh must bypass URLCache: /book/books is public, max-age=3600"
        )
        // …and the fresh answer is what the cache-first read serves next.
        #expect(try await repo.loadCatalog().value.map(\.bookId) == ["b-cached", "b-new"])
    }

    @Test("a refused refresh throws and leaves the cached catalog intact")
    func refusedRefreshKeepsCache() async throws {
        let container = try Self.container()
        let client = try await Self.client()
        let repo = Self.repository(client: client, container: container, online: true)
        _ = try await repo.loadCatalog()

        await client.setStub(
            .failure(.server(code: "internal", message: "down", requestId: nil)), for: "/book/books"
        )
        await #expect(throws: AppError.self) { _ = try await repo.refreshCatalog() }

        let after = try await repo.loadCatalog()
        #expect(after.origin == .cache)
        #expect(after.value.map(\.bookId) == ["b-cached"])
    }

    @Test("an offline refresh answers the offline cache, labelled, and sends nothing")
    func offlineRefreshIsLabelledCache() async throws {
        let container = try Self.container()
        let client = try await Self.client()
        _ = try await Self.repository(client: client, container: container, online: true).loadCatalog()

        let offline = Self.repository(client: client, container: container, online: false)
        let payload = try await offline.refreshCatalog()

        #expect(payload.origin == .offlineCache)
        #expect(payload.value.map(\.bookId) == ["b-cached"])
        #expect(await Self.catalogRequests(client) == 1)
        #expect(await client.cacheBypassingPaths.isEmpty)
    }
}
