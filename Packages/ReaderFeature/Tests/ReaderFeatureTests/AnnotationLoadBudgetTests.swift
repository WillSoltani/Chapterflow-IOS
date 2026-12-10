import Foundation
import Persistence
import SQLite3
import SwiftData
import Testing
@testable import ReaderFeature

// MARK: - Measured budget: the chapter-open annotation fetch (CL-139)
//
// `LiveAnnotationRepository.loadAnnotations` runs on the main actor on every
// chapter open and filters `LocalAnnotation` on `bookId` + `chapterId`. Until
// schema V9 those columns had no index, so SQLite scanned every annotation row on
// the device to find one chapter's handful, and the open got slower with every
// highlight the reader made anywhere else.
//
// The budget is a RATIO measured in the same process and run (machine speed
// cancels, as in every `scripts/perf-budget.sh` suite): the fetch of one
// chapter's 20 rows with 10,000 rows of OTHER books in the store, against the
// same fetch with none.
//
// Measured (Apple Silicon Mac, `swift test`, in-memory SwiftData store, median
// of 15 fetches after 3 warm-ups; each run prints a PERF line):
//   without the index, at the wave base 89faf85 (this file copied in, fetch code identical):
//     no foreign rows 0.62-0.70 ms | 10,000 foreign rows 1.09-1.21 ms | ratio 1.55-1.90 (3 runs)
//   without the index, at W3-NOTEBOOK stage 2 (b2bb7ca/7784e9e):
//     no foreign rows 0.64-1.34 ms | 10,000 foreign rows 1.09-2.75 ms | ratio 1.72-2.05 (3 runs)
//   with the (bookId, chapterId) index of schema V9 (W5-SYNC-RESILIENCE, V3-08):
//     no foreign rows 0.674-0.711 ms | 10,000 foreign rows 0.647-0.671 ms | ratio 0.94-1.00 (3 runs)
// The index makes the fetch independent of rows the chapter never shows, so the
// ceiling is the W5 target, 1.25: a fetch that scans again lands at 1.55 or
// above and fails.
//
// Alternate the store order within pairs so a short burst of host load
// affects at most a few ratios. Keep the on-disk index assertion separate from
// timing so the structural regression is detectable regardless of host load.

@Suite("Performance budgets — chapter-open annotation fetch", .serialized)
@MainActor
struct AnnotationLoadBudgetTests {

    /// Ratio ceiling: cost with 10,000 foreign rows ÷ cost with none.
    static let ratioCeiling = 1.25
    static let foreignRows = 10_000
    static let chapterRows = 20

