import Foundation

// MARK: - ExtensionOutboxWriter
//
// The extension-side half of the App Group staging store. Extensions do not
// link the Persistence SPM package, so this file mirrors the write path of
// Persistence/ExtensionOutbox.swift + ExtensionCapture.swift. The JSON keys,
// the `kind` raw values, the attribution wire shape, the schema version and the
// limits below MUST stay identical to their counterparts there —
// `Persistence/SharedWriterDriftGuardTests` reads both files and fails when
// they drift.
//
// This file is the one that runs on a device. It is compiled into the Share and
// Action extension targets by the Xcode project, and it is ALSO the source of
// the `SharedExtensionKit` package next to it, so `swift test --package-path
// SharedExtensionKit` executes this `commitToOutbox` — not a copy of it, and
// not the Persistence implementation it mirrors. That matters because the
// textual drift guard is a floor, not a proof: it read both files and still
// missed a confirm check here that compared two of a staged row's fields while
// the Persistence one compared five, so a store that handed back a DIFFERENT
// row under the same id was reported to the reader as "Saved". The behaviour
// tests live in `Tests/SharedExtensionKitTests`.

/// The App Group container identifier shared with the main app.
private let appGroupIdentifier = "group.com.chapterflow"

/// UserDefaults key — must match ExtensionOutbox.outboxKey in Persistence.
private let outboxKey = "extension.outbox"

// MARK: - Schema (mirrors Persistence.ExtensionCaptureSchema)

enum ExtensionCaptureSchema {
    /// Rows written before attribution existed carry no version at all; they
    /// decode as version 1 and as `.legacyUnstamped`.
    static let legacyVersion = 1
    /// Rows carrying `schemaVersion` and `attribution`.
    static let currentVersion = 2
}

/// Mirrors `Persistence.ExtensionCaptureLimits`.
///
/// An extension runs on a small memory allowance and can be terminated without
/// notice, so the work is bounded before anything is written: a capture that
/// does not fit is refused whole and the reader is told, rather than shortened
/// into something they did not save.
enum ExtensionCaptureLimits {
    static let maxRowBytes = 64 * 1024
    static let maxStagedRows = 200
    /// The encoded ceiling for the WHOLE outbox. A row ceiling times a row
    /// count is 12.8 MB, and a commit holds the payload three times over —
    /// decode, re-encode, confirm. This process is jetsammed long before that,
    /// and being killed here is being killed mid-claim.
    static let maxOutboxBytes = 1024 * 1024
}

// MARK: - Attribution (mirrors Persistence.CaptureAttribution)

/// Why a staged capture names no account.
enum UnattributedCaptureReason: String, Codable {
    /// Nothing was published in the App Group. Named for what was read: this
    /// process cannot see sign-in state, so it is not a signed-out reader.
    case noPublishedIdentity
    case sessionUnreadable
    case sessionWithoutSubject
    case legacyUnstamped
}

/// Who a capture belongs to, decided at capture time.
///
/// `unattributed` is a statement, not an absence: the extension looked and
/// could not name an account. The importer holds such a row and asks; it never
/// hands it to whoever signs in next (D2-EXTENSION-ATTRIBUTION).
enum CaptureAttribution: Codable, Equatable {
    case account(fingerprint: String)
    case unattributed(UnattributedCaptureReason)

    private enum CodingKeys: String, CodingKey {
        case kind, accountFingerprint, reason
    }

    enum Wire {
        static let account = "account"
        static let unattributed = "unattributed"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case Wire.account:
            self = .account(
                fingerprint: try container.decode(String.self, forKey: .accountFingerprint)
            )
        case Wire.unattributed:
            self = .unattributed(
                try container.decode(UnattributedCaptureReason.self, forKey: .reason)
            )
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "unknown capture attribution kind"
            )
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .account(let fingerprint):
            try container.encode(Wire.account, forKey: .kind)
            try container.encode(fingerprint, forKey: .accountFingerprint)
        case .unattributed(let reason):
            try container.encode(Wire.unattributed, forKey: .kind)
            try container.encode(reason, forKey: .reason)
        }
    }
}

// MARK: - Item model (mirrors Persistence.PendingExtensionItem)

/// A saved item from the Share or Action extension.
///
/// The JSON representation must be identical to `Persistence.PendingExtensionItem`
/// so the main app can decode it with its own type.
struct ExtensionItem: Codable, Equatable {
    enum Kind: String, Codable {
        case text
        case link
        case askQuery
    }
    var id: String
    var kind: Kind
    var text: String
    var userNote: String?
    var sourceTitle: String?
    var sourceURL: String?
    var createdAt: Date
    var schemaVersion: Int
    var attribution: CaptureAttribution

