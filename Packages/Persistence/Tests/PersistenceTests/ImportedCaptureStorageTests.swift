import Foundation
import SwiftData
import Testing
@testable import Persistence

// MARK: - ImportedCaptureStorageTests

/// Where the account's capture inbox lives (CL-099).
///
/// The inbox used to be one value in the App Group `UserDefaults` suite, the
/// same suite both extensions and every widget open, holding up to 4 MB of the
/// reader's captured text. It now lives in the account's own SwiftData store
/// (``AccountPersistenceResources``, under Application Support), as one
/// ``CachedKeyValue`` row keyed through ``AccountScopedCache``, which the
/// account erasure already deletes.
///
/// The `legacy` suite in these tests stands in for the App Group suite: it is
/// the account-prefixed ``KeyValueStore`` the inbox used to be written to, and
/// the one its old value is migrated out of.
@Suite("Imported capture storage")
struct ImportedCaptureStorageTests {

    private static let namespacePrefix = "account.ns."
    private static var legacyKey: String { namespacePrefix + ImportedCaptureInbox.storeKey }

    // MARK: - Off the App Group

    @Test("an insert into the account inbox writes nothing to the App Group suite")
    func insertWritesNothingToTheGroupSuite() async throws {
        let fixture = try await StorageFixture.make()
        defer { fixture.tearDown() }
        let inbox = try #require(fixture.inbox())

        #expect(inbox.insert(storageTestCapture("a", text: "a private passage")) == .imported)

        // Nothing under the account's prefix in the shared suite, and not the
        // passage under any key at all.
        #expect(fixture.legacyKeys().isEmpty)
        #expect(fixture.legacySuite.data(forKey: Self.legacyKey) == nil)
        // The account's own row holds it, read back through a fresh inbox.
        #expect(try fixture.accountRowIDs() == ["a"])
        #expect(try #require(fixture.inbox()).all().map(\.id) == ["a"])
    }

    @Test("the account inbox keeps the removal and refusal meanings")
    func accountInboxKeepsItsOutcomes() async throws {
        let fixture = try await StorageFixture.make()
        defer { fixture.tearDown() }
        let inbox = try #require(fixture.inbox())

        #expect(inbox.insert(storageTestCapture("a")) == .imported)
        #expect(inbox.insert(storageTestCapture("a")) == .alreadyImported)
        #expect(inbox.contains(id: "a"))
        #expect(inbox.storedIDs() == ["a"])
        #expect(inbox.remove(id: "missing") == .notHeld)
        #expect(inbox.remove(id: "a") == .removed)
        #expect(inbox.storedIDs() == [])
        // Refused whole, never truncated: one capture larger than the ceiling.
        let huge = storageTestCapture("huge", text: String(repeating: "x", count: ImportedCaptureLimits.maxInboxBytes))
        #expect(inbox.insert(huge) == .failed(.inboxTooLarge))
        #expect(try fixture.accountRowIDs() == [])
        #expect(fixture.legacyKeys().isEmpty)
    }

