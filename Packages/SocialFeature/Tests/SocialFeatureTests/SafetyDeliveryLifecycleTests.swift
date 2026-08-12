import Testing
import Foundation
import SwiftUI
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
@testable import SocialFeature

// MARK: - Fixtures

private final class LifecycleStubClient: APIClientProtocol, @unchecked Sendable {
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

private func testNamespace() -> String {
    let digest = UUID().uuidString.lowercased().filter { $0.isHexDigit }
    let padded = (digest + String(repeating: "a", count: 64)).prefix(64)
    return "account-v1-\(padded)"
}

/// A store on disk, so "relaunch" is a genuinely fresh container over the same
/// file rather than a shared in-memory handle that would hide the bug.
private func makeDurableStore() throws -> URL {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "cf-safe-02-life-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appending(path: "store.sqlite")
}

private func openContainer(at url: URL) throws -> ModelContainer {
    let schema = Schema(PersistenceSchemaV8.models)
    return try ModelStoreOpener.open(
        for: schema,
        configurations: ModelConfiguration(schema: schema, url: url)
    )
}

private func repository(
    client: any APIClientProtocol,
    container: ModelContainer,
    namespace: String,
    account: String = "acct-1"
) throws -> LiveSocialRepository {
    try LiveSocialRepository(
        client: client, storageNamespace: namespace,
        container: container, accountID: account
    )
}

private func offlineClient() -> LifecycleStubClient {
    let client = LifecycleStubClient()
    client.failWith = AppError.offline
    return client
}

/// What the dispatcher does when the server ACCEPTS a row: the row is deleted
/// and the verdict is recorded in the same save (`SyncStore.deleteMutation`).
/// Reproduced here because SocialFeature does not depend on SyncEngine — the
/// SyncEngine suite pins that this is what the engine actually writes.
private func drainApplied(
    container: ModelContainer,
    accountID: String,
    kind: MutationKind,
    subject: String
) throws {
    let context = ModelContext(container)
    let kindRaw = kind.rawValue
    let rows = try context.fetch(FetchDescriptor<PendingMutation>())
        .filter { $0.userId == accountID && $0.kindRaw == kindRaw }
    for row in rows {
        MutationOutcomeLedger.stage(
            .applied,
            mutationId: row.mutationId,
            for: MutationOutcomeSubject(userId: accountID, kind: kind, subjectId: subject),
            in: context
        )
        context.delete(row)
    }
    try context.save()
}

/// What the dispatcher does when the server REFUSES a row: it is held in
/// quarantine — out of the drainable set — and the refusal is recorded.
private func drainRefused(
    container: ModelContainer,
    accountID: String,
    kind: MutationKind,
    subject: String
) throws {
    let context = ModelContext(container)
    let kindRaw = kind.rawValue
    let rows = try context.fetch(FetchDescriptor<PendingMutation>())
        .filter { $0.userId == accountID && $0.kindRaw == kindRaw }
    for row in rows {
        row.statusRaw = MutationStatus.quarantined.rawValue
        row.attemptCount = 8
        row.lastError = "terminal"
        MutationOutcomeLedger.stage(
            .quarantined,
            mutationId: row.mutationId,
            for: MutationOutcomeSubject(userId: accountID, kind: kind, subjectId: subject),
            in: context
        )
    }
    try context.save()
}

private func mutationRows(
    _ container: ModelContainer,
    kind: MutationKind
) throws -> [PendingMutation] {
    let kindRaw = kind.rawValue
    return try ModelContext(container)
        .fetch(FetchDescriptor<PendingMutation>())
        .filter { $0.kindRaw == kindRaw }
}

private func pair(_ id: String) -> ReadingPair {
    ReadingPair(
        partnerId: id,
        partnerDisplayName: "Partner \(id)",
        partnerAvatarUrl: nil,
        partnerAvatarEmoji: nil,
        partnerTier: .reader,
        partnerCurrentStreak: 3,
        partnerBooksFinished: 1,
        status: .active,
        pairedAt: nil
    )
}

// MARK: - A block after the drain that applied it

@Suite("WP-SAFE-02 a block outlives its own evidence")
struct BlockDurabilityAfterDrainTests {

