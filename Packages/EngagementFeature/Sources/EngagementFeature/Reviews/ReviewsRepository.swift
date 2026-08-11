import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
import OSLog

private let log = Logger(subsystem: "com.chapterflow.engagement", category: "reviews")

// MARK: - Cache key

/// The cached deck is private user content, so its key carries the account.
///
/// The unscoped `"engagement.reviews"` key this replaces was readable by
/// whoever signed in next; a row written under it is simply never read again
/// (a cache miss re-reads from the server), so nothing is lost and nothing
/// crosses an account boundary. An account-less repository gets no disk cache
/// at all rather than an unscoped one.
private func reviewsCacheKey(_ accountID: String) -> String {
    "engagement.reviews.\(accountID)"
}

// MARK: - Disk-cache envelope

/// Thin Codable wrapper that round-trips the server deck through SwiftData's
/// JSON blob cache without re-implementing the custom `init(from:)` decoder.
private struct ReviewsCacheEnvelope: Codable {
    let cards: [FsrsCard]
    let dueCount: Int
}

// MARK: - ReviewsRepository

/// Data layer for the FSRS spaced-repetition reviews feature.
///
/// Responsibilities:
/// - Fetch due cards from `GET /book/me/reviews` with local SwiftData caching.
/// - Make a grade **durable before it is sent**, in the shared account-scoped
///   mutation journal, and replay it until the server acknowledges it.
/// - Keep server scheduling truth and unacknowledged local work separable, so
///   nothing ever renders as synchronized before the server agreed.
///
/// ### Why durable-first
///
/// The previous implementation POSTed the grade and only queued it when the
/// error was exactly `AppError.offline`. Every other failure — 5xx, timeout,
/// rate limit, a response that would not decode — threw, queued nothing, and
/// the reader's grade was gone (`ReviewGradeDurabilityTests`, RED 1). And the
/// offline path wrote an optimistic FSRS schedule straight into the cache, so
/// the due count dropped as though the server had agreed (RED 2).
///
/// Now: the grade is journaled first, then sent. A send that fails leaves the
/// durable row exactly where it is, and the card stays in the deck marked
/// pending. Only a server acknowledgement removes the row and moves the card.
///
/// ### One identity per grade
///
/// The journal row's `mutationId` is also the request's `Idempotency-Key`,
/// reused verbatim on every retry and after every relaunch. The deployed route
/// (`app/app/api/book/me/reviews/[cardId]/route.ts:19-28,73-86`) does not read
/// that header today — it dedupes only within a 5 s window — so exactly-once
/// still rests on the client never dispatching a grade it has been told was
/// applied. That is what removing the row on acknowledgement, and only then,
/// buys. Honoring the header server-side is the remaining backend work.
///
/// Local review-notification scheduling is intentionally disabled until its
/// requests have an account-scoped owner. ``ReviewNotificationScheduler``
/// remains available for irreversible boundary cleanup only.
///
/// The actor serialises all reads/writes; callers do not need additional locking.
public actor ReviewsRepository {

    // MARK: Dependencies

    private let apiClient: any APIClientProtocol
    private let modelContainer: ModelContainer?
    private let workPermit: SessionWorkPermit
    private let journal: ReviewGradeJournal

    // MARK: Grade identity

    /// Identifies this repository instance so two live instances can never mint
    /// the same mutation id. Never a shared literal.
    private let instanceID = UUID().uuidString
    private var gradeSequence: UInt64 = 0

    // MARK: In-memory cache

    private struct MemEntry {
        var cards: [FsrsCard]
        var dueCount: Int
        let storedAt: Date
        var isFromCache: Bool
        func isStale(ttl: TimeInterval) -> Bool {
            Date().timeIntervalSince(storedAt) >= ttl
        }
    }

    private var memCache: MemEntry?
    private let cacheTTL: TimeInterval = 5 * 60

    // MARK: Init

    public init(
        apiClient: some APIClientProtocol,
        modelContainer: ModelContainer? = nil,
        accountID: String? = nil,
        workPermit: SessionWorkPermit = SessionWorkPermit()
    ) {
        self.apiClient = apiClient
        self.modelContainer = modelContainer
        self.workPermit = workPermit
        self.journal = ReviewGradeJournal(container: modelContainer, accountID: accountID)
    }

    // MARK: - Fetch due cards

    /// Returns the user's review deck: server cards and due count, plus the
    /// grades this device is still holding for the server.
    ///
    /// - Online: fetches `GET /book/me/reviews` and caches the result.
    /// - Offline: returns the last cached deck (memory → disk → `AppError.offline`),
    ///   flagged as cached so the UI can say so.
    ///
    /// Before fetching, replays this account's journaled grades so the server
    /// sees them before it computes a fresh deck.
    public func fetchDueCards(forceRefresh: Bool = false) async throws -> ReviewsDeck {
        let ticket = try workPermit.begin()
        await drainPendingGrades(ticket: ticket)
        try workPermit.validate(ticket)

        if !forceRefresh, let entry = memCache, !entry.isStale(ttl: cacheTTL) {
            return deck(cards: entry.cards, dueCount: entry.dueCount, isFromCache: entry.isFromCache)
        }

        do {
            let resp: ReviewsResponse = try await apiClient.send(Endpoints.getReviews())
            try workPermit.commit(ticket) {
                memCache = MemEntry(
                    cards: resp.cards, dueCount: resp.dueCount, storedAt: Date(), isFromCache: false
                )
                persistToDisk(cards: resp.cards, dueCount: resp.dueCount)
            }
            return deck(cards: resp.cards, dueCount: resp.dueCount, isFromCache: false)
        } catch AppError.offline {
            try workPermit.validate(ticket)
            if let cached: ReviewsCacheEnvelope = loadFromDisk() {
                try workPermit.commit(ticket) {
                    memCache = MemEntry(
                        cards: cached.cards, dueCount: cached.dueCount,
                        storedAt: Date(), isFromCache: true
                    )
                }
                return deck(cards: cached.cards, dueCount: cached.dueCount, isFromCache: true)
            }
            if let entry = memCache {
                return deck(cards: entry.cards, dueCount: entry.dueCount, isFromCache: true)
            }
            // Unknown is not empty: no cache means no claim about the deck.
            throw AppError.offline
        }
    }

    // MARK: - Grade a card

    /// Records a review grade for a single card.
    ///
    /// The grade is written to the shared account-scoped journal **before** the
    /// request is made, so a kill, a crash, or any transport failure leaves the
    /// reader's work on disk. The receipt states plainly whether the server
    /// agreed (``ReviewGradeReceipt/Durability/confirmed``), whether the grade
    /// is durably queued (``ReviewGradeReceipt/Durability/pendingSync``), or
    /// whether nothing could be saved at all
    /// (``ReviewGradeReceipt/Durability/notDurable``) — never a bare card the
    /// caller could mistake for server truth.
    @discardableResult
    public func gradeCard(
        _ card: FsrsCard,
        grade: FSRSGrade,
        now: Date = Date()
    ) async throws -> ReviewGradeReceipt {
        let ticket = try workPermit.begin()
        let projection = projectedCard(card, grade: grade, now: now)

        // Already queued: one grade per card in flight. A repeat tap must not
        // mint a second row that would apply the card's schedule twice.
        if journalPendingCardIDs().contains(card.cardId) {
            return ReviewGradeReceipt(card: projection, durability: .pendingSync)
        }

        // The server has already scheduled this card forward and nothing local
        // is outstanding for it. A repeat tap is a no-op, not another POST.
        if let cached = cachedCard(card.cardId), !cached.isDue(now: now) {
            return ReviewGradeReceipt(card: cached, durability: .confirmed)
        }

        guard journal.isAvailable else {
            return try await gradeWithoutDurableStore(card, grade: grade, projection: projection, ticket: ticket)
        }

        gradeSequence &+= 1
        let mutationID = ReviewGradeJournal.mutationID(
            accountID: journal.accountID ?? "",
            cardID: card.cardId,
            instanceID: instanceID,
            sequence: gradeSequence
        )
        try workPermit.commit(ticket) {
            try journal.enqueue(mutationID: mutationID, cardID: card.cardId, rating: grade.rawValue)
        }

        do {
            let confirmed = try await submit(cardID: card.cardId, rating: grade.rawValue, mutationID: mutationID)
            try workPermit.commit(ticket) {
                try journal.remove(mutationID: mutationID)
                replaceInCache(confirmed)
            }
            return ReviewGradeReceipt(card: confirmed, durability: .confirmed)
        } catch is CancellationError {
            // The account scope ended mid-flight. The row stays durable and is
            // still this account's when she returns.
            throw CancellationError()
        } catch AppError.offline {
            // Durably queued and untouched: offline spends no retry attempt.
            return ReviewGradeReceipt(card: projection, durability: .pendingSync)
        } catch {
            try? workPermit.commit(ticket) {
                journal.recordFailure(
                    mutationID: mutationID,
                    code: ReviewGradeFailureCode.code(for: error)
                )
            }
            return ReviewGradeReceipt(card: projection, durability: .pendingSync)
        }
    }

    /// Previews and tests run with no durable store. A grade made there can be
    /// sent but not retained, so a failure is reported as exactly that rather
    /// than dressed up as a queued write that will never drain.
    private func gradeWithoutDurableStore(
        _ card: FsrsCard,
        grade: FSRSGrade,
        projection: FsrsCard,
        ticket: UInt64
    ) async throws -> ReviewGradeReceipt {
        do {
            let confirmed = try await submit(cardID: card.cardId, rating: grade.rawValue, mutationID: nil)
            try workPermit.commit(ticket) { replaceInCache(confirmed) }
            return ReviewGradeReceipt(card: confirmed, durability: .confirmed)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.warning("A review grade could not be saved: no durable account-scoped store.")
            return ReviewGradeReceipt(card: projection, durability: .notDurable)
        }
    }

    private func submit(cardID: String, rating: Int, mutationID: String?) async throws -> FsrsCard {
        let endpoint = try Endpoints.gradeReviewCard(cardId: cardID, rating: rating)
        let resp: ReviewCardResponse = try await apiClient.send(endpoint, idempotencyKey: mutationID)
        return resp.card
    }

    /// The schedule this grade *would* produce. Shown as a projection only —
    /// it never enters the cached deck or the due count.
    private func projectedCard(_ card: FsrsCard, grade: FSRSGrade, now: Date) -> FsrsCard {
        let result = FSRSScheduler.schedule(input: FSRSScheduleInput(card: card), grade: grade, now: now)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return FsrsCard(
            cardId: card.cardId,
            bookId: card.bookId,
            chapterId: card.chapterId,
            front: card.front,
            back: card.back,
            dueAt: formatter.string(from: result.nextDueDate),
            stability: result.stability,
            difficulty: result.difficulty,
            state: result.newState,
            lastReviewAt: formatter.string(from: now),
            reps: (card.reps ?? 0) + 1,
            lapses: result.lapses,
            elapsedDays: result.elapsedDays,
            scheduledDays: result.scheduledDays,
            retrievability: nil
        )
    }

    // MARK: - Replay journaled grades

    /// Replays this account's journaled grades. A row is removed only when the
    /// server acknowledges it; every other outcome holds the row.
    private func drainPendingGrades(ticket: UInt64) async {
        guard journal.isAvailable else { return }
        for row in journal.pendingRows() {
            do {
                try workPermit.validate(ticket)
            } catch {
                return
            }
            do {
                let confirmed = try await submit(
                    cardID: row.cardID, rating: row.rating, mutationID: row.mutationID
                )
                try workPermit.commit(ticket) {
                    try journal.remove(mutationID: row.mutationID)
                    replaceInCache(confirmed)
                }
            } catch is CancellationError {
                return
            } catch AppError.offline {
                // Still offline. Hold the whole queue, in order, for later, and
                // spend no attempt on it: being offline is not the mutation
                // failing, and it must never push a grade toward quarantine.
                return
            } catch {
                try? workPermit.commit(ticket) {
                    journal.recordFailure(
                        mutationID: row.mutationID,
                        code: ReviewGradeFailureCode.code(for: error)
                    )
                }
            }
        }
    }

    // MARK: - Pending / held visibility

    /// Grades this account has made that the server has not acknowledged.
    public func pendingGradeCount() -> Int {
        journal.pendingRows().count
    }

    /// Grades held after the terminal retry ceiling: counted and surfaced,
    /// never deleted and never retried silently.
    public func heldGradeCount() -> Int {
        journal.heldRows().count
    }

    /// Rows queued by a build that predated account scoping. They are held, not
    /// replayed — see ``ReviewGradeJournal/legacyUnattributedCount()``.
    public func heldLegacyGradeCount() -> Int {
        journal.legacyUnattributedCount()
    }

    private func journalPendingCardIDs() -> Set<String> {
        Set(journal.pendingRows().map(\.cardID))
    }

    // MARK: - Deck assembly

    private func deck(cards: [FsrsCard], dueCount: Int, isFromCache: Bool) -> ReviewsDeck {
        ReviewsDeck(
            cards: cards,
            dueCount: dueCount,
            pendingCardIDs: journalPendingCardIDs(),
            heldCardIDs: Set(journal.heldRows().map(\.cardID)),
            isFromCache: isFromCache
        )
    }

    private func cachedCard(_ cardID: String) -> FsrsCard? {
        memCache?.cards.first { $0.cardId == cardID }
    }

    // MARK: - Cache management

    /// Applies a **server-authoritative** card to the cached deck. The due count
    /// is recomputed only from cards the server has scheduled, so it can never
    /// advance ahead of the server.
    private func replaceInCache(_ updated: FsrsCard) {
        guard var entry = memCache else { return }
        if let idx = entry.cards.firstIndex(where: { $0.cardId == updated.cardId }) {
            entry.cards[idx] = updated
        }
        entry.dueCount = entry.cards.filter { $0.isDue() }.count
        memCache = entry
        persistToDisk(cards: entry.cards, dueCount: entry.dueCount)
    }

    private func persistToDisk(cards: [FsrsCard], dueCount: Int) {
        guard let container = modelContainer,
              let accountID = journal.accountID, !accountID.isEmpty else { return }
        let envelope = ReviewsCacheEnvelope(cards: cards, dueCount: dueCount)
        guard let data = try? JSONCoding.encoder.encode(envelope),
              let json = String(data: data, encoding: .utf8) else { return }
        let key = reviewsCacheKey(accountID)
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
        try? context.save()
    }

    private func loadFromDisk() -> ReviewsCacheEnvelope? {
        guard let container = modelContainer,
              let accountID = journal.accountID, !accountID.isEmpty else { return nil }
        let key = reviewsCacheKey(accountID)
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        guard let entry = (try? context.fetch(descriptor))?.first,
              let data = entry.value.data(using: .utf8) else { return nil }
        return try? JSONCoding.decoder.decode(ReviewsCacheEnvelope.self, from: data)
    }

    // MARK: - Cache invalidation

    public func invalidate() {
        memCache = nil
    }
}
