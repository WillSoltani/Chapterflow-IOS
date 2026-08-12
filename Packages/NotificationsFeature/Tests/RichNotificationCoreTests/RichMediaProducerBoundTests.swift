import Testing
import Foundation
@testable import RichNotificationCore

/// The memory ceiling asserted on the **producer**, not just on the accumulator.
///
/// `BoundedRichMediaLoader` bounds the bytes *it* holds. That alone does not
/// bound the fetch: the transport hands bytes on through an
/// `AsyncThrowingStream`, whose default buffering policy is `.unbounded`, so
/// `yield` never suspends and the pump can race arbitrarily far ahead of the
/// loader. A 200 MB body would then be resident in the stream's buffer *as well
/// as* the loader's, cross the 24 MB service-extension memory limit, and get the
/// extension killed — the user gets no notification at all.
///
/// Every sequence here is finite and every limit is tiny, so a test fails in
/// milliseconds rather than hanging if a bound stops holding.
@Suite("RichMedia — the producer is bounded, not only the accumulator")
struct RichMediaProducerBoundTests {

    private static let chunkSize = 64
    private static let maxByteCount = 1_000

    /// A deliberately tiny budget; `available` stands in for the 200 MB body.
    private static let budget = RichMediaBudget(
        maxByteCount: maxByteCount,
        maxDecodedByteCount: 4_000,
        deadline: 5,
        connectTimeout: 5,
        allowedHostSuffixes: ["chapterflow.ca"],
        allowedMIMETypes: ["image/png"]
    )

    private func drain(available: Int) async throws -> (received: Data, pulled: Int) {
        let counter = ByteCounter()
        let stream = RichMediaTransport.boundedChunks(
            from: CountingByteSequence(available: available, pulled: counter),
            chunkSize: Self.chunkSize,
            maxByteCount: Self.maxByteCount
        )
        var received = Data()
        for try await chunk in stream { received.append(chunk) }
        return (received, counter.value)
    }

    // MARK: - Over the limit

    @Test("the pump stops reading one chunk past the ceiling, not at the end of the body")
    func pumpStopsAtTheCeiling() async throws {
        // 200× the ceiling: the unbounded pump would have read all of it.
        let (received, pulled) = try await drain(available: Self.maxByteCount * 200)

        #expect(pulled <= Self.maxByteCount + Self.chunkSize,
                "peak memory must be set by the budget, not by the response")
        #expect(pulled < Self.maxByteCount * 200,
                "the producer must not drain the whole body")
        #expect(received.count <= Self.maxByteCount + Self.chunkSize)
    }

    @Test("the pump hands on more than the ceiling, so the loader still refuses")
    func pumpOvershootsSoTheLoaderTrips() async throws {
        let (received, _) = try await drain(available: Self.maxByteCount * 200)

        // Stopping *at* the ceiling would hand a truncated body to the header
        // inspector, whose header still parses — a notification claiming an
        // image the user cannot properly see. One chunk over is deliberate.
        #expect(received.count > Self.maxByteCount,
                "the loader's own over-budget check must still trip")
    }

    @Test("an over-budget body is refused by name and no image is claimed")
    func overBudgetBodyRefusesThroughTheLoader() async throws {
        let counter = ByteCounter()
        let source = BoundedProducerSource(
            head: RichMediaFixtures.head(mimeType: "image/png", contentLength: -1),
            available: Self.maxByteCount * 200,
            chunkSize: Self.chunkSize,
            maxByteCount: Self.maxByteCount,
            pulled: counter
        )
        let loader = BoundedRichMediaLoader(budget: Self.budget, source: source)
        let outcome = await loader.load(RichMediaFixtures.preparation())

        #expect(outcome.refusal == .bodySizeOverBudget)
        #expect(outcome.asset == nil)
        #expect(counter.value <= Self.maxByteCount + Self.chunkSize,
                "the fetch must never buffer more than the budget plus one chunk")

        var gate = RichMediaDeliveryGate()
        let decision = gate.resolve(mediaAvailable: outcome.asset != nil, refusal: outcome.refusal)
        #expect(decision == .deliverPlain(.bodySizeOverBudget))
        #expect(decision.delivers, "a body over budget must degrade, never kill the extension")
        #expect(decision.attachesMedia == false)
    }

    // MARK: - At the limit

    @Test("a body exactly at the ceiling is delivered whole")
    func bodyExactlyAtTheCeilingSurvives() async throws {
        let (received, pulled) = try await drain(available: Self.maxByteCount)

        #expect(received.count == Self.maxByteCount, "a payload at the limit is accepted, not truncated")
        #expect(pulled == Self.maxByteCount)
    }

    @Test("a body under the ceiling is delivered whole, including its final short chunk")
    func shortFinalChunkIsDelivered() async throws {
        let available = Self.chunkSize * 3 + 7
        let (received, pulled) = try await drain(available: available)

        #expect(received.count == available)
        #expect(pulled == available)
    }

    @Test("an empty body yields nothing and reads nothing")
    func emptyBodyYieldsNothing() async throws {
        let (received, pulled) = try await drain(available: 0)

        #expect(received.isEmpty)
        #expect(pulled == 0)
    }

    // MARK: - At the limit, through the loader

    @Test("a body at the ceiling still measures as an image")
    func bodyAtTheCeilingIsStillMeasured() async throws {
        // 20×20 RGBA = 1600 bytes decoded, inside this budget's decode ceiling.
        let image = RichMediaFixtures.png(width: 20, height: 20, totalBytes: Self.maxByteCount)
        #expect(image.count == Self.maxByteCount)

        let source = ScriptedByteSource(
            .respond(head: RichMediaFixtures.head(contentLength: Int64(Self.maxByteCount)), chunks: [image])
        )
        let loader = BoundedRichMediaLoader(budget: Self.budget, source: source)
        let outcome = await loader.load(RichMediaFixtures.preparation())

        #expect(outcome.asset?.data == image)
    }
}