    init(
        id: String = UUID().uuidString,
        kind: Kind,
        text: String,
        userNote: String? = nil,
        sourceTitle: String? = nil,
        sourceURL: String? = nil,
        createdAt: Date = Date(),
        schemaVersion: Int = ExtensionCaptureSchema.currentVersion,
        attribution: CaptureAttribution
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.userNote = userNote
        self.sourceTitle = sourceTitle
        self.sourceURL = sourceURL
        self.createdAt = createdAt
        self.schemaVersion = schemaVersion
        self.attribution = attribution
    }

    /// Enumerable on purpose: `ExtensionOutboxWriterTests` requires a
    /// mangled-field case for every key here, so a field added to the row
    /// cannot quietly fall outside what a commit confirms.
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, kind, text, userNote, sourceTitle, sourceURL, createdAt
        case schemaVersion, attribution
    }

    /// Decodes a staged row, including one written before this package existed.
    ///
    /// Spelled out rather than synthesised, and identical statement for
    /// statement to `Persistence.PendingExtensionItem.init(from:)` — the
    /// synthesised decoder applies no property default and would throw on a row
    /// carrying neither `schemaVersion` nor `attribution`. Throwing here throws
    /// for the WHOLE array, which is how every row staged by an older build
    /// would be lost the next time somebody saved something.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        kind = try container.decode(Kind.self, forKey: .kind)
        text = try container.decode(String.self, forKey: .text)
        userNote = try container.decodeIfPresent(String.self, forKey: .userNote)
        sourceTitle = try container.decodeIfPresent(String.self, forKey: .sourceTitle)
        sourceURL = try container.decodeIfPresent(String.self, forKey: .sourceURL)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? ExtensionCaptureSchema.legacyVersion
        attribution = try container.decodeIfPresent(CaptureAttribution.self, forKey: .attribution)
            ?? .unattributed(.legacyUnstamped)
    }
}

// MARK: - Outcome (mirrors Persistence.ExtensionCaptureCommit)

enum ExtensionCaptureFailure: String {
    case sharedStorageUnavailable
    case captureTooLarge
    case outboxFull
    case encodingFailed
    case outboxTooLarge
    case stagedRowsUnreadable
    case notReadableBack
}

enum ExtensionCaptureCommit: Equatable {
    case committed
    case alreadyCommitted
    case notCommitted(ExtensionCaptureFailure)
}

// MARK: - Storage (mirrors Persistence.ExtensionOutboxStorage)

/// The store a commit writes through.
///
/// The extension only ever writes the real App Group suite; the seam exists so
/// a test can run THIS `commitToOutbox` against a store that behaves the way a
/// device does on a bad day — one that accepts a write and keeps nothing
/// because the process was killed before the flush, one that refuses, one that
/// cannot be opened, one that hands back a different row than it was given.
/// None of those are reachable through `UserDefaults` from a test.
///
/// Deliberately smaller than `Persistence.ExtensionOutboxStorage`: there is no
/// `removeOutboxData`. Draining the outbox is the main app's job, and an
/// extension that could clear it could destroy captures it never read.
protocol ExtensionOutboxStorage {
    /// Whether this process can address the backing store at all. A store it
    /// cannot open is unanswerable, which is not the same as empty.
    var isAvailable: Bool { get }
    /// The currently stored payload, read fresh.
    func readOutboxData() -> Data?
    /// Stores `data` and asks the backing store to persist it. Returns whether
    /// the store reported the write as persisted.
    func writeOutboxData(_ data: Data) -> Bool
}

/// The production storage: the App Group `UserDefaults` suite the main app
/// drains and `AppGroupAccountPurge` erases.
///
/// Every access opens the suite again rather than holding one instance. Be
/// exact about what that establishes: `UserDefaults(suiteName:)` returns a
/// facade over the SAME per-process CFPreferences cache the `set` populated, so
/// re-opening it does not reach past that cache to the container, and
/// `synchronize()` no longer carries a flush contract. A confirmed commit means
/// the row is in the shared defaults for this App Group and the payload decodes
/// back to the row that was written. It is not an fsync-level claim, and the UI
/// must not be written as though it were.
struct AppGroupOutboxStorage: ExtensionOutboxStorage {
    private let suiteName: String

    init(suiteName: String = appGroupIdentifier) {
        self.suiteName = suiteName
    }

    private func suite() -> UserDefaults? { UserDefaults(suiteName: suiteName) }

    var isAvailable: Bool { suite() != nil }

    func readOutboxData() -> Data? { suite()?.data(forKey: outboxKey) }

    func writeOutboxData(_ data: Data) -> Bool {
        guard let defaults = suite() else { return false }
        defaults.set(data, forKey: outboxKey)
        // The strongest signal this API still offers that the write was taken.
        return defaults.synchronize()
    }
}

// MARK: - Writer

