import Foundation
import SwiftData
import Testing
import CoreKit
import Models
import Networking
import Persistence
@testable import SyncEngine

// W6-WIRE-SAFETY, V5-38 and V5-39. The status publishes only counts the engine
// read from the journal: a failed drainable-count read publishes no count (the
// page size it used to fall back to is a number nobody measured), and a status
// nothing has measured says so, so Settings cannot claim an empty outbox.

private struct CountReadFailed: Error {}

/// What the status said at each dispatch: the published count and whether it
/// was a measurement.
private actor StatusProbe {
    private var status: SyncStatus?
    private var seen: [(published: Int, measured: Bool)] = []

    func attach(_ status: SyncStatus) { self.status = status }

    func record() async {
        guard let status else { return }
        let sample = await MainActor.run { (status.pendingCount, status.isPendingCountMeasured) }
        seen.append((published: sample.0, measured: sample.1))
    }

    func samples() -> [(published: Int, measured: Bool)] { seen }
}

/// Records the status at each dispatch and lands the row (`progressCursor`
/// decodes `{}` cleanly).
private final class ProbingClient: APIClientProtocol, @unchecked Sendable {
    let probe: StatusProbe
    init(probe: StatusProbe) { self.probe = probe }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        await probe.record()
        return try JSONDecoder().decode(T.self, from: Data("{}".utf8))
    }
}

private func containerWithPendingRows(_ count: Int, userId: String) throws -> ModelContainer {
    let schema = Schema(PersistenceSchemaV7.models)
    let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
    let container = try ModelStoreOpener.open(for: schema, configurations: config)
    let ctx = ModelContext(container)
    for index in 0..<count {
        ctx.insert(PendingMutation(
            mutationId: "m-count-\(index)",
            userId: userId,
            kindRaw: MutationKind.progressCursor.rawValue,
            payloadJSON: "{\"bookId\":\"b-\(index)\",\"chapterId\":\"ch-1\"}"
        ))
    }
    try ctx.save()
    return container
}

/// Writes `count` more pending rows for `userId` into an existing container.
private func insertPendingRows(_ count: Int, userId: String, into container: ModelContainer) throws {
    let ctx = ModelContext(container)
    for index in 0..<count {
        ctx.insert(PendingMutation(
            mutationId: "m-later-\(index)",
            userId: userId,
            kindRaw: MutationKind.progressCursor.rawValue,
            payloadJSON: "{\"bookId\":\"b-later-\(index)\",\"chapterId\":\"ch-1\"}"
        ))
    }
    try ctx.save()
}

@Suite("Sync count measurement (V5-38, V5-39)", .serialized)
struct SyncCountMeasurementTests {

    @Test("a failed drainable-count read publishes no count; the pass still drains and ends on measured counts")
    func failedCountReadPublishesNoCount() async throws {
        let container = try containerWithPendingRows(3, userId: "u-count")
        let probe = StatusProbe()
        let engine = SyncEngine(apiClient: ProbingClient(probe: probe), container: container)
        await probe.attach(engine.status)

        let failing: @Sendable (String) async throws -> Int = { _ in throw CountReadFailed() }
        await SyncEngine.$drainableCountReadOverride.withValue(failing) {
            await engine.drainAndWait(userId: "u-count")
        }

        let samples = await probe.samples()
        // The drain went on: every row was dispatched.
        #expect(samples.count == 3, "the pass dispatched \(samples.count) of 3 rows")
        // While the pass ran, no count was published as measured: not the page
        // size (3), not the arithmetic on it (2, 1).
        for sample in samples {
            #expect(!sample.measured, "a count was marked measured during a pass whose count read failed")
            #expect(sample.published == 0, "the status published \(sample.published) though the count read failed")
        }
        // The pass ended in its honest phase, on the journal's own counts.
        let end = await MainActor.run {
            (engine.status.phase, engine.status.pendingCount, engine.status.isPendingCountMeasured)
        }
        #expect(end.0 == .idle)
        #expect(end.1 == 0)
        #expect(end.2, "the end-of-pass counts were read and are a measurement")
    }

    @Test("a successful count read is published as a measurement")
    func measuredCountReadIsPublished() async throws {
        let container = try containerWithPendingRows(2, userId: "u-measured")
        let probe = StatusProbe()
        let engine = SyncEngine(apiClient: ProbingClient(probe: probe), container: container)
        await probe.attach(engine.status)

        await engine.drainAndWait(userId: "u-measured")

        let samples = await probe.samples()
        #expect(samples.count == 2)
        #expect(samples.first?.published == 2)
        #expect(samples.first?.measured == true)
    }

    @Test("a fresh status is unmeasured")
    @MainActor
    func freshStatusIsUnmeasured() throws {
        #expect(!SyncStatus().isPendingCountMeasured)
        let engine = SyncEngine(apiClient: MockAPIClient(), container: try containerWithPendingRows(0, userId: "u-fresh"))
        #expect(!engine.status.isPendingCountMeasured)
        #expect(engine.status.phase == .idle)
    }

    @Test("an empty outbox, once read, is measured")
    func emptyOutboxReadIsMeasured() async throws {
        let engine = SyncEngine(apiClient: MockAPIClient(), container: try containerWithPendingRows(0, userId: "u-empty"))
        await engine.drainAndWait(userId: "u-empty")
        let end = await MainActor.run { (engine.status.phase, engine.status.pendingCount, engine.status.isPendingCountMeasured) }
        #expect(end.0 == .idle)
        #expect(end.1 == 0)
        #expect(end.2)
    }

    /// An earlier pass's measurement does not stand for a pass whose own count
    /// read failed: the mark goes with the count (red-team M, the catch branch).
    @Test("a failed count read after a measured pass marks the status unmeasured for that pass")
    func failedCountReadUnmarksAnEarlierMeasurement() async throws {
        let container = try containerWithPendingRows(0, userId: "u-remeasure")
        let probe = StatusProbe()
        let engine = SyncEngine(apiClient: ProbingClient(probe: probe), container: container)
        await probe.attach(engine.status)
        await engine.drainAndWait(userId: "u-remeasure") // an empty outbox, measured
        #expect(await MainActor.run { engine.status.isPendingCountMeasured })

        try insertPendingRows(2, userId: "u-remeasure", into: container)
        let failing: @Sendable (String) async throws -> Int = { _ in throw CountReadFailed() }
        await SyncEngine.$drainableCountReadOverride.withValue(failing) {
            await engine.drainAndWait(userId: "u-remeasure")
        }

        let samples = await probe.samples()
        #expect(samples.count == 2, "the pass dispatched \(samples.count) of 2 rows")
        for sample in samples {
            #expect(!sample.measured, "the earlier pass's measurement stood for a pass whose count read failed")
        }
    }

    /// The end of a pass whose journal counts could not be read is no
    /// measurement either, whatever an earlier pass measured (red-team M, the
    /// end-of-pass error).
    @Test("an end of pass whose counts could not be read leaves the status unmeasured")
    func unreadEndCountsAreUnmeasured() async throws {
        let engine = SyncEngine(apiClient: MockAPIClient(), container: try containerWithPendingRows(0, userId: "u-end"))
        await engine.drainAndWait(userId: "u-end")
        #expect(await MainActor.run { engine.status.isPendingCountMeasured })

        _ = await engine.publishPassEnd(counts: nil, failure: nil, paused: false, appliedCount: 0)

        let end = await MainActor.run { (engine.status.phase, engine.status.isPendingCountMeasured) }
        #expect(end.0 == .error)
        #expect(!end.1, "an end of pass with no counts read was left marked measured")
    }
}
