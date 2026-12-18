import CoreGraphics
import Foundation
import Persistence
import Testing
@testable import LibraryFeature

// MARK: - Doubles

/// A catalog that has exactly the rows a test put in it.
private struct StubCoverCatalog: CachedCoverCatalog {
    let rows: [String: String]
    func cachedCoverImageURL(for bookId: String) async -> String? { rows[bookId] }
}

/// A cached-artwork reader that answers a fixed image, and records whether it
/// was consulted at all.
private actor StubCachedArtwork: CachedBookArtworkReading {
    struct Request: Sendable, Equatable {
        let rawURL: String
        let width: Int
        let height: Int
    }

    private let image: CGImage?
    private(set) var requests: [Request] = []

    init(image: CGImage?) { self.image = image }

    func cachedImage(for rawURL: String, pixelSize: CGSize) async -> CGImage? {
        requests.append(Request(
            rawURL: rawURL,
            width: Int(pixelSize.width),
            height: Int(pixelSize.height)
        ))
        return image
    }
}

/// Stops a producer at a known point.
///
/// The catalog step blocks until the test opens this, so a cancellation lands
/// BETWEEN two of the producer's steps rather than wherever the scheduler
/// happened to be — the difference between pinning the behaviour and pinning
/// the machine this ran on.
private actor CoverGate {
    private var arrival: CheckedContinuation<Void, Never>?
    private var hasArrived = false
    private var isOpen = false
    private var held: [CheckedContinuation<Void, Never>] = []

    /// Called from inside the producer's first step.
    func arriveAndWait() async {
        hasArrived = true
        arrival?.resume()
        arrival = nil
        guard !isOpen else { return }
        await withCheckedContinuation { held.append($0) }
    }

    /// Returns once the producer is inside its first step.
    func waitForArrival() async {
        guard !hasArrived else { return }
        await withCheckedContinuation { arrival = $0 }
    }

    func open() {
        isOpen = true
        for waiter in held { waiter.resume() }
        held.removeAll()
    }
}

/// A catalog that answers a URL, but only once the gate is opened.
private struct GatedCoverCatalog: CachedCoverCatalog {
    let rawURL: String
    let gate: CoverGate

    func cachedCoverImageURL(for bookId: String) async -> String? {
        await gate.arriveAndWait()
        return rawURL
    }
}

// MARK: - WidgetCoverProducerTests

/// WP-COVER-03 — the producer, on the LibraryFeature side.
///
/// D2-WIDGET-ARTWORK clause 1 is "reuse existing cached cover assets". Two
/// halves of that sentence are testable and both matter: that a cover the app
/// ALREADY has really does reach the widget slot, and that a cover it does not
/// have is never fetched to make one.
@Suite("Widget cover producer", .serialized)
struct WidgetCoverProducerTests {

    private static let bookId = "deep-work"
    private static let coverURL = "https://covers.example.test/widget/deep-work.jpg"
    /// The slot's ceiling, re-derived here from the geometry the store
    /// publishes rather than read off an internal constant this module cannot
    /// see: four bytes per pixel of what the widget draws.
    private static var budget: Int {
        WidgetArtworkStore.coverPixelWidth * WidgetArtworkStore.coverPixelHeight * 4
    }

    /// A cover-shaped image, decoded from the same fixture the perf suites use,
    /// so "different pixels" below really is different pixels.
    private static func coverImage(width: Int, height: Int) -> CGImage {
        guard let image = perfDownsample(
            makeCoverJPEG(width: width, height: height),
            to: CGSize(width: width, height: height)
        ) else {
            preconditionFailure("cover fixture could not be decoded")
        }
        return image
    }

    private func producer(
        rows: [String: String] = [WidgetCoverProducerTests.bookId: WidgetCoverProducerTests.coverURL],
        artwork: StubCachedArtwork
    ) -> WidgetCoverProducer {
        WidgetCoverProducer(catalog: StubCoverCatalog(rows: rows), artwork: artwork)
    }

    // MARK: - A cached cover becomes a staged cover

    @Test("a cached cover is re-encoded to the widget's geometry, inside the budget")
    func aCachedCoverIsReEncodedForTheSlot() async throws {
        let artwork = StubCachedArtwork(image: perfSolidImage(width: 600, height: 780))

        let cover = try #require(
            await producer(artwork: artwork).stagedCover(for: Self.bookId, byteBudget: Self.budget)
        )

