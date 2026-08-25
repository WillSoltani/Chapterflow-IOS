import Foundation
import Testing
@testable import Persistence

// MARK: - Stub producer

/// A ``WidgetCoverProducing`` that answers exactly what a test told it to, and
/// records what it was asked.
///
/// It is the stand-in for `LibraryFeature`'s real producer, whose own suite
/// proves it never fetches and never exceeds the budget. What these tests need
/// from it is only the SHAPE of the answer — a cover, no cover, an oversized
/// cover, or no answer at all — because the writer's job is to behave honestly
/// for each of them.
actor StubCoverProducer: WidgetCoverProducing {
    enum Answer: Sendable {
        /// Bytes the app already had cached.
        case cover(StagedWidgetCover)
        /// Nothing cached for this book.
        case nothing
        /// Never answers. Models a producer wedged behind slow local I/O.
        case never
    }

    struct Request: Sendable, Equatable {
        let bookId: String
        let byteBudget: Int
    }

    private let answer: Answer
    /// Run while the writer is suspended waiting for this producer — the one
    /// window in which another call can reach the writer mid-flush.
    private let onRequest: (@Sendable () async -> Void)?
    private(set) var requests: [Request] = []

    init(_ answer: Answer, onRequest: (@Sendable () async -> Void)? = nil) {
        self.answer = answer
        self.onRequest = onRequest
    }

    func stagedCover(for bookId: String, byteBudget: Int) async -> StagedWidgetCover? {
        requests.append(Request(bookId: bookId, byteBudget: byteBudget))
        await onRequest?()
        switch answer {
        case .cover(let cover):
            return cover
        case .nothing:
            return nil
        case .never:
            // Sleeps far past the writer's deadline. Cancellation ends it, so a
            // test never leaves it running.
            try? await Task.sleep(for: .seconds(600))
            return nil
        }
    }
}

// MARK: - WidgetCoverStagingTests

/// WP-COVER-03 — the artwork producer, at the publish seam.
///
/// WP-COVER-02 shipped a slot with a read, a prune and an erasure, and nothing
/// that filled it: every widget drew the generated emoji cover. These tests are
/// the other half — that a publish stages the cover the app already had, that
/// the card names it in the same write the stamp covers, and that every miss
/// stages nothing and claims nothing rather than pointing the widget at bytes
/// it will not find.
@Suite("Widget cover staging")
@MainActor
struct WidgetCoverStagingTests {

    /// Small enough to fit the slot with room to spare, and distinctive enough
    /// that a read-back returning something else is obvious.
    private static let coverBytes = Data((0..<4_096).map { UInt8($0 % 251) })
    private static let cover = StagedWidgetCover(
        fingerprint: "sha-deadbeef",
        data: WidgetCoverStagingTests.coverBytes
    )

    private static func card(
        bookId: String = "deep-work",
        title: String = "Deep Work",
        fingerprint: String? = nil
    ) -> SharedAppStateSnapshot {
        SharedAppStateSnapshot(
            continueBookId: bookId,
            continueBookTitle: title,
            continueBookCoverEmoji: "🧠",
            continueBookCoverColor: "#3A86FF",
            continueBookArtworkFingerprint: fingerprint,
            continueChapterNumber: 7,
            continueProgress: 0.42,
            lastUpdated: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private static func identity(_ bookId: String, _ fingerprint: String) throws
        -> WidgetArtworkIdentity {
        try #require(WidgetArtworkIdentity(bookId: bookId, fingerprint: fingerprint))
    }

    // MARK: - The producer is reached, and what it produces is staged

    @Test("a publish stages the cover the app already had, and the card names it")
    func publishStagesTheCachedCover() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let producer = StubCoverProducer(.cover(Self.cover))
        await group.writer.configure(coverProducer: producer)

        await group.writer.publishImmediately(Self.card())

        // 1. It asked for the book being published, against the slot's ceiling.
        #expect(await producer.requests == [
            StubCoverProducer.Request(
                bookId: "deep-work",
                byteBudget: WidgetArtworkStore.byteCapacity
            ),
        ])

        // 2. The bytes are in the slot, readable back under the book they
        //    depict — not merely written somewhere.
        let identity = try Self.identity("deep-work", Self.cover.fingerprint)
        #expect(group.artwork.artwork(for: identity) == Self.coverBytes)

