import Foundation
import Persistence
import SwiftData
import Testing
@testable import ReaderFeature

// MARK: - Measured budget: the chapter-open annotation fetch (CL-139)
//
// `LiveAnnotationRepository.loadAnnotations` runs on the main actor on every
// chapter open and filters `LocalAnnotation` on `bookId` + `chapterId`, columns
// with no index (`LocalAnnotation` declares only `@Attribute(.unique)
// annotationId`). SQLite therefore scans every annotation row on the device to
// find one chapter's handful, so the open gets slower with every highlight the
// reader makes anywhere else.
//
// The budget is a RATIO measured in the same process and run (machine speed
// cancels, as in every `scripts/perf-budget.sh` suite): the fetch of one
// chapter's 20 rows with 10,000 rows of OTHER books in the store, against the
// same fetch with none.
//
// Measured (Apple Silicon Mac, `swift test`, in-memory SwiftData store, median
// of 15 fetches after 3 warm-ups; each run prints a PERF line):
//   at the wave base 89faf85 (this file copied in, fetch code identical):
//     no foreign rows 0.62-0.70 ms | 10,000 foreign rows 1.09-1.21 ms | ratio 1.55-1.90 (3 runs)
//   at W3-NOTEBOOK stage 2 (b2bb7ca/7784e9e):
//     no foreign rows 0.64-1.34 ms | 10,000 foreign rows 1.09-2.75 ms | ratio 1.72-2.05 (3 runs)
// The cost grows with rows the chapter never shows: the defect CL-139 names.
// TARGET for W5-SYNC-RESILIENCE: ratio <= 1.25 with an index on (bookId,
// chapterId). It is a target, not a measurement: no such index exists to measure.
// Adding it is a SwiftData schema change (every `PersistenceSchemaV1…V8` lists
// the live `LocalAnnotation`), which W5-SYNC-RESILIENCE owns, so this suite does
// not enforce the target. It ENFORCES `ratioCeiling`: about 2x the measured
// ratio. That is a regression guard (a fetch that materialised every row, for
// example, lands far above it), not a claim that the scan is acceptable. W5
// lowers the ceiling with the index.
//
// The headroom does NOT cover a saturated machine. The two phases are measured
// one after the other, so contention that starts between them lands on one side
// only. At 6ceaddd, inside a full `swift test --parallel` run at load average
// ~36, one run measured 0.708 ms | 4.617 ms | ratio 6.52 and failed; the rerun
// measured ratio 1.86, and `scripts/perf-budget.sh` (this suite alone) 1.78.
// A failure here under heavy load is rerun, never answered by raising the ceiling.

@Suite("Performance budgets — chapter-open annotation fetch", .serialized)
@MainActor
struct AnnotationLoadBudgetTests {

    /// Ratio ceiling: cost with 10,000 foreign rows ÷ cost with none.
    static let ratioCeiling = 4.0
    static let foreignRows = 10_000
    static let chapterRows = 20

    @Test("annotation load with 10,000 foreign rows stays within the recorded ratio")
    func chapterOpenFetchStaysWithinItsRatio() async throws {
        let empty = try await measuredLoad(foreignRows: 0)
        let loaded = try await measuredLoad(foreignRows: Self.foreignRows)
        let ratio = loaded.cost / empty.cost

        print(
            "PERF annotation load — \(Self.chapterRows) chapter rows"
                + " | no foreign rows=\(Self.format(empty.cost))"
                + " | \(Self.foreignRows) foreign rows=\(Self.format(loaded.cost))"
                + " | ratio=\(String(format: "%.2f", ratio)) (ceiling \(Self.ratioCeiling))"
        )

        // Not a vacuous measurement: both stores returned exactly the chapter.
        #expect(empty.rowsReturned == Self.chapterRows)
        #expect(loaded.rowsReturned == Self.chapterRows)
        #expect(loaded.storeRows == Self.chapterRows + Self.foreignRows)
        #expect(
            ratio <= Self.ratioCeiling,
            """
            The chapter-open annotation fetch cost \(Self.format(loaded.cost)) with \(Self.foreignRows) \
            annotations in other books against \(Self.format(empty.cost)) with none (ratio \(ratio)). \
            Chapter open now scales with the reader's whole annotation history.
            """
        )
    }

    // MARK: - Harness

    private struct Measurement {
        let cost: Double
        let rowsReturned: Int
        let storeRows: Int
    }

    private func measuredLoad(foreignRows: Int) async throws -> Measurement {
        let schema = Schema(PersistenceSchemaV8.models)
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

        let repository = LiveAnnotationRepository(container: container, accountID: "account-a", triggerSync: {})
        var rows = 0
        for _ in 0..<3 {
            rows = try await repository.loadAnnotations(bookId: "book-open", chapterId: "chapter-open").count
        }
        var samples: [Double] = []
        for _ in 0..<15 {
            let clock = ContinuousClock()
            let start = clock.now
            rows = try await repository.loadAnnotations(bookId: "book-open", chapterId: "chapter-open").count
            samples.append(Self.seconds(clock.now - start))
        }
        samples.sort()
        let storeRows = try ModelContext(container).fetchCount(FetchDescriptor<LocalAnnotation>())
        return Measurement(cost: samples[samples.count / 2], rowsReturned: rows, storeRows: storeRows)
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
