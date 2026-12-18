import Models
import Networking

/// The single async data-layer contract for all of Lane S — profile, pairs,
/// reflections, share cards, and safety. Gifts and referrals are not here:
/// OD-11 removed them from iOS, and no production path calls their routes.
///
/// Concrete implementations:
/// - ``LiveSocialRepository`` — production, network-backed.
/// - ``FakeSocialRepository`` — in-memory, for tests and previews.
///
/// Subsequent P7.x tasks add new methods to this protocol; every implementation
/// (Live + Fake) must be updated in the same PR.
public protocol SocialRepository: Sendable {

    // MARK: - Own profile

    /// Fetches the authenticated user's profile identity (id, name, avatar).
    ///
    /// Maps to `GET /book/me/profile`. Carries no figure: each Profile figure
    /// has its own read below (``ProfileStats``).
    func getMyProfile() async throws -> OwnProfile

    // MARK: - Own profile figures (one route each; `nil` = unknown, never 0)

    /// The badges lane: the number of `awards` and the earned awards to preview.
    ///
    /// Maps to `GET /book/me/badges`.
    func getMyBadgeAwards() async throws -> ProfileBadgeAwards

    /// `currentStreak`, or `nil` when the body has no integer for it.
    ///
    /// Maps to `GET /book/me/streak`.
    func getMyCurrentStreak() async throws -> Int?

    /// `summary.booksCompleted`, or `nil` when the body has no integer for it.
    ///
    /// Maps to `GET /book/me/progress`.
    func getMyBooksCompleted() async throws -> Int?

    /// `summary.balance`, or `nil` when the body has no integer for it.
    ///
    /// Maps to `GET /book/me/flow-points`.
    func getMyFlowPointsBalance() async throws -> Int?

    /// `currentTier` as the server named it (unknown names preserved), or
    /// `nil` when the body has none.
    ///
    /// Maps to `GET /book/me/tier` (`Endpoints.postTier()`, which issues GET).
    func getMyTier() async throws -> ProfileTier?

    // MARK: - Own profile writes (CL-005 iOS half)

    /// Saves the display name and returns what the server stored.
    ///
    /// Maps to `PATCH /book/me/profile` with `{"profile":{"displayName":…}}`.
    /// The caller confirms the save against
    /// ``DisplayNameUpdate/storedDisplayName``, never against the 200 alone.
    func updateDisplayName(_ displayName: String) async throws -> DisplayNameUpdate

    /// What a reading partner may see, as stored in
    /// `settings.privacy.publicProfile` (an absent key is off).
    ///
    /// Maps to `GET /book/me/settings`. Throws when it cannot be read: the
    /// caller shows the toggles as unavailable, never as defaulted.
    func getPartnerVisibility() async throws -> PartnerVisibility

    /// Saves both partner-visibility toggles and returns what the server stored
    /// afterwards (the merged settings it answers with).
    ///
    /// Maps to `PATCH /book/me/settings` with exactly
    /// `{"settings":{"privacy":{"publicProfile":{"showStreak":b,"showBooksFinished":b}}}}`.
    func updatePartnerVisibility(_ visibility: PartnerVisibility) async throws -> PartnerVisibility

    // MARK: - Public / partner profiles

    /// Fetches another user's public (read-only) profile.
    ///
    /// Maps to `GET /book/users/{userId}/profile`.
    func getPublicProfile(userId: String) async throws -> PublicProfile

    // MARK: - Reading pairs

    /// The session's own account id (the Cognito `sub`), or `nil` when this
    /// repository was built without one.
    ///
    /// A pair whose `partnerId` equals it is never stored, rendered, nudged,
    /// blocked or reported.
    func sessionAccountID() async -> String?

    /// Returns the reader's reading pairs, never one naming the reader's own
    /// account as partner.
    ///
    /// Maps to `GET /book/me/pairs` (`pairs.get`). This list is the only source
    /// of pair detail: see ``getPair(partnerId:)``.
    func getPairs() async throws -> [ReadingPair]