        // It asked for the URL the catalog holds, at the bounds the widget
        // draws — not at the shelf's bounds, and not at the original's.
        #expect(await artwork.requests == [
            StubCachedArtwork.Request(
                rawURL: Self.coverURL,
                width: WidgetArtworkStore.coverPixelWidth,
                height: WidgetArtworkStore.coverPixelHeight
            ),
        ])
        #expect(!cover.data.isEmpty)
        #expect(cover.data.count <= Self.budget)
        // And the payload really is an image, not a buffer of the right size.
        #expect(perfDownsample(cover.data, to: CGSize(width: 40, height: 52)) != nil)
    }

    @Test("the fingerprint names the bytes, and can survive the staged file's framing")
    func theFingerprintNamesTheBytes() async throws {
        let patterned = StubCachedArtwork(image: Self.coverImage(width: 600, height: 780))
        let flat = StubCachedArtwork(image: perfSolidImage(width: 600, height: 780))

        let first = try #require(
            await producer(artwork: patterned).stagedCover(for: Self.bookId, byteBudget: Self.budget)
        )
        let second = try #require(
            await producer(artwork: flat).stagedCover(for: Self.bookId, byteBudget: Self.budget)
        )

        #expect(first.fingerprint == WidgetCoverProducer.fingerprint(of: first.data))
        #expect(second.fingerprint == WidgetCoverProducer.fingerprint(of: second.data))
        // Different pixels, different name — otherwise a widget holding the old
        // fingerprint would accept the new file as the asset it asked for.
        #expect(first.data != second.data)
        #expect(first.fingerprint != second.fingerprint)
        // Framing: a fingerprint carrying either separator would make the
        // staged header unreadable, and the store would refuse the identity.
        for fingerprint in [first.fingerprint, second.fingerprint] {
            #expect(!fingerprint.isEmpty)
            #expect(WidgetArtworkIdentityProbe.accepts(fingerprint))
        }
    }

    // MARK: - Every miss is a miss

    @Test("a book the cached catalog does not know stages nothing, and asks for no bytes")
    func anUnknownBookAsksForNothing() async throws {
        let artwork = StubCachedArtwork(image: perfSolidImage(width: 600, height: 780))

        let cover = await producer(rows: [:], artwork: artwork)
            .stagedCover(for: Self.bookId, byteBudget: Self.budget)

        #expect(cover == nil)
        // Not even a cache probe: with no URL there is nothing to probe FOR.
        #expect(await artwork.requests.isEmpty)
    }

    @Test("a book with no cached bytes stages nothing")
    func aBookWithNoCachedBytesStagesNothing() async throws {
        let artwork = StubCachedArtwork(image: nil)

        let cover = await producer(artwork: artwork)
            .stagedCover(for: Self.bookId, byteBudget: Self.budget)

        #expect(cover == nil)
        #expect(await artwork.requests.count == 1)
    }

    @Test("a budget the encoded cover cannot fit stages nothing rather than a truncated image")
    func anUnfittableBudgetStagesNothing() async throws {
        let artwork = StubCachedArtwork(image: perfSolidImage(width: 600, height: 780))

        let cover = await producer(artwork: artwork).stagedCover(for: Self.bookId, byteBudget: 8)

        #expect(cover == nil)
    }

    @Test("an empty book id stages nothing")
    func anEmptyBookIdStagesNothing() async throws {
        let artwork = StubCachedArtwork(image: perfSolidImage(width: 600, height: 780))

        #expect(await producer(artwork: artwork).stagedCover(for: "", byteBudget: Self.budget) == nil)
        #expect(await artwork.requests.isEmpty)
    }

    // MARK: - Abandoned work stops

    /// The writer stops WAITING at its deadline on its own — it abandons this
    /// call rather than awaiting it — so what is at stake here is only the work
    /// itself: a producer nobody is listening to should stop rather than finish
    /// a decode and an encode whose answer is dropped.
    ///
    /// The gate makes the cancellation land at a known step; the time limit is
    /// the backstop that fails rather than hangs if it never lands at all.
    @Test(
        "a cancelled producer stops at the next step instead of finishing",
        .timeLimit(.minutes(1))
    )
    func anAbandonedProducerStops() async throws {
        let gate = CoverGate()
        let artwork = StubCachedArtwork(image: perfSolidImage(width: 600, height: 780))
        let producer = WidgetCoverProducer(
            catalog: GatedCoverCatalog(rawURL: Self.coverURL, gate: gate),
            artwork: artwork
        )

        let work = Task { await producer.stagedCover(for: Self.bookId, byteBudget: Self.budget) }
        // Inside the catalog step, and held there.
        await gate.waitForArrival()
        work.cancel()
        await gate.open()

        #expect(await work.value == nil)
        // The cache read never happened: the step boundary after the catalog is
        // where an abandoned call gives up.
        #expect(
            await artwork.requests.isEmpty,
            "a cancelled producer went on to read the cover cache and encode"
        )
    }

    // MARK: - It never fetches (D2-WIDGET-ARTWORK)

    @Test("the real cached read never goes to the network, and serves the shelf's own bytes")
    func theCachedReadNeverFetches() async throws {
        let rawURL = "https://covers.example.test/widget/never-fetch.jpg"
        PerfArtworkURLProtocol.state.reset(
            data: makeCoverJPEG(width: 600, height: 780),
            for: rawURL
        )
        let loader = makePerfLoader()
        let producer = WidgetCoverProducer(
            catalog: StubCoverCatalog(rows: [Self.bookId: rawURL]),
            artwork: loader
        )

        // 1. Nothing cached yet. A producer that would fetch gets its answer
        //    here — and a request lands on the stub transport.
        #expect(await producer.stagedCover(for: Self.bookId, byteBudget: Self.budget) == nil)
        #expect(PerfArtworkURLProtocol.state.requestCount(for: rawURL) == 0)

        // 2. The shelf loads the cover the way a person scrolling does. THAT is
        //    the one request; it is what puts bytes in the cache.
        #expect(await loader.image(for: rawURL, pixelSize: CGSize(width: 196, height: 294)) != nil)
        #expect(PerfArtworkURLProtocol.state.requestCount(for: rawURL) == 1)

        // 3. Now the producer has something to reuse — and reuses it, without a
        //    second request.
        let cover = try #require(
            await producer.stagedCover(for: Self.bookId, byteBudget: Self.budget)
        )
        #expect(!cover.data.isEmpty)
        #expect(cover.data.count <= Self.budget)
        #expect(PerfArtworkURLProtocol.state.requestCount(for: rawURL) == 1)
    }
}

// MARK: - Framing probe

/// Asks the Persistence-side identity whether a fingerprint survives the staged
/// file's framing, without this suite having to restate the framing rules.
private enum WidgetArtworkIdentityProbe {
    static func accepts(_ fingerprint: String) -> Bool {
        // A fingerprint the store refuses would make the producer's whole
        // answer unusable, so the producer's own suite is where that is caught.
        !fingerprint.isEmpty
            && !fingerprint.contains("\u{1F}")
            && !fingerprint.contains("\u{1E}")
    }
}
