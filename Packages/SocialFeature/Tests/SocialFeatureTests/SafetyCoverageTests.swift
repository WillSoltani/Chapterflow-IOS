import Testing
import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
@testable import SocialFeature

// MARK: - Fixtures

private final class SafetyStubClient: APIClientProtocol, @unchecked Sendable {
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

/// A durable store on disk, so a "relaunch" can be a genuinely fresh container
/// reading the same file rather than a shared in-memory handle.
private func makeDurableStore() throws -> URL {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "cf-safe-02-\(UUID().uuidString)", directoryHint: .isDirectory)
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

// MARK: - Red proof, now green

@Suite("WP-SAFE-02 red proof")
struct SafetyRedProofTests {

    @Test("a blocked partner does not reappear in the pairs list")
    @MainActor
    func blockedPartnerDoesNotReappearInPairs() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1"), pair("partner-2")])
        try? await repo.blockUser(userId: "partner-1")
        let model = PairsModel(repository: repo)
        await model.load()
        #expect(
            !model.pairs.contains { $0.partnerId == "partner-1" },
            "a blocked author's content reappeared on the pairs surface"
        )
        #expect(model.pairs.map(\.partnerId) == ["partner-2"])
        #expect(model.hiddenByBlockCount == 1)
    }

    @Test("a block survives relaunch")
    func blockSurvivesRelaunch() async throws {
        let storeURL = try makeDurableStore()
        let namespace = testNamespace()
        let client = SafetyStubClient()

        let firstContainer = try openContainer(at: storeURL)
        let first = try LiveSocialRepository(
            client: client, storageNamespace: namespace,
            container: firstContainer, accountID: "acct-1"
        )
        try await first.blockUser(userId: "partner-1")
        #expect(await first.isBlocked(userId: "partner-1"))

        // Relaunch: a fresh container over the same file, and a fresh repository.
        let secondContainer = try openContainer(at: storeURL)
        let second = try LiveSocialRepository(
            client: client, storageNamespace: namespace,
            container: secondContainer, accountID: "acct-1"
        )
        #expect(
            await second.isBlocked(userId: "partner-1"),
            "the block did not survive relaunch"
        )
    }
}

// MARK: - Durability and honesty

@Suite("WP-SAFE-02 durable safety work")
struct SafetyDurabilityTests {

