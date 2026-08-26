import Foundation
import Observation
import SwiftUI
import CoreKit
import Persistence

// MARK: - The choice

/// Which typeface the reader sets prose in (DESIGN_LANGUAGE_SPEC §Reader:
/// "font (SF Pro / New York)").
///
/// Two faces and no more, both system faces, because the spec's Typography rule
/// is *system fonts only* and the reader is the one surface where the serif is
/// allowed. Point sizes are not part of this choice — those are
/// ``FontSizeStep``, which multiplies the Dynamic Type body size; a typeface
/// switch changes the shape of the letters and nothing about how large they are.
public enum ReaderTypeface: String, Codable, Sendable, CaseIterable, Hashable {
    /// New York. The reader's default, and the only serif surface in the app.
    case serif
    /// SF Pro — the same face as the rest of the product.
    case sans

    /// The reader's default. Serif: a book reads as a book.
    public static let `default` = ReaderTypeface.serif

    /// The SwiftUI font design this face renders through.
    public var design: Font.Design {
        switch self {
        case .serif: .serif
        case .sans:  .default
        }
    }

    /// The label shown on the control. One word a reader recognises without
    /// knowing a font's name; the face names themselves are Apple trademarks
    /// and read as jargon on a reading-settings sheet.
    ///
    /// A `LocalizedStringKey`, not a `String`: the `String` form would pick
    /// `Text`'s verbatim overload, so the word would never become a catalog key
    /// and no translator would ever see it (`LocalizationGuardTests` R1/R6).
    public var displayName: LocalizedStringKey {
        switch self {
        case .serif: "Book"
        case .sans:  "Modern"
        }
    }

    /// What VoiceOver announces. The chip's own word plus the noun it belongs
    /// to, because "Book" alone in a reading app is a control that could be
    /// about anything.
    public var accessibilityName: LocalizedStringKey {
        switch self {
        case .serif: "Book typeface"
        case .sans:  "Modern typeface"
        }
    }

    /// A one-glyph specimen for the control, set in this very face.
    public static let specimen = "Aa"
}

// MARK: - What is stored

/// The reader's typography choices, as they are written down.
///
/// A struct with one field today rather than a bare `String`, because the next
/// reader-local typography choice belongs in the same durable record and not in
/// a second key.
struct ReaderTypographyRecord: Codable, Sendable, Equatable {
    var typefaceRaw: String

    init(typeface: ReaderTypeface) {
        self.typefaceRaw = typeface.rawValue
    }

    /// Unknown values decode to the default rather than failing the whole read:
    /// a face this build does not know about must leave the reader with a
    /// readable page, not with no page.
    var typeface: ReaderTypeface {
        ReaderTypeface(rawValue: typefaceRaw) ?? .default
    }

    static let storageKey = "reader.typography.v1"
}

// MARK: - The owner

/// The one owner of the reader's typeface choice: reads it at open, writes it
/// through on every change, and refuses to *claim* a change it could not write.
///
/// ## Account-scoped and durable, and how
///
/// It persists through the ``KeyValueStore`` the composition root hands the
/// reader, which is built in `SessionScope` with an
/// `account.<opaque-namespace>.` key prefix — the same store the reader's
/// per-book depth and tone selections already live in. So the choice is
/// account-scoped by construction, survives relaunch, and is removed with the
/// account by the same prefix wipe that removes `readerTheme`
/// (`AccountDeletionTeardownTests`).
///
/// ## What it does NOT do, and why that is a reported conflict
///
/// WP-READER-03's brief asks for reader typography to persist *through the
/// reading-settings journal* (`MutationKind.readingSettings`). It does not, and
/// could not honestly:
///
/// - the journal's seam (`ReadingSettingsJournaling`) lives in `SettingsFeature`,
///   which `ReaderFeature` does not depend on and which is not a write root of
///   this package; and
/// - `ReadingSettingsPayload` carries `defaultDepth`, `readingTone`, `fontScale`
///   and `audioSpeed` — it has **no** field for a typeface, a reader theme, or a
///   line spacing. Adding one would be inventing a backend contract field, which
///   `AGENTS §10` forbids outright.
///
/// The reader's theme and size are in the same position: they persist through
/// `AppPreferences`, which is likewise account-prefixed and durable, and neither
/// has ever reached the journal. Nothing here claims a server-side sync it does
/// not perform, which is the honesty that actually matters — the setting is
/// local, durable, and truthful about being local.
///
/// ## Fail-closed
///
/// The in-memory value moves **only** when the durable write succeeded. A
/// permit-refused or throwing write leaves the reader looking at the face they
/// already had, rather than at a face that will silently revert on relaunch — a
/// setting that claims persistence must persist.
@MainActor
@Observable
public final class ReaderTypographySettings {

    /// The face the reader has chosen, as durably recorded.
    public private(set) var typeface: ReaderTypeface

    @ObservationIgnored private let store: KeyValueStore
    @ObservationIgnored private let workPermit: SessionWorkPermit

    public init(
        store: KeyValueStore = KeyValueStore(),
        workPermit: SessionWorkPermit = SessionWorkPermit()
    ) {
        self.store = store
        self.workPermit = workPermit
        self.typeface = store
            .value(ReaderTypographyRecord.self, forKey: ReaderTypographyRecord.storageKey)?
            .typeface ?? .default
    }

    /// Records `typeface` durably and, only then, adopts it.
    ///
    /// - Returns: `true` when the choice was written and is now in effect;
    ///   `false` when nothing was written and nothing changed.
    @discardableResult
    public func select(_ typeface: ReaderTypeface) -> Bool {
        guard typeface != self.typeface else { return true }
        guard let ticket = try? workPermit.begin() else { return false }
        let record = ReaderTypographyRecord(typeface: typeface)
        do {
            try workPermit.commit(ticket) {
                try store.set(record, forKey: ReaderTypographyRecord.storageKey)
            }
        } catch {
            return false
        }
        self.typeface = typeface
        return true
    }
}
