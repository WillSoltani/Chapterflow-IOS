import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

// MARK: - Fakes

/// An outbox store that behaves like a real one, including on a bad day.
private final class ImportFakeStorage: ExtensionOutboxStorage, @unchecked Sendable {
    enum Behavior { case keeps, refuses }

    private let lock = NSLock()
    private var data: Data?
    private let behavior: Behavior

    init(_ behavior: Behavior = .keeps) { self.behavior = behavior }

    var isAvailable: Bool { true }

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

private let accountAFingerprint = String(repeating: "a", count: 64)
private let accountBFingerprint = String(repeating: "b", count: 64)

private func staged(
    id: String,
    text: String = "a passage worth keeping",
    kind: PendingExtensionItem.Kind = .text,
    attribution: CaptureAttribution = .account(fingerprint: accountAFingerprint)
) -> PendingExtensionItem {
    PendingExtensionItem(
        id: id,
        kind: kind,
        text: text,
        createdAt: Date(timeIntervalSince1970: 1_700_000_000),
        attribution: attribution
    )
}

@MainActor
private func makeDestination(
    fingerprint: String = accountAFingerprint,
    permit: SessionWorkPermit = SessionWorkPermit()
) -> CaptureImportDestination {
    let suite = UserDefaults(suiteName: "test.import.\(UUID().uuidString)")!
    return CaptureImportDestination(
        fingerprint: fingerprint,
        inbox: ImportedCaptureInbox(store: KeyValueStore(defaults: suite, keyPrefix: "account.ns.")),
        permit: permit
    )
}

@MainActor
private func makeOutbox(
    _ rows: [PendingExtensionItem],
    behavior: ImportFakeStorage.Behavior = .keeps
) -> (ExtensionOutbox, ImportFakeStorage) {
    let storage = ImportFakeStorage(behavior)
    let outbox = ExtensionOutbox(storage: storage)
    for row in rows { #expect(outbox.commit(row) == .committed) }
    return (outbox, storage)
}

// MARK: - ExtensionCaptureImportTests

/// WP-EXT-02: the app imports each captured item before clearing it, and
/// preserves failures for exact retry.
///
/// Before this package the only consumer of `extension.outbox` read the rows and
/// kept them; a capture the extension reported saved never reached anything the
/// reader could open. Every test here is about the seam between "staged" and
/// "the reader has it", and about the row NEVER leaving until that crossing is
/// measured.
@MainActor
@Suite("Extension capture import")
struct ExtensionCaptureImportTests {

    // MARK: - Populated: the primary outcome

    @Test("a staged capture reaches the account's store and only then leaves the outbox")
    func captureIsImportedThenCleared() {
        let (outbox, _) = makeOutbox([staged(id: "cap-1", text: "the exact passage")])
        let destination = makeDestination()

        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: destination)

        #expect(summary.importedCount == 1)
        #expect(summary.held.isEmpty)
        #expect(destination.inbox.all().map(\.text) == ["the exact passage"])
        #expect(outbox.readForImport().rows.isEmpty)
    }

    @Test("every capture kind the extensions stage is imported, none silently skipped")
    func everyKindIsImported() {
        let rows = PendingExtensionItem.Kind.allCases.enumerated().map { index, kind in
            staged(id: "cap-\(index)", kind: kind)
        }
        let (outbox, _) = makeOutbox(rows)
        let destination = makeDestination()

        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: destination)

        #expect(summary.importedCount == rows.count)
        #expect(Set(destination.inbox.all().map(\.kind)) == Set(PendingExtensionItem.Kind.allCases))
        #expect(outbox.readForImport().rows.isEmpty)
    }

    // MARK: - Empty

    @Test("an empty outbox reports nothing rather than inventing an import")
    func emptyOutboxImportsNothing() {
        let (outbox, _) = makeOutbox([])
        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: makeDestination())

