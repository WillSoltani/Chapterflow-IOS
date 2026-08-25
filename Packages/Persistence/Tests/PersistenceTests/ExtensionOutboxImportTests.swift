import Foundation
import Testing
@testable import Persistence

// MARK: - Fakes

/// A store that can do the things a real one does on a bad day.
private final class ImportFakeStorage: ExtensionOutboxStorage, @unchecked Sendable {
    enum Behavior {
        case keeps
        /// Reports the write as not persisted.
        case refuses
        case unavailable
    }

    private let lock = NSLock()
    private var data: Data?
    private var accesses = 0
    private let behavior: Behavior

    init(_ behavior: Behavior = .keeps) { self.behavior = behavior }

    var isAvailable: Bool { behavior != .unavailable }

    /// How many times the store was read, written or removed. The cost ceiling
    /// a batched drain has to hold to is measured here rather than described.
    var accessCount: Int {
        lock.lock(); defer { lock.unlock() }
        return accesses
    }

    func resetCounts() {
        lock.lock(); defer { lock.unlock() }
        accesses = 0
    }

    func seed(_ newData: Data) {
        lock.lock(); defer { lock.unlock() }
        data = newData
    }

    func readOutboxData() -> Data? {
        lock.lock(); defer { lock.unlock() }
        accesses += 1
        return data
    }

    func writeOutboxData(_ newData: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        accesses += 1
        guard behavior == .keeps else { return false }
        data = newData
        return true
    }

    func removeOutboxData() {
        lock.lock(); defer { lock.unlock() }
        accesses += 1
        guard behavior == .keeps else { return }
        data = nil
    }
}

private func row(
    id: String,
    text: String = "a passage",
    attribution: CaptureAttribution = .account(fingerprint: String(repeating: "a", count: 64))
) -> PendingExtensionItem {
    PendingExtensionItem(
        id: id,
        kind: .text,
        text: text,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        attribution: attribution
    )
}

private func seedRows(_ storage: ImportFakeStorage, _ rows: [PendingExtensionItem]) {
    storage.seed(try! JSONEncoder().encode(rows))
}

// MARK: - ExtensionOutboxImportTests

/// The app-side half of the outbox: read what is staged without losing the
/// unreadable, and drop exactly the row whose import committed.
@Suite("Extension outbox import seam")
struct ExtensionOutboxImportTests {

    // MARK: - Reading

    @Test("an empty outbox and an unreadable one are not the same answer")
    func emptyIsNotUnreadable() {
        let empty = ImportFakeStorage()
        let emptyRead = ExtensionOutbox(storage: empty).readForImport()
        #expect(emptyRead.rows.isEmpty)
        #expect(!emptyRead.payloadIsUnreadable)
        #expect(!emptyRead.hasQuarantinedRows)

        let corrupt = ImportFakeStorage()
        corrupt.seed(Data("not json at all".utf8))
        let corruptRead = ExtensionOutbox(storage: corrupt).readForImport()
        #expect(corruptRead.rows.isEmpty)
        #expect(corruptRead.payloadIsUnreadable)
        #expect(corruptRead.hasQuarantinedRows)
        // `readAll()` cannot tell these apart, which is exactly why an importer
        // may not be built on it.
        #expect(ExtensionOutbox(storage: corrupt).readAll().isEmpty)
    }

    @Test("a row this build cannot decode is counted, not silently dropped")
    func undecodableRowIsCounted() {
        let storage = ImportFakeStorage()
        let good = try! JSONEncoder().encode(row(id: "keep"))
        let goodObject = try! JSONSerialization.jsonObject(with: good)
        let payload = try! JSONSerialization.data(
            withJSONObject: [goodObject, ["id": "future", "kind": "podcast"]]
        )
        storage.seed(payload)

        let staged = ExtensionOutbox(storage: storage).readForImport()
        #expect(staged.rows.map(\.id) == ["keep"])
        #expect(staged.unreadableRowCount == 1)
        #expect(staged.hasQuarantinedRows)
    }

    // MARK: - Removal

