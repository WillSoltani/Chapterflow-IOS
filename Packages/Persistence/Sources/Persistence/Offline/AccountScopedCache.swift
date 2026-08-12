import Foundation

// MARK: - AccountScopedCache

/// The key namespace for durable, account-owned values kept in ``CachedKeyValue``.
///
/// ``CachedKeyValue`` has no `userId` column, so ownership has to live in the key
/// itself. Without a shared rule for that, an account-owned value is either
/// readable by the next account to sign in on the device, or invisible to
/// ``UserDataWipe`` and left behind by an erasure that promised to remove it.
///
/// Minting keys here fixes both: everything under
/// ``prefix(userId:)`` belongs to exactly one account and is erased with it.
///
/// This is for values the app must still have when the network is unreachable —
/// a cached authoritative list, a pointer to work whose outcome is still owed an
/// answer. It is not a general scratchpad: anything with its own shape belongs
/// in its own model.
public enum AccountScopedCache {

    private static let namespace = "account"

    /// Everything one account owns in the key-value cache.
    public static func prefix(userId: String) -> String {
        "\(namespace).\(userId)."
    }

    /// The key one named account-owned value is stored under.
    ///
    /// - Parameter name: a stable, feature-qualified name
    ///   (`"social.safety.block-list"`). It is part of the durable key, so
    ///   renaming one orphans the value it addressed.
    public static func key(userId: String, name: String) -> String {
        "\(prefix(userId: userId))\(name)"
    }
}
