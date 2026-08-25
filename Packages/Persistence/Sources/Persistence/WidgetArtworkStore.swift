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
/// No production code constructs one, so a shipping snapshot's
/// ``SharedAppStateSnapshot/continueArtworkIdentity`` is always nil. See
/// ``WidgetArtworkStore`` — the producer is deferred to WP-COVER-03.
///
/// INTERNAL, deliberately. A type nothing outside this module can name is a
/// type no caller can mistake for a shipped capability; the suite reaches it
/// through `@testable`. It becomes API when WP-COVER-03 gives it a producer.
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
/// ### NOTHING STAGES ARTWORK TODAY — the producer is deferred to WP-COVER-03
/// Read this slot as permanently empty in shipping builds, because it is.
/// ``stage(_:for:)`` and ``WidgetArtworkIdentity`` have no caller outside this
/// package's tests, so `continueBookArtworkFingerprint` is never set, the
/// `shared.continueBookArtworkFingerprint` key is never present, and the widget
/// always draws its generated cover. That is an honest placeholder rather than
/// a degraded one — but it is NOT the first clause of D2-WIDGET-ARTWORK, which
/// this package does not deliver.
///
/// So WP-COVER-02 claims what it actually ships, and no more: the
/// continue-reading card is tear-proofed, and the staged slot has a read, a
/// prune and an erasure. "Reuse existing cached cover assets" is WP-COVER-03's,
/// and the staging half stays INTERNAL until then — ``stage(_:for:)``,
/// ``artwork(for:)``, ``retain(_:)``, ``reclaim()`` and
/// ``WidgetArtworkIdentity`` are reachable only from this module and its
/// `@testable` suite. A module does not publish a symbol whose only exercise is
/// its own test: that states a capability callers may build on, and there is
/// none to build on yet. `stagingIsDeferredAndDisclosed` fails if any of them
/// becomes `public` while the producer is still missing.
///
/// What a producer still owes, and why it is a package of its own rather than a
/// line here:
/// - The publish seam has no cover identity to name. The only production
///   publisher of a ``SharedAppStateSnapshot`` is
///   `EngagementRepository.publishSharedState`, and the dashboard contract it
///   builds from carries a `Cover` of an emoji and a colour — no image at all.
///   Naming an asset means joining the continue book against the catalog, from
///   a cache, without turning a widget publish into a network fetch.
/// - The bytes live somewhere else. `LibraryFeature`'s `BookArtworkLoader`
///   holds the cached covers, in a package this one cannot import.
/// - A cached original does not fit. It is the full-size encoded cover, so it
///   is routinely larger than ``byteCapacity`` — which is sized for what the
///   WIDGET draws — and a producer therefore owes a downsample-and-re-encode
///   step, not a copy.
///
/// The halves that ARE live are the pruning (``retain(_:)``, called by every
/// publish) and the release (``reclaim()``, called by the account purge and by
/// ``SharedStateWriter/eraseSharedState()``). They run against an empty slot
/// today and are correct the moment one is not.
/// `WidgetArtworkPolicyTests.stagingIsDeferredAndDisclosed` fails the day a
/// producer lands, so this note cannot quietly go stale.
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

    /// The ceiling on a staged asset, in bytes.
    ///
    /// Derived like ``DecodedCoverWorkingSet`` in LibraryFeature: the pixels
    /// this widget actually shows, at the densest scale, four bytes each. An
    /// ENCODED cover is smaller than its decoded form, so this is a generous
    /// bound on a legitimate asset and a tight one on anything else.
    static let byteCapacity: Int = {
        let width = (coverPointWidth * maximumDisplayScale).rounded(.up)
        let height = (coverPointWidth * coverAspect * maximumDisplayScale).rounded(.up)
        return Int(width * height * 4)
    }()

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
    /// **No production caller, and not API.** This is the write half of a
    /// policy whose read, prune and erase halves ship; the app-side producer
    /// that would call it is deferred to WP-COVER-03, for the reasons in the
    /// type doc above. It stays internal until that producer exists, and is
    /// exercised only by `WidgetArtworkPolicyTests`, which needs the SHIPPED
    /// spelling of the file format to prove the reader against — a format the
    /// tests wrote themselves would prove nothing about this one.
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