    @Test("removal drops exactly one row and leaves its siblings")
    func removalDropsOneRow() {
        let storage = ImportFakeStorage()
        seedRows(storage, [row(id: "a"), row(id: "b"), row(id: "c")])
        let outbox = ExtensionOutbox(storage: storage)

        #expect(outbox.removeImported(id: "b") == .removed)
        #expect(outbox.readForImport().rows.map(\.id) == ["a", "c"])
    }

    @Test("removing the last row clears the key")
    func removingTheLastRowClearsTheKey() {
        let storage = ImportFakeStorage()
        seedRows(storage, [row(id: "only")])
        let outbox = ExtensionOutbox(storage: storage)

        #expect(outbox.removeImported(id: "only") == .removed)
        #expect(storage.readOutboxData() == nil)
        #expect(outbox.readForImport().rows.isEmpty)
    }

    /// A row a NEWER build wrote is somebody's capture. Rewriting the payload
    /// from decoded rows would delete it while reporting a clean removal.
    @Test("a row this build cannot decode survives a removal beside it")
    func removalPreservesUndecodableRows() {
        let storage = ImportFakeStorage()
        let keep = try! JSONSerialization.jsonObject(with: try! JSONEncoder().encode(row(id: "mine")))
        let alien: [String: Any] = ["id": "alien", "kind": "podcast", "text": "theirs"]
        storage.seed(try! JSONSerialization.data(withJSONObject: [keep, alien]))
        let outbox = ExtensionOutbox(storage: storage)

        #expect(outbox.removeImported(id: "mine") == .removed)

        let after = try! JSONSerialization.jsonObject(with: storage.readOutboxData()!) as! [[String: Any]]
        #expect(after.count == 1)
        #expect(after[0]["id"] as? String == "alien")
        #expect(after[0]["text"] as? String == "theirs")
    }

    @Test("removing a row that is not staged says so rather than claiming a removal")
    func absentRowIsNotStaged() {
        let storage = ImportFakeStorage()
        seedRows(storage, [row(id: "a")])
        #expect(ExtensionOutbox(storage: storage).removeImported(id: "gone") == .notStaged)
    }

    @Test("an unreadable payload is never rewritten")
    func unreadablePayloadIsNeverRewritten() {
        let storage = ImportFakeStorage()
        storage.seed(Data("{".utf8))
        let outbox = ExtensionOutbox(storage: storage)

        #expect(outbox.removeImported(id: "a") == .refused(.payloadUnreadable))
        #expect(storage.readOutboxData() == Data("{".utf8))
    }

    @Test("a store that refuses the write is not reported as a removal")
    func refusedWriteIsNotARemoval() {
        let storage = ImportFakeStorage(.refuses)
        seedRows(storage, [row(id: "a"), row(id: "b")])
        let outbox = ExtensionOutbox(storage: storage)

        #expect(outbox.removeImported(id: "a") == .refused(.notConfirmed))
        // The row is still owed, and still there.
        #expect(outbox.readForImport().rows.map(\.id) == ["a", "b"])
    }

