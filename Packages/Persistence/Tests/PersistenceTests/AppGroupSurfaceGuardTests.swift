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
/// This reads the shipping sources — not a copy — finds every file that holds
/// one of ``appGroupTokens``, and requires each one to be classified. A new
/// writer fails this suite until someone says which store erases it, or names
/// the exclusion and the reason.
///
/// What "reaches the App Group" means here is exactly what those tokens
/// match, compared with whitespace removed (``containsAny(_:of:)``): the
/// group's own spellings; the stores whose suite DEFAULTS to the group, in the
/// spellings that can leave that default in place (`KeyValueStore()`,
/// `AppPreferences(keyPrefix:`, `DailyGoalStore.shared`, `SharedStateReader(`,
/// `ExtensionOutbox()`, a declared `defaults: UserDefaults?`, an implicit-member
/// default such as `store: DailyGoalStore = .shared`, and the rest the list
/// names); the group's container types and factories; and the extension
/// kit's `commitToOutbox(` and `resolveCaptureSession(`, whose storage
/// defaults to the group. ``defaultedForms`` pins a synthetic line for each
/// spelling named here.
///
/// What it does NOT match, and so does not claim to find:
/// - a store handed a `defaults:` value that is an optional nil at run time
///   but is not declared `defaults: UserDefaults?` in the same file (for
///   example a `UserDefaults(suiteName:)` that fails and is passed on);
/// - a `Type.init(…)` spelling, a typealias of a store type, or a store
///   constructed through a generic or a protocol-typed factory;
/// - TRANSITIVE reach: a file that builds a type whose own default builds a
///   store (`WhatsNewModel()` → `WhatsNewStore()` → `KeyValueStore()`). The
///   file holding the store's construction is the one classified.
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
        /// Reached only inside `#if DEBUG` previews, which Xcode's canvas runs
        /// and no account session does.
        case previewOnly
        /// Reached only through a store argument's DEFAULT, or a render seam
        /// that builds one. A write through that default has no
        /// `account.<namespace>.` prefix and `AccountDefaultsPurge` does not
        /// sweep it: no erasure is claimed. The session's stores are classified
        /// where built (`SessionPresentationStores.swift`); whether every
        /// shipping caller passes its own is NOT checked by this suite.
        case defaultedStoreOnly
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
        // The staged cover asset (WP-COVER-02). Part of the widget snapshot,
        // not a store of its own: a snapshot cleared of everything but its
        // artwork is not cleared.
        "Packages/Persistence/Sources/Persistence/WidgetArtworkStore.swift":
            .erasedBy(.appGroupWidgetSnapshot),
        "Packages/Persistence/Sources/Persistence/SharedStateReader.swift": .readsOnly,
        "ChapterflowWidgets/WidgetDataReader.swift": .readsOnly,
        // The widget's owner rule (WP-ID-01B): reads the stamp and the identity.
        "SharedExtensionKit/WidgetSnapshotOwnership.swift": .readsOnly,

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
        // CL-106: no Focus filter writes the Focus key now; P86 only reads it and the owned snapshot.
        "Packages/AppFeature/Sources/AppFeature/AppModel+P86.swift": .readsOnly,

        // — Neither writer nor reader
        "ChapterFlow/TestSupport/CFAppLaunchSupport.swift": .testSupportOnly,
        "Packages/EngagementFeature/Sources/EngagementFeature/EngagementFeature.swift":
            .documentationOnly,

        // ——— Found once the scan matched defaulted stores (CL-150) ———

        // — The erasure, and prose
        // Finishes an interrupted deletion on a later launch; it runs
        // `AppGroupAccountPurge.production()`.
        "Packages/Persistence/Sources/Persistence/Offline/AccountStoragePurge.swift": .erasureItself,
        "Packages/Persistence/Sources/Persistence/SharedAppStateSnapshot.swift": .documentationOnly,
        "Packages/ReaderFeature/Sources/ReaderFeature/Session/ReadingActivitySurface.swift": .documentationOnly,
        "ChapterFlow/LiveActivities/ReadingSessionActivityManager.swift": .documentationOnly,

        // — The widget snapshot, through `SharedStateWriter.shared`: the one
        //   process writer the erase seal covers
        // Also defaults `SharedCaptureIdentityStore()`, erased with
        // `.appGroupExtensionStaging`.
        "Packages/AppFeature/Sources/AppFeature/AppModel.swift": .erasedBy(.appGroupWidgetSnapshot),
        // Also assembles the erasure's App Group purge (`appGroup: .production()`).
        "Packages/AppFeature/Sources/AppFeature/SessionFeatureModels.swift": .erasedBy(.appGroupWidgetSnapshot),
        "Packages/AppFeature/Sources/AppFeature/SessionScope.swift": .erasedBy(.appGroupWidgetSnapshot),
        "Packages/EngagementFeature/Sources/EngagementFeature/Repository/EngagementRepository.swift": .erasedBy(.appGroupWidgetSnapshot),
        // Opens nothing itself: it renders the cover bytes `WidgetArtworkStore`
        // stages, sized by that store's constants.
        "Packages/LibraryFeature/Sources/LibraryFeature/Artwork/WidgetCoverProducer.swift": .erasedBy(.appGroupWidgetSnapshot),
        "ChapterFlow/LiveActivities/LiveActivityInstaller.swift": .readsOnly,

        // — Extension staging and the capture identity
        "Packages/AppFeature/Sources/AppFeature/AppModel+Extensions.swift": .erasedBy(.appGroupExtensionStaging),
        "Packages/AppFeature/Sources/AppFeature/SessionCoordinator.swift": .erasedBy(.appGroupExtensionStaging),
        // `commitToOutbox(item)` takes the kit's default App Group storage.
        "ShareExtension/ShareView.swift": .erasedBy(.appGroupExtensionStaging),
        "ActionExtension/ActionView.swift": .erasedBy(.appGroupExtensionStaging),
        // `resolveCaptureSession()` reads the published fingerprint; nothing written.
        "ShareExtension/ShareViewController.swift": .readsOnly,
        "ActionExtension/ActionViewController.swift": .readsOnly,

        // — The session's own presentation stores. The account store is under
        //   `account.<namespace>.`, which `AccountDefaultsPurge` sweeps; the
        //   guest store's `guest.` prefix is guest state, owned by no account.
        "Packages/AppFeature/Sources/AppFeature/SessionPresentationStores.swift": .erasedBy(.accountDefaults),

        // — Install-level markers the shipping app writes through the
        //   defaulted, unprefixed store. No account content; an erasure
        //   leaves them.
        // The last good app config and the dismissed update-nudge version
        // (`AppEnvironment.swift` builds it with the default store).
        "Packages/AppFeature/Sources/AppFeature/AppConfigService.swift": .excluded(.deviceLevelSettings),
        // The last version the review prompt ran for.
        "Packages/AppFeature/Sources/AppFeature/ReviewPromptWiring.swift": .excluded(.deviceLevelSettings),
        // The last version What's New was shown for; the app appearance (OD-18).
        "Packages/SettingsFeature/Sources/SettingsFeature/WhatsNew/WhatsNewStore.swift": .excluded(.deviceLevelSettings),
        "Packages/AppFeature/Sources/AppFeature/AppRootView+Appearance.swift": .excluded(.deviceLevelSettings), // OD-18

        // — A defaulted store argument or a render seam; the session passes
        //   its own store (see `defaultedStoreOnly`)
        "Packages/LibraryFeature/Sources/LibraryFeature/Model/BookPreferencesModel.swift": .defaultedStoreOnly,
        "Packages/LibraryFeature/Sources/LibraryFeature/Model/SearchModel.swift": .defaultedStoreOnly,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/GlobalSearchView.swift": .defaultedStoreOnly,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/BookDetailView.swift": .defaultedStoreOnly,
        // The render seam `init(model:bookDetailRepository:)`, plus previews.
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/DiscoverView.swift": .defaultedStoreOnly,
        "Packages/PaywallFeature/Sources/PaywallFeature/EntitlementService.swift": .defaultedStoreOnly,
        "Packages/ReaderFeature/Sources/ReaderFeature/Appearance/ReaderTypeface.swift": .defaultedStoreOnly,
        "Packages/ReaderFeature/Sources/ReaderFeature/Controls/ReaderControlSurface.swift": .defaultedStoreOnly,
        "Packages/ReaderFeature/Sources/ReaderFeature/Controls/ReaderControlsModel.swift": .defaultedStoreOnly,
        "Packages/ReaderFeature/Sources/ReaderFeature/Models/ReaderModel.swift": .defaultedStoreOnly,
        "Packages/ReaderFeature/Sources/ReaderFeature/Models/ReaderModel+Connectivity.swift": .defaultedStoreOnly,
        "Packages/ReaderFeature/Sources/ReaderFeature/Repository/LiveReaderRepository.swift": .defaultedStoreOnly,
        // Defaults `DailyGoalStore = .shared` (unprefixed) and
        // `SharedStateWriter.shared` (erased with the widget snapshot).
        "Packages/EngagementFeature/Sources/EngagementFeature/DailyGoal/DailyGoalModel.swift": .defaultedStoreOnly,

        // — Previews only
        "Packages/AIFeature/Sources/AIFeature/Views/Audio/MiniPlayerBar.swift": .previewOnly,
        "Packages/AIFeature/Sources/AIFeature/Views/Audio/NowPlayingView.swift": .previewOnly,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/CategoryDetailView.swift": .previewOnly,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/HomeView.swift": .previewOnly,
        "Packages/LibraryFeature/Sources/LibraryFeature/Views/LibraryView.swift": .previewOnly,
        "Packages/NotificationsFeature/Sources/NotificationsFeature/NotificationSettingsView.swift": .previewOnly,
        "Packages/SettingsFeature/Sources/SettingsFeature/SettingsView+Previews.swift": .previewOnly,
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

    /// Every spelling the scan treats as reaching the group. The suite doc
    /// lists what these match and what they do not. Tokens hold no
    /// whitespace: ``containsAny(_:of:)`` compares against the compacted source.
    private static let appGroupTokens = [
        "group.com.chapterflow", "AppGroup.identifier", "forSecurityApplicationGroupIdentifier",
        // Stores whose suite defaults to the group, with the default taken.
        "KeyValueStore()", "SharedStateReader()", "SharedStateWriter.shared", "ExtensionOutbox()",
        "SharedCaptureIdentityStore(", "AppGroupSnapshotContainer", "WidgetArtworkStore",
        "AppPreferences()", "DailyGoalStore()",
        // The same stores with an argument given and the suite still omitted.
        "KeyValueStore(keyPrefix:", "AppPreferences(keyPrefix:", "DailyGoalStore(keyPrefix:",
        "(defaults:nil", "defaults:UserDefaults?", "DailyGoalStore.shared", "SharedStateReader(",
        "SharedStateWriter(", "ExtensionOutbox(suiteName:", "AppGroupOutboxStorage(",
        // A defaulted parameter written as an implicit member.
        "KeyValueStore=.", "AppPreferences=.", "DailyGoalStore=.", "SharedStateReader=.",
        "SharedStateWriter=.", "ExtensionOutbox=.", "SharedCaptureIdentityStore=.",
        // The group's container factories, including the implicit-member form.
        "AppGroupAccountPurge", ".production()",
        // The extension kit's entry points, whose storage defaults to the group.
        "commitToOutbox(", "resolveCaptureSession(",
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
    /// `compacted` matches through ``containsAny(_:of:)`` instead of verbatim.
    static func filesContaining(_ tokens: [String], compacted: Bool = false) throws -> Set<String> {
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
                if compacted ? containsAny(text, of: tokens) : tokens.contains(where: { text.contains($0) }) {
                    found.insert(relative)
                }
            }
        }
        return found
    }

    /// The App Group scan's matcher. Whitespace and line breaks are removed
    /// from the source first, so a constructor written across lines reads the
    /// same as one on a single line, and a token holds no whitespace.
    static func containsAny(_ text: String, of tokens: [String]) -> Bool {
        let compact = String(
            String.UnicodeScalarView(
                text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
            )
        )
        return tokens.contains { compact.contains($0) }
    }

    // MARK: - Guards

    @Test("every source that reaches the App Group is classified")
    func everyAppGroupSourceIsClassified() throws {
        let found = try Self.filesContaining(Self.appGroupTokens, compacted: true)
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

    /// A source that reaches the group ONLY through a store's defaulted
    /// suite: no literal identifier, no container call — just the default.
    static let defaultedKeyValueStoreSource = """
        import Persistence

        struct LastSeenMarker {
            private let store: KeyValueStore

            init(store: KeyValueStore = KeyValueStore()) {
                self.store = store
            }
        }
        """

    @Test("a file reaching the group only through a defaulted KeyValueStore() is found by the scan")
    func defaultedKeyValueStoreIsFound() {
        #expect(Self.containsAny(Self.defaultedKeyValueStoreSource, of: Self.appGroupTokens))
    }

    /// One line per form the suite doc says the scan matches, each reaching
    /// the group with no literal identifier in sight.
    static let defaultedForms = [
        "let prefs = AppPreferences()", "let goals = DailyGoalStore()",
        "store: KeyValueStore(keyPrefix: \"preview.home.\")", "AppPreferences(keyPrefix: \"preview.category.\")",
        "DailyGoalStore(keyPrefix: prefix)", "KeyValueStore(defaults: nil, keyPrefix: prefix)",
        "static func make(defaults: UserDefaults?) -> KeyValueStore", "AppPreferences(\n    keyPrefix: \"preview.home.\"\n)",
        "store: DailyGoalStore = .shared,", "let goals = DailyGoalStore.shared",
        "streakAtRisk: { SharedStateReader().load().streakAtRisk }", "sharedState: SharedStateWriter.shared,",
        "await importStagedCaptures(from: ExtensionOutbox())", "captureIdentity: SharedCaptureIdentityStore = SharedCaptureIdentityStore()",
        "into storage: some ExtensionOutboxStorage = AppGroupOutboxStorage()", "await writer.configure(artworkStore: .production())",
        "let outcome = commitToOutbox(item)", "private lazy var session: CaptureSession = resolveCaptureSession()",
    ]

    @Test("every defaulted form the suite doc names is found by the scan", arguments: defaultedForms)
    func defaultedFormIsFound(_ line: String) {
        #expect(Self.containsAny(line, of: Self.appGroupTokens), "not found: \(line)")
    }

    @Test("a store handed an explicit suite of its own is not taken for a reacher")
    func explicitSuiteIsNotAReacher() {
        let preview = """
            let prefs = AppPreferences(defaults: UserDefaults(suiteName: "preview.reader.light"))
            let store = KeyValueStore(defaults: UserDefaults(suiteName: "preview.search") ?? .standard)
            """
        #expect(!Self.containsAny(preview, of: Self.appGroupTokens))
    }

    @Test("no scan token holds whitespace, which the compacted source could never contain")
    func tokensHoldNoWhitespace() {
        for token in Self.appGroupTokens {
            #expect(
                token.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
                "\(token) can never match"
            )
        }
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
        // Every Persistence source, not one file: a key declared anywhere in the package counts.
        let sources = try Self.filesContaining(["\"shared."]).filter { $0.hasPrefix("Packages/Persistence/Sources/") }
        #expect(sources.contains("Packages/Persistence/Sources/Persistence/SharedAppStateSnapshot.swift"))
        let text = try sources.map { try Self.source(at: $0) }.joined(separator: "\n")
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
        let text = try ["ChapterflowWidgets/WidgetDataReader.swift", "SharedExtensionKit/WidgetSnapshotOwnership.swift"]
            .map { try Self.source(at: $0) }.joined(separator: "\n")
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
        #expect(read.contains(SharedStateKeys.ownerStamp))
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
