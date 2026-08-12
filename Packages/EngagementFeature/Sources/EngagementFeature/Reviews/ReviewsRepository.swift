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

// MARK: - Grade dispatch trigger

/// Hands this account's journaled review grades to the app's single mutation
/// dispatcher and returns when that pass is done.
///
/// Composed at the session root as `SyncEngine.drainPendingWork(userId:)`. `nil`
/// in previews and unit tests that compose no engine: grades are then journaled
/// and reported as pending, never sent — which is honest, because nothing is
/// there to send them.
public typealias ReviewGradeDispatchTrigger = @Sendable () async -> Void

// MARK: - ReviewsRepository

/// Data layer for the FSRS spaced-repetition reviews feature.
///
/// Responsibilities:
/// - Fetch due cards from `GET /book/me/reviews` with local SwiftData caching.
/// - Make a grade **durable before it is sent**, in the shared account-scoped
///   mutation journal, and hand it to the one dispatcher that sends it.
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
/// ### One owner of the queue
///
/// This repository does **not** send journaled grades. `PendingMutation` has a
/// single dispatcher — `SyncEngine`, whose `reviewGrade` case POSTs
/// `/book/me/reviews/{cardId}` and whose `SyncStore.fetchPendingMutations`
/// claims *every* non-quarantined row for the account, resetting `inflight` rows
/// back to `pending` as it goes. A drain loop here would race it: a background
/// refresh could have a row on the wire while a pull-to-refresh sent the same
/// row again. The deployed route ignores `Idempotency-Key` and dedupes only
/// inside a 5 s window, so past that window the reader's FSRS schedule advances
/// twice and the review is logged twice — and both drainers would burn the
/// 8-attempt quarantine budget at double rate.
///
/// So the flow is: journal the grade, hand it over
/// (``ReviewGradeDispatchTrigger``), and read the journal back to learn what
/// happened. The row is gone → the server applied it. The row is still there →
/// it is still owed.
///
/// One consequence to know: retry accounting is now the engine's repo-wide
/// policy, so an attempt made while offline counts toward the 8-attempt
/// quarantine ceiling — the feature-local drainer this replaces exempted
/// offline. A quarantined grade is still held, still counted, still surfaced,
/// and its card is still offered again (``ReviewsDeck/heldCardIDs``), so nothing
/// is lost; it simply stops retrying by itself.
///
/// ### One identity per grade
///
/// The journal row's `mutationId` is also the request's `Idempotency-Key`,
/// reused verbatim on every retry and after every relaunch. The deployed route
/// (`app/app/api/book/me/reviews/[cardId]/route.ts:19-28,73-86`) does not read
/// that header today, so exactly-once rests on there being one dispatcher that
/// deletes a row only on acknowledgement. Honoring the header server-side is the
/// remaining backend work.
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
    private let dispatchGrades: ReviewGradeDispatchTrigger?

    // MARK: Grade identity

    /// Identifies this repository instance so two live instances can never mint
    /// the same mutation id. Never a shared literal.
    private let instanceID = UUID().uuidString
    private var gradeSequence: UInt64 = 0

    // MARK: Confirmed-but-unread schedules

    /// Cards whose grade the dispatcher has applied and whose new schedule has
    /// not been read back from the server yet.
    ///
    /// The dispatcher deletes the journal row the moment the server acknowledges
    /// it and discards the response, so after that the journal can no longer
    /// answer "have I already graded this card?" — and answering "no" twice is a
    /// grade applied twice. This set answers it until a fresh server deck lands,
    /// which is the only thing that can say what the card's schedule now is.
    private var awaitingScheduleCardIDs: Set<String> = []

    // MARK: In-memory cache

    private struct MemEntry {
        var cards: [FsrsCard]
        var dueCount: Int
        let storedAt: Date
        var isFromCache: Bool
        /// The cards this deck could not describe when it was stored. When that
        /// set has moved on — a grade was journaled, or the dispatcher applied
        /// one — the deck is out of date whatever its age, and serving it would
        /// re-offer a card the reader has already answered.
        var unsettledCardIDs: Set<String>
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
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        dispatchGrades: ReviewGradeDispatchTrigger? = nil
    ) {
        self.apiClient = apiClient
        self.modelContainer = modelContainer
        self.workPermit = workPermit
        self.journal = ReviewGradeJournal(container: modelContainer, accountID: accountID)
        self.dispatchGrades = dispatchGrades
    }

    // MARK: - Fetch due cards

    /// Returns the user's review deck: server cards and due count, plus the
    /// grades this device is still holding for the server.
    ///
    /// - Online: fetches `GET /book/me/reviews` and caches the result.
    /// - Offline: returns the last cached deck (memory → disk → `AppError.offline`),
    ///   flagged as cached so the UI can say so.
    ///
    /// Before fetching, hands this account's journaled grades to the dispatcher
    /// so the server sees them before it computes a fresh deck.
    public func fetchDueCards(forceRefresh: Bool = false) async throws -> ReviewsDeck {
        let ticket = try workPermit.begin()
        await handOffJournaledGrades(ticket: ticket)
        try workPermit.validate(ticket)

        let unsettled = unsettledCardIDs()
        if !forceRefresh, let entry = memCache, !entry.isStale(ttl: cacheTTL),
           entry.unsettledCardIDs == unsettled {
            return deck(cards: entry.cards, dueCount: entry.dueCount, isFromCache: entry.isFromCache)
        }

        do {
            let resp: ReviewsResponse = try await apiClient.send(Endpoints.getReviews())
            try workPermit.commit(ticket) {
                // The server has just told us every card's real schedule, so the
                // confirmed-but-unread set is answered and cleared here — and
                // only here.
                awaitingScheduleCardIDs.removeAll()
                memCache = MemEntry(
                    cards: resp.cards, dueCount: resp.dueCount, storedAt: Date(),
                    isFromCache: false, unsettledCardIDs: unsettledCardIDs()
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
                        storedAt: Date(), isFromCache: true, unsettledCardIDs: unsettled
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
    /// The grade is written to the shared account-scoped journal **before**
    /// anything is sent, so a kill, a crash, or any transport failure leaves the
    /// reader's work on disk. It is then handed to the one dispatcher; the
    /// journal itself reports the outcome. The receipt states plainly whether the
    /// server agreed (``ReviewGradeReceipt/Durability/confirmed``), whether the
    /// grade is durably queued (``ReviewGradeReceipt/Durability/pendingSync``),
    /// or whether nothing could be saved at all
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

        // Already applied by the dispatcher, which deleted the row. Without this
        // the journal would look empty and a repeat tap would grade the card a
        // second time. The new schedule is not known here, so no card is carried.
        if awaitingScheduleCardIDs.contains(card.cardId) {
            return ReviewGradeReceipt(card: nil, durability: .confirmed)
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

        // Durable. Hand it to the dispatcher and let the journal answer.
        guard let dispatchGrades else {
            return ReviewGradeReceipt(card: projection, durability: .pendingSync)
        }
        await dispatchGrades()
        // Re-validate before touching this account's in-memory state: the scope
        // may have ended while the pass ran. The row itself is durable and still
        // hers either way.
        try workPermit.validate(ticket)

        guard !journal.contains(mutationID: mutationID) else {
            // Still owed — offline, a 5xx, a held row. Nothing was lost and
            // nothing advanced.
            return ReviewGradeReceipt(card: projection, durability: .pendingSync)
        }
        awaitingScheduleCardIDs.insert(card.cardId)
        return ReviewGradeReceipt(card: nil, durability: .confirmed)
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

    // MARK: - Hand journaled grades to the dispatcher

    /// Hands this account's outstanding grades to the single dispatcher and
    /// waits for that pass, so the server has them before it computes a deck.
    ///
    /// Nothing is sent here. Whether a row applies, is retried, or is quarantined
    /// is the dispatcher's decision and the dispatcher's bookkeeping — this
    /// repository only reads the result back out of the journal.
    ///
    /// The wait is taken only when this account actually owes a grade, so opening
    /// Reviews with an empty queue never blocks on an unrelated drain.
    private func handOffJournaledGrades(ticket: UInt64) async {
        guard let dispatchGrades, journal.isAvailable else { return }
        guard !journal.pendingRows().isEmpty else { return }
        do {
            try workPermit.validate(ticket)
        } catch {
            return
        }
        await dispatchGrades()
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

    private func journalPendingCardIDs() -> Set<String> {
        Set(journal.pendingRows().map(\.cardID))
    }

    /// Cards a cached deck cannot honestly describe: a grade is still owed for
    /// them, or one was applied and the new schedule has not been read back.
    private func unsettledCardIDs() -> Set<String> {
        journalPendingCardIDs().union(awaitingScheduleCardIDs)
    }

    // MARK: - Deck assembly

    private func deck(cards: [FsrsCard], dueCount: Int, isFromCache: Bool) -> ReviewsDeck {
        ReviewsDeck(
            cards: cards,
            dueCount: dueCount,
            pendingCardIDs: journalPendingCardIDs(),
            heldCardIDs: Set(journal.heldRows().map(\.cardID)),
            awaitingScheduleCardIDs: awaitingScheduleCardIDs,
            legacyHeldGradeCount: journal.legacyUnattributedCount(),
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
    ///
    /// Only the no-durable-store path reaches this: a journaled grade is applied
    /// by the dispatcher, which discards the response, so there is no server card
    /// to write back and the deck is re-read instead.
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
