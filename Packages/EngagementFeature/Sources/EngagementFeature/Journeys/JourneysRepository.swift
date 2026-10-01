import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
import OSLog

private let log = Logger(subsystem: "com.chapterflow.engagement", category: "journeys")

private enum JourneysCacheKey {
    static let catalog = "journeys.catalog"
}

// MARK: - JourneysRepository

/// Data layer for curated multi-book journey paths.
///
/// - `GET /book/books/journeys` — catalog of available journeys (cached, longer TTL)
/// - `GET /book/me/journeys/{id}` — the journey with detail books and the user's
///   nested progress; no progress = not started (a 404 is "no such journey")
/// - `POST /book/me/journeys/{id}/start` — enroll; 409 `already_started` re-reads
///   the detail, 400 `max_journeys` is a ``JourneyStartRefusal``
///
/// The on-disk catalog copy never carries the user's progress: it is written
/// under a key that is not account-scoped, so only the public definitions go there.
public actor JourneysRepository {

    // MARK: Dependencies

    private let apiClient: any APIClientProtocol
    private let modelContainer: ModelContainer?

    // MARK: In-memory layer

    private struct MemEntry<T: Sendable> {
        let value: T
        let storedAt: Date
        func isStale(ttl: TimeInterval) -> Bool {
            Date().timeIntervalSince(storedAt) >= ttl
        }
    }

    private var memCatalog: MemEntry<[JourneyCatalogItem]>?
    private var memUserJourneys: [String: MemEntry<UserJourney>] = [:]

    private let catalogTTL: TimeInterval = 15 * 60
    private let userJourneyTTL: TimeInterval = 2 * 60

    // MARK: Init

    public init(apiClient: some APIClientProtocol, modelContainer: ModelContainer? = nil) {
        self.apiClient = apiClient
        self.modelContainer = modelContainer
    }

    // MARK: - Public API

    /// Fetches the list of all available journey paths.
    public func fetchJourneys(forceRefresh: Bool = false) async throws -> [JourneyCatalogItem] {
        if !forceRefresh, let entry = memCatalog, !entry.isStale(ttl: catalogTTL) {
            return entry.value
        }
        do {
            let resp: JourneysListResponse = try await apiClient.send(Endpoints.getJourneys())
            let value = resp.journeys
            memCatalog = MemEntry(value: value, storedAt: Date())
            persistToDisk(
                key: JourneysCacheKey.catalog,
                encodable: JourneysListResponse(journeys: value.map(Self.definitionOnly))
            )
            return value
        } catch AppError.offline {
            // Served as it was cached; never re-stamped as fresh, so the next
            // read asks the server again.
            if let entry = memCatalog { return entry.value }
            if let cached: JourneysListResponse = loadFromDisk(key: JourneysCacheKey.catalog) {
                return cached.journeys
            }
            throw AppError.offline
        }
    }

    /// Fetches the journey's detail and the user's progress (`progress == nil`:
    /// not started). A 404 means the journey does not exist.
    public func fetchUserJourney(id: String, forceRefresh: Bool = false) async throws -> UserJourney {
        if !forceRefresh, let entry = memUserJourneys[id], !entry.isStale(ttl: userJourneyTTL) {
            return entry.value
        }
        do {
            let resp: UserJourneyResponse = try await apiClient.send(Endpoints.getUserJourney(id: id))
            let value = resp.journey
            memUserJourneys[id] = MemEntry(value: value, storedAt: Date())
            return value
        } catch AppError.offline {
            if let entry = memUserJourneys[id] { return entry.value }
            throw AppError.offline
        }
    }

    /// Enrolls the user in a journey and returns the server's progress.
    ///
    /// A 409 `already_started` is not an error: the server already has this
    /// journey started, so the detail is re-read and returned. A 400
    /// `max_journeys` throws ``JourneyStartRefusal/maxJourneys(message:)``.
    public func startJourney(id: String) async throws -> UserJourney {
        let endpoint = try Endpoints.startJourney(id: id)
        do {
            let resp: UserJourneyResponse = try await apiClient.send(endpoint)
            let previous = memUserJourneys[id]?.value
            // The start answer is the flat progress item (no books): keep the
            // detail books already read for this journey.
            let value = UserJourney(journeyId: id, progress: resp.journey.progress, books: previous?.books ?? [])
            memUserJourneys[id] = MemEntry(value: value, storedAt: Date())
            return value
        } catch let error as AppError {
            switch JourneyStartRefusal.classify(error) {
            case .alreadyStarted:
                return try await fetchUserJourney(id: id, forceRefresh: true)
            case .maxJourneys(let message):
                throw JourneyStartRefusal.maxJourneys(message: message)
            case nil:
                throw error
            }
        }
    }

    // MARK: - Cache invalidation

    public func invalidate() {
        memCatalog = nil
        memUserJourneys.removeAll()
    }

    // MARK: - Disk helpers

    /// The public definition without the user's progress (for the shared disk cache).
    private static func definitionOnly(_ item: JourneyCatalogItem) -> JourneyCatalogItem {
        JourneyCatalogItem(
            journeyId: item.journeyId,
            title: item.title,
            description: item.description,
            durationWeeks: item.durationWeeks,
            books: item.books,
            completionBadge: item.completionBadge,
            bonusFlowPoints: item.bonusFlowPoints,
            gradient: item.gradient,
            progress: nil
        )
    }

    private func persistToDisk<T: Encodable>(key: String, encodable: T) {
        guard let container = modelContainer else { return }
        guard let data = try? JSONCoding.encoder.encode(encodable),
              let json = String(data: data, encoding: .utf8) else { return }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        if let existing = (try? context.fetch(descriptor))?.first {
            existing.value = json
            existing.updatedAt = Date()
        } else {
            context.insert(CachedKeyValue(key: key, value: json))
        }
        do {
            try context.save()
        } catch {
            log.warning("Journey cache write failed for key '\(key)': \(error)")
        }
    }

    private func loadFromDisk<T: Decodable>(key: String) -> T? {
        guard let container = modelContainer else { return nil }
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        guard let entry = (try? context.fetch(descriptor))?.first else { return nil }
        guard let data = entry.value.data(using: .utf8) else { return nil }
        return try? JSONCoding.decoder.decode(T.self, from: data)
    }
}

// MARK: - JourneyStartRefusal

/// The start route's refusals, named by the one helper that reads their codes
/// (`start/route.ts:29-37`). `already_started` (409) is handled by re-reading;
/// `max_journeys` (400) is shown with its meaning.
public enum JourneyStartRefusal: Error, Equatable, Sendable {
    case alreadyStarted
    case maxJourneys(message: String)

    /// The refusal `error` carries, or `nil` for any other failure.
    public static func classify(_ error: AppError) -> JourneyStartRefusal? {
        guard case .server(let code, let message, _) = error else { return nil }
        switch code {
        case "already_started": return .alreadyStarted
        case "max_journeys":
            return .maxJourneys(message: message.isEmpty ? "You can have at most 3 active journeys." : message)
        default: return nil
        }
    }

    /// What the reader is told.
    public var message: String {
        switch self {
        case .alreadyStarted: return "You've already started this journey."
        case .maxJourneys(let message): return message
        }
    }
}