    @Test("a block with nowhere durable to live is refused, not faked")
    func blockWithoutDurableHomeThrows() async throws {
        let repo = try LiveSocialRepository(
            client: SafetyStubClient(), storageNamespace: testNamespace()
        )
        await #expect(throws: (any Error).self) {
            try await repo.blockUser(userId: "partner-1")
        }
    }

    @Test("a queued block is never reported as confirmed by the server")
    func queuedBlockIsNotConfirmed() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try LiveSocialRepository(
            client: SafetyStubClient(), storageNamespace: testNamespace(),
            container: container, accountID: "acct-1"
        )
        try await repo.blockUser(userId: "partner-1")
        #expect(await repo.isBlocked(userId: "partner-1"))
        let state = await repo.blockDeliveryState(userId: "partner-1")
        #expect(state == .queued, "a block nobody has answered read as \(state)")
        #expect(state != .confirmed)
    }

    @Test("a report is queued durably and claims no server answer")
    func reportIsQueuedNotReceived() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try LiveSocialRepository(
            client: SafetyStubClient(), storageNamespace: testNamespace(),
            container: container, accountID: "acct-1"
        )
        let key = try await repo.submitReport(
            targetUserId: "partner-1", contentId: nil, contentType: "reading_pair",
            reason: .harassment, details: "rude nudges"
        )
        #expect(await repo.reportDeliveryState(reportKey: key) == .queued)

        let context = ModelContext(container)
        let rows = try context.fetch(FetchDescriptor<PendingMutation>())
        let reports = rows.filter { $0.kindRaw == MutationKind.safetyReport.rawValue }
        #expect(reports.count == 1, "the report was not written to the durable outbox")
        #expect(reports.first?.userId == "acct-1", "durable safety work must be account-scoped")
    }

    @Test("a report the server refused is reported as failed, never as received")
    func refusedReportReadsAsFailed() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try LiveSocialRepository(
            client: SafetyStubClient(), storageNamespace: testNamespace(),
            container: container, accountID: "acct-1"
        )
        let key = try await repo.submitReport(
            targetUserId: "partner-1", contentId: nil, contentType: nil,
            reason: .spam, details: nil
        )
        // The dispatcher's verdict, written where a reader can find it.
        let context = ModelContext(container)
        MutationOutcomeLedger.stage(
            .quarantined,
            mutationId: "m-1",
            for: MutationOutcomeSubject(userId: "acct-1", kind: .safetyReport, subjectId: key),
            in: context
        )
        try context.save()

        #expect(await repo.reportDeliveryState(reportKey: key) == .failed)
        #expect(await repo.reportDeliveryState(reportKey: key) != .confirmed)
    }

    @Test("a block the server refused still hides the person")
    func refusedBlockStillHides() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try LiveSocialRepository(
            client: SafetyStubClient(), storageNamespace: testNamespace(),
            container: container, accountID: "acct-1"
        )
        try await repo.blockUser(userId: "partner-1")
        let context = ModelContext(container)
        for row in try context.fetch(FetchDescriptor<PendingMutation>())
        where row.kindRaw == MutationKind.safetyBlock.rawValue {
            row.statusRaw = MutationStatus.quarantined.rawValue
        }
        MutationOutcomeLedger.stage(
            .quarantined,
            mutationId: "m-1",
            for: MutationOutcomeSubject(
                userId: "acct-1", kind: .safetyBlock, subjectId: "block:partner-1"
            ),
            in: context
        )
        try context.save()

        #expect(
            await repo.isBlocked(userId: "partner-1"),
            "a refused block un-hid the person the user blocked"
        )
        #expect(await repo.blockDeliveryState(userId: "partner-1") == .failed)

        // And durably, not only in the memory of the instance that asked. That
        // instance still holds the block in `localBlockedUserIds`, so it would
        // answer "blocked" even if the refused row were dropped from the durable
        // set; a fresh repository has nothing but what reached disk.
        let relaunched = try LiveSocialRepository(
            client: SafetyStubClient(), storageNamespace: testNamespace(),
            container: container, accountID: "acct-1"
        )
        #expect(
            await relaunched.isBlocked(userId: "partner-1"),
            "a refused block was un-hidden by a relaunch"
        )
    }

    @Test("an unread server block list is not an empty one")
    func unreadServerListDoesNotUnblock() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let client = SafetyStubClient()
        let repo = try LiveSocialRepository(
            client: client, storageNamespace: testNamespace(),
            container: container, accountID: "acct-1"
        )
        try await repo.blockUser(userId: "partner-1")
        client.failWith = AppError.offline
        _ = try? await repo.refreshBlockedUsers()
        #expect(
            await repo.isBlocked(userId: "partner-1"),
            "a failed block-list read erased a block the user had made"
        )

        // Again through a fresh repository, so the answer comes from the durable
        // set and not from this instance's own memory of having asked.
        let relaunched = try LiveSocialRepository(
            client: client, storageNamespace: testNamespace(),
            container: container, accountID: "acct-1"
        )
        #expect(
            await relaunched.isBlocked(userId: "partner-1"),
            "an unread server list left the block resting on nothing durable"
        )
    }

    @Test("blocks are per account — account B never inherits account A's")
    func blocksAreAccountScoped() async throws {
        let storeURL = try makeDurableStore()
        let container = try openContainer(at: storeURL)
        let accountA = try LiveSocialRepository(
            client: SafetyStubClient(), storageNamespace: testNamespace(),
            container: container, accountID: "acct-A"
        )
        try await accountA.blockUser(userId: "partner-1")

        let accountB = try LiveSocialRepository(
            client: SafetyStubClient(), storageNamespace: testNamespace(),
            container: try openContainer(at: storeURL), accountID: "acct-B"
        )
        #expect(await accountB.isBlocked(userId: "partner-1") == false)
        #expect(await accountA.isBlocked(userId: "partner-1"))
    }

    @Test("an unblock after a block leaves the person visible")
    func unblockLifts() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try LiveSocialRepository(
            client: SafetyStubClient(), storageNamespace: testNamespace(),
            container: container, accountID: "acct-1"
        )
        try await repo.blockUser(userId: "partner-1")
        try await repo.unblockUser(userId: "partner-1")
        #expect(await repo.isBlocked(userId: "partner-1") == false)
    }

    @Test("repeated blocks of one person mint distinct idempotency keys")
    func repeatedBlockKeysAreDistinct() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try LiveSocialRepository(
            client: SafetyStubClient(), storageNamespace: testNamespace(),
            container: container, accountID: "acct-1"
        )
        try await repo.blockUser(userId: "partner-1")
        try await repo.unblockUser(userId: "partner-1")
        try await repo.blockUser(userId: "partner-1")

        let context = ModelContext(container)
        let ids = try context.fetch(FetchDescriptor<PendingMutation>())
            .filter { $0.kindRaw == MutationKind.safetyBlock.rawValue }
            .map(\.mutationId)
        #expect(ids.count == 3)
        #expect(Set(ids).count == 3, "safety mutations shared an idempotency key")
        #expect(ids.allSatisfy { !$0.isEmpty && $0 != "local" })
    }
}

// MARK: - Surface coverage

@Suite("WP-SAFE-02 surface coverage")
struct SafetySurfaceCoverageTests {

    @Test("the pairs surface exposes both report and block")
    @MainActor
    func pairsSurfaceExposesReportAndBlock() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1")])
        let model = PairsModel(repository: repo)
        await model.load()
        let target = model.pairs[0]

        model.reportTarget = target
        #expect(model.reportTarget?.partnerId == "partner-1")
        model.blockTarget = target
        #expect(model.blockTarget?.partnerId == "partner-1")

