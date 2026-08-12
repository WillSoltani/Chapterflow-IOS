import Testing
import Foundation
import CoreKit
import Models
import Networking
import Persistence
import SwiftData
@testable import SocialFeature

// MARK: - Fixtures

private final class EntryPointStubClient: APIClientProtocol, @unchecked Sendable {
    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        do {
            return try JSONCoding.decoder.decode(T.self, from: Data("{}".utf8))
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

private func makeDurableStore() throws -> URL {
    let directory = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "cf-safe-02-entry-\(UUID().uuidString)", directoryHint: .isDirectory)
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
    client: any APIClientProtocol = EntryPointStubClient(),
    container: ModelContainer,
    namespace: String,
    account: String = "acct-1"
) throws -> LiveSocialRepository {
    try LiveSocialRepository(
        client: client, storageNamespace: namespace,
        container: container, accountID: account
    )
}

/// What the dispatcher does when the server ACCEPTS a row: the row goes and the
/// verdict is recorded in the same save.
private func drainApplied(
    container: ModelContainer,
    accountID: String,
    kind: MutationKind,
    subject: String
) throws {
    let context = ModelContext(container)
    let kindRaw = kind.rawValue
    for row in try context.fetch(FetchDescriptor<PendingMutation>())
    where row.userId == accountID && row.kindRaw == kindRaw {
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

/// What it does when the server REFUSES one: held in quarantine, refusal recorded.
private func drainRefused(
    container: ModelContainer,
    accountID: String,
    kind: MutationKind,
    subject: String
) throws {
    let context = ModelContext(container)
    let kindRaw = kind.rawValue
    for row in try context.fetch(FetchDescriptor<PendingMutation>())
    where row.userId == accountID && row.kindRaw == kindRaw {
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

/// The partner id ``FakeSocialRepository`` mints for an accepted code.
private func acceptedPartnerId(for code: String) -> String { "accepted-\(code)" }

// MARK: - The other way onto the pairs surface

/// `load()` filters a fetched list. Accepting an invite APPENDS to the same list
/// and never touched that filter, so a blocked person who sent an invite code or
/// an invite deep link walked straight back onto Reading Partners — name, avatar,
/// streak and, being `.active`, a live Send-a-Nudge on their row's detail — until
/// the next `load()`. That is the exact guarantee this package's red proof was
/// built around, lost on a sibling entry point.
@Suite("WP-SAFE-02 an invite is not a way around a block")
struct BlockedInviteEntryPointTests {

    @Test("accepting an invite from a blocked person does not put them on the list")
    @MainActor
    func acceptingABlockedInviteIsRefused() async throws {
        let code = "BLOCKED-1"
        let blocked = acceptedPartnerId(for: code)
        let repo = FakeSocialRepository(pairs: [pair("partner-2")])
        try await repo.blockUser(userId: blocked)
        let model = PairsModel(repository: repo)
        await model.load()

        await #expect(throws: AppError.self) {
            _ = try await model.acceptInvite(code: code)
        }
        #expect(
            !model.pairs.contains { $0.partnerId == blocked },
            "a blocked person came back onto the pairs surface through an invite"
        )
        #expect(model.pairs.map(\.partnerId) == ["partner-2"])
        #expect(
            model.hiddenByBlockCount == 1,
            "the list is empty of them for a reason the empty state has to be able to say"
        )
    }

    /// The deep-link path: `PairsView` presents `AcceptInviteView` with a
    /// pre-filled code, and a brand-new model can be asked to accept before any
    /// `load()` has populated its blocked set. The durable set has to be re-read
    /// at the append site, not trusted from a load that never happened.
    @Test("an invite accepted before the list has ever loaded is still refused")
    @MainActor
    func blockedInviteRefusedWithoutAPriorLoad() async throws {
        let code = "DEEPLINK-1"
        let blocked = acceptedPartnerId(for: code)
        let repo = FakeSocialRepository(pairs: [])
        try await repo.blockUser(userId: blocked)
        let model = PairsModel(repository: repo)
        #expect(model.blockedUserIds.isEmpty)

        await #expect(throws: AppError.self) {
            _ = try await model.acceptInvite(code: code)
        }
        #expect(
            model.pairs.isEmpty,
            "a deep-linked invite from a blocked person bypassed the filter entirely"
        )
    }

