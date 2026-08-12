import Testing
import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
@testable import SocialFeature

// MARK: - WP-SAFE-02 — one ordering, two surfaces
//
// A person can be the subject of BOTH a settled answer and owed work at the same
// moment: an applied block from last week and a queued unblock from this morning,
// or an applied unblock and a re-block the server has not been sent yet. Which of
// the two speaks decides what the banners say.
//
// The blocked-people roster has always let owed work speak first. The partner
// surfaces — the PairDetail delivery banner and the public profile's blocked
// banner — read `SafetyJournal.blockState(userID:)`, which used to read the
// settled ledger record first and so answered "Block received / our safety team
// has it" about a block the user had just lifted, or about a re-block the server
// has never seen. Same person, same instant, two contradictory sentences.
//
// These pin the one ordering, asserted through `blockDeliveryState` (the partner
// surfaces' own path) and cross-checked against `blockedPeople()` so the two can
// never drift apart again. Nothing here waits on anything: every step is a
// durable write on this thread, so a break fails rather than hangs.

// MARK: - Fixtures

private final class OrderingStubClient: APIClientProtocol, @unchecked Sendable {
    var failWith: (any Error)?
    var blockedIds: [String] = []

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if let failWith { throw failWith }
        let json = endpoint.path == "/book/me/blocks" && endpoint.method == .get
            ? "{\"blockedUsers\":[\(blockedIds.map { "{\"userId\":\"\($0)\"}" }.joined(separator: ","))]}"
            : "{}"
        do {
            return try JSONCoding.decoder.decode(T.self, from: Data(json.utf8))
        } catch {
            throw AppError.decoding(error)
        }
    }
}

private func orderingNamespace() -> String {
    let digest = UUID().uuidString.lowercased().filter { $0.isHexDigit }
    let padded = (digest + String(repeating: "c", count: 64)).prefix(64)
    return "account-v1-\(padded)"
}

private func makeOrderingStore() throws -> URL {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "cf-safe-02-order-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appending(path: "store.sqlite")
}

private func openOrderingContainer(at url: URL) throws -> ModelContainer {
    let schema = Schema(PersistenceSchemaV8.models)
    return try ModelStoreOpener.open(
        for: schema,
        configurations: ModelConfiguration(schema: schema, url: url)
    )
}

private func orderingRepository(
    client: any APIClientProtocol,
    container: ModelContainer,
    namespace: String
) throws -> LiveSocialRepository {
    try LiveSocialRepository(
        client: client, storageNamespace: namespace,
        container: container, accountID: "acct-1"
    )
}

/// What the dispatcher does when the server ACCEPTS a row: the row is deleted and
/// the verdict recorded in the same save. Reproduced here because SocialFeature
/// does not depend on SyncEngine; the SyncEngine suite pins that this is what the
/// engine actually writes.
///
/// Crucially it does NOT retire the acknowledgement — only a successful
/// `GET /book/me/blocks` does that, in `reconcile(serverBlockList:)`. The window
/// where a settled record and owed work coexist is exactly this one.
private func drainApplied(
    container: ModelContainer,
    subject: String
) throws {
    let context = ModelContext(container)
    let kindRaw = MutationKind.safetyBlock.rawValue
    let rows = try context.fetch(FetchDescriptor<PendingMutation>())
        .filter { $0.userId == "acct-1" && $0.kindRaw == kindRaw }
    for row in rows {
        MutationOutcomeLedger.stage(
            .applied,
            mutationId: row.mutationId,
            for: MutationOutcomeSubject(
                userId: "acct-1", kind: .safetyBlock, subjectId: subject
            ),
            in: context
        )
        context.delete(row)
    }
    try context.save()
}

/// What the dispatcher does when the server REFUSES a row: held in quarantine,
/// out of the drainable set, refusal recorded.
private func drainRefused(
    container: ModelContainer,
    subject: String
) throws {
    let context = ModelContext(container)
    let kindRaw = MutationKind.safetyBlock.rawValue
    let rows = try context.fetch(FetchDescriptor<PendingMutation>())
        .filter { $0.userId == "acct-1" && $0.kindRaw == kindRaw }
    for row in rows {
        row.statusRaw = MutationStatus.quarantined.rawValue
        row.attemptCount = 8
        row.lastError = "terminal"
        MutationOutcomeLedger.stage(
            .quarantined,
            mutationId: row.mutationId,
            for: MutationOutcomeSubject(
                userId: "acct-1", kind: .safetyBlock, subjectId: subject
            ),
            in: context
        )
    }
    try context.save()
}

/// What the blocked-people list says about the same person at the same moment.
private func rosterDelivery(
    _ repo: LiveSocialRepository,
    _ userID: String
) async -> SafetyDeliveryState? {
    await repo.blockedPeople().first { $0.userId == userID }?.delivery
}

// MARK: - Owed work outranks a settled answer

@Suite("WP-SAFE-02 the partner surfaces answer with the same ordering as the list")
struct BlockAnswerOrderingTests {

