import Foundation

// MARK: - AccountStoragePurge

/// Finishes a local purge that a server-confirmed account deletion owed but did
/// not complete — on a later launch, for an account that is already signed out.
///
/// ``LiveAccountErasure`` is the in-session purge: it runs while the account's
/// `PersistenceController`, `FileStore` and `DownloadManager` are all still
/// assembled, and removes each store through the mechanism that owns it. None
/// of those exist on the launch that inherits an unfinished deletion, and
/// rebuilding them for an account the server has deleted would mean opening its
/// store and standing up a network-backed download manager for it.
///
/// So this takes the one path that needs none of them: the account's whole
/// namespace directory — its private SwiftData store and its Downloads file
/// store, and therefore every row and every byte in them — is removed outright,
/// followed by the `UserDefaults` keys the namespace owns. That covers every
/// case of ``AccountLocalStore``.
///
/// Nothing here decides that an account was deleted. It runs only against a
/// debt recorded after the server confirmed one.
@MainActor
public struct AccountStoragePurge {
    private let accountsRoot: @Sendable () throws -> URL
    private let defaultsSuites: [UserDefaults]

    /// The production purge: the same accounts root the account loader opens,
    /// and the same suites the in-session erasure sweeps.
    public init() {
        self.accountsRoot = DefaultAccountPersistenceLoader.productionAccountsRoot
        self.defaultsSuites = AccountDefaultsPurge.productionSuites()
    }

    /// A purge rooted at an explicit directory and suite list, for tests.
    public init(accountsRoot: URL, defaultsSuites: [UserDefaults]) {
        self.accountsRoot = { accountsRoot }
        self.defaultsSuites = defaultsSuites
    }

    /// Removes everything the namespace owns and reports whether a RE-READ found
    /// the device clear of it.
    ///
    /// `false` means the debt is still owed and must be kept: settling on "the
    /// calls ran" is exactly the mistake that let an unfinished purge be
    /// forgotten in the first place.
    public func purge(storageNamespace: String) async -> Bool {
        // The same validation the loader applies before it will open a
        // namespace. A value this rejects addresses no directory of ours, and
        // removing whatever it does address is not this type's business.
        guard DefaultAccountPersistenceLoader.isValid(storageNamespace: storageNamespace) else {
            return false
        }
        let root: URL
        do {
            root = try accountsRoot()
        } catch {
            return false
        }
        let directory = root.appending(path: storageNamespace, directoryHint: .isDirectory)
        let directoryCleared = await removeAccountDirectory(at: directory)
        // Both halves run: a directory that refused to go is no reason to leave
        // the account's preferences and consent decision on the device.
        let defaultsCleared = AccountDefaultsPurge.purge(
            namespace: storageNamespace,
            suites: defaultsSuites
        )
        return directoryCleared && defaultsCleared
    }
}

// Removes one account's storage directory and re-reads to see whether it is
// gone. Off the main actor: this is filesystem work on a launch path, and the
// removal is synchronous — @concurrent prevents it from inheriting a caller
// such as MainActor.
// swiftlint:disable:next async_without_await
@concurrent
private func removeAccountDirectory(at url: URL) async -> Bool {
    let manager = FileManager.default
    let path = url.path(percentEncoded: false)
    if manager.fileExists(atPath: path) {
        try? manager.removeItem(at: url)
    }
    // Measured, not assumed: a directory that could not be removed is reported
    // as still there, and the debt that named it stays owed.
    return !manager.fileExists(atPath: path)
}
