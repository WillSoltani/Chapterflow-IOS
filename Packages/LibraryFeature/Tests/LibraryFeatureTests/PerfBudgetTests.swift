import CoreGraphics
import Foundation
import ImageIO
import Persistence
import SwiftData
import Testing
import UniformTypeIdentifiers
@testable import LibraryFeature

// MARK: - Measured performance budgets (WP-PERF-01)
//
// Every assertion in this file is backed by a number this suite measured, on
// the lane that ran it. Nothing here is an aspiration: a budget that no lane
// enforces is a comment, and a number nobody observed is not evidence.
//
// Absolute millisecond ceilings are deliberately NOT used as the gate. This
// suite runs on shared developer machines and on CI runners of unknown and
// varying speed, so an absolute ceiling either fails honest work under load or
// is set so loose it catches nothing. Instead each budget is a RATIO against a
// reference cost measured in the SAME process, in the same run, on the same
// machine — so machine speed cancels and only the shape of the work is graded.
//
// Recorded observations live in docs/PerfBudget.md alongside the change each
// one motivated.

@Suite("Performance budgets — library surfaces", .serialized)
struct PerfBudgetTests {

    // MARK: - Library list scroll: cover artwork

    /// **Scenario: library list scroll.**
    ///
    /// A shelf recycles cover views constantly: every reappearance re-runs
    /// `BookCoverView`'s `.task(id:)`, which asks the loader for the same URL at
    /// the same pixel size again. The loader used to cache only the ENCODED
    /// response bytes, so each of those repeats paid a full JPEG decode +
    /// thumbnail resample — the single most expensive thing on the scroll path.
    ///
    /// The reference cost is that same decode, measured here directly, so the
    /// budget reads: *a repeat cover request must not cost a decode.*
    @Test("a repeated cover request costs a fraction of a decode")
    func repeatedCoverRequestDoesNotRedecode() async throws {
        let payload = makeCoverJPEG(width: 1_200, height: 1_800)
        PerfArtworkURLProtocol.state.reset(data: payload)
        let loader = makePerfLoader()
        let pixelSize = CGSize(width: 156 * 3, height: 234 * 3)

        // Reference: one raw decode+downsample of exactly this payload at
        // exactly this size — the work a cache miss legitimately owes.
        let decodeCost = PerfClock.median(iterations: 7) {
            _ = perfDownsample(payload, to: pixelSize)
        }

        // Warm the loader once (network + first decode).
        _ = try #require(await loader.image(for: perfArtworkURL, pixelSize: pixelSize))

        let repeatCost = await PerfClock.medianAsync(iterations: 15) {
            _ = await loader.image(for: perfArtworkURL, pixelSize: pixelSize)
        }

        PerfClock.report(
            scenario: "library list scroll — repeat cover request"
                + " (\(payload.count / 1_024) KB cover, "
                + "\(Int(pixelSize.width))×\(Int(pixelSize.height)) px target)",
            reference: ("raw decode + downsample", decodeCost),
            measured: ("repeat request via loader", repeatCost)
        )

        // A repeat must not re-run the decode. 25% leaves generous room for
        // scheduler noise while still failing hard the moment the decode
        // returns to the repeat path.
        #expect(
            repeatCost <= decodeCost * 0.25,
            """
            Repeat cover request cost \(PerfClock.format(repeatCost)), \
            budget \(PerfClock.format(decodeCost * 0.25)) \
            (25% of a \(PerfClock.format(decodeCost)) decode). \
            A recycled shelf cell is paying for a decode it should not.
            """
        )
        // The repeat must also still be served from bytes already held: no new
        // network request may be issued for a size already produced.
        #expect(PerfArtworkURLProtocol.state.requestCount == 1)
    }

    /// A different pixel size for the same URL is a genuine cache miss and must
    /// still produce a correctly sized image — the fast path may not be a stale
    /// path. Guards the budget above against being "passed" by returning the
    /// wrong image.
    @Test("a differently sized request is not served from the fast path")
    func differentSizeIsNotServedStale() async throws {
        PerfArtworkURLProtocol.state.reset(data: makeCoverJPEG(width: 600, height: 900))
        let loader = makePerfLoader()

        let large = try #require(await loader.image(
            for: perfArtworkURL,
            pixelSize: CGSize(width: 300, height: 450)
        ))
        let small = try #require(await loader.image(
            for: perfArtworkURL,
            pixelSize: CGSize(width: 60, height: 90)
        ))
        let largeAgain = try #require(await loader.image(
            for: perfArtworkURL,
            pixelSize: CGSize(width: 300, height: 450)
        ))

        #expect(large.width == 300)
        #expect(small.width == 60)
        #expect(largeAgain.width == 300)
        #expect(PerfArtworkURLProtocol.state.requestCount == 1)
    }

    /// The decoded-thumbnail cache that makes the budget above reachable buys
    /// speed with memory, so its ceiling is enforced here. An unbounded image
    /// cache is not an optimisation, it is a leak.
    @Test("the decoded thumbnail cache never exceeds its byte ceiling")
    func decodedThumbnailCacheIsBounded() {
        let capacity = 4 * 1_024 * 1_024
        var cache = DecodedThumbnailCache(byteCapacity: capacity)
        let images = (0..<24).map { index in
            (
                DecodedThumbnailKey(
                    url: perfURL("https://covers.example.test/perf/\(index).jpg"),
                    pixelSize: CGSize(width: 468, height: 702)
                ),
                perfSolidImage(width: 468, height: 702)
            )
        }

        for (key, image) in images {
            cache.insert(image, for: key)
            #expect(cache.byteCount <= capacity)
        }

        #expect(cache.count >= 1, "a cache that retains nothing would re-decode every time")
        #expect(cache.count < images.count, "the ceiling must actually evict")
        // Most-recently inserted survives; the oldest is the one evicted.
        #expect(cache.value(for: images[images.count - 1].0) != nil)
        #expect(cache.value(for: images[0].0) == nil)
    }

    /// An entry larger than the whole ceiling must not empty the cache on its
    /// way to not being retained.
    @Test("an oversized thumbnail is skipped rather than emptying the cache")
    func oversizedThumbnailDoesNotEmptyCache() {
        var cache = DecodedThumbnailCache(byteCapacity: 2 * 1_024 * 1_024)
        let keptKey = DecodedThumbnailKey(
            url: perfURL("https://covers.example.test/perf/kept.jpg"),
            pixelSize: CGSize(width: 200, height: 300)
        )
        cache.insert(perfSolidImage(width: 200, height: 300), for: keptKey)
        let retained = cache.byteCount

        cache.insert(
            perfSolidImage(width: 4_000, height: 4_000),
            for: DecodedThumbnailKey(
                url: perfURL("https://covers.example.test/perf/huge.jpg"),
                pixelSize: CGSize(width: 4_000, height: 4_000)
            )
        )

        #expect(cache.byteCount == retained)
        #expect(cache.value(for: keptKey) != nil)
    }

    // MARK: - Download inventory read (WP-DL-02 inventory)

    /// **Scenario: storage screen read.**
    ///
    /// `reconcileDownloads` re-derives every record from disk, which means two
    /// file-system probes per stored segment plus one SwiftData fetch per book.
    /// The brief asks whether that cost is real before anything is changed for
    /// it, so this measures it against a reference of the same number of bare
    /// `FileManager` probes: the floor the reconciliation cannot go below while
    /// it still verifies bytes.
    ///
    /// This is a MEASUREMENT with a loose regression guard, not a tight budget:
    /// the number it produces is reported in docs/PerfBudget.md, and the gate
    /// only catches an order-of-magnitude change in the work SHAPE (for example
    /// a per-segment fetch appearing inside the per-book loop).
    @Test("download inventory read stays proportional to the bytes it verifies")
    func downloadInventoryReadCostIsProportional() async throws {
        let books = 12
        let segmentsPerBook = 30
        let fixture = try PerfDownloadFixture(books: books, segmentsPerBook: segmentsPerBook)
        let store = BackgroundStore(modelContainer: fixture.controller.container)

        // Reference: the bare file-system probes the reconciliation performs
        // (exists + size, once per stored segment).
        let probeCost = PerfClock.median(iterations: 5) {
            for url in fixture.segmentURLs {
                _ = FileManager.default.fileExists(atPath: url.path)
                _ = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64
            }
        }

        let readCost = try await PerfClock.medianAsyncThrowing(iterations: 5) {
            _ = try await store.reconcileDownloads(
                userId: PerfDownloadFixture.userId,
                fileStore: fixture.fileStore
            )
        }

        PerfClock.report(
            scenario: "storage screen — one inventory pass "
                + "(\(books) books × \(segmentsPerBook) segments)",
            reference: ("bare file-system probes", probeCost),
            measured: ("reconcileDownloads", readCost)
        )

        // The reconciliation adds SwiftData fetches and one save on top of the
        // probes; 40× the bare probe cost is far above what was measured and
        // still fails loudly if the read becomes quadratic in segments.
        #expect(
            readCost <= probeCost * 40,
            """
            One inventory pass cost \(PerfClock.format(readCost)) against a \
            \(PerfClock.format(probeCost)) file-probe floor. The read is no \
            longer proportional to the bytes it verifies.
            """
        )
    }

    /// The identity the storage screens rely on to read the inventory ONCE:
    /// the total is exactly the sum of the listed rows, because a row is
    /// omitted from the list only when it owns no bytes.
    ///
    /// Without this, halving the storage screen's work would be a guess. With
    /// it, the second pass is provably redundant.
    @Test("listed downloads account for every stored byte")
    func listedDownloadsAccountForEveryStoredByte() async throws {
        let fixture = try PerfDownloadFixture(books: 6, segmentsPerBook: 4, includeEmptyRecord: true)
        let store = BackgroundStore(modelContainer: fixture.controller.container)

        let verified = try await store.reconcileDownloads(
            userId: PerfDownloadFixture.userId,
            fileStore: fixture.fileStore
        )
        let listed = verified.filter { $0.status == .downloaded || $0.totalBytes > 0 }
        let total = verified.reduce(Int64(0)) { $0 + $1.totalBytes }

        #expect(listed.count < verified.count, "fixture must contain a byte-free record")
        #expect(listed.reduce(Int64(0)) { $0 + $1.totalBytes } == total)
    }
}

