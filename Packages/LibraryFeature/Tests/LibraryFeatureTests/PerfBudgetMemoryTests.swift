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
// the ceiling is sized for a working set that is DERIVED — and the derivation
// is re-computed here from the grid's own constants rather than restated (P-2)
// — and the store is released when the system says it is short of memory or the
// app leaves the screen, without the next request returning a wrong or missing
// image (P-7).
//
// "Released" here means the pixels are gone, not that a counter reached zero.
// The two look identical from the outside, so the release assertions use images
// whose backing buffer reports its own deallocation.

@Suite("Performance budgets — decoded cover memory", .serialized)
struct PerfBudgetMemoryTests {

    // MARK: - P-2: the derivation behind the ceiling

    /// The on-screen half of the working set claims to follow from the shelf
    /// geometry. This checks that it does — as properties of the layout, not by
    /// restating the arithmetic — so the constants cannot drift away from the
    /// justification written next to them.
    ///
    /// An earlier revision justified "8 visible covers" as "two columns by
    /// three rows", which is six, and "4 scroll-ahead" as "one further screen",
    /// which would be another six. A derivation that does not compute invites
    /// the reader to trust it, so this test computes it.
    @Test("the on-screen working set follows from the grid's own geometry")
    func onScreenWorkingSetFollowsFromTheGridGeometry() {
        let available = DecodedCoverWorkingSet.phoneWidthPoints
            - 2 * DecodedCoverWorkingSet.horizontalPadding
        let columns = DecodedCoverWorkingSet.columns
        let gutter = DecodedCoverWorkingSet.columnGutter
        let minimum = DecodedCoverWorkingSet.columnMinimumPoints

        // `.adaptive(minimum:)` fits as many columns as will fit: this many do,
        // and one more does not.
        #expect(
            CGFloat(columns) * minimum + CGFloat(columns - 1) * gutter <= available,
            "\(columns) columns of at least \(minimum) pt do not fit in \(available) pt"
        )
        #expect(
            CGFloat(columns + 1) * minimum + CGFloat(columns) * gutter > available,
            """
            \(columns + 1) columns also fit in \(available) pt, so the adaptive \
            grid would use them and every cover would be narrower than the \
            derivation assumes.
            """
        )

        // The covers and the gutters between them fill the row exactly.
        let rowWidth = CGFloat(columns) * DecodedCoverWorkingSet.coverWidthPoints
            + CGFloat(columns - 1) * gutter
        #expect(abs(rowWidth - available) < 0.001)

        // Rows: this many reach the bottom of the tallest phone, one fewer does
        // not. The stride uses the cover height alone, which is a lower bound on
        // the cell (the title and author sit beneath it), so the row count is an
        // upper bound — the safe direction for a cache that must not evict
        // inside one stationary screen.
        let rows = DecodedCoverWorkingSet.visibleRows
        let rowStride = DecodedCoverWorkingSet.coverHeightPoints + DecodedCoverWorkingSet.rowSpacing
        let screen = DecodedCoverWorkingSet.phoneHeightPoints
        #expect(CGFloat(rows) * rowStride - DecodedCoverWorkingSet.rowSpacing >= screen)
        #expect(CGFloat(rows - 1) * rowStride - DecodedCoverWorkingSet.rowSpacing < screen)

        #expect(DecodedCoverWorkingSet.visibleCovers == columns * rows)
        #expect(
            DecodedCoverWorkingSet.retainedCovers
                == columns * DecodedCoverWorkingSet.retainedRows,
            "the retained rows are a stated choice; the covers they cost must still be that choice times the columns"
        )
    }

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

    /// The assertion above proves the cache stopped *counting* those bytes.
    /// This proves the bytes went.
    ///
    /// A store whose counter returns to zero while the pixels stay resident is
    /// indistinguishable from a working release path until the device is short
    /// of memory, which is the one moment it matters. The image here owns a
    /// pixel buffer that reports its own deallocation, so the difference is
    /// observable: while the cache holds the image the flag is false, and it can
    /// only become true when the last reference is gone.
    @Test("purging frees the pixel buffers, not just the byte count")
    func purgingFreesThePixelBuffers() {
        let flag = PerfPixelReleaseFlag()
        var cache = DecodedThumbnailCache(byteCapacity: 4 * 1_024 * 1_024)
        let key = DecodedThumbnailKey(
            url: perfURL("https://covers.example.test/perf/release.jpg"),
            pixelSize: CGSize(width: 64, height: 64)
        )

        autoreleasepool {
            cache.insert(perfTrackedImage(width: 64, height: 64, flag: flag), for: key)
        }

        #expect(cache.byteCount > 0)
        #expect(
            flag.isReleased == false,
            "the cache must be the only thing holding these pixels, or this test proves nothing"
        )

        cache.removeAll()

        #expect(cache.byteCount == 0)
        #expect(
            flag.isReleased,
            """
            The decoded store reported 0 bytes after a purge while the pixel \
            buffer was still alive. A cache that releases its bookkeeping but \
            not its memory is the leak this budget exists to prevent — it would \
            look released right up to the moment jetsam chose this process.
            """
        )
    }

    /// The same proof for the other way an entry leaves: eviction under the
    /// byte ceiling. A ceiling that decrements a counter without freeing the
    /// image would let the cache exceed its declared bound without ever
    /// admitting it.
    @Test("evicting frees the pixel buffers it stopped counting")
    func evictingFreesThePixelBuffers() {
        let side = 64
        let bytesPerImage = side * side * 4
        let flag = PerfPixelReleaseFlag()
        var cache = DecodedThumbnailCache(byteCapacity: 2 * bytesPerImage)

        autoreleasepool {
            cache.insert(perfTrackedImage(width: side, height: side, flag: flag), for: evictionKey(0))
        }
        autoreleasepool {
            cache.insert(perfSolidImage(width: side, height: side), for: evictionKey(1))
        }
        #expect(cache.count == 2)
        #expect(flag.isReleased == false, "nothing has been evicted yet")

        // Third insert crosses the ceiling and evicts the least recently used.
        autoreleasepool {
            cache.insert(perfSolidImage(width: side, height: side), for: evictionKey(2))
        }

        #expect(cache.count == 2)
        #expect(cache.byteCount <= 2 * bytesPerImage)
        #expect(
            flag.isReleased,
            """
            An evicted entry's pixels are still resident. The byte ceiling this \
            cache advertises would then be a bookkeeping figure rather than a \
            bound on memory.
            """
        )
    }

    private func evictionKey(_ index: Int) -> DecodedThumbnailKey {
        DecodedThumbnailKey(
            url: perfURL("https://covers.example.test/perf/evict-\(index).jpg"),
            pixelSize: CGSize(width: 64, height: 64)
        )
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
        await loader.startObservingReleaseSignals(center: center)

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
        await loader.stopObservingReleaseSignals()
    }

    /// Backgrounding releases the store too.
    ///
    /// A memory warning is the system asking nicely; jetsam usually does not
    /// ask. While the app is in the background not one of these covers is on
    /// screen, so every decoded byte is pure resident cost at exactly the moment
    /// the process is being scored for termination.
    ///
    /// Bounded by `waitUntil`, which records a failure at its deadline rather
    /// than hanging the lane.
    @Test("going to the background releases the decoded covers")
    func backgroundingReleasesDecodedCovers() async throws {
        let payload = makeCoverJPEG(width: 600, height: 900)
        PerfArtworkURLProtocol.state.reset(data: payload, for: perfBackgroundArtworkURL)
        let center = NotificationCenter()
        let loader = makePerfLoader()
        await loader.startObservingReleaseSignals(center: center)

        let pixelSize = CGSize(width: 300, height: 450)
        _ = try #require(await loader.image(for: perfBackgroundArtworkURL, pixelSize: pixelSize))
        let heldBefore = await loader.decodedByteCount
        #expect(heldBefore > 0, "the cache under test must be holding something")

        center.post(name: BookArtworkLoader.backgroundNotification, object: nil)

        await waitUntil { await loader.decodedByteCount == 0 }
        let heldAfter = await loader.decodedByteCount
        #expect(
            heldAfter == 0,
            """
            The decoded cover cache still holds \(heldAfter) bytes after the app \
            went to the background, where not one of those covers is on screen. \
            That is resident memory the system cannot reclaim, carried into the \
            moment jetsam picks a victim by resident size.
            """
        )

        // Returning to the foreground costs a re-decode, never a re-download
        // and never a wrong image.
        let second = try #require(await loader.image(for: perfBackgroundArtworkURL, pixelSize: pixelSize))
        #expect(second.width == 300 && second.height == 450)
        #expect(PerfArtworkURLProtocol.state.requestCount(for: perfBackgroundArtworkURL) == 1)
        await loader.stopObservingReleaseSignals()
    }

    /// The process-wide loader is the one whose lifetime is the app's, so it is
    /// the one that must never be left without a release path.
    @Test("the shared loader observes every release signal")
    func sharedLoaderObservesReleaseSignals() async {
        let shared = BookArtworkLoader.shared
        await waitUntil { await shared.isObservingReleaseSignals }
        let isObserving = await shared.isObservingReleaseSignals
        #expect(
            isObserving,
            "BookArtworkLoader.shared lives for the lifetime of the app; unobserved, so do its decoded covers"
        )
    }
}