        await model.report(partnerId: "partner-1", reason: .harassment, details: "rude")
        let reports = await repo.recordedReports
        #expect(reports.count == 1)
        #expect(reports[0].targetUserId == "partner-1")
        #expect(model.lastReportState == .queued)
        #expect(model.lastReportState != .confirmed)
    }

    @Test("blocking from the pairs list hides the row immediately")
    @MainActor
    func blockFromPairsHidesRowAtOnce() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1"), pair("partner-2")])
        let model = PairsModel(repository: repo)
        await model.load()
        #expect(model.pairs.count == 2)

        await model.block(partnerId: "partner-1")
        #expect(model.pairs.map(\.partnerId) == ["partner-2"])
        #expect(model.hiddenByBlockCount == 1)
        #expect(model.blockTarget == nil)

        // And it stays gone through a re-fetch that still returns them.
        await model.load()
        #expect(model.pairs.map(\.partnerId) == ["partner-2"])
    }

    @Test("an empty pairs list distinguishes 'no partners' from 'all blocked'")
    @MainActor
    func emptyBecauseBlockedIsItsOwnState() async {
        let noPartners = PairsModel(repository: FakeSocialRepository(pairs: []))
        await noPartners.load()
        #expect(noPartners.pairs.isEmpty)
        #expect(noPartners.hiddenByBlockCount == 0)

        let repo = FakeSocialRepository(pairs: [pair("partner-1")])
        try? await repo.blockUser(userId: "partner-1")
        let allBlocked = PairsModel(repository: repo)
        await allBlocked.load()
        #expect(allBlocked.pairs.isEmpty)
        #expect(allBlocked.hiddenByBlockCount == 1)
    }

    @Test("a failed block leaves nothing hidden and says so")
    @MainActor
    func failedBlockHidesNothing() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1")], error: .offline)
        let model = PairsModel(repository: repo)
        model.blockTarget = pair("partner-1")
        await model.block(partnerId: "partner-1")
        #expect(model.safetyError != nil, "a block that failed reported no error")
        #expect(model.blockedUserIds.isEmpty, "a block that was never recorded still hid someone")
        #expect(model.hiddenByBlockCount == 0)
        #expect(
            model.blockTarget?.partnerId == "partner-1",
            "the confirmation sheet closed on a block that did not happen"
        )
    }

    @Test("a failed report keeps the sheet open with an error, not a success")
    @MainActor
    func failedReportIsHonest() async {
        let repo = FakeSocialRepository(error: .offline)
        let model = PublicProfileModel(userId: "partner-1", repository: repo)
        model.showReportSheet = true
        await model.submitReport(reason: .spam, details: "")
        #expect(model.safetyError != nil)
        #expect(model.showReportSheet, "the report sheet closed on a report that was not filed")
        #expect(model.reportState == .unknown)
        #expect(model.reportState != .confirmed)
    }

    @Test("a public-profile report reports queued, not received")
    @MainActor
    func publicProfileReportIsQueued() async {
        let repo = FakeSocialRepository()
        let model = PublicProfileModel(userId: "partner-1", repository: repo)
        await model.submitReport(reason: .harassment, details: "details")
        #expect(model.showReportSheet == false)
        #expect(model.reportState == .queued)
        #expect(model.reportState != .confirmed)

        await repo.setSimulatedServerAnswer(.confirmed)
        await model.refreshReportState()
        #expect(model.reportState == .confirmed)
    }

    @Test("repeated taps file one report, not several")
    @MainActor
    func repeatedReportTapsFileOne() async {
        let repo = FakeSocialRepository()
        let model = PublicProfileModel(userId: "partner-1", repository: repo)
        async let first: Void = model.submitReport(reason: .spam, details: "")
        async let second: Void = model.submitReport(reason: .spam, details: "")
        _ = await (first, second)
        let reports = await repo.recordedReports
        #expect(reports.count == 1, "a double tap filed \(reports.count) reports")
    }
}

// MARK: - Payload pinning

@Suite("WP-SAFE-02 payload pinning")
struct SafetyJournalPayloadPinTests {

    @Test("the journaled block payload is the shape the dispatcher decodes")
    func blockPayloadPinned() throws {
        let encoded = try JSONEncoder().encode(
            SafetyBlockJournalPayload(userId: "u-1", blocked: true)
        )
        let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        #expect(object?["userId"] as? String == "u-1")
        #expect(object?["blocked"] as? Bool == true)
        #expect(object?.count == 2)
    }

    @Test("the journaled report payload is the shape the dispatcher decodes")
    func reportPayloadPinned() throws {
        let encoded = try JSONEncoder().encode(
            SafetyReportJournalPayload(
                reportKey: "report.a.1", targetUserId: "u-1", contentId: nil,
                contentType: "reading_pair", reason: "harassment", details: "why"
            )
        )
        let object = try JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        #expect(object?["reportKey"] as? String == "report.a.1")
        #expect(object?["targetUserId"] as? String == "u-1")
        #expect(object?["contentType"] as? String == "reading_pair")
        #expect(object?["reason"] as? String == "harassment")
        #expect(object?["details"] as? String == "why")
    }
}
