import Foundation

/// A capture staged by the Share or Action extension into the App Group outbox.
///
/// The extension writes this under ``ExtensionOutbox/outboxKey``; the main app
/// drains it on a later foreground activation and places each row.
///
/// **RF4**: Extensions never open the main SwiftData store.  All data passes
/// through this value type in App Group `UserDefaults`.
///
/// **Attribution (D2-EXTENSION-ATTRIBUTION)**: every row says who captured it.
/// ``attribution`` is stated, never absent — a row that names no account says
/// so, and says why. That marker is what lets the importer refuse to hand one
/// reader's capture to whoever signs in next.
public struct PendingExtensionItem: Codable, Sendable, Equatable, Identifiable {

    // MARK: - Kind

    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// A selected text passage saved as a note or highlight.
        case text
        /// A URL link saved for later reading.
        case link
        /// A text query to be used in the "Ask the Book" AI flow.
        case askQuery
    }

    // MARK: - Properties

    /// Stable UUID string identifier.
    ///
    /// It is also the idempotency key: one capture keeps one id for the life of
    /// the extension launch, so a reader who taps save twice stages one row.
    public var id: String
    /// What kind of item this is.
    public var kind: Kind
    /// The primary payload: selected text, URL string, or ask query.
    public var text: String
    /// Optional user-written annotation added inside the extension UI.
    public var userNote: String?
    /// Title of the source page, app, or document, when available.
    public var sourceTitle: String?
    /// Raw URL string of the source, when available.
    public var sourceURL: String?
    /// Timestamp when the item was created.
    public var createdAt: Date
    /// The row shape this was written in. See ``ExtensionCaptureSchema``.
    public var schemaVersion: Int
    /// Who this capture belongs to, decided at capture time.
    public var attribution: CaptureAttribution

    // MARK: - Init

    /// - Parameter attribution: deliberately has no default. A capture whose
    ///   owner nobody decided is exactly the row this package exists to stop
    ///   from being written; the caller states an account or states that it
    ///   could not name one.
    public init(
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

    // MARK: - Codable

    /// Enumerable on purpose: `ExtensionOutboxConfirmationTests` requires a
    /// mangled-field case for every key here, so a field added to the row
    /// cannot quietly fall outside what a commit confirms.
    enum CodingKeys: String, CodingKey, CaseIterable {
        case id, kind, text, userNote, sourceTitle, sourceURL, createdAt
        case schemaVersion, attribution
    }

    /// Decodes a staged row, including one written before this package existed.
    ///
    /// A row already sitting in the outbox across an app update carries neither
    /// `schemaVersion` nor `attribution`. Dropping it would discard a capture
    /// the reader was told was saved, and defaulting it to the account reading
    /// now would be the guess D2-EXTENSION-ATTRIBUTION forbids. It decodes as
    /// version 1, explicitly ``UnattributedCaptureReason/legacyUnstamped``, and
    /// the importer places it the same way it places any other unattributed
    /// row: by asking.
    public init(from decoder: any Decoder) throws {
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
