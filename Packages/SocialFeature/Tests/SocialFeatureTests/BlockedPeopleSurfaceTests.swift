import Testing
import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
@testable import SocialFeature

// MARK: - WP-SAFE-02 round 4 — blocking must not be one-way
//
// This package made blocking reachable for the first time (swipe action, context
// menu, accessibility action, partner-detail toolbar) and, in doing so, made it
// irreversible: the app's only Unblock control sits on a partner's detail screen,
// and that screen is reached through the pairs list — which correctly filters the
// blocked person out. Block someone by mis-tapping a swipe action and there was
// no screen left anywhere that could undo it.
//
// These prove the way back: a block made on the pairs surface is visible in the
// blocked list, can be undone there, the person returns to the pairs list once
// the unblock settles, and the unblock is durable across a relaunch. Plus the
// honesty the surface owes: a block the SERVER refused is still listed and still
// in force, and an unblock the server has not answered says so instead of
// quietly vanishing.

// MARK: - Fixtures

/// Serves a pairs list and a block list, so a real ``PairsModel`` and a real
/// ``BlockedPeopleModel`` can be driven over one durable store.
private final class RosterStubClient: APIClientProtocol, @unchecked Sendable {
    var failWith: (any Error)?
    var pairIds: [String] = []
    var blockedIds: [String] = []

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        if let failWith { throw failWith }
        let json: String
        switch (endpoint.path, endpoint.method) {
        case ("/book/me/pairs", .get):
            json = "{\"pairs\":[\(pairIds.map(Self.pairJSON).joined(separator: ","))]}"
        case ("/book/me/blocks", .get):
            let entries = blockedIds.map { "{\"userId\":\"\($0)\"}" }.joined(separator: ",")
            json = "{\"blockedUsers\":[\(entries)]}"
        default:
            json = "{}"
        }
        do {
            return try JSONCoding.decoder.decode(T.self, from: Data(json.utf8))
        } catch {
            throw AppError.decoding(error)
        }
    }

    private static func pairJSON(_ id: String) -> String {
        """
        {"partnerId":"\(id)","partnerDisplayName":"Partner \(id)","partnerAvatarUrl":null,\
        "partnerAvatarEmoji":null,"partnerTier":"reader","partnerCurrentStreak":3,\
        "partnerBooksFinished":1,"status":"active","pairedAt":null}
        """
    }
}

private func rosterNamespace() -> String {
    let digest = UUID().uuidString.lowercased().filter { $0.isHexDigit }
    let padded = (digest + String(repeating: "b", count: 64)).prefix(64)
    return "account-v1-\(padded)"
}

/// On disk, so "relaunch" is a genuinely fresh container over the same file.
private func makeRosterStore() throws -> URL {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "cf-safe-02-roster-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appending(path: "store.sqlite")
}

private func openRosterContainer(at url: URL) throws -> ModelContainer {
    let schema = Schema(PersistenceSchemaV8.models)
    return try ModelStoreOpener.open(
        for: schema,
        configurations: ModelConfiguration(schema: schema, url: url)
    )
}

