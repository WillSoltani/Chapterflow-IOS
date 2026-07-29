import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
import OSLog

private let cacheLog = Logger(subsystem: "com.chapterflow.engagement", category: "notebook.cache")

/// Durable, account-scoped disk cache for the notebook hub.
///
/// Every key is derived from ``NotebookCacheKey`` and therefore from the account
/// id the repository was constructed with, so account A's rows are unreachable
/// from account B's namespace. The queued-mutation row lives in the same store as
/// the entries row: an unconfirmed edit and the marker that says it is
/// unconfirmed are written to the same durable place, so a relaunch can never
/// recover the text without also recovering the fact that it was never saved.
extension NotebookRepository {

    func persistEntriesOnDisk(_ entries: [NotebookEntry]) {
        guard let container = modelContainer else { return }
        // We cannot encode NotebookResponse directly (no init), so wrap manually
        struct Wrapper: Encodable { let entries: [NotebookEntry] }
        guard let data = try? JSONCoding.encoder.encode(Wrapper(entries: entries)),
              let json = String(data: data, encoding: .utf8) else { return }
        writeCachedKeyValue(key: NotebookCacheKey.entries(accountId), value: json, container: container)
    }

    func loadEntriesFromDisk() -> [NotebookEntry]? {
        guard let container = modelContainer else { return nil }
        let context = ModelContext(container)
        let key = NotebookCacheKey.entries(accountId)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        guard let entry = (try? context.fetch(descriptor))?.first,
              let data = entry.value.data(using: .utf8) else { return nil }
        struct Wrapper: Decodable { let entries: [NotebookEntry] }
        return (try? JSONCoding.decoder.decode(Wrapper.self, from: data))?.entries
    }

    func persistSavedIdsOnDisk(_ ids: [String]) {
        guard let container = modelContainer else { return }
        guard let data = try? JSONCoding.encoder.encode(ids),
              let json = String(data: data, encoding: .utf8) else { return }
        writeCachedKeyValue(key: NotebookCacheKey.savedBookIds(accountId), value: json, container: container)
    }

    func loadSavedIdsFromDisk() -> [String]? {
        guard let container = modelContainer else { return nil }
        let context = ModelContext(container)
        let key = NotebookCacheKey.savedBookIds(accountId)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        guard let entry = (try? context.fetch(descriptor))?.first,
              let data = entry.value.data(using: .utf8) else { return nil }
        return try? JSONCoding.decoder.decode([String].self, from: data)
    }

    func writeCachedKeyValue(key: String, value: String, container: ModelContainer) {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        if let existing = (try? context.fetch(descriptor))?.first {
            existing.value = value
            existing.updatedAt = Date()
        } else {
            context.insert(CachedKeyValue(key: key, value: value))
        }
        do {
            try context.save()
        } catch {
            cacheLog.warning("Notebook cache write failed for '\(key)': \(error)")
        }
    }}
