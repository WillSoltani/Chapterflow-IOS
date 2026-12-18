import Foundation
import SwiftData

// MARK: - Sample model

/// A small, general-purpose cached key/value record.
///
/// It doubles as the package's **sample `@Model`** used to boot the container in
/// tests, and as a genuinely useful offline cache primitive that features can reuse.
@Model
public final class CachedKeyValue {
    /// Unique lookup key.
    @Attribute(.unique) public var key: String
    /// The stored value (typically JSON or a small string blob).
    public var value: String
    /// When the record was last written; used for read-through cache freshness.
    public var updatedAt: Date

    public init(key: String, value: String, updatedAt: Date = Date()) {
        self.key = key
        self.value = value
        self.updatedAt = updatedAt
    }
}

// MARK: - Live models and the migration plan

/// The live `@Model` classes, in the shipping version's (``FrozenSchemaV9``)
/// shape. Every store the app opens uses this list together with
/// ``PersistenceMigrationPlan``; `SchemaFreezeTests` pins it to the shipping
/// version's frozen copies, so a change here without a new frozen version fails.
public enum PersistenceSchema {
    public static var liveModels: [any PersistentModel.Type] {
        [
            CachedKeyValue.self, LocalAnnotation.self, PendingAnnotationUpload.self,
            PendingReviewGrade.self, PendingCommitmentUpload.self, PendingScenarioUpload.self,
            CachedBook.self, CachedChapter.self, CachedManifest.self,
            CachedProgress.self, CachedBookState.self, CachedQuizState.self,
            CachedNotebookEntry.self, CachedHighlight.self, CachedReviewCard.self,
            PendingMutation.self,
            CachedBookDownload.self, CachedDownloadedSegment.self,
            CachedAskThread.self,
        ]
    }
}

// MARK: Retired version names (model lists, not schema versions)

// `PersistenceSchemaV6`, `V7` and `V8` used to be `VersionedSchema`s listing the
// live classes. They are no longer schema versions and no migration plan uses
// them; the frozen versions are ``FrozenSchemaV8`` and ``FrozenSchemaV9``. The
// names survive only as live-model lists, because test fixtures in packages and
// files outside W5-SYNC-RESILIENCE's write roots (SocialFeature, ReaderFeature,
// AIFeature, LibraryFeature, EngagementFeature, AccountErasureTests,
// ModelStoreOpenerTests) build in-memory stores from them. A later owner of those
// files moves them to ``PersistenceSchema/liveModels`` and deletes these names.

/// The live models (see ``PersistenceSchema/liveModels``). Not a schema version.
public enum PersistenceSchemaV8 {
    public static var models: [any PersistentModel.Type] { PersistenceSchema.liveModels }
}

/// The live models V7 named: all but `CachedAskThread`. Not a schema version.
public enum PersistenceSchemaV7 {
    public static var models: [any PersistentModel.Type] {
        PersistenceSchema.liveModels.filter { ObjectIdentifier($0) != ObjectIdentifier(CachedAskThread.self) }
    }
}

/// The live models V6 named: V7's without the download models. Not a schema version.
public enum PersistenceSchemaV6 {
    public static var models: [any PersistentModel.Type] {
        PersistenceSchemaV7.models.filter {
            ObjectIdentifier($0) != ObjectIdentifier(CachedBookDownload.self)
                && ObjectIdentifier($0) != ObjectIdentifier(CachedDownloadedSegment.self)
        }
    }
}

/// Migration plan: one frozen version per distinct shape, in order.
///
/// Add a version with the procedure at the top of `PersistenceSchemaFrozen.swift`.
/// Lightweight stages cover additive changes; use `.custom(fromVersion:toVersion:
/// willMigrate:didMigrate:)` for renames and transforms.
public enum PersistenceMigrationPlan: SchemaMigrationPlan {
    /// The schema version the app is currently shipping.
    public static let currentVersion: Schema.Version = FrozenSchemaV9.versionIdentifier

    public static var schemas: [any VersionedSchema.Type] {
        [FrozenSchemaV8.self, FrozenSchemaV9.self]
    }

    public static var stages: [MigrationStage] {
        [.lightweight(fromVersion: FrozenSchemaV8.self, toVersion: FrozenSchemaV9.self)]
    }
}

// MARK: - Store opening