private func rosterRepository(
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

/// What the dispatcher does when the server ACCEPTS a row: the row is deleted
/// and the verdict recorded in the same save. Reproduced here because
/// SocialFeature does not depend on SyncEngine; the SyncEngine suite pins that
/// this is what the engine actually writes.
private func drainApplied(
    container: ModelContainer,
    accountID: String,
    subject: String
) throws {
    let context = ModelContext(container)
    let kindRaw = MutationKind.safetyBlock.rawValue
    let rows = try context.fetch(FetchDescriptor<PendingMutation>())
        .filter { $0.userId == accountID && $0.kindRaw == kindRaw }
    for row in rows {
        MutationOutcomeLedger.stage(
            .applied,
            mutationId: row.mutationId,
            for: MutationOutcomeSubject(
                userId: accountID, kind: .safetyBlock, subjectId: subject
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
    accountID: String,
    subject: String
) throws {
    let context = ModelContext(container)
    let kindRaw = MutationKind.safetyBlock.rawValue
    let rows = try context.fetch(FetchDescriptor<PendingMutation>())
        .filter { $0.userId == accountID && $0.kindRaw == kindRaw }
    for row in rows {
        row.statusRaw = MutationStatus.quarantined.rawValue
        row.attemptCount = 8
        row.lastError = "terminal"
        MutationOutcomeLedger.stage(
            .quarantined,
            mutationId: row.mutationId,
            for: MutationOutcomeSubject(
                userId: accountID, kind: .safetyBlock, subjectId: subject
            ),
            in: context
        )
    }
    try context.save()
}

private func blockRows(_ container: ModelContainer) throws -> [PendingMutation] {
    let kindRaw = MutationKind.safetyBlock.rawValue
    return try ModelContext(container)
        .fetch(FetchDescriptor<PendingMutation>())
        .filter { $0.kindRaw == kindRaw }
}

// MARK: - The round trip

@Suite("WP-SAFE-02 a block can be undone")
@MainActor
struct BlockedPeopleRoundTripTests {

    /// The finding, end to end: block from the pairs surface (which hides them
    /// everywhere), then find them and undo it on the new surface, and watch
    /// them come back once the server settles the unblock.
    @Test("a block made on the pairs surface is listed, undoable, and the person returns")
    func blockFromPairsIsUndoableAndReversible() async throws {
        let storeURL = try makeRosterStore()
        let namespace = rosterNamespace()
        let client = RosterStubClient()
        client.pairIds = ["partner-1", "partner-2"]
        let container = try openRosterContainer(at: storeURL)
        let repo = try rosterRepository(client: client, container: container, namespace: namespace)

        let pairs = PairsModel(repository: repo)
        await pairs.load()
        #expect(pairs.pairs.count == 2)

        // Blocked exactly as the swipe action does it.
        #expect(await pairs.block(partnerId: "partner-1", displayName: "Ada Partner"))
        #expect(!pairs.pairs.contains { $0.partnerId == "partner-1" })

        // Visible on the new surface, by name.
        let blocked = BlockedPeopleModel(repository: repo)
        await blocked.load()
        let person = try #require(blocked.people.first { $0.userId == "partner-1" })
        #expect(person.name == "Ada Partner", "the blocked list cannot name who it is hiding")
        #expect(person.isBlocked)
        #expect(person.offersUnblock)
        #expect(!blocked.showsEmptyState)

        // Undone there.
        #expect(await blocked.unblock(person))
        #expect(await repo.isBlocked(userId: "partner-1") == false)
        let payloads = try blockRows(container).map {
            try $0.decodePayload(as: SafetyBlockJournalPayload.self)
        }
        #expect(
            payloads.contains(SafetyBlockJournalPayload(userId: "partner-1", blocked: false)),
            "the unblock was not written into the durable journal at all"
        )

        // The server settles it; the person comes back to the pairs list.
        try drainApplied(container: container, accountID: "acct-1", subject: "unblock:partner-1")
        client.blockedIds = []
        await pairs.load()
        #expect(
            pairs.pairs.contains { $0.partnerId == "partner-1" },
            "the unblock settled and the partner never came back"
        )
        await blocked.load()
        #expect(blocked.people.isEmpty)
        #expect(blocked.showsEmptyState, "nobody is blocked and the screen does not say so")
    }

    /// An unblock is durable user work like the block it lifts: it goes into the
    /// same journal, in the same per-person causal stream, and is still owed
    /// after a kill. Held only in memory it would be lost, and the person the
    /// user let back in would silently be blocked again at the next launch.
    @Test("an unblock survives a relaunch with no network")
    func unblockSurvivesRelaunch() async throws {
        let storeURL = try makeRosterStore()
        let namespace = rosterNamespace()
        let client = RosterStubClient()
        let firstContainer = try openRosterContainer(at: storeURL)
        let first = try rosterRepository(
            client: client, container: firstContainer, namespace: namespace
        )

        await first.rememberBlockedPerson(userId: "partner-1", displayName: "Ada Partner")
        try await first.blockUser(userId: "partner-1")
        try drainApplied(
            container: firstContainer, accountID: "acct-1", subject: "block:partner-1"
        )
        client.blockedIds = ["partner-1"]
        _ = try await first.refreshBlockedUsers()

        // Unblocked, and then the process dies before any drain runs.
        let blocked = BlockedPeopleModel(repository: first)
        await blocked.load()
        let listed = try #require(blocked.people.first)
        #expect(await blocked.unblock(listed))

        let secondContainer = try openRosterContainer(at: storeURL)
        let offline = RosterStubClient()
        offline.failWith = AppError.offline
        let second = try rosterRepository(
            client: offline, container: secondContainer, namespace: namespace
        )
        let afterRelaunch = BlockedPeopleModel(repository: second)
        await afterRelaunch.load()

        #expect(
            await second.isBlocked(userId: "partner-1") == false,
            "the unblock died at the relaunch and the person was blocked again"
        )
        let person = try #require(afterRelaunch.people.first { $0.userId == "partner-1" })
        #expect(!person.isBlocked)
        #expect(
            person.delivery == .queued,
            "an unblock the server has not answered must not read as settled"
        )
        #expect(person.name == "Ada Partner", "the relaunch forgot who this row is about")
        #expect(afterRelaunch.isServerUnreachable)
        #expect(try blockRows(secondContainer).contains { $0.status != .quarantined })
    }
}