    @Test("an account id is required, and two accounts never share an inbox row")
    func accountInboxIsKeyedByAccount() async throws {
        let fixture = try await StorageFixture.make()
        defer { fixture.tearDown() }
        #expect(ImportedCaptureInbox(
            accountStore: fixture.resources, accountID: "", legacyStore: fixture.legacyStore
        ) == nil)

        let accountA = try #require(fixture.inbox(accountID: "account-a"))
        let accountB = try #require(fixture.inbox(accountID: "account-b"))
        #expect(accountA.insert(storageTestCapture("a-only")) == .imported)

        #expect(accountB.all().isEmpty)
        #expect(accountB.storedIDs() == [])
        #expect(!accountB.contains(id: "a-only"))
    }

    // MARK: - Migration

    @Test("legacy App Group captures migrate with read-back and no duplicates")
    func legacyCapturesMigrateWithoutDuplicates() async throws {
        let fixture = try await StorageFixture.make()
        defer { fixture.tearDown() }
        // Already in the account's store from an earlier open.
        #expect(try #require(fixture.inbox()).insert(storageTestCapture("shared-id")) == .imported)
        // The legacy value repeats that id, and repeats one of its own.
        try fixture.seedLegacy([storageTestCapture("legacy-1"), storageTestCapture("shared-id"), storageTestCapture("legacy-2"), storageTestCapture("legacy-1")])

        let inbox = try #require(fixture.inbox())

        #expect(inbox.storedIDs() == ["legacy-1", "legacy-2", "shared-id"])
        #expect(inbox.all().count == 3)
        // Read back from the store itself, not from the inbox's answer.
        #expect(try fixture.accountRowIDs()?.sorted() == ["legacy-1", "legacy-2", "shared-id"])
        // Confirmed, so the shared copy is gone.
        #expect(fixture.legacySuite.object(forKey: Self.legacyKey) == nil)

        // A second open is a no-op: still three, still nothing in the suite.
        #expect(try #require(fixture.inbox()).all().count == 3)
        #expect(fixture.legacyKeys().isEmpty)
    }

    @Test("the legacy value is removed only after every capture is in the account store")
    func legacyRemovalFollowsConfirmation() async throws {
        let root = storageTestRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = try await DefaultAccountPersistenceLoader(accountsRoot: root)
            .load(storageNamespace: "capture-storage-order")
        let rowKey = AccountScopedCache.key(userId: "account-a", name: ImportedCaptureInbox.storeKey)
        let suiteName = "test.capture-storage.\(UUID().uuidString)"
        let suite = try #require(RemovalWitnessDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        suite.witness = { try? storageTestRowIDs(in: resources, key: rowKey) }
        suite.set(try JSONEncoder().encode([storageTestCapture("one"), storageTestCapture("two")]), forKey: Self.legacyKey)

        let inbox = try #require(ImportedCaptureInbox(
            accountStore: resources,
            accountID: "account-a",
            legacyStore: KeyValueStore(defaults: suite, keyPrefix: Self.namespacePrefix)
        ))
        #expect(inbox.storedIDs() == ["one", "two"])

        // The suite saw exactly one removal of the legacy key, and at that
        // moment the account's row already held both captures.
        #expect(suite.witnessed.count == 1)
        #expect(suite.witnessed.first?.key == Self.legacyKey)
        #expect(suite.witnessed.first?.accountRowIDs == ["one", "two"])
    }

    @Test("an undecodable legacy value is kept in place and reported as unreadable")
    func undecodableLegacyValueIsKeptAndReported() async throws {
        let fixture = try await StorageFixture.make()
        defer { fixture.tearDown() }
        let garbage = Data("not a capture list".utf8)
        fixture.legacySuite.set(garbage, forKey: Self.legacyKey)

        let inbox = try #require(fixture.inbox())

        // Unknown, never empty, and every write refuses rather than proceeding
        // as if the old captures did not exist.
        #expect(inbox.storedIDs() == nil)
        #expect(inbox.insert(storageTestCapture("new")) == .failed(.inboxUnreadable))
        #expect(inbox.remove(id: "new") == .inboxUnreadable)
        #expect(fixture.legacySuite.data(forKey: Self.legacyKey) == garbage)
        // Nothing was moved, so nothing was half-moved.
        #expect(try fixture.accountRowIDs() == [])
    }

    @Test("a migration that cannot complete loses nothing")
    func failedMigrationLosesNothing() async throws {
        let fixture = try await StorageFixture.make()
        defer { fixture.tearDown() }
        // The account's row holds bytes this build cannot decode, so the
        // merge cannot be written without overwriting them.
        let context = ModelContext(fixture.resources.controller.container)
        context.insert(CachedKeyValue(key: fixture.rowKey(), value: "not a capture list"))
        try context.save()
        let legacyBytes = try JSONEncoder().encode([storageTestCapture("legacy-1")])
        fixture.legacySuite.set(legacyBytes, forKey: Self.legacyKey)

        let inbox = try #require(fixture.inbox())

        #expect(inbox.storedIDs() == nil)
        #expect(inbox.insert(storageTestCapture("new")) == .failed(.inboxUnreadable))
        // Both sides exactly as they were.
        #expect(fixture.legacySuite.data(forKey: Self.legacyKey) == legacyBytes)
        #expect(try fixture.rawAccountRow() == "not a capture list")
    }

    // MARK: - Erasure

    @Test("account erasure leaves the account inbox empty")
    @MainActor
    func accountErasureEmptiesTheInbox() async throws {
        let fixture = try await StorageFixture.make()
        defer { fixture.tearDown() }
        let inbox = try #require(fixture.inbox())
        #expect(inbox.insert(contentsOf: [storageTestCapture("a"), storageTestCapture("b")]).values.allSatisfy { $0 == .imported })

        try UserDataWipe.eraseAccountPrivateStore(userId: StorageFixture.accountID, resources: fixture.resources)

        let reread = try #require(fixture.inbox())
        #expect(reread.storedIDs() == [])
        #expect(reread.all().isEmpty)
        #expect(try fixture.accountRowIDs() == [])
    }
}