// model-store-funnel: declaring file — `funnelIsTheOnlyOpener` exempts whichever
// file carries this marker, so extracting `ModelStoreOpener` into a file of its
// own means moving this line with it rather than editing the guard.

/// The single place in the process where a SwiftData store is opened.
///
/// **Why this exists.** Building a `ModelContainer` does not just assemble
/// metadata — it opens the persistent store. Doing that on several threads at
/// once killed whole test binaries with `SIGSEGV`, never a single failing
/// test. The crash report has five threads inside CoreData store setup
/// simultaneously, two of them in `-[NSSQLiteConnection connect]`, and the
/// faulting thread in `createTablesForEntities:` → `createTriggersForEntities:`
/// → `-[NSSQLEntity_DerivedAttributesExtension _generateTriggerSQL]`, writing
/// into a `__NSDictionaryM` that had been left in an inconsistent state. Store
/// setup mutates state that simultaneous setups share; CoreData does not
/// guard it, so we do.
///
/// Note what is *not* claimed: a bare storm of concurrent opens, on its own,
/// does not reproduce the crash — it needs the surrounding suite. The funnel
/// is therefore justified by measurement, not by a first-principles model of
/// the shared state: LibraryFeature's suite died in 3 of 39 runs before it and
/// 0 of 58 runs after, with no measurable change in suite wall time.
///
/// **What is serialized.** Only the store *open* (including the migration a
/// plan-carrying open performs). Everything afterwards — every `ModelContext`
/// read and write, every ``BackgroundStore`` — stays fully parallel, so
/// parallel test suites and background work keep their concurrency. Opening an
/// in-memory store costs single-digit milliseconds, so the lock is uncontended
/// in production (the app opens one store) and only briefly contended in test
/// suites that open many.
///
/// **Every SwiftData store in the app must be opened through here.** A
/// container built by calling `ModelContainer.init` directly re-opens the
/// window for everyone, because one unguarded opener is enough to race a
/// guarded one. That includes test fixtures: a test target links its package
/// and Persistence into a single process, so an unguarded open in a test races
/// the guarded opens beside it. `ModelStoreOpenerTests.funnelIsTheOnlyOpener`
/// enforces this across every package's `Sources` and `Tests`.
public enum ModelStoreOpener {
    /// Guards CoreData's shared store-creation state; see the type doc.
    ///
    /// Recursive so that a future opener nested inside another opener on the
    /// same thread cannot self-deadlock.
    private static let storeOpenLock = NSRecursiveLock()

    /// Opens a store for `schema` with the given configurations.
    /// - Parameters:
    ///   - schema: The schema whose entities back the store.
    ///   - migrationPlan: Optional migration plan; pass `nil` to open without one.
    ///   - configurations: The store configurations to attach.
    /// - Returns: The opened container.
    public static func open(
        for schema: Schema,
        migrationPlan: (any SchemaMigrationPlan.Type)? = nil,
        configurations: [ModelConfiguration]
    ) throws -> ModelContainer {
        storeOpenLock.lock()
        defer { storeOpenLock.unlock() }
        if let migrationPlan {
            return try ModelContainer(
                for: schema,
                migrationPlan: migrationPlan,
                configurations: configurations
            )
        }
        return try ModelContainer(for: schema, configurations: configurations)
    }

    /// Opens a store for `schema` with a single configuration.
    public static func open(
        for schema: Schema,
        migrationPlan: (any SchemaMigrationPlan.Type)? = nil,
        configurations configuration: ModelConfiguration
    ) throws -> ModelContainer {
        try open(for: schema, migrationPlan: migrationPlan, configurations: [configuration])
    }
}

// MARK: - Controller

/// Where the SwiftData store is physically located.
public enum StorageMode: Sendable, Equatable {
    /// The shared App Group container, so widgets/extensions can read the store.
    case appGroup
    /// An ephemeral in-memory store (tests, previews).
    case inMemory
    /// A caller-provided on-disk store URL.
    case privateStore(URL)
}

