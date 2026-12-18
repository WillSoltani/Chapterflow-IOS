import Foundation
import Testing
@testable import Persistence

// MARK: - Stub producer

/// A ``WidgetCoverProducing`` that answers what a test told it to, and records
/// what it was asked. Stand-in for `LibraryFeature`'s real producer, whose own
/// suite proves it never fetches: what the writer needs pinning is only the
/// SHAPE of the answer, because its job is to be honest about each shape.
actor StubCoverProducer: WidgetCoverProducing {
    enum Answer: Sendable {
        /// Bytes the app already had cached.
        case cover(StagedWidgetCover)
        /// Nothing cached for this book.
        case nothing
        /// Never answers, and cannot be cancelled out of — the shape of a
        /// SwiftData fetch or an ImageIO decode. A `Task.sleep` wedge unwinds
        /// on cancellation and would pin only that the writer can CANCEL, not
        /// that it can stop WAITING. ``release()`` frees it afterwards.
        case wedged
    }

    struct Request: Sendable, Equatable {
        let bookId: String
        let byteBudget: Int
    }

    private let answer: Answer
    /// Runs while the writer is suspended waiting for this producer — the one
    /// window in which another call can reach the writer mid-flush.
    private let onRequest: (@Sendable () async -> Void)?
    private(set) var requests: [Request] = []
    private var wedged: [CheckedContinuation<Void, Never>] = []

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
        case .wedged:
            // A continuation nothing resumes: neither cancellation nor time
            // unwinds it.
            await withCheckedContinuation { wedged.append($0) }
            return nil
        }
    }

    /// Frees every wedged call, so a finished test leaves nothing suspended.
    func release() {
        for waiter in wedged { waiter.resume() }
        wedged.removeAll()
    }
}

/// Counts how many calls are inside the producer at once. Producing a cover is
/// the one place a flush suspends, so a peak above one is a second flush
/// reentering the writer through that window.
actor CoverOverlap {
    private var inFlight = 0
    private(set) var peak = 0

    func enter() {
        inFlight += 1
        peak = max(peak, inFlight)
    }
    func leave() { inFlight -= 1 }
}

// MARK: - WidgetCoverStagingTests

/// WP-COVER-03 — the artwork producer, at the publish seam.
///
/// WP-COVER-02 shipped a slot nothing filled. These tests are the other half:
/// that a publish stages the cover the app already had, that the card names it
/// in the same write the stamp covers, and that every miss stages nothing and
/// claims nothing rather than pointing the widget at bytes it will not find.
@Suite("Widget cover staging")
@MainActor
struct WidgetCoverStagingTests {

    /// Fits the slot with room to spare, and is distinctive enough that a
    /// read-back returning something else is obvious.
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
        let asked = StubCoverProducer.Request(
            bookId: "deep-work", byteBudget: WidgetArtworkStore.byteCapacity
        )
        #expect(await producer.requests == [asked])

        // 2. The bytes are readable back under the book they depict.
        let identity = try Self.identity("deep-work", Self.cover.fingerprint)
        #expect(group.artwork.artwork(for: identity) == Self.coverBytes)