// MARK: - Fixture

private struct StorageFixture {
    static let accountID = "account-a"

    let root: URL
    let resources: AccountPersistenceResources
    let legacySuiteName: String
    let legacySuite: UserDefaults
    let legacyStore: KeyValueStore

    static func make() async throws -> StorageFixture {
        let root = storageTestRoot()
        let resources = try await DefaultAccountPersistenceLoader(accountsRoot: root)
            .load(storageNamespace: "capture-storage")
        let suiteName = "test.capture-storage.\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        return StorageFixture(
            root: root,
            resources: resources,
            legacySuiteName: suiteName,
            legacySuite: suite,
            legacyStore: KeyValueStore(defaults: suite, keyPrefix: "account.ns.")
        )
    }

    func inbox(accountID: String = Self.accountID) -> ImportedCaptureInbox? {
        ImportedCaptureInbox(accountStore: resources, accountID: accountID, legacyStore: legacyStore)
    }

    func rowKey(accountID: String = Self.accountID) -> String {
        AccountScopedCache.key(userId: accountID, name: ImportedCaptureInbox.storeKey)
    }

    func seedLegacy(_ captures: [ImportedCapture]) throws {
        legacySuite.set(try JSONEncoder().encode(captures), forKey: "account.ns.\(ImportedCaptureInbox.storeKey)")
    }

    /// Every key in the stand-in group suite that belongs to the account.
    func legacyKeys() -> [String] {
        legacySuite.dictionaryRepresentation().keys.filter { $0.hasPrefix("account.ns.") }
    }

    /// The ids in the account's row as the store holds them: `[]` for no row,
    /// `nil` for a row this build cannot decode.
    func accountRowIDs() throws -> [String]? {
        try storageTestRowIDs(in: resources, key: rowKey())
    }

    func rawAccountRow() throws -> String? {
        try storageTestRow(in: resources, key: rowKey())?.value
    }

    func tearDown() {
        legacySuite.removePersistentDomain(forName: legacySuiteName)
        try? FileManager.default.removeItem(at: root)
    }
}

/// A suite that records, at the moment a key is removed, what the account's
/// row held — the ordering proof for "removed only after confirmation".
private final class RemovalWitnessDefaults: UserDefaults {
    struct Witness: Equatable {
        let key: String
        let accountRowIDs: [String]?
    }

    var witness: () -> [String]? = { nil }
    private(set) var witnessed: [Witness] = []

    override func removeObject(forKey defaultName: String) {
        witnessed.append(Witness(key: defaultName, accountRowIDs: witness()?.sorted()))
        super.removeObject(forKey: defaultName)
    }
}

private func storageTestRoot() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "cf-capture-storage-\(UUID().uuidString)")
}

private func storageTestRow(in resources: AccountPersistenceResources, key: String) throws -> CachedKeyValue? {
    var descriptor = FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == key })
    descriptor.fetchLimit = 1
    return try ModelContext(resources.controller.container).fetch(descriptor).first
}

private func storageTestRowIDs(in resources: AccountPersistenceResources, key: String) throws -> [String]? {
    guard let row = try storageTestRow(in: resources, key: key) else { return [] }
    guard let captures = try? JSONDecoder().decode([ImportedCapture].self, from: Data(row.value.utf8)) else {
        return nil
    }
    return captures.map(\.id)
}

private func storageTestCapture(_ id: String, text: String = "a passage") -> ImportedCapture {
    ImportedCapture(
        id: id,
        kind: .text,
        text: text,
        capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
        importedAt: Date(timeIntervalSince1970: 1_700_000_100)
    )
}