    /// The failure this closes: block, drain, refresh, kill. Every durable trace
    /// of the block is legitimately gone by then — the row was deleted when the
    /// server took it, and the acknowledgement was retired by the list read —
    /// so anything held only in memory un-hides the person at the next launch.
    @Test("a block survives a drain, a refresh, and a relaunch that cannot reach the network")
    func blockSurvivesDrainRefreshAndRelaunch() async throws {
        let storeURL = try makeDurableStore()
        let namespace = testNamespace()
        let client = LifecycleStubClient()
        let firstContainer = try openContainer(at: storeURL)
        let first = try repository(client: client, container: firstContainer, namespace: namespace)

        try await first.blockUser(userId: "partner-1")
        try drainApplied(
            container: firstContainer, accountID: "acct-1",
            kind: .safetyBlock, subject: "block:partner-1"
        )
        #expect(await first.isBlocked(userId: "partner-1"))

        // The list read that retires the acknowledgement.
        client.blockedIds = ["partner-1"]
        _ = try await first.refreshBlockedUsers()
        #expect(try mutationRows(firstContainer, kind: .safetyBlock).isEmpty)

        // Relaunch: fresh container, fresh repository, no network at all.
        let secondContainer = try openContainer(at: storeURL)
        let second = try repository(
            client: offlineClient(), container: secondContainer, namespace: namespace
        )
        _ = try? await second.refreshBlockedUsers()

        #expect(
            await second.isBlocked(userId: "partner-1"),
            "the block died at the first relaunch after the server took it"
        )
        #expect(await second.blockedUserIds().contains("partner-1"))
        #expect(
            await second.blockDeliveryState(userId: "partner-1") == .confirmed,
            "the server's own cached list holds this block, and the screen was told nothing"
        )
    }

    /// A list generated before the block landed has not heard about it. Silence
    /// is not a contradiction, and retiring the acknowledgement on the strength
    /// of it loses the block just as completely.
    @Test("a stale list does not retire the acknowledgement that outlives the row")
    func staleListDoesNotRetireAnAcknowledgement() async throws {
        let storeURL = try makeDurableStore()
        let namespace = testNamespace()
        let client = LifecycleStubClient()
        let firstContainer = try openContainer(at: storeURL)
        let first = try repository(client: client, container: firstContainer, namespace: namespace)

        try await first.blockUser(userId: "partner-1")
        try drainApplied(
            container: firstContainer, accountID: "acct-1",
            kind: .safetyBlock, subject: "block:partner-1"
        )
        client.blockedIds = []  // the read raced the block and missed it
        _ = try await first.refreshBlockedUsers()

        let secondContainer = try openContainer(at: storeURL)
        let second = try repository(
            client: offlineClient(), container: secondContainer, namespace: namespace
        )
        #expect(
            await second.isBlocked(userId: "partner-1"),
            "a list that had not heard about the block was allowed to erase it"
        )
    }

    /// The opposite direction, which the cached list makes newly possible to get
    /// wrong: a lift the server applied must not be undone by a list read before it.
    @Test("an unblock the server applied is not resurrected by the cached list")
    func appliedUnblockIsNotResurrectedByTheCache() async throws {
        let storeURL = try makeDurableStore()
        let namespace = testNamespace()
        let client = LifecycleStubClient()
        let firstContainer = try openContainer(at: storeURL)
        let first = try repository(client: client, container: firstContainer, namespace: namespace)

        try await first.blockUser(userId: "partner-1")
        try drainApplied(
            container: firstContainer, accountID: "acct-1",
            kind: .safetyBlock, subject: "block:partner-1"
        )
        client.blockedIds = ["partner-1"]
        _ = try await first.refreshBlockedUsers()

        try await first.unblockUser(userId: "partner-1")
        #expect(await first.isBlocked(userId: "partner-1") == false)
        try drainApplied(
            container: firstContainer, accountID: "acct-1",
            kind: .safetyBlock, subject: "unblock:partner-1"
        )
        #expect(
            await first.isBlocked(userId: "partner-1") == false,
            "a cached list resurrected a block the server had already lifted"
        )

        let secondContainer = try openContainer(at: storeURL)
        let second = try repository(
            client: offlineClient(), container: secondContainer, namespace: namespace
        )
        #expect(await second.isBlocked(userId: "partner-1") == false)
    }

    /// The deep-link path: a profile opened in a fresh session before anything
    /// has managed to read the block list.
    @Test("a deep-linked profile in a fresh offline session still shows the block")
    @MainActor
    func deepLinkedProfileSeesTheBlock() async throws {
        let storeURL = try makeDurableStore()
        let namespace = testNamespace()
        let client = LifecycleStubClient()
        let firstContainer = try openContainer(at: storeURL)
        let first = try repository(client: client, container: firstContainer, namespace: namespace)

        try await first.blockUser(userId: "partner-1")
        try drainApplied(
            container: firstContainer, accountID: "acct-1",
            kind: .safetyBlock, subject: "block:partner-1"
        )
        client.blockedIds = ["partner-1"]
        _ = try await first.refreshBlockedUsers()

        let second = try repository(
            client: offlineClient(),
            container: try openContainer(at: storeURL),
            namespace: namespace
        )
        let model = PublicProfileModel(userId: "partner-1", repository: second)
        await model.load()
        #expect(
            model.isBlocked,
            "a deep link rendered the profile of somebody the user had blocked"
        )
    }

    /// Account scoping, now that the list itself is on disk under a key.
    @Test("a cached block list belongs to one account")
    func cachedListIsAccountScoped() async throws {
        let storeURL = try makeDurableStore()
        let namespace = testNamespace()
        let client = LifecycleStubClient()
        client.blockedIds = ["partner-1"]
        let container = try openContainer(at: storeURL)
        let accountA = try repository(
            client: client, container: container, namespace: namespace, account: "acct-A"
        )
        _ = try await accountA.refreshBlockedUsers()

        let accountB = try repository(
            client: offlineClient(),
            container: try openContainer(at: storeURL),
            namespace: namespace,
            account: "acct-B"
        )
        #expect(await accountB.isBlocked(userId: "partner-1") == false)
        #expect(await accountA.isBlocked(userId: "partner-1"))
    }
}