    @Test("a store this process cannot address refuses rather than pretending")
    func unavailableStorageRefuses() {
        let storage = ImportFakeStorage(.unavailable)
        #expect(ExtensionOutbox(storage: storage).removeImported(id: "a")
            == .refused(.sharedStorageUnavailable))
    }

    /// The other half of that refusal, and the half that was missing.
    ///
    /// `removeImported` has always refused an unaddressable store. The READ
    /// path answered it with no rows and no flags — indistinguishable from an
    /// outbox nobody ever wrote — so an importer built on it reported an empty
    /// summary, the screen drew "Nothing captured yet", and a reader the share
    /// sheet told "Saved" minutes earlier was told their capture is not there.
    @Test("a read of a store this process cannot address is not an empty outbox")
    func unavailableStorageReadsAsUnanswerable() {
        let unavailable = ExtensionOutbox(storage: ImportFakeStorage(.unavailable)).readForImport()

        #expect(unavailable.storageIsUnavailable)
        #expect(unavailable.isUnanswerable)
        #expect(unavailable.rows.isEmpty)
        // And every other answer stays what it is: this is not a decode failure
        // and not a quarantine, it is a store that was never reached.
        #expect(!unavailable.payloadIsUnreadable)
        #expect(unavailable.unreadableRowCount == 0)

        // The three states are three states.
        let empty = ExtensionOutbox(storage: ImportFakeStorage()).readForImport()
        #expect(!empty.storageIsUnavailable)
        let corrupt = ImportFakeStorage()
        corrupt.seed(Data("{".utf8))
        let unreadable = ExtensionOutbox(storage: corrupt).readForImport()
        #expect(unreadable.payloadIsUnreadable)
        #expect(!unreadable.storageIsUnavailable)
        #expect(empty != unavailable)
        #expect(unreadable != unavailable)
    }

    // MARK: - Batched removal

    @Test("a batch removal drops exactly the named rows and confirms each one")
    func batchRemovalDropsNamedRows() {
        let storage = ImportFakeStorage()
        seedRows(storage, [row(id: "a"), row(id: "b"), row(id: "c")])
        let outbox = ExtensionOutbox(storage: storage)

        let outcome = outbox.removeImported(ids: ["a", "c"])

        #expect(outcome["a"] == .removed)
        #expect(outcome["c"] == .removed)
        #expect(outbox.readForImport().rows.map(\.id) == ["b"])
    }

    @Test("a batch removal answers per id, including for a row that is not staged")
    func batchRemovalAnswersPerID() {
        let storage = ImportFakeStorage()
        seedRows(storage, [row(id: "a")])
        let outcome = ExtensionOutbox(storage: storage).removeImported(ids: ["a", "never-staged"])

        #expect(outcome["a"] == .removed)
        #expect(outcome["never-staged"] == .notStaged)
        #expect(outcome.count == 2)
    }

    @Test("a batch removal carries across the rows this build cannot decode")
    func batchRemovalPreservesUndecodableRows() {
        let storage = ImportFakeStorage()
        let mine = try! JSONSerialization.jsonObject(with: try! JSONEncoder().encode(row(id: "mine")))
        let alien: [String: Any] = ["id": "alien", "kind": "podcast", "text": "theirs"]
        storage.seed(try! JSONSerialization.data(withJSONObject: [mine, alien]))

        #expect(ExtensionOutbox(storage: storage).removeImported(ids: ["mine"])["mine"] == .removed)

        let after = try! JSONSerialization.jsonObject(with: storage.readOutboxData()!) as! [[String: Any]]
        #expect(after.map { $0["id"] as? String } == ["alien"])
    }

    @Test("a batch removal a store would not take is a refusal for every id in it")
    func batchRemovalRefusesWholesale() {
        let storage = ImportFakeStorage(.refuses)
        seedRows(storage, [row(id: "a"), row(id: "b"), row(id: "c")])
        let outcome = ExtensionOutbox(storage: storage).removeImported(ids: ["a", "b"])

        #expect(outcome["a"] == .refused(.notConfirmed))
        #expect(outcome["b"] == .refused(.notConfirmed))
        #expect(ExtensionOutbox(storage: storage).readForImport().rows.count == 3)
    }

    /// The cost the batch exists for, asserted rather than described.
    ///
    /// Removing rows one at a time parsed the payload, serialised it and parsed
    /// it again PER ROW. This pins that the store is touched a constant number
    /// of times whatever the batch size — the property that stops a foreground
    /// drain from being quadratic.
    @Test("a batch removal touches the store a constant number of times")
    func batchRemovalCostDoesNotGrowWithRowCount() {
        func passes(forRows count: Int) -> Int {
            let storage = ImportFakeStorage()
            seedRows(storage, (0..<count).map { row(id: "cap-\($0)") })
            storage.resetCounts()
            _ = ExtensionOutbox(storage: storage).removeImported(
                ids: (0..<count).map { "cap-\($0)" }
            )
            return storage.accessCount
        }

        let small = passes(forRows: 1)
        let large = passes(forRows: ExtensionCaptureLimits.maxStagedRows)
        #expect(small == large, "the batch removal's store cost grows with the row count")
        #expect(large <= 6, "one batched removal should be a handful of passes, not \(large)")
    }

    // MARK: - Account-narrowed purge

    /// Erasing one account must not take another's captures with it.
    ///
    /// The rows carry a ``CaptureAttribution``, so the payload can be narrowed —
    /// and until it was, deleting account A destroyed every row stamped for a
    /// different account still signed in on the device and every row no account
    /// could be named for: work a share sheet had already reported kept.
    @Test("purging one account's rows leaves the other account's and the unattributed")
    func purgeKeepsOtherAccountsRows() {
        let accountA = String(repeating: "a", count: 64)
        let accountB = String(repeating: "b", count: 64)
        let storage = ImportFakeStorage()
        seedRows(storage, [
            row(id: "a1", attribution: .account(fingerprint: accountA)),
            row(id: "b1", attribution: .account(fingerprint: accountB)),
            row(id: "orphan", attribution: .unattributed(.noPublishedIdentity)),
            row(id: "a2", attribution: .account(fingerprint: accountA)),
        ])
        let outbox = ExtensionOutbox(storage: storage)

        #expect(outbox.purgeRows(attributedTo: accountA) == .purged)

        #expect(outbox.readForImport().rows.map(\.id) == ["b1", "orphan"])
    }

    @Test("purging an account with nothing staged is already the wanted end state")
    func purgeWithNoMatchingRowsIsPurged() {
        let accountA = String(repeating: "a", count: 64)
        let storage = ImportFakeStorage()
        seedRows(storage, [row(id: "b1", attribution: .account(fingerprint: String(repeating: "b", count: 64)))])
        let outbox = ExtensionOutbox(storage: storage)

        #expect(outbox.purgeRows(attributedTo: accountA) == .purged)
        #expect(outbox.readForImport().rows.map(\.id) == ["b1"])
    }

    @Test("purging the last row clears the key outright")
    func purgeOfEveryRowClearsTheKey() {
        let accountA = String(repeating: "a", count: 64)
        let storage = ImportFakeStorage()
        seedRows(storage, [row(id: "a1", attribution: .account(fingerprint: accountA))])

        #expect(ExtensionOutbox(storage: storage).purgeRows(attributedTo: accountA) == .purged)
        #expect(storage.readOutboxData() == nil)
    }

    @Test("a payload this build cannot walk is never rewritten by a purge")
    func purgeRefusesAnUnreadablePayload() {
        let storage = ImportFakeStorage()
        storage.seed(Data("{".utf8))

        #expect(ExtensionOutbox(storage: storage).purgeRows(attributedTo: "whoever")
            == .refused(.payloadUnreadable))
        #expect(storage.readOutboxData() == Data("{".utf8))
    }

    @Test("a purge through a store this process cannot address refuses")
    func purgeRefusesAnUnavailableStore() {
        #expect(ExtensionOutbox(storage: ImportFakeStorage(.unavailable))
            .purgeRows(attributedTo: "whoever") == .refused(.sharedStorageUnavailable))
    }

    /// The whole outbox contract in one pass: a capture staged by the extension
    /// is still readable by the app, and only the imported one leaves.
    @Test("a committed capture is the same capture the app reads and removes")
    func commitThenImportRoundTrip() {
        let storage = ImportFakeStorage()
        let outbox = ExtensionOutbox(storage: storage)
        let staged = row(id: "round-trip", text: "the exact passage")

        #expect(outbox.commit(staged) == .committed)
        #expect(outbox.readForImport().rows == [staged])
        #expect(outbox.removeImported(id: staged.id) == .removed)
        #expect(outbox.readForImport().rows.isEmpty)
    }
}