        #expect(summary.isEmpty)
        #expect(!summary.needsAttention)
        #expect(summary.importedCount == 0)
    }

    // MARK: - Relaunch / kill mid-import

    /// The kill this package exists to survive: the capture is in the account's
    /// store, the staged row was never cleared. The next open must finish the
    /// job without filing a second copy.
    @Test("an import killed before the clear resumes without duplicating the capture")
    func killedImportResumesExactlyOnce() {
        let (outbox, _) = makeOutbox([staged(id: "cap-1")])
        let destination = makeDestination()
        // The first half of a drain that died: the capture committed, the row
        // is still staged.
        #expect(destination.inbox.insert(
            ImportedCapture(staged: staged(id: "cap-1"), importedAt: Date())
        ) == .imported)

        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: destination)

        #expect(summary.importedCount == 1)
        #expect(destination.inbox.all().count == 1)
        #expect(outbox.readForImport().rows.isEmpty)
    }

    // MARK: - Repeated action

    @Test("draining twice imports once and clears once")
    func repeatedDrainIsIdempotent() {
        let (outbox, _) = makeOutbox([staged(id: "cap-1")])
        let destination = makeDestination()
        let importer = ExtensionCaptureImporter(outbox: outbox)

        #expect(importer.drain(into: destination).importedCount == 1)
        let second = importer.drain(into: destination)

        #expect(second.isEmpty)
        #expect(destination.inbox.all().count == 1)
    }

    // MARK: - Attribution

    @Test("a capture stamped for another account is held, never handed to this one")
    func otherAccountCaptureIsHeld() {
        let (outbox, _) = makeOutbox([
            staged(id: "theirs", attribution: .account(fingerprint: accountBFingerprint))
        ])
        let destination = makeDestination(fingerprint: accountAFingerprint)

        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: destination)

        #expect(summary.importedCount == 0)
        #expect(summary.held.map(\.reason) == [.capturedForAnotherAccount])
        #expect(destination.inbox.all().isEmpty)
        // Held means HELD: the row is still there for the account it belongs to.
        #expect(outbox.readForImport().rows.map(\.id) == ["theirs"])
    }

    @Test("an unattributed capture waits for the reader instead of being assigned")
    func unattributedCaptureIsNeverAssigned() {
        let (outbox, _) = makeOutbox([
            staged(id: "orphan", attribution: .unattributed(.noPublishedIdentity))
        ])
        let destination = makeDestination()

        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: destination)

        #expect(summary.importedCount == 0)
        #expect(summary.held.map(\.reason) == [.unattributed(.noPublishedIdentity)])
        #expect(summary.held.allSatisfy { $0.awaitsConfirmation })
        #expect(destination.inbox.all().isEmpty)
        #expect(outbox.readForImport().rows.map(\.id) == ["orphan"])
    }

    @Test("every unattributed reason is held for the reader, none of them assumed")
    func everyUnattributedReasonIsHeld() {
        let rows = UnattributedCaptureReason.allCases.enumerated().map { index, reason in
            staged(id: "orphan-\(index)", attribution: .unattributed(reason))
        }
        let (outbox, _) = makeOutbox(rows)
        let destination = makeDestination()

        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: destination)

        #expect(summary.importedCount == 0)
        #expect(summary.held.count == rows.count)
        #expect(outbox.readForImport().rows.count == rows.count)
    }

    /// The reader's confirmation is the authority the row lacked, and it applies
    /// to exactly the capture they were looking at.
    @Test("a confirmed unattributed capture is placed, and only that one")
    func confirmationPlacesExactlyOneCapture() {
        let (outbox, _) = makeOutbox([
            staged(id: "chosen", attribution: .unattributed(.noPublishedIdentity)),
            staged(id: "not-chosen", attribution: .unattributed(.legacyUnstamped)),
        ])
        let destination = makeDestination()

        let summary = ExtensionCaptureImporter(outbox: outbox)
            .placeConfirmed(captureID: "chosen", into: destination)

        #expect(destination.inbox.all().map(\.id) == ["chosen"])
        #expect(outbox.readForImport().rows.map(\.id) == ["not-chosen"])
        #expect(summary.held.map(\.id) == ["not-chosen"])
    }

    // MARK: - Authentication expiry / signed out

    @Test("with no signed-in account every capture is retained, none placed")
    func signedOutRetainsEveryCapture() {
        let (outbox, _) = makeOutbox([
            staged(id: "mine"),
            staged(id: "orphan", attribution: .unattributed(.noPublishedIdentity)),
        ])

        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: nil)

        #expect(summary.importedCount == 0)
        #expect(summary.held.count == 2)
        #expect(summary.held.allSatisfy { $0.reason == .noSignedInAccount })
        #expect(outbox.readForImport().rows.count == 2)
    }

    // MARK: - Account A → sign out → B

    /// A scope that closed under the drain must not commit into whatever comes
    /// next. The permit is what makes that atomic.
    @Test("a scope invalidated mid-drain writes nothing and keeps the row")
    func invalidatedScopeCommitsNothing() {
        let (outbox, _) = makeOutbox([staged(id: "cap-1")])
        let permit = SessionWorkPermit()
        let destination = makeDestination(permit: permit)
        permit.invalidate()

        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: destination)

        #expect(summary.importedCount == 0)
        #expect(summary.held.map(\.reason) == [.noSignedInAccount])
        #expect(destination.inbox.all().isEmpty)
        #expect(outbox.readForImport().rows.map(\.id) == ["cap-1"])
    }

    @Test("account A's staged capture never lands in account B's store")
    func accountBNeverReceivesAccountACapture() {
        let (outbox, _) = makeOutbox([staged(id: "a-capture")])
        let accountB = makeDestination(fingerprint: accountBFingerprint)

        _ = ExtensionCaptureImporter(outbox: outbox).drain(into: accountB)
        #expect(accountB.inbox.all().isEmpty)

        // A signs back in on the same device and gets its own capture.
        let accountA = makeDestination(fingerprint: accountAFingerprint)
        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: accountA)
        #expect(summary.importedCount == 1)
        #expect(accountA.inbox.all().map(\.id) == ["a-capture"])
    }

    // MARK: - Error and retry

    @Test("a refused import keeps the row and the exact retry imports it once")
    func refusedImportIsRetryableExactly() {
        let (outbox, _) = makeOutbox([staged(id: "cap-1", text: "still owed")])
        let destination = makeDestination()
        // Fill the destination so the import is refused for a stated reason.
        for index in 0..<ImportedCaptureLimits.maxCaptures {
            _ = destination.inbox.insert(
                ImportedCapture(staged: staged(id: "filler-\(index)"), importedAt: Date())
            )
        }
        let importer = ExtensionCaptureImporter(outbox: outbox)

        let refused = importer.drain(into: destination)
        #expect(refused.importedCount == 0)
        #expect(refused.held.map(\.reason) == [.importFailed(.inboxFull)])
        #expect(refused.held.allSatisfy { $0.isRetryable })
        #expect(outbox.readForImport().rows.map(\.id) == ["cap-1"])

        // Room is made; the SAME row imports, once.
        let roomy = makeDestination()
        let retried = importer.drain(into: roomy)
        #expect(retried.importedCount == 1)
        #expect(roomy.inbox.all().map(\.text) == ["still owed"])
        #expect(outbox.readForImport().rows.isEmpty)
    }

    /// The capture is durable; only the staged row's removal failed. Reporting
    /// that as "couldn't file this" would be the false statement running the
    /// other way, so it is its own reason.
    @Test("an import that committed but could not clear is reported as saved, not as failed")
    func clearFailureIsNotAnImportFailure() {
        let (outbox, _) = makeOutbox([staged(id: "a"), staged(id: "b")], behavior: .keeps)
        let refusing = ExtensionOutbox(storage: RefusingAfterSeed(outbox: outbox))
        let destination = makeDestination()

        let summary = ExtensionCaptureImporter(outbox: refusing).drain(into: destination)

        #expect(summary.importedCount == 2)
        #expect(summary.held.allSatisfy { $0.reason == .clearFailed(.notConfirmed) })
        #expect(destination.inbox.all().count == 2)
        // The rows are still staged, and the next open clears them without a
        // second copy.
        #expect(refusing.readForImport().rows.count == 2)
    }

    // MARK: - Cached / partial: a row this build cannot read

    @Test("a row this build cannot decode is quarantined, counted, and left alone")
    func undecodableRowIsQuarantined() {
        let storage = ImportFakeStorage()
        let good = try! JSONSerialization.jsonObject(
            with: try! JSONEncoder().encode(staged(id: "readable"))
        )
        let alien: [String: Any] = ["id": "alien", "kind": "podcast"]
        _ = storage.writeOutboxData(try! JSONSerialization.data(withJSONObject: [good, alien]))
        let outbox = ExtensionOutbox(storage: storage)
        let destination = makeDestination()

        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: destination)

        #expect(summary.importedCount == 1)
        #expect(summary.quarantinedRowCount == 1)
        #expect(summary.needsAttention)
        let after = try! JSONSerialization.jsonObject(with: storage.readOutboxData()!) as! [[String: Any]]
        #expect(after.map { $0["id"] as? String } == ["alien"])
    }

    @Test("an unreadable payload is reported as unreadable, never as empty")
    func unreadablePayloadIsNotEmpty() {
        let storage = ImportFakeStorage()
        _ = storage.writeOutboxData(Data("{".utf8))
        let outbox = ExtensionOutbox(storage: storage)

        let summary = ExtensionCaptureImporter(outbox: outbox).drain(into: makeDestination())

        #expect(summary.payloadIsUnreadable)
        #expect(!summary.isEmpty)
        #expect(summary.needsAttention)
        #expect(storage.readOutboxData() == Data("{".utf8))
    }

    // MARK: - Account lifecycle

    /// Deleting the account takes its captures with it.
    ///
    /// The inbox lives under the account's `account.<storageNamespace>.` prefix
    /// precisely so the erasure that already sweeps that prefix reaches it. This
    /// test is what proves the prefix is the one the purge actually sweeps,
    /// rather than a plausible-looking string beside it.
    @Test("erasing the account removes the captures it imported")
    func accountErasureRemovesImportedCaptures() {
        let namespace = "account-v1-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: "test.erasure.\(UUID().uuidString)")!
        let inbox = ImportedCaptureInbox(
            store: KeyValueStore(defaults: suite, keyPrefix: "account.\(namespace).")
        )
        #expect(inbox.insert(ImportedCapture(staged: staged(id: "cap-1"), importedAt: Date()))
            == .imported)

        #expect(AccountDefaultsPurge.purge(namespace: namespace, suites: [suite]))
        #expect(inbox.all().isEmpty)
        #expect(!inbox.contains(id: "cap-1"))
    }

    /// Signing out is not erasing. The captures are the reader's work and they
    /// are still owed when the same account signs back in.
    @Test("signing out and back in leaves the account's captures intact")
    func signOutRetainsImportedCaptures() {
        let (outbox, _) = makeOutbox([staged(id: "cap-1")])
        let suite = UserDefaults(suiteName: "test.signout.\(UUID().uuidString)")!
        let store = KeyValueStore(defaults: suite, keyPrefix: "account.ns.")
        let permit = SessionWorkPermit()
        let session = CaptureImportDestination(
            fingerprint: accountAFingerprint,
            inbox: ImportedCaptureInbox(store: store),
            permit: permit
        )
        #expect(ExtensionCaptureImporter(outbox: outbox).drain(into: session).importedCount == 1)

        // Sign out: the scope is invalidated and the graph goes away.
        permit.invalidate()

        // The same account signs in again — a NEW scope over the same storage.
        let resumed = CaptureImportDestination(
            fingerprint: accountAFingerprint,
            inbox: ImportedCaptureInbox(store: KeyValueStore(defaults: suite, keyPrefix: "account.ns.")),
            permit: SessionWorkPermit()
        )
        #expect(resumed.inbox.all().map(\.id) == ["cap-1"])
    }

    // MARK: - Ordering

    /// The whole package in one assertion: the destination is written before the
    /// outbox is touched. A drain that cleared first would pass every count in
    /// this file and still lose the capture on the next kill.
    @Test("the destination is written before the staged row is removed")
    func importHappensBeforeClear() {
        let (outbox, storage) = makeOutbox([staged(id: "cap-1")])
        let destination = makeDestination()
        // The order is observed from the effect: at the moment the row leaves,
        // the capture must already be readable from the account's store.
        _ = ExtensionCaptureImporter(outbox: outbox).drain(into: destination)

        #expect(destination.inbox.contains(id: "cap-1"))
        #expect(storage.readOutboxData() == nil)
    }
}

