import Foundation

// MARK: - Identity

/// The book a staged cover asset depicts, and which asset of that book it is.
///
/// Artwork alone is anonymous: a JPEG in a shared container says nothing about
/// whose book it is or whether the widget is still naming that book. This pairs
/// the pixels with the identity they belong to, and it is written INTO the
/// staged file rather than kept beside it — so a reader that wants a particular
/// book's cover cannot be handed a different book's by a partial write, a
/// rename, or a file that outlived the publish that put it there.
///
/// Built by ``SharedStateWriter`` on every publish that has a cover to stage,
/// from the continue book's id and the fingerprint the producer computed FROM
/// the bytes it handed over (WP-COVER-03).
///
/// Still INTERNAL after that producer landed, and deliberately so: the producer
/// hands this module `StagedWidgetCover` — bytes plus a token — and the module
/// pairs it with the book itself. Nothing outside Persistence needs to name an
/// identity, so nothing outside Persistence can mint one that disagrees with
/// the card being published. `WidgetArtworkPolicyTests` pins which files may
/// name it.
struct WidgetArtworkIdentity: Hashable, Sendable {
    let bookId: String
    /// What would distinguish this asset from another of the same book — the
    /// source URL the app already cached, normalised by the caller, once a
    /// producer exists. Any stable, non-empty token works; the store only
    /// compares it.
    let fingerprint: String

    /// Fails for an identity that cannot be written and read back unchanged:
    /// an empty part, or one carrying the separators the header is framed
    /// with. Refusing is the honest outcome — a mangled header would make a
    /// real cover unreadable, or worse, make two different books compare equal.
    init?(bookId: String, fingerprint: String) {
        guard !bookId.isEmpty, !fingerprint.isEmpty else { return nil }
        let framing = CharacterSet(charactersIn: "\(WidgetArtworkStore.identitySeparator)\(WidgetArtworkStore.headerTerminator)")
        guard bookId.rangeOfCharacter(from: framing) == nil,
              fingerprint.rangeOfCharacter(from: framing) == nil else { return nil }
        self.bookId = bookId
        self.fingerprint = fingerprint
    }

    var header: String {
        "\(bookId)\(WidgetArtworkStore.identitySeparator)\(fingerprint)"
    }
}

// MARK: - WidgetArtworkStore