// MARK: - Honesty about the server

@Suite("WP-SAFE-02 the blocked list is honest about the server")
@MainActor
struct BlockedPeopleHonestyTests {

    /// A block the server REFUSED is still a block the user asked for: it holds,
    /// it is listed, and it says what happened rather than claiming success or
    /// dropping the person off the only screen that can undo it.
    @Test("a refused block is still listed, still in force, and offers a retry")
    func refusedBlockIsListedAndRetryable() async throws {
        let storeURL = try makeRosterStore()
        let container = try openRosterContainer(at: storeURL)
        let repo = try rosterRepository(
            client: RosterStubClient(), container: container, namespace: rosterNamespace()
        )

        await repo.rememberBlockedPerson(userId: "partner-1", displayName: "Ada Partner")
        try await repo.blockUser(userId: "partner-1")
        try drainRefused(container: container, accountID: "acct-1", subject: "block:partner-1")

        let blocked = BlockedPeopleModel(repository: repo)
        await blocked.load()
        let person = try #require(blocked.people.first { $0.userId == "partner-1" })
        #expect(person.isBlocked, "a refusal un-hid the person the user blocked")
        #expect(person.delivery == .failed)
        #expect(person.offersRetry)
        #expect(person.statusTitle == "Blocked here only")

        // The retry re-arms the held row rather than re-reading the same verdict.
        await blocked.retry(person)
        let afterRetry = try #require(blocked.people.first { $0.userId == "partner-1" })
        #expect(afterRetry.delivery == .queued, "the retry was a control that does nothing")
        #expect(try blockRows(container).allSatisfy { $0.status == .pending })
        #expect(afterRetry.isBlocked)
    }

    /// A refused UNBLOCK is the mirror trap: the person is visible again here,
    /// so a list of "who is blocked" would drop them — taking the retry with it
    /// and leaving the user believing the server had been told.
    @Test("a refused unblock keeps the person listed, unhidden, with a retry")
    func refusedUnblockStaysListed() async throws {
        let storeURL = try makeRosterStore()
        let container = try openRosterContainer(at: storeURL)
        let client = RosterStubClient()
        let repo = try rosterRepository(
            client: client, container: container, namespace: rosterNamespace()
        )

        await repo.rememberBlockedPerson(userId: "partner-1", displayName: "Ada Partner")
        try await repo.blockUser(userId: "partner-1")
        try drainApplied(container: container, accountID: "acct-1", subject: "block:partner-1")
        client.blockedIds = ["partner-1"]
        _ = try await repo.refreshBlockedUsers()

        try await repo.unblockUser(userId: "partner-1")
        try drainRefused(container: container, accountID: "acct-1", subject: "unblock:partner-1")

        let blocked = BlockedPeopleModel(repository: repo)
        await blocked.load()
        let person = try #require(blocked.people.first { $0.userId == "partner-1" })
        #expect(!person.isBlocked)
        #expect(person.delivery == .failed)
        #expect(person.offersRetry)
        #expect(!person.offersUnblock, "offering to unblock somebody already unblocked here")
        #expect(person.statusTitle == "Unblock not sent")
    }