        // 3. And the card names that asset in the same write the stamp covers.
        let read = group.reader.load()
        #expect(read.continueBookId == "deep-work")
        #expect(read.continueBookArtworkFingerprint == Self.cover.fingerprint)
        #expect(
            group.suite.string(forKey: SharedStateKeys.continueIdentityStamp)
                == read.continueIdentityStamp
        )
        // A stamp computed WITHOUT the fingerprint is a different digest —
        // which is what makes the two halves one write rather than two.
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
        // Nothing staged, nothing claimed: the generated cover is honest.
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
        // The card still publishes, with no fingerprint.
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

        // The next book has no cached cover; the old one must not survive as
        // an image readable under the new title.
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

    /// The producer here cannot be cancelled out of: the writer has to stop
    /// WAITING on its own rather than stop the producer.
    @Test(
        "a producer that cannot be cancelled out of still does not hold the card",
        .timeLimit(.minutes(1))
    )
    func aWedgedProducerStillPublishesTheCard() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let producer = StubCoverProducer(.wedged)
        let writer = group.writer
        let card = Self.card()
        await writer.configure(coverProducer: producer)

        // The publish is itself bounded, so a writer that awaits its producer
        // is REPORTED rather than endured: nil at 30 s, not a hung suite.
        let started = ContinuousClock.now
        let published = await firstAnswer(within: .seconds(30)) { () -> Bool? in
            await writer.publishImmediately(card)
            return true
        } ?? false
        let elapsed = ContinuousClock.now - started
        await producer.release()

        #expect(published, "artwork held the publish: the deadline bounded nothing")
        // The values the widget is actually about are published…
        let read = group.reader.load()
        #expect(read.continueBookTitle == "Deep Work")
        // …with no cover claimed, because none was staged…
        #expect(read.continueBookArtworkFingerprint == nil)
        #expect(!group.exists("WidgetArtwork"))
        // …and the declared deadline ended the wait, not the wedge.
        #expect(elapsed >= SharedStateWriter.artworkDeadline)
        #expect(elapsed < SharedStateWriter.artworkDeadline + .seconds(15))
    }

    // MARK: - Reentrancy: producing a cover is the one place the writer waits

    @Test("an erasure that lands while a cover is being produced is not undone")
    func anErasureDuringStagingIsNotUndone() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let writer = group.writer
        // The purge sweeps exactly while this publish is off producing a
        // cover — the window WP-COVER-03 opened — so the seal is re-checked on
        // the other side of it.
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
        let overlap = CoverOverlap()
        // Producing a cover is where a flush suspends, so this stub holds the
        // window open long enough for another flush to use it if it can.
        await writer.configure(coverProducer: StubCoverProducer(.cover(Self.cover)) {
            await overlap.enter()
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(20))
            await overlap.leave()
        })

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
        // And they were serialised rather than merely lucky: the flush chain is
        // what stops two of them being inside the writer at once.
        let peak = await overlap.peak
        #expect(peak == 1, "flushes reentered the writer: peak \(peak) concurrent")
    }

    // MARK: - A producer does not outlive the session that attached it

    @Test("the session that attached a producer takes it away when it ends")
    func aDetachedProducerIsNotAskedAgain() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let session = UUID()
        let producer = StubCoverProducer(.cover(Self.cover))
        await group.writer.configure(coverProducer: producer, owner: session)
        await group.writer.publishImmediately(Self.card())
        #expect(await producer.requests.count == 1)

        // Sign-out: the scope invalidates and hands the seam back. A publish
        // after this must not reach that account's repository.
        await group.writer.configure(coverProducer: nil, owner: session)
        await group.writer.publishImmediately(Self.card(bookId: "atomic-habits", title: "Atomic"))

        #expect(await producer.requests.count == 1, "a torn-down session's producer was asked again")
        #expect(group.suite.object(forKey: SharedStateKeys.continueBookArtworkFingerprint) == nil)
        #expect(!group.exists("WidgetArtwork"))
    }

    @Test("a session that ends late does not detach the session that replaced it")
    func aLateTeardownLeavesTheNextSessionsProducerAttached() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let outgoing = UUID()
        let incoming = UUID()
        let theirs = StubCoverProducer(.nothing)
        let ours = StubCoverProducer(.cover(Self.cover))
        await group.writer.configure(coverProducer: theirs, owner: outgoing)
        await group.writer.configure(coverProducer: ours, owner: incoming)

        // A tears down after B is already in. That detach is not A's to make.
        await group.writer.configure(coverProducer: nil, owner: outgoing)
        await group.writer.publishImmediately(Self.card())

        #expect(await ours.requests.count == 1, "the incoming session's producer was detached")
        #expect(await theirs.requests.isEmpty)
        let read = group.reader.load()
        #expect(read.continueBookArtworkFingerprint == Self.cover.fingerprint)
    }

    // MARK: - Account erasure still empties the slot the producer filled

    @Test("a staged cover does not survive the account it was staged for")
    func stagedCoverDoesNotSurviveErasure() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        await group.writer.configure(coverProducer: StubCoverProducer(.cover(Self.cover)))
        await group.writer.publishImmediately(Self.card())
        #expect(group.exists("WidgetArtwork"))

        let outcome = await group.purge.purge(accountFingerprint: erasedAccountFingerprint)

        #expect(outcome.isComplete)
        #expect(!group.exists("WidgetArtwork"))
        #expect(group.artwork.artwork(for: try Self.identity("deep-work", "sha-deadbeef")) == nil)

        // And the seal holds after the purge.
        await group.writer.publishImmediately(Self.card())
        #expect(!group.exists("WidgetArtwork"))
    }
}

// MARK: - The producer is wired into the shipping app

/// Source-level guards on the seam `WidgetCoverStagingTests` exercises.
///
/// Behaviour proves the writer stages correctly when something asks it to; only
/// the call path proves anything asks it to in the shipping app (AGENTS §3).
/// WP-COVER-02's `stagingIsDeferredAndDisclosed` disclosed that no producer
/// existed; these pin the opposite — that it EXISTS, is reached from the one
/// production publish path, is attached and taken away by the session that owns
/// it, cannot fetch, and left no file still claiming the slot is empty.
@Suite("Widget cover producer wiring")
struct WidgetCoverProducerWiringTests {

    private static let store = "Packages/Persistence/Sources/Persistence/WidgetArtworkStore.swift"
    private static let snapshot =
        "Packages/Persistence/Sources/Persistence/SharedAppStateSnapshot.swift"
    private static let writer = "Packages/Persistence/Sources/Persistence/SharedStateWriter.swift"
    private static let producer =
        "Packages/LibraryFeature/Sources/LibraryFeature/Artwork/WidgetCoverProducer.swift"
    private static let scope = "Packages/AppFeature/Sources/AppFeature/SessionScope.swift"
    private static let coordinator =
        "Packages/AppFeature/Sources/AppFeature/SessionCoordinator.swift"
    private static let models =
        "Packages/AppFeature/Sources/AppFeature/SessionFeatureModels.swift"

