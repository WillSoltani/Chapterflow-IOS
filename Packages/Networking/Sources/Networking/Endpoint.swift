import Foundation

/// The HTTP methods the API uses.
public enum HTTPMethod: String, Sendable {
    case get = "GET"
    case post = "POST"
    case patch = "PATCH"
    case put = "PUT"
    case delete = "DELETE"
}

/// A value-type description of a single API request, resolved against
/// `AppConfig.apiBaseURL` by the ``APIClient``. `Sendable`: any request body is
/// encoded to `Data` at construction, so it can cross actor boundaries freely.
///
/// Request bodies live in `EndpointWireBodies.swift`; this type, ``HTTPMethod``
/// and its initializers must stay HERE — the contract verifier resolves all
/// three from this exact path and recognises no factory without them.
public struct Endpoint: Sendable, Equatable {
    /// The HTTP method.
    public let method: HTTPMethod
    /// The path appended to the API base URL, e.g. `/book/books`. Must begin
    /// with a leading slash.
    public let path: String
    /// Query items appended to the URL. Empty when there are none.
    public let query: [URLQueryItem]
    /// The pre-encoded JSON request body, or `nil` for bodyless requests.
    public let httpBody: Data?
    /// Whether the request must carry `Authorization: Bearer <id_token>`.
    public let requiresAuth: Bool
    /// An explicit reliability override. Existing endpoint factories leave this
    /// unset so the conservative HTTP-method default remains authoritative.
    var reliabilityPolicyOverride: EndpointReliabilityPolicy? = nil
    /// Stable client mutation identity → `Idempotency-Key` header; stamped by
    /// ``APIClientProtocol/send(_:idempotencyKey:)`` for retryable durable writes.
    public internal(set) var idempotencyKey: String? = nil

    /// Creates an endpoint with an already-encoded (or absent) body.
    public init(
        method: HTTPMethod, path: String, query: [URLQueryItem] = [],
        httpBody: Data? = nil, requiresAuth: Bool = true
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.httpBody = httpBody
        self.requiresAuth = requiresAuth
    }

    /// Creates an endpoint, encoding `body` with the shared ``JSONCoding/encoder``.
    public init<Body: Encodable>(
        method: HTTPMethod, path: String, query: [URLQueryItem] = [],
        body: Body, requiresAuth: Bool = true
    ) throws {
        self.init(
            method: method, path: path, query: query,
            httpBody: try JSONCoding.encoder.encode(body),
            requiresAuth: requiresAuth
        )
    }
}

/// A namespaced factory for the endpoints the app consumes. Feature packages
/// add more as they come online; this seed set covers the foundational flows.
///
/// Paths follow the catalog in `docs/PLAN.md` §3.3. Content GETs that the server
/// serves publicly (e.g. the book catalog) are marked `requiresAuth: false`.
public enum Endpoints {
    /// `GET /auth/session` → `{ loggedIn, user }`.
    public static func getSession() -> Endpoint {
        Endpoint(method: .get, path: "/auth/session", requiresAuth: true)
    }

    /// `GET /book/books` → `{ books: [...] }` (public, cacheable).
    public static func getBooks() -> Endpoint {
        Endpoint(method: .get, path: "/book/books", requiresAuth: false)
    }

    /// `GET /book/search-index` → `{ books: [{bookId, title, author, categories, tags, chapters}] }`.
    /// Returns the full search index with per-book chapter titles for client-side filtering.
    /// Public and cacheable — does not require auth.
    public static func getSearchIndex() -> Endpoint {
        Endpoint(method: .get, path: "/book/search-index", requiresAuth: false)
    }

    /// `GET /book/books/{bookId}` → book detail + manifest.
    public static func getBook(id: String) -> Endpoint {
        Endpoint(method: .get, path: "/book/books/\(id)", requiresAuth: false)
    }

