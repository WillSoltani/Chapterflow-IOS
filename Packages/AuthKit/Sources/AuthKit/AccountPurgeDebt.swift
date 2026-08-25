import Foundation

// MARK: - AccountPurgeDebt

/// A local purge a server-confirmed account deletion owes but has not finished.
///
/// The deletion is irreversible the moment the deployed route answers
/// `{ success: true }`. Everything after that — quiescing this account's
/// writers, erasing its stores, removing its downloads — can still be
/// interrupted by a process death, a racing sign-out, or a store that refuses.
/// Without a durable record of the debt those interruptions leave a deleted
/// account's outbox, ledger, notes, cache and downloaded audio on the device
/// permanently, with nothing left that knows they are owed a purge.
///
/// Carries no email, token or display name: the account identifier and the
/// opaque storage namespace are exactly what completing the purge needs.
public struct AccountPurgeDebt: Sendable, Equatable, Codable {
    /// The deleted account's identifier, as the erasure's row predicates use it.
    public let accountID: String
    /// The opaque namespace whose directory and `UserDefaults` keys are owed.
    public let storageNamespace: String

    public init(accountID: String, storageNamespace: String) {
        self.accountID = accountID
        self.storageNamespace = storageNamespace
    }
}

// MARK: - Store

/// A device-level record of a purge owed.
///
/// Device-level for the same reason ``AccountLifecycleNoticeStoring`` is: an
/// account-prefixed key would be erased by the very purge whose completion this
/// records. Unlike the notice this is NOT take-once — it is settled only when a
/// purge has measured the device clear, so an interrupted attempt is retried on
/// the next launch instead of being forgotten.
@MainActor
public protocol AccountPurgeDebtStoring: Sendable {
    /// Records that a confirmed deletion owes a local purge. Called BEFORE any
    /// local removal begins, never after.
    func record(_ debt: AccountPurgeDebt)
    /// The purge still owed, or `nil` when nothing is outstanding.
    func pending() -> AccountPurgeDebt?
    /// Clears the debt. Only a purge that MEASURED the device clear may call
    /// this: settling on "the calls ran" is how a partial purge became a
    /// forgotten one.
    func settle()
}

/// Device-level store backed by `UserDefaults`.
///
/// Global-actor isolation is what makes it `Sendable`; it holds no mutable
/// state of its own.
@MainActor
public struct UserDefaultsAccountPurgeDebtStore: AccountPurgeDebtStoring {
    static let key = "com.chapterflow.account.purgeDebt"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func record(_ debt: AccountPurgeDebt) {
        guard let data = try? JSONEncoder().encode(debt) else { return }
        defaults.set(data, forKey: Self.key)
    }

    public func pending() -> AccountPurgeDebt? {
        guard let data = defaults.data(forKey: Self.key) else { return nil }
        guard let debt = try? JSONDecoder().decode(AccountPurgeDebt.self, from: data) else {
            // A value this build cannot read is not a debt it can settle, and
            // leaving it would wedge every later launch on the same bytes.
            defaults.removeObject(forKey: Self.key)
            return nil
        }
        return debt
    }

    public func settle() {
        defaults.removeObject(forKey: Self.key)
    }
}

/// Records nothing and owes nothing. The default for call sites that are not
/// part of a real account lifecycle (previews, isolated tests).
@MainActor
public struct NoopAccountPurgeDebtStore: AccountPurgeDebtStoring {
    public init() {}
    public func record(_ debt: AccountPurgeDebt) {}
    public func pending() -> AccountPurgeDebt? { nil }
    public func settle() {}
}