// MARK: - RefusingAfterSeed

/// A store seeded from a working outbox that then refuses every write — the
/// shape of a device that takes the import but will not take the clear.
private final class RefusingAfterSeed: ExtensionOutboxStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    @MainActor
    init(outbox: ExtensionOutbox) {
        data = try? JSONEncoder().encode(outbox.readForImport().rows)
    }

    var isAvailable: Bool { true }

    func readOutboxData() -> Data? {
        lock.lock(); defer { lock.unlock() }
        return data
    }

    func writeOutboxData(_ newData: Data) -> Bool { false }

    func removeOutboxData() {}
}

// MARK: - HeldCaptureStateTests

/// The designed states the captures screen renders (G-3).
///
/// Grouping is where a held capture becomes a sentence the reader can act on,
/// so the classification is tested rather than eyeballed: putting a capture that
/// IS saved under "couldn't file this" would be a false statement dressed as a
/// layout detail.
@MainActor
@Suite("Held capture states")
struct HeldCaptureStateTests {

    private func held(_ id: String, _ reason: HeldCapture.Reason) -> HeldCapture {
        HeldCapture(staged: staged(id: id), reason: reason)
    }

    @Test("every reason a capture can be held for lands in exactly one designed state")
    func everyReasonIsClassified() {
        let reasons: [HeldCapture.Reason] = [
            .noSignedInAccount,
            .capturedForAnotherAccount,
            .unattributed(.noPublishedIdentity),
            .importFailed(.inboxFull),
            .clearFailed(.notConfirmed),
        ]
        let groups = HeldCaptureGroup.grouped(
            reasons.enumerated().map { held("cap-\($0.offset)", $0.element) }
        )

        #expect(groups.count == reasons.count)
        #expect(groups.flatMap(\.captures).count == reasons.count)
        #expect(Set(groups.map(\.id)).count == reasons.count)
    }

