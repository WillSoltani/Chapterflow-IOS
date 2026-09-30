import Models

/// The single async data-layer contract for all of Lane S — profile, pairs,
/// gifts, reflections, share cards, and referrals.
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

    /// Persists editable profile fields and returns the refreshed profile.
    ///
    /// Maps to `PATCH /book/me/settings`. Re-fetches the canonical profile
    /// immediately after to return consistent state.
    func updateSettings(_ body: UpdateSettingsBody) async throws -> OwnProfile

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

    // MARK: - Gifts

    /// Fetches a gift by code for preview — shows type, sender, and expiry
    /// before the user commits to claiming.
    ///
    /// Maps to `GET /book/me/gifts/{code}`.
    /// Throws `AppError.notFound` when the code does not exist.
    func getGift(code: String) async throws -> Gift

    /// Claims a gift code, activating the entitlement server-side.
    ///
    /// Maps to `POST /book/me/gifts/{code}/claim`.
    /// After a successful claim, re-fetch entitlements — never grant Pro client-side.
    func claimGift(code: String) async throws -> GiftClaimResult

    /// Creates a new shareable gift code.
    ///
    /// Maps to `POST /book/me/gifts`.
    /// - Parameter giftType: The product to gift (e.g. `"pro_week"`).
    func createGift(giftType: String) async throws -> Gift

    // MARK: - Share events

    /// Logs a share event to the server after the user shares a card.
    ///
    /// Maps to `POST /book/me/share-events`. Fire-and-forget: the caller should
    /// not surface a failure to the user (a dropped analytics event is not fatal).
    func postShareEvent(cardType: ShareCardType, destination: ShareEventDestination) async throws

    // MARK: - Reflections

    /// Fetches the server's reflection history for a chapter.
    ///
    /// Maps to `GET /book/me/reflections/{bookId}/{n}`.
    /// May throw ``AppError/offline`` when the network is unavailable.
    func getReflections(bookId: String, chapterN: Int) async throws -> [ChapterReflection]

    /// Returns locally-queued reflections that have not yet been synced to the server.
    ///
    /// Never throws; reads the local outbox only.
    func getPendingReflections(bookId: String, chapterN: Int) async -> [PendingReflectionItem]

    /// Writes a new reflection.
    ///
    /// The item is persisted to the local outbox immediately, then the
    /// implementation attempts a network upload. If the upload succeeds the
    /// returned item has `syncState == .synced`; if offline it has `.pending`
    /// and will be retried by ``syncPendingReflections(bookId:chapterN:)``.
    /// Network failures result in a durable `.pending` item. Throws when the
    /// account scope closes before the local outbox accepts the write.
    func postReflection(
        bookId: String,
        chapterN: Int,
        text: String
    ) async throws -> PendingReflectionItem

    /// Requests AI feedback for a synced server reflection.
    ///
    /// Maps to `POST /book/me/reflections/{bookId}/{n}/feedback`.
    /// Returns the feedback text on success.
    func requestFeedback(
        bookId: String,
        chapterN: Int,
        serverReflectionId: String
    ) async throws -> String

    /// Marks a locally-pending reflection as wanting AI feedback.
    ///
    /// The feedback request is stored in the outbox and sent automatically once
    /// the reflection itself is successfully synced to the server.
    /// Returns the updated `PendingReflectionItem`, or `nil` if `localId` is unknown.
    func queueFeedbackForPending(localId: String) async throws -> PendingReflectionItem?

    /// Retries syncing all pending reflections for a chapter to the server.
    ///
    /// For each newly-synced item whose `feedbackState == .pending`, also fetches
    /// AI feedback automatically. Returns the up-to-date pending list after
    /// processing. Individual network failures are logged and left for retry;
    /// scope cancellation is propagated without mutating the outbox.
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

    // MARK: - Referrals

    /// Fetches the authenticated user's referral programme profile.
    ///
    /// Maps to `GET /book/me/referrals`.
    /// Returns the invite code, share URL, stats (pending / activated / pro),
    /// and the server-authoritative reward list. Reward state is never computed
    /// client-side — display exactly what the server returns.
    func getReferralProfile() async throws -> ReferralProfile

    /// Attributes a referral code to the current user.
    ///
    /// Maps to `POST /book/me/referrals/apply`.
    /// Used when the user types or pastes a friend's code after installing without
    /// clicking a referral link (iOS has no deferred deep-link API).
    /// After a successful apply the caller should re-fetch the referral profile so
    /// the reward list reflects any newly-granted rewards from the server.
    func applyReferralCode(_ code: String) async throws -> ReferralApplyResult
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