// MARK: - Measurement primitives

/// Wall-clock sampling with a discarded warm-up and a median, so one scheduler
/// hiccup on a loaded machine cannot decide a budget.
enum PerfClock {
    static func median(iterations: Int, _ body: () -> Void) -> Duration {
        body()   // warm-up, discarded
        var samples: [Duration] = []
        for _ in 0..<iterations {
            let start = ContinuousClock.now
            body()
            samples.append(ContinuousClock.now - start)
        }
        return middle(of: samples)
    }

    static func medianAsync(iterations: Int, _ body: () async -> Void) async -> Duration {
        await body()
        var samples: [Duration] = []
        for _ in 0..<iterations {
            let start = ContinuousClock.now
            await body()
            samples.append(ContinuousClock.now - start)
        }
        return middle(of: samples)
    }

    static func medianAsyncThrowing(
        iterations: Int,
        _ body: () async throws -> Void
    ) async throws -> Duration {
        try await body()
        var samples: [Duration] = []
        for _ in 0..<iterations {
            let start = ContinuousClock.now
            try await body()
            samples.append(ContinuousClock.now - start)
        }
        return middle(of: samples)
    }

    static func format(_ duration: Duration) -> String {
        let micros = Double(duration.components.attoseconds) / 1_000_000_000_000
            + Double(duration.components.seconds) * 1_000_000
        return String(format: "%.1f µs", micros)
    }

