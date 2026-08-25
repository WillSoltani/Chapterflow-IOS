import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Models
import Persistence
import UniformTypeIdentifiers

// MARK: - Catalog seam

/// Answers "what is this book's cover URL?" from catalog data ALREADY on this
/// device.
///
/// Deliberately narrower than ``LibraryRepository``, and deliberately not a
/// defaulted requirement on it. A defaulted `cachedCoverImageURL` would be
/// taken silently by every forwarding wrapper and every test double — the same
/// trap ``LibraryRepository/loadSearchIndex()`` documents — and the symptom
/// would be a widget that quietly never gets a cover, which is exactly the
/// state WP-COVER-03 exists to end. A conformer here is one that really has a
/// local catalog to read.
public protocol CachedCoverCatalog: Sendable {
    /// The cover-image URL recorded for `bookId` in the LOCAL catalog cache, or
    /// `nil` when this device has no cached catalog, no row for the book, or a
    /// row without artwork.
    ///
    /// Must not fetch. "Not cached" is an answer, not a reason to go and look.
    func cachedCoverImageURL(for bookId: String) async -> String?
}

// MARK: - WidgetCoverProducer

/// Turns a book the reader is part-way through into the cover bytes the
/// home-screen widget renders — WP-COVER-03, and clause 1 of D2-WIDGET-ARTWORK
/// ("reuse existing cached cover assets").
///
/// ### Two caches, no network
/// The join this makes is between two things the app already has:
/// 1. the CACHED catalog row for the book, which is where its cover URL is
///    recorded (the dashboard's continue-reading entry carries only an emoji
///    and a colour); and
/// 2. the CACHED encoded cover bytes in ``BookArtworkLoader``, put there by the
///    shelf the reader already scrolled past.
///
/// Either one missing is `nil`, and `nil` means the widget draws its generated
/// cover. That is the honest state, and it is a state this type will not trade
/// for a download: a widget timeline runs on the system's schedule, so a fetch
/// here is network traffic on a cadence the user never agreed to and cannot
/// see. `WidgetCoverProducerTests` pins that a miss stays a miss.
///
/// ### Why re-encode
/// What the cache holds is the SHELF's cover — a full-size JPEG or PNG,
/// routinely larger than the widget slot's whole budget. The widget draws it at
/// ``WidgetArtworkStore/coverPixelWidth`` × ``WidgetArtworkStore/coverPixelHeight``,
/// so that is what gets decoded (by ImageIO, at thumbnail size, never the full
/// bitmap) and re-encoded. A result that still will not fit is `nil`: the slot
/// refuses an oversized payload rather than truncating it, so producing one is
/// the same as producing nothing.
///
/// ### Where the work happens, and when it stops
/// This is an actor, so the decode and the encode run off the main actor.
///
/// The writer bounds the wait at ``SharedStateWriter/artworkDeadline`` and
/// abandons this call on an overrun, so a publish is never held up by artwork
/// however slow this is. That bound is the WRITER's, not this actor's: the
/// steps below are each uninterruptible once entered — a SwiftData fetch, a
/// URLCache read, an ImageIO decode, a CoreGraphics encode — and none of them
/// can be stopped part-way. What this actor can do, and does, is check
/// `Task.isCancelled` BETWEEN them, so an abandoned call stops at the next
/// boundary instead of finishing work whose answer nobody will read.
public actor WidgetCoverProducer: WidgetCoverProducing {

    /// JPEG quality for the re-encode.
    ///
    /// A cover at 168×219 is small enough that the quality knob decides
    /// nothing about whether it fits — every setting lands an order of
    /// magnitude under the budget — so this is chosen for how it LOOKS at
    /// 3× on a home screen, not to hit a size.
    static let encodingQuality = 0.85

    private let catalog: any CachedCoverCatalog
    private let artwork: any CachedBookArtworkReading

    /// The production producer: this session's catalog, and the process-wide
    /// cover cache the shelves fill.
    public static func production(catalog: any CachedCoverCatalog) -> WidgetCoverProducer {
        WidgetCoverProducer(catalog: catalog, artwork: BookArtworkLoader.shared)
    }

    init(catalog: any CachedCoverCatalog, artwork: any CachedBookArtworkReading) {
        self.catalog = catalog
        self.artwork = artwork
    }

    // MARK: - WidgetCoverProducing

    public func stagedCover(for bookId: String, byteBudget: Int) async -> StagedWidgetCover? {
        guard !bookId.isEmpty, byteBudget > 0 else { return nil }
        // Between every step: the writer has a deadline, and past it this
        // answer is not wanted. Giving up here is the same `nil` as a cache
        // miss — no cover for this publish, and the next one asks again.
        guard !Task.isCancelled else { return nil }
        guard let rawURL = await catalog.cachedCoverImageURL(for: bookId),
              !rawURL.isEmpty else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        guard let image = await artwork.cachedImage(for: rawURL, pixelSize: Self.pixelSize) else {
            return nil
        }
        guard !Task.isCancelled else { return nil }
        guard let data = Self.encode(image), !data.isEmpty, data.count <= byteBudget else {
            return nil
        }
        return StagedWidgetCover(fingerprint: Self.fingerprint(of: data), data: data)
    }

    // MARK: - Geometry

    /// The bounds the widget draws its cover at, published by the store that
    /// owns the slot so this cannot drift from what is actually rendered.
    static let pixelSize = CGSize(
        width: WidgetArtworkStore.coverPixelWidth,
        height: WidgetArtworkStore.coverPixelHeight
    )

    // MARK: - Encoding

    /// Re-encodes `image` as JPEG, or `nil` when it will not encode.
    ///
    /// `nil` rather than a partial buffer: half an image is not a cover, and
    /// the slot's contract is a whole asset or none.
    static func encode(_ image: CGImage) -> Data? {
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            buffer as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: encodingQuality] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return buffer as Data
    }

    /// Names the bytes, and only the bytes.
    ///
    /// Derived FROM the payload, so a fingerprint can never survive a change to
    /// the pixels it names — which is what lets the widget treat a matching
    /// fingerprint as proof the staged file is the asset the card meant. Hex,
    /// so it carries neither of the separators the staged file is framed with.
    static func fingerprint(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
