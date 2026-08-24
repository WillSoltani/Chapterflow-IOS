import Foundation

// MARK: - Who a gift may say it is from
//
// A gift code is a door into the app from a stranger. What comes through it is
// a display name of their choosing, rendered to somebody who never asked for it
// — which is exactly the shape of content WP-SAFE-02 filtered everywhere else,
// and exactly the door it named and left open.
//
// Blocking is keyed on a user id, so the only honest question this surface can
// ask is "whose name is this?". There are three answers and they are three
// different facts:
//
// - a sender this device can name AND check against the blocked set;
// - a sender it can check and HAS blocked;
// - a sender it cannot check at all, because the gift carries no identity.
//
// The third is the deployed contract today, and it is deliberately NOT treated
// as "not blocked". Unknown is not empty (AGENTS §15): a name this device
// cannot attribute to anybody may belong to the person the user blocked last
// week, and printing it would be the same failure with an extra step.

/// What the gift surface may honestly say about who sent a gift.
public enum GiftSenderAttribution: Sendable, Equatable {

    /// The gift names a sender this device can act on, and the acting account
    /// has not blocked them. Their display name may be rendered.
    case identified(userID: String, displayName: String?)

    /// The gift names a sender the acting account HAS blocked. Their name and
    /// their chosen text do not reach the screen; the gift stays claimable.
    case blocked(userID: String)

    /// The gift carries no identity this device can check. No name is rendered,
    /// and no block is offered, because there is nobody to block.
    case unattributed

    /// The sender's id when the gift carries one — what a report names and what
    /// a block would be keyed on.
    public var userID: String? {
        switch self {
        case .identified(let userID, _), .blocked(let userID): return userID
        case .unattributed: return nil
        }
    }

    /// The id a block may be placed on right now: an identified sender who is
    /// not already blocked. `nil` is the honest answer everywhere else, and it
    /// is what keeps a Block control off a surface that could not honour it.
    public var blockableUserID: String? {
        if case .identified(let userID, _) = self { return userID }
        return nil
    }

    /// Whether this account has blocked the sender.
    public var isBlocked: Bool {
        if case .blocked = self { return true }
        return false
    }

    /// The display name that may be rendered — `nil` in every case where the
    /// screen must stay silent about who sent this.
    public var renderableDisplayName: String? {
        guard case .identified(_, let displayName) = self else { return nil }
        guard let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// The one rule, applied to one gift.
    ///
    /// - Parameters:
    ///   - gift: the gift being previewed or claimed, if any.
    ///   - blockedUserIDs: the durable blocked set from
    ///     ``SocialRepository/blockedUserIds()`` — the same set every other
    ///     surface filters on, passed in rather than recomputed so this screen
    ///     cannot disagree with the screens that hide people.
    public static func attribution(
        for gift: Gift?,
        blockedUserIDs: Set<String>
    ) -> GiftSenderAttribution {
        guard let gift,
              let userID = gift.senderUserId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !userID.isEmpty else {
            return .unattributed
        }
        if blockedUserIDs.contains(userID) { return .blocked(userID: userID) }
        return .identified(userID: userID, displayName: gift.senderDisplayName)
    }
}