// MARK: - ImportedCaptureInboxTests

/// The account's own capture store: the destination an import commits to before
/// the staged row is allowed to go.
@Suite("Imported capture inbox")
struct ImportedCaptureInboxTests {

    private func makeInbox() -> (ImportedCaptureInbox, UserDefaults) {
        let suite = UserDefaults(suiteName: "test.captures.\(UUID().uuidString)")!
        return (ImportedCaptureInbox(store: KeyValueStore(defaults: suite, keyPrefix: "account.ns.")), suite)
    }

    private func capture(_ id: String, text: String = "a passage") -> ImportedCapture {
        ImportedCapture(
            staged: row(id: id, text: text),
            importedAt: Date(timeIntervalSince1970: 1_700_000_100)
        )
    }

    @Test("an insert is reported only after a re-read found the capture")
    func insertIsConfirmed() {
        let (inbox, _) = makeInbox()
        #expect(inbox.insert(capture("a")) == .imported)
        #expect(inbox.contains(id: "a"))
        #expect(inbox.all().map(\.id) == ["a"])
    }

    /// The exactly-once rule. A drain killed after the write and before the
    /// staged row was cleared runs again on the next open and lands here.
    @Test("a resumed import is refused as already held, never filed twice")
    func resumedImportDoesNotDuplicate() {
        let (inbox, _) = makeInbox()
        #expect(inbox.insert(capture("a", text: "original")) == .imported)
        #expect(inbox.insert(capture("a", text: "original")) == .alreadyImported)
        #expect(inbox.all().count == 1)
    }

