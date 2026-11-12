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
/// followed by the `UserDefaults` keys the namespace owns.
///
/// The namespace is not the whole account, though. What the account published
/// into the shared App Group — the widget snapshot, and what the Share/Action
/// extensions staged — is addressed by the group identifier, not by the
/// namespace, so a directory removal cannot reach it and an interrupted
/// deletion would leave the home-screen widget rendering the deleted account's
/// book. ``AppGroupAccountPurge`` runs here too, and its result is ANDed in;
/// so does the injected book-cover cache eraser
/// (``AccountLocalStore/bookArtworkCache``). Between them, every case of
/// ``AccountLocalStore`` is covered.
///
/// Nothing here decides that an account was deleted. It runs only against a
/// debt recorded after the server confirmed one.
@MainActor
public struct AccountStoragePurge {
    private let accountsRoot: @Sendable () throws -> URL
    private let defaultsSuites: [UserDefaults]
    private let appGroup: AppGroupAccountPurge
    private let eraseBookArtworkCache: @Sendable () async -> Void

    /// The production purge: the same accounts root the account loader opens,
    /// the same suites the in-session erasure sweeps, and the same App Group
    /// the in-session erasure clears.
    ///
    /// - Parameter eraseBookArtworkCache: erases the process's book-cover
    ///   cache (``AccountLocalStore/bookArtworkCache``); the composition root
    ///   passes `BookArtworkCache.eraseAll()`, pinned by an AppFeature source
    ///   scan. The default erases nothing, for the reason
    ///   ``LiveAccountErasure/init(resources:downloads:appGroup:defaultsSuites:eraseBookArtworkCache:)``
    ///   gives.
    public init(eraseBookArtworkCache: @escaping @Sendable () async -> Void = {}) {
        self.accountsRoot = DefaultAccountPersistenceLoader.productionAccountsRoot
        self.defaultsSuites = AccountDefaultsPurge.productionSuites()
        self.appGroup = .production()
        self.eraseBookArtworkCache = eraseBookArtworkCache
    }

    /// A purge rooted at an explicit directory, suite list and App Group, for
    /// tests. The App Group has no default for the reason
    /// ``LiveAccountErasure/init(resources:downloads:appGroup:defaultsSuites:eraseBookArtworkCache:)``
    /// gives.
    public init(
        accountsRoot: URL,
        defaultsSuites: [UserDefaults],
        appGroup: AppGroupAccountPurge,
        eraseBookArtworkCache: @escaping @Sendable () async -> Void = {}
    ) {
        self.accountsRoot = { accountsRoot }
        self.defaultsSuites = defaultsSuites
        self.appGroup = appGroup
        self.eraseBookArtworkCache = eraseBookArtworkCache
    }

    /// Removes everything the namespace owns and reports whether a RE-READ found
    /// the device clear of it.
    ///
    /// `false` means the debt is still owed and must be kept: settling on "the
    /// calls ran" is exactly the mistake that let an unfinished purge be
    /// forgotten in the first place.
    ///
    /// The answer covers the stores the account owns. The staged captures the
    /// App Group purge keeps by policy are not among them, so they cannot keep
    /// a debt owed forever; they are read separately, through
    /// ``unattributedCaptureResidue()``, for what the notice may say.
    /// - Parameters:
    ///   - storageNamespace: the account's private namespace directory and key
    ///     prefix.
    ///   - accountID: the deleted account's server subject, recorded on the
    ///     purge debt alongside the namespace. It is here for one reason: the
    ///     staged extension captures in the shared App Group are stamped per
    ///     account, and without it this purge would empty the whole outbox and
    ///     destroy whatever another account on this device had staged.
    public func purge(storageNamespace: String, accountID: String) async -> Bool {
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
        // Every half runs: a directory that refused to go is no reason to leave
        // the account's preferences and consent decision on the device, or to
        // leave its streak and continue-reading card on the home screen.
        let defaultsCleared = AccountDefaultsPurge.purge(
            namespace: storageNamespace,
            suites: defaultsSuites
        )
        let appGroupCleared = await appGroup.purge(
            accountFingerprint: AccountFingerprint.of(accountSubject: accountID),
            storageNamespace: storageNamespace
        ).isComplete
        // The cover cache, process-wide (CL-176): this debt is settled only
        // after the injected eraser has returned.
        await eraseBookArtworkCache()
        return directoryCleared && defaultsCleared && appGroupCleared
    }

    /// The staged captures the App Group still holds that might have been the
    /// erased account's (CAPTURE-RESIDUE, CL-029): `nil` when unread, never a
    /// guessed zero. Read after ``purge(storageNamespace:accountID:)``.
    public func unattributedCaptureResidue() -> Int? {
        appGroup.unattributedCaptureResidue()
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
