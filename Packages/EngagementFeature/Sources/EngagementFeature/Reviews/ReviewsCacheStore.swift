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
/// server answered with, and the set of cards whose grade the dispatcher has
/// already applied.
///
/// ### Why the confirmed set is stored, not just remembered
///
/// The one dispatcher deletes a journal row the moment the server acknowledges
/// it and discards the response body, so after that the journal can no longer
/// answer "have I already graded this card?". The only remaining record is the
/// confirmed-but-unread set — and a set that lives in memory dies with the
/// process. A reader who grades a card and swipes the app away before the deck
/// is re-read would come back, find a journal with nothing in it and a cached
/// deck that predates the grade, and be asked the same card again — a second
/// FSRS advance for one intended review. So the set is as durable as the
/// journal row it replaces.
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

    // MARK: Confirmed-but-unread schedules

    /// Cards the dispatcher has already had applied, whose new schedule has not
    /// been read back from the server yet.
    func loadAwaitingSchedule() -> Set<String> {
        guard let json = read(key: awaitingKey), let data = json.data(using: .utf8) else { return [] }
        guard let ids = try? JSONCoding.decoder.decode([String].self, from: data) else { return [] }
        return Set(ids)
    }

    func saveAwaitingSchedule(_ cardIDs: Set<String>) {
        // Sorted so the stored blob is stable and diffable rather than reordering
        // itself on every write.
        guard let data = try? JSONCoding.encoder.encode(cardIDs.sorted()),
              let json = String(data: data, encoding: .utf8) else { return }
        write(json, key: awaitingKey)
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

    private var awaitingKey: String? {
        guard let accountID, !accountID.isEmpty else { return nil }
        return "engagement.reviews.awaiting.\(accountID)"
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
