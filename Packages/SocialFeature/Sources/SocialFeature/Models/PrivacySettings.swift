/// A privacy-preferences value used for client-side enforcement on
/// ``PublicProfile`` (the visibility helpers below). It holds exactly the two
/// toggles the server stores, `showStreak` and `showBooksFinished`, under
/// `settings.privacy.publicProfile`; the Privacy screen reads and writes them
/// through ``PartnerVisibility`` (CL-005 iOS half). OD-30 removed the four
/// toggles no server surface consumes; a body that still carries them decodes,
/// and they are ignored.
///
/// Both toggles default to the MORE-private option: nothing shared.
///
/// **Server contract:** The server applies these settings when building the
/// ``PublicProfile`` for a partner; fields the user has hidden are returned as `nil`.
/// The client ALSO enforces them in ``PublicProfileView`` so a field is never
/// rendered even if the server sends a value (defence-in-depth / offline safety).
public struct PrivacySettings: Codable, Sendable, Equatable {

    // MARK: - Profile visibility toggles

    /// Reveal the current reading streak to partners (default: hidden).
    public var showStreak: Bool

    /// Reveal the total books-finished count to partners (default: hidden).
    public var showBooksFinished: Bool

    // MARK: - Init

    public init(
        showStreak: Bool = false,
        showBooksFinished: Bool = false
    ) {
        self.showStreak = showStreak
        self.showBooksFinished = showBooksFinished
    }

    /// Privacy-respecting defaults: nothing shared.
    public static let `default` = PrivacySettings()

    // MARK: - Tolerant decoding (contract-reconciliation trap §5.4)

    /// A partial settings object (e.g. a user who never touched privacy, or a
    /// server that adds/removes a toggle) must decode — every missing key falls
    /// back to its privacy-respecting default rather than throwing, and a key
    /// this type does not hold is ignored.
    private enum CodingKeys: String, CodingKey {
        case showStreak, showBooksFinished
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = PrivacySettings.default
        showStreak = (try? c.decodeIfPresent(Bool.self, forKey: .showStreak))
            .flatMap { $0 } ?? defaults.showStreak
        showBooksFinished = (try? c.decodeIfPresent(Bool.self, forKey: .showBooksFinished))
            .flatMap { $0 } ?? defaults.showBooksFinished
    }
}

// MARK: - PublicProfile visibility helpers

/// Visibility helpers on ``PublicProfile``: apply client-side privacy enforcement
/// on top of whatever the server already hid (nil = already hidden by server).
///
/// Pass the profile-owner's ``PrivacySettings`` when rendering your own profile in
/// "how others see me" mode. Pass `nil` when viewing a partner — rely on server truth.
public extension PublicProfile {

    /// Returns the streak value only when the privacy settings permit sharing,
    /// or when no settings are supplied (server-truth mode).
    ///
    /// - Parameter settings: The profile owner's current privacy settings,
    ///   or `nil` to rely solely on the server-returned value.
    func visibleStreak(honoring settings: PrivacySettings?) -> Int? {
        if let settings, !settings.showStreak { return nil }
        return currentStreak
    }

    /// Returns the books-finished count only when the privacy settings permit sharing,
    /// or when no settings are supplied (server-truth mode).
    func visibleBooksFinished(honoring settings: PrivacySettings?) -> Int? {
        if let settings, !settings.showBooksFinished { return nil }
        return booksFinished
    }
}
