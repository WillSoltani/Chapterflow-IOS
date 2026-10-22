import Foundation
import Observation
import Models
import Persistence

/// Observable model for per-book reading preferences.
///
/// Owns the user's depth variant and tone for a single book. Per-book settings
/// take priority over global `AppPreferences`; when no per-book override exists,
/// the global default is shown as a starting point.
///
/// Saved on this device only (OD-10): every change writes this book's
/// ``BookReadingPreferences`` record in the ``KeyValueStore`` and nothing else.
/// The record's learning-mode and audio fields are no longer offered (CL-053:
/// nothing in the reader consumed them); a save keeps whatever is stored there.
@Observable
@MainActor
public final class BookPreferencesModel {

    // MARK: - Identity

    public let bookId: String
    public let variantFamily: VariantFamily

    // MARK: - Selection state

    /// Active depth variant for this book.
    public var selectedVariant: VariantKey {
        didSet { persistLocally() }
    }

    /// Active tone for this book.
    public var selectedTone: ToneKey {
        didSet { persistLocally() }
    }

    // MARK: - Override state

    /// `true` when a per-book override is stored; `false` when falling back to global defaults.
    public private(set) var hasPerBookOverride: Bool

    // MARK: - Recommended variant (placeholder for P6.4)

    /// The server-recommended depth for this reader.
    /// `nil` hides the hint. Set by the host after loading
    /// `GET /book/me/books/{bookId}/depth-recommendation`.
    public var recommendedVariant: VariantKey?

    // MARK: - Dependencies

    @ObservationIgnored private let store: KeyValueStore
    @ObservationIgnored private let preferences: AppPreferences
    /// Suppresses `persistLocally()` during a reset to avoid immediately re-writing defaults.
    @ObservationIgnored private var isResetting = false

    // MARK: - Init

    public init(
        bookId: String,
        variantFamily: VariantFamily,
        store: KeyValueStore = KeyValueStore(),
        preferences: AppPreferences
    ) {
        self.bookId = bookId
        self.variantFamily = variantFamily
        self.store = store
        self.preferences = preferences

        let saved = store.value(
            BookReadingPreferences.self,
            forKey: BookReadingPreferences.storageKey(for: bookId)
        )
        if let saved {
            self.selectedVariant = VariantKey(rawValue: saved.variantKeyRaw)
            self.selectedTone = ToneKey(rawValue: saved.toneKeyRaw)
            self.hasPerBookOverride = true
        } else {
            self.selectedVariant = VariantKey(rawValue: preferences.depthVariant.rawValue)
            self.selectedTone = ToneKey(rawValue: preferences.readingTone.rawValue)
            self.hasPerBookOverride = false
        }
    }

    // MARK: - Derived

    /// The depth variants available for this book's family, excluding `.unknown`.
    public var availableVariants: [VariantKey] {
        variantFamily.variantKeys
    }

    // MARK: - Actions

    /// Removes the per-book override and resets to global `AppPreferences` defaults.
    public func resetToGlobalDefaults() {
        isResetting = true
        defer { isResetting = false }
        store.removeValue(forKey: BookReadingPreferences.storageKey(for: bookId))
        hasPerBookOverride = false
        selectedVariant = VariantKey(rawValue: preferences.depthVariant.rawValue)
        selectedTone = ToneKey(rawValue: preferences.readingTone.rawValue)
    }

    // MARK: - Display helpers

    public func displayName(for variant: VariantKey) -> String {
        switch variant {
        case .easy:        return "Easy"
        case .medium:      return "Medium"
        case .hard:        return "Hard"
        case .precise:     return "Precise"
        case .balanced:    return "Balanced"
        case .challenging: return "Challenging"
        case .unknown:     return ""
        }
    }

    public func description(for variant: VariantKey) -> String {
        switch variant {
        case .easy:        return "Simplified explanations, core concepts only"
        case .medium:      return "Balanced depth and practical context"
        case .hard:        return "Full nuance, edge cases, deep examples"
        case .precise:     return "Rigorous definitions and technical accuracy"
        case .balanced:    return "Conceptual clarity with real-world grounding"
        case .challenging: return "Expert-level framing and advanced applications"
        case .unknown:     return ""
        }
    }

    public func displayName(for tone: ToneKey) -> String {
        switch tone {
        case .gentle:      return "Gentle"
        case .direct:      return "Direct"
        case .competitive: return "Competitive"
        case .unknown:     return ""
        }
    }

    public func description(for tone: ToneKey) -> String {
        switch tone {
        case .gentle:      return "Encouraging and supportive"
        case .direct:      return "Efficient and no-nonsense"
        case .competitive: return "High-performance and challenging"
        case .unknown:     return ""
        }
    }

    // MARK: - Private

    /// Read-modify-write: this sheet owns depth and tone only, so every other
    /// stored field of the book's record survives a change (invariant 28).
    private func persistLocally() {
        guard !isResetting else { return }
        let key = BookReadingPreferences.storageKey(for: bookId)
        var prefs = store.value(BookReadingPreferences.self, forKey: key)
            ?? BookReadingPreferences(variantKeyRaw: selectedVariant.rawValue, toneKeyRaw: selectedTone.rawValue)
        prefs.variantKeyRaw = selectedVariant.rawValue
        prefs.toneKeyRaw = selectedTone.rawValue
        try? store.set(prefs, forKey: key)
        hasPerBookOverride = true
    }
}