    @Test("an already-held capture is not overwritten by a later attempt")
    func alreadyHeldCaptureIsNotRewritten() {
        let (inbox, _) = makeInbox()
        #expect(inbox.insert(capture("a", text: "original")) == .imported)
        #expect(inbox.insert(capture("a", text: "mangled")) == .alreadyImported)
        #expect(inbox.all().first?.text == "original")
    }

    @Test("a full inbox refuses rather than evicting somebody's capture")
    func fullInboxRefuses() {
        let (inbox, _) = makeInbox()
        for index in 0..<ImportedCaptureLimits.maxCaptures {
            #expect(inbox.insert(capture("row-\(index)")) == .imported)
        }
        #expect(inbox.insert(capture("overflow")) == .failed(.inboxFull))
        #expect(inbox.contains(id: "row-0"))
        #expect(!inbox.contains(id: "overflow"))
    }

    /// Bytes this build cannot decode are somebody's captures. A write would
    /// rewrite the whole value and take them with it.
    @Test("an unreadable inbox is refused, never overwritten")
    func unreadableInboxIsRefused() {
        let suite = UserDefaults(suiteName: "test.captures.\(UUID().uuidString)")!
        suite.set(Data("not a capture list".utf8), forKey: "account.ns.\(ImportedCaptureInbox.storeKey)")
        let inbox = ImportedCaptureInbox(store: KeyValueStore(defaults: suite, keyPrefix: "account.ns."))

        #expect(inbox.insert(capture("a")) == .failed(.inboxUnreadable))
        #expect(suite.data(forKey: "account.ns.\(ImportedCaptureInbox.storeKey)")
            == Data("not a capture list".utf8))
    }

    /// Two accounts, one device. The prefix is the isolation, so this proves the
    /// prefix is actually load-bearing rather than decorative.
    @Test("one account's captures are invisible to another account's inbox")
    func accountsAreIsolated() {
        let suite = UserDefaults(suiteName: "test.captures.\(UUID().uuidString)")!
        let accountA = ImportedCaptureInbox(store: KeyValueStore(defaults: suite, keyPrefix: "account.a."))
        let accountB = ImportedCaptureInbox(store: KeyValueStore(defaults: suite, keyPrefix: "account.b."))

        #expect(accountA.insert(capture("a")) == .imported)
        #expect(accountB.all().isEmpty)
        #expect(!accountB.contains(id: "a"))
    }

    // MARK: - Batched insert

    @Test("a batch insert stores every capture that fits and confirms each one")
    func batchInsertStoresEveryCapture() {
        let (inbox, _) = makeInbox()
        let outcome = inbox.insert(contentsOf: (0..<5).map { capture("cap-\($0)") })

        #expect(outcome.count == 5)
        #expect(outcome.values.allSatisfy { $0 == .imported })
        #expect(Set(inbox.all().map(\.id)) == Set((0..<5).map { "cap-\($0)" }))
    }

    @Test("a batch insert answers per capture, holding the already-held apart")
    func batchInsertAnswersPerCapture() {
        let (inbox, _) = makeInbox()
        #expect(inbox.insert(capture("held", text: "original")) == .imported)

        let outcome = inbox.insert(contentsOf: [capture("held", text: "mangled"), capture("new")])

        #expect(outcome["held"] == .alreadyImported)
        #expect(outcome["new"] == .imported)
        // The stored copy is the one whose durability was confirmed.
        #expect(inbox.all().first(where: { $0.id == "held" })?.text == "original")
    }

    @Test("a batch insert into a full inbox refuses the overflow and keeps the rest")
    func batchInsertRefusesOverflowOnly() {
        let (inbox, _) = makeInbox()
        let room = 3
        _ = inbox.insert(contentsOf:
            (0..<(ImportedCaptureLimits.maxCaptures - room)).map { capture("filler-\($0)") }
        )

        let outcome = inbox.insert(contentsOf: (0..<(room + 2)).map { capture("new-\($0)") })

        #expect((0..<room).allSatisfy { outcome["new-\($0)"] == .imported })
        #expect(outcome["new-\(room)"] == .failed(.inboxFull))
        #expect(outcome["new-\(room + 1)"] == .failed(.inboxFull))
        #expect(inbox.all().count == ImportedCaptureLimits.maxCaptures)
    }

    @Test("a batch insert into an unreadable inbox refuses every capture and writes nothing")
    func batchInsertRefusesUnreadableInbox() {
        let suite = UserDefaults(suiteName: "test.captures.\(UUID().uuidString)")!
        let key = "account.ns.\(ImportedCaptureInbox.storeKey)"
        suite.set(Data("not a capture list".utf8), forKey: key)
        let inbox = ImportedCaptureInbox(store: KeyValueStore(defaults: suite, keyPrefix: "account.ns."))

        let outcome = inbox.insert(contentsOf: [capture("a"), capture("b")])

        #expect(outcome["a"] == .failed(.inboxUnreadable))
        #expect(outcome["b"] == .failed(.inboxUnreadable))
        #expect(suite.data(forKey: key) == Data("not a capture list".utf8))
    }

    @Test("storedIDs reports unreadable bytes as unknown, never as an empty inbox")
    func storedIDsKeepsUnknownApartFromEmpty() {
        let (empty, _) = makeInbox()
        #expect(empty.storedIDs() == [])

        let suite = UserDefaults(suiteName: "test.captures.\(UUID().uuidString)")!
        suite.set(Data("not a capture list".utf8), forKey: "account.ns.\(ImportedCaptureInbox.storeKey)")
        let unreadable = ImportedCaptureInbox(
            store: KeyValueStore(defaults: suite, keyPrefix: "account.ns.")
        )
        #expect(unreadable.storedIDs() == nil)
    }

    @Test("only a confirmed outcome lets the staged row be dropped")
    func onlyConfirmedOutcomesAreDurable() {
        #expect(CaptureImportOutcome.imported.isDurable)
        #expect(CaptureImportOutcome.alreadyImported.isDurable)
        for failure in CaptureImportFailure.allCases {
            #expect(!CaptureImportOutcome.failed(failure).isDurable)
        }
    }

    @Test("the staged row's own values survive the move into the account's store")
    func importPreservesTheCapture() {
        let staged = PendingExtensionItem(
            id: "cap",
            kind: .link,
            text: "https://example.com/article",
            userNote: "read this later",
            sourceTitle: "Example",
            sourceURL: "https://example.com/article",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            attribution: .unattributed(.noPublishedIdentity)
        )
        let imported = ImportedCapture(staged: staged, importedAt: Date(timeIntervalSince1970: 1))

        #expect(imported.id == staged.id)
        #expect(imported.kind == .link)
        #expect(imported.text == staged.text)
        #expect(imported.userNote == "read this later")
        #expect(imported.sourceTitle == "Example")
        #expect(imported.sourceURL == staged.sourceURL)
        #expect(imported.capturedAt == staged.createdAt)
    }
}
