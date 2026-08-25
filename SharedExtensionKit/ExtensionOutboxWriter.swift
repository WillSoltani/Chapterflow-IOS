import Foundation

// MARK: - ExtensionOutboxWriter
//
// The extension-side half of the App Group staging store. Extensions do not
// link the Persistence SPM package, so this file mirrors the write path of
// Persistence/ExtensionOutbox.swift + ExtensionCapture.swift. The JSON keys,
// the `kind` raw values, the attribution wire shape, the schema version and the
// limits below MUST stay identical to their counterparts there —
// `ExtensionCaptureTests.sharedWriterMirrorsTheStagedRowContract` reads both
// files and fails when they drift.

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
struct ExtensionItem: Codable {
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

    private enum CodingKeys: String, CodingKey {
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

// MARK: - Writer

/// Stages `item` in the App Group outbox and reports whether it is there.
///
/// Nothing here reports success on the strength of a `set` having returned. The
/// suite is written, asked to persist, then read back; only a row the re-read
/// actually found is `committed`. Everything else is a refusal the caller has to
/// show the reader — the capture was not kept, and they still have the source in
/// front of them.
///
/// Be exact about what `committed` proves, because the reader is told "Saved" on
/// it: the row is in the shared defaults for this App Group and the payload
/// decodes back to what was staged. Re-opening the suite does not reach past the
/// per-process CFPreferences cache the `set` populated, and `synchronize()` no
/// longer carries a flush contract, so this is not an fsync-level claim and the
/// UI must not be written as though it were. It rules out the failures it can
/// see: a row that never encoded, never fit, or came back as something else.
func commitToOutbox(_ item: ExtensionItem) -> ExtensionCaptureCommit {
    guard let defaults = UserDefaults(suiteName: appGroupIdentifier) else {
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
    switch readStagedItems(defaults) {
    case .unreadable: return .notCommitted(.stagedRowsUnreadable)
    case .rows(let staged): items = staged
    }
    if items.contains(where: { $0.id == item.id }) { return .alreadyCommitted }
    guard items.count < ExtensionCaptureLimits.maxStagedRows else {
        return .notCommitted(.outboxFull)
    }
    items.append(item)

    guard let payload = try? encoder.encode(items) else {
        return .notCommitted(.encodingFailed)
    }
    // The bound on what this process must actually hold, measured on the bytes
    // about to be written rather than inferred from a row count.
    guard payload.count <= ExtensionCaptureLimits.maxOutboxBytes else {
        return .notCommitted(.outboxTooLarge)
    }
    defaults.set(payload, forKey: outboxKey)
    // The strongest signal this API still offers that the write was taken.
    guard defaults.synchronize() else { return .notCommitted(.notReadableBack) }

    // Confirm against the store rather than against the write's return value.
    guard let fresh = UserDefaults(suiteName: appGroupIdentifier),
          case .rows(let confirmed) = readStagedItems(fresh),
          let stored = confirmed.first(where: { $0.id == item.id }),
          stored.text == item.text,
          stored.attribution == item.attribution
    else {
        return .notCommitted(.notReadableBack)
    }
    return .committed
}

/// What the outbox key holds right now.
///
/// Mirrors `Persistence.ExtensionOutbox.StagedRows`. A payload this build cannot
/// decode is NOT an empty outbox, and the writer must never treat it as one.
enum StagedItems {
    case rows([ExtensionItem])
    case unreadable
}

private func readStagedItems(_ defaults: UserDefaults) -> StagedItems {
    guard let data = defaults.data(forKey: outboxKey) else { return .rows([]) }
    guard let rows = try? JSONDecoder().decode([ExtensionItem].self, from: data) else {
        return .unreadable
    }
    return .rows(rows)
}
