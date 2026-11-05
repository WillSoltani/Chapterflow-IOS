import Foundation

/// Parsed, type-safe representation of a ChapterFlow push notification payload.
///
/// All fields are optional because any field may be absent in a real push.
/// RF2: tolerant — missing keys produce `nil`, never a crash.
public struct PushPayload: Sendable, Equatable {
    /// Raw `"type"` string from the payload (e.g. `"badge_earned"`).
    public let typeRaw: String
    /// Image URL to download and attach as a `UNNotificationAttachment`.
    /// Only `https://` URLs are accepted; others are discarded.
    public let imageURL: URL?
    /// `data.badgeId` of a `badge_earned` push (e.g. `"first_chapter"`), read
    /// from the nested `data` block the server sends
    /// (`push-payload-core.ts:128-135`, `:334`).
    public let badgeId: String?
    /// `data.achievementId` of a `badge_earned` push (`push-payload-core.ts:133`).
    public let achievementId: String?
    /// Top-level `badgeKey` / `badge_key`. Legacy: the deployed server never
    /// sends it (`buildApnsPayload`, `push-payload-core.ts:321-339`), and no
    /// production code reads it.
    public let badgeKey: String?
    /// Top-level `badgeName` / `badge_name`. Legacy: the deployed server sends no
    /// badge display name (owner question 3), and no production code reads it.
    public let badgeName: String?
    /// Book identifier, used to synthesise chapter deep links.
    public let bookId: String?
    /// Chapter number, used to synthesise chapter deep links.
    public let chapterNumber: Int?
    /// Pre-formed `chapterflow://` deep link. Preferred over synthesised links.
    public let deepLink: URL?

    public init(
        typeRaw: String,
        imageURL: URL?,
        badgeKey: String?,
        badgeName: String?,
        bookId: String?,
        chapterNumber: Int?,
        deepLink: URL?,
        badgeId: String? = nil,
        achievementId: String? = nil
    ) {
        self.typeRaw = typeRaw
        self.imageURL = imageURL
        self.badgeKey = badgeKey
        self.badgeName = badgeName
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.deepLink = deepLink
        self.badgeId = badgeId
        self.achievementId = achievementId
    }
}
