import Foundation
import Testing
@testable import Persistence

/// What a retry of a capture is allowed to say.
///
/// The same claim `SharedExtensionKitTests/OutboxRetryTests` makes about the
/// writer the extensions ship. A commit takes the write BEFORE it can confirm
/// it, so a refusal always leaves the row in the store; a second attempt that
/// answered on the row's presence reported the save the first attempt had just
/// declined, with nothing re-checked and the bad row left where it was. The
/// guarantee is proved twice, by execution, on both trees. There is no
/// short-circuit left on either: a restaged capture replaces its row by id and
/// runs the whole write-and-confirm path.
@Suite("Extension outbox retry")
struct ExtensionOutboxRetryTests {

    // MARK: - Stores

    /// Keeps the write and hands back the row with one field changed.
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

    /// A store whose FIRST write is torn and every write after it is kept
    /// whole — the shape a half-applied write leaves behind: a row still under
    /// the capture's id, holding less than the capture.
    private final class TearingOnceStorage: ExtensionOutboxStorage, @unchecked Sendable {
        private let lock = NSLock()
        private var storedData: Data?
        private var hasTorn = false

        var isAvailable: Bool { true }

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
                  let rows = try? JSONDecoder().decode([PendingExtensionItem].self, from: newData),
                  let torn = try? JSONEncoder().encode(rows.map(Self.tear))
            else {
                storedData = newData
                return true
            }
            storedData = torn
            return true
        }

        func removeOutboxData() {
            lock.lock(); defer { lock.unlock() }
            storedData = nil
        }

        /// A row that kept its identity and lost the tail of its text.
        static func tear(_ row: PendingExtensionItem) -> PendingExtensionItem {
            var torn = row
            torn.text = String(row.text.dropLast())
            return torn
        }
    }

    private func item() -> PendingExtensionItem {
        PendingExtensionItem(
            id: "capture-1",
            kind: .text,
            text: "the paragraph the reader kept",
            userNote: "why this matters",
            sourceTitle: "An article",
            sourceURL: "https://example.com/article",
            createdAt: Date(timeIntervalSinceReferenceDate: 760_000_000),
            attribution: .account(fingerprint: AccountFingerprint.of(accountSubject: "subject-a"))
        )
    }

    // MARK: - The sequence

    @Test("a retry does not claim the save the confirmation had just refused")
    func retryAfterARefusedConfirmationIsNotASave() {
        let outbox = ExtensionOutbox(storage: MangledReadbackStorage { row in
            var mangled = row
            mangled.text += " (and something else)"
            return mangled
        })
        let row = item()

        #expect(outbox.commit(row) == .notCommitted(.notReadableBack))

        let retry = outbox.commit(row)

        #expect(
            retry == .notCommitted(.notReadableBack),
            """
            The first attempt refused because the store handed back a row that was not \
            the capture. The retry returned \(retry): a caller would report a save for \
            the row that could not be confirmed a moment earlier.
            """
        )
        #expect(retry != .alreadyCommitted, "a retry claimed a save the confirm had refused")
        #expect(retry != .committed, "a retry claimed a save the confirm had refused")
    }

    @Test("a retry repairs the torn row the refused attempt left behind")
    func retryRepairsTheTornRow() throws {
        let storage = TearingOnceStorage()
        let outbox = ExtensionOutbox(storage: storage)
        let row = item()

        #expect(outbox.commit(row) == .notCommitted(.notReadableBack))
        let tornBytes = try #require(storage.currentData)
        let torn = try JSONDecoder().decode([PendingExtensionItem].self, from: tornBytes)
        #expect(torn.count == 1)
        #expect(torn[0].id == row.id, "the torn row is under the capture's id")
        #expect(torn[0] != row, "the torn row is not the capture")

        let retry = outbox.commit(row)

        #expect(
            retry == .alreadyCommitted,
            "the store keeps writes whole now; the retry returned \(retry)"
        )
        #expect(
            outbox.readAll() == [row],
            "the retry reported on the outbox without repairing it: \(outbox.readAll())"
        )
    }

    @Test("a retry over a row that confirms reports it staged, once")
    func retryOverAConfirmingRowIsAlreadyCommitted() {
        let outbox = ExtensionOutbox(storage: MangledReadbackStorage { $0 })
        let row = item()

        #expect(outbox.commit(row) == .committed)
        #expect(outbox.commit(row) == .alreadyCommitted)
        #expect(outbox.readAll() == [row])
    }
}