/// The one cover asset the home-screen widget may render, and the rules that
/// stop it being the wrong one.
///
/// ### Why a store at all
/// D2-WIDGET-ARTWORK: the widget reuses cover assets the app has ALREADY
/// cached, never fetches from a timeline, and shows the designed placeholder
/// when it has nothing. A widget process cannot reach the app's `URLCache`, so
/// anything it renders would have to be staged into the App Group by the app.
///
/// ### WHO FILLS IT — WP-COVER-03
/// ``SharedStateWriter/flush()`` stages, on every publish, and it is the only
/// thing that does. It asks the attached ``WidgetCoverProducing`` for the cover
/// the app has ALREADY cached for the continue book; `LibraryFeature`'s
/// `WidgetCoverProducer` answers by joining that book against the cached
/// catalog and re-encoding the cached cover to the geometry below. A miss at
/// any step — no cached catalog row, no cached bytes, an image that will not
/// encode inside the budget — is `nil`, and `nil` stages NOTHING and publishes
/// no fingerprint. The widget then draws its generated cover, which is the
/// honest state rather than a degraded one (D2-WIDGET-ARTWORK).
///
/// Nothing here ever fetches. The producer reads caches; a cache miss is a
/// missing cover, never a download.
///
/// The staging half stays INTERNAL even now — ``stage(_:for:)``,
/// ``artwork(for:)``, ``retain(_:)``, ``reclaim()`` and
/// ``WidgetArtworkIdentity`` are reachable only from this module and its
/// `@testable` suite, because the producer needs none of them: it hands over
/// ``StagedWidgetCover`` and this module does the pairing. What WP-COVER-03
/// widened is exactly what a producer cannot compute without — the pixel bounds
/// the widget draws at (``coverPixelWidth``/``coverPixelHeight``) and the
/// ``WidgetCoverProducing`` contract itself.
/// `WidgetCoverProducerWiringTests` pins that the producer exists, is reached
/// from the publish seam, is attached and detached by the session that owns it,
/// and cannot fetch.
///
/// ### The fingerprint names the bytes that were staged
/// `continueBookArtworkFingerprint` is filled in by the WRITER, from what THIS
/// publish actually put in the slot — never by the caller handing over a
/// snapshot. A publish that staged nothing publishes no fingerprint, so the
/// widget can never be told an asset is there when it is not.
///
/// The pruning (``retain(_:)``, called by every publish) and the release
/// (``reclaim()``, called by the account purge and by
/// ``SharedStateWriter/eraseSharedState()``) are unchanged: the moment the
/// continue book changes, the previous book's cover stops matching and the slot
/// is emptied.
///
/// ### One slot
/// There is exactly one file, holding exactly one book's cover. A widget that
/// names one book has no use for a second book's art, and a directory that
/// grows one asset per book read is an unbounded cache in a shared container
/// nobody is watching. ``retain(_:)`` empties the slot the moment its contents
/// stop matching what the app is publishing.
///
/// ### Bounded, and reclaimable
/// ``byteCapacity`` is derived from the geometry the Continue Reading widget
/// actually renders — see the constants below — not from a round number. A
/// payload over the ceiling is REFUSED rather than truncated: a half-written
/// cover is a corrupt image, and a corrupt image is not a better answer than
/// the placeholder. ``reclaim()`` is the release path; the account purge calls
/// it, and it is what makes this a cache rather than a leak.
///
/// ### Account content
/// What the reader is reading is the account's, so this directory is the
/// account's. ``AppGroupAccountPurge`` removes it as part of
/// ``AccountLocalStore/appGroupWidgetSnapshot``, and
/// `AppGroupSurfaceGuardTests` fails if it stops.
public struct WidgetArtworkStore: Sendable {

    // MARK: Layout

    /// The directory inside the App Group container. Mirrored by
    /// `ChapterflowWidgets/WidgetDataReader.swift`, which has no way to import
    /// this package; `WidgetArtworkPolicyTests` pins the two together.
    static let directoryName = "WidgetArtwork"

    /// The single slot. Fixed rather than derived from the book, so a stale
    /// asset is overwritten in place instead of accumulating beside its
    /// successor.
    ///
    /// Deliberately undotted: `AppGroupSurfaceGuardTests` reads dotted literals
    /// in the widget source as stored KEYS, and a file name that looks like a
    /// key would be reported as one the purge leaves behind.
    static let fileName = "continue-cover"

    /// Frames the two halves of the identity header.
    static let identitySeparator: Character = "\u{1F}"
    /// Ends the identity header; everything after it is image bytes.
    static let headerTerminator: Character = "\u{1E}"

    // MARK: Ceiling

    /// The width the Continue Reading widget draws its cover at, in points.
    static let coverPointWidth = 56.0
    /// Height ÷ width for that cover.
    static let coverAspect = 1.3
    /// The densest display the asset has to look right on.
    static let maximumDisplayScale = 3.0

    /// The pixel bounds the widget's cover occupies at the densest scale.
    ///
    /// PUBLIC because the producer cannot do its job without them: decoding the
    /// cached original at any other size either wastes bytes the slot does not
    /// have or hands the widget an image softer than what it draws. Nothing
    /// else about staging is published — see the type doc.
    public static let coverPixelWidth = Int((coverPointWidth * maximumDisplayScale).rounded(.up))
    /// Companion to ``coverPixelWidth``.
    public static let coverPixelHeight = Int(
        (coverPointWidth * coverAspect * maximumDisplayScale).rounded(.up)
    )

