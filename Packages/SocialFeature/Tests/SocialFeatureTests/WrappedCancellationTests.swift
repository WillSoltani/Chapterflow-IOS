import CoreKit
import Foundation
import Models
import Networking
import Testing
@testable import SocialFeature

/// A cancelled Social request is cancellation, never a failure (V4-02, the
/// CR2-networking-auth-core-11 remainder; W6-ACCOUNT-PRIVACY invariants 1-2).
///
/// `URLSession` reports a cancelled task as `URLError(.cancelled)` (or the
/// `NSError` it bridges from), not `CancellationError`. Each converted site is
/// driven once per shape: the screen shows no error text and no failed phase,
/// the prior state stays, and the two rethrowing sites in
/// `ReflectionSaveFlow` still rethrow cancellation (as `CancellationError`).
@Suite("Wrapped cancellation is silent in Social (V4-02)")
@MainActor
struct WrappedCancellationTests {

    /// The three shapes a cancelled request arrives in.
    enum Shape: String, CaseIterable, Sendable {
        case cancellationError, urlErrorCancelled, bridgedNSError

        var error: any Error {
            switch self {
            case .cancellationError: CancellationError()
            case .urlErrorCancelled: URLError(.cancelled)
            case .bridgedNSError: NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
            }
        }
    }

    // MARK: - PairsModel :133

    @Test("PairsModel: a cancelled pairs read shows no error and no notice", arguments: Shape.allCases)
    func pairsLoad(_ shape: Shape) async {
        let model = PairsModel(repository: CancellingSocialRepository(shape: shape, cancels: [.getPairs]))
        await model.load()
        if case .error(let message) = model.phase {
            Issue.record("a cancellation moved the phase to .error(\(message))")
        }
        #expect(model.phase == .loading, "the prior state stays: nothing had loaded")
        #expect(model.loadNotice == nil)
    }

    // MARK: - ReflectionSaveFlow :92, :133 (rethrowing sites)

    @Test("ReflectionSaveFlow.save: a cancelled send rethrows cancellation and queues nothing new", arguments: Shape.allCases)
    func reflectionSaveRethrows(_ shape: Shape) async throws {
        let (outbox, permit) = Self.makeOutbox()
        let flow = ReflectionSaveFlow(client: CancellingClient(shape: shape), outbox: outbox, workPermit: permit)
        do {
            let outcome = try await flow.save(bookId: "b-1", chapterN: 1, exampleId: "ex-1", text: Self.reflectionText)
            Issue.record("a cancelled save must rethrow, not answer \(outcome)")
        } catch {
            #expect(error is CancellationError, "rethrown as CancellationError, got \(error)")
        }
    }

    @Test("ReflectionSaveFlow.syncPending: a cancelled retry rethrows cancellation and keeps the item", arguments: Shape.allCases)
    func reflectionSyncRethrows(_ shape: Shape) async throws {
        let (outbox, permit) = Self.makeOutbox()
        // Queue one item the way an offline save does.
        let offline = ReflectionSaveFlow(client: OfflineClient(), outbox: outbox, workPermit: permit)
        let queued = try await offline.save(bookId: "b-1", chapterN: 1, exampleId: "ex-1", text: Self.reflectionText)
        guard case .pending = queued else {
            Issue.record("the offline save must queue the item, got \(queued)")
            return
        }

        let flow = ReflectionSaveFlow(client: CancellingClient(shape: shape), outbox: outbox, workPermit: permit)
        do {
            let left = try await flow.syncPending(bookId: "b-1", chapterN: 1)
            Issue.record("a cancelled retry must rethrow, not answer \(left)")
        } catch {
            #expect(error is CancellationError, "rethrown as CancellationError, got \(error)")
        }
        let items = await outbox.all(bookId: "b-1", chapterN: 1)
        #expect(items.count == 1)
        #expect(items.first?.syncState == .pending, "a cancelled retry leaves the item queued")
    }

    // MARK: - ReflectionsModel :212, :228, :292

    @Test("ReflectionsModel.load: a cancelled queue retry ends the load quietly", arguments: Shape.allCases)
    func reflectionsSyncCancelled(_ shape: Shape) async {
        let repository = CancellingSocialRepository(shape: shape, cancels: [.syncPendingReflections])
        let model = ReflectionsModel(repository: repository, bookId: "b-1", chapterN: 1)
        await model.load()
        #expect(model.historyPhase == .idle, "a cancelled load returns to rest, got \(model.historyPhase)")
        #expect(repository.calls.value[.getReflections, default: 0] == 0, "a cancelled load reads nothing further")
    }

    @Test("ReflectionsModel.load: a cancelled history read is not a failed history", arguments: Shape.allCases)
    func reflectionsHistoryCancelled(_ shape: Shape) async {
        let repository = CancellingSocialRepository(shape: shape, cancels: [.getReflections])
        let model = ReflectionsModel(repository: repository, bookId: "b-1", chapterN: 1)
        await model.load()
        #expect(model.historyPhase != .failed, "a cancellation is not 'could not load the history'")
        #expect(model.historyPhase == .idle)
    }

