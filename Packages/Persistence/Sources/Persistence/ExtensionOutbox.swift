import Foundation

/// Reads and writes ``PendingExtensionItem`` values in the App Group `UserDefaults`.
///
/// **Writers** — Share Extension and Action Extension — call ``commit(_:)`` from
/// their extension process to stage a capture. The returned
/// ``ExtensionCaptureCommit`` is the only ground on which an extension may tell
/// the reader the capture was saved: it is `committed` when, and only when, a
/// fresh read of the persisted store found the row.
///
/// **Reader** — the main app — calls ``readForImport()``, places each row in the
/// signed-in account's store, and calls ``removeImported(id:)`` for each one it
/// confirmed. Import BEFORE clear, one row at a time: a row is dropped only on
/// evidence that its capture reached a destination, so a kill or a refusal
/// leaves the capture owed rather than gone.
///
/// **RF4 compliance**: No SwiftData store is opened.  The entire outbox lives in App
/// Group `UserDefaults`, which is safe for extension processes to access concurrently
/// with the main app.
///
/// **Thread safety**: Individual `UserDefaults` reads and writes are thread-safe.
/// The append-then-read pattern is NOT atomic, but the only writer is the extension
/// process and the only reader is the main app process — concurrent access is therefore
/// extremely rare in practice. `@unchecked Sendable` mirrors the same pattern used
/// by ``SharedStateReader``.
public struct ExtensionOutbox: @unchecked Sendable {

    /// The `UserDefaults` key under which the JSON-encoded item array is stored.
    public static let outboxKey = "extension.outbox"

    private let storage: any ExtensionOutboxStorage

    /// Creates an outbox backed by the given App Group suite name.
    ///
    /// Pass `nil` (or omit the argument) to use ``AppGroup/identifier``.
    /// Pass a custom string in tests to use an isolated `UserDefaults` instance.
    public init(suiteName: String? = nil) {
        self.storage = AppGroupOutboxStorage(suiteName: suiteName ?? AppGroup.identifier)
    }

    /// Creates an outbox over an arbitrary store — the seam a test uses to make
    /// the store drop, truncate, or refuse a write.
    public init(storage: any ExtensionOutboxStorage) {
        self.storage = storage
    }

    // MARK: - Extension-side API

    /// Stages `item` and reports whether a read of the store found it there.
    ///
    /// The steps are in this order on purpose. The row is sized before anything
    /// is written, because an extension's memory allowance is small and a
    /// capture that cannot fit must be refused whole rather than shortened
    /// behind the reader's back. The id is the unit of work, so a second tap on
    /// one capture replaces its staged row rather than staging a second one —
    /// but it is still written and still confirmed, because a row found already
    /// staged is not evidence that anything was kept. And the write is
    /// confirmed by reading the store again: a `set` that returned is not
    /// evidence either, and the extension is about to dismiss.
    public func commit(_ item: PendingExtensionItem) -> ExtensionCaptureCommit {
        guard storage.isAvailable else { return .notCommitted(.sharedStorageUnavailable) }

        let encoder = JSONEncoder()
        guard let rowData = try? encoder.encode(item) else {
            return .notCommitted(.encodingFailed)
        }
        guard rowData.count <= ExtensionCaptureLimits.maxRowBytes else {
            return .notCommitted(.captureTooLarge)
        }

        // Read what is staged with the strict reader, not the lenient one. A
        // commit rewrites the WHOLE payload, so rows it could not decode would
        // be rewritten away — captures somebody was already told were saved,
        // gone, while this call went on to report the new one as kept. Refuse
        // instead: nothing is written and the caller says so.
        var items: [PendingExtensionItem]
        switch readStagedRows() {
        case .unreadable: return .notCommitted(.stagedRowsUnreadable)
        case .rows(let staged): items = staged
        }
        // A row already staged under this id is NOT, by itself, a save, and
        // this used to return `.alreadyCommitted` on the strength of finding
        // one. A commit takes the write BEFORE it can confirm it, so every
        // refusal leaves its row in the store — and on a host that would not
        // keep the write, it leaves it where only this process can see it. A
        // second attempt then found the row, skipped both the write and the
        // confirm that had just refused, and reported a save for a capture no
        // other process will ever read.
        //
        // So there is no short-circuit: a restaged capture runs the whole
        // path, write then confirm, and is told the same truth a first attempt
        // is told. The id is the unit of work, so it REPLACES the staged row
        // rather than staging a second one — which is also what repairs a torn
        // row a refused attempt left behind, instead of stepping over it.
        let restagedIndex = items.firstIndex(where: { $0.id == item.id })
        if let restagedIndex {
            items[restagedIndex] = item
        } else {
            guard items.count < ExtensionCaptureLimits.maxStagedRows else {
                return .notCommitted(.outboxFull)
            }
            items.append(item)
        }

        guard let payload = try? encoder.encode(items) else {
            return .notCommitted(.encodingFailed)
        }
        // The bound on what this process must hold, measured on the bytes it is
        // about to write rather than inferred from a row count.
        guard payload.count <= ExtensionCaptureLimits.maxOutboxBytes else {
            return .notCommitted(.outboxTooLarge)
        }
        guard storage.writeOutboxData(payload) else { return .notCommitted(.notReadableBack) }

        // Confirm from the store, not from the return of the write. See
        // ``AppGroupOutboxStorage`` for exactly what that establishes.
        //
        // The WHOLE row, not a chosen few of its fields. A field list has to be
        // remembered every time the row grows, and it was not: this compared
        // five fields while the extension mirror compared two, and neither
        // confirmed `sourceTitle`, `createdAt` or `schemaVersion` at all.
        // Comparing the row itself confirms a new field the day it is added.
        guard case .rows(let confirmed) = readStagedRows(),
              let stored = confirmed.first(where: { $0.id == item.id }),
              stored == item
        else {
            return .notCommitted(.notReadableBack)
        }
        // `alreadyCommitted` is what a restage is, and it is now said only
        // after this attempt wrote and confirmed the row — not because one was
        // found already staged.
        return restagedIndex == nil ? .committed : .alreadyCommitted
    }

