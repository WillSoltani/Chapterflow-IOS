import Foundation
import Testing
@testable import Persistence

/// The enumeration guard for the shared App Group.
///
/// ``AccountLocalStore`` says "the list is the enumeration, not a sample", and
/// for the account's own namespace a schema test keeps that true. The App Group
/// had no such guard: the widget snapshot and the extension outbox live outside
/// every namespace, so a new writer could put account content there and no test
/// would notice that the deletion flow's "removed from this device" had quietly
/// stopped being true.
///
/// This reads the shipping sources — not a copy — finds every file that reaches
/// the App Group, and requires each one to be classified. A new writer fails
/// this suite until someone says which store erases it, or names the exclusion
/// and the reason.
@Suite("App Group surface guard")
struct AppGroupSurfaceGuardTests {

    // MARK: - Disposition

    /// What an account erasure does about one file's use of the App Group.
    enum Disposition {
        /// The file puts this account's content in the App Group, and this
        /// store is what removes it.
        case erasedBy(AccountLocalStore)
        /// The file writes something an erasure deliberately leaves, for this
        /// documented reason.
        case excluded(AccountErasureExclusion)
        /// The file only READS the App Group. Nothing it does can leave account
        /// content behind.
        case readsOnly
        /// The file IS the erasure, or declares the identifier it works from.
        case erasureItself
        /// Hermetic UI-test support, reachable only under the test bypass.
        case testSupportOnly
        /// The App Group appears only in prose.
        case documentationOnly
    }

    /// Every product source that reaches the App Group, and what the erasure
    /// does about it. Repo-relative paths; `Tests/` is excluded by the scan.
    static let inventory: [String: Disposition] = [
        // — Persistence: the App Group itself
        "Packages/Persistence/Sources/Persistence/Persistence.swift": .erasureItself,
        "Packages/Persistence/Sources/Persistence/Offline/AccountErasure.swift": .erasureItself,
        "Packages/Persistence/Sources/Persistence/Offline/AppGroupAccountErasure.swift":
            .erasureItself,

        // — Widget-facing account content
        "Packages/Persistence/Sources/Persistence/SharedStateWriter.swift":
            .erasedBy(.appGroupWidgetSnapshot),
        "Packages/Persistence/Sources/Persistence/AppGroupSnapshotContainer.swift":
            .erasedBy(.appGroupWidgetSnapshot),
        // The staged cover asset (WP-COVER-02). Part of the widget snapshot,
        // not a store of its own: a snapshot cleared of everything but its
        // artwork is not cleared.
        "Packages/Persistence/Sources/Persistence/WidgetArtworkStore.swift":
            .erasedBy(.appGroupWidgetSnapshot),
        "Packages/Persistence/Sources/Persistence/SharedStateReader.swift": .readsOnly,
        "ChapterflowWidgets/WidgetDataReader.swift": .readsOnly,

        // — Staged by extensions and external surfaces
        "Packages/Persistence/Sources/Persistence/ExtensionOutbox.swift":
            .erasedBy(.appGroupExtensionStaging),
        // The storage behind that key: it opens the App Group suite and writes
        // the staged rows the extensions commit through it.
        "Packages/Persistence/Sources/Persistence/ExtensionCapture.swift":
            .erasedBy(.appGroupExtensionStaging),
        "SharedExtensionKit/ExtensionOutboxWriter.swift":
            .erasedBy(.appGroupExtensionStaging),
        // The name a staged row is stamped with: published by the app when a
        // session activates, cleared when it ends, and removed with the rest of
        // the account's App Group content.
        "Packages/Persistence/Sources/Persistence/SharedCaptureIdentity.swift":
            .erasedBy(.appGroupExtensionStaging),
        "Packages/AppFeature/Sources/AppFeature/AppModel+P89.swift": .readsOnly,
        "Packages/AppFeature/Sources/AppFeature/AppModel+AudioControl.swift": .readsOnly,
        // The extension half of capture attribution. It READS the fingerprint
        // the app published and writes nothing, so an account's deletion has
        // nothing of its to remove.
        "SharedExtensionKit/ExtensionTokenCheck.swift": .readsOnly,

        // — Files in the shared container
        "Packages/Persistence/Sources/Persistence/FileStore.swift":
            .erasedBy(.appGroupSharedDownloads),
        // The app's own store, in the same container and deliberately left: it
        // holds the guest browse cache rather than an account's rows, and the
        // process holds it open for its whole life.
        "Packages/Persistence/Sources/Persistence/SwiftDataStack.swift":
            .excluded(.appGroupSharedAppStore),
        "Packages/Persistence/Sources/Persistence/StoreRecoveryManager.swift":
            .excluded(.appGroupSharedAppStore),

        // — Account-prefixed presentation keys that happen to live in the group
        //   suite. Swept by `AccountDefaultsPurge` under `account.<namespace>.`.
        "Packages/Persistence/Sources/Persistence/AppPreferences.swift":
            .erasedBy(.accountDefaults),
        "Packages/Persistence/Sources/Persistence/KeyValueStore.swift":
            .erasedBy(.accountDefaults),
        "Packages/Persistence/Sources/Persistence/DailyGoalStore.swift":
            .erasedBy(.accountDefaults),

        // — Deliberately not erased
        "Packages/Persistence/Sources/Persistence/Keychain.swift":
            .excluded(.keychainSessionTokens),
        "Packages/AppFeature/Sources/AppFeature/Intents/ReadingFocusFilterIntent.swift":
            .excluded(.deviceLevelSettings),
        "Packages/AppFeature/Sources/AppFeature/AppModel+P86.swift": .readsOnly,

        // — Neither writer nor reader
        "ChapterFlow/TestSupport/CFAppLaunchSupport.swift": .testSupportOnly,
        "Packages/EngagementFeature/Sources/EngagementFeature/EngagementFeature.swift":
            .documentationOnly,
    ]