    /// Blocking somebody again after unblocking them is what this surface makes
    /// easy, and it is where a settled answer goes stale: the server's applied
    /// UNBLOCK is still on record when the new block is queued. Reading that
    /// record instead of the work that is owed would tell the user the server
    /// enforces a block it has never heard of.
    @Test("a re-block reports the work that is owed, not last week's settled answer")
    func reblockDoesNotInheritTheOldAnswer() async throws {
        let storeURL = try makeRosterStore()
        let container = try openRosterContainer(at: storeURL)
        let client = RosterStubClient()
        let repo = try rosterRepository(
            client: client, container: container, namespace: rosterNamespace()
        )

        await repo.rememberBlockedPerson(userId: "partner-1", displayName: "Ada Partner")
        try await repo.blockUser(userId: "partner-1")
        try drainApplied(container: container, accountID: "acct-1", subject: "block:partner-1")
        client.blockedIds = ["partner-1"]
        _ = try await repo.refreshBlockedUsers()

        try await repo.unblockUser(userId: "partner-1")
        try drainApplied(container: container, accountID: "acct-1", subject: "unblock:partner-1")

        // Blocked again, and nothing has been sent yet.
        try await repo.blockUser(userId: "partner-1")

        let person = try #require(await repo.blockedPeople().first { $0.userId == "partner-1" })
        #expect(person.isBlocked)
        #expect(
            person.delivery == .queued,
            "the old applied unblock answered for a block the server has never seen"
        )
        #expect(person.statusTitle == "Blocked on this device")
        #expect(!person.statusDetail.contains("can't pair with you"))
    }

    /// Somebody blocked on ANOTHER device arrives with no local label. They are
    /// listed anyway — an id we cannot name is still a person the user must be
    /// able to unblock — and the row says what it honestly knows.
    @Test("a block from another device is listed without a name and can still be lifted")
    func blockFromAnotherDeviceIsListedAndUnblockable() async throws {
        let storeURL = try makeRosterStore()
        let container = try openRosterContainer(at: storeURL)
        let client = RosterStubClient()
        client.blockedIds = ["partner-9"]
        let repo = try rosterRepository(
            client: client, container: container, namespace: rosterNamespace()
        )

        let blocked = BlockedPeopleModel(repository: repo)
        await blocked.load()
        let person = try #require(blocked.people.first { $0.userId == "partner-9" })
        #expect(person.name == nil)
        #expect(person.title == "Someone you blocked")
        #expect(person.isBlocked)
        #expect(person.delivery == .confirmed, "the server's own list says it holds this block")
        #expect(person.offersUnblock)

        #expect(await blocked.unblock(person))
        #expect(await repo.isBlocked(userId: "partner-9") == false)
    }

    /// The empty state is a claim about the user's own safety settings, so it
    /// must never be shown while the list is still being read.
    @Test("the empty state is only reachable once the list has actually loaded")
    func emptyStateNeverPrecedesLoading() async throws {
        let storeURL = try makeRosterStore()
        let container = try openRosterContainer(at: storeURL)
        let repo = try rosterRepository(
            client: RosterStubClient(), container: container, namespace: rosterNamespace()
        )
        let blocked = BlockedPeopleModel(repository: repo)

        #expect(blocked.phase == .idle)
        #expect(!blocked.showsEmptyState, "\"you haven't blocked anyone\" before anything was read")

        await blocked.load()
        #expect(blocked.phase == .loaded)
        #expect(blocked.showsEmptyState)
    }
}

