import Foundation

/// Value-free failure categories for opening required account-local storage.
///
/// Underlying filesystem and SwiftData errors do not cross this boundary, and
/// no category carries a path or account-derived value.
public enum AccountPersistenceLoadFailure: Error, Equatable, Sendable {
    /// The supplied opaque namespace was not a safe, single path component.
    case invalidStorageNamespace
    /// The required account directory could not be created at its configured location.
    case requiredAccountDirectory
    /// The account's SwiftData store could not be opened or migrated.
    case persistentStoreOpenOrMigration
    /// The account's required download directory could not be opened.
    case requiredFileStore
}

/// Required durable resources belonging to exactly one opaque account namespace.
///
/// Construction is kept inside this package so a live resource bundle cannot be
/// assembled with a namespace unrelated to the paths selected by the loader.
public struct AccountPersistenceResources: Sendable {
    /// Opaque, stable storage namespace used to select this resource bundle.
    public let storageNamespace: String
    /// Account-local SwiftData controller opened with the frozen migration plan (shipping V9).
    public let controller: PersistenceController
    /// Account-local download file store.
    public let downloadFileStore: FileStore

    fileprivate init(
        storageNamespace: String,
        controller: PersistenceController,
        downloadFileStore: FileStore
    ) {
        self.storageNamespace = storageNamespace
        self.controller = controller
        self.downloadFileStore = downloadFileStore
    }

    /// Proves whether this bundle belongs to a caller's expected namespace.
    public func matches(storageNamespace: String) -> Bool {
        self.storageNamespace == storageNamespace
    }
}

/// The latest account-store open per loader, read by the session recovery
/// screen to decide whether a consented reset may be offered (CL-063).
///
/// It holds the opaque storage namespace and a closed outcome only; neither is
/// ever logged. Only ``Outcome/storeOpenOrMigrationFailed`` can lead to a reset:
/// a directory, file-store or namespace failure is not a damaged store.
public final class AccountStoreOpenRecorder: @unchecked Sendable {
    public enum Outcome: Equatable, Sendable {
        case opening
        case opened
        /// The SwiftData store could not be opened or migrated.
        case storeOpenOrMigrationFailed
        /// Anything else stopped the load (directory, file store, namespace).
        case otherFailure
    }

    public struct Latest: Equatable, Sendable {
        public let storageNamespace: String
        public let outcome: Outcome
    }

    private let lock = NSLock()
    private var stored: Latest?

    public init() {}

    /// The most recent load attempt's namespace and outcome.
    public var latest: Latest? { lock.withLock { stored } }

    func record(_ storageNamespace: String, _ outcome: Outcome) {
        lock.withLock { stored = Latest(storageNamespace: storageNamespace, outcome: outcome) }
    }
}

/// Boundary used by session composition to open one account's required storage.
public protocol AccountPersistenceLoading: Sendable {
    /// Opens the resource bundle for one opaque, stable storage namespace.
    func load(storageNamespace: String) async throws -> AccountPersistenceResources
}

/// Opens account-local SwiftData and download resources without fallback.
///
/// Production storage lives at:
/// `Application Support/com.chapterflow/accounts/<namespace>/`
/// with `ChapterFlow.private.store` and `Downloads` beneath that directory.
public struct DefaultAccountPersistenceLoader: AccountPersistenceLoading {
    private let accountsRootProvider: @Sendable () throws -> URL
    private let recorder: AccountStoreOpenRecorder?
    #if DEBUG
    /// Runs on each namespace root before its store opens. Only the hermetic
    /// damaged-store factory below sets it.
    private var prepareNamespaceRoot: (@Sendable (URL) -> Void)?
    #endif

    /// Creates the production loader rooted in Application Support.
    /// - Parameter recorder: receives each load's outcome, for the recovery screen.
    public init(recorder: AccountStoreOpenRecorder? = nil) {
        accountsRootProvider = Self.productionAccountsRoot
        self.recorder = recorder
    }