    @Test("ReflectionsModel.submitReflection: a cancelled save shows no error and keeps the draft", arguments: Shape.allCases)
    func reflectionsSubmitCancelled(_ shape: Shape) async {
        let repository = CancellingSocialRepository(shape: shape, cancels: [.postReflection])
        let example = ResolvedExample(
            exampleId: "ex-1", title: "Example", scenario: "A scenario", whatToDo: [],
            whyItMatters: "Because", contexts: [], category: nil
        )
        let model = ReflectionsModel(repository: repository, bookId: "b-1", chapterN: 1, examples: [example])
        #expect(model.startComposing(exampleId: "ex-1"))
        model.draftText = Self.reflectionText
        await model.submitReflection()
        #expect(model.submitError == nil, "a cancellation renders no text: \(model.submitError ?? "")")
        #expect(model.draftText == Self.reflectionText, "the draft stays")
        #expect(!model.isSubmitting)
    }

    // MARK: - BlockedPeopleModel :72

    @Test("BlockedPeopleModel: a cancelled block-list refresh does not say the server is unreachable", arguments: Shape.allCases)
    func blockedPeopleLoad(_ shape: Shape) async {
        let model = BlockedPeopleModel(
            repository: CancellingSocialRepository(shape: shape, cancels: [.refreshBlockedUsers])
        )
        await model.load()
        #expect(!model.isServerUnreachable, "a cancellation is not 'server unreachable'")
        #expect(model.phase == .loading, "the cancelled load changes nothing on screen")
    }

    // MARK: - PrivacySettingsModel :131

    @Test("PrivacySettingsModel: a cancelled read is not an unavailable reason", arguments: Shape.allCases)
    func privacySettingsLoad(_ shape: Shape) async {
        let model = PrivacySettingsModel(
            repository: CancellingSocialRepository(shape: shape, cancels: [.getPartnerVisibility])
        )
        await model.load()
        if case .unavailable(let reason) = model.loadState {
            Issue.record("a cancellation rendered as unavailable: \(reason)")
        }
        #expect(model.loadState == .loading)
    }

    // MARK: - ProfileModel :209

    @Test("ProfileModel: a cancelled profile read shows no error and no notice", arguments: Shape.allCases)
    func profileLoad(_ shape: Shape) async {
        let model = ProfileModel(repository: CancellingSocialRepository(shape: shape, cancels: [.getMyProfile]))
        await model.load()
        if case .error(let message) = model.phase {
            Issue.record("a cancellation moved the phase to .error(\(message))")
        }
        #expect(model.loadNotice == nil)
    }

    // MARK: - Support

    static let reflectionText = "A reflection long enough to be accepted by the form."

    private static func makeOutbox() -> (ReflectionOutbox, SessionWorkPermit) {
        let file = FileManager.default.temporaryDirectory
            .appending(path: "wrapped_cancel_outbox_\(UUID().uuidString).json")
        let permit = SessionWorkPermit()
        return (ReflectionOutbox(fileURL: file, workPermit: permit), permit)
    }
}

// MARK: - Doubles

/// Throws the shape for every request.
private struct CancellingClient: APIClientProtocol {
    let shape: WrappedCancellationTests.Shape

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        throw shape.error
    }
}

/// Fails every request as offline: a retryable failure, so a save is queued.
private struct OfflineClient: APIClientProtocol {
    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        throw AppError.offline
    }
}

private final class CallLog: @unchecked Sendable {
    // concurrency-invariant: every access goes through `lock`.
    private let lock = NSLock()
    private var counts: [CancellingSocialRepository.Operation: Int] = [:]
    var value: [CancellingSocialRepository.Operation: Int] { lock.withLock { counts } }
    func record(_ operation: CancellingSocialRepository.Operation) {
        lock.withLock { counts[operation, default: 0] += 1 }
    }
}

/// `FakeSocialRepository`, except that the named operations throw the shape.
/// The fake's own `error:` takes only an `AppError`, which is exactly the form a
/// wrapped cancellation does not arrive in.
private struct CancellingSocialRepository: SocialRepository {
    enum Operation: Hashable, Sendable {
        case getMyProfile, getPartnerVisibility, getPairs, getReflections
        case postReflection, syncPendingReflections, refreshBlockedUsers
    }

    let shape: WrappedCancellationTests.Shape
    let cancels: Set<Operation>
    let base = FakeSocialRepository()
    let calls = CallLog()

    private func gate(_ operation: Operation) throws {
        calls.record(operation)
        if cancels.contains(operation) { throw shape.error }
    }