    @Test("annotation load with 10,000 foreign rows stays within the recorded ratio")
    func chapterOpenFetchStaysWithinItsRatio() async throws {
        let emptyStore = try makeStore(foreignRows: 0)
        let loadedStore = try makeStore(foreignRows: Self.foreignRows)
        let emptyRepo = LiveAnnotationRepository(container: emptyStore, accountID: "account-a", triggerSync: {})
        let loadedRepo = LiveAnnotationRepository(container: loadedStore, accountID: "account-a", triggerSync: {})
        for _ in 0..<3 {
            _ = try await measure(emptyRepo)
            _ = try await measure(loadedRepo)
        }

        var emptySamples: [Measurement] = []
        var loadedSamples: [Measurement] = []
        for pair in 0..<15 {
            if pair.isMultiple(of: 2) {
                emptySamples.append(try await measure(emptyRepo))
                loadedSamples.append(try await measure(loadedRepo))
            } else {
                loadedSamples.append(try await measure(loadedRepo))
                emptySamples.append(try await measure(emptyRepo))
            }
        }
        let emptyCost = Self.median(emptySamples.map(\.cost))
        let loadedCost = Self.median(loadedSamples.map(\.cost))
        let ratio = Self.median(zip(loadedSamples, emptySamples).map { loaded, empty in loaded.cost / empty.cost })

        print(
            "PERF annotation load — \(Self.chapterRows) chapter rows"
                + " | no foreign rows=\(Self.format(emptyCost))"
                + " | \(Self.foreignRows) foreign rows=\(Self.format(loadedCost))"
                + " | ratio=\(String(format: "%.2f", ratio)) (ceiling \(Self.ratioCeiling))"
        )

        // Not a vacuous measurement: both stores returned exactly the chapter.
        #expect(emptySamples.allSatisfy { $0.rowsReturned == Self.chapterRows })
        #expect(loadedSamples.allSatisfy { $0.rowsReturned == Self.chapterRows })
        let loadedRows = try ModelContext(loadedStore).fetchCount(FetchDescriptor<LocalAnnotation>())
        #expect(loadedRows == Self.chapterRows + Self.foreignRows)
        #expect(
            ratio <= Self.ratioCeiling,
            """
            The chapter-open annotation fetch cost \(Self.format(loadedCost)) with \(Self.foreignRows) \
            annotations in other books against \(Self.format(emptyCost)) with none (ratio \(ratio)). \
            Chapter open now scales with the reader's whole annotation history.
            """
        )
    }

    @Test("chapter annotation fetch searches its on-disk book and chapter index")
    func chapterFetchUsesCompositeIndex() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "cf-annotation-plan-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = root.appending(path: "annotations.store")
        let schema = Schema(PersistenceSchema.liveModels)
        let container = try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, url: store)
        )
        let context = ModelContext(container)
        context.insert(Self.row(bookId: "book-open", chapterId: "chapter-open", index: 0))
        try context.save()

        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        let opened = sqlite3_open_v2(store.path, &database, SQLITE_OPEN_READONLY, nil)
        try #require(opened == SQLITE_OK, "could not open the SwiftData store for plan inspection")
        let tables = try Self.sqlite(database, "SELECT name FROM sqlite_master WHERE type = 'table'")
        let table = try #require(tables.first { Self.modelProperty($0) == "LOCALANNOTATION" })
        let columns = try Self.sqlite(database, "PRAGMA table_info(\(Self.quote(table)))", column: 1)
        let book = try #require(columns.first { Self.modelProperty($0) == "BOOKID" })
        let chapter = try #require(columns.first { Self.modelProperty($0) == "CHAPTERID" })
        let state = try #require(columns.first { Self.modelProperty($0) == "SYNCSTATE" })
        let date = try #require(columns.first { Self.modelProperty($0) == "CREATEDAT" })
        let indexNames = try Self.sqlite(database, "SELECT name FROM sqlite_master WHERE type = 'index'")
        let tableIndexes = try Self.sqlite(database, "PRAGMA index_list(\(Self.quote(table)))", column: 1)
        let compositeIndexes = try indexNames.filter { index in
            guard tableIndexes.contains(index) else { return false }
            return try Self.sqlite(database, "PRAGMA index_info(\(Self.quote(index)))", column: 2) == [book, chapter]
        }

        // Mirror LiveAnnotationRepository.loadAnnotations: two equality filters,
        // a pending-delete exclusion, and createdAt order. SQLite plans the
        // unbound parameters from the operators and the actual store schema.
        let query = """
            EXPLAIN QUERY PLAN SELECT * FROM \(Self.quote(table))
            WHERE \(Self.quote(book)) = ? AND \(Self.quote(chapter)) = ? AND \(Self.quote(state)) != ?
            ORDER BY \(Self.quote(date))
            """
        let plan = try Self.sqlite(database, query, column: 3)
        #expect(plan.contains { step in
            step.hasPrefix("SEARCH ") && compositeIndexes.contains { step.contains("INDEX \($0) (") }
        }, "expected a search using the book/chapter index \(compositeIndexes); plan: \(plan)")
    }

    private static func modelProperty(_ name: String) -> String {
        let uppercase = name.uppercased()
        return uppercase.hasPrefix("Z") ? String(uppercase.dropFirst()) : uppercase
    }

    private static func quote(_ identifier: String) -> String {
        "\"" + identifier.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func sqlite(_ database: OpaquePointer?, _ sql: String, column: Int32 = 0) throws -> [String] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let prepared = sqlite3_prepare_v2(database, sql, -1, &statement, nil)
        try #require(prepared == SQLITE_OK, "SQLite could not prepare \(sql)")
        var values: [String] = []
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, column) { values.append(String(cString: text)) }
            step = sqlite3_step(statement)
        }
        try #require(step == SQLITE_DONE, "SQLite could not finish \(sql)")
        return values
    }

    // MARK: - Harness

    private struct Measurement {
        let cost: Double
        let rowsReturned: Int
    }

    private func makeStore(foreignRows: Int) throws -> ModelContainer {
        let schema = Schema(PersistenceSchema.liveModels)
        let container = try ModelStoreOpener.open(
            for: schema,
            configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        )
        let seed = ModelContext(container)
        for index in 0..<Self.chapterRows {
            seed.insert(Self.row(bookId: "book-open", chapterId: "chapter-open", index: index))
        }
        for index in 0..<foreignRows {
            seed.insert(Self.row(bookId: "book-\(index % 250)", chapterId: "chapter-\(index % 12)", index: index))
        }
        try seed.save()

        return container
    }

    private func measure(_ repository: LiveAnnotationRepository) async throws -> Measurement {
        let clock = ContinuousClock()
        let start = clock.now
        let rows = try await repository.loadAnnotations(bookId: "book-open", chapterId: "chapter-open").count
        return Measurement(cost: Self.seconds(clock.now - start), rowsReturned: rows)
    }

    private static func median(_ samples: [Double]) -> Double {
        samples.sorted()[samples.count / 2]
    }

    private static func row(bookId: String, chapterId: String, index: Int) -> LocalAnnotation {
        LocalAnnotation(
            bookId: bookId,
            chapterId: chapterId,
            type: index.isMultiple(of: 3) ? "note" : "highlight",
            anchorJSON: #"{"variantKey":"medium","toneKey":"direct","blockIndex":\#(index % 40),"blockType":"paragraph","startChar":0,"endChar":12,"snippet":"A passage \#(index)"}"#,
            colorRaw: "yellow",
            content: index.isMultiple(of: 3) ? "Note \(index)" : nil,
            snippet: "A passage \(index)",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000 + Double(index)),
            syncState: LocalAnnotationSyncState.synced.rawValue,
            serverEntryId: "srv-\(bookId)-\(index)"
        )
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private static func format(_ seconds: Double) -> String {
        String(format: "%.3f ms", seconds * 1_000)
    }
}
