import Foundation

// MARK: - PendingVerification

/// A new account that is waiting for its emailed code.
///
/// The two values differ for an account made in the app. Email is an alias in
/// the live user pool: Cognito refuses a username that looks like an email
/// address, and the email names the account only once the code was entered. Until
/// then every request needs `username`, and the reader only ever sees `email`.
public struct PendingVerification: Sendable, Equatable {
    public let username: String
    public let email: String

    public init(username: String, email: String) {
        self.username = username
        self.email = email
    }

    /// Whether what a reader typed at Log In names this account.
    func isNamed(by login: String) -> Bool {
        [username, email].contains { $0.caseInsensitiveCompare(login) == .orderedSame }
    }
}

// MARK: - PendingVerificationStoring

/// What a person who has not entered their code needs back after a relaunch:
/// which account is waiting for it, and the email the code went to.
///
/// Nothing else is ever stored. The password stays in memory on `AuthFlowModel`,
/// and without it a confirmed code routes to Log In.
@MainActor
public protocol PendingVerificationStoring: Sendable {
    /// The account waiting for a code, or `nil` when none is.
    func load() -> PendingVerification?
    func save(_ pending: PendingVerification)
    func clear()
}

/// Device-level store: no account exists yet to scope it to, and it has to
/// survive relaunch. Global-actor isolation is what makes it `Sendable`.
@MainActor
public struct UserDefaultsPendingVerificationStore: PendingVerificationStoring {
    static let key = "com.chapterflow.auth.pendingVerificationUsername"
    static let emailKey = "com.chapterflow.auth.pendingVerificationEmail"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> PendingVerification? {
        guard let username = defaults.string(forKey: Self.key), !username.isEmpty else { return nil }
        // Earlier builds stored what the reader had typed, and nothing else.
        let email = defaults.string(forKey: Self.emailKey) ?? ""
        return PendingVerification(username: username, email: email.isEmpty ? username : email)
    }

    public func save(_ pending: PendingVerification) {
        defaults.set(pending.username, forKey: Self.key)
        defaults.set(pending.email, forKey: Self.emailKey)
    }

    public func clear() {
        defaults.removeObject(forKey: Self.key)
        defaults.removeObject(forKey: Self.emailKey)
    }
}