    func getMyProfile() async throws -> OwnProfile {
        try gate(.getMyProfile)
        return try await base.getMyProfile()
    }
    func getMyBadgeAwards() async throws -> ProfileBadgeAwards { try await base.getMyBadgeAwards() }
    func getMyCurrentStreak() async throws -> Int? { try await base.getMyCurrentStreak() }
    func getMyBooksCompleted() async throws -> Int? { try await base.getMyBooksCompleted() }
    func getMyFlowPointsBalance() async throws -> Int? { try await base.getMyFlowPointsBalance() }
    func getMyTier() async throws -> ProfileTier? { try await base.getMyTier() }
    func updateDisplayName(_ displayName: String) async throws -> DisplayNameUpdate {
        try await base.updateDisplayName(displayName)
    }
    func getPartnerVisibility() async throws -> PartnerVisibility {
        try gate(.getPartnerVisibility)
        return try await base.getPartnerVisibility()
    }
    func updatePartnerVisibility(_ visibility: PartnerVisibility) async throws -> PartnerVisibility {
        try await base.updatePartnerVisibility(visibility)
    }
    func getPublicProfile(userId: String) async throws -> PublicProfile {
        try await base.getPublicProfile(userId: userId)
    }
    func sessionAccountID() async -> String? { await base.sessionAccountID() }
    func getPairs() async throws -> [ReadingPair] {
        try gate(.getPairs)
        return try await base.getPairs()
    }
    func createInvite(consent: PairingConsent) async throws -> PairInvite {
        try await base.createInvite(consent: consent)
    }
    func acceptInvite(code: String, consent: PairingConsent) async throws -> PairAcceptance {
        try await base.acceptInvite(code: code, consent: consent)
    }
    func deletePair(partnerId: String) async throws { try await base.deletePair(partnerId: partnerId) }
    func nudgePartner(partnerId: String) async throws { try await base.nudgePartner(partnerId: partnerId) }
    func postShareEvent(cardType: ShareCardType, destination: ShareEventDestination) async throws {
        try await base.postShareEvent(cardType: cardType, destination: destination)
    }
    func getReflections(bookId: String, chapterN: Int) async throws -> [ChapterReflection] {
        try gate(.getReflections)
        return try await base.getReflections(bookId: bookId, chapterN: chapterN)
    }
    func getPendingReflections(bookId: String, chapterN: Int) async -> [PendingReflectionItem] {
        await base.getPendingReflections(bookId: bookId, chapterN: chapterN)
    }
    func postReflection(
        bookId: String,
        chapterN: Int,
        exampleId: String,
        text: String
    ) async throws -> ReflectionSaveOutcome {
        try gate(.postReflection)
        return try await base.postReflection(bookId: bookId, chapterN: chapterN, exampleId: exampleId, text: text)
    }
    func requestFeedback(
        bookId: String,
        chapterN: Int,
        exampleId: String,
        reflectionText: String
    ) async throws -> String {
        try await base.requestFeedback(
            bookId: bookId, chapterN: chapterN, exampleId: exampleId, reflectionText: reflectionText
        )
    }
    func queueFeedbackForPending(localId: String) async throws -> PendingReflectionItem? {
        try await base.queueFeedbackForPending(localId: localId)
    }
    func syncPendingReflections(bookId: String, chapterN: Int) async throws -> [PendingReflectionItem] {
        try gate(.syncPendingReflections)
        return try await base.syncPendingReflections(bookId: bookId, chapterN: chapterN)
    }
    func blockUser(userId: String) async throws { try await base.blockUser(userId: userId) }
    func unblockUser(userId: String) async throws { try await base.unblockUser(userId: userId) }
    func isBlocked(userId: String) async -> Bool { await base.isBlocked(userId: userId) }
    func blockedUserIds() async -> Set<String> { await base.blockedUserIds() }
    func blockDeliveryState(userId: String) async -> SafetyDeliveryState {
        await base.blockDeliveryState(userId: userId)
    }
    func blockedPeople() async -> [BlockedPerson] { await base.blockedPeople() }
    func rememberBlockedPerson(userId: String, displayName: String?) async {
        await base.rememberBlockedPerson(userId: userId, displayName: displayName)
    }
    func refreshBlockedUsers() async throws -> [BlockedUser] {
        try gate(.refreshBlockedUsers)
        return try await base.refreshBlockedUsers()
    }
    func submitReport(
        targetUserId: String?,
        contentId: String?,
        contentType: String?,
        reason: ReportReason,
        details: String?
    ) async throws -> String {
        try await base.submitReport(
            targetUserId: targetUserId, contentId: contentId, contentType: contentType,
            reason: reason, details: details
        )
    }
    func reportDeliveryState(reportKey: String) async -> SafetyDeliveryState {
        await base.reportDeliveryState(reportKey: reportKey)
    }
    func latestReportKey(targetUserId: String?) async -> String? {
        await base.latestReportKey(targetUserId: targetUserId)
    }
    func retryReport(reportKey: String) async -> Bool { await base.retryReport(reportKey: reportKey) }
    func retryBlock(userId: String) async -> Bool { await base.retryBlock(userId: userId) }
    func retireLatestReport(reportKey: String) async -> Bool {
        await base.retireLatestReport(reportKey: reportKey)
    }
}