    /// The ceiling on a staged asset, in bytes.
    ///
    /// Derived like ``DecodedCoverWorkingSet`` in LibraryFeature: the pixels
    /// this widget actually shows, at the densest scale, four bytes each. An
    /// ENCODED cover is smaller than its decoded form, so this is a generous
    /// bound on a legitimate asset and a tight one on anything else.
    static let byteCapacity: Int = coverPixelWidth * coverPixelHeight * 4

    // MARK: State

    /// The staged directory, or `nil` when this process cannot address the App
    /// Group at all. Unaddressable is not empty: every query answers "no
    /// artwork", and every removal answers "not cleared".
    private let directory: URL?

    /// Roots a store at `<containerRoot>/WidgetArtwork`. `nil` disables it.
    init(containerRoot: URL?) {
        directory = containerRoot?.appending(path: Self.directoryName, directoryHint: .isDirectory)
    }

    /// The real App Group container, or a disabled store when this process
    /// cannot reach it.
    public static func production() -> WidgetArtworkStore {
        WidgetArtworkStore(
            containerRoot: FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: AppGroup.identifier
            )
        )
    }

    private var file: URL? {
        directory?.appending(path: Self.fileName)
    }

    // MARK: - Staging

    /// Stages `data` as the cover of `identity`, replacing whatever the slot
    /// held, and returns whether a RE-READ found the new asset there.
    ///
    /// Called by ``SharedStateWriter/flush()`` — the one production caller, and
    /// still not API: a producer outside this module hands over
    /// ``StagedWidgetCover`` and never names an identity, so no other module
    /// can put bytes in this slot under a book of its own choosing.
    ///
    /// The `Bool` is the whole point. It is a RE-READ, not "the write call did
    /// not throw", so a caller may only publish a fingerprint for an asset it
    /// has just proved is readable back out of the slot.
    ///
    /// Refuses empty payloads and payloads over ``byteCapacity``. The write is
    /// atomic, so a reader sees either the whole previous asset or the whole
    /// new one — never a header from one and pixels from another.
    @discardableResult
    func stage(_ data: Data, for identity: WidgetArtworkIdentity) -> Bool {
        guard let directory, let file else { return false }
        guard !data.isEmpty, data.count <= Self.byteCapacity else { return false }
        var payload = Data("\(identity.header)\(Self.headerTerminator)".utf8)
        payload.append(data)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            StoreProtection.protectDirectory(at: directory)
            try payload.write(to: file, options: .atomic)
        } catch {
            return false
        }
        return artwork(for: identity) == data
    }

    /// The staged cover of `identity`, or `nil`.
    ///
    /// `nil` when nothing is staged, when the slot holds a DIFFERENT book's or
    /// a different asset's cover, or when the file cannot be read or framed.
    /// Every one of those is the same answer to the widget: draw the designed
    /// placeholder, because there is no image this app can prove belongs to the
    /// book it is naming.
    func artwork(for identity: WidgetArtworkIdentity) -> Data? {
        guard let staged = read(), staged.identity == identity else { return nil }
        return staged.payload
    }

    /// Empties the slot unless it holds `identity`'s cover, and returns whether
    /// a re-read agrees.
    ///
    /// Called on every publish. The continue-reading book changing is exactly
    /// when the previous book's cover becomes an image of something the user is
    /// no longer reading, and `nil` — no continue book at all — is when it
    /// becomes an image of nothing.
    @discardableResult
    func retain(_ identity: WidgetArtworkIdentity?) -> Bool {
        guard directory != nil else { return false }
        if let identity, artwork(for: identity) != nil { return true }
        return reclaim()
    }

    // MARK: - Release

    /// Removes the staged directory and everything in it, and returns whether a
    /// RE-READ found it gone.
    ///
    /// The release path a bounded cache owes: the account purge calls it, and
    /// so does every publish whose identity no longer matches what is staged.
    @discardableResult
    func reclaim() -> Bool {
        guard let directory else { return false }
        let manager = FileManager.default
        let path = directory.path(percentEncoded: false)
        if manager.fileExists(atPath: path) {
            try? manager.removeItem(at: directory)
        }
        return !manager.fileExists(atPath: path)
    }

    // MARK: - Private

    private func read() -> (identity: WidgetArtworkIdentity, payload: Data)? {
        guard let file, let raw = try? Data(contentsOf: file) else { return nil }
        guard let terminator = raw.firstIndex(of: Self.headerTerminator.asciiValue ?? 0x1E) else {
            return nil
        }
        guard let header = String(data: raw[raw.startIndex..<terminator], encoding: .utf8) else {
            return nil
        }
        let parts = header.split(separator: Self.identitySeparator, omittingEmptySubsequences: false)
        guard parts.count == 2,
              let identity = WidgetArtworkIdentity(
                  bookId: String(parts[0]),
                  fingerprint: String(parts[1])
              ) else {
            return nil
        }
        let payload = Data(raw[raw.index(after: terminator)...])
        guard !payload.isEmpty, payload.count <= Self.byteCapacity else { return nil }
        return (identity, payload)
    }
}