// MARK: - What became of a report

@Suite("WP-SAFE-02 a settled outcome is reachable")
struct SafetyDeliveryReachabilityTests {

    @Test("a report's outcome is still answerable after the screen and the app are gone")
    @MainActor
    func reportOutcomeSurvivesRelaunch() async throws {
        let storeURL = try makeDurableStore()
        let namespace = testNamespace()
        let firstContainer = try openContainer(at: storeURL)
        let first = try repository(
            client: LifecycleStubClient(), container: firstContainer, namespace: namespace
        )
        let key = try await first.submitReport(
            targetUserId: "partner-1", contentId: nil, contentType: "reading_pair",
            reason: .harassment, details: nil
        )
        try drainApplied(
            container: firstContainer, accountID: "acct-1", kind: .safetyReport, subject: key
        )

        let second = try repository(
            client: offlineClient(),
            container: try openContainer(at: storeURL),
            namespace: namespace
        )
        #expect(await second.latestReportKey(targetUserId: "partner-1") == key)
        #expect(await second.reportDeliveryState(reportKey: key) == .confirmed)

        let model = PublicProfileModel(userId: "partner-1", repository: second)
        await model.load()
        #expect(
            model.reportState == .confirmed,
            "the confirmed state was unreachable through any production path"
        )
    }

    @Test("a report about one person is never reported on somebody else's screen")
    func reportPointersAreScopedToTheirTarget() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try repository(
            client: LifecycleStubClient(), container: container, namespace: testNamespace()
        )
        let key = try await repo.submitReport(
            targetUserId: "partner-1", contentId: nil, contentType: nil,
            reason: .spam, details: nil
        )
        #expect(await repo.latestReportKey(targetUserId: "partner-1") == key)
        #expect(await repo.latestReportKey(targetUserId: "partner-2") == nil)
        #expect(await repo.latestReportKey(targetUserId: nil) == key)
    }

    @Test("a report the server refused is picked up by a screen that was not open")
    @MainActor
    func refusedReportReachesALaterScreen() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try repository(
            client: LifecycleStubClient(), container: container, namespace: testNamespace()
        )
        let key = try await repo.submitReport(
            targetUserId: "partner-1", contentId: nil, contentType: nil,
            reason: .spam, details: nil
        )
        try drainRefused(
            container: container, accountID: "acct-1", kind: .safetyReport, subject: key
        )

        let model = PublicProfileModel(userId: "partner-1", repository: repo)
        await model.load()
        #expect(model.reportState == .failed, "a refused report was never surfaced anywhere")
        #expect(model.reportState != .confirmed)
    }
}

// MARK: - Retry

@Suite("WP-SAFE-02 retry actually retries")
struct SafetyRetryTests {

    /// The refused row is held OUT of the dispatcher's drainable set, so a retry
    /// that only re-read the verdict could never return anything but the same
    /// refusal. Re-arming is what makes the control do what it says.
    @Test("retrying a refused report puts it back in the drainable set")
    func retryRearmsARefusedReport() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try repository(
            client: LifecycleStubClient(), container: container, namespace: testNamespace()
        )
        let key = try await repo.submitReport(
            targetUserId: "partner-1", contentId: nil, contentType: nil,
            reason: .harassment, details: nil
        )
        try drainRefused(
            container: container, accountID: "acct-1", kind: .safetyReport, subject: key
        )
        #expect(await repo.reportDeliveryState(reportKey: key) == .failed)