    /// Creates a loader rooted at an explicit directory for deterministic tests.
    init(accountsRoot: URL, recorder: AccountStoreOpenRecorder? = nil) {
        accountsRootProvider = { accountsRoot }
        self.recorder = recorder
    }

    // SwiftData and filesystem setup are synchronous. @concurrent prevents that
    // work from inheriting a caller such as MainActor.
    // swiftlint:disable:next async_without_await
    @concurrent
    public func load(storageNamespace: String) async throws -> AccountPersistenceResources {
        guard Self.isValid(storageNamespace: storageNamespace) else {
            throw AccountPersistenceLoadFailure.invalidStorageNamespace
        }
        recorder?.record(storageNamespace, .opening)
        do {
            let resources = try open(storageNamespace: storageNamespace)
            recorder?.record(storageNamespace, .opened)
            return resources
        } catch AccountPersistenceLoadFailure.persistentStoreOpenOrMigration {
            recorder?.record(storageNamespace, .storeOpenOrMigrationFailed)
            throw AccountPersistenceLoadFailure.persistentStoreOpenOrMigration
        } catch {
            recorder?.record(storageNamespace, .otherFailure)
            throw error
        }
    }

    private func open(storageNamespace: String) throws -> AccountPersistenceResources {
        let accountsRoot: URL
        do {
            accountsRoot = try accountsRootProvider()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AccountPersistenceLoadFailure.requiredAccountDirectory
        }

        try Task.checkCancellation()

        let namespaceRoot = accountsRoot.appending(
            path: storageNamespace,
            directoryHint: .isDirectory
        )
        do {
            try FileManager.default.createDirectory(
                at: namespaceRoot,
                withIntermediateDirectories: true
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AccountPersistenceLoadFailure.requiredAccountDirectory
        }
        StoreProtection.protectDirectory(at: namespaceRoot)
        #if DEBUG
        prepareNamespaceRoot?(namespaceRoot)
        #endif

        try Task.checkCancellation()

        let privateStoreURL = Self.storeURL(namespaceRoot: namespaceRoot)
        let controller: PersistenceController
        do {
            controller = try PersistenceController.makeDefault(
                storage: .privateStore(privateStoreURL)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AccountPersistenceLoadFailure.persistentStoreOpenOrMigration
        }

        try Task.checkCancellation()

        let fileStore: FileStore
        do {
            fileStore = try FileStore(
                root: namespaceRoot.appending(path: "Downloads", directoryHint: .isDirectory)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AccountPersistenceLoadFailure.requiredFileStore
        }
        StoreProtection.protectDirectory(at: fileStore.root)

        try Task.checkCancellation()

        return AccountPersistenceResources(
            storageNamespace: storageNamespace,
            controller: controller,
            downloadFileStore: fileStore
        )
    }

    // MARK: - Consented reset (CL-063)

    // What resetting this namespace's store could keep, read from a copy.
    // Nothing on disk changes.
    // swiftlint:disable:next async_without_await
    @concurrent
    public func measureStoreSalvage(storageNamespace: String) async throws -> StoreSalvage {
        StoreRecoveryManager.measureSalvage(storeURL: try resettableStoreURL(storageNamespace: storageNamespace))
    }

    // Removes this namespace's `ChapterFlow.private.store` (and its `-wal`,
    // `-shm`), rebuilds it and writes `salvage` back. Touches no other file:
    // not the namespace's `Downloads`, not another account, not the App Group.
    // Call only after the person confirmed the reset that `salvage` described.
    // swiftlint:disable:next async_without_await
    @concurrent
    public func resetStore(storageNamespace: String, keeping salvage: StoreSalvage) async throws -> StoreResetOutcome {
        try StoreRecoveryManager.reset(
            storeURL: try resettableStoreURL(storageNamespace: storageNamespace),
            keeping: salvage
        )
    }

    private func resettableStoreURL(storageNamespace: String) throws -> URL {
        guard Self.isValid(storageNamespace: storageNamespace),
              let accountsRoot = try? accountsRootProvider() else {
            throw StoreResetFailure.notResettable
        }
        return Self.storeURL(namespaceRoot: accountsRoot.appending(path: storageNamespace, directoryHint: .isDirectory))
    }

    static func storeURL(namespaceRoot: URL) -> URL {
        namespaceRoot.appending(path: "ChapterFlow.private.store")
    }

    static func productionAccountsRoot() throws -> URL {
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return applicationSupport
            .appending(path: "com.chapterflow", directoryHint: .isDirectory)
            .appending(path: "accounts", directoryHint: .isDirectory)
    }

    static func isValid(storageNamespace: String) -> Bool {
        guard !storageNamespace.isEmpty, storageNamespace.utf8.count <= 128 else {
            return false
        }
        let allowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"
        )
        return storageNamespace.unicodeScalars.allSatisfy(allowed.contains)
    }
}

#if DEBUG
public extension DefaultAccountPersistenceLoader {
    /// A production loader rooted at an explicit directory, for package tests
    /// outside Persistence. Debug only.
    static func forTesting(accountsRoot: URL, recorder: AccountStoreOpenRecorder? = nil) -> Self {
        Self(accountsRoot: accountsRoot, recorder: recorder)
    }

    /// A production loader over a fresh temporary accounts root whose stores
    /// will not open until they are reset: the first open of each namespace
    /// finds a store file that is not a SQLite database. A Try Again finds the
    /// same bytes; the consented reset replaces them with a real store, which
    /// later opens find. The XCUI account store-reset journey uses it so the
    /// production measure, reset and reopen run end to end. Debug only.
    static func hermeticDamagedStoreForTesting(recorder: AccountStoreOpenRecorder? = nil) -> Self {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "cf-hermetic-damaged-accounts-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        var loader = Self(accountsRoot: root, recorder: recorder)
        loader.prepareNamespaceRoot = { namespaceRoot in
            let store = storeURL(namespaceRoot: namespaceRoot)
            guard !FileManager.default.fileExists(atPath: store.path) else { return }
            try? Data("not a SQLite database".utf8).write(to: store)
        }
        return loader
    }
}

/// Deterministic account-loader seam for tests and hermetic previews.
///
/// Each namespace receives its own in-memory SwiftData container and temporary
/// download root. Repeated loads return the same resource identity, mirroring
/// the one-scope-per-account lifetime expected from production composition.
public actor InMemoryAccountPersistenceLoader: AccountPersistenceLoading {
    private let root: URL
    private var resourcesByNamespace: [String: AccountPersistenceResources] = [:]

    public init(root: URL) {
        self.root = root
    }

    public func load(storageNamespace: String) async throws -> AccountPersistenceResources {
        if let resources = resourcesByNamespace[storageNamespace] {
            return resources
        }

        guard DefaultAccountPersistenceLoader.isValid(storageNamespace: storageNamespace) else {
            throw AccountPersistenceLoadFailure.invalidStorageNamespace
        }

        let controller: PersistenceController
        do {
            controller = try PersistenceController.makeDefault(storage: .inMemory)
        } catch {
            throw AccountPersistenceLoadFailure.persistentStoreOpenOrMigration
        }

        let fileStore: FileStore
        do {
            fileStore = try FileStore(
                root: root
                    .appending(path: storageNamespace, directoryHint: .isDirectory)
                    .appending(path: "Downloads", directoryHint: .isDirectory)
            )
        } catch {
            throw AccountPersistenceLoadFailure.requiredFileStore
        }

        let resources = AccountPersistenceResources(
            storageNamespace: storageNamespace,
            controller: controller,
            downloadFileStore: fileStore
        )
        resourcesByNamespace[storageNamespace] = resources
        return resources
    }
}
#endif