    /// What the outbox key holds right now.
    ///
    /// Separate from ``readAll()`` because the two callers want opposite things
    /// from a payload this build cannot decode. A reader draining the outbox
    /// degrades to nothing; a WRITER about to rewrite the payload must not,
    /// because rewriting it is what destroys the rows.
    enum StagedRows {
        /// The rows the payload decoded to. An outbox that was never written is
        /// `.rows([])` — never written and empty are the same thing here.
        case rows([PendingExtensionItem])
        /// Bytes are stored that this build could not decode. NOT empty.
        case unreadable
    }

    /// Reads the staged rows, keeping "undecodable" apart from "none".
    func readStagedRows() -> StagedRows {
        guard let data = storage.readOutboxData() else { return .rows([]) }
        guard let rows = try? JSONDecoder().decode([PendingExtensionItem].self, from: data) else {
            return .unreadable
        }
        return .rows(rows)
    }

    /// Stages `item`, discarding the outcome.
    ///
    /// Retained for call sites whose subject is the presence of a row rather
    /// than the truth told about it. A user-facing caller must use
    /// ``commit(_:)`` — this one cannot tell anybody the write failed.
    public func write(_ item: PendingExtensionItem) {
        _ = commit(item)
    }

    // MARK: - Main-app-side API

    /// Returns all pending items in insertion order.
    ///
    /// Returns an empty array if the outbox has never been written or holds a
    /// payload this build cannot decode. That leniency is for READING only: a
    /// caller that is about to rewrite the payload must use ``readStagedRows()``
    /// and refuse, or it will overwrite rows it could not see.
    public func readAll() -> [PendingExtensionItem] {
        switch readStagedRows() {
        case .rows(let rows): return rows
        case .unreadable: return []
        }
    }

    /// Removes all items from the outbox.
    ///
    /// Erases the whole payload, imported rows and unimportable ones alike, so
    /// it is NOT how a drain clears what it placed — see ``removeImported(id:)``.
    /// It remains for the callers whose subject is the key itself: an account
    /// erasure, and a test resetting a suite.
    public func clear() {
        storage.removeOutboxData()
    }

    // MARK: - Import seam