    /// `GET /book/books/{bookId}/chapters/{n}` → `{ chapter, progress }`.
    /// - Parameter mode: an optional reading-depth variant (`?mode=`).
    public static func getChapter(bookId: String, n: Int, mode: String? = nil) -> Endpoint {
        Endpoint(
            method: .get,
            path: "/book/books/\(bookId)/chapters/\(n)",
            query: mode.map { [URLQueryItem(name: "mode", value: $0)] } ?? [],
            requiresAuth: true
        )
    }

    /// `GET /book/books/{bookId}/chapters/{n}/quiz` → `{ quiz, progress }`.
    /// - Parameter tone: an optional tone preference (`?tone=`).
    public static func getQuiz(bookId: String, n: Int, tone: String? = nil) -> Endpoint {
        Endpoint(
            method: .get,
            path: "/book/books/\(bookId)/chapters/\(n)/quiz",
            query: tone.map { [URLQueryItem(name: "tone", value: $0)] } ?? [],
            requiresAuth: true
        )
    }

    /// `GET /book/me/entitlements` → `{ entitlement, paywall }`.
    public static func getEntitlements() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/entitlements", requiresAuth: true)
    }

    /// `GET /book/me/progress` → `{ progress: [...] }` — per-book reading progress overview.
    public static func getProgressOverview() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/progress", requiresAuth: true)
    }

    /// `GET /book/me/saved` → `{ savedBookIds: [...] }` — the user's saved book IDs.
    public static func getSavedBooks() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/saved", requiresAuth: true)
    }

    /// `POST /book/me/saved` → `{ savedBookIds: [...] }` — toggle a book's saved state.
    public static func toggleSaved(bookId: String, saved: Bool) throws -> Endpoint {
        try Endpoint(method: .post, path: "/book/me/saved",
                     body: SavedToggleBody(bookId: bookId, saved: saved))
    }

    /// `GET /book/me/books/{bookId}/state` → `{ state, applicationStates }`.
    public static func getBookState(bookId: String) -> Endpoint {
        Endpoint(method: .get, path: "/book/me/books/\(bookId)/state", requiresAuth: true)
    }

    /// `POST /book/me/books/{bookId}/start` — start/own a book (consumes a free slot or requires Pro).
    public static func startBook(bookId: String) throws -> Endpoint {
        try Endpoint(method: .post, path: "/book/me/books/\(bookId)/start", body: EmptyRequestBody())
    }

    // MARK: - Reader

    /// `PATCH /book/me/books/{bookId}/state` — advance the cursor (forward-only; gating is server-truth).
    /// Only sends `lastReadChapterId` and `currentChapterId` — never touches locked/completed sets.
    public static func patchBookCursor(bookId: String, chapterId: String) throws -> Endpoint {
        try Endpoint(
            method: .patch,
            path: "/book/me/books/\(bookId)/state",
            body: CursorPatchBody(lastReadChapterId: chapterId, currentChapterId: chapterId)
        )
    }

    /// `PATCH /book/me/books/{bookId}/state` — persist the user's preferred reading variant for a book.
    ///
    /// Server stores `preferredVariant` in `BookProgress`. Best-effort; caller may discard the result.
    public static func patchBookPreferredVariant(bookId: String, preferredVariant: String) throws -> Endpoint {
        try Endpoint(
            method: .patch,
            path: "/book/me/books/\(bookId)/state",
            body: PreferredVariantBody(preferredVariant: preferredVariant)
        )
    }

    // MARK: - Engagement

    /// `GET /book/me/dashboard` → `{ dashboard: { ... } }`.
    public static func getDashboard() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/dashboard", requiresAuth: true)
    }

    /// `GET /book/me/streak` → `{ streak: { ... } }`.
    public static func getStreak() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/streak", requiresAuth: true)
    }

    /// `GET /book/me/flow-points` → `{ summary: {balance…}, rewards, recentTransactions, … }`.
    public static func getFlowPoints() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/flow-points", requiresAuth: true)
    }

    /// `GET /book/me/shop` → `{ items, giftAFriend, balance, currentTier }` (cosmetics only).
    public static func getShop() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/shop", requiresAuth: true)
    }

    /// `POST /book/me/flow-points/redeem` with exactly `{"rewardId":…}`
    /// (`redeem/route.ts:51-54`) → `{ ok, rewardId, balance, message }`.
    /// The server has no equip action; cosmetics are bought via `purchaseShopItem`.
    public static func redeemFlowPoints(rewardId: String) throws -> Endpoint {
        try Endpoint(
            method: .post,
            path: "/book/me/flow-points/redeem",
            body: RedeemFlowPointsBody(rewardId: rewardId)
        )
    }

    /// `GET /book/me/badges` → `{ badges: [...] }`.
    public static func getBadges() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/badges", requiresAuth: true)
    }

    // MARK: - Reviews (FSRS spaced repetition)

    /// `GET /book/me/reviews` → `{ cards: [...], count: Int }` — cards due today.
    ///
    /// - Parameter limit: Maximum cards to return (server cap 50, default 20).
    /// - Parameter bookId: Optional filter to a single book's cards.
    public static func getReviews(limit: Int = 20, bookId: String? = nil) -> Endpoint {
        var query: [URLQueryItem] = []
        if limit != 20 { query.append(URLQueryItem(name: "limit", value: "\(min(limit, 50))")) }
        if let bookId { query.append(URLQueryItem(name: "bookId", value: bookId)) }
        return Endpoint(method: .get, path: "/book/me/reviews", query: query, requiresAuth: true)
    }

    /// `POST /book/me/reviews/{cardId}` → `{ card: FsrsCard }` — submit a review grade.
    ///
    /// - Parameters:
    ///   - cardId: The card being graded.
    ///   - rating: FSRS rating 1=Again, 2=Hard, 3=Good, 4=Easy.
    public static func gradeReviewCard(cardId: String, rating: Int) throws -> Endpoint {
        let encoded = cardId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cardId
        return try Endpoint(
            method: .post,
            path: "/book/me/reviews/\(encoded)",
            body: ReviewGradeBody(rating: rating)
        )
    }

    /// `GET /book/me/tier` → the flat tier body (`me/tier/route.ts:16-36`): `currentTier`,
    /// per-metric counts, a `nextTier` object (`null` at the top tier) and the `tiers` ladder.
    /// There is no promotion flag and no overall-progress fraction.
    public static func postTier() throws -> Endpoint {
        Endpoint(method: .get, path: "/book/me/tier", requiresAuth: true)
    }

    // MARK: - Social

    /// `GET /book/me/profile` → `{ profile: OwnProfile }`.
    public static func getMyProfile() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/profile", requiresAuth: true)
    }

    /// `GET /book/me/gifts/{code}` — preview a gift before claiming.
    ///
    /// Returns the gift details (type, sender, status, expiry) so the UI can
    /// show a preview screen before the user commits to claiming.
    /// Throws `.notFound` when the code does not exist.
    public static func getGift(code: String) -> Endpoint {
        Endpoint(method: .get, path: "/book/me/gifts/\(code)", requiresAuth: true)
    }

    /// `POST /book/me/gifts/{code}/claim` — claim a gift code.
    ///
    /// The server activates the entitlement. Always re-fetch entitlements after
    /// success — never grant Pro client-side.
    /// Throws `.server(code: "gift_already_claimed", ...)` if redeemed.
    /// Throws `.server(code: "gift_expired", ...)` if the code is expired.
    public static func claimGift(code: String) throws -> Endpoint {
        try Endpoint(method: .post, path: "/book/me/gifts/\(code)/claim", body: EmptyRequestBody())
    }

    /// `POST /book/me/gifts` — create a new shareable gift code.
    ///
    /// - Parameter giftType: The product to gift (e.g. `"pro_week"`).
    /// Returns the newly created `Gift` containing the unique share code.
    public static func createGift(giftType: String) throws -> Endpoint {
        try Endpoint(method: .post, path: "/book/me/gifts", body: CreateGiftBody(giftType: giftType))
    }

    /// `PATCH /book/me/settings` — persists editable profile fields (display name, avatar emoji, etc.).
    public static func updateSettings<Body: Encodable>(_ body: Body) throws -> Endpoint {
        try Endpoint(method: .patch, path: "/book/me/settings", body: body)
    }

    /// `GET /book/users/{userId}/profile` → `{ profile: PublicProfile }`.
    public static func getPublicProfile(userId: String) -> Endpoint {
        Endpoint(method: .get, path: "/book/users/\(userId)/profile", requiresAuth: true)
    }
    // MARK: - Notebook

    /// `POST /book/me/notebook` — create a highlight entry.
    ///
    /// Encodes exactly the keys the deployed route reads: `bookId`, integer
    /// `chapterNumber`, `type`, top-level `snippet`, `color`, and the
    /// backend-shaped `anchor` (`notebook-highlights-core.ts:178-195`).
    ///
    /// Two create gaps remain OPEN and are recorded in the drift ledger: no
    /// native producer supplies `chapterNumber` yet, and the route serves
    /// highlights only. Both are refused HERE, before transport, so no caller
    /// spends a round trip on a body the route must reject.
    ///
    /// - Throws: ``NotebookContractError/unsupportedEntryType(_:)`` for a
    ///   note/bookmark create (`notebook-highlights-core.ts:178-185`) and
    ///   ``NotebookContractError/missingChapterNumber`` when the required
    ///   integer `chapterNumber` is absent (`…-core.ts:156-161,186-194`).
    public static func postNotebookEntry(_ body: NotebookEntryRequest) throws -> Endpoint {
        guard body.type == NotebookEntryRequest.servableType else {
            throw NotebookContractError.unsupportedEntryType(body.type)
        }
        guard body.chapterNumber != nil else {
            throw NotebookContractError.missingChapterNumber
        }
        return try Endpoint(method: .post, path: "/book/me/notebook", body: body)
    }

    /// `GET /book/me/notebook` — list notebook entries, optionally filtered.
    ///
    /// The chapter filter reads an INTEGER `chapter` param
    /// (`notebook/route.ts:44-49`); the native string `chapterId` was silently
    /// ignored, returning unfiltered entries.
    public static func getNotebook(bookId: String? = nil, chapter: Int? = nil) -> Endpoint {
        var query: [URLQueryItem] = []
        if let bookId { query.append(URLQueryItem(name: "bookId", value: bookId)) }
        if let chapter { query.append(URLQueryItem(name: "chapter", value: String(chapter))) }
        return Endpoint(method: .get, path: "/book/me/notebook", query: query)
    }

    /// `DELETE /book/me/notebook?id=` — remove a highlight entry.
    ///
    /// There is no `/book/me/notebook/{entryId}` route; the deployed handler
    /// reads the id from the query (`notebook/route.ts:244-249`) and resolves the
    /// BARE highlight id, so a namespaced `"highlight:<uuid>"` is normalised.
    public static func deleteNotebookEntry(entryId: String) -> Endpoint {
        Endpoint(
            method: .delete,
            path: "/book/me/notebook",
            query: [URLQueryItem(name: "id", value: NotebookEntryID.bareHighlightId(entryId))]
        )
    }

    /// `PATCH /book/me/notebook` — update a highlight's colour, snippet, or anchor.
    ///
    /// The id travels in the BODY as `highlightId` (`notebook/route.ts:226`), and
    /// the route applies only `color` / `snippet` / `anchor`. A note's `content`
    /// or `tags` have no deployed update route and are therefore not encoded —
    /// and a body carrying nothing else is refused here rather than sent as a
    /// `{ highlightId }`-only body the route rejects with 400 `invalid_input`.
    ///
    /// - Throws: ``NotebookContractError/unsupportedUpdateFields`` when
    ///   ``NotebookUpdateRequest/hasServerApplicableFields`` is false
    ///   (`notebook-highlights-core.ts:208-221`).
    public static func patchNotebookEntry(
        entryId: String, body: NotebookUpdateRequest
    ) throws -> Endpoint {
        guard body.hasServerApplicableFields else {
            throw NotebookContractError.unsupportedUpdateFields
        }
        return try Endpoint(
            method: .patch,
            path: "/book/me/notebook",
            body: NotebookUpdateWireBody(
                highlightId: NotebookEntryID.bareHighlightId(entryId),
                color: body.color,
                snippet: body.snippet,
                anchor: body.anchor
            )
        )
    }

    // MARK: - Reading & listening sessions

    /// `POST /book/me/reading-sessions` — records `deltaMs` of newly-elapsed
    /// active reading.
    ///
    /// An increment SINK, not a session lifecycle: an integer `deltaMs` in
    /// 1…3_600_000 is required and the answer carries no session identity
    /// (`…/reading-sessions/route.ts:52,135`).
    ///
    /// - Parameter increment: its `occurredAt` picks the server-side reading-DAY
    ///   bucket, so a post replayed from the outbox lands on the day it was read.
    /// - Throws: ``ReadingSessionContractError/deltaOutOfRange(_:)`` instead of
    ///   sending a request the deployed validator would reject with 400.
    public static func postReadingSessionEvent(
        event: String, bookId: String, chapterId: String,
        sessionId: String?, increment: ReadingSessionIncrement
    ) throws -> Endpoint {
        try Endpoint(
            method: .post,
            path: "/book/me/reading-sessions",
            body: try ReadingSessionEventBody(
                event: event, bookId: bookId, chapterId: chapterId,
                sessionId: sessionId, increment: increment
            )
        )
    }

    /// `POST /book/me/reading-sessions` — an audio listening increment.
    ///
    /// Listening is credited by exactly the mechanism reading uses: `deltaMs`.
    /// `event`, `sessionId`, `listeningSeconds`, and `source` are correlation
    /// context only — the route reads `bookId`, `deltaMs`, and `occurredAt`
    /// (`route.ts:44-60`) and no deployed handler reads a `source` key.
    ///
    /// `listeningSeconds` must be WALL-CLOCK *active* listening since the last
    /// posted event, never media position: at 2.0x, 30 s of listening is 30 s
    /// and a skip adds nothing. `AudioPlayerModel` measures it with a
    /// ``ReadingSessionAccrual``. A lifecycle-only event is refused, not padded.
    ///
    /// - Parameter occurredAt: when the interval ENDED — it picks the reading DAY (`route.ts:56-60`). Every producer that measured an interval passes it, live post and outbox replay alike: a banked interval is re-offered verbatim for up to 24 h, so an attempt that first fails at 23:58 and succeeds at 00:05 must still be credited to the day it was listened to. `nil` only where no interval was measured, and the route then defaults to server now.
    /// - Throws: ``ReadingSessionContractError/deltaOutOfRange(_:)`` when the
    ///   increment is absent, non-finite, or rounds below one millisecond.
    public static func postAudioSessionEvent(
        event: String, bookId: String, chapterNumber: Int,
        sessionId: String?, listeningSeconds: Double?, occurredAt: Date? = nil
    ) throws -> Endpoint {
        try Endpoint(
            method: .post,
            path: "/book/me/reading-sessions",
            body: try AudioSessionEventBody(
                event: event, bookId: bookId, chapterNumber: chapterNumber,
                sessionId: sessionId, listeningSeconds: listeningSeconds, occurredAt: occurredAt
            )
        )
    }

    // MARK: - Seasonal Events

    /// `GET /book/events/active` → `{ events: [EventDefinition & {participation?}] }`.
    public static func getActiveEvent() -> Endpoint {
        Endpoint(method: .get, path: "/book/events/active", requiresAuth: true)
    }

    /// `POST /book/me/events/{eventId}/join` → `{ participation, isNew }`.
    public static func joinEvent(eventId: String) throws -> Endpoint {
        try Endpoint(method: .post, path: "/book/me/events/\(eventId)/join", body: EmptyRequestBody())
    }

    /// `GET /book/me/events/{eventId}/progress` → `{ progress }`; 404 `not_joined`.
    /// The route is GET-only: event progress is recorded by the server (OD-07).
    public static func getEventProgress(eventId: String) -> Endpoint {
        Endpoint(method: .get, path: "/book/me/events/\(eventId)/progress", requiresAuth: true)
    }

    // MARK: - Journeys

    /// `GET /book/books/journeys` → `{ journeys: [...] }` — all available journey paths.
    public static func getJourneys() -> Endpoint {
        Endpoint(method: .get, path: "/book/books/journeys", requiresAuth: true)
    }

    /// `GET /book/me/journeys/{id}` → `{ journey }` with nested `progress` (absent = not started).
    public static func getUserJourney(id: String) -> Endpoint {
        Endpoint(method: .get, path: "/book/me/journeys/\(id)", requiresAuth: true)
    }

    /// `POST /book/me/journeys/{id}/start` → `{ journey: <flat progress item>, started: true }`;
    /// 409 `already_started`, 400 `max_journeys`.
    public static func startJourney(id: String) throws -> Endpoint {
        try Endpoint(method: .post, path: "/book/me/journeys/\(id)/start", body: EmptyRequestBody())
    }

    /// `GET /book/books/{bookId}/concept-graph` → `{ concepts, edges, chapterIntroduces, chapterRequires }`.
    public static func getConceptGraph(bookId: String) -> Endpoint {
        Endpoint(method: .get, path: "/book/books/\(bookId)/concept-graph", requiresAuth: true)
    }

    /// `POST /book/books/{bookId}/ask` — AI Q&A (daily-limited).
    ///
    /// Returns `{ answer, citations, remainingQuestions? }`.
    ///
    /// - Parameters:
    ///   - bookId: The book being asked about.
    ///   - question: The user's question text.
    ///   - selectionContext: Optional passage the user highlighted in the reader;
    ///     grounds the answer in that excerpt.
    ///   - tone: Optional reading-tone preference string (`gentle`/`direct`/`competitive`).
    ///   - conversationHistory: Prior Q&A turns for thread context; nil → fresh question.
    public static func askBook(
        bookId: String, question: String, selectionContext: String? = nil,
        tone: String? = nil, conversationHistory: [AskConversationTurn]? = nil
    ) throws -> Endpoint {
        try Endpoint(
            method: .post,
            path: "/book/books/\(bookId)/ask",
            body: AskBookBody(
                question: question, context: selectionContext,
                tone: tone, history: conversationHistory
            )
        )
    }

    // MARK: - AI / Depth recommendation

    /// `GET /book/me/books/{bookId}/depth-recommendation`
    /// → `{ recommendedDepth, confidence }`.
    ///
    /// Returns an adaptive reading-depth recommendation based on the user's
    /// engagement history. Confidence < 0.7 should be treated as "no suggestion".
    public static func getDepthRecommendation(bookId: String) -> Endpoint {
        Endpoint(method: .get, path: "/book/me/books/\(bookId)/depth-recommendation", requiresAuth: true)
    }

    // MARK: - Audio narration

    /// `GET /book/books/{bookId}/chapters/{n}/audio?mode=plan` → the RAW
    /// `AudioNarrationPlan` (audio/route.ts:549; no `{ plan }` envelope), which
    /// both consumers decode directly (ledger `audio-plan.get`, closed). BILLABLE:
    /// the route renders narration on demand, so automatic callers are capped.
    /// Segment URLs are presigned and stop working at the plan's `expiresAt`.
    public static func getAudioPlan(bookId: String, chapterNumber: Int) -> Endpoint {
        Endpoint(
            method: .get,
            path: "/book/books/\(bookId)/chapters/\(chapterNumber)/audio",
            query: [URLQueryItem(name: "mode", value: "plan")],
            requiresAuth: true
        )
    }

    // MARK: - Commitments

    /// `GET /book/me/commitments` → `{ commitments: [...] }`. The only commitment
    /// read: there is no item GET, so a detail is derived from this list.
    public static func getCommitments() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/commitments", requiresAuth: true)
    }

    /// `POST /book/me/commitments` with exactly `{bookId, chapterNumber, ifThenPlan,
    /// followUpDays}` (`me/commitments/route.ts:27-36`) → `{ commitment, created }`.
    ///
    /// Pass `chapterNumber` and `ifThenPlan`: a missing or < 1 chapter, a plan
    /// outside 10–500 characters, or a follow-up other than 3 or 7 days is
    /// refused here, before anything is sent. The `chapterId`/`ifStatement`/
    /// `thenStatement` labels remain only so the W5-owned SyncEngine commitment
    /// drain (no production producer) still compiles: the chapter number is read
    /// from a `"<bookId>-chNN"` chapter id, and an unreadable one is omitted, so
    /// the server refuses it, never sent as `0`; the plan is composed by
    /// ``CommitmentPlan``'s one rule.
    public static func createCommitment(
        bookId: String, chapterId: String? = nil, ifStatement: String? = nil,
        thenStatement: String? = nil, chapterNumber: Int? = nil, ifThenPlan: String? = nil,
        followUpDays: Int
    ) throws -> Endpoint {
        let number = chapterNumber ?? chapterId.flatMap { CommitmentChapterReference(chapterId: $0).number }
        let plan = ifThenPlan ?? ifStatement.map { CommitmentPlan(trigger: $0, action: thenStatement ?? "").text }
        return try Endpoint(
            method: .post,
            path: "/book/me/commitments",
            body: CreateCommitmentBody(
                validatingBookId: bookId, chapterNumber: number, ifThenPlan: plan, followUpDays: followUpDays,
                requireChapter: chapterId == nil
            )
        )
    }

    /// `PATCH /book/me/commitments/{id}` (`[commitmentId]/route.ts:26-170`).
    ///
    /// `.complete` sends `{"action":"complete","followThroughReflection":…,"outcome"?}`
    /// (10–1000 characters); `.skip` sends `{"action":"skip"}`. The
    /// `reflection`/`outcomeRawValue` labels (the W5-owned SyncEngine drain) mean
    /// "complete" with that reflection.
    public static func updateCommitment(
        id: String, reflection: String? = nil, outcomeRawValue: String? = nil,
        action: CommitmentFollowUpAction = .complete
    ) throws -> Endpoint {
        try Endpoint(
            method: .patch,
            path: "/book/me/commitments/\(id)",
            body: UpdateCommitmentBody(validating: action, reflection: reflection, outcome: outcomeRawValue)
        )
    }

    // MARK: - Reading Pairs

    /// `GET /book/me/pairs` → `{ pairs: [...] }`.
    public static func getPairs() -> Endpoint {
        Endpoint(method: .get, path: "/book/me/pairs", requiresAuth: true)
    }

    /// `POST /book/me/pairs/invite` → `{ code, inviteLink, expiresAt }`.
    public static func createPairInvite() throws -> Endpoint {
        try Endpoint(method: .post, path: "/book/me/pairs/invite", body: EmptyRequestBody())
    }

    /// `POST /book/me/pairs/accept/{code}` → `{ pair }`.
    public static func acceptPairInvite(code: String) throws -> Endpoint {
        try Endpoint(method: .post, path: "/book/me/pairs/accept/\(code)", body: EmptyRequestBody())
    }

    /// `GET /book/me/pairs/{partnerId}` → `{ pair }`.
    public static func getPair(partnerId: String) -> Endpoint {
        Endpoint(method: .get, path: "/book/me/pairs/\(partnerId)", requiresAuth: true)
    }

    /// `DELETE /book/me/pairs/{partnerId}` — end the partnership.
    public static func deletePair(partnerId: String) -> Endpoint {
        Endpoint(method: .delete, path: "/book/me/pairs/\(partnerId)", requiresAuth: true)
    }

    /// `POST /book/me/pairs/{partnerId}/nudge` — send a nudge notification.
    public static func nudgePartner(partnerId: String) throws -> Endpoint {
        try Endpoint(method: .post, path: "/book/me/pairs/\(partnerId)/nudge", body: EmptyRequestBody())
    }
}
