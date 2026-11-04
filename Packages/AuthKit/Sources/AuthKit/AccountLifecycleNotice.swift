import Foundation

// MARK: - AccountLifecycleNotice

/// The one fact the signed-out entry surface may state about the session that
/// just ended.
///
/// Recorded only after the server or Cognito confirmed the change, and carries
/// no account identifier, email, or token — it says what happened, never to whom.
public enum AccountLifecycleNotice: String, Sendable, Equatable, CaseIterable {
    /// The account was deleted and cannot be reopened by the user, and the
    /// local purge that followed removed everything it named.
    case deleted
    /// The account was deleted, and the purge that followed could NOT remove
    /// everything — a download that refused to delete, a store that threw, or a
    /// build with no erasure wired at all.
    ///
    /// A separate case because this is the only deletion confirmation the user
    /// ever reads: sign-out tears the Settings sheet down within a frame of it
    /// committing its own receipt, so a partial purge that is not carried across
    /// this boundary is silently upgraded to a clean one.
    case deletedWithDataRemaining
    /// The account was deactivated and comes back on the next sign-in.
    case deactivated
    /// The server reported the account deleted (deleted on the web or by an
    /// admin) and this session ended, before any local purge had run. The purge
    /// is owed and runs at the next launch; nothing has measured it, so this
    /// says nothing was removed yet (REMOTE-DELETE, CL-026).
    case deletedOnServer
    /// Cognito ended the session: a refresh proved it unrecoverable, or a launch
    /// found a prior session it could not restore. Never recorded for a sign-out
    /// the reader asked for, a launch with no session, or a transient failure.
    case sessionExpired

    /// The notice a confirmed deletion earns, given what the purge measured.
    ///
    /// `isComplete` is the receipt's own answer (`AccountErasureReceipt`), which
    /// is false whenever any account-owned store was not removed.
    public static func deletion(isComplete: Bool) -> AccountLifecycleNotice {
        isComplete ? .deleted : .deletedWithDataRemaining
    }

    /// The plain confirmation the entry surface shows once.
    public var message: String {
        switch self {
        case .deleted:
            return "Your account has been deleted and its data removed from this device."
        case .deletedWithDataRemaining:
            return """
            Your account has been deleted. Some of its data could not be removed \
            from this device; deleting the app removes what is left.
            """
        case .deactivated:
            return "Your account is deactivated. Sign in again to reactivate it."
        case .deletedOnServer:
            return String(localized: """
            This account was deleted, so you've been signed out. Its data on this device \
            hasn't been removed yet.
            """)
        case .sessionExpired:
            return String(localized: "Your session expired. Sign in again to continue.")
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

extension AccountLifecycleNoticeStoring {
    /// Records the session-expired notice unless a notice is already pending.
    /// A deletion or deactivation revokes the session, so its teardown can race
    /// a failing refresh; the expiry must not replace what actually happened.
    func recordSessionExpiredUnlessPending() {
        record(takePending() ?? .sessionExpired)
    }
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
