#if DEBUG
import Foundation
import Models
import CoreKit

/// In-memory ``SocialRepository`` for unit tests and SwiftUI previews.
///
/// Seed it with fixture data at construction; inject into ``ProfileModel`` /
/// ``PublicProfileModel``; observe mutations via `recordedUpdates`.
/// An optional `forcedError` makes every method throw — useful for error-state tests.
public actor FakeSocialRepository: SocialRepository {

    private var profile: OwnProfile
    private var badges: [BadgeItem]
    /// The figures each Profile lane answers with; a `nil` field answers `nil`
    /// (the route sent no integer for it).
    private var stats: ProfileStats
    private var publicProfiles: [String: PublicProfile]
    private var pairs: [ReadingPair]
    /// The account this fake acts as. It does NOT filter pairs by it: the fake
    /// answers with what it was seeded with, so a model's own guard can be
    /// exercised. The Live repository's filter is pinned over `MockAPIClient`.
    private let accountID: String?
    /// When set, an accepted invite's re-read names nobody (the list read after
    /// a 200 accept failed).
    private var acceptRereadFails = false
    private var gifts: [String: Gift]
    private var giftCodeCounter: Int = 0
    private var serverReflections: [String: [String: [ChapterReflection]]] = [:]  // bookId → chapterN.string → [reflection]
    private var pendingReflections: [PendingReflectionItem] = []
    private var reflectionIdCounter: Int = 0
    private var blockedUserIds: Set<String>
    /// How the fake describes the people it has blocked, as the durable label
    /// store does — written when the user blocks, absent for anyone blocked
    /// elsewhere.
    private var blockedPersonLabels: [String: BlockedPersonLabel] = [:]
    /// People whose UNBLOCK the server has not confirmed. Listed by
    /// ``blockedPeople()`` though they are no longer hidden, so a refused
    /// unblock is visible and retryable rather than silently dropped.
    private var unsettledUnblocks: Set<String> = []
    /// Delivery state the fake reports back for safety work, keyed by subject.
    private var reportStates: [String: SafetyDeliveryState] = [:]
    private var blockStates: [String: SafetyDeliveryState] = [:]
    /// The report a fresh screen would ask about, as the durable pointer does —
    /// for the account, and for each person reported.
    private var storedLatestReportKey: String?
    private var storedLatestReportKeyByTarget: [String: String] = [:]
    /// What a newly queued piece of safety work resolves to. `.queued` by
    /// default: recorded durably, nothing claimed about the server.
    private var simulatedServerAnswer: SafetyDeliveryState = .queued
    private let forcedError: AppError?
    /// Fails the safety WRITES only — block, unblock, report — while reads keep
    /// working, which is the shape of the failure a surface has to survive: the
    /// screen is up, the gift or the partner is on it, and the action the user
    /// just took could not be written down.
    private let safetyError: AppError?

    /// Every `UpdateSettingsBody` that `updateSettings` has been called with, in order.
    public private(set) var recordedUpdates: [UpdateSettingsBody] = []

    /// Partner IDs that have been nudged (for test assertions).
    public private(set) var recordedNudges: [String] = []

    /// Invite codes this fake was asked to accept, in order.
    public private(set) var recordedAccepts: [String] = []

    /// How many invites this fake was asked to create.
    public private(set) var recordedInviteCreations: Int = 0

    /// Partner IDs that have been deleted (for test assertions).
    public private(set) var recordedDeletes: [String] = []

    /// Reports submitted via ``submitReport`` (for test assertions).
    public private(set) var recordedReports: [(targetUserId: String?, reason: ReportReason)] = []

    /// Every safety WRITE this fake was ASKED to perform, recorded before it can
    /// fail — `"block:<id>"`, `"unblock:<id>"`, `"report:<subject>"`.
    ///
    /// ``recordedReports`` and the blocked set only ever grow on success, so
    /// neither can tell a retry that genuinely re-ran refused work from a button
    /// that cleared a message. This can.
    public private(set) var attemptedSafetyWrites: [String] = []

    /// What each report named as CONTENT, in the same order.
    ///
    /// Separate from ``recordedReports`` so the surfaces that report a piece of
    /// content rather than a person — a gift, whose sender the deployed backend
    /// declines to identify — can be checked for naming the thing they reported.
    public private(set) var recordedReportContent: [(contentId: String?, contentType: String?)] = []

    public init(
        profile: OwnProfile = OwnProfile.preview,
        badges: [BadgeItem] = BadgeItem.previewList,
        stats: ProfileStats = .preview,
        publicProfiles: [String: PublicProfile] = [:],
        pairs: [ReadingPair] = [],
        accountID: String? = "fake-account",
        gifts: [String: Gift] = [:],
        serverReflections: [String: [String: [ChapterReflection]]] = [:],
        blockedUserIds: Set<String> = [],
        blockedPersonNames: [String: String] = [:],
        referralProfile: ReferralProfile = ReferralProfile.preview,
        safetyError: AppError? = nil,
        error: AppError? = nil
    ) {
        self.profile = profile
        self.badges = badges
        self.stats = stats
        self.publicProfiles = publicProfiles
        self.pairs = pairs
        self.accountID = accountID
        self.gifts = gifts
        self.serverReflections = serverReflections
        self.blockedUserIds = blockedUserIds
        self.blockedPersonLabels = blockedPersonNames.mapValues {
            BlockedPersonLabel(name: $0, blockedAt: Date(timeIntervalSince1970: 1_700_000_000))
        }
        self.referralProfile = referralProfile
        self.safetyError = safetyError
        self.forcedError = error
    }

    // MARK: - SocialRepository

    public func getMyProfile() async throws -> OwnProfile {
        if let err = forcedError { throw err }
        return profile
    }

    public func getMyBadgeAwards() async throws -> ProfileBadgeAwards {
        if let err = forcedError { throw err }
        return ProfileBadgeAwards(count: stats.badgeCount, earned: badges.filter(\.isEarned))
    }

    public func getMyCurrentStreak() async throws -> Int? {
        if let err = forcedError { throw err }
        return stats.currentStreak
    }

    public func getMyBooksCompleted() async throws -> Int? {
        if let err = forcedError { throw err }
        return stats.booksFinished
    }

    public func getMyFlowPointsBalance() async throws -> Int? {
        if let err = forcedError { throw err }
        return stats.flowPoints
    }

    public func getMyTier() async throws -> ProfileTier? {
        if let err = forcedError { throw err }
        return stats.tier
    }

    public func updateSettings(_ body: UpdateSettingsBody) async throws -> OwnProfile {
        if let err = forcedError { throw err }
        recordedUpdates.append(body)
        let updated = OwnProfile(
            userId: profile.userId,
            displayName: body.displayName ?? profile.displayName,
            avatarUrl: profile.avatarUrl,
            avatarEmoji: body.avatarEmoji ?? profile.avatarEmoji,
            equippedFrame: profile.equippedFrame,
            equippedTheme: profile.equippedTheme,
            joinedAt: profile.joinedAt,
            privacySettings: body.privacySettings ?? profile.privacySettings
        )
        profile = updated
        return updated
    }

    public func getPublicProfile(userId: String) async throws -> PublicProfile {
        if let err = forcedError { throw err }
        return publicProfiles[userId] ?? PublicProfile.preview(userId: userId)
    }

    // MARK: - Reading pairs

    public func sessionAccountID() async -> String? { accountID }

    public func getPairs() async throws -> [ReadingPair] {
        if let err = forcedError { throw err }
        return pairs
    }

    public func createInvite(consent: PairingConsent) async throws -> PairInvite {
        if let err = forcedError { throw err }
        recordedInviteCreations += 1
        return PairInvite(
            inviteCode: "FAKE1234",
            inviteUrl: "https://app.chapterflow.ca/pair/FAKE1234",
            expiresAt: "2026-07-10T00:00:00Z"
        )
    }

    public func acceptInvite(code: String, consent: PairingConsent) async throws -> PairAcceptance {
        if let err = forcedError { throw err }
        recordedAccepts.append(code)
        let newPair = ReadingPair.preview(partnerId: "accepted-\(code)")
        pairs.append(newPair)
        // The re-read: what the list now says, as seeded (unfiltered).
        guard !acceptRereadFails, let reread = pairs.last else { return .partnerUnknown }
        return .partner(reread)
    }

    /// Makes the next accepts' list re-read fail (the invite is still accepted).
    public func setAcceptRereadFails(_ fails: Bool) {
        acceptRereadFails = fails
    }

    public func deletePair(partnerId: String) async throws {
        if let err = forcedError { throw err }
        recordedDeletes.append(partnerId)
        pairs.removeAll { $0.partnerId == partnerId }
    }

    public func nudgePartner(partnerId: String) async throws {
        if let err = forcedError { throw err }
        recordedNudges.append(partnerId)
    }

    // MARK: - Gifts

    public func getGift(code: String) async throws -> Gift {
        if let err = forcedError { throw err }
        guard let gift = gifts[code] else {
            throw AppError.notFound
        }
        return gift
    }

    public func claimGift(code: String) async throws -> GiftClaimResult {
        if let err = forcedError { throw err }
        guard let gift = gifts[code] else {
            throw AppError.notFound
        }
        switch gift.status {
        case .claimed:
            throw AppError.server(
                code: "gift_already_claimed",
                message: "This gift has already been redeemed.",
                requestId: nil
            )
        case .expired:
            throw AppError.server(
                code: "gift_expired",
                message: "This gift code has expired.",
                requestId: nil
            )
        case .pending, .unknown:
            let claimed = Gift(
                code: gift.code,
                giftType: gift.giftType,
                senderDisplayName: gift.senderDisplayName,
                senderUserId: gift.senderUserId,
                status: .claimed,
                createdAt: gift.createdAt,
                expiresAt: gift.expiresAt
            )
            gifts[code] = claimed
            return GiftClaimResult(gift: claimed, message: "Pro access activated for 7 days!")
        }
    }

    public func createGift(giftType: String) async throws -> Gift {
        if let err = forcedError { throw err }
        giftCodeCounter += 1
        let code = "GIFT\(String(format: "%04d", giftCodeCounter))"
        let gift = Gift(
            code: code,
            giftType: giftType,
            senderDisplayName: profile.displayName,
            senderUserId: profile.userId,
            status: .pending,
            createdAt: nil,
            expiresAt: nil
        )
        gifts[code] = gift
        return gift
    }

    // MARK: - Share events

    /// Share events recorded by ``postShareEvent`` (for test assertions).
    public private(set) var recordedShareEvents: [(ShareCardType, ShareEventDestination)] = []

    public func postShareEvent(
        cardType: ShareCardType,
        destination: ShareEventDestination
    ) async throws {
        if let err = forcedError { throw err }
        recordedShareEvents.append((cardType, destination))
    }

    // MARK: - Reflections

    public func getReflections(bookId: String, chapterN: Int) async throws -> [ChapterReflection] {
        if let err = forcedError { throw err }
        return serverReflections[bookId]?["\(chapterN)"] ?? []
    }

    public func getPendingReflections(bookId: String, chapterN: Int) async -> [PendingReflectionItem] {
        pendingReflections.filter { $0.bookId == bookId && $0.chapterN == chapterN }
    }

    public func postReflection(
        bookId: String,
        chapterN: Int,
        text: String
    ) async throws -> PendingReflectionItem {
        reflectionIdCounter += 1
        var item = PendingReflectionItem(
            localId: "local-\(reflectionIdCounter)",
            bookId: bookId,
            chapterN: chapterN,
            text: text,
            createdAt: Date()
        )
        // Fake always "syncs" immediately (no forced offline here — the error affects reads only).
        if forcedError == nil {
            item.syncState = .synced
            item.serverReflectionId = "server-\(reflectionIdCounter)"
            // Also add to serverReflections so getReflections picks it up.
            let reflection = ChapterReflection(
                reflectionId: item.serverReflectionId!,
                bookId: bookId,
                chapterN: chapterN,
                text: text,
                createdAt: item.createdAt
            )
            if serverReflections[bookId] == nil { serverReflections[bookId] = [:] }
            let key = "\(chapterN)"
            serverReflections[bookId]![key, default: []].append(reflection)
        }
        pendingReflections.append(item)
        return item
    }

    public func requestFeedback(
        bookId: String,
        chapterN: Int,
        serverReflectionId: String
    ) async throws -> String {
        if let err = forcedError { throw err }
        return "Great reflection! Your insight about this chapter shows real depth of understanding. Keep exploring these ideas as you continue reading."
    }

    public func queueFeedbackForPending(localId: String) async throws -> PendingReflectionItem? {
        guard let idx = pendingReflections.firstIndex(where: { $0.localId == localId }) else {
            return nil
        }
        pendingReflections[idx].feedbackState = .pending
        return pendingReflections[idx]
    }

    public func syncPendingReflections(
        bookId: String,
        chapterN: Int
    ) async throws -> [PendingReflectionItem] {
        // Fake: everything is already synced; just return pending list.
        return pendingReflections.filter { $0.bookId == bookId && $0.chapterN == chapterN }
    }

    // MARK: - Safety

    public func blockUser(userId: String) async throws {
        attemptedSafetyWrites.append("block:\(userId)")
        if let err = forcedError ?? safetyError { throw err }
        blockedUserIds.insert(userId)
        unsettledUnblocks.remove(userId)
        blockStates[userId] = simulatedServerAnswer
    }

    public func unblockUser(userId: String) async throws {
        attemptedSafetyWrites.append("unblock:\(userId)")
        if let err = forcedError ?? safetyError { throw err }
        blockedUserIds.remove(userId)
        blockStates[userId] = simulatedServerAnswer
        // Mirrors the live roster: an unblock the server has not confirmed keeps
        // the person listed, so a refused one still has somewhere to be retried.
        if simulatedServerAnswer == .confirmed {
            unsettledUnblocks.remove(userId)
            blockedPersonLabels[userId] = nil
        } else {
            unsettledUnblocks.insert(userId)
        }
    }

    public func blockedPeople() async -> [BlockedPerson] {
        // A confirmed unblock is settled: nothing is owed and nothing is
        // refused, so the person leaves the list exactly as they do live.
        let listed = blockedUserIds.union(unsettledUnblocks.filter { blockStates[$0] != .confirmed })
        return listed.map { userId in
            BlockedPerson(
                userId: userId,
                displayName: blockedPersonLabels[userId]?.name,
                blockedAt: blockedPersonLabels[userId]?.blockedAt,
                isBlocked: blockedUserIds.contains(userId),
                delivery: blockStates[userId] ?? .unknown
            )
        }
        .sorted { $0.userId < $1.userId }
    }

    public func rememberBlockedPerson(userId: String, displayName: String?) async {
        guard !userId.isEmpty else { return }
        blockedPersonLabels[userId] = BlockedPersonLabel(
            name: displayName, blockedAt: Date()
        )
    }

    public func isBlocked(userId: String) async -> Bool {
        blockedUserIds.contains(userId)
    }

    public func blockedUserIds() async -> Set<String> {
        blockedUserIds
    }

    public func blockDeliveryState(userId: String) async -> SafetyDeliveryState {
        blockStates[userId] ?? .unknown
    }

    public func refreshBlockedUsers() async throws -> [BlockedUser] {
        if let err = forcedError { throw err }
        return blockedUserIds.map { BlockedUser(userId: $0) }
    }

    public func submitReport(
        targetUserId: String?,
        contentId: String?,
        contentType: String?,
        reason: ReportReason,
        details: String?
    ) async throws -> String {
        attemptedSafetyWrites.append("report:\(targetUserId ?? contentId ?? "-")")
        if let err = forcedError ?? safetyError { throw err }
        recordedReports.append((targetUserId: targetUserId, reason: reason))
        recordedReportContent.append((contentId: contentId, contentType: contentType))
        let key = "fake-report-\(recordedReports.count)"
        reportStates[key] = simulatedServerAnswer
        storedLatestReportKey = key
        if let targetUserId, !targetUserId.isEmpty {
            storedLatestReportKeyByTarget[targetUserId] = key
        }
        return key
    }

    public func reportDeliveryState(reportKey: String) async -> SafetyDeliveryState {
        reportStates[reportKey] ?? .unknown
    }

    public func latestReportKey(targetUserId: String?) async -> String? {
        guard let targetUserId, !targetUserId.isEmpty else { return storedLatestReportKey }
        return storedLatestReportKeyByTarget[targetUserId]
    }

    /// Mirrors the live re-arm: a refused piece of work becomes owed again, and
    /// a retry of anything else changes nothing and says so.
    @discardableResult
    public func retryReport(reportKey: String) async -> Bool {
        guard reportStates[reportKey] == .failed else { return false }
        reportStates[reportKey] = .queued
        return true
    }

    @discardableResult
    public func retryBlock(userId: String) async -> Bool {
        guard blockStates[userId] == .failed else { return false }
        blockStates[userId] = .queued
        return true
    }

    /// Mirrors the live retirement: the account-wide pointer goes only while it
    /// still names this report, and a report the server has not applied keeps its
    /// per-person pointer and its state so its own screen goes on saying so.
    @discardableResult
    public func retireLatestReport(reportKey: String) async -> Bool {
        guard let stored = storedLatestReportKey else { return true }
        guard stored == reportKey else { return false }
        storedLatestReportKey = nil
        if reportStates[reportKey] == .confirmed {
            reportStates[reportKey] = nil
            for (target, key) in storedLatestReportKeyByTarget where key == reportKey {
                storedLatestReportKeyByTarget[target] = nil
            }
        }
        return true
    }

    /// Drives what a later delivery-state read reports, so a test can exercise
    /// the queued, confirmed, and refused branches without a network.
    public func setSimulatedServerAnswer(_ state: SafetyDeliveryState) {
        simulatedServerAnswer = state
        for key in reportStates.keys { reportStates[key] = state }
        for key in blockStates.keys { blockStates[key] = state }
    }

    // MARK: - Referrals

    private var referralProfile: ReferralProfile = ReferralProfile.preview

    /// Applied referral codes (for test assertions).
    public private(set) var recordedAppliedCodes: [String] = []

    public func getReferralProfile() async throws -> ReferralProfile {
        if let err = forcedError { throw err }
        return referralProfile
    }

    public func applyReferralCode(_ code: String) async throws -> ReferralApplyResult {
        if let err = forcedError { throw err }
        recordedAppliedCodes.append(code)
        return ReferralApplyResult(success: true, message: "Referral code applied! Your friend will receive their reward.")
    }
}
#endif
