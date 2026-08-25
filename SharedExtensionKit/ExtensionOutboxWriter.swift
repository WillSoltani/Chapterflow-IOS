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
}

// MARK: - Attribution (mirrors Persistence.CaptureAttribution)

/// Why a staged capture names no account.
enum UnattributedCaptureReason: String, Codable {
    case noStoredSession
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
    var schemaVersion: Int = ExtensionCaptureSchema.currentVersion
    var attribution: CaptureAttribution
}

// MARK: - Outcome (mirrors Persistence.ExtensionCaptureCommit)

enum ExtensionCaptureFailure: String {
    case sharedStorageUnavailable
    case captureTooLarge
    case outboxFull
    case encodingFailed
    case notReadableBack
}

enum ExtensionCaptureCommit: Equatable {
    case committed
    case alreadyCommitted
    case notCommitted(ExtensionCaptureFailure)
}

// MARK: - Writer

/// Stages `item` in the App Group outbox and reports whether it is durably there.
///
/// Nothing here reports success on the strength of a `set` having returned. The
/// suite is written, asked to persist, then opened again and read back; only a
/// row the re-read actually found is `committed`. Everything else is a refusal
/// the caller has to show the reader — the capture was not kept, and they still
/// have the source in front of them.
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

    var items = readStagedItems(defaults)
    if items.contains(where: { $0.id == item.id }) { return .alreadyCommitted }
    guard items.count < ExtensionCaptureLimits.maxStagedRows else {
        return .notCommitted(.outboxFull)
    }
    items.append(item)

    guard let payload = try? encoder.encode(items) else {
        return .notCommitted(.encodingFailed)
    }
    defaults.set(payload, forKey: outboxKey)
    // The process can be killed the moment the sheet dismisses; this is the one
    // signal available that the defaults database was written out.
    guard defaults.synchronize() else { return .notCommitted(.notReadableBack) }

    // Confirm from a freshly opened suite rather than from the instance that
    // just accepted the write.
    guard let fresh = UserDefaults(suiteName: appGroupIdentifier),
          let stored = readStagedItems(fresh).first(where: { $0.id == item.id }),
          stored.text == item.text,
          stored.attribution == item.attribution
    else {
        return .notCommitted(.notReadableBack)
    }
    return .committed
}

private func readStagedItems(_ defaults: UserDefaults) -> [ExtensionItem] {
    guard let data = defaults.data(forKey: outboxKey) else { return [] }
    return (try? JSONDecoder().decode([ExtensionItem].self, from: data)) ?? []
}
