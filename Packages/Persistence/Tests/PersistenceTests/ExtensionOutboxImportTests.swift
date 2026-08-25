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
    private let behavior: Behavior

    init(_ behavior: Behavior = .keeps) { self.behavior = behavior }

    var isAvailable: Bool { behavior != .unavailable }

    func seed(_ newData: Data) {
        lock.lock(); defer { lock.unlock() }
        data = newData
    }

    func readOutboxData() -> Data? {
        lock.lock(); defer { lock.unlock() }
        return data
    }

    func writeOutboxData(_ newData: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard behavior == .keeps else { return false }
        data = newData
        return true
    }

    func removeOutboxData() {
        lock.lock(); defer { lock.unlock() }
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