// MARK: - The durable label

@Suite("WP-SAFE-02 the blocked-person label")
@MainActor
struct BlockedPersonLabelTests {

    /// The label is account-scoped by the same rule as the block list, so a
    /// consented erasure takes it and the device's next user never sees who the
    /// last one blocked.
    @Test("the label store is account-scoped and erased with the account")
    func labelIsErasedWithTheAccount() async throws {
        let storeURL = try makeRosterStore()
        let container = try openRosterContainer(at: storeURL)
        let repo = try rosterRepository(
            client: RosterStubClient(), container: container, namespace: rosterNamespace()
        )
        await repo.rememberBlockedPerson(userId: "partner-1", displayName: "Ada Partner")

        let journal = SafetyJournal(container: container, accountID: "acct-1")
        #expect(journal.blockedPeopleKey == "account.acct-1.social.safety.blocked-people")
        #expect(journal.blockedPersonLabels()["partner-1"]?.name == "Ada Partner")

        let context = ModelContext(container)
        try UserDataWipe.wipe(userId: "acct-1", context: context)
        #expect(
            journal.blockedPersonLabels().isEmpty,
            "erasure left behind the names of the people this account blocked"
        )
    }

    /// Blank names are not names. A row titled with whitespace would read as an
    /// empty entry in a list about somebody's safety.
    @Test("a blank display name is stored as no name at all")
    func blankNameIsNotAName() async throws {
        let storeURL = try makeRosterStore()
        let container = try openRosterContainer(at: storeURL)
        let repo = try rosterRepository(
            client: RosterStubClient(), container: container, namespace: rosterNamespace()
        )
        await repo.rememberBlockedPerson(userId: "partner-1", displayName: "   ")
        try await repo.blockUser(userId: "partner-1")

        let person = try #require(await repo.blockedPeople().first)
        #expect(person.name == nil)
        #expect(person.title == "Someone you blocked")
    }
}

// MARK: - What the surfaces say

@Suite("WP-SAFE-02 blocked-list copy")
struct BlockedPeopleCopyTests {

    /// Every state gets its own sentence, and none of the "blocked" ones can be
    /// read as "the server has it" unless the server said so.
    @Test("each state says something different, and only confirmed claims the server")
    func statesAreDistinct() {
        func person(_ isBlocked: Bool, _ delivery: SafetyDeliveryState) -> BlockedPerson {
            BlockedPerson(
                userId: "u", displayName: "Ada", blockedAt: nil,
                isBlocked: isBlocked, delivery: delivery
            )
        }
        let states: [BlockedPerson] = [
            person(true, .confirmed), person(true, .queued),
            person(true, .failed), person(true, .unknown),
            person(false, .queued), person(false, .failed),
        ]
        #expect(Set(states.map(\.statusDetail)).count == 5, "two states share one sentence")
        #expect(states.allSatisfy { $0.accessibilityDescription.contains("Ada") })
        #expect(person(true, .queued).statusDetail.contains("We'll tell the server"))
        #expect(!person(true, .queued).statusDetail.contains("can't pair with you"))
        #expect(person(true, .failed).offersRetry)
        #expect(!person(true, .confirmed).offersRetry)
        #expect(!person(false, .queued).offersUnblock)
    }

    /// The pairs empty state used to send the user to "their profile" — a screen
    /// reached only through the list the block had just removed them from.
    @Test("the pairs empty state names a screen the user can actually reach")
    func pairsEmptyStateNamesAReachableScreen() {
        for count in [1, 3] {
            let message = PairsView.hiddenByBlockMessage(count: count)
            #expect(message.contains("Blocked People"))
            #expect(
                !message.lowercased().contains("their profile"),
                "the empty state still points at the screen the block made unreachable"
            )
        }
        #expect(PairsView.hiddenByBlockMessage(count: 3).contains("3 partners"))
    }
}
