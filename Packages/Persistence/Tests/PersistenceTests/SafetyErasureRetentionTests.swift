import Foundation
import SwiftData
import Testing
@testable import Persistence

// MARK: - The account-scoped key-value cache, at erasure and at sign-out
//
// ``AccountScopedCache`` is referenced by three production sites and, until this
// file, by no test at all. Two user-visible guarantees rested entirely on the
// presence of a line each, and nothing failed if either line went away:
//
//  (a) a consented erasure removes this account's safety rows — the cached block
//      list and the pointers to its own reports. Delete the `accountPrefix`
//      block from ``UserDataWipe/wipe(userId:context:)`` and every feature suite
//      stays green while an erasure the user asked for silently keeps their
//      block list and report pointers on the device.
//
//  (b) SIGN-OUT must NOT remove them. The cached block list is the only thing
//      keeping a blocked person hidden once their block has been applied and its
//      journal row deleted, so a change that added the same delete to
//      ``UserDataWipe/wipeCacheRetainingUnsyncedWrites(userId:context:)`` would
//      un-hide everybody the user blocked, and every lane would still pass.
//
// The two are opposite facts about the same rows, which is exactly why each
// needs its own assertion: a test for one is not evidence for the other.

// One container, created once and reused. Creating several containers over one
// schema in a process re-registers the CoreData entity descriptions and crashes
// on Darwin 25; the whole suite below is `.serialized`, so the shared store is
// never used by two tests at once.
// swiftlint:disable:next force_try
private let sharedSafetyWipeContainer: ModelContainer = try! {
    let schema = Schema(PersistenceSchemaV8.models)
    let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    return try ModelStoreOpener.open(for: schema, configurations: config)
}()

/// The three safety-owned rows, by the exact durable keys production writes.
///
/// Spelled out here rather than derived from the helpers under test, so a rename
/// of a key that orphans live users' data fails this file instead of quietly
/// agreeing with itself.
private enum SafetyKeys {
    static func blockList(_ uid: String) -> String { "account.\(uid).social.safety.block-list" }
    static func latestReport(_ uid: String) -> String {
        "account.\(uid).social.safety.latest-report"
    }
    static func latestReport(_ uid: String, target: String) -> String {
        "account.\(uid).social.safety.latest-report.\(target)"
    }
}

@MainActor
private func freshSafetyContext() throws -> ModelContext {
    let ctx = sharedSafetyWipeContainer.mainContext
    try ctx.delete(model: CachedKeyValue.self)
    try ctx.delete(model: PendingMutation.self)
    try ctx.save()
    return ctx
}

/// Seeds the safety rows for one account, plus one settled outcome record and
/// one unsynced write, so the neighbours each wipe must respect are present too.
@MainActor
private func seedSafetyRows(for uid: String, in context: ModelContext) throws {
    context.insert(CachedKeyValue(key: SafetyKeys.blockList(uid), value: "[\"blocked-1\"]"))
    context.insert(CachedKeyValue(key: SafetyKeys.latestReport(uid), value: "report.i.1"))
    context.insert(
        CachedKeyValue(key: SafetyKeys.latestReport(uid, target: "blocked-1"), value: "report.i.1")
    )
    MutationOutcomeLedger.stage(
        .applied,
        mutationId: "safety-block.\(uid).blocked-1.i.1",
        for: MutationOutcomeSubject(userId: uid, kind: .safetyBlock, subjectId: "block:blocked-1"),
        in: context
    )
    context.insert(PendingMutation(
        mutationId: "safety-report.\(uid).report.i.1",
        userId: uid,
        kindRaw: MutationKind.safetyReport.rawValue,
        payloadJSON: "{}"
    ))
    try context.save()
}

@MainActor
private func keys(in context: ModelContext) throws -> Set<String> {
    Set(try context.fetch(FetchDescriptor<CachedKeyValue>()).map(\.key))
}

/// Resets the store and seeds every named account, without a `ModelContext` ever
/// crossing an isolation boundary.
@MainActor
private func seedAccounts(_ uids: [String]) throws {
    let context = try freshSafetyContext()
    for uid in uids { try seedSafetyRows(for: uid, in: context) }
}

/// Reads the store through a context that did nothing to it, so a wipe performed
/// somewhere else has to have reached the store rather than one context's cache.
@MainActor
private func keysFromAnUninvolvedReader() throws -> Set<String> {
    try keys(in: ModelContext(sharedSafetyWipeContainer))
}

@Suite("Account-scoped safety cache — erasure vs sign-out", .serialized)
struct SafetyCacheWipeTests {

    // MARK: - Erasure

    @Suite("consented erasure", .serialized)
    struct SafetyErasureTests {