    /// What the app found staged, with the rows it could not read counted
    /// rather than dropped.
    ///
    /// ``readAll()`` answers the same question with one word missing: a payload
    /// it cannot decode and an outbox nobody ever wrote both come back empty. An
    /// importer may not treat those as the same thing. A row it cannot decode is
    /// somebody's capture that this build cannot place, and the honest handling
    /// is to hold it, count it, and say so — never to rewrite the payload
    /// without it.
    public struct StagedCaptures: Sendable, Equatable {
        /// The rows this build decoded, in staged order.
        public let rows: [PendingExtensionItem]
        /// Elements present in the payload that did not decode into a capture.
        /// Held in place; quarantined, not discarded.
        public let unreadableRowCount: Int
        /// The whole payload is bytes this build cannot walk as a JSON array.
        /// Nothing can be read from it and nothing may be written over it.
        public let payloadIsUnreadable: Bool
        /// This process cannot address the App Group at all, so NOTHING was
        /// read — not the rows, not their absence.
        ///
        /// The third state, and the one whose absence made the other two a lie.
        /// ``removeImported(id:)`` has always refused an unaddressable store
        /// with ``RowRemovalRefusal/sharedStorageUnavailable``; the read path
        /// answered the same store with `rows: []`, which an importer cannot
        /// tell from an outbox nobody ever wrote. A reader who was told "Saved"
        /// by the share sheet minutes earlier would then be shown "Nothing
        /// captured yet" — the exact unknown-reported-as-empty failure this
        /// type exists to prevent.
        public let storageIsUnavailable: Bool

        public init(
            rows: [PendingExtensionItem],
            unreadableRowCount: Int,
            payloadIsUnreadable: Bool,
            storageIsUnavailable: Bool = false
        ) {
            self.rows = rows
            self.unreadableRowCount = unreadableRowCount
            self.payloadIsUnreadable = payloadIsUnreadable
            self.storageIsUnavailable = storageIsUnavailable
        }

        /// Whether anything is staged that this build could not place — the
        /// reader is owed a visible account of these.
        public var hasQuarantinedRows: Bool {
            unreadableRowCount > 0 || payloadIsUnreadable
        }

        /// Whether this read answered nothing at all. An importer may not treat
        /// it as an empty outbox, and a caller may not rewrite what it could
        /// not read.
        public var isUnanswerable: Bool { storageIsUnavailable }
    }

    /// Why one row could not be dropped after its import committed.
    public enum RowRemovalRefusal: String, Sendable, Equatable, CaseIterable {
        /// This process cannot address the App Group at all.
        case sharedStorageUnavailable
        /// The payload is not a JSON array this build can walk. Rewriting it
        /// would destroy every row in it, so nothing is written.
        case payloadUnreadable
        /// The remaining rows could not be re-encoded.
        case encodingFailed
        /// The store took the write and a re-read still finds the row, or finds
        /// a sibling row gone. Either way the removal did not happen as asked.
        case notConfirmed
    }

    /// What ``removeImported(id:)`` did.
    public enum RowRemoval: Sendable, Equatable {
        /// The row is gone and a re-read confirmed it, with every sibling row
        /// still present.
        case removed
        /// No row with that id is staged. A drain that already removed it and
        /// was killed before it could say so lands here on the next pass.
        case notStaged
        /// Nothing was removed, for this reason. The row is still owed.
        case refused(RowRemovalRefusal)
    }

    /// Reads the staged rows for import, keeping "undecodable" and
    /// "unaddressable" apart from "none".
    public func readForImport() -> StagedCaptures {
        // Asked BEFORE the payload, because a store this process cannot open
        // returns no bytes for the same reason an empty one does, and the two
        // answers mean opposite things to an importer.
        guard storage.isAvailable else {
            return StagedCaptures(
                rows: [],
                unreadableRowCount: 0,
                payloadIsUnreadable: false,
                storageIsUnavailable: true
            )
        }
        return Self.stagedCaptures(in: storage.readOutboxData())
    }

