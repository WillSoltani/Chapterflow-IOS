import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
import os

/// Production ``SocialRepository`` that fetches from the ChapterFlow REST API.
///
/// This is an `actor` so its internal state is safely isolated;
/// the heavy lifting is async URLSession calls inside `APIClient`.
public actor LiveSocialRepository: SocialRepository {

    private let client: any APIClientProtocol
    private let outbox: ReflectionOutbox
    private let workPermit: SessionWorkPermit
    private let logger = Logger(subsystem: "com.chapterflow.ios", category: "LiveSocialRepo")
    private let journal: SafetyJournal
    /// The session's account id (Cognito `sub`), from `SessionScope`.
    private let accountID: String?
    private let instanceID = UUID().uuidString
    private var sequence: UInt64 = 0

    /// The server's own block list when there is nowhere durable to keep it —
    /// previews and tests with no container. With a container the list lives on
    /// disk (``SafetyJournal/cachedServerBlockedUserIDs()``), because an actor
    /// property is gone at the next launch and the block would go with it.
    ///
    /// `nil` is not an empty list: an unread list must never un-hide anybody.
    private var inMemoryServerBlockedUserIds: Set<String>?
    /// Blocks and unblocks this instance has journaled. Redundant with the
    /// journal in production; the fallback when no durable container exists
    /// (previews), so an in-session block still takes effect.
    private var localBlockedUserIds: Set<String> = []
    private var localUnblockedUserIds: Set<String> = []

    public init(
        client: any APIClientProtocol,
        storageNamespace: String,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        container: ModelContainer? = nil,
        accountID: String? = nil
    ) throws {
        self.client = client
        self.workPermit = workPermit
        self.journal = SafetyJournal(container: container, accountID: accountID)
        self.accountID = accountID
        self.outbox = try ReflectionOutbox(
            storageNamespace: storageNamespace,
            workPermit: workPermit
        )
    }

    // MARK: - Own profile

    public func getMyProfile() async throws -> OwnProfile {
        let response: OwnProfileResponse = try await client.send(Endpoints.getMyProfile())
        return response.profile
    }

    // MARK: - Own profile figures

    public func getMyBadgeAwards() async throws -> ProfileBadgeAwards {
        let response: ProfileBadgeAwardsResponse = try await client.send(Endpoints.getBadges())
        return response.awards
    }

    public func getMyCurrentStreak() async throws -> Int? {
        let response: ProfileStreakStatResponse = try await client.send(Endpoints.getStreak())
        return response.currentStreak
    }

    public func getMyBooksCompleted() async throws -> Int? {
        let response: ProfileBooksStatResponse = try await client.send(Endpoints.getProgressOverview())
        return response.booksCompleted
    }

    public func getMyFlowPointsBalance() async throws -> Int? {
        let response: ProfileFlowPointsStatResponse = try await client.send(Endpoints.getFlowPoints())
        return response.balance
    }

    public func getMyTier() async throws -> ProfileTier? {
        // `postTier()` issues GET /book/me/tier despite its name; the symbol is
        // an inventory producer and keeps it.
        let response: ProfileTierStatResponse = try await client.send(try Endpoints.postTier())
        return response.currentTier
    }

    public func updateSettings(_ body: UpdateSettingsBody) async throws -> OwnProfile {
        let endpoint = try Endpoints.updateSettings(body)
        // PATCH returns a SettingsUpdateResponse; we re-fetch the profile for a
        // canonical, consistent view (avoids modelling the partial-overlap settings shape).
        let _: SettingsUpdateResponse = try await client.send(endpoint)
        return try await getMyProfile()
    }

    // MARK: - Public / partner profiles

    public func getPublicProfile(userId: String) async throws -> PublicProfile {
        let response: PublicProfileResponse = try await client.send(
            Endpoints.getPublicProfile(userId: userId)
        )
        return response.profile
    }

    // MARK: - Reading pairs

    public func sessionAccountID() async -> String? { accountID }

    public func getPairs() async throws -> [ReadingPair] {
        let response: PairsListResponse = try await client.send(Endpoints.getPairs())
        // Never a pair naming the reader as their own partner.
        return response.pairs.filter { !PairsModel.isSessionAccount($0.partnerId, accountID) }
    }

    public func createInvite(consent: PairingConsent) async throws -> PairInvite {
        let endpoint = try Endpoints.createPairInvite()
        let response: PairInviteResponse = try await client.send(endpoint)
        return response.invite
    }

    public func acceptInvite(code: String, consent: PairingConsent) async throws -> PairAcceptance {
        let endpoint = try Endpoints.acceptPairInvite(code: code)
        // The 200 row is the inviter's item: its `partnerId` is this reader
        // (`_lib/pair-repo.ts:135-142, 212`). Only the acknowledgement is read.
        let _: PairAcceptResponse = try await client.send(endpoint)
        // The partner comes from a fresh list read. The invite IS accepted from
        // here on, so a failed read is "partner unknown", never a failure.
        do {
            guard let partner = try await getPairs().first else { return .partnerUnknown }
            return .partner(partner)
        } catch {
            logger.warning("Pairs re-read after accept failed: \(error.localizedDescription)")
            return .partnerUnknown
        }
    }

    public func deletePair(partnerId: String) async throws {
        let _: PairAckResponse = try await client.send(Endpoints.deletePair(partnerId: partnerId))
    }

    public func nudgePartner(partnerId: String) async throws {
        let endpoint = try Endpoints.nudgePartner(partnerId: partnerId)
        let _: PairAckResponse = try await client.send(endpoint)
    }

    // MARK: - Gifts

    public func getGift(code: String) async throws -> Gift {
        let response: GiftPreviewResponse = try await client.send(Endpoints.getGift(code: code))
        return response.gift
    }

    public func claimGift(code: String) async throws -> GiftClaimResult {
        let endpoint = try Endpoints.claimGift(code: code)
        let response: GiftClaimResponse = try await client.send(endpoint)
        return GiftClaimResult(gift: response.gift, message: response.message)
    }

    public func createGift(giftType: String) async throws -> Gift {
        let endpoint = try Endpoints.createGift(giftType: giftType)
        let response: CreateGiftResponse = try await client.send(endpoint)
        return response.gift
    }

    // MARK: - Share events

    public func postShareEvent(
        cardType: ShareCardType,
        destination: ShareEventDestination
    ) async throws {
        let endpoint = try Endpoints.postShareEvent(
            cardType: cardType.rawValue,
            destination: destination.rawValue
        )
        let _: ShareEventResponse = try await client.send(endpoint)
    }

    // MARK: - Reflections

    public func getReflections(bookId: String, chapterN: Int) async throws -> [ChapterReflection] {
        let response: ReflectionsResponse = try await client.send(
            Endpoints.getReflections(bookId: bookId, chapterN: chapterN)
        )
        return response.reflections
    }

    public func getPendingReflections(bookId: String, chapterN: Int) async -> [PendingReflectionItem] {
        await outbox.all(bookId: bookId, chapterN: chapterN)
    }

    public func postReflection(
        bookId: String,
        chapterN: Int,
        text: String
    ) async throws -> PendingReflectionItem {
        let ticket = try workPermit.begin()
        let pendingItem = PendingReflectionItem(bookId: bookId, chapterN: chapterN, text: text)
        try await outbox.append(pendingItem, ticket: ticket)

        do {
            let endpoint = try Endpoints.postReflection(bookId: bookId, chapterN: chapterN, text: text)
            let response: PostReflectionResponse = try await client.send(endpoint)
            var syncedItem = pendingItem
            syncedItem.syncState = .synced
            syncedItem.serverReflectionId = response.reflection.reflectionId
            try await outbox.update(syncedItem, ticket: ticket)
            return syncedItem
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            logger.warning("Reflection upload failed, queued for retry: \(error.localizedDescription)")
            return pendingItem
        }
    }

    public func requestFeedback(
        bookId: String,
        chapterN: Int,
        serverReflectionId: String
    ) async throws -> String {
        let endpoint = try Endpoints.requestReflectionFeedback(
            bookId: bookId,
            chapterN: chapterN,
            reflectionId: serverReflectionId
        )
        let response: ReflectionFeedbackResponse = try await client.send(endpoint)
        return response.feedbackText
    }

    public func queueFeedbackForPending(localId: String) async throws -> PendingReflectionItem? {
        let ticket = try workPermit.begin()
        try await outbox.markFeedbackPending(localId: localId, ticket: ticket)
        // Return updated item from outbox.
        // We can't easily look up by localId in one call; traverse pending items.
        // Using a workaround: markFeedbackPending returns nothing; we'll do a lookup
        // by filtering the full list. This actor-isolated approach is safe.
        return nil  // Callers should call getPendingReflections to get updated state.
    }

    // MARK: - Safety

    /// Blocks `userId` for the acting account.
    ///
    /// Nothing is POSTed from here. The block is written into the shared durable
    /// journal, which has exactly one dispatcher; a second sender here would race
    /// it and post the same row twice. Recording it is what makes the block
    /// survive a kill — the failure the red proof for this package captured, where
    /// the block lived only in this actor's memory and was gone on relaunch.
    ///
    /// The enqueue happens INSIDE `commit`, not between `begin()` and it. The
    /// permit's guarantee is that once `quiesce()`/`invalidate()` returns, no
    /// prior-generation local commit is still running or can begin — and it can
    /// only make that promise about work the commit is actually holding. A
    /// durable write left outside it lands after the session was torn down, so
    /// the commit then throws, the caller reports "Block not applied", and the
    /// row drains anyway at the next sign-in; on the consented-erasure path it
    /// lands after ``UserDataWipe/wipe(userId:context:)`` has already removed
    /// this account's rows, and survives an erasure the user asked for. Inside,
    /// the throw and the row are the same event: either both happen or neither.
    public func blockUser(userId: String) async throws {
        let ticket = try workPermit.begin()
        let mutationID = SafetyJournal.blockMutationID(
            accountID: journal.accountID ?? "",
            userID: userId,
            instanceID: instanceID,
            sequence: nextSequence()
        )
        try workPermit.commit(ticket) {
            try journal.enqueueBlock(mutationID: mutationID, userID: userId, blocked: true)
            localBlockedUserIds.insert(userId)
            localUnblockedUserIds.remove(userId)
        }
    }

    public func unblockUser(userId: String) async throws {
        let ticket = try workPermit.begin()
        let mutationID = SafetyJournal.blockMutationID(
            accountID: journal.accountID ?? "",
            userID: userId,
            instanceID: instanceID,
            sequence: nextSequence()
        )
        try workPermit.commit(ticket) {
            try journal.enqueueBlock(mutationID: mutationID, userID: userId, blocked: false)
            localBlockedUserIds.remove(userId)
            localUnblockedUserIds.insert(userId)
        }
    }

    public func isBlocked(userId: String) async -> Bool {
        await blockedUserIds().contains(userId)
    }

    /// The acting account's blocked set, assembled from durable state only.
    ///
    /// Three sources, applied in that order so the most recent statement about a
    /// person wins:
    /// 1. the last authoritative list, read back from disk rather than from
    ///    memory (`nil` means unread, which is never treated as "nobody is
    ///    blocked");
    /// 2. what the dispatcher recorded the server as having APPLIED since — an
    ///    unblock the server accepted must not be undone by a list read before
    ///    it, and a block it accepted must not wait on the next list read;
    /// 3. what the user has asked for and is still owed — including work the
    ///    server refused, because a refused block is still a block the user
    ///    asked for and un-hiding that person is the one direction this must
    ///    never fail in.
    public func blockedUserIds() async -> Set<String> {
        var result = journal.cachedServerBlockedUserIDs() ?? inMemoryServerBlockedUserIds ?? []
        for (userID, blocked) in journal.appliedBlockAnswers() {
            if blocked { result.insert(userID) } else { result.remove(userID) }
        }
        // Durable intent, oldest first — the last word about a person wins.
        for intent in journal.blockIntents() {
            if intent.blocked { result.insert(intent.userID) } else { result.remove(intent.userID) }
        }
        // This instance's own actions, which are already journaled but may not be
        // visible through a previews/tests container.
        result.formUnion(localBlockedUserIds)
        result.subtract(localUnblockedUserIds)
        return result
    }

    public func blockDeliveryState(userId: String) async -> SafetyDeliveryState {
        journal.blockState(userID: userId)
    }

    /// The blocked list, assembled from the same durable state the filter uses.
    ///
    /// `blockedUserIds()` decides who is hidden; this decides who is SHOWN on
    /// the one screen that can undo it. They are deliberately the same answer
    /// plus the unsettled unblocks, because a screen that disagreed with the
    /// filter would either hide a block the user cannot then lift, or offer to
    /// lift one that is not there.
    public func blockedPeople() async -> [BlockedPerson] {
        journal.blockRoster(inForce: await blockedUserIds())
    }

    /// Writes down how to describe somebody the user is blocking.
    ///
    /// Under the permit like every other durable write here — account A's label
    /// must not land after B has taken the session — and silent on failure by
    /// design: the block itself is the thing that must not be lost, and it is
    /// recorded separately, by ``blockUser(userId:)``.
    public func rememberBlockedPerson(userId: String, displayName: String?) async {
        _ = underPermit {
            journal.rememberBlockedPerson(userID: userId, displayName: displayName)
        }
    }

    public func refreshBlockedUsers() async throws -> [BlockedUser] {
        let ticket = try workPermit.begin()
        let response: BlockedUsersResponse = try await client.send(Endpoints.getBlockedUsers())
        let ids = Set(response.blockedUsers.map(\.userId))
        try workPermit.commit(ticket) {
            inMemoryServerBlockedUserIds = ids
            reconcile(serverBlockList: ids)
        }
        return response.blockedUsers
    }

    /// Files an authoritative block list and retires the acknowledgements it
    /// accounts for.
    ///
    /// Order is the whole point. The list is cached FIRST, and nothing is retired
    /// unless that write succeeded: once the dispatcher applies a block it
    /// deletes the row, leaving the acknowledgement as the only durable evidence
    /// the block exists, so retiring one against a list held in memory would
    /// leave the block resting on nothing at all by the next launch.
    ///
    /// Even with the list on disk, only the answers it AGREES with are retired.
    /// A list generated before the block landed is stale, not contradictory — it
    /// simply has not heard — and treating its silence as a supersession is
    /// precisely how an accepted block disappears. So a `block:` answer is
    /// retired only when the person is on the fresh list, and an `unblock:`
    /// answer only when they are not; anyone with work still queued is left
    /// alone, because their answer has not been superseded yet either.
    private func reconcile(serverBlockList ids: Set<String>) {
        guard journal.cacheServerBlockedUserIDs(ids) else { return }
        let stillOwed = Set(journal.blockIntents().map(\.userID))
        let reconciled = journal.appliedBlockAnswers()
            .filter { userID, blocked in
                !stillOwed.contains(userID) && blocked == ids.contains(userID)
            }
            .keys
        journal.consumeBlockAcknowledgements(userIDs: reconciled)
    }

    /// Records a moderation report durably and returns the key the reporting
    /// screen asks about. No success is claimed here: the report has been written
    /// down, not received.
    public func submitReport(
        targetUserId: String?,
        contentId: String?,
        contentType: String?,
        reason: ReportReason,
        details: String?
    ) async throws -> String {
        let ticket = try workPermit.begin()
        let key = SafetyJournal.reportKey(instanceID: instanceID, sequence: nextSequence())
        let payload = SafetyReportJournalPayload(
            reportKey: key,
            targetUserId: targetUserId,
            contentId: contentId,
            contentType: contentType,
            reason: reason.rawValue,
            details: details
        )
        // Enqueued inside the permit for the same reason as a block: a report row
        // written outside it lands after the session was quiesced, the commit then
        // throws, and the user — told the report was not sent — files it again,
        // leaving two reports queued for one complaint.
        try workPermit.commit(ticket) {
            try journal.enqueueReport(
                mutationID: SafetyJournal.reportMutationID(
                    accountID: journal.accountID ?? "", reportKey: key
                ),
                payload: payload
            )
            // Remembered on disk so the outcome stays answerable after this
            // screen — and this launch — is gone. Without it the only state a
            // report can ever be seen in is the one it starts in.
            journal.rememberLatestReport(reportKey: key, targetUserID: targetUserId)
        }
        return key
    }

    public func reportDeliveryState(reportKey: String) async -> SafetyDeliveryState {
        journal.reportState(reportKey: reportKey)
    }

    public func latestReportKey(targetUserId: String?) async -> String? {
        journal.latestReportKey(targetUserID: targetUserId)
    }

    /// Puts a refused report back in the drainable set.
    ///
    /// The engine's pending fetch excludes quarantined rows and there is no other
    /// route back in, so a retry that only re-read the same verdict would be a
    /// control that does nothing. Returns whether anything was actually re-armed.
    @discardableResult
    public func retryReport(reportKey: String) async -> Bool {
        underPermit { journal.rearmReport(reportKey: reportKey) }
    }

    /// The same for a refused block or unblock.
    @discardableResult
    public func retryBlock(userId: String) async -> Bool {
        underPermit { journal.rearmBlock(userID: userId) }
    }

    @discardableResult
    public func retireLatestReport(reportKey: String) async -> Bool {
        underPermit { journal.retireLatestReport(reportKey: reportKey) }
    }

    /// Runs one non-suspending durable local write under the session permit.
    ///
    /// Every durable write in this repository goes through the permit, not just
    /// the ones that create work: retrying is a durable write, and account A's
    /// held work must never be re-armed — or retired — after B has taken the
    /// session.
    private func underPermit(_ operation: () -> Bool) -> Bool {
        guard let ticket = try? workPermit.begin() else { return false }
        return (try? workPermit.commit(ticket, operation)) ?? false
    }

    private func nextSequence() -> UInt64 {
        sequence &+= 1
        return sequence
    }

    // MARK: - Referrals

    public func getReferralProfile() async throws -> ReferralProfile {
        let response: ReferralProfileResponse = try await client.send(Endpoints.getReferralProfile())
        return response.referral
    }

    public func applyReferralCode(_ code: String) async throws -> ReferralApplyResult {
        let endpoint = try Endpoints.applyReferralCode(code)
        let response: ReferralApplyResponse = try await client.send(endpoint)
        return response.result
    }

    public func syncPendingReflections(
        bookId: String,
        chapterN: Int
    ) async throws -> [PendingReflectionItem] {
        let ticket = try workPermit.begin()
        let pending = await outbox.all(bookId: bookId, chapterN: chapterN)
        for item in pending where item.syncState == .pending {
            var updated = item
            do {
                let endpoint = try Endpoints.postReflection(
                    bookId: bookId,
                    chapterN: chapterN,
                    text: item.text
                )
                let response: PostReflectionResponse = try await client.send(endpoint)
                updated.syncState = .synced
                updated.serverReflectionId = response.reflection.reflectionId
                try await outbox.update(updated, ticket: ticket)

                // Auto-fetch feedback if it was queued before the reflection synced.
                if updated.feedbackState == .pending, let serverId = updated.serverReflectionId {
                    do {
                        let fbEndpoint = try Endpoints.requestReflectionFeedback(
                            bookId: bookId,
                            chapterN: chapterN,
                            reflectionId: serverId
                        )
                        let fbResponse: ReflectionFeedbackResponse = try await client.send(fbEndpoint)
                        try await outbox.markFeedbackReceived(
                            localId: item.localId,
                            feedbackText: fbResponse.feedbackText,
                            ticket: ticket
                        )
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        logger.warning("Feedback fetch failed for \(item.localId): \(error.localizedDescription)")
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                logger.warning("Sync failed for pending reflection \(item.localId): \(error.localizedDescription)")
            }
        }
        return await outbox.all(bookId: bookId, chapterN: chapterN)
    }
}