        @MainActor
        @Test("erasure removes this account's block list and report pointers")
        func erasureRemovesSafetyRows() throws {
            let context = try freshSafetyContext()
            try seedSafetyRows(for: "user-A", in: context)
            #expect(try keys(in: context).contains(SafetyKeys.blockList("user-A")))

            try UserDataWipe.wipe(userId: "user-A", context: context)

            let remaining = try keys(in: context)
            #expect(
                !remaining.contains(SafetyKeys.blockList("user-A")),
                "erasure kept the user's block list — data they asked to have removed"
            )
            #expect(
                !remaining.contains(SafetyKeys.latestReport("user-A")),
                "erasure kept a pointer to the user's own report"
            )
            #expect(
                !remaining.contains(SafetyKeys.latestReport("user-A", target: "blocked-1")),
                "erasure kept a pointer naming the person the user reported"
            )
            #expect(remaining.isEmpty, "an account-owned row survived the account's erasure")
            #expect(try context.fetchCount(FetchDescriptor<PendingMutation>()) == 0)
        }

        @MainActor
        @Test("erasing one account leaves another account's safety rows untouched")
        func erasureIsAccountScoped() throws {
            let context = try freshSafetyContext()
            try seedSafetyRows(for: "user-A", in: context)
            try seedSafetyRows(for: "user-B", in: context)

            try UserDataWipe.wipe(userId: "user-A", context: context)

            let remaining = try keys(in: context)
            #expect(remaining.contains(SafetyKeys.blockList("user-B")))
            #expect(remaining.contains(SafetyKeys.latestReport("user-B")))
            #expect(
                !remaining.contains(where: { $0.contains("user-A") }),
                "one account's erasure left its rows behind for the device's next user"
            )
            #expect(try context.fetchCount(
                FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.userId == "user-B" })
            ) == 1)
        }

        @Test("the background erasure removes the same safety rows as the main-actor one")
        func backgroundErasureRemovesSafetyRows() async throws {
            try await seedAccounts(["user-A", "user-B"])

            let store = BackgroundStore(modelContainer: sharedSafetyWipeContainer)
            try await store.wipeUserData(userId: "user-A")

            let remaining = try await keysFromAnUninvolvedReader()
            #expect(
                !remaining.contains(SafetyKeys.blockList("user-A")),
                "the background wipe kept the erased account's block list"
            )
            #expect(!remaining.contains(SafetyKeys.latestReport("user-A")))
            #expect(!remaining.contains(SafetyKeys.latestReport("user-A", target: "blocked-1")))
            #expect(
                remaining.contains(SafetyKeys.blockList("user-B")),
                "the background wipe reached across the account boundary"
            )
        }
    }

    // MARK: - Sign-out retention

    @Suite("sign-out retention", .serialized)
    struct SafetySignOutRetentionTests {

        @MainActor
        @Test("sign-out retains the cached block list, so nobody is un-hidden by it")
        func signOutRetainsBlockList() throws {
            let context = try freshSafetyContext()
            try seedSafetyRows(for: "user-A", in: context)

            try UserDataWipe.wipeCacheRetainingUnsyncedWrites(userId: "user-A", context: context)

            #expect(
                try keys(in: context).contains(SafetyKeys.blockList("user-A")),
                """
                sign-out deleted the cached block list. Once a block has been \
                applied its journal row is gone and this list is the only durable \
                record of it, so signing out silently un-hid everybody the user \
                had blocked.
                """
            )
        }

        @MainActor
        @Test("sign-out retains the report pointers and the settled block record")
        func signOutRetainsReportPointersAndOutcomes() throws {
            let context = try freshSafetyContext()
            try seedSafetyRows(for: "user-A", in: context)

            try UserDataWipe.wipeCacheRetainingUnsyncedWrites(userId: "user-A", context: context)

            let remaining = try keys(in: context)
            #expect(
                remaining.contains(SafetyKeys.latestReport("user-A")),
                "sign-out threw away the pointer that makes a report's outcome answerable"
            )
            #expect(remaining.contains(SafetyKeys.latestReport("user-A", target: "blocked-1")))
            #expect(
                MutationOutcomeLedger.appliedSubjects(
                    userId: "user-A", kind: .safetyBlock, in: context
                ) == ["block:blocked-1"],
                "sign-out dropped the server's answer, so the same block would be offered again"
            )
            #expect(try context.fetchCount(FetchDescriptor<PendingMutation>()) == 1)
        }

        @MainActor
        @Test("sign-out and erasure disagree about these rows on purpose")
        func signOutAndErasureDisagree() throws {
            let context = try freshSafetyContext()
            try seedSafetyRows(for: "user-A", in: context)

            try UserDataWipe.wipeCacheRetainingUnsyncedWrites(userId: "user-A", context: context)
            let afterSignOut = try keys(in: context)

            try UserDataWipe.wipe(userId: "user-A", context: context)
            let afterErasure = try keys(in: context)

            #expect(!afterSignOut.isEmpty)
            #expect(afterErasure.isEmpty)
            #expect(
                afterSignOut != afterErasure,
                """
                the two wipes treat the account-scoped safety cache identically — \
                one of them is wrong, and either way a guarantee is gone.
                """
            )
        }
    }
}