    /// The same read, over raw payload bytes.
    ///
    /// For a caller that holds the App Group suite itself rather than an
    /// ``ExtensionOutboxStorage`` — the account erasure — so it reads the staged
    /// rows by the one rule this file states rather than by a second copy of it.
    /// A `nil` payload is an outbox nobody ever wrote, which IS empty; a caller
    /// that cannot address the store at all must not reach this at all.
    static func stagedCaptures(in data: Data?) -> StagedCaptures {
        guard let data else {
            return StagedCaptures(rows: [], unreadableRowCount: 0, payloadIsUnreadable: false)
        }
        guard let elements = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return StagedCaptures(rows: [], unreadableRowCount: 0, payloadIsUnreadable: true)
        }
        var rows: [PendingExtensionItem] = []
        var unreadable = 0
        for element in elements {
            if let row = decodeRow(element) {
                rows.append(row)
            } else {
                unreadable += 1
            }
        }
        return StagedCaptures(
            rows: rows,
            unreadableRowCount: unreadable,
            payloadIsUnreadable: false
        )
    }

    /// Drops exactly the row `id` names, and confirms the drop by re-reading.
    ///
    /// This is the second half of an import and it runs only after the first
    /// half committed. The order — import, confirm, then remove — is what makes
    /// a kill survivable: a process that dies before this call leaves the row
    /// staged and the next open imports it again, which is safe because the
    /// destination is keyed by the capture id and refuses a second copy.
    ///
    /// Every element the payload holds that this build could NOT decode is
    /// carried across verbatim. That is the whole reason this works on the raw
    /// JSON rather than on decoded rows: re-encoding `[PendingExtensionItem]`
    /// would quietly delete somebody else's capture that a newer build wrote,
    /// while reporting a clean removal.
    public func removeImported(id: String) -> RowRemoval {
        removeImported(ids: [id])[id] ?? .refused(.notConfirmed)
    }

    /// Drops every row `ids` names in ONE rewrite, and confirms the drop by one
    /// re-read.
    ///
    /// Same contract as ``removeImported(id:)``, answered per id, and it exists
    /// for a cost reason rather than a convenience one. Removing rows one at a
    /// time parsed the payload, re-serialised it, and parsed it again PER ROW —
    /// three passes over up to ``ExtensionCaptureLimits/maxOutboxBytes`` for
    /// each of up to ``ExtensionCaptureLimits/maxStagedRows`` captures, on the
    /// main actor, during a foreground transition. This is three passes for the
    /// whole batch, whatever its size.
    ///
    /// The order the drain uses is unchanged and is what makes a kill
    /// survivable: every id handed here has already been confirmed present in
    /// the account's own store, so a process that dies before the rewrite
    /// leaves those rows staged and the next open re-imports them into a
    /// destination that refuses a second copy.
    public func removeImported(ids: [String]) -> [String: RowRemoval] {
        let requested = Set(ids)
        guard !requested.isEmpty else { return [:] }
        func refuseAll(_ refusal: RowRemovalRefusal) -> [String: RowRemoval] {
            Dictionary(uniqueKeysWithValues: requested.map { ($0, RowRemoval.refused(refusal)) })
        }
        guard storage.isAvailable else { return refuseAll(.sharedStorageUnavailable) }
        guard let elements = stagedElements() else { return refuseAll(.payloadUnreadable) }

        var kept: [Any] = []
        var keptIDs: [String] = []
        var dropped: Set<String> = []
        for element in elements {
            let row = Self.decodeRow(element)
            if let row, requested.contains(row.id) {
                dropped.insert(row.id)
                continue
            }
            if let row { keptIDs.append(row.id) }
            kept.append(element)
        }

        var outcome: [String: RowRemoval] = [:]
        for id in requested where !dropped.contains(id) { outcome[id] = .notStaged }
        guard !dropped.isEmpty else { return outcome }

        func refuseDropped(_ refusal: RowRemovalRefusal) -> [String: RowRemoval] {
            for id in dropped { outcome[id] = .refused(refusal) }
            return outcome
        }
        if kept.isEmpty {
            storage.removeOutboxData()
        } else {
            guard let payload = try? JSONSerialization.data(withJSONObject: kept) else {
                return refuseDropped(.encodingFailed)
            }
            guard storage.writeOutboxData(payload) else { return refuseDropped(.notConfirmed) }
        }

        // Confirm from the store. Absence of each removed row is half of it; the
        // other half is that nothing else went with it — measured once for the
        // whole batch, which is the same evidence the per-row path gathered.
        let after = readForImport()
        guard !after.payloadIsUnreadable,
              !after.storageIsUnavailable,
              keptIDs.allSatisfy({ keptID in after.rows.contains { $0.id == keptID } })
        else {
            return refuseDropped(.notConfirmed)
        }
        let remaining = Set(after.rows.map(\.id))
        for id in dropped {
            outcome[id] = remaining.contains(id) ? .refused(.notConfirmed) : .removed
        }
        return outcome
    }

    // MARK: - Account erasure seam

    /// What ``purgeRows(attributedTo:sessionWindows:at:)`` did.
    public enum AttributedRowPurge: Sendable, Equatable {
        /// A re-read found no row the account claims (stamped for it, or
        /// unattributed inside one of its session windows). Rows stamped for
        /// ANOTHER account, and unattributed rows outside the account's
        /// windows, are still staged — they are not this account's to destroy.
        case purged
        /// Nothing was removed, for this reason. The account's rows are still
        /// staged and the erasure that asked is not complete.
        case refused(RowRemovalRefusal)
    }

    /// Removes the rows the erased account claims: those stamped for
    /// `fingerprint`, and the unattributed rows staged inside one of its
    /// capture session windows and inside no other account's (CL-029; the rule is
    /// ``StagedCapturePurge/ErasedAccount/claims(_:)``, shared with
    /// ``AppGroupAccountPurge``).
    ///
    /// - Parameters:
    ///   - sessionWindows: the recorded windows (``CaptureSessionWindows/read(in:)``):
    ///     `fingerprint`'s claim rows, every other account's keep the rows inside
    ///     them. Empty names no window, so only the stamped rows go.
    ///   - purgeTime: where a window still open ends.
    ///
    /// The erasure of one account used to delete this whole key. Rows carry a
    /// ``CaptureAttribution`` now, so that took every row stamped for a DIFFERENT
    /// account still signed in on the device, and every row no account could be
    /// named for — captures a share sheet had already told somebody were kept,
    /// and that this app promises to add the next time it opens.
    ///
    /// Elements this build cannot decode are CARRIED ACROSS, exactly as
    /// ``removeImported(ids:)`` carries them. It cannot read whose they are, and
    /// the choice is between possibly destroying another account's capture and
    /// possibly leaving one of this account's. It leaves them: the same rule the
    /// rest of this file follows, and the residue is stated on
    /// ``AppGroupAccountKeys/extensionStaging`` rather than hidden.
    public func purgeRows(
        attributedTo fingerprint: String,
        sessionWindows: [CaptureSessionWindow] = [],
        at purgeTime: Date = Date()
    ) -> AttributedRowPurge {
        guard storage.isAvailable else { return .refused(.sharedStorageUnavailable) }
        let account = StagedCapturePurge.ErasedAccount(
            fingerprint: fingerprint, windows: sessionWindows, purgeTime: purgeTime
        )
        guard let rewrite = StagedCapturePurge.removingRows(
            claimedBy: account,
            from: storage.readOutboxData()
        ) else {
            return .refused(.payloadUnreadable)
        }
        guard rewrite.removedAny else { return .purged }

        if let payload = rewrite.payload {
            guard storage.writeOutboxData(payload) else { return .refused(.notConfirmed) }
        } else {
            storage.removeOutboxData()
        }
        return StagedCapturePurge.confirm(
            rewrite,
            claimedBy: account,
            in: readForImport()
        ) ? .purged : .refused(.notConfirmed)
    }

    // MARK: - Raw payload

    /// The payload's elements as raw JSON values, or `nil` when the bytes are
    /// not a JSON array at all.
    ///
    /// An outbox that was never written is `[]` — never written and empty are
    /// the same thing. Raw rather than decoded so a rewrite can preserve an
    /// element this build does not understand.
    private func stagedElements() -> [Any]? {
        guard let data = storage.readOutboxData() else { return [] }
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return nil
        }
        return array
    }

    /// One raw element decoded into a capture, or `nil` when it is not one this
    /// build can read.
    static func decodeRow(_ element: Any) -> PendingExtensionItem? {
        guard JSONSerialization.isValidJSONObject([element]),
              let data = try? JSONSerialization.data(withJSONObject: element, options: .fragmentsAllowed)
        else { return nil }
        return try? JSONDecoder().decode(PendingExtensionItem.self, from: data)
    }
}