    /// Emits the measured pair on stdout so the budget lane can transcribe real
    /// numbers into the report instead of restating the assertion.
    static func report(
        scenario: String,
        reference: (String, Duration),
        measured: (String, Duration)
    ) {
        let ratio = ratioOf(measured.1, to: reference.1)
        print(
            "PERF \(scenario) | \(reference.0)=\(format(reference.1))"
                + " | \(measured.0)=\(format(measured.1))"
                + " | ratio=\(String(format: "%.3f", ratio))"
        )
    }

    static func ratioOf(_ value: Duration, to reference: Duration) -> Double {
        let referenceSeconds = seconds(reference)
        guard referenceSeconds > 0 else { return .infinity }
        return seconds(value) / referenceSeconds
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds)
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000_000
    }

    private static func middle(of samples: [Duration]) -> Duration {
        let sorted = samples.sorted()
        return sorted[sorted.count / 2]
    }
}

// MARK: - Artwork fixtures

private let perfArtworkURL = "https://covers.example.test/perf/cover.jpg"

private func makePerfLoader() -> BookArtworkLoader {
    let cache = URLCache(memoryCapacity: BookArtworkLoader.memoryCapacity, diskCapacity: 0)
    let configuration = BookArtworkLoader.makeConfiguration(
        cache: cache,
        protocolClasses: [PerfArtworkURLProtocol.self]
    )
    return BookArtworkLoader(configuration: configuration)
}

private func perfURL(_ rawValue: String) -> BookArtworkURL {
    guard let url = BookArtworkURL(rawValue) else {
        preconditionFailure("perf fixture URL must be a valid artwork URL")
    }
    return url
}

private func perfSolidImage(width: Int, height: Int) -> CGImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )
    guard let image = context?.makeImage() else {
        preconditionFailure("perf fixture image could not be created")
    }
    return image
}

private func perfDownsample(_ data: Data, to pixelSize: CGSize) -> CGImage? {
    guard let source = CGImageSourceCreateWithData(
        data as CFData,
        [kCGImageSourceShouldCache: false] as CFDictionary
    ) else { return nil }
    let maximumPixelDimension = max(1, Int(ceil(max(pixelSize.width, pixelSize.height))))
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maximumPixelDimension,
        kCGImageSourceShouldCacheImmediately: true
    ]
    return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
}

