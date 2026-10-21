import Foundation
import Models
import Networking
import Persistence
import SwiftData

// MARK: - Disk-cache envelope

/// Thin `Codable` wrapper that round-trips the server deck through SwiftData's
/// JSON blob cache without re-implementing the custom `init(from:)` decoder.
///
/// `dueCompleteness` is what the server read proved about `dueCount` (the page
/// length): everything due, or only a floor. A row written before this field
/// existed has no such proof, so it decodes as ``ReviewsDueCompleteness/unknown``
/// — never as exact. So does a value this build does not recognise: an
/// unreadable fact is not a reason to drop the whole cached deck.
struct ReviewsCacheEnvelope: Codable {
    let cards: [FsrsCard]
    let dueCount: Int
    let dueCompleteness: ReviewsDueCompleteness

    private enum CodingKeys: String, CodingKey { case cards, dueCount, dueCompleteness }

    init(cards: [FsrsCard], dueCount: Int, dueCompleteness: ReviewsDueCompleteness) {
        self.cards = cards
        self.dueCount = dueCount
        self.dueCompleteness = dueCompleteness
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        cards = try container.decode([FsrsCard].self, forKey: .cards)
        dueCount = try container.decode(Int.self, forKey: .dueCount)
        dueCompleteness = (try? container.decodeIfPresent(
            ReviewsDueCompleteness.self, forKey: .dueCompleteness
        )) ?? .unknown
    }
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

    func saveDeck(cards: [FsrsCard], dueCount: Int, dueCompleteness: ReviewsDueCompleteness) {
        let envelope = ReviewsCacheEnvelope(cards: cards, dueCount: dueCount, dueCompleteness: dueCompleteness)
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
