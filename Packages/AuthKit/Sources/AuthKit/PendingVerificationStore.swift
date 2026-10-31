import Foundation

// MARK: - PendingVerificationStoring

/// The one fact a person who has not entered their code needs back after a
/// relaunch: which username is waiting for it.
///
/// The username is the only thing this feature ever stores. The password stays
/// in memory on `AuthFlowModel`, and without it a confirmed code routes to Log In.
@MainActor
public protocol PendingVerificationStoring: Sendable {
    /// The username waiting for a code, or `nil` when none is.
    func load() -> String?
    func save(username: String)
    func clear()
}

/// Device-level store: no account exists yet to scope it to, and it has to
/// survive relaunch. Global-actor isolation is what makes it `Sendable`.
@MainActor
public struct UserDefaultsPendingVerificationStore: PendingVerificationStoring {
    static let key = "com.chapterflow.auth.pendingVerificationUsername"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> String? {
        guard let username = defaults.string(forKey: Self.key), !username.isEmpty else { return nil }
        return username
    }

    public func save(username: String) {
        defaults.set(username, forKey: Self.key)
    }

    public func clear() {
        defaults.removeObject(forKey: Self.key)
    }
}
