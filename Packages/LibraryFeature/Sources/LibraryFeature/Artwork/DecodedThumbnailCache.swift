import CoreGraphics
import Foundation

// MARK: - Decoded thumbnail cache
//
// Extracted from ``BookArtworkLoader`` so that file stays inside the 600-line
// budget and so the store, its ceiling and the derivation of that ceiling sit
// together.

/// Identity of one decoded thumbnail: the normalized artwork URL plus the exact
/// pixel bounds it was produced for.
///
/// Both halves are part of the identity. Serving a thumbnail decoded for a
/// different size would put a blurred or oversized image under a cover it was
/// never measured for, and serving one decoded for a different URL would put
/// another book's artwork in this row (AGENTS §15).
struct DecodedThumbnailKey: Hashable {
    let url: BookArtworkURL
    let width: Int
    let height: Int

    init(url: BookArtworkURL, pixelSize: CGSize) {
        self.url = url
        width = max(1, Int(ceil(pixelSize.width)))
        height = max(1, Int(ceil(pixelSize.height)))
    }
}

/// A bounded least-recently-used store of decoded thumbnails.
///
/// The bound is in DECODED bytes, which is the number that actually occupies
/// memory — an entry count would let a handful of large covers quietly exceed
/// any figure the memory budget claims. When the ceiling is crossed the least
/// recently used entries are dropped until the total fits again, so the cache
/// can never grow without limit and a miss only ever costs the decode it
/// already owed.
///
/// A bound is not a release path, so the store also has ``removeAll()``:
/// unlike `URLCache`'s memory portion, a Swift dictionary of `CGImage` is
/// memory the system cannot reclaim on its own, including while the app is
/// backgrounded and jetsam is choosing a victim. ``BookArtworkLoader/purge()``
/// is what calls it.
struct DecodedThumbnailCache {
    private let byteCapacity: Int
    private var entries: [DecodedThumbnailKey: CGImage] = [:]
    /// Keys ordered least-recently-used first.
    private var recency: [DecodedThumbnailKey] = []
    private(set) var byteCount = 0

    init(byteCapacity: Int) {
        self.byteCapacity = max(0, byteCapacity)
    }

    var count: Int { entries.count }

    var isEmpty: Bool { entries.isEmpty }

    mutating func value(for key: DecodedThumbnailKey) -> CGImage? {
        guard let image = entries[key] else { return nil }
        touch(key)
        return image
    }

    mutating func insert(_ image: CGImage, for key: DecodedThumbnailKey) {
        let size = Self.decodedBytes(of: image)
        // An image that cannot fit alone would evict the entire cache and then
        // still not be retained; leave it out rather than emptying the cache.
        guard size <= byteCapacity else { return }
        if let existing = entries[key] {
            byteCount -= Self.decodedBytes(of: existing)
            recency.removeAll { $0 == key }
        }
        entries[key] = image
        recency.append(key)
        byteCount += size
        evictUntilWithinCapacity()
    }

    /// Releases every decoded thumbnail.
    ///
    /// Dropping the images costs exactly the decode each one already owed the
    /// first time; holding them while the system is short of memory can cost
    /// the whole process.
    mutating func removeAll() {
        entries.removeAll(keepingCapacity: false)
        recency.removeAll(keepingCapacity: false)
        byteCount = 0
    }

    private mutating func touch(_ key: DecodedThumbnailKey) {
        guard let index = recency.firstIndex(of: key) else { return }
        recency.remove(at: index)
        recency.append(key)
    }

    private mutating func evictUntilWithinCapacity() {
        while byteCount > byteCapacity, let oldest = recency.first {
            recency.removeFirst()
            if let evicted = entries.removeValue(forKey: oldest) {
                byteCount -= Self.decodedBytes(of: evicted)
            }
        }
    }

    private static func decodedBytes(of image: CGImage) -> Int {
        image.bytesPerRow * image.height
    }
}

// MARK: - Where the ceiling comes from

/// The working set ``BookArtworkLoader/decodedCacheCapacity`` is sized for.
///
/// The ceiling started life as `memoryCapacity` copied, which is not a
/// measurement of anything. It is now derived from the geometry this package
/// actually renders covers at, so the number can be checked against the code
/// that produces the images instead of taken on trust, and it moves when the
/// shelf geometry moves. `PerfBudgetMemoryTests` pins the derivation against a
/// real decoded image of exactly this size.
///
/// This sizes the cache for the phone shelf, which is the surface the repeat
/// decode was measured on (budget **P-1**). A wide iPad layout puts more covers
/// on screen than the ceiling holds; there the LRU evicts within one screen and
/// a scroll back up re-decodes. That is a bounded, honest cost — a slower
/// repeat, never a wrong image — and it is recorded in docs/PerfBudget.md
/// rather than hidden behind a bigger number nothing measured.
enum DecodedCoverWorkingSet {
    /// Widest cover the editorial shelf renders on a phone, in points.
    ///
    /// `EditorialShelfGrid` uses `LazyVGrid(.adaptive(minimum: 156))` with
    /// 16 pt gutters inside 16 pt horizontal padding. On the widest supported
    /// iPhone (440 pt) that is two columns of (440 − 32 − 16) / 2 = 196 pt.
    /// Wider layouts add COLUMNS rather than width, so the per-cover figure
    /// does not grow past this on any supported device.
    static let coverWidthPoints: CGFloat = 196

    /// Covers of that size on screen at once: two columns by three rows on a
    /// 956 pt tall phone (294 pt of cover plus title, author and row spacing
    /// per cell).
    static let visibleCovers = 8

    /// One further screen of scroll-ahead, so the covers the user has just
    /// scrolled past — the ones a flick back asks for again — survive.
    static let scrollAheadCovers = 4

    /// The largest scale factor any supported display asks for.
    static let maximumDisplayScale: CGFloat = 3

    /// Decoded covers are 8-bit RGBA.
    static let bytesPerPixel = 4

    static var pixelWidth: Int {
        Int(ceil(coverWidthPoints * maximumDisplayScale))
    }

    static var pixelHeight: Int {
        Int(ceil(coverWidthPoints * CFCoverMetrics.editorialAspect * maximumDisplayScale))
    }

    /// Decoded bytes one shelf cover occupies at that geometry.
    static var decodedBytesPerCover: Int {
        pixelWidth * pixelHeight * bytesPerPixel
    }

    /// The ceiling: a full screen of shelf covers plus a screen of scroll-ahead.
    static var byteCapacity: Int {
        decodedBytesPerCover * (visibleCovers + scrollAheadCovers)
    }
}