        // 3. And the card names that asset, in the same write the stamp covers,
        //    so a widget that reads the title reads the fingerprint with it.
        let read = group.reader.load()
        #expect(read.continueBookId == "deep-work")
        #expect(read.continueBookArtworkFingerprint == Self.cover.fingerprint)
        #expect(
            group.suite.string(forKey: SharedStateKeys.continueIdentityStamp)
                == read.continueIdentityStamp
        )
        // A stamp computed WITHOUT the fingerprint would be a different digest:
        // that is what makes the two halves one write rather than two.
        #expect(
            Self.card().continueIdentityStamp
                != group.suite.string(forKey: SharedStateKeys.continueIdentityStamp)
        )
    }

    // MARK: - Cached only: a miss stages nothing and claims nothing

    @Test("no cached cover stages nothing and publishes no fingerprint")
    func aBookWithNoCachedCoverStagesNothing() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let producer = StubCoverProducer(.nothing)
        await group.writer.configure(coverProducer: producer)

        await group.writer.publishImmediately(Self.card())

        #expect(await producer.requests.count == 1)
        // Nothing staged — and nothing claimed. The widget draws its generated
        // cover, which is the honest state (D2-WIDGET-ARTWORK).
        #expect(group.suite.object(forKey: SharedStateKeys.continueBookArtworkFingerprint) == nil)
        #expect(!group.exists("WidgetArtwork"))
        let read = group.reader.load()
        #expect(read.continueBookId == "deep-work")
        #expect(read.continueBookArtworkFingerprint == nil)
    }

    @Test("a cover too large for the slot stages nothing rather than a truncated image")
    func anOversizedCoverStagesNothing() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let oversized = StagedWidgetCover(
            fingerprint: "sha-toobig",
            data: Data(repeating: 0x5A, count: WidgetArtworkStore.byteCapacity + 1)
        )
        await group.writer.configure(coverProducer: StubCoverProducer(.cover(oversized)))

        await group.writer.publishImmediately(Self.card())

        #expect(group.suite.object(forKey: SharedStateKeys.continueBookArtworkFingerprint) == nil)
        #expect(group.artwork.artwork(for: try Self.identity("deep-work", "sha-toobig")) == nil)
    }

    @Test("a fingerprint that cannot survive the file's framing stages nothing")
    func anUnframeableFingerprintStagesNothing() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let framed = StagedWidgetCover(
            fingerprint: "sha\(WidgetArtworkStore.identitySeparator)v1",
            data: Self.coverBytes
        )
        await group.writer.configure(coverProducer: StubCoverProducer(.cover(framed)))

        await group.writer.publishImmediately(Self.card())

        #expect(group.suite.object(forKey: SharedStateKeys.continueBookArtworkFingerprint) == nil)
        #expect(!group.exists("WidgetArtwork"))
    }

    // MARK: - The writer publishes only what it staged

    @Test("a caller cannot make the card claim a cover the writer never staged")
    func aCallerSuppliedFingerprintIsNotPublished() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        // No producer attached at all, and a snapshot that claims an asset.
        await group.writer.publishImmediately(Self.card(fingerprint: "sha-invented"))

        #expect(group.suite.object(forKey: SharedStateKeys.continueBookArtworkFingerprint) == nil)
        let read = group.reader.load()
        // The card still publishes — the artwork is the only part that was
        // never true — and it publishes with no fingerprint.
        #expect(read.continueBookTitle == "Deep Work")
        #expect(read.continueBookArtworkFingerprint == nil)
    }

    @Test("with no slot attached a publish stages nothing even when a producer answers")
    func noSlotMeansNoClaim() async throws {
        let suiteName = "test.appgroup.no-slot-\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let writer = SharedStateWriter(
            suiteName: suiteName,
            debounceInterval: 0,
            artworkStore: nil,
            coverProducer: StubCoverProducer(.cover(Self.cover))
        )

        await writer.publishImmediately(Self.card())

        #expect(suite.object(forKey: SharedStateKeys.continueBookArtworkFingerprint) == nil)
    }

    // MARK: - No stale imagery across books

    @Test("the previous book's cover is gone once the reader moves on")
    func aStagedCoverDoesNotOutliveItsBook() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        await group.writer.configure(coverProducer: StubCoverProducer(.cover(Self.cover)))
        await group.writer.publishImmediately(Self.card())
        #expect(group.artwork.artwork(for: try Self.identity("deep-work", "sha-deadbeef"))
            == Self.coverBytes)

        // The next book has no cached cover. The old one must not survive as an
        // image the widget could read under the new title.
        await group.writer.configure(coverProducer: StubCoverProducer(.nothing))
        await group.writer.publishImmediately(Self.card(bookId: "atomic-habits", title: "Atomic Habits"))

        #expect(group.artwork.artwork(for: try Self.identity("deep-work", "sha-deadbeef")) == nil)
        #expect(!group.exists("WidgetArtwork"))
        #expect(group.suite.object(forKey: SharedStateKeys.continueBookArtworkFingerprint) == nil)
    }

    @Test("no continue book stages nothing and asks nothing")
    func noContinueBookAsksForNoCover() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let producer = StubCoverProducer(.cover(Self.cover))
        await group.writer.configure(coverProducer: producer)

        await group.writer.publishImmediately(SharedAppStateSnapshot(
            streakDays: 3,
            lastUpdated: Date(timeIntervalSince1970: 1_700_000_000)
        ))

        #expect(await producer.requests.isEmpty)
        #expect(group.suite.object(forKey: SharedStateKeys.continueBookArtworkFingerprint) == nil)
    }

    // MARK: - Artwork never holds up the publish

    /// The bound is the writer's own deadline; the trait is the backstop that
    /// FAILS rather than hanging if that deadline ever stops being enforced.
    @Test(
        "a producer that never answers does not hold up the card",
        .timeLimit(.minutes(1))
    )
    func aWedgedProducerStillPublishesTheCard() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        await group.writer.configure(coverProducer: StubCoverProducer(.never))

        let started = ContinuousClock.now
        await group.writer.publishImmediately(Self.card())
        let elapsed = ContinuousClock.now - started

        // The values the widget is actually about are published…
        let read = group.reader.load()
        #expect(read.continueBookTitle == "Deep Work")
        // …with no cover claimed, because none was staged…
        #expect(read.continueBookArtworkFingerprint == nil)
        #expect(!group.exists("WidgetArtwork"))
        // …and the wait was the declared deadline, not the producer's 600 s.
        #expect(elapsed < SharedStateWriter.artworkDeadline + .seconds(20))
    }

    // MARK: - Reentrancy: producing a cover is the one place the writer waits

    @Test("an erasure that lands while a cover is being produced is not undone")
    func anErasureDuringStagingIsNotUndone() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let writer = group.writer
        // Deletion confirmed, and the purge sweeps, exactly while this publish
        // is off producing a cover. Before WP-COVER-03 a flush had no window
        // for that to happen in; now it does, so the seal is checked on the
        // other side of it.
        let producer = StubCoverProducer(.cover(Self.cover)) {
            _ = await writer.eraseSharedState()
        }
        await writer.configure(coverProducer: producer)

        await writer.publishImmediately(Self.card())

        #expect(group.suite.object(forKey: SharedStateKeys.continueBookId) == nil)
        #expect(group.suite.object(forKey: SharedStateKeys.continueBookArtworkFingerprint) == nil)
        #expect(
            !group.exists("WidgetArtwork"),
            "a cover staged during the purge outlived the account it belonged to"
        )
    }

    @Test("concurrent publishes leave one coherent card, with the cover it names")
    func concurrentPublishesLeaveACoherentCard() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let writer = group.writer
        await writer.configure(coverProducer: StubCoverProducer(.cover(Self.cover)))

        // Four publishes racing into one writer. Any interleaving that let an
        // older flush write after a newer one would leave the group holding a
        // card the app has already superseded, or a fingerprint whose file was
        // reclaimed by the flush that came after it.
        await withTaskGroup(of: Void.self) { group in
            for (index, bookId) in ["deep-work", "atomic-habits", "deep-work", "atomic-habits"]
                .enumerated() {
                group.addTask {
                    await writer.publishImmediately(
                        Self.card(bookId: bookId, title: "Book \(index)")
                    )
                }
            }
        }

        // The reader drops a card whose stamp disagrees with its fields, so a
        // surviving card is a coherent one — and there must BE one.
        let read = group.reader.load()
        let bookId = try #require(read.continueBookId)
        let fingerprint = try #require(read.continueBookArtworkFingerprint)
        #expect(fingerprint == Self.cover.fingerprint)
        #expect(
            group.artwork.artwork(for: try Self.identity(bookId, fingerprint)) == Self.coverBytes,
            "the published card names a cover the slot does not hold"
        )
    }

    // MARK: - Account erasure still empties the slot the producer filled

    @Test("a staged cover does not survive the account it was staged for")
    func stagedCoverDoesNotSurviveErasure() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        await group.writer.configure(coverProducer: StubCoverProducer(.cover(Self.cover)))
        await group.writer.publishImmediately(Self.card())
        #expect(group.exists("WidgetArtwork"))

        let outcome = await group.purge.purge()

        #expect(outcome.isComplete)
        #expect(!group.exists("WidgetArtwork"))
        #expect(group.artwork.artwork(for: try Self.identity("deep-work", "sha-deadbeef")) == nil)

        // And the seal holds: a publish that lands after the purge cannot put
        // the deleted account's cover back.
        await group.writer.publishImmediately(Self.card())
        #expect(!group.exists("WidgetArtwork"))
    }
}