    @Test("the refusal says why, so the pairing is not silently invisible")
    @MainActor
    func refusalExplainsItself() async throws {
        let code = "BLOCKED-2"
        let repo = FakeSocialRepository(pairs: [])
        try await repo.blockUser(userId: acceptedPartnerId(for: code))
        let model = PairsModel(repository: repo)
        await model.load()

        do {
            _ = try await model.acceptInvite(code: code)
            Issue.record("accepting an invite from a blocked person was allowed")
        } catch let error as AppError {
            #expect(error.code == "invalid_input")
            let message = error.errorDescription ?? ""
            #expect(message.lowercased().contains("blocked"))
            #expect(message.lowercased().contains("unblock"))
        }
    }

    @Test("an invite from anybody else is still accepted")
    @MainActor
    func unblockedInviteStillWorks() async throws {
        let repo = FakeSocialRepository(pairs: [])
        try await repo.blockUser(userId: "someone-else")
        let model = PairsModel(repository: repo)
        await model.load()

        let accepted = try await model.acceptInvite(code: "GOOD-1")
        #expect(accepted.partnerId == acceptedPartnerId(for: "GOOD-1"))
        #expect(model.pairs.map(\.partnerId) == [acceptedPartnerId(for: "GOOD-1")])
        #expect(model.hiddenByBlockCount == 0)
    }
}

// MARK: - The account-wide report banner has a way off the screen

/// The pairs-list banner is sourced from the account-wide report pointer, which
/// nothing ever consumed, and from a `.safetyReport` ledger record that nothing
/// ever pruned. After a user's first ever report the top of Reading Partners
/// carried a banner about it for the life of the account, with no dismiss, and
/// possibly about somebody who is not a partner at all.
@Suite("WP-SAFE-02 a settled report is retirable")
struct ReportBannerRetirementTests {

    @Test("dismissing the account-wide banner takes it off the screen")
    @MainActor
    func dismissClearsTheBanner() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1")])
        let model = PairsModel(repository: repo)
        await model.load()
        await model.report(partnerId: "partner-1", reason: .spam, details: "")
        #expect(PairsView.showsReportBanner(model.lastReportState))

