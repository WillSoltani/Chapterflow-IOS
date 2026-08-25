import Foundation
import Testing
@testable import Persistence

/// What a confirmed commit means on THIS side of the App Group.
///
/// The same claim `SharedExtensionKitTests/OutboxConfirmationTests` makes about
/// the writer the extensions ship: a row that comes back out of the store
/// different from the one that went in is not a save, whichever field differs.
/// The two implementations are separate source trees that cannot share a type,
/// so the guarantee is proved twice, by execution, on both.
@Suite("Extension outbox confirmation")
struct ExtensionOutboxConfirmationTests {

    // MARK: - A store that hands back a different row

    /// Keeps the write and returns the row with one field changed — a payload
    /// rewritten underneath the writer, a partial write, a decode that
    /// recovered something other than what was staged.
    private final class MangledReadbackStorage: ExtensionOutboxStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var storedData: Data?
        private let mangle: @Sendable (PendingExtensionItem) -> PendingExtensionItem

        init(mangle: @escaping @Sendable (PendingExtensionItem) -> PendingExtensionItem) {
            self.mangle = mangle
        }

        var isAvailable: Bool { true }

        func readOutboxData() -> Data? {
            lock.lock(); defer { lock.unlock() }
            guard let storedData else { return nil }
            guard let rows = try? JSONDecoder().decode(
                [PendingExtensionItem].self, from: storedData
            ) else { return storedData }
            return try? JSONEncoder().encode(rows.map(mangle))
        }

        func writeOutboxData(_ newData: Data) -> Bool {
            lock.lock(); defer { lock.unlock() }
            storedData = newData
            return true
        }

        func removeOutboxData() {
            lock.lock(); defer { lock.unlock() }
            storedData = nil
        }
    }

    // MARK: - Fields

    private struct FieldMangle: Sendable {
        let key: PendingExtensionItem.CodingKeys
        let apply: @Sendable (PendingExtensionItem) -> PendingExtensionItem
    }

    /// A mangle for every field the row carries — the completeness of this list
    /// is asserted below, so a new field fails this suite until a commit is
    /// proved to confirm it.
    private static let mangles: [FieldMangle] = [
        FieldMangle(key: .id) { var row = $0; row.id = "some-other-capture"; return row },
        FieldMangle(key: .kind) { var row = $0; row.kind = .link; return row },
        FieldMangle(key: .text) { var row = $0; row.text += " (and something else)"; return row },
        FieldMangle(key: .userNote) { var row = $0; row.userNote = "a note nobody wrote"; return row },
        FieldMangle(key: .sourceTitle) { var row = $0; row.sourceTitle = "Another article"; return row },
        FieldMangle(key: .sourceURL) { var row = $0; row.sourceURL = "https://example.com/other"; return row },
        FieldMangle(key: .createdAt) {
            var row = $0
            row.createdAt = row.createdAt.addingTimeInterval(3600)
            return row
        },
        FieldMangle(key: .schemaVersion) {
            var row = $0
            row.schemaVersion = ExtensionCaptureSchema.legacyVersion
            return row
        },
        FieldMangle(key: .attribution) {
            var row = $0
            row.attribution = .unattributed(.noPublishedIdentity)
            return row
        },
    ]

    private func item(
        createdAt: Date = Date(timeIntervalSinceReferenceDate: 760_000_000)
    ) -> PendingExtensionItem {
        PendingExtensionItem(
            id: "capture-1",
            kind: .text,
            text: "the paragraph the reader kept",
            userNote: "why this matters",
            sourceTitle: "An article",
            sourceURL: "https://example.com/article",
            createdAt: createdAt,
            attribution: .account(fingerprint: AccountFingerprint.of(accountSubject: "subject-a"))
        )
    }

    // MARK: - Guards

    @Test("the mangled-field list covers every field a staged row carries")
    func mangleListIsComplete() {
        let covered = Set(Self.mangles.map(\.key.stringValue))
        let all = Set(PendingExtensionItem.CodingKeys.allCases.map(\.stringValue))
        #expect(covered == all)
        #expect(Self.mangles.count == PendingExtensionItem.CodingKeys.allCases.count)
    }

    @Test("a row that comes back changed in any field is not a save")
    func anyChangedFieldRefusesTheCommit() {
        for mangle in Self.mangles {
            let outbox = ExtensionOutbox(storage: MangledReadbackStorage(mangle: mangle.apply))
            let outcome = outbox.commit(item())

            #expect(
                outcome == .notCommitted(.notReadableBack),
                """
                A store that changed `\(mangle.key.stringValue)` between the write and \
                the read-back returned \(outcome). A caller would report a save for a \
                row that is not the one that was captured.
                """
            )
            #expect(outcome != .committed, "claimed a save on a changed \(mangle.key.stringValue)")
        }
    }

    @Test("an untouched row still confirms through the same store")
    func untouchedRowStillCommits() {
        let outbox = ExtensionOutbox(storage: MangledReadbackStorage { $0 })

        #expect(outbox.commit(item()) == .committed)
    }

    /// The confirm check now compares the instant the capture was stamped with,
    /// which a real capture takes from `Date()` rather than from a round
    /// number. If that did not survive the encode and decode a commit puts it
    /// through, every real save would report itself refused.
    ///
    /// Run over the storage seam, and with the store that decodes and re-encodes
    /// what it holds, so every iteration puts the stamp through the same JSON
    /// round trip a device does. The property is about `Date` surviving that
    /// round trip and nothing else: driving 200 iterations through 200 real
    /// `UserDefaults` suites made it depend on whether the host can persist a
    /// preferences domain, so a machine whose preferences daemon stopped taking
    /// suite writes reported 200 lossy timestamps instead of one unusable host.
    /// Whether the real suite round-trips at all is asked directly, once, in
    /// `AppGroupOutboxStorageTests`.
    @Test("a capture stamped with an arbitrary instant still confirms")
    func arbitraryTimestampsRoundTrip() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let stamp = Date(
                timeIntervalSinceReferenceDate: Double.random(in: 0...2_000_000_000,
                                                              using: &generator)
            )
            let outbox = ExtensionOutbox(storage: MangledReadbackStorage { $0 })
            #expect(
                outbox.commit(item(createdAt: stamp)) == .committed,
                "a capture stamped \(stamp.timeIntervalSinceReferenceDate) did not confirm"
            )
        }
        // And the instant a real capture is stamped with.
        let outbox = ExtensionOutbox(storage: MangledReadbackStorage { $0 })
        #expect(outbox.commit(item(createdAt: Date())) == .committed)
    }
}