// MARK: - The producer is wired into the shipping app

/// Source-level guards on the seam `WidgetCoverStagingTests` exercises.
///
/// Behaviour tests prove the writer stages correctly when something asks it to.
/// Only the call path proves anything asks it to in the shipping app — the
/// difference WP-COVER-02 existed to disclose, when this same guard pinned that
/// NOTHING did (AGENTS §3).
@Suite("Widget cover producer wiring")
struct WidgetCoverProducerWiringTests {

    // WP-COVER-02 shipped the READ, the PRUNE and the ERASURE of staged artwork
    // and nothing that filled the slot, so every user saw the generated cover;
    // its `stagingIsDeferredAndDisclosed` was the disclosure that the producer
    // was missing. WP-COVER-03 supplied one, so these pin the opposite property
    // — that the producer EXISTS, is reached from the one production publish
    // path, cannot fetch, and left no file still claiming the slot is empty.
    // `WidgetCoverStagingTests` proves the writer behaves; only the call path
    // proves any of it runs in the shipping app (AGENTS §3).

    private static let store = "Packages/Persistence/Sources/Persistence/WidgetArtworkStore.swift"
    private static let snapshot =
        "Packages/Persistence/Sources/Persistence/SharedAppStateSnapshot.swift"
    private static let writer = "Packages/Persistence/Sources/Persistence/SharedStateWriter.swift"
    private static let producer =
        "Packages/LibraryFeature/Sources/LibraryFeature/Artwork/WidgetCoverProducer.swift"
    private static let composition =
        "Packages/AppFeature/Sources/AppFeature/SessionFeatureModels.swift"

