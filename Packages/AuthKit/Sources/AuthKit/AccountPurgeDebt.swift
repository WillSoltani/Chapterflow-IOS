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
    /// The newest purge still owed, or `nil` when nothing is outstanding.
    func pending() -> AccountPurgeDebt?
    /// Settles the debt returned by `pending()`, and only that one. This is the
    /// single-slot primitive the default `settle(storageNamespace:)` builds on;
    /// production callers settle by namespace. Call only after a purge measures
    /// that account's stores clear.
    func settle()
    /// Every outstanding purge, in record order.
    func pendingDebts() -> [AccountPurgeDebt]
    /// Clears only the debt whose namespace was measured clear.
    func settle(storageNamespace: String)
}

public extension AccountPurgeDebtStoring {
    func pendingDebts() -> [AccountPurgeDebt] {
        pending().map { [$0] } ?? []
    }

    func settle(storageNamespace: String) {
        guard pending()?.storageNamespace == storageNamespace else { return }
        settle()
    }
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
        var debts = pendingDebts()
        debts.removeAll { $0.storageNamespace == debt.storageNamespace }
        debts.append(debt)
        save(debts)
    }

    public func pending() -> AccountPurgeDebt? {
        pendingDebts().last
    }

    public func pendingDebts() -> [AccountPurgeDebt] {
        guard let value = defaults.object(forKey: Self.key) else { return [] }
        if let data = value as? Data {
            let decoder = JSONDecoder()
            if let debts = try? decoder.decode([AccountPurgeDebt].self, from: data) {
                return debts
            }
            // Earlier builds stored one object under the same key.
            if let debt = try? decoder.decode(AccountPurgeDebt.self, from: data) {
                return [debt]
            }
        }
        // An unreadable value would wedge every later launch on the same bytes.
        defaults.removeObject(forKey: Self.key)
        return []
    }

    public func settle() {
        guard let debt = pending() else { return }
        settle(storageNamespace: debt.storageNamespace)
    }

    public func settle(storageNamespace: String) {
        let debts = pendingDebts()
        let remaining = debts.filter { $0.storageNamespace != storageNamespace }
        guard remaining.count != debts.count else { return }
        save(remaining)
    }

    private func save(_ debts: [AccountPurgeDebt]) {
        if debts.isEmpty {
            defaults.removeObject(forKey: Self.key)
        } else if let data = try? JSONEncoder().encode(debts) {
            defaults.set(data, forKey: Self.key)
        }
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
