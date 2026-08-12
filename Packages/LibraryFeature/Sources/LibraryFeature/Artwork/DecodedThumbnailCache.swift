import CoreGraphics
import DesignSystem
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
///
/// Dropping an entry — by ``removeAll()`` or by eviction — releases the last
/// reference this store holds to that `CGImage`, so the pixel buffer behind it
/// is freed rather than merely uncounted. `PerfBudgetMemoryTests` proves that
/// with images whose backing buffer reports its own deallocation, because a
/// byte counter returning to zero would look identical either way.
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
/// measurement of anything. What replaced it is *two* different kinds of
/// number, and this type keeps them apart on purpose, because a derivation
/// that does not compute is worse than an admitted guess:
///
/// * **Derived** — how many covers can be on screen at once. Every input is a
///   constant `EditorialShelfGrid` actually lays out with (`Space.md`,
///   `Space.lg`, ``CFCoverMetrics/shelfColumnMinimum``,
///   ``CFCoverMetrics/editorialAspect``) plus the widest supported phone, and
///   the arithmetic below really produces the result. `PerfBudgetMemoryTests`
///   re-derives it as properties — that many columns fit and one more does
///   not, that many rows reach the bottom of the screen and one fewer does not
///   — so the numbers cannot drift away from the geometry that justifies them.
/// * **Chosen** — how much scroll-back retention to buy on top of that. No
///   measurement in this package says what that should be, so it is written
///   here as a choice and labelled as one.
///
/// This sizes the cache for the phone shelf, which is the surface the repeat
/// decode was measured on (budget **P-1**). A wide iPad layout puts more covers
/// on screen than the ceiling holds; there the LRU evicts within one screen and
/// a scroll back up re-decodes. That is a bounded, honest cost — a slower
/// repeat, never a wrong image — and it is recorded in docs/PerfBudget.md
/// rather than hidden behind a bigger number nothing measured.
enum DecodedCoverWorkingSet {

    // MARK: - Inputs (the grid's own constants, and the largest phone)

    /// Widest supported iPhone logical width, in points (Pro Max class).
    static let phoneWidthPoints: CGFloat = 440

    /// Tallest supported iPhone logical height, in points (Pro Max class).
    ///
    /// Used whole, without subtracting navigation or tab-bar chrome. Chrome
    /// only ever removes rows from the screen, so ignoring it over-counts, and
    /// over-counting is the safe direction here: a ceiling derived from too
    /// FEW on-screen covers would let the cache evict inside one stationary
    /// screen, which is precisely what budget P-1's repeat path must never do.
    static let phoneHeightPoints: CGFloat = 956

    /// `EditorialShelfGrid`: `.padding(.horizontal, Space.md)`.
    static let horizontalPadding: CGFloat = Space.md

    /// `EditorialShelfGrid`: `GridItem(.adaptive(minimum:), spacing: Space.md)`.
    static let columnGutter: CGFloat = Space.md

    /// `EditorialShelfGrid`: `LazyVGrid(columns:alignment:spacing: Space.lg)`.
    static let rowSpacing: CGFloat = Space.lg

    /// `EditorialShelfGrid`: `.adaptive(minimum: CFCoverMetrics.shelfColumnMinimum)`.
    static let columnMinimumPoints: CGFloat = CFCoverMetrics.shelfColumnMinimum

    /// The largest scale factor any supported display asks for.
    static let maximumDisplayScale: CGFloat = 3

    /// Decoded covers are 8-bit RGBA.
    static let bytesPerPixel = 4

    // MARK: - Derived: what is on screen at once

    /// Columns `.adaptive(minimum:)` fits across the widest phone: the largest
    /// `n` satisfying `n × minimum + (n − 1) × gutter ≤ width − 2 × padding`.
    ///
    /// (440 − 32 + 16) / (156 + 16) = 2.46 → **2**.
    static var columns: Int {
        let available = phoneWidthPoints - 2 * horizontalPadding
        let fitted = (available + columnGutter) / (columnMinimumPoints + columnGutter)
        return max(1, Int(floor(fitted)))
    }

    /// Width one cover gets once the grid has divided that space between the
    /// columns: (440 − 32 − 16) / 2 = **196 pt**. Wider layouts add COLUMNS
    /// rather than width, so this is the per-cover ceiling on every device.
    static var coverWidthPoints: CGFloat {
        let gutters = CGFloat(columns - 1) * columnGutter
        return (phoneWidthPoints - 2 * horizontalPadding - gutters) / CGFloat(columns)
    }

    /// 196 × 1.5 = **294 pt**.
    static var coverHeightPoints: CGFloat {
        coverWidthPoints * CFCoverMetrics.editorialAspect
    }

    /// Rows with any part on screen at once.
    ///
    /// A cell is the cover PLUS the title and author beneath it, so the cover
    /// height alone is a lower bound on the row stride and this is therefore an
    /// upper bound on the rows — again the safe direction.
    /// ⌈(956 + 20) / (294 + 20)⌉ = ⌈3.11⌉ = **4**.
    static var visibleRows: Int {
        let rowStride = coverHeightPoints + rowSpacing
        return max(1, Int(ceil((phoneHeightPoints + rowSpacing) / rowStride)))
    }

    /// Covers on screen at once: 2 columns × 4 rows = **8**.
    static var visibleCovers: Int { columns * visibleRows }

    // MARK: - Chosen: scroll-back retention

    /// Rows of already-scrolled-past covers kept beyond the screen.
    ///
    /// **This is a choice, not a derivation, and it is written here as one.**
    /// Nothing in this package measures how far a reader scrolls back before
    /// giving up on a shelf, so there is no honest arithmetic that produces
    /// this number. Two rows — half the on-screen working set, four covers,
    /// 7.9 MB — is what is kept: enough that reversing direction mid-shelf
    /// costs nothing, small enough that the ceiling stays half again above the
    /// screen rather than a multiple of it. An earlier revision claimed this
    /// was "one further screen", which would have been eight covers, not four;
    /// the arithmetic and the justification now agree because the
    /// justification is the true one.
    static let retainedRows = 2

    /// 2 columns × 2 retained rows = **4**.
    static var retainedCovers: Int { columns * retainedRows }

    // MARK: - The ceiling

    static var pixelWidth: Int {
        Int(ceil(coverWidthPoints * maximumDisplayScale))
    }

    static var pixelHeight: Int {
        Int(ceil(coverHeightPoints * maximumDisplayScale))
    }

    /// Decoded bytes one shelf cover occupies at that geometry.
    static var decodedBytesPerCover: Int {
        pixelWidth * pixelHeight * bytesPerPixel
    }

    /// The ceiling: every cover that can be on screen, plus the retained rows.
    /// (8 + 4) × 2 074 464 = 24 893 568 B ≈ 23.7 MB.
    static var byteCapacity: Int {
        decodedBytesPerCover * (visibleCovers + retainedCovers)
    }
}
