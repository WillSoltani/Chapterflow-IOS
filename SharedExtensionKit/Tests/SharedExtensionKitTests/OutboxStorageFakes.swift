import Foundation
@testable import SharedExtensionKit

// MARK: - Fakes
//
// Stores that behave the way an App Group suite behaves on a device having a
// bad day. None of these states is reachable through `UserDefaults` from a
// test, which is why the shipping writer takes a storage seam at all.

/// A store that keeps what it is given, and counts what it was asked to do.
final class RecordingOutboxStorage: ExtensionOutboxStorage {
    enum Behavior {
        /// Keeps what it is given.
        case keeps
        /// Reports the write as persisted and keeps nothing — the shape of a
        /// suite that accepted a `set` and was killed before the flush.
        case acceptsAndLoses
        /// Reports the write as not persisted.
        case refuses
        /// Cannot be addressed at all.
        case unavailable
    }

    private let lock = NSLock()
    private var storedData: Data?
    private let behavior: Behavior
    private var writes = 0

    init(_ behavior: Behavior = .keeps, seeded: Data? = nil) {
        self.behavior = behavior
        self.storedData = seeded
    }

    var isAvailable: Bool { behavior != .unavailable }

    /// How many times the writer asked the store to persist a payload.
    var writeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return writes
    }

    /// The bytes the store is holding right now.
    var currentData: Data? {
        lock.lock(); defer { lock.unlock() }
        return storedData
    }

    func readOutboxData() -> Data? {
        lock.lock(); defer { lock.unlock() }
        return storedData
    }

    func writeOutboxData(_ newData: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        writes += 1
        switch behavior {
        case .keeps: storedData = newData; return true
        case .acceptsAndLoses: return true
        case .refuses: return false
        case .unavailable: return false
        }
    }
}

/// A store that keeps the write and hands back a DIFFERENT row under the same
/// id — a payload rewritten underneath the extension, a partially applied
/// write, a decode that recovered something other than what was staged.
///
/// This is the shape the two implementations disagreed about: the extension's
/// confirm check compared a staged row's text and attribution, the Persistence
/// one compared five fields, and the textual drift guard between them could not
/// see the difference.
final class MangledReadbackStorage: ExtensionOutboxStorage {
    private let lock = NSLock()
    private var storedData: Data?
    private let mangle: (ExtensionItem) -> ExtensionItem

    init(mangle: @escaping (ExtensionItem) -> ExtensionItem) {
        self.mangle = mangle
    }

    var isAvailable: Bool { true }

    func readOutboxData() -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let storedData else { return nil }
        guard let rows = try? JSONDecoder().decode([ExtensionItem].self, from: storedData) else {
            return storedData
        }
        return try? JSONEncoder().encode(rows.map(mangle))
    }

    func writeOutboxData(_ newData: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        storedData = newData
        return true
    }
}

// MARK: - Rows

enum StagedRowFixture {

    static let fingerprint = String(repeating: "a1b2c3d4", count: 8)

    /// A capture with every field populated, so a mangled field is always a
    /// visible difference rather than a nil staying nil.
    static func item(
        id: String = "capture-1",
        text: String = "the paragraph the reader kept",
        createdAt: Date = Date(timeIntervalSinceReferenceDate: 760_000_000)
    ) -> ExtensionItem {
        ExtensionItem(
            id: id,
            kind: .text,
            text: text,
            userNote: "why this matters",
            sourceTitle: "An article",
            sourceURL: "https://example.com/article",
            createdAt: createdAt,
            attribution: .account(fingerprint: fingerprint)
        )
    }

    /// The rows a store is holding, decoded with the shipping type.
    static func rows(in storage: RecordingOutboxStorage) -> [ExtensionItem]? {
        guard let data = storage.currentData else { return nil }
        return try? JSONDecoder().decode([ExtensionItem].self, from: data)
    }
}

/// A store whose FIRST write is torn and every write after it is kept whole.
///
/// The shape a half-applied write leaves behind: a row still under the
/// capture's id, holding less than the capture. The reader is correctly told
/// that attempt was not a save — the fragment is not what they captured — and
/// the retry is the only thing that can put the row right. A retry that reads
/// the fragment's PRESENCE as a save leaves it there forever.
final class TearingOnceStorage: ExtensionOutboxStorage {
    private let lock = NSLock()
    private var storedData: Data?
    private var hasTorn = false

    var isAvailable: Bool { true }

    /// The bytes the store is holding right now.
    var currentData: Data? {
        lock.lock(); defer { lock.unlock() }
        return storedData
    }

    func readOutboxData() -> Data? {
        lock.lock(); defer { lock.unlock() }
        return storedData
    }

    func writeOutboxData(_ newData: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        defer { hasTorn = true }
        guard !hasTorn,
              let rows = try? JSONDecoder().decode([ExtensionItem].self, from: newData),
              let torn = try? JSONEncoder().encode(rows.map(Self.tear))
        else {
            storedData = newData
            return true
        }
        storedData = torn
        return true
    }

    /// A row that kept its identity and lost the tail of its text.
    static func tear(_ row: ExtensionItem) -> ExtensionItem {
        var torn = row
        torn.text = String(row.text.dropLast())
        return torn
    }
}

extension StagedRowFixture {
    /// The rows a store's raw bytes decode to, for stores that are not
    /// ``RecordingOutboxStorage``.
    static func rows(inBytes data: Data?) -> [ExtensionItem]? {
        guard let data else { return nil }
        return try? JSONDecoder().decode([ExtensionItem].self, from: data)
    }
}