        #expect(await model.dismissLastReport())
        #expect(
            !PairsView.showsReportBanner(model.lastReportState),
            "the report banner had no way off the pairs list"
        )
    }

    @Test("a screen opened after a dismissal does not bring the banner back")
    @MainActor
    func dismissSurvivesTheScreen() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1")])
        let first = PairsModel(repository: repo)
        await first.load()
        await first.report(partnerId: "partner-1", reason: .spam, details: "")
        _ = await first.dismissLastReport()

        let second = PairsModel(repository: repo)
        await second.load()
        #expect(
            !PairsView.showsReportBanner(second.lastReportState),
            "the dismissal lived only in one screen, so the banner was back on the next"
        )
    }

    @Test("a report filed after a dismissal brings the banner back")
    @MainActor
    func aNewReportIsNotSwallowedByAnOldDismissal() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1"), pair("partner-2")])
        let model = PairsModel(repository: repo)
        await model.load()
        await model.report(partnerId: "partner-1", reason: .spam, details: "")
        _ = await model.dismissLastReport()

        await model.report(partnerId: "partner-2", reason: .harassment, details: "")
        #expect(
            PairsView.showsReportBanner(model.lastReportState),
            "a dismissal silenced a report the user filed afterwards"
        )
    }

    @Test("nothing is dismissed when no report was ever filed")
    @MainActor
    func nothingToDismiss() async {
        let repo = FakeSocialRepository(pairs: [pair("partner-1")])
        let model = PairsModel(repository: repo)
        await model.load()
        #expect(await model.dismissLastReport() == false)
        #expect(!PairsView.showsReportBanner(model.lastReportState))
    }

    // MARK: Durable retirement

    @Test("a dismissed banner stays gone across a relaunch")
    func retirementIsDurable() async throws {
        let storeURL = try makeDurableStore()
        let namespace = testNamespace()
        let container = try openContainer(at: storeURL)
        let repo = try repository(container: container, namespace: namespace)
        let key = try await repo.submitReport(
            targetUserId: "partner-1", contentId: nil, contentType: "reading_pair",
            reason: .spam, details: nil
        )
        try drainApplied(
            container: container, accountID: "acct-1", kind: .safetyReport, subject: key
        )
        #expect(await repo.reportDeliveryState(reportKey: key) == .confirmed)

        #expect(await repo.retireLatestReport(reportKey: key))

        let relaunched = try repository(
            container: try openContainer(at: storeURL), namespace: namespace
        )
        #expect(
            await relaunched.latestReportKey(targetUserId: nil) == nil,
            "the account-wide pointer outlived its own retirement"
        )
    }

    /// Nothing about an applied report is owed, so its ledger row and the
    /// per-person pointers that led back to it go with it. Without that, one row
    /// accumulates per report for the life of the account.
    @Test("retiring an applied report consumes its record and its pointers")
    func retiringAnAppliedReportPrunesEverything() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try repository(container: container, namespace: testNamespace())
        let key = try await repo.submitReport(
            targetUserId: "partner-1", contentId: nil, contentType: nil,
            reason: .spam, details: nil
        )
        try drainApplied(
            container: container, accountID: "acct-1", kind: .safetyReport, subject: key
        )
        #expect(await repo.latestReportKey(targetUserId: "partner-1") == key)

        #expect(await repo.retireLatestReport(reportKey: key))

        #expect(await repo.latestReportKey(targetUserId: nil) == nil)
        #expect(
            await repo.latestReportKey(targetUserId: "partner-1") == nil,
            "a pointer was left addressing a report nothing knows anything about"
        )
        #expect(
            MutationOutcomeLedger.records(
                userId: "acct-1", kind: .safetyReport, in: ModelContext(container)
            ).isEmpty,
            "the ledger row for a fully settled report was never pruned"
        )
    }

    /// A refused report is a different matter: its work is still owed and the
    /// reported person's own screen must go on saying so, with its retry intact.
    @Test("retiring a refused report leaves that person's own banner and retry alone")
    func retiringARefusedReportKeepsThePerTargetTruth() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try repository(container: container, namespace: testNamespace())
        let key = try await repo.submitReport(
            targetUserId: "partner-1", contentId: nil, contentType: nil,
            reason: .harassment, details: nil
        )
        try drainRefused(
            container: container, accountID: "acct-1", kind: .safetyReport, subject: key
        )
        #expect(await repo.reportDeliveryState(reportKey: key) == .failed)

        #expect(await repo.retireLatestReport(reportKey: key))

        #expect(await repo.latestReportKey(targetUserId: nil) == nil)
        #expect(
            await repo.latestReportKey(targetUserId: "partner-1") == key,
            "dismissing the account-wide banner also silenced the reported person's screen"
        )
        #expect(
            await repo.reportDeliveryState(reportKey: key) == .failed,
            "a refusal was erased by a dismissal, so the user would never learn of it"
        )
        #expect(
            await repo.retryReport(reportKey: key),
            "the refused row could no longer be retried after the banner was dismissed"
        )
    }

    /// A dismissal names the report it dismissed. A newer one is a different
    /// fact, and a stale dismissal must not swallow it.
    @Test("retiring a superseded report changes nothing and says so")
    func staleRetirementIsRefused() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let repo = try repository(container: container, namespace: testNamespace())
        let first = try await repo.submitReport(
            targetUserId: "partner-1", contentId: nil, contentType: nil,
            reason: .spam, details: nil
        )
        let second = try await repo.submitReport(
            targetUserId: "partner-2", contentId: nil, contentType: nil,
            reason: .harassment, details: nil
        )
        #expect(first != second)

        #expect(await repo.retireLatestReport(reportKey: first) == false)
        #expect(
            await repo.latestReportKey(targetUserId: nil) == second,
            "a dismissal of an older report threw away the newest one"
        )
    }
}

// MARK: - The durable write and the permit that is supposed to hold it

/// ``SessionWorkPermit`` promises that once `quiesce()`/`invalidate()` returns,
/// no prior-generation local commit is still running or can begin — and it can
/// only promise that about work `commit` is actually holding. Both safety
/// writers took a ticket, performed the DURABLE write outside the permit, and
/// put only in-memory bookkeeping inside it, which inverts the guarantee: the
/// row lands, the commit then throws, `blockUser` throws, the sheet says "Block
/// not applied" — and the row drains at the next sign-in anyway. On the
/// consented-erasure path it lands after ``UserDataWipe`` has removed this
/// account's rows and survives an erasure the user asked for; for a report the
/// user is told it was not sent, files it again, and two reports are queued for
/// one complaint.
///
/// The house pattern is `LiveReaderRepository`, which enqueues its cursor
/// mutation inside `commit`, and this file's own `underPermit` helper, which
/// already wrapped re-arming for exactly this reason.
@Suite("WP-SAFE-02 durable safety writes are held by the permit")
struct SafetyWorkPermitBoundaryTests {