/// Owns the app's `ModelContainer` and vends main + background contexts.
///
/// The schema is configurable: pass the `@Model` types the app needs (defaults to
/// the live models, ``PersistenceSchema/liveModels``). The store lives in the App Group container so widgets
/// share it. `ModelContainer` is `Sendable`, so this controller is safe to pass across
/// isolation domains; `ModelContext` is not, so background work uses ``BackgroundStore``.
///
/// - Important: **App extensions (widgets, share extensions, etc.) must never call
///   this initialiser with a persistent storage mode.** Multi-process SQLite access
///   (main app + extension both writing) is a data-corruption hazard that SwiftData
///   does not protect against. Extensions must consume the lightweight App-Group
///   key/value snapshot written by the main app instead (see the P8.0 shared-state
///   module). This constraint is enforced at debug-build time by a `precondition`.
public struct PersistenceController: Sendable {
    /// The underlying SwiftData container.
    public let container: ModelContainer

    /// The main-actor context for UI-driven reads/writes.
    @MainActor public var mainContext: ModelContext { container.mainContext }

    /// Builds a controller for the given models and storage location.
    /// - Parameters:
    ///   - models: The `@Model` types to register. Defaults to the core schema.
    ///   - storage: Where the store lives. Defaults to the App Group container.
    ///   - migrationPlan: Optional migration plan; pass `PersistenceMigrationPlan.self`
    ///     when the model set matches the versioned schema.
    public init(
        models: [any PersistentModel.Type] = PersistenceSchema.liveModels,
        storage: StorageMode = .appGroup,
        migrationPlan: (any SchemaMigrationPlan.Type)? = nil
    ) throws {
        // Extensions that open a persistent SwiftData store risk corrupting the
        // on-disk SQLite database when the main app is also running. Catch this
        // in debug builds so the mistake is caught before it reaches production.
        // Use `.inMemory` storage in tests and `.inMemory`/App-Group snapshot in
        // extensions.
        precondition(
            storage == .inMemory || !Bundle.main.bundlePath.hasSuffix(".appex"),
            "PersistenceController: App extensions must not open a persistent SwiftData " +
            "container. Use the App Group key/value snapshot for extension data access."
        )
        let schema = Schema(models)
        let configuration: ModelConfiguration
        let storeURL: URL?

        switch storage {
        case .inMemory:
            configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            storeURL = nil
        case .privateStore(let url):
            configuration = ModelConfiguration(schema: schema, url: url)
            storeURL = url
        case .appGroup:
            let url = try Self.appGroupStoreURL()
            configuration = ModelConfiguration(schema: schema, url: url)
            storeURL = url
        }

        container = try ModelStoreOpener.open(
            for: schema,
            migrationPlan: migrationPlan,
            configurations: configuration
        )
        if let storeURL { StoreProtection.protectStore(at: storeURL) }
    }

    /// The App Group store (the guest cache): `<App Group>/ChapterFlow.store`.
    static func appGroupStoreURL() throws -> URL {
        guard let directory = FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: AppGroup.identifier) else {
            throw PersistenceError.appGroupUnavailable
        }
        return directory.appending(path: "ChapterFlow.store")
    }

    /// Wraps an existing container (e.g. one built elsewhere or for previews).
    public init(container: ModelContainer) {
        self.container = container
    }

    /// The production open: the live models with the frozen migration plan.
    public static func makeDefault(storage: StorageMode = .appGroup) throws -> PersistenceController {
        try PersistenceController(
            models: PersistenceSchema.liveModels,
            storage: storage,
            migrationPlan: PersistenceMigrationPlan.self
        )
    }

    /// Creates a fresh, non-autosaving context for background work on the calling task.
    ///
    /// The returned `ModelContext` is **not** `Sendable`; use it only on the task that
    /// created it. For cross-actor background work prefer ``BackgroundStore``.
    public func newBackgroundContext() -> ModelContext {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    /// A background store bound to this controller's container.
    public func backgroundStore() -> BackgroundStore {
        BackgroundStore(modelContainer: container)
    }
}

// MARK: - Background store

/// A model actor providing a serialized background context for off-main writes.
@ModelActor
public actor BackgroundStore {
    /// Inserts a model and saves.
    public func insert<M: PersistentModel>(_ model: M) throws {
        modelContext.insert(model)
        try modelContext.save()
    }

    /// Deletes every instance of the given model type and saves.
    public func deleteAll<M: PersistentModel>(_ type: M.Type) throws {
        try modelContext.delete(model: M.self)
        try modelContext.save()
    }

    /// Counts instances of the given model type.
    public func count<M: PersistentModel>(_ type: M.Type) throws -> Int {
        try modelContext.fetchCount(FetchDescriptor<M>())
    }
}