    /// Creates a new invite and returns its code and the server's share URL.
    ///
    /// Maps to `POST /book/me/pairs/invite`. `consent` proves the reader tapped
    /// I Agree in ``PairingConsentView`` in this presentation.
    func createInvite(consent: PairingConsent) async throws -> PairInvite

    /// Accepts a reading-pair invite by code, then re-reads the pairs list.
    ///
    /// Maps to `POST /book/me/pairs/accept/{code}`, then `GET /book/me/pairs`.
    /// The accept response's row names the accepting reader as `partnerId`, so
    /// the partner comes only from the re-read; a failed re-read is
    /// ``PairAcceptance/partnerUnknown``, not an accept failure. `consent`
    /// proves the reader tapped I Agree in this presentation.
    /// - Throws: whatever the accept POST throws (400 `pair_error`, 403 `blocked`, …).
    func acceptInvite(code: String, consent: PairingConsent) async throws -> PairAcceptance

    /// Ends the reading partnership with the given partner (server-side delete).
    ///
    /// Maps to `DELETE /book/me/pairs/{partnerId}`.
    func deletePair(partnerId: String) async throws

    /// Sends a nudge notification to the partner.
    ///
    /// Maps to `POST /book/me/pairs/{partnerId}/nudge`.
    /// - Throws: `.rateLimited` when the server enforces a cooldown.
    func nudgePartner(partnerId: String) async throws

    // MARK: - Share events

    /// Logs a share event to the server after the user shares a card.
    ///
    /// Maps to `POST /book/me/share-events`, body `{cardType, destination}` only
    /// (no `referralCode`: referrals are cut). Call it only after the share sheet
    /// reported a completed share (``ShareCardModel/shareSheetDidFinish(activityType:completed:)``).
    /// Fire-and-forget: the caller does not surface a failure to the user.
    func postShareEvent(cardType: ShareCardType, destination: ShareEventDestination) async throws

    // MARK: - Reflections

    /// Fetches the server's reflections for a chapter, one per example.
    ///
    /// Maps to `GET /book/me/reflections/{bookId}/{n}` (W1-BE-NOTEBOOK). Throws
    /// on every failure, including the deployed server's 405, a 5xx, an
    /// unreadable body and offline: a failed read is never an empty list.
    func getReflections(bookId: String, chapterN: Int) async throws -> [ChapterReflection]

    /// Returns the reflections on this device that the server has not been
    /// confirmed to hold: `.pending`, `.sent` and `.rejected` items, including
    /// any queued before reflections named their example.
    ///
    /// Never throws; reads the local outbox only.
    func getPendingReflections(bookId: String, chapterN: Int) async -> [PendingReflectionItem]

    /// Saves `text` as the reader's reflection on `exampleId` and reports what
    /// the server established (``ReflectionSaveOutcome``), never more.
    ///
    /// Maps to `POST /book/me/reflections/{bookId}/{n}` with `{exampleId,
    /// reflectionText}`. The item reaches the outbox before the send. Throws
    /// when the account scope closes before the outbox accepts the write.
    func postReflection(
        bookId: String,
        chapterN: Int,
        exampleId: String,
        text: String
    ) async throws -> ReflectionSaveOutcome

    /// The account's reflection AI-feedback client, which reads the feedback
    /// route's event stream (V2-14), or `nil` when this repository has none
    /// (fakes, previews): then no feedback control is drawn.
    nonisolated var reflectionFeedback: (any ReflectionFeedbackRepository)? { get }

    /// Requests AI feedback on a reflection's text.
    ///
    /// Maps to `POST /book/me/reflections/{bookId}/{n}/feedback`. Superseded by
    /// ``reflectionFeedback`` and called by nothing in production: it reads a
    /// JSON body, and the deployed route answers an event stream (V2-14). Kept
    /// for the tests that reference it; W6's dead-API pass owns its removal.
    func requestFeedback(
        bookId: String,
        chapterN: Int,
        exampleId: String,
        reflectionText: String
    ) async throws -> String