        #expect(await repo.retryReport(reportKey: key), "nothing was re-armed")

        let rows = try mutationRows(container, kind: .safetyReport)
        #expect(rows.count == 1)
        #expect(
            rows.first?.statusRaw == MutationStatus.pending.rawValue,
            "the retried report is still quarantined, so no drain will ever pick it up"
        )
        #expect(rows.first?.attemptCount == 0)
        #expect(
            await repo.reportDeliveryState(reportKey: key) == .queued,
            "the retried report still reads as failed"
        )
    }

    @Test("retrying a refused block re-arms it without ever un-hiding the person")
    func retryRearmsARefusedBlock() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try repository(
            client: LifecycleStubClient(), container: container, namespace: testNamespace()
        )
        try await repo.blockUser(userId: "partner-1")
        try drainRefused(
            container: container, accountID: "acct-1",
            kind: .safetyBlock, subject: "block:partner-1"
        )
        #expect(await repo.blockDeliveryState(userId: "partner-1") == .failed)
        #expect(await repo.isBlocked(userId: "partner-1"))

        #expect(await repo.retryBlock(userId: "partner-1"))
        #expect(await repo.blockDeliveryState(userId: "partner-1") == .queued)
        #expect(
            await repo.isBlocked(userId: "partner-1"),
            "retrying a block un-hid the person it was about"
        )
        let rows = try mutationRows(container, kind: .safetyBlock)
        #expect(rows.first?.statusRaw == MutationStatus.pending.rawValue)
    }

    @Test("retrying work nobody refused changes nothing and says so")
    func retryOfUnheldWorkIsHonest() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try repository(
            client: LifecycleStubClient(), container: container, namespace: testNamespace()
        )
        let key = try await repo.submitReport(
            targetUserId: "partner-1", contentId: nil, contentType: nil,
            reason: .spam, details: nil
        )
        #expect(await repo.retryReport(reportKey: key) == false)
        #expect(await repo.retryReport(reportKey: "no-such-report") == false)
        #expect(await repo.retryBlock(userId: "partner-9") == false)
    }
}

// MARK: - The surfaces

@Suite("WP-SAFE-02 surfaces keep up with the server")
struct SafetySurfaceFreshnessTests {

    @Test("a settled report reaches a screen that was not watching")
    @MainActor
    func settledReportReachesTheScreen() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1")])
        let model = PairsModel(repository: repo)
        await model.load()
        await model.report(partnerId: "partner-1", reason: .spam, details: "")
        #expect(model.lastReportState == .queued)

        // The drain settles it while nothing on this screen is looking.
        await repo.setSimulatedServerAnswer(.confirmed)
        await model.refreshSafetyState()
        #expect(
            model.lastReportState == .confirmed,
            "a report the server received stayed queued on screen forever"
        )
    }

    @Test("a screen opened later still knows what became of the report")
    @MainActor
    func aLaterScreenAdoptsTheLastReport() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1")])
        let first = PairsModel(repository: repo)
        await first.load()
        await first.report(partnerId: "partner-1", reason: .spam, details: "")
        await repo.setSimulatedServerAnswer(.confirmed)

        let second = PairsModel(repository: repo)
        await second.load()
        #expect(
            second.lastReportState == .confirmed,
            "leaving the screen threw away the report's outcome"
        )
    }

    @Test("Try Again on a refused report makes it owed again")
    @MainActor
    func retryFromTheBannerChangesSomething() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1")])
        let model = PairsModel(repository: repo)
        await model.load()
        await model.report(partnerId: "partner-1", reason: .spam, details: "")
        await repo.setSimulatedServerAnswer(.failed)
        await model.refreshSafetyState()
        #expect(model.lastReportState == .failed)

        await model.retryLastReport()
        #expect(
            model.lastReportState == .queued,
            "Try Again re-read the same refusal and changed nothing"
        )
    }

    /// Finding 4: the screen the block was placed from kept rendering the person
    /// and kept offering a nudge that would reach them.
    @Test("the partner detail stops showing a blocked partner and its actions")
    @MainActor
    func detailScreenDropsABlockedPartner() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1")])
        let model = PairsModel(repository: repo)
        await model.load()
        let target = model.pairs[0]
        let screen = PairDetailView(pair: target, model: model)
        #expect(screen.hasBlocked(target) == false)
        #expect(screen.offersPartnerActions(target))

        await model.block(partnerId: "partner-1")
        #expect(
            screen.hasBlocked(target),
            "the detail screen kept rendering the partner the user had just blocked"
        )
        #expect(
            screen.offersPartnerActions(target) == false,
            "a nudge could still be sent to a blocked partner from their detail screen"
        )
    }
}