/// A book-cover-shaped JPEG: smooth gradients with typographic banding, so it
/// compresses to the few hundred kilobytes a real cover occupies while still
/// costing a real decode at full size. Pure noise would compress to megabytes
/// and overstate both the payload and the work.
private func makeCoverJPEG(width: Int, height: Int) -> Data {
    let bytesPerRow = width * 4
    var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
    for y in 0..<height {
        let bandRow = (y / max(1, height / 24)) % 2
        for x in 0..<width {
            let index = y * bytesPerRow + x * 4
            let horizontal = UInt8(x * 200 / max(1, width))
            let vertical = UInt8(y * 160 / max(1, height))
            let band: UInt8 = bandRow == 0 ? 30 : 0
            pixels[index] = horizontal &+ band
            pixels[index + 1] = vertical &+ band
            pixels[index + 2] = 200 &- vertical
            pixels[index + 3] = 255
        }
    }
    let context = pixels.withUnsafeMutableBytes { buffer -> CGContext? in
        CGContext(
            data: buffer.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )
    }
    guard let image = context?.makeImage() else { return Data() }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        data, UTType.jpeg.identifier as CFString, 1, nil
    ) else { return Data() }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    CGImageDestinationFinalize(destination)
    return data as Data
}

private final class PerfArtworkURLProtocolState: @unchecked Sendable {
    private let lock = NSLock()
    private var payload = Data()
    private var count = 0

    var requestCount: Int { lock.withLock { count } }

    func reset(data: Data) {
        lock.withLock {
            payload = data
            count = 0
        }
    }

    func take() -> Data {
        lock.withLock {
            count += 1
            return payload
        }
    }
}

private final class PerfArtworkURLProtocol: URLProtocol, @unchecked Sendable {
    static let state = PerfArtworkURLProtocolState()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == "https"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let data = Self.state.take()
        guard let url = request.url,
              let response = HTTPURLResponse(
                  url: url,
                  statusCode: 200,
                  httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "image/jpeg"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Download inventory fixture

/// A real on-disk file store plus an in-memory store holding N books with M
/// present segment files each — the shape a heavy offline library actually has.
private struct PerfDownloadFixture {
    static let userId = "perf-account"

    let controller: PersistenceController
    let fileStore: FileStore
    let segmentURLs: [URL]

    init(books: Int, segmentsPerBook: Int, includeEmptyRecord: Bool = false) throws {
        controller = try PersistenceController(
            models: PersistenceSchemaV8.models,
            storage: .inMemory
        )
        let root = FileManager.default.temporaryDirectory
            .appending(path: "PerfBudgetTests-\(UUID().uuidString)")
        fileStore = try FileStore(root: root)

        let context = ModelContext(controller.container)
        context.autosaveEnabled = false
        var urls: [URL] = []
        let segmentBytes = Data(repeating: 0xC3, count: 4_096)

        for book in 0..<books {
            let bookId = "perf-book-\(book)"
            let record = CachedBookDownload(
                rowId: CachedBookDownload.makeRowId(userId: Self.userId, bookId: bookId),
                userId: Self.userId,
                bookId: bookId,
                title: "Perf Book \(book)"
            )
            record.status = .downloaded
            record.chapterCount = 1
            record.downloadedChapterCount = 1
            record.audioSegmentCount = segmentsPerBook
            record.downloadedAudioSegmentCount = segmentsPerBook
            context.insert(record)

            context.insert(CachedChapter(
                rowId: CachedChapter.makeRowId(userId: Self.userId, bookId: bookId, number: 1),
                userId: Self.userId,
                bookId: bookId,
                number: 1,
                dataJSON: String(repeating: "c", count: 8_192)
            ))

            for segment in 0..<segmentsPerBook {
                let segmentId = "\(bookId)-seg-\(segment)"
                let key = CachedDownloadedSegment.fileStoreKey(segmentId: segmentId)
                try fileStore.write(segmentBytes, named: key)
                urls.append(fileStore.url(for: key))
                context.insert(CachedDownloadedSegment(
                    segmentId: segmentId,
                    bookId: bookId,
                    chapterNumber: 1,
                    userId: Self.userId,
                    fileSize: Int64(segmentBytes.count)
                ))
            }
        }

        if includeEmptyRecord {
            let bookId = "perf-book-empty"
            let record = CachedBookDownload(
                rowId: CachedBookDownload.makeRowId(userId: Self.userId, bookId: bookId),
                userId: Self.userId,
                bookId: bookId,
                title: "Refused Before Any Bytes"
            )
            record.status = .failed
            context.insert(record)
        }

        try context.save()
        segmentURLs = urls
    }
}