    /// Marks a locally-pending reflection as wanting AI feedback.
    ///
    /// Records the wish in the outbox only: nothing sends it (invariant 20).
    /// Returns the updated `PendingReflectionItem`, or `nil` if `localId` is unknown.
    func queueFeedbackForPending(localId: String) async throws -> PendingReflectionItem?

    /// Sends each `.pending` reflection of a chapter that names its example,
    /// at most once per call, and returns the chapter's local items after.
    ///
    /// A final refusal turns an item `.rejected` (kept, with its reason); a
    /// failure leaves it pending; an item without `exampleId` is never sent and
    /// never deleted. Scope cancellation is propagated.
    func syncPendingReflections(
        bookId: String,
        chapterN: Int
    ) async throws -> [PendingReflectionItem]

    // MARK: - Safety (P7.7)

    /// Blocks `userId`, preventing them from pairing, nudging, or viewing your profile.
    ///
    /// Records the block durably (shared `PendingMutation` outbox, kind
    /// `.safetyBlock`) and puts it in force on this device immediately. It is NOT
    /// a claim the server has it — ask ``blockDeliveryState(userId:)`` for that.
    /// Throws if the block could not be recorded durably, in which case the
    /// caller must not report it as taken.
    ///
    /// Maps to `POST /book/me/blocks`.
    /// ⚠️ Backend TODO: endpoint not yet implemented — see `Endpoint+Safety.swift`.
    func blockUser(userId: String) async throws

    /// Removes a block previously placed on `userId`. Durable in the same way.
    ///
    /// Maps to `DELETE /book/me/blocks/{userId}`.
    /// ⚠️ Backend TODO: endpoint not yet implemented — see `Endpoint+Safety.swift`.
    func unblockUser(userId: String) async throws

    /// Returns `true` if `userId` is blocked for the acting account.
    ///
    /// Answers from durable state, so it is true straight after the user asks and
    /// still true after a relaunch with no network. Never answers `false` merely
    /// because the server list has not been read: unknown is not empty.
    func isBlocked(userId: String) async -> Bool

    /// Every user blocked for the acting account, from durable state.
    ///
    /// The filter every surface rendering another person's content must apply, so
    /// a blocked author cannot come back through a different screen, a cached
    /// list, or a notification.
    func blockedUserIds() async -> Set<String>

    /// What the SERVER said about blocking `userId`, as recorded by the
    /// dispatcher. Never inferred from the absence of a queued row.
    func blockDeliveryState(userId: String) async -> SafetyDeliveryState

    /// Everybody the acting account has blocked, described well enough to be
    /// recognised and undone, plus anybody whose UNBLOCK is still unsettled.
    ///
    /// This is the list behind the only screen where a block can be lifted, so
    /// it is assembled from durable state and answers offline. It never omits
    /// somebody merely because the server refused the block: the user asked for
    /// it, it is in force here, and hiding it would hide the way to undo it.
    func blockedPeople() async -> [BlockedPerson]

    /// Remembers how this device should describe somebody the user is about to
    /// block, so the blocked list shows a person rather than an opaque id.
    ///
    /// Call it BEFORE ``blockUser(userId:)``. A label with no block is inert; a
    /// block with no label is a row the user cannot recognise. Never throws and
    /// never gates the block — a lost label must not stop somebody being
    /// blocked.
    func rememberBlockedPerson(userId: String, displayName: String?) async

    /// Fetches the complete blocked-user list and refreshes the local cache.
    ///
    /// Maps to `GET /book/me/blocks`.
    /// ⚠️ Backend TODO: endpoint not yet implemented — see `Endpoint+Safety.swift`.
    func refreshBlockedUsers() async throws -> [BlockedUser]

    /// Records a moderation report for a user or piece of content durably and
    /// returns the client-minted key the caller asks about afterwards.
    ///
    /// At least one of `targetUserId` / `contentId` must be non-nil. Returning
    /// does not mean the report was received — ask ``reportDeliveryState(reportKey:)``.
    /// Maps to `POST /book/moderation/reports`.
    /// ⚠️ Backend TODO: endpoint not yet implemented — see `Endpoint+Safety.swift`.
    func submitReport(
        targetUserId: String?,
        contentId: String?,
        contentType: String?,
        reason: ReportReason,
        details: String?
    ) async throws -> String

