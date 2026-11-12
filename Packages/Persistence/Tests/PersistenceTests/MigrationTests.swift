import Foundation
import SwiftData
import Testing
@testable import Persistence

// MARK: - Schema Migration Tests

/// The migration plan's shape (CR2-persistence-schema-and-data-actors-01).
///
/// Until W5-SYNC-RESILIENCE every version listed the live `@Model` classes, so
/// the "historical matrix" here migrated the live shape into itself and proved
/// nothing. The plan is now two frozen versions and one stage; the real
/// migrations (a base-build store, and a test-only next version) are proved in
/// `SchemaFreezeTests`, and the consented reset in `StoreResetTests`.
@Suite("SchemaMigration", .serialized)
struct SchemaMigrationTests {

    @Test("currentVersion is the shipping frozen version, V9")
    func currentVersionMatchesLatest() {
        #expect(PersistenceMigrationPlan.currentVersion == FrozenSchemaV9.versionIdentifier)
        #expect(PersistenceMigrationPlan.currentVersion == Schema.Version(9, 0, 0))
        #expect(PersistenceMigrationPlan.schemas.last?.versionIdentifier == PersistenceMigrationPlan.currentVersion)
    }

    @Test("the plan is V8 then V9, joined by one lightweight stage")
    func planShape() {
        #expect(PersistenceMigrationPlan.schemas.map { $0.versionIdentifier } == [
            Schema.Version(8, 0, 0), Schema.Version(9, 0, 0),
        ])
        #expect(PersistenceMigrationPlan.stages.count == PersistenceMigrationPlan.schemas.count - 1)
    }

    @Test("no version in the plan lists a live @Model class")
    func everyPlanVersionIsFrozen() {
        let live = Set(PersistenceSchema.liveModels.map(ObjectIdentifier.init))
        for version in PersistenceMigrationPlan.schemas {
            let shared = version.models.filter { live.contains(ObjectIdentifier($0)) }
            #expect(
                shared.isEmpty,
                "\(version.versionIdentifier) lists live classes \(shared.map { String(describing: $0) }); a version must own frozen copies"
            )
        }
    }

    @Test("every version names the same nineteen entities as the live models")
    func everyVersionNamesTheLiveEntities() {
        let liveNames = Set(PersistenceSchema.liveModels.map { String(describing: $0) })
        #expect(liveNames.count == 19)
        for version in PersistenceMigrationPlan.schemas {
            #expect(Set(version.models.map { String(describing: $0) }) == liveNames)
        }
    }

    @Test("the production open of a fresh store carries the plan and the live schema")
    func freshProductionOpen() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "cf_mig_\(UUID().uuidString).store")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }

        let controller = try PersistenceController.makeDefault(storage: .privateStore(url))
        #expect(controller.container.migrationPlan != nil)
        let context = ModelContext(controller.container)
        context.insert(CachedKeyValue(key: "smoke", value: "ok"))
        context.insert(CachedDownloadedSegment(segmentId: "s", bookId: "b", chapterNumber: 1, userId: "u", fileSize: nil))
        try context.save()
        #expect(try context.fetchCount(FetchDescriptor<CachedKeyValue>()) == 1)
        #expect(try context.fetch(FetchDescriptor<CachedDownloadedSegment>()).first?.fileSize == nil)
    }
}