    /// The bodies of every `func <name>() async {` in `text`, so a pin can name
    /// the method a line has to be IN even when several share that name.
    private static func bodies(of name: String, in text: String) -> [String] {
        text.components(separatedBy: "func \(name)() async {")
            .dropFirst().compactMap { $0.components(separatedBy: "\n    }").first }
    }

    // MARK: - The seam is live

    @Test("the publish path stages, through a producer the composition root attaches")
    func theProducerIsReachedFromThePublishSeam() throws {
        // 1. The writer stages in the publish path, and fills the fingerprint
        //    in itself rather than trusting the snapshot it was given.
        let writerText = try AppGroupSurfaceGuardTests.source(at: Self.writer)
        let flush = try #require(
            writerText.components(separatedBy: "private func performFlush() async {")
                .dropFirst().first?.components(separatedBy: "\n    }").first
        )
        #expect(flush.contains("snapshot.continueBookArtworkFingerprint = await stageContinueCover("))
        #expect(flush.contains("artworkStore?.retain(snapshot.continueArtworkIdentity)"))
        #expect(flush.contains("writeToUserDefaults(snapshot)"))
        #expect(writerText.contains("guard artworkStore.stage(cover.data, for: identity) else"))
        // Producing a cover is an await, so flushes are chained.
        #expect(writerText.contains("flushChain = task"))
        #expect(flush.contains("guard !isSealed else {"))
        #expect(writerText.contains(
            "public func configure(coverProducer: (any WidgetCoverProducing)?, owner: UUID? = nil)"
        ))
        // The deadline abandons an overrunning producer rather than awaiting it.
        #expect(writerText.contains("return await firstAnswer(within: Self.artworkDeadline)"))

        // 2. A production conformer exists, and it is not this suite's.
        let producers = try AppGroupSurfaceGuardTests.filesContaining([": WidgetCoverProducing"])
        #expect(
            producers.contains(Self.producer),
            "no production WidgetCoverProducing conformer: \(producers.sorted())"
        )

        // 3. And the session graph attaches it inside `activate()`, which the
        //    coordinator awaits BEFORE installing the models that lift the seal
        //    a previous account's deletion left — so this session's first card
        //    cannot be published with no producer attached.
        let scopeText = try AppGroupSurfaceGuardTests.source(at: Self.scope)
        let activations = Self.bodies(of: "activate", in: scopeText)
        #expect(!activations.isEmpty)
        #expect(
            activations.contains { $0.contains("WidgetCoverProducer.production(catalog:") },
            "no session activation attaches a cover producer"
        )
        let coordinator = try AppGroupSurfaceGuardTests.source(at: Self.coordinator)
        let activated = try #require(coordinator.range(of: "await scope.activate()"))
        let installed = try #require(
            coordinator.range(of: "installSessionFeatureModels(for: scope)")
        )
        #expect(activated.upperBound < installed.lowerBound)
        #expect(try AppGroupSurfaceGuardTests.source(at: Self.models)
            .contains("SharedStateWriter.shared.resumePublishing()"))

        // 4. The producer never fetches — the D2-WIDGET-ARTWORK clause a
        //    widget publish could most easily break, running unwatched.
        let producerText = try AppGroupSurfaceGuardTests.source(at: Self.producer)
        for symbol in ["URLSession", "URLRequest", "dataTask", "downloadTask", "NWConnection"] {
            #expect(!producerText.contains(symbol), "the widget cover producer reaches \(symbol)")
        }
    }

    // MARK: - The producer does not outlive its session

    /// The staging suite proves the writer honours a detach; this proves the
    /// shipping app performs one. Without it the process-wide writer keeps a
    /// signed-out account's repository — and its container and client — for the
    /// life of the process.
    @Test("the session that attached the producer takes it away when it ends")
    func theProducerIsDetachedWhenTheSessionEnds() throws {
        let scopeText = try AppGroupSurfaceGuardTests.source(at: Self.scope)
        let invalidations = Self.bodies(of: "invalidate", in: scopeText)
        #expect(!invalidations.isEmpty)
        #expect(
            invalidations.contains { $0.contains("configure(coverProducer: nil, owner:") },
            "no session teardown detaches the cover producer"
        )
        // Owner-keyed, so an outgoing session cannot detach its replacement's.
        #expect(scopeText.contains("owner: context.instanceID"))
        // And the path from sign-out reaches that teardown.
        #expect(scopeText.contains("invalidate: { [graph] in await graph.invalidate() }"))
        let coordinatorText = try AppGroupSurfaceGuardTests.source(at: Self.coordinator)
        let teardown = try #require(
            coordinatorText.components(separatedBy: "func tearDownForAuthoritativeSignedOut() async {")
                .dropFirst().first?.components(separatedBy: "\n    }").first
        )
        #expect(teardown.contains("await scope.invalidate()"))
    }

    // MARK: - No file left telling the old story

    @Test("no source still tells a reader the slot is permanently empty")
    func noSourceStillClaimsTheSlotIsEmpty() throws {
        // Each of these told a reader the slot was permanently empty. A
        // producer landing without correcting them would leave the code lying
        // about itself in six places.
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