    /// What the SERVER said about one report, as recorded by the dispatcher.
    func reportDeliveryState(reportKey: String) async -> SafetyDeliveryState

    /// The key of the most recent report this account filed, from durable state.
    ///
    /// A report's outcome must stay answerable after the screen that filed it is
    /// gone. Held only in a model, `.confirmed` and `.failed` are unreachable in
    /// production no matter what the server says.
    ///
    /// - Parameter targetUserId: the person a surface is showing, so it reports
    ///   on the report it actually filed about them. `nil` asks about the
    ///   account's most recent report, whoever it named.
    func latestReportKey(targetUserId: String?) async -> String?

    /// Puts a refused report back in the drainable set so the next drain sends it
    /// again, and clears the refusal that described it.
    ///
    /// Returns `false` when there was nothing held to retry — in which case the
    /// caller must not imply that anything was retried.
    @discardableResult
    func retryReport(reportKey: String) async -> Bool

    /// The same for a refused block or unblock.
    @discardableResult
    func retryBlock(userId: String) async -> Bool

    /// Retires the account-wide "your last report" pointer once the user has
    /// seen what became of it, so the banner it drives is not permanent.
    ///
    /// Retires nothing else: a report the server has not applied keeps its
    /// durable record and its per-person pointer, because its work is still owed
    /// and the reported person's own screen must go on saying so.
    ///
    /// - Returns: whether the pointer is gone afterwards. `false` means the
    ///   banner will be back and the caller must not imply it was dismissed.
    @discardableResult
    func retireLatestReport(reportKey: String) async -> Bool

    // MARK: - Code of Conduct (OD-20, existing readers)

    /// `GET /book/me/terms`: this reader's Terms of Service and Code of Conduct
    /// status, read before any pairing invite is created or accepted.
    ///
    /// Throws on every failure, 404 included (the route before W8-BE-SHIP):
    /// the pairing consent reads that as unknown, never as "not required". The
    /// default implementation below always throws.
    func fetchTermsStatus() async throws -> TermsAcceptanceStatus

    /// `POST /book/me/terms`: records acceptance of `request.documents` at
    /// `request.version` and returns the status as stored after the write.
    /// Pairing only ever sends `documents == ["conduct"]`. The default
    /// implementation below always throws.
    func acceptTerms(_ request: TermsAcceptanceBody) async throws -> TermsAcceptanceStatus
}

// MARK: - Code of Conduct (fail-closed default)

/// What a ``SocialRepository`` without a terms client answers for the Code of
/// Conduct: the status is unknown, so the pairing consent holds with Retry.
public struct ConductStatusUnavailable: Error, Sendable, Equatable {
    public init() {}
}

extension SocialRepository {
    /// No terms client: unknown, never "not required" (OD-20).
    public func fetchTermsStatus() async throws -> TermsAcceptanceStatus {
        throw ConductStatusUnavailable()
    }

    /// No terms client: nothing is recorded, so nothing is confirmed.
    public func acceptTerms(_ request: TermsAcceptanceBody) async throws -> TermsAcceptanceStatus {
        throw ConductStatusUnavailable()
    }
}

// MARK: - Reflection feedback (default)

extension SocialRepository {
    /// No feedback client unless a conformer vends one (``LiveSocialRepository`` does).
    public var reflectionFeedback: (any ReflectionFeedbackRepository)? { nil }
}

// MARK: - Pair detail (derived)

extension SocialRepository {
    /// The pair with `partnerId`, taken from `GET /book/me/pairs` (`pairs.get`).
    ///
    /// No deployed route serves `GET /book/me/pairs/{partnerId}` (that path
    /// exports DELETE only), so pair detail is always derived from the list.
    /// A partner the list does not return means there is no active pair with
    /// them: `nil`, never an error for the reader to retry (CL-065 `pair.get`
    /// client half).
    public func getPair(partnerId: String) async throws -> ReadingPair? {
        try await getPairs().first { $0.partnerId == partnerId }
    }
}
