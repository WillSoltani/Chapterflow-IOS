import CoreGraphics
import Foundation
import Testing
@testable import LibraryFeature

// MARK: - Measured memory budgets for the decoded cover cache (WP-PERF-01)
//
// Budget P-1 removed a repeat JPEG decode from the library scroll path by
// keeping decoded thumbnails in memory. It bought speed with memory, so the
// cost side is graded here.
//
// A ceiling is not a release path. `URLCache`'s memory portion — which the
// decoded store sits on TOP of, not instead of — is evicted by the system under
// pressure; a Swift dictionary of `CGImage` is not, including while the app is
// backgrounded and jetsam is choosing a victim. This suite pins both halves:
// the ceiling is sized for a working set that was derived rather than guessed
// (P-2), and the store empties when the system says it is short of memory
// without the next request returning a wrong or missing image (P-7).

@Suite("Performance budgets — decoded cover memory", .serialized)
struct PerfBudgetMemoryTests {

    // MARK: - P-2: the ceiling is sized for a measured working set

    /// The ceiling used to be `memoryCapacity` copied, which measures nothing.
    /// It is now derived from the geometry this package renders shelf covers
    /// at, and this pins the derivation against a REAL decoded image of exactly
    /// that size — `bytesPerRow` padding included — rather than against the
    /// arithmetic that produced it.
    @Test("the decoded ceiling holds a full screen of shelf covers")
    func decodedCeilingHoldsOneScreenOfShelfCovers() {
        let width = DecodedCoverWorkingSet.pixelWidth
        let height = DecodedCoverWorkingSet.pixelHeight
        let cover = perfSolidImage(width: width, height: height)
        let actualBytesPerCover = cover.bytesPerRow * cover.height

        // The derivation must not under-count what a decode actually costs.
        #expect(
            DecodedCoverWorkingSet.decodedBytesPerCover >= actualBytesPerCover,
            """
            A \(width)×\(height) cover decodes to \(actualBytesPerCover) bytes, \
            but the sizing derivation assumes \
            \(DecodedCoverWorkingSet.decodedBytesPerCover). The ceiling is \
            derived from a figure smaller than the images it must hold.
            """
        )

        // And the ceiling must hold the covers that are on screen at once, or
        // the cache evicts inside a single stationary screen and P-1's repeat
        // path is not actually served.
        var cache = DecodedThumbnailCache(byteCapacity: BookArtworkLoader.decodedCacheCapacity)
        for index in 0..<DecodedCoverWorkingSet.visibleCovers {
            cache.insert(
                perfSolidImage(width: width, height: height),
                for: DecodedThumbnailKey(
                    url: perfURL("https://covers.example.test/perf/visible-\(index).jpg"),
                    pixelSize: CGSize(width: width, height: height)
                )
            )
        }

        #expect(
            cache.count == DecodedCoverWorkingSet.visibleCovers,
            """
            The ceiling (\(BookArtworkLoader.decodedCacheCapacity) bytes) held \
            only \(cache.count) of \(DecodedCoverWorkingSet.visibleCovers) \
            covers that are simultaneously on screen at the widest phone shelf \
            geometry. A cache that evicts within one screen re-decodes on every \
            scroll direction change.
            """
        )
        #expect(cache.byteCount <= BookArtworkLoader.decodedCacheCapacity)
    }

    // MARK: - P-7: the release path

    @Test("purging the cache releases every decoded byte")
    func purgingReleasesEveryDecodedByte() {
        var cache = DecodedThumbnailCache(byteCapacity: 4 * 1_024 * 1_024)
        for index in 0..<3 {
            cache.insert(
                perfSolidImage(width: 468, height: 702),
                for: DecodedThumbnailKey(
                    url: perfURL("https://covers.example.test/perf/purge-\(index).jpg"),
                    pixelSize: CGSize(width: 468, height: 702)
                )
            )
        }
        #expect(cache.byteCount > 0)
        let survivor = DecodedThumbnailKey(
            url: perfURL("https://covers.example.test/perf/purge-0.jpg"),
            pixelSize: CGSize(width: 468, height: 702)
        )

        cache.removeAll()

        #expect(cache.byteCount == 0)
        #expect(cache.isEmpty)
        #expect(cache.value(for: survivor) == nil)

        // A purged cache is still a working cache, not a disabled one.
        cache.insert(perfSolidImage(width: 468, height: 702), for: survivor)
        #expect(cache.value(for: survivor) != nil)
    }

    /// The end-to-end release path: the loader holds decoded bytes, the system
    /// reports memory pressure, the bytes go, and the next request still
    /// returns a correctly sized image for the right book.
    ///
    /// Bounded by `waitUntil`, which records a failure at its deadline rather
    /// than hanging the lane.
    @Test("a memory warning releases the decoded covers and the next request still works")
    func memoryWarningReleasesDecodedCovers() async throws {
        let payload = makeCoverJPEG(width: 600, height: 900)
        PerfArtworkURLProtocol.state.reset(data: payload, for: perfMemoryArtworkURL)
        // A private centre so the warning this test posts cannot be mistaken
        // for one another suite posted. The loader holds it, so the
        // registration dies with the loader; nothing outlives the test.
        let center = NotificationCenter()
        let loader = makePerfLoader()
        await loader.startObservingMemoryPressure(center: center)

        let pixelSize = CGSize(width: 300, height: 450)
        let first = try #require(await loader.image(for: perfMemoryArtworkURL, pixelSize: pixelSize))
        #expect(first.width == 300)
        let heldBefore = await loader.decodedByteCount
        #expect(heldBefore > 0, "the cache under test must be holding something")

        center.post(name: BookArtworkLoader.memoryPressureNotification, object: nil)

        await waitUntil { await loader.decodedByteCount == 0 }
        let heldAfter = await loader.decodedByteCount
        let countAfter = await loader.decodedCount
        #expect(
            heldAfter == 0 && countAfter == 0,
            """
            The decoded cover cache still holds \(heldAfter) bytes in \
            \(countAfter) entries after a memory warning. This store is memory \
            the system cannot reclaim on its own; without a release path it is \
            a leak the app carries into jetsam.
            """
        )

        // Releasing memory may never cost correctness: the encoded body is
        // still in URLCache, so the re-decode needs no new network request and
        // must produce the same geometry.
        let second = try #require(await loader.image(for: perfMemoryArtworkURL, pixelSize: pixelSize))
        #expect(second.width == 300)
        #expect(second.height == 450)
        #expect(
            PerfArtworkURLProtocol.state.requestCount(for: perfMemoryArtworkURL) == 1,
            "a purge must drop decoded pixels, not the encoded bytes already fetched"
        )
        let heldAfterRefill = await loader.decodedByteCount
        #expect(heldAfterRefill > 0, "the cache refills after a purge")
        await loader.stopObservingMemoryPressure()
    }

    /// The process-wide loader is the one whose lifetime is the app's, so it is
    /// the one that must never be left without a release path.
    @Test("the shared loader observes memory pressure")
    func sharedLoaderObservesMemoryPressure() async {
        let shared = BookArtworkLoader.shared
        await waitUntil { await shared.isObservingMemoryPressure }
        let isObserving = await shared.isObservingMemoryPressure
        #expect(
            isObserving,
            "BookArtworkLoader.shared lives for the lifetime of the app; unobserved, so do its decoded covers"
        )
    }
}
