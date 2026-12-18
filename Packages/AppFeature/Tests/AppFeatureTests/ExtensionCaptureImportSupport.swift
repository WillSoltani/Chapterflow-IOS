import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

// MARK: - Fakes

/// An outbox store that behaves like a real one, including on a bad day.
final class ImportFakeStorage: ExtensionOutboxStorage, @unchecked Sendable {
    enum Behavior {
        case keeps
        /// Reports the write as not persisted.
        case refuses
        /// This process cannot address the App Group at all. It used to be
        /// missing from this fake — `isAvailable` was hardcoded `true` — which
        /// is why no test here ever drove the drain against a store it could
        /// not open, and why the drain reported one as an empty outbox.
        case unavailable
    }

    private let lock = NSLock()
    private var data: Data?
    private var accesses = 0
    private let behavior: Behavior

    init(_ behavior: Behavior = .keeps) { self.behavior = behavior }

    var isAvailable: Bool { behavior != .unavailable }

    /// Reads, writes and removals, counted. The drain's cost ceiling is
    /// measured from here rather than asserted in prose.
    var accessCount: Int {
        lock.lock(); defer { lock.unlock() }
        return accesses
    }

    func resetCounts() {
        lock.lock(); defer { lock.unlock() }
        accesses = 0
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

let accountAFingerprint = String(repeating: "a", count: 64)
let accountBFingerprint = String(repeating: "b", count: 64)

func staged(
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
func makeDestination(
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
func makeOutbox(
    _ rows: [PendingExtensionItem],
    behavior: ImportFakeStorage.Behavior = .keeps
) -> (ExtensionOutbox, ImportFakeStorage) {
    let storage = ImportFakeStorage(behavior)
    let outbox = ExtensionOutbox(storage: storage)
    for row in rows { #expect(outbox.commit(row) == .committed) }
    return (outbox, storage)
}

// MARK: - RefusingAfterSeed

/// A store seeded from a working outbox that then refuses every write — the
/// shape of a device that takes the import but will not take the clear.
final class RefusingAfterSeed: ExtensionOutboxStorage, @unchecked Sendable {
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
