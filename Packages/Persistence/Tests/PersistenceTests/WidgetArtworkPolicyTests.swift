import Foundation
import Testing
@testable import Persistence

/// WP-COVER-02 — the widget artwork policy.
///
/// The home-screen widget renders one book's identity: a title, a chapter, a
/// progress bar and a cover. Those five values are not one value. They are
/// separate `UserDefaults` keys and, for real artwork, a separate file, written
/// one after another by a process the system may suspend or kill between any
/// two writes — and read by a DIFFERENT process that can look at any moment in
/// between. Nothing so far stopped the widget from pairing the title it read
/// after a write with the cover it read before one.
///
/// D2-WIDGET-ARTWORK is the owner decision these tests enforce: the widget
/// reuses cached cover assets, never fetches from a timeline, and shows an
/// honest placeholder when it has nothing it can prove belongs to the book it
/// is naming.
@Suite("Widget artwork policy")
@MainActor
struct WidgetArtworkPolicyTests {

    /// The staged-artwork directory, spelled out. The shipped constant is
    /// pinned to this literal below, so the guard cannot be satisfied by
    /// renaming the directory out from under the purge.
    private static let artworkDirectory = "WidgetArtwork"

    private static func identity(
        _ bookId: String,
        _ fingerprint: String = "cover-v1"
    ) throws -> WidgetArtworkIdentity {
        try #require(WidgetArtworkIdentity(bookId: bookId, fingerprint: fingerprint))
    }

    private static let cover = Data(repeating: 0xAB, count: 4_096)

    private static let storeSource =
        "Packages/Persistence/Sources/Persistence/WidgetArtworkStore.swift"
    private static let snapshotSource =
        "Packages/Persistence/Sources/Persistence/SharedAppStateSnapshot.swift"
    private static let writerSource =
        "Packages/Persistence/Sources/Persistence/SharedStateWriter.swift"

    /// The ceiling written out by hand, from the geometry rather than from the
    /// constant under test.
    private static let geometryCeiling: Int = {
        let width: Double = (56.0 * 3.0).rounded(.up)
        let height: Double = (56.0 * 1.3 * 3.0).rounded(.up)
        return Int(width * height * 4.0)
    }()

    /// Stages a cover the way the app stages one, and returns the file it lands
    /// in so a test can ask whether the bytes are still readable at all —
    /// separately from whether the store will hand them back.
    @discardableResult
    private func stageArtwork(
        _ group: HermeticAppGroup,
        for identity: WidgetArtworkIdentity,
        bytes: Data = WidgetArtworkPolicyTests.cover
    ) throws -> URL {
        #expect(group.artwork.stage(bytes, for: identity))
        return group.url(Self.artworkDirectory).appending(path: WidgetArtworkStore.fileName)
    }

    private func isReadable(_ url: URL) -> Bool {
        (try? Data(contentsOf: url)) != nil
    }

    /// True when `text` contains `lines` as a contiguous, in-order run of
    /// lines, compared after trimming the indentation each side happens to sit
    /// at. Line content and order are exact.
    private static func containsOrderedBlock(_ text: String, _ lines: [String]) -> Bool {
        guard !lines.isEmpty else { return false }
        let trimmed = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard trimmed.count >= lines.count else { return false }
        for start in 0...(trimmed.count - lines.count)
        where Array(trimmed[start..<(start + lines.count)]) == lines {
            return true
        }
        return false
    }

    // MARK: - No cross-account imagery

    @Test("staged cover artwork does not survive the account it was staged for")
    func stagedArtworkDoesNotSurviveAccountDeletion() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        await group.writer.publishImmediately(SharedAppStateSnapshot(
            continueBookId: "deep-work",
            continueBookTitle: "Deep Work",
            continueBookCoverEmoji: "🧠",
            continueBookCoverColor: "#3A86FF",
            continueChapterNumber: 7,
            continueProgress: 0.42,
            lastUpdated: Date()
        ))
        let identity = try Self.identity("deep-work")
        let staged = try stageArtwork(group, for: identity)
        #expect(isReadable(staged))
        #expect(group.artwork.artwork(for: identity) == Self.cover)

        let outcome = await group.purge.purge(accountFingerprint: erasedAccountFingerprint)