    /// What an account's deletion does about one path in the App Group
    /// container.
    enum PathDisposition {
        /// ``AppGroupAccountPurge`` removes it.
        case removed
        /// The purge leaves it standing, for this documented reason.
        case excluded(AccountErasureExclusion)
    }

    /// The container paths, the file that puts each one there, and what the
    /// deletion does about it. Every
    /// `containerURL(forSecurityApplicationGroupIdentifier:)` call site in the
    /// app is here or is the erasure itself.
    ///
    /// Naming a path was once the same as removing it, and that is how the
    /// purge came to unlink `ChapterFlow.store` — the app's own store, open for
    /// the life of the process — along with the account's surfaces. A path now
    /// has to say which it is.
    static let containerCallSites: [String: [(String, PathDisposition)]] = [
        "Packages/Persistence/Sources/Persistence/AppGroupSnapshotContainer.swift":
            [(AppGroupContainerPaths.widgetSnapshotStore, .removed)],
        "Packages/Persistence/Sources/Persistence/SwiftDataStack.swift":
            [(AppGroupContainerPaths.sharedMainStore, .excluded(.appGroupSharedAppStore))],
        "Packages/Persistence/Sources/Persistence/StoreRecoveryManager.swift":
            [(AppGroupContainerPaths.sharedMainStore, .excluded(.appGroupSharedAppStore))],
        "Packages/Persistence/Sources/Persistence/FileStore.swift":
            [(AppGroupContainerPaths.sharedDownloadsDirectory, .removed)],
        "Packages/Persistence/Sources/Persistence/WidgetArtworkStore.swift":
            [(AppGroupContainerPaths.widgetArtworkDirectory, .removed)],
        // The widget READS the staged asset out of the same directory. It is a
        // call site all the same, and it is here so the enumeration stays the
        // enumeration.
        "ChapterflowWidgets/WidgetDataReader.swift":
            [(AppGroupContainerPaths.widgetArtworkDirectory, .removed)],
    ]

    /// What a product source does with the app-level persistence bundle — the
    /// one live connection to the App Group's `ChapterFlow.store`.
    enum SharedStoreUse {
        /// Declares, opens or carries the bundle; writes no rows of its own.
        case bootstrapOnly
        /// Writes the signed-out browse cache: the guest catalog and search
        /// index, owned by no account.
        case guestBrowsingCache
        /// Deletes through it — the sign-out wiper that retains unsynced
        /// writes.
        case signOutRetentionWiper
    }

    /// Every product source that can reach `AppPersistenceResources`, and what
    /// it does with the store behind it.
    ///
    /// ``AccountErasureExclusion/appGroupSharedAppStore`` makes two claims: the
    /// shared store holds guest state, and no account writes account-scoped
    /// rows into it. Both are claims about this list. A new consumer fails this
    /// suite until someone says which it is — and an account-scoped writer
    /// landing here would make the exclusion false, which is a change to the
    /// store's disposition, not to a comment.
    static let appLevelPersistenceConsumers: [String: SharedStoreUse] = [
        "Packages/Persistence/Sources/Persistence/AppPersistenceBootstrap.swift":
            .bootstrapOnly,
        "Packages/AppFeature/Sources/AppFeature/AppModel.swift": .bootstrapOnly,
        "Packages/AppFeature/Sources/AppFeature/AppBootstrapDebugSupport.swift":
            .bootstrapOnly,
        "Packages/AppFeature/Sources/AppFeature/AppEnvironment.swift": .guestBrowsingCache,
        "Packages/AppFeature/Sources/AppFeature/ConfiguredAppRootView.swift":
            .signOutRetentionWiper,
    ]