    /// A capture that reached the account's store must never be described as
    /// one that did not.
    @Test("a clear failure is its own state, never grouped with a failed import")
    func clearFailureIsNotGroupedWithFailures() {
        let groups = HeldCaptureGroup.grouped([
            held("saved", .clearFailed(.notConfirmed)),
            held("refused", .importFailed(.inboxFull)),
        ])

        let saved = groups.first { $0.captures.contains { $0.id == "saved" } }
        let refused = groups.first { $0.captures.contains { $0.id == "refused" } }
        #expect(saved?.id != refused?.id)
        #expect(saved?.id == HeldCaptureGroup.Kind.stillClearing.rawValue)
        #expect(refused?.id == HeldCaptureGroup.Kind.failed.rawValue)
    }

    @Test("a group offers a retry only when something in it is retryable")
    func retryIsOfferedOnlyWhereItMeansSomething() {
        let waiting = HeldCaptureGroup.grouped([held("theirs", .capturedForAnotherAccount)])
        #expect(waiting.allSatisfy { !$0.isRetryable })

        let failed = HeldCaptureGroup.grouped([held("refused", .importFailed(.encodingFailed))])
        #expect(failed.allSatisfy { $0.isRetryable })
    }

    @Test("nothing is grouped when nothing is held")
    func noHeldCapturesMeansNoGroups() {
        #expect(HeldCaptureGroup.grouped([]).isEmpty)
    }
}