        // The account is gone. Its cover art is imagery of what it was
        // reading; leaving it in the shared container leaves it renderable
        // under whoever signs in next.
        #expect(!isReadable(staged), "deleted account's cover artwork is still readable")
        #expect(group.artwork.artwork(for: identity) == nil)
        #expect(outcome.isComplete)
    }

    // MARK: - No stale imagery

    @Test("cover artwork does not outlive the book it depicts")
    func stagedArtworkDoesNotOutliveItsBook() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        await group.writer.publishImmediately(SharedAppStateSnapshot(
            continueBookId: "deep-work",
            continueBookTitle: "Deep Work",
            continueBookCoverEmoji: "🧠",
            continueBookCoverColor: "#3A86FF",
            continueChapterNumber: 7,
            continueProgress: 0.42,
            lastUpdated: Date()
        ))
        let identity = try Self.identity("deep-work")
        let staged = try stageArtwork(group, for: identity)

        // The reader moves to a different book. The widget's next timeline
        // names that book.
        await group.writer.publishImmediately(SharedAppStateSnapshot(
            continueBookId: "atomic-habits",
            continueBookTitle: "Atomic Habits",
            continueBookCoverEmoji: "⚛️",
            continueBookCoverColor: "#FF6B6B",
            continueChapterNumber: 1,
            continueProgress: 0.05,
            lastUpdated: Date()
        ))

        #expect(
            !isReadable(staged),
            "the previous book's cover is still staged under the new book's title"
        )
        #expect(group.artwork.artwork(for: identity) == nil)
    }

    @Test("a partial re-write cannot put a new title over the previous book's cover")
    func partialRewriteCannotTearIdentity() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        await group.writer.publishImmediately(SharedAppStateSnapshot(
            continueBookId: "deep-work",
            continueBookTitle: "Deep Work",
            continueBookCoverEmoji: "🧠",
            continueBookCoverColor: "#3A86FF",
            continueChapterNumber: 7,
            continueProgress: 0.42,
            lastUpdated: Date()
        ))

        // The next publish is interrupted — suspended, jetsammed, or simply
        // read across — after the title landed and before the cover did.
        group.suite.set("Atomic Habits", forKey: SharedStateKeys.continueBookTitle)

        let read = group.reader.load()

        // Atomic Habits over Deep Work's brain emoji is a book that does not
        // exist. The honest answer is no continue card at all.
        #expect(read.hasContinueReading == false, "reader surfaced a torn book identity")
        #expect(read.continueBookTitle == nil)
        #expect(read.continueBookCoverEmoji == nil)
    }

    @Test("a cover staged for one book is never handed back for another")
    func artworkIsBoundToItsBook() throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        let deepWork = try Self.identity("deep-work")
        try stageArtwork(group, for: deepWork)

        // Same slot, same bytes on disk — a different book, and a different
        // asset of the same book.
        #expect(group.artwork.artwork(for: try Self.identity("atomic-habits")) == nil)
        #expect(group.artwork.artwork(for: try Self.identity("deep-work", "cover-v2")) == nil)
        #expect(group.artwork.artwork(for: deepWork) == Self.cover)
    }

    @Test("the publish that names a book keeps that book's cover")
    func artworkSurvivesItsOwnBooksRepublish() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        let identity = try Self.identity("deep-work")
        // WP-COVER-02 staged this out of band and handed the fingerprint to the
        // writer in the snapshot, because there was no producer to ask.
        // WP-COVER-03 supplied one, and made the fingerprint the WRITER's to
        // fill in from what it actually staged — a card can no longer claim a
        // cover nobody put in the slot. The property under test is unchanged
        // and is now reached the way the app reaches it.
        let producer = StubCoverProducer(.cover(
            StagedWidgetCover(fingerprint: "cover-v1", data: Self.cover)
        ))
        await group.writer.configure(coverProducer: producer)

        // Progress moves; the book does not. Dropping the cover here would
        // make the widget flicker back to the generated placeholder on every
        // dashboard refresh.
        var stagedAt: [Date] = []
        for progress in [0.42, 0.55, 0.61] {
            await group.writer.publishImmediately(SharedAppStateSnapshot(
                continueBookId: "deep-work",
                continueBookTitle: "Deep Work",
                continueBookCoverEmoji: "\u{1F9E0}",
                continueBookCoverColor: "#3A86FF",
                continueChapterNumber: 7,
                continueProgress: progress,
                lastUpdated: Date()
            ))
            let file = group.url(Self.artworkDirectory).appending(path: WidgetArtworkStore.fileName)
            stagedAt.append(try #require(
                FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.modificationDate]
                    as? Date
            ))
        }
        #expect(group.artwork.artwork(for: identity) == Self.cover)
        // And the same bytes were not re-written on every refresh. The slot is
        // replaced when the cover CHANGES; a dashboard poll is not a change.
        #expect(Set(stagedAt).count == 1, "the unchanged cover was re-written: \(stagedAt)")
        #expect(await producer.requests.count == 3)

        let read = group.reader.load()
        #expect(read.continueBookId == "deep-work")
        #expect(read.continueBookArtworkFingerprint == "cover-v1")
        #expect(read.continueArtworkIdentity == identity)
    }

    @Test("an intact card survives its own round trip")
    func intactCardIsReadBack() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        await group.writer.publishImmediately(SharedAppStateSnapshot(
            streakDays: 12,
            continueBookId: "deep-work",
            continueBookTitle: "Deep Work",
            continueBookCoverEmoji: "\u{1F9E0}",
            continueBookCoverColor: "#3A86FF",
            continueBookArtworkFingerprint: "cover-v1",
            continueChapterNumber: 7,
            continueProgress: 0.42,
            dueReviewCount: 3,
            lastUpdated: Date()
        ))

        let read = group.reader.load()
        #expect(read.hasContinueReading)
        #expect(read.continueBookTitle == "Deep Work")
        #expect(read.continueBookCoverEmoji == "\u{1F9E0}")
        #expect(read.continueChapterNumber == 7)
        #expect(read.streakDays == 12)
        #expect(read.dueReviewCount == 3)
    }

    @Test("a torn card does not take the streak and goal down with it")
    func tornCardKeepsUnrelatedFields() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        await group.writer.publishImmediately(SharedAppStateSnapshot(
            streakDays: 12,
            continueBookId: "deep-work",
            continueBookTitle: "Deep Work",
            continueBookCoverEmoji: "\u{1F9E0}",
            continueChapterNumber: 7,
            continueProgress: 0.42,
            dueReviewCount: 3,
            dailyGoalMinutes: 20,
            goalProgressMinutes: 8,
            lastUpdated: Date()
        ))
        group.suite.set(9, forKey: SharedStateKeys.continueChapterNumber)

        let read = group.reader.load()
        #expect(read.hasContinueReading == false)
        // The streak and the goal were not part of the identity that tore, and
        // zeroing them would be its own false statement.
        #expect(read.streakDays == 12)
        #expect(read.dueReviewCount == 3)
        #expect(read.dailyGoalMinutes == 20)
        #expect(read.goalProgressMinutes == 8)
    }

    @Test("clearing the continue book clears its cover and its commit")
    func clearingTheCardClearsEverything() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        let identity = try Self.identity("deep-work")
        await group.writer.publishImmediately(SharedAppStateSnapshot(
            continueBookId: "deep-work",
            continueBookTitle: "Deep Work",
            continueBookArtworkFingerprint: "cover-v1",
            continueChapterNumber: 7,
            continueProgress: 0.42,
            lastUpdated: Date()
        ))
        try stageArtwork(group, for: identity)

        await group.writer.publishImmediately(SharedAppStateSnapshot(lastUpdated: Date()))

        #expect(group.artwork.artwork(for: identity) == nil)
        #expect(group.suite.object(forKey: SharedStateKeys.continueIdentityStamp) == nil)
        #expect(group.reader.load().hasContinueReading == false)
    }

    // MARK: - Bounded, and reclaimable

    @Test("the staged slot is bounded by the geometry the widget draws")
    func stagingIsBounded() throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        let identity = try Self.identity("deep-work")
        let ceiling = WidgetArtworkStore.byteCapacity
        // Derived from the cover this widget actually renders, not a round
        // number: 56pt wide, 1.3 aspect, at 3x, four bytes a pixel.
        #expect(ceiling == Self.geometryCeiling)

        // Refused, not truncated — half an image is not a better answer than
        // the placeholder.
        #expect(!group.artwork.stage(Data(repeating: 0x01, count: ceiling + 1), for: identity))
        #expect(group.artwork.artwork(for: identity) == nil)
        #expect(!group.artwork.stage(Data(), for: identity))

        #expect(group.artwork.stage(Data(repeating: 0x01, count: ceiling), for: identity))
        #expect(group.artwork.artwork(for: identity)?.count == ceiling)
    }

    @Test("the staged slot holds one asset however many are staged")
    func stagingKeepsOneSlot() throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        for (index, book) in ["a", "b", "c"].enumerated() {
            #expect(group.artwork.stage(
                Data(repeating: UInt8(index), count: 512),
                for: try Self.identity(book)
            ))
        }
        let directory = group.url(Self.artworkDirectory)
        let contents = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        #expect(contents.count == 1)
        #expect(group.artwork.artwork(for: try Self.identity("a")) == nil)
        #expect(group.artwork.artwork(for: try Self.identity("c"))?.count == 512)
    }

    @Test("reclaim releases the directory, and says so only after a re-read")
    func reclaimReleases() throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        try stageArtwork(group, for: try Self.identity("deep-work"))
        #expect(group.artwork.reclaim())
        #expect(!FileManager.default.fileExists(
            atPath: group.url(Self.artworkDirectory).path(percentEncoded: false)
        ))
        // Reclaiming nothing is still reclaimed.
        #expect(group.artwork.reclaim())
    }

    @Test("a store that cannot address the App Group reports unerased, not empty")
    func unaddressableStoreIsNotEmpty() throws {
        let store = WidgetArtworkStore(containerRoot: nil)
        let identity = try Self.identity("deep-work")
        #expect(store.artwork(for: identity) == nil)
        // Unanswerable is never cleared — the same rule ``AppGroupAccountPurge``
        // applies to a container it cannot resolve.
        #expect(!store.reclaim())
        #expect(!store.retain(identity))
        #expect(!store.stage(Self.cover, for: identity))
    }

    @Test("an identity that cannot be framed is refused rather than mangled")
    func unframeableIdentityIsRefused() {
        #expect(WidgetArtworkIdentity(bookId: "", fingerprint: "v1") == nil)
        #expect(WidgetArtworkIdentity(bookId: "book", fingerprint: "") == nil)
        #expect(WidgetArtworkIdentity(bookId: "book\u{1F}other", fingerprint: "v1") == nil)
        #expect(WidgetArtworkIdentity(bookId: "book", fingerprint: "v1\u{1E}") == nil)
    }

    @Test("a corrupt or unframed slot reads as no artwork, not as a crash")
    func corruptSlotIsNoArtwork() throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }

        let directory = group.url(Self.artworkDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: WidgetArtworkStore.fileName)

        // No header at all, a header with no payload, and a header that does
        // not split into two.
        for raw in [
            Data(repeating: 0xFF, count: 64),
            Data("deep-work\u{1F}cover-v1\u{1E}".utf8),
            Data("deep-work\u{1E}bytes".utf8),
        ] {
            try raw.write(to: file)
            #expect(group.artwork.artwork(for: try Self.identity("deep-work")) == nil)
        }
    }

    // MARK: - The two spellings of the layout

    @Test("the widget and the store spell the staged slot the same way")
    func widgetMirrorsTheStoreLayout() throws {
        let widget = try AppGroupSurfaceGuardTests.source(
            at: "ChapterflowWidgets/WidgetDataReader.swift"
        )
        #expect(WidgetArtworkStore.directoryName == Self.artworkDirectory)
        #expect(AppGroupContainerPaths.widgetArtworkDirectory == Self.artworkDirectory)

        // The widget target links no local package, so every one of these is
        // written out a second time. A rename on one side and not the other
        // leaves the widget reading a directory the purge does not remove.
        #expect(widget.contains("\"\(WidgetArtworkStore.directoryName)\""))
        #expect(widget.contains("\"\(WidgetArtworkStore.fileName)\""))
        #expect(widget.contains("\"\(SharedStateKeys.continueIdentityStamp)\""))
        #expect(widget.contains("\"\(SharedStateKeys.continueBookArtworkFingerprint)\""))
        #expect(widget.contains("static let byteCapacity: Int = {"))

        // The digest is recomputed on both sides of the App Group, so the
        // canonical field ORDER is contract: the same seven values, in the same
        // places. Swapping two of them would still hash, and would reject every
        // card the app writes — silently, as an empty widget.
        let widgetOrder = [
            "bookId,",
            "title ?? \"\",",
            "emoji ?? \"\",",
            "color ?? \"\",",
            "fingerprint ?? \"\",",
            "chapter.map(String.init) ?? \"\",",
            "progress.map { String(format: \"%.6f\", $0) } ?? \"\",",
        ]
        let storeOrder = [
            "bookId,",
            "continueBookTitle ?? \"\",",
            "continueBookCoverEmoji ?? \"\",",
            "continueBookCoverColor ?? \"\",",
            "continueBookArtworkFingerprint ?? \"\",",
            "continueChapterNumber.map(String.init) ?? \"\",",
            "continueProgress.map { String(format: \"%.6f\", $0) } ?? \"\",",
        ]
        let store = try AppGroupSurfaceGuardTests.source(
            at: "Packages/Persistence/Sources/Persistence/SharedAppStateSnapshot.swift"
        )
        // The seven lines have to appear together, in this order, on both
        // sides. Only the indentation is ignored: which type the expression
        // sits inside is not the contract, and pinning leading spaces made this
        // guard fail for a refactor that changed nothing about the field order.
        #expect(Self.containsOrderedBlock(widget, widgetOrder))
        #expect(Self.containsOrderedBlock(store, storeOrder))
        // …joined by the same separator, and hashed the same way.
        #expect(widget.contains("joined(separator: String(identitySeparator))"))
        #expect(store.contains("joined(separator: \"\\u{1F}\")"))
        #expect(WidgetArtworkStore.identitySeparator == "\u{1F}")
        for source in [widget, store] {
            #expect(source.contains("SHA256.hash(data: Data(canonical.utf8))"))
            #expect(source.contains("String(format: \"%02x\", $0)"))
        }
        #expect(widget.contains("let width: Double = (56.0 * 3.0).rounded(.up)"))
        #expect(widget.contains("let height: Double = (56.0 * 1.3 * 3.0).rounded(.up)"))
        #expect(widget.contains("return Int(width * height * 4.0)"))
        #expect(WidgetArtworkStore.byteCapacity == Self.geometryCeiling)
    }

    /// Replaces `quarantineIsNotLifted` (CL-043: `load()` answered `.ownerlessQuarantined` for everyone).
    /// `load()` reaches the card through the owner rule, before the reads and after; every answer is the
    /// quarantine or the card it read (WP-ID-01B).
    @Test("the widget loads the owned card, and the quarantine is its only fallback")
    func loadReachesTheOwnedReadPath() throws {
        let widget = try AppGroupSurfaceGuardTests.source(at: "ChapterflowWidgets/WidgetDataReader.swift")
        func body(_ signature: String) -> String {
            widget.components(separatedBy: signature).dropFirst().first?.components(separatedBy: "\n    }").first ?? ""
        }
        let load = body("static func load() -> WidgetSnapshot {"), card = body("static func readStagedCard(")
        #expect(load.contains("readStagedCard()") && !load.contains(".ownerlessQuarantined"))
        #expect(card.components(separatedBy: "WidgetSnapshotOwnership.verdict(in: defaults)").count == 3)
        #expect(card.contains("case .owned(let owner) = WidgetSnapshotOwnership.verdict(in: defaults)"))
        #expect(card.contains("== .owned(account: owner)"))
        let answers = card.components(separatedBy: "return ").dropFirst().map { $0.prefix { !$0.isNewline }.trimmingCharacters(in: .whitespaces) }
        #expect(answers.count >= 2 && Set(answers).isSubset(of: [".ownerlessQuarantined }", ".ownerlessQuarantined", "snapshot"]))
    }

    // MARK: - What ships
    //
    // `stagingIsDeferredAndDisclosed` moved to `WidgetCoverProducerWiringTests`
    // (WP-COVER-03); who may NAME a staged asset stayed, below.

    // MARK: - Only the writer names an asset

    @Test("nothing outside Persistence can name the asset a card claims")
    func onlyTheWriterNamesTheStagedAsset() throws {
        // 1. The identity is still minted only inside Persistence. A producer
        //    that could name one could stage bytes under a book of its own
        //    choosing; it hands over `StagedWidgetCover` instead.
        let identityUsers = try AppGroupSurfaceGuardTests.filesContaining(["WidgetArtworkIdentity"])
        #expect(
            identityUsers == Set([Self.storeSource, Self.snapshotSource, Self.writerSource]),
            """
            WidgetArtworkIdentity is named by an unexpected production source: \
            \(identityUsers.sorted()). Only Persistence mints identities.
            """
        )

        // 2. No publisher hands the writer an asset name; the fingerprint is
        //    the writer's to fill in FROM what it staged.
        let publishers = try AppGroupSurfaceGuardTests.filesContaining(["SharedStateWriter.shared"])
        // A scan matching nothing is not a pass.
        #expect(publishers.count >= 4)
        #expect(publishers.contains(
            "Packages/EngagementFeature/Sources/EngagementFeature/Repository/EngagementRepository.swift"
        ))
        for path in publishers.subtracting([Self.writerSource]).sorted() {
            let text = try AppGroupSurfaceGuardTests.source(at: path)
            #expect(
                !text.contains("continueBookArtworkFingerprint:"),
                "\(path) publishes an artwork fingerprint of its own; only the writer may"
            )
        }

        // 3. The staging half is STILL not API: the producer needed only the
        //    pixel bounds and the contract widened.
        let storeText = try AppGroupSurfaceGuardTests.source(at: Self.storeSource)
        for declaration in [
            "public struct WidgetArtworkIdentity",
            "public func stage(",
            "public func artwork(",
            "public func retain(",
            "public func reclaim(",
        ] {
            #expect(!storeText.contains(declaration), "\(declaration) is public")
        }
        // Named, so the guard cannot be satisfied by renaming them away.
        #expect(storeText.contains("struct WidgetArtworkIdentity"))
        #expect(storeText.contains("func stage(_ data: Data, for identity: WidgetArtworkIdentity)"))
        #expect(storeText.contains("func artwork(for identity: WidgetArtworkIdentity)"))
        #expect(try AppGroupSurfaceGuardTests.source(at: Self.snapshotSource)
            .contains("var continueArtworkIdentity: WidgetArtworkIdentity?"))
        // What DOES ship as API: the slot, the production handle, the
        // geometry, and the contract a producer implements.
        #expect(storeText.contains("public struct WidgetArtworkStore"))
        #expect(storeText.contains("public static func production()"))
        #expect(storeText.contains("public static let coverPixelWidth"))
        #expect(storeText.contains("public protocol WidgetCoverProducing"))
    }

    // MARK: - No network in a timeline

    @Test("no widget source can reach the network")
    func widgetTimelinesCannotFetch() throws {
        let root = try AppGroupSurfaceGuardTests.repositoryRoot()
            .appending(path: "ChapterflowWidgets", directoryHint: .isDirectory)
        let manager = FileManager.default
        let walker = try #require(manager.enumerator(at: root, includingPropertiesForKeys: nil))

        // A timeline runs on the system's schedule, in a process with seconds
        // to live and no way to tell the user it is waiting. D2-WIDGET-ARTWORK
        // settles it: the widget renders what the app staged, or the designed
        // placeholder. There is no third answer worth a network call.
        let forbidden = [
            "URLSession", "URLRequest", "dataTask", "downloadTask",
            "NWConnection", "CFURLRequest", "URLProtocol", "AsyncBytes",
        ]
        var scanned = 0
        var offenders: [String] = []
        for case let url as URL in walker where url.pathExtension == "swift" {
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            scanned += 1
            for symbol in forbidden where text.contains(symbol) {
                offenders.append("\(url.lastPathComponent): \(symbol)")
            }
        }
        // A filter matching nothing is not a pass.
        #expect(scanned >= 10)
        #expect(offenders.isEmpty, "widget sources reach the network: \(offenders)")
    }
}