    // MARK: - The seam is live

    @Test("the publish path stages, through a producer the composition root attaches")
    func theProducerIsReachedFromThePublishSeam() throws {
        // 1. The writer really stages, in the publish path, and fills in the
        //    fingerprint itself rather than trusting the snapshot it was given.
        let writerText = try AppGroupSurfaceGuardTests.source(at: Self.writer)
        let flush = try #require(
            writerText.components(separatedBy: "private func performFlush() async {")
                .dropFirst().first?.components(separatedBy: "\n    }").first
        )
        #expect(flush.contains("snapshot.continueBookArtworkFingerprint = await stageContinueCover("))
        #expect(flush.contains("artworkStore?.retain(snapshot.continueArtworkIdentity)"))
        #expect(flush.contains("writeToUserDefaults(snapshot)"))
        #expect(writerText.contains("guard artworkStore.stage(cover.data, for: identity) else"))
        // Producing a cover is an await, so flushes are chained rather than
        // left to reenter this actor and resume in the other order.
        #expect(writerText.contains("flushChain = task"))
        #expect(flush.contains("guard !isSealed else {"))
        #expect(writerText.contains("public func configure(coverProducer: (any WidgetCoverProducing)?)"))

        // 2. A production conformer exists, and it is not this suite's.
        let producers = try AppGroupSurfaceGuardTests.filesContaining([": WidgetCoverProducing"])
        #expect(
            producers.contains(Self.producer),
            "no production WidgetCoverProducing conformer: \(producers.sorted())"
        )

        // 3. And the composition root attaches it, so the seam is live rather
        //    than merely available — before the seal a previous account's
        //    deletion left is lifted, and in the same task, so this session's
        //    first card cannot be published with no producer attached.
        let compositionText = try AppGroupSurfaceGuardTests.source(at: Self.composition)
        #expect(compositionText.contains("WidgetCoverProducer.production(catalog: catalog)"))
        let attached = try #require(compositionText.range(of: "coverProducer:"))
        let unsealed = try #require(compositionText.range(of: "resumePublishing()"))
        #expect(attached.upperBound < unsealed.lowerBound)

        // 4. The producer reuses cached assets and never fetches — the clause
        //    of D2-WIDGET-ARTWORK a widget publish could most easily break,
        //    because it runs on a schedule nobody is watching.
        let producerText = try AppGroupSurfaceGuardTests.source(at: Self.producer)
        for symbol in ["URLSession", "URLRequest", "dataTask", "downloadTask", "NWConnection"] {
            #expect(!producerText.contains(symbol), "the widget cover producer reaches \(symbol)")
        }
    }

    // MARK: - Only the writer names an asset

    @Test("nothing outside Persistence can name the asset a card claims")
    func onlyTheWriterNamesTheStagedAsset() throws {
        // 1. The identity is still minted only inside Persistence, and now by
        //    the writer as well as the two files that model it. A producer that
        //    could name an identity could stage bytes under a book of its own
        //    choosing; it hands over `StagedWidgetCover` instead.
        let identityUsers = try AppGroupSurfaceGuardTests.filesContaining(["WidgetArtworkIdentity"])
        #expect(
            identityUsers == Set([Self.store, Self.snapshot, Self.writer]),
            """
            WidgetArtworkIdentity is named by an unexpected production source: \
            \(identityUsers.sorted()). Only Persistence mints identities.
            """
        )

        // 2. No publisher hands the writer an asset name. The fingerprint is
        //    the writer's to fill in FROM what it staged, which is what stops a
        //    card claiming a cover the slot does not hold.
        let publishers = try AppGroupSurfaceGuardTests.filesContaining(["SharedStateWriter.shared"])
        // A scan matching nothing is not a pass.
        #expect(publishers.count >= 4)
        #expect(publishers.contains(
            "Packages/EngagementFeature/Sources/EngagementFeature/Repository/EngagementRepository.swift"
        ))
        for path in publishers.subtracting([Self.writer]).sorted() {
            let text = try AppGroupSurfaceGuardTests.source(at: path)
            #expect(
                !text.contains("continueBookArtworkFingerprint:"),
                "\(path) publishes an artwork fingerprint of its own; only the writer may"
            )
        }

        // 3. The staging half is STILL not API. The producer needed none of it
        //    widened — only the pixel bounds and the contract — so publishing
        //    any of these would state a capability nothing outside Persistence
        //    has a use for.
        let storeText = try AppGroupSurfaceGuardTests.source(at: Self.store)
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
        #expect(try AppGroupSurfaceGuardTests.source(at: Self.snapshot)
            .contains("var continueArtworkIdentity: WidgetArtworkIdentity?"))
        // What DOES ship as API: the slot, the production handle, the geometry
        // a producer cannot work without, and the contract it implements.
        #expect(storeText.contains("public struct WidgetArtworkStore"))
        #expect(storeText.contains("public static func production()"))
        #expect(storeText.contains("public static let coverPixelWidth"))
        #expect(storeText.contains("public protocol WidgetCoverProducing"))
    }

    // MARK: - No file left telling the old story

    @Test("no source still tells a reader the slot is permanently empty")
    func noSourceStillClaimsTheSlotIsEmpty() throws {
        // Every one of these files told a reader the slot was permanently
        // empty. A producer that landed without correcting them would leave the
        // code lying about itself in six places.
        for path in [
            Self.store,
            Self.snapshot,
            Self.writer,
            Self.producer,
            "ChapterflowWidgets/WidgetDataReader.swift",
            "ChapterflowWidgets/ContinueReadingWidget.swift",
        ] {
            let text = try AppGroupSurfaceGuardTests.source(at: path)
            #expect(text.contains("WP-COVER-03"), "\(path) does not name the producer's package")
            for stale in [
                "nothing stages a cover",
                "Always `nil` in shipping builds",
                "Never set in shipping builds",
                "NOTHING STAGES ARTWORK TODAY",
                "deferred to WP-COVER-03",
            ] {
                #expect(!text.contains(stale), "\(path) still claims the slot is empty: \(stale)")
            }
        }
    }
}