/// Stages `item` in the App Group outbox and reports whether it is there.
///
/// Nothing here reports success on the strength of a `set` having returned. The
/// suite is written, asked to persist, then read back; only a row the re-read
/// actually found is `committed`. Everything else is a refusal the caller has to
/// show the reader — the capture was not kept, and they still have the source in
/// front of them.
///
/// Be exact about what `committed` proves, because the reader is told "Saved"
/// on it — see ``AppGroupOutboxStorage`` for what a confirmed write through the
/// shipping store does and does not establish. It is not an fsync-level claim.
/// It rules out the failures it can see: a row that never encoded, never fit,
/// was never taken, or came back as something other than what was staged.
///
/// The same is true of a capture offered again after a refusal — the "Try
/// Again" on the failure screen. A row already staged under this id is not
/// evidence of anything: the write is taken before it can be confirmed, so a
/// refused attempt leaves its row behind too. A restage is written and confirmed
/// like a first attempt, replacing the staged row by id rather than staging a
/// second one, and reports `alreadyCommitted` only once THIS call has confirmed
/// it. That is also what repairs the row a torn write left in the outbox.
///
/// - Parameters:
///   - item: the capture to stage.
///   - storage: the store to write through. The default is the App Group suite
///     the extensions ship against; a test passes its own so that the failures
///     a device can produce are reachable.
func commitToOutbox(
    _ item: ExtensionItem,
    into storage: some ExtensionOutboxStorage = AppGroupOutboxStorage()
) -> ExtensionCaptureCommit {
    guard storage.isAvailable else {
        return .notCommitted(.sharedStorageUnavailable)
    }

    let encoder = JSONEncoder()
    guard let rowData = try? encoder.encode(item) else {
        return .notCommitted(.encodingFailed)
    }
    guard rowData.count <= ExtensionCaptureLimits.maxRowBytes else {
        return .notCommitted(.captureTooLarge)
    }

    // A commit rewrites the WHOLE payload. Rows this build could not decode
    // would be rewritten away — captures the reader was already told were
    // saved, gone, while this call went on to say the new one was kept. Refuse
    // instead, and write nothing.
    var items: [ExtensionItem]
    switch storage.readStagedItems() {
    case .unreadable: return .notCommitted(.stagedRowsUnreadable)
    case .rows(let staged): items = staged
    }
    // A row already staged under this id is NOT, by itself, a save, and this
    // used to return `.alreadyCommitted` on the strength of finding one. A
    // commit takes the write BEFORE it can confirm it, so every refusal leaves
    // its row in the store — and on a host that would not keep the write, it
    // leaves it where only this process can see it. "Try Again" then found the
    // row, skipped both the write and the confirm that had just refused, and
    // told the reader "Saved" for a capture the main app will never drain.
    //
    // So there is no short-circuit: a restaged capture runs the whole path,
    // write then confirm, and is told the same truth a first attempt is told.
    // The id is the unit of work, so it REPLACES the staged row rather than
    // staging a second one — which is also what repairs a torn row the refused
    // attempt left behind, instead of stepping over it forever.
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
    // The bound on what this process must actually hold, measured on the bytes
    // about to be written rather than inferred from a row count.
    guard payload.count <= ExtensionCaptureLimits.maxOutboxBytes else {
        return .notCommitted(.outboxTooLarge)
    }
    guard storage.writeOutboxData(payload) else { return .notCommitted(.notReadableBack) }

    // Confirm against the store rather than against the write's return value,
    // and confirm the WHOLE row rather than a chosen few of its fields. This
    // compared `text` and `attribution` only, so a store that handed the row
    // back with a different `kind`, note, source or schema version was reported
    // to the reader as "Saved" — a capture they would find changed, or would
    // not find at all. Comparing the row itself is also the only form of this
    // check that cannot rot: a field added to `ExtensionItem` is confirmed the
    // day it is added, with nothing to remember to update here.
    guard case .rows(let confirmed) = storage.readStagedItems(),
          let stored = confirmed.first(where: { $0.id == item.id }),
          stored == item
    else {
        return .notCommitted(.notReadableBack)
    }
    // `alreadyCommitted` is what a restage is, and it is now said only after
    // this attempt wrote and confirmed the row — not because one was found.
    return restagedIndex == nil ? .committed : .alreadyCommitted
}

/// What the outbox key holds right now.
///
/// Mirrors `Persistence.ExtensionOutbox.StagedRows`. A payload this build cannot
/// decode is NOT an empty outbox, and the writer must never treat it as one.
enum StagedItems {
    case rows([ExtensionItem])
    case unreadable
}

extension ExtensionOutboxStorage {
    /// Reads the staged rows, keeping "undecodable" apart from "none".
    func readStagedItems() -> StagedItems {
        guard let data = readOutboxData() else { return .rows([]) }
        guard let rows = try? JSONDecoder().decode([ExtensionItem].self, from: data) else {
            return .unreadable
        }
        return .rows(rows)
    }
}