// MARK: - The producer contract

/// One book's cover, as bytes that are ALREADY on this device, sized for the
/// widget slot.
///
/// The fingerprint is computed FROM `data` by whoever produced it, so it can
/// never name pixels other than the ones being handed over. That is what makes
/// it safe for ``SharedStateWriter`` to publish as the card's
/// `continueBookArtworkFingerprint`: the widget matches the fingerprint it read
/// against the one written into the staged file, and a mismatch is no cover.
public struct StagedWidgetCover: Sendable, Equatable {
    /// Which asset of the book this is. Any stable, non-empty token that
    /// changes when the pixels change.
    public let fingerprint: String
    /// The encoded image. Must be non-empty and within the byte budget the
    /// producer was given; ``WidgetArtworkStore/stage(_:for:)`` refuses
    /// anything else rather than truncating it.
    public let data: Data

    public init(fingerprint: String, data: Data) {
        self.fingerprint = fingerprint
        self.data = data
    }
}

/// Where ``SharedStateWriter`` gets the cover it stages for the widget.
///
/// Implemented in `LibraryFeature`, which owns the cached cover bytes; this
/// module states the contract because it owns the slot. The session graph
/// attaches the production conformer with
/// ``SharedStateWriter/configure(coverProducer:owner:)``, and takes it away
/// again when that session ends.
///
/// ### The two rules a conformer may not break
/// 1. **Cached only.** D2-WIDGET-ARTWORK: a widget's cover is reuse of an asset
///    the app already has. A conformer that fetches turns every publish — and
///    therefore every widget refresh — into network traffic the user did not
///    ask for, on a schedule they cannot see. Answer `nil` instead; the widget
///    draws its generated cover, which is the honest state.
/// 2. **Bounded and prompt.** `nil` is always available, so there is never a
///    reason to make the publish wait. The writer does not take that on trust:
///    it stops waiting at ``SharedStateWriter/artworkDeadline`` and publishes
///    without a cover, ABANDONING the call rather than awaiting it — so an
///    overrun costs the reader nothing but a generated cover. What a slow
///    conformer does cost is its own wasted work, which is why a conformer
///    should check `Task.isCancelled` between its steps: it is asked to stop.
///    Bytes that arrive after the card was written are never staged, because
///    they belong to a card that may already be gone.
public protocol WidgetCoverProducing: Sendable {
    /// The cover the app has already cached for `bookId`, re-encoded to fit
    /// `byteBudget`, or `nil` when there is nothing to stage.
    ///
    /// `nil` covers every honest miss: an unknown book, a book whose cover was
    /// never loaded, a cache that has since been evicted, an image that cannot
    /// be re-encoded inside the budget. None of them is an error worth
    /// surfacing — each one means the widget draws its generated cover.
    ///
    /// - Parameter byteBudget: the largest encoded payload the slot accepts.
    ///   A result over it is refused by the store, so producing one is the same
    ///   as producing nothing; return `nil` rather than a payload that will be
    ///   dropped.
    func stagedCover(for bookId: String, byteBudget: Int) async -> StagedWidgetCover?
}