    static let containerEraser =
        "Packages/Persistence/Sources/Persistence/Offline/AppGroupAccountErasure.swift"

    // MARK: - Source scanning

    /// Product source roots. `Tests/` is skipped: a test suite of its own is
    /// not a surface a deleted account's data can survive in.
    private static let scannedRoots = [
        "Packages",
        "ChapterFlow",
        "ChapterflowWidgets",
        "ShareExtension",
        "ActionExtension",
        "NotificationService",
        "NotificationContent",
        "SharedExtensionKit",
    ]

    private static let appGroupTokens = [
        "group.com.chapterflow",
        "AppGroup.identifier",
        "forSecurityApplicationGroupIdentifier",
    ]

    static func repositoryRoot() throws -> URL {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<10 {
            let manager = FileManager.default
            let packages = dir.appending(path: "Packages").path(percentEncoded: false)
            let widgets = dir.appending(path: "ChapterflowWidgets").path(percentEncoded: false)
            if manager.fileExists(atPath: packages), manager.fileExists(atPath: widgets) {
                return dir
            }
            dir = dir.deletingLastPathComponent()
        }
        throw GuardFailure.repositoryRootNotFound
    }

    enum GuardFailure: Error { case repositoryRootNotFound }

    static func source(at relativePath: String) throws -> String {
        try String(
            contentsOf: repositoryRoot().appending(path: relativePath),
            encoding: .utf8
        )
    }

    /// Every product source containing any of `tokens`, as repo-relative paths.
    static func filesContaining(_ tokens: [String]) throws -> Set<String> {
        let root = try repositoryRoot()
        let manager = FileManager.default
        var found: Set<String> = []
        for scanned in scannedRoots {
            let base = root.appending(path: scanned, directoryHint: .isDirectory)
            guard let walker = manager.enumerator(
                at: base,
                includingPropertiesForKeys: nil
            ) else { continue }
            let rootPath = root.path(percentEncoded: false)
            for case let url as URL in walker where url.pathExtension == "swift" {
                // A directory URL's path can carry a trailing slash; trimming
                // the prefix and then the separator survives either form.
                let relative = String(
                    url.path(percentEncoded: false)
                        .dropFirst(rootPath.hasSuffix("/") ? rootPath.count : rootPath.count + 1)
                )
                guard !relative.contains("/Tests/"), !relative.contains("/.build/") else {
                    continue
                }
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                if tokens.contains(where: { text.contains($0) }) {
                    found.insert(relative)
                }
            }
        }
        return found
    }

    // MARK: - Guards

    @Test("every source that reaches the App Group is classified")
    func everyAppGroupSourceIsClassified() throws {
        let found = try Self.filesContaining(Self.appGroupTokens)
        #expect(!found.isEmpty)
        let classified = Set(Self.inventory.keys)

        // A new writer, or a new reader, of the App Group. Classify it: name
        // the store that erases what it writes, or the exclusion that says why
        // an account's deletion leaves it.
        #expect(found.subtracting(classified).isEmpty)
        // A classified file that no longer exists, or no longer touches the App
        // Group. The inventory is a claim about the code, so it goes stale too.
        #expect(classified.subtracting(found).isEmpty)
    }