    /// There is no suspension point between `begin()` and the enqueue, so the
    /// interleaving that breaks it comes from another thread and cannot be
    /// scheduled deterministically from a test. The boundary itself can be:
    /// every durable enqueue has to be lexically inside a `workPermit.commit`
    /// block. Reverting either call site to the outside fails this.
    @Test("every durable safety enqueue happens inside workPermit.commit")
    func enqueuesAreInsideTheCommit() throws {
        let source = try socialRepositorySource()
        for site in ["try journal.enqueueBlock(", "try journal.enqueueReport("] {
            var searchRange = source.startIndex..<source.endIndex
            var occurrences = 0
            while let found = source.range(of: site, range: searchRange) {
                occurrences += 1
                // The last permit boundary before this write has to be the OPEN
                // of a commit, not the taking of a ticket: a `begin()` in
                // between means the write sits in the gap the permit does not
                // hold.
                let preamble = source[source.startIndex..<found.lowerBound]
                let lastCommit = preamble.range(
                    of: "try workPermit.commit(ticket) {", options: .backwards
                )
                let lastBegin = preamble.range(
                    of: "let ticket = try workPermit.begin()", options: .backwards
                )
                let insideCommit = lastCommit.map { commit in
                    lastBegin.map { commit.lowerBound > $0.lowerBound } ?? true
                } ?? false
                #expect(
                    insideCommit,
                    """
                    \(site) runs with a ticket taken but no commit open — the durable \
                    write is outside the permit that is supposed to hold it, so a \
                    concurrent quiesce lands the row and then fails the call that \
                    made it.
                    """
                )
                searchRange = found.upperBound..<source.endIndex
            }
            #expect(occurrences > 0, "\(site) disappeared; this guard is now vacuous")
        }
    }

    /// The corroborating behaviour, bounded and non-hanging: a permit torn down
    /// under a stream of blocks must never leave a durable row behind a call
    /// that threw. Nothing here waits on a condition — it runs a fixed number of
    /// iterations and asserts.
    @Test("a block that throws never leaves a row, and one that returns always does")
    func aThrownBlockLeavesNothingBehind() async throws {
        let container = try openContainer(at: try makeDurableStore())
        let permit = SessionWorkPermit()
        let repo = try LiveSocialRepository(
            client: EntryPointStubClient(), storageNamespace: testNamespace(),
            workPermit: permit, container: container, accountID: "acct-1"
        )

        var succeeded = 0
        for index in 0..<40 {
            // Deterministic teardown/restore around every other attempt, so both
            // outcomes are exercised without waiting on anything.
            if index.isMultiple(of: 2) { permit.quiesce() } else { permit.resume() }
            do {
                try await repo.blockUser(userId: "partner-\(index)")
                succeeded += 1
            } catch {
                #expect(
                    !journaledBlockTargets(container, accountID: "acct-1")
                        .contains("partner-\(index)"),
                    """
                    blockUser threw — the sheet told the user the block was not \
                    applied — and a durable row for it exists anyway.
                    """
                )
            }
        }
        permit.resume()
        let targets = journaledBlockTargets(container, accountID: "acct-1")
        #expect(succeeded > 0, "no attempt was allowed through; the gate proves nothing")
        #expect(
            targets.count == succeeded,
            "the number of durable rows disagrees with the number of blocks that succeeded"
        )
    }
}

/// The block targets actually written to the shared journal.
private func journaledBlockTargets(
    _ container: ModelContainer,
    accountID: String
) -> Set<String> {
    let kindRaw = MutationKind.safetyBlock.rawValue
    let rows = (try? ModelContext(container).fetch(FetchDescriptor<PendingMutation>())) ?? []
    return Set(
        rows
            .filter { $0.userId == accountID && $0.kindRaw == kindRaw }
            .compactMap { row -> String? in
                guard let data = row.payloadJSON.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { return nil }
                return object["userId"] as? String
            }
    )
}

/// Reads the repository's own source, relative to this test file, so the
/// boundary assertion is deterministic and fixture-free.
private func socialRepositorySource(file: StaticString = #filePath) throws -> String {
    let sourceURL = URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent() // SocialFeatureTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // SocialFeature (package root)
        .appendingPathComponent("Sources/SocialFeature/Repository/LiveSocialRepository.swift")
    return try String(contentsOf: sourceURL, encoding: .utf8)
}