    /// (a) An applied block, then an unblock nobody has sent yet.
    ///
    /// The acknowledgement for `block:partner-1` is still on disk — it is retired
    /// only by a successful block-list read, which has not happened. Answering
    /// from it says "the server has it and will review it" about a block the user
    /// lifted seconds ago, while the blocked list, correctly, says "Unblocking".
    @Test("a queued unblock outranks the applied block it lifts")
    func queuedUnblockOutranksTheAppliedBlock() async throws {
        let container = try openOrderingContainer(at: try makeOrderingStore())
        let repo = try orderingRepository(
            client: OrderingStubClient(), container: container, namespace: orderingNamespace()
        )

        try await repo.blockUser(userId: "partner-1")
        try drainApplied(container: container, subject: "block:partner-1")
        #expect(await repo.blockDeliveryState(userId: "partner-1") == .confirmed)

        try await repo.unblockUser(userId: "partner-1")

        let state = await repo.blockDeliveryState(userId: "partner-1")
        #expect(
            state == .queued,
            "the partner surfaces claimed a server answer (\(state)) for an unblock nobody has sent"
        )
        #expect(state != .confirmed)
        #expect(
            await rosterDelivery(repo, "partner-1") == state,
            "the blocked list and the partner banner disagree about the same person"
        )
    }

    /// (b) The worse direction: an applied unblock with no list read since, then a
    /// re-block. Answering from the stale `unblock:partner-1` record asserts the
    /// server holds a block it has never received — the exact false confirmation
    /// this package exists to remove.
    @Test("a queued re-block does not inherit the applied unblock's answer")
    func queuedReblockDoesNotInheritTheAppliedUnblock() async throws {
        let container = try openOrderingContainer(at: try makeOrderingStore())
        let repo = try orderingRepository(
            client: OrderingStubClient(), container: container, namespace: orderingNamespace()
        )

        try await repo.blockUser(userId: "partner-1")
        try drainApplied(container: container, subject: "block:partner-1")
        try await repo.unblockUser(userId: "partner-1")
        try drainApplied(container: container, subject: "unblock:partner-1")
        #expect(await repo.isBlocked(userId: "partner-1") == false)

        try await repo.blockUser(userId: "partner-1")

        let state = await repo.blockDeliveryState(userId: "partner-1")
        #expect(
            state == .queued,
            "a stale applied unblock answered (\(state)) for a block the server has never seen"
        )
        #expect(state != .confirmed)
        #expect(await repo.isBlocked(userId: "partner-1"))
        #expect(
            await rosterDelivery(repo, "partner-1") == state,
            "the blocked list and the partner banner disagree about the same person"
        )
    }

    /// Refused owed work still outranks the settled answer, and says the harder
    /// thing: this device asked, the server said no, here is a retry.
    @Test("a refused unblock reads as failed, not as the block's old confirmation")
    func refusedUnblockOutranksTheAppliedBlock() async throws {
        let container = try openOrderingContainer(at: try makeOrderingStore())
        let repo = try orderingRepository(
            client: OrderingStubClient(), container: container, namespace: orderingNamespace()
        )

        try await repo.blockUser(userId: "partner-1")
        try drainApplied(container: container, subject: "block:partner-1")
        try await repo.unblockUser(userId: "partner-1")
        try drainRefused(container: container, subject: "unblock:partner-1")

        let state = await repo.blockDeliveryState(userId: "partner-1")
        #expect(state == .failed, "a refused unblock read as \(state)")
        #expect(state != .confirmed)
        #expect(await rosterDelivery(repo, "partner-1") == state)
    }

    /// The other half of the invariant: with nothing owed, a settled answer still
    /// speaks. Owed-work-first must not become "never confirmed".
    @Test("a settled answer still speaks once nothing is owed")
    func settledAnswerStillSpeaksWithNothingOwed() async throws {
        let container = try openOrderingContainer(at: try makeOrderingStore())
        let client = OrderingStubClient()
        let repo = try orderingRepository(
            client: client, container: container, namespace: orderingNamespace()
        )

        try await repo.blockUser(userId: "partner-1")
        try drainApplied(container: container, subject: "block:partner-1")
        #expect(
            await repo.blockDeliveryState(userId: "partner-1") == .confirmed,
            "a block the server applied stopped being reported as applied"
        )

        // And after the list read retires the acknowledgement, the server's own
        // cached list keeps answering for it.
        client.blockedIds = ["partner-1"]
        _ = try await repo.refreshBlockedUsers()
        #expect(await repo.blockDeliveryState(userId: "partner-1") == .confirmed)
        #expect(await rosterDelivery(repo, "partner-1") == .confirmed)
    }

    /// Through the production surface rather than the repository: the profile's
    /// blocked banner is the sentence the user actually reads.
    @Test("the public profile banner does not confirm a re-block the server has not seen")
    @MainActor
    func profileBannerDoesNotConfirmAQueuedReblock() async throws {
        let container = try openOrderingContainer(at: try makeOrderingStore())
        let client = OrderingStubClient()
        client.failWith = AppError.offline
        let repo = try orderingRepository(
            client: client, container: container, namespace: orderingNamespace()
        )

        try await repo.blockUser(userId: "partner-1")
        try drainApplied(container: container, subject: "block:partner-1")
        try await repo.unblockUser(userId: "partner-1")
        try drainApplied(container: container, subject: "unblock:partner-1")
        try await repo.blockUser(userId: "partner-1")

        let model = PublicProfileModel(userId: "partner-1", repository: repo)
        await model.refreshSafetyState()
        #expect(model.isBlocked)
        #expect(
            model.blockState == .queued,
            "the profile told the user the server holds a block it has never been sent"
        )
        #expect(model.blockState != .confirmed)
    }
}
