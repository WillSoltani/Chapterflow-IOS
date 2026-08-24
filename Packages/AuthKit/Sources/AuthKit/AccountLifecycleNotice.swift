import Foundation

// MARK: - AccountLifecycleNotice

/// The one fact the signed-out entry surface may state about the session that
/// just ended.
///
/// Recorded only after the server confirmed the lifecycle change, and carries no
/// account identifier, email, or token — it says what happened, never to whom.
public enum AccountLifecycleNotice: String, Sendable, Equatable, CaseIterable {
    /// The account was deleted and cannot be reopened by the user.
    case deleted
    /// The account was deactivated and comes back on the next sign-in.
    case deactivated

    /// The plain confirmation the entry surface shows once.
    public var message: String {
        switch self {
        case .deleted:
            return "Your account has been deleted."
        case .deactivated:
            return "Your account is deactivated. Sign in again to reactivate it."
        }
    }
}

// MARK: - Store

/// A one-shot handoff across the sign-out boundary.
///
/// The account's own storage is erased by the time the entry surface renders, so
/// the notice lives at device level. It is deliberately take-once: a confirmation
/// that reappeared on a later launch would be describing something that is no
/// longer happening.
@MainActor
public protocol AccountLifecycleNoticeStoring: Sendable {
    /// Records a confirmed lifecycle outcome. Never call this before the server
    /// has confirmed it.
    func record(_ notice: AccountLifecycleNotice)
    /// Returns the pending notice and clears it, or `nil` when there is none.
    func takePending() -> AccountLifecycleNotice?
}

/// Device-level store. Global-actor isolation is what makes it `Sendable`; it
/// holds no mutable state of its own.
@MainActor
public struct UserDefaultsAccountLifecycleNoticeStore: AccountLifecycleNoticeStoring {
    /// Device-level on purpose: an account-prefixed key would be erased by the
    /// very purge whose outcome this notice reports.
    static let key = "com.chapterflow.account.lifecycleNotice"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func record(_ notice: AccountLifecycleNotice) {
        defaults.set(notice.rawValue, forKey: Self.key)
    }

    public func takePending() -> AccountLifecycleNotice? {
        guard let raw = defaults.string(forKey: Self.key) else { return nil }
        defaults.removeObject(forKey: Self.key)
        // An unrecognised value is not a notice. Clearing it first means a
        // future build's value cannot wedge this one.
        return AccountLifecycleNotice(rawValue: raw)
    }
}

/// Records nothing and has nothing pending. The default for call sites that are
/// not part of a real account lifecycle (previews, isolated tests).
@MainActor
public struct NoopAccountLifecycleNoticeStore: AccountLifecycleNoticeStoring {
    public init() {}
    public func record(_ notice: AccountLifecycleNotice) {}
    public func takePending() -> AccountLifecycleNotice? { nil }
}