    @Test("every classified writer names a store the erasure actually runs")
    func everyWriterNamesARunningEraser() {
        let appGroupBacked = Set(AccountErasureRegistry.appGroupBacked)
        let namespaceBacked = Set(
            AccountErasureRegistry.storeBacked + AccountErasureRegistry.externallyBacked
        )
        for (path, disposition) in Self.inventory {
            guard case let .erasedBy(store) = disposition else { continue }
            #expect(
                appGroupBacked.contains(store) || namespaceBacked.contains(store),
                "\(path) names \(store), which no erasure mechanism claims"
            )
        }
        // And the App Group stores are claimed by exactly the App Group purge.
        #expect(appGroupBacked.isDisjoint(with: namespaceBacked))
    }

    @Test("every App Group container call site is removed by the purge, or excluded by name")
    func containerCallSitesAreCovered() throws {
        let found = try Self.filesContaining(["forSecurityApplicationGroupIdentifier"])
        #expect(found == Set(Self.containerCallSites.keys).union([Self.containerEraser]))

        let removed = Set([
            AppGroupContainerPaths.widgetSnapshotStore,
            AppGroupContainerPaths.sharedDownloadsDirectory,
            AppGroupContainerPaths.widgetArtworkDirectory,
        ])
        for (path, entries) in Self.containerCallSites {
            let text = try Self.source(at: path)
            for (name, disposition) in entries {
                // The mapping is read out of the file, not asserted about it.
                #expect(text.contains("\"\(name)\""), "\(path) no longer writes \(name)")
                switch disposition {
                case .removed:
                    #expect(removed.contains(name))
                case .excluded(let exclusion):
                    // A path the purge leaves must be named as left, with a
                    // reason a reader can check — and must not also be claimed
                    // as removed.
                    #expect(AccountErasureExclusion.allCases.contains(exclusion))
                    #expect(!removed.contains(name), "\(name) is both left and removed")
                }
            }
        }
    }

    /// The exclusion's own claim, guarded. `ChapterFlow.store` is left standing
    /// because it is the app's store and not an account's — which is only true
    /// while nothing account-scoped is wired to the bundle that opens it.
    @Test("the shared app store has only the consumers its exclusion names")
    func appLevelStoreConsumersAreEnumerated() throws {
        let found = try Self.filesContaining(["AppPersistenceResources"])
        #expect(!found.isEmpty)
        // A new consumer of the app-level bundle. Say what it does with the
        // store: browse cache, sign-out wiper, or neither.
        #expect(found == Set(Self.appLevelPersistenceConsumers.keys))
        #expect(AccountErasureExclusion.allCases.contains(.appGroupSharedAppStore))

        // The one consumer that writes through it writes GUEST rows: the
        // repository it builds is handed straight to the guest wrapper.
        let environment = try Self.source(
            at: "Packages/AppFeature/Sources/AppFeature/AppEnvironment.swift"
        )
        #expect(environment.contains("GuestPublicLibraryRepository(base: publicRepository)"))
        // And an account's own rows are opened from the account loader instead,
        // under its namespace — never from the bundle above.
        let scope = try Self.source(
            at: "Packages/AppFeature/Sources/AppFeature/SessionScope.swift"
        )
        #expect(scope.contains("let persistence: AccountPersistenceResources"))
    }

    @Test("every shared-state key the writer declares is a key the erasure removes")
    func everySharedStateKeyIsErased() throws {
        let text = try Self.source(
            at: "Packages/Persistence/Sources/Persistence/SharedStateWriter.swift"
        )
        let pattern = try NSRegularExpression(pattern: "\"shared\\.[A-Za-z]+\"")
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let declared = Set(pattern.matches(in: text, range: range).compactMap { match -> String? in
            guard let found = Range(match.range, in: text) else { return nil }
            return String(text[found]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        })

        #expect(declared.count >= 14)
        // A key declared and left out of `all` survives the purge, and the
        // widget that reads it goes on rendering the deleted account's data.
        #expect(declared == Set(SharedStateKeys.all))
    }

    @Test("the widget reads no App Group key the erasure leaves behind")
    func widgetReadsOnlyErasedKeys() throws {
        let text = try Self.source(at: "ChapterflowWidgets/WidgetDataReader.swift")
        let pattern = try NSRegularExpression(pattern: "\"[a-z][A-Za-z]*\\.[A-Za-z.]+\"")
        var read: Set<String> = []
        for line in text.components(separatedBy: .newlines) {
            // SF Symbol names and deep-link URLs are dotted literals too, and
            // neither is a stored key.
            guard !line.contains("systemName"),
                  !line.contains("systemImage"),
                  !line.contains("://") else { continue }
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            for match in pattern.matches(in: line, range: range) {
                guard let found = Range(match.range, in: line) else { continue }
                read.insert(
                    String(line[found]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                )
            }
        }

        #expect(read.contains(SharedStateKeys.continueBookTitle))
        let erased = Set(
            SharedStateKeys.all
                + AppGroupAccountKeys.extensionStaging
                + [AppGroup.identifier]
        )
        // Anything else is a key the widget can render and the purge does not
        // reach — the exact shape of the bug this suite exists to prevent.
        let unerased = read.subtracting(erased)
        #expect(unerased.isEmpty, "widget reads unerased App Group keys: \(unerased)")
    }
}
