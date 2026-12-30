import Foundation
import SwiftData
import Models
import Networking
import Persistence
import CoreKit

/// Production ``LibraryRepository`` — cache-first, offline-capable.
///
/// **Read-through cache strategy (stale-while-revalidate)**
/// 1. Serve any cached data immediately (even if stale).
/// 2. If online and the cache is stale, kick off a silent background refresh.
/// 3. If no cached data exists and the device is offline, throw
///    ``AppError/offline`` so the caller can show ``CacheMissView``.
///
/// **Offline is unknown, never empty.** A read this repository cannot satisfy
/// from cache signals ``AppError/offline`` — it never invents a successful
/// empty answer. An empty array returned from here therefore always means "the
/// server says this account has none", which is what callers commit as truth
/// (AGENTS §15: a transient failure never erases cached content).
public actor LiveLibraryRepository: LibraryRepository {

    private let client: any APIClientProtocol
    private let container: ModelContainer?
    /// Point-in-time connectivity check. Production binds this to the shared
    /// ``ReachabilityService``; tests bind it to a literal so the offline
    /// branches are reachable without a real network path.
    private let isConnected: @Sendable () -> Bool

    private static let catalogCacheKey = "library.catalog.v1"
    private static let searchIndexCacheKey = "library.searchIndex.v1"
    private static let catalogTTL: TimeInterval = 300
    private static let searchIndexTTL: TimeInterval = 1800

    /// - Parameter connectivityCheck: overrides the reachability probe. Tests
    ///   inject a deterministic path status; production leaves it `nil` and the
    ///   shared ``ReachabilityService`` answers. Mirrors `LiveQuizRepository`.
    public init(
        client: any APIClientProtocol,
        container: ModelContainer? = nil,
        reachability: ReachabilityService,
        connectivityCheck: (@Sendable () -> Bool)? = nil
    ) {
        self.init(
            client: client,
            container: container,
            isConnected: connectivityCheck ?? { reachability.isConnectedSync }
        )
    }

    /// Designated initializer. Internal so tests can drive the offline branches
    /// directly; production goes through the ``ReachabilityService`` overload.
    init(
        client: any APIClientProtocol,
        container: ModelContainer?,
        isConnected: @escaping @Sendable () -> Bool
    ) {
        self.client = client
        self.container = container
        self.isConnected = isConnected
    }

    // MARK: - Catalog

    public func getCatalog() async throws -> [BookCatalogItem] {
        try await loadCatalog().value
    }

    /// Cache-first catalog read that reports its own provenance, so a caller
    /// rendering the result can label an unrevalidated cache instead of
    /// presenting it as current (AGENTS §13).
    public func loadCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        if let cached = try loadCachedCatalog(allowStale: true) {
            // Serve stale cache immediately; refresh in background when online + stale.
            guard isConnected() else {
                return LibraryPayload(value: cached, origin: .offlineCache)
            }
            if isCatalogStale() {
                Task { try? await fetchAndCacheCatalog() }
            }
            return LibraryPayload(value: cached, origin: .cache)
        }
        guard isConnected() else { throw AppError.offline }
        return LibraryPayload(value: try await fetchAndCacheCatalog(), origin: .network)
    }

    /// The reader's pull-to-refresh: online, `GET /book/books` from the origin
    /// now, whatever the disk cache holds and however fresh it is. The route is
    /// `public, max-age=3600`, so the request also bypasses `URLCache`, which
    /// would otherwise answer it with the bytes it already has. A failure
    /// throws and leaves the disk cache as it was; the caller keeps the catalog
    /// on screen. Offline it is exactly ``loadCatalog()``, `.offlineCache` label
    /// included. Cache-first reads are unchanged: only this path bypasses.
    public func refreshCatalog() async throws -> LibraryPayload<[BookCatalogItem]> {
        guard isConnected() else { return try await loadCatalog() }
        return LibraryPayload(value: try await fetchAndCacheCatalog(bypassingHTTPCache: true), origin: .network)
    }

    private func isCatalogStale() -> Bool {
        guard let container else { return true }
        let ctx = ModelContext(container)
        let key = Self.catalogCacheKey
        let descriptor = FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == key })
        guard let record = try? ctx.fetch(descriptor).first else { return true }
        return Date().timeIntervalSince(record.updatedAt) >= Self.catalogTTL
    }

    private func loadCachedCatalog(allowStale: Bool) throws -> [BookCatalogItem]? {
        guard let container else { return nil }
        let ctx = ModelContext(container)
        let key = Self.catalogCacheKey
        let descriptor = FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == key })
        guard let record = try ctx.fetch(descriptor).first else { return nil }
        if !allowStale {
            guard Date().timeIntervalSince(record.updatedAt) < Self.catalogTTL else { return nil }
        }
        guard let data = record.value.data(using: .utf8) else { return nil }
        return try JSONCoding.decoder.decode(CatalogResponse.self, from: data).books
    }

    @discardableResult
    private func fetchAndCacheCatalog(bypassingHTTPCache: Bool = false) async throws -> [BookCatalogItem] {
        let response: CatalogResponse
        if bypassingHTTPCache {
            response = try await client.sendBypassingCache(Endpoints.getBooks())
        } else {
            response = try await client.send(Endpoints.getBooks())
        }
        if let container {
            try storeCatalog(response, in: container)
        }
        return response.books
    }

    private func storeCatalog(_ response: CatalogResponse, in container: ModelContainer) throws {
        let ctx = ModelContext(container)
        let key = Self.catalogCacheKey
        let descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        let encoded = try JSONCoding.encoder.encode(response)
        let value = String(data: encoded, encoding: .utf8) ?? ""
        if let existing = try ctx.fetch(descriptor).first {
            existing.value = value
            existing.updatedAt = Date()
        } else {
            ctx.insert(CachedKeyValue(key: key, value: value))
        }
        try ctx.save()
    }

    // MARK: - Progress overview

    /// Offline signals ``AppError/offline`` rather than answering "no progress":
    /// an empty success here would replace every screen's Continue Reading rail
    /// with nothing, erasing content a transient failure must never touch
    /// (AGENTS §15). Callers keep what they last confirmed and show the offline
    /// treatment instead.
    public func getProgressOverview() async throws -> ProgressOverviewResponse {
        guard isConnected() else { throw AppError.offline }
        let response: ProgressOverviewResponse = try await client.send(
            Endpoints.getProgressOverview())
        return enrichWithChapterTotals(response)
    }

    /// The deployed progress endpoint omits `totalChapters` (contract
    /// reconciliation): fill it from the cached catalog's `chapterCount` so
    /// progress rings and "x of y ch." labels stay meaningful. A row neither
    /// source can total stays unknown (`knownTotalChapters == nil`); a catalog
    /// count of 0, or one below the chapters already finished, is no total
    /// either, so it never becomes a known "of 0" or "3 of 1".
    private func enrichWithChapterTotals(
        _ response: ProgressOverviewResponse
    ) -> ProgressOverviewResponse {
        guard response.progress.contains(where: { $0.knownTotalChapters == nil }),
              let catalog = try? loadCachedCatalog(allowStale: true)
        else { return response }
        let counts: [String: Int] = Dictionary(
            catalog.compactMap { book in book.chapterCount.map { (book.bookId, $0) } },
            uniquingKeysWith: { first, _ in first })
        let enriched = response.progress.map { item -> ProgressOverviewItem in
            guard item.knownTotalChapters == nil,
                  let total = item.knownTotalChapters(totalChapterHint: counts[item.bookId])
            else { return item }
            return ProgressOverviewItem(
                bookId: item.bookId,
                currentChapterNumber: item.currentChapterNumber,
                totalChapters: total,
                completedChapterCount: item.completedChapterCount,
                lastReadAt: item.lastReadAt)
        }
        return ProgressOverviewResponse(progress: enriched)
    }

    // MARK: - Saved books

    /// Offline signals ``AppError/offline`` — the same answer ``toggleSaved``
    /// gives — rather than fabricating an empty saved set. An empty success
    /// would be adopted as server-confirmed truth, so every bookmark would
    /// vanish from Home / Library / Discover / Book Detail and a later un-save
    /// would be written against a set the app only believes is empty.
    public func getSaved() async throws -> [String] {
        guard isConnected() else { throw AppError.offline }
        let response: SavedBooksResponse = try await client.send(Endpoints.getSavedBooks())
        return response.savedBookIds
    }

    public func toggleSaved(bookId: String, saved: Bool) async throws -> [String] {
        guard isConnected() else { throw AppError.offline }
        let endpoint = try Endpoints.toggleSaved(bookId: bookId, saved: saved)
        let response: SavedBooksResponse = try await client.send(endpoint)
        return response.savedBookIds
    }

    public func toggleSaved(
        bookId: String,
        saved: Bool,
        mutationKey: String
    ) async throws -> [String] {
        guard isConnected() else { throw AppError.offline }
        let endpoint = try Endpoints.toggleSaved(bookId: bookId, saved: saved)
        let response: SavedBooksResponse = try await client.send(
            endpoint,
            idempotencyKey: mutationKey
        )
        return response.savedBookIds
    }

    // MARK: - Search index

    public func getSearchIndex() async throws -> SearchIndexResponse {
        try await loadSearchIndex().value
    }

    /// Cache-first search-index read that reports its own provenance.
    ///
    /// This is the seam that makes the search surface's offline state reachable
    /// in production: the offline read *succeeds* off the disk cache, so the
    /// caller can only distinguish "current" from "cached, no network" if the
    /// repository says which one it served.
    public func loadSearchIndex() async throws -> LibraryPayload<SearchIndexResponse> {
        if let cached = try loadCachedSearchIndex(allowStale: true) {
            guard isConnected() else {
                return LibraryPayload(value: cached, origin: .offlineCache)
            }
            Task { try? await fetchAndCacheSearchIndex() }
            return LibraryPayload(value: cached, origin: .cache)
        }
        guard isConnected() else { throw AppError.offline }
        return LibraryPayload(value: try await fetchAndCacheSearchIndex(), origin: .network)
    }

    private func loadCachedSearchIndex(allowStale: Bool) throws -> SearchIndexResponse? {
        guard let container else { return nil }
        let ctx = ModelContext(container)
        let key = Self.searchIndexCacheKey
        let descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        guard let record = try ctx.fetch(descriptor).first else { return nil }
        if !allowStale {
            let age = Date().timeIntervalSince(record.updatedAt)
            guard age < Self.searchIndexTTL else { return nil }
        }
        // A stored empty index (written before the store guard below existed)
        // is unknown, not a cache: serving it would be a "no results" verdict.
        guard let data = record.value.data(using: .utf8),
              let cached = try? JSONCoding.decoder.decode(SearchIndexResponse.self, from: data),
              !cached.books.isEmpty
        else { return nil }
        return cached
    }

    /// Fetches the index and caches it, unless it is empty.
    ///
    /// The route answers a failed or empty S3 read with `200 []`
    /// (`search-index/route.ts:42-47`), byte-identical to a genuinely empty index,
    /// so an empty answer is unknown: storing it would replace a good cached
    /// index with "no results" until the TTL lapsed. It is returned to the
    /// caller, which treats it as unknown too (``SearchModel``).
    @discardableResult
    private func fetchAndCacheSearchIndex() async throws -> SearchIndexResponse {
        let response: SearchIndexResponse = try await client.send(Endpoints.getSearchIndex())
        if let container, !response.books.isEmpty {
            try storeSearchIndex(response, in: container)
        }
        return response
    }

    private func storeSearchIndex(_ response: SearchIndexResponse, in container: ModelContainer) throws {
        let ctx = ModelContext(container)
        let key = Self.searchIndexCacheKey
        let descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        let encoded = try JSONCoding.encoder.encode(response)
        let value = String(data: encoded, encoding: .utf8) ?? ""
        if let existing = try ctx.fetch(descriptor).first {
            existing.value = value
            existing.updatedAt = Date()
        } else {
            ctx.insert(CachedKeyValue(key: key, value: value))
        }
        try ctx.save()
    }
}

// MARK: - Cached cover lookup (WP-COVER-03)

extension LiveLibraryRepository: CachedCoverCatalog {

    /// The cover URL this device already has on file for `bookId`.
    ///
    /// Reads the SAME cached catalog `loadCatalog()` serves, stale copies
    /// included, and stops there. It never fetches and never kicks off the
    /// background revalidation `loadCatalog()` would: the caller is the widget
    /// publish, which runs on a schedule the user cannot see, and a cover is
    /// not worth a request they did not ask for (D2-WIDGET-ARTWORK). No cached
    /// catalog, no row, or a row with no artwork all answer `nil`, and `nil`
    /// means the widget draws its generated cover.
    public func cachedCoverImageURL(for bookId: String) async -> String? {
        guard !bookId.isEmpty else { return nil }
        guard let books = try? loadCachedCatalog(allowStale: true) else { return nil }
        guard let url = books.first(where: { $0.bookId == bookId })?.coverImageURL else {
            return nil
        }
        return url.isEmpty ? nil : url
    }
}
