import Foundation
import Models
import Networking
import Persistence
import SwiftData

// MARK: - Disk-cache envelope

/// Thin `Codable` wrapper that round-trips the server deck through SwiftData's
/// JSON blob cache without re-implementing the custom `init(from:)` decoder.
struct ReviewsCacheEnvelope: Codable {
    let cards: [FsrsCard]
    let dueCount: Int
}

// MARK: - ReviewsCacheStore

/// Account-scoped on-device storage for the reviews feature: the last deck the
/// server answered with.
///
/// Which cards the server has already applied a grade for is deliberately NOT
/// stored here. That is not this device's opinion to keep — it is what the
/// dispatcher was told, and it is recorded where the dispatcher records it
/// (``MutationOutcomeLedger``), so a drain this feature never observed leaves
/// the same durable answer as one it asked for.
///
/// Everything here is account-scoped: an account-less store reads and writes
/// nothing rather than falling back to an unscoped key another reader could
/// read next.
struct ReviewsCacheStore: Sendable {

    let container: ModelContainer?
    let accountID: String?

    // MARK: Deck

    func loadDeck() -> ReviewsCacheEnvelope? {
        guard let json = read(key: deckKey), let data = json.data(using: .utf8) else { return nil }
        return try? JSONCoding.decoder.decode(ReviewsCacheEnvelope.self, from: data)
    }

    func saveDeck(cards: [FsrsCard], dueCount: Int) {
        let envelope = ReviewsCacheEnvelope(cards: cards, dueCount: dueCount)
        guard let data = try? JSONCoding.encoder.encode(envelope),
              let json = String(data: data, encoding: .utf8) else { return }
        write(json, key: deckKey)
    }

    // MARK: Keys

    /// The cached deck is private user content, so its key carries the account.
    ///
    /// The unscoped `"engagement.reviews"` key this replaces was readable by
    /// whoever signed in next; a row written under it is simply never read again
    /// (a cache miss re-reads from the server), so nothing is lost and nothing
    /// crosses an account boundary.
    private var deckKey: String? {
        guard let accountID, !accountID.isEmpty else { return nil }
        return "engagement.reviews.\(accountID)"
    }

    // MARK: Key-value plumbing

    private func read(key: String?) -> String? {
        guard let container, let key else { return nil }
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        let context = ModelContext(container)
        return (try? context.fetch(descriptor))?.first?.value
    }

    private func write(_ value: String, key: String?) {
        guard let container, let key else { return }
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        let context = ModelContext(container)
        if let existing = (try? context.fetch(descriptor))?.first {
            existing.value = value
            existing.updatedAt = Date()
        } else {
            context.insert(CachedKeyValue(key: key, value: value))
        }
        try? context.save()
    }
}
