import CoreKit
import Foundation
import Fixtures
import Models
import Networking
import Persistence
import SwiftData
import Testing
@testable import LibraryFeature

@Suite("Downloads keep their failures and reclaim everything they wrote")
@MainActor
struct DownloadFailureAndReclaimTests {

    private static let bookId = DownloadHarness.bookId
    private static let accountA = DownloadHarness.accountA

    // MARK: - A failure that happens before any durable record exists

    @Test("a Wi-Fi-only refusal leaves a durable, readable failure")
    func wifiRefusalIsDurable() async throws {
        let harness = try await DownloadHarness.make(
            namespace: "account-v1-reclaim-wifi",
            wifiOnly: true,
            isOnWifi: { false }
        )

        let reported = await harness.runDownloadExpectingFailure()
        #expect(reported == DownloadError.wifiRequired.errorDescription)

        // The run failed before the manifest returned, so nothing had opened a
        // record yet. The reason must still survive the run that produced it.
        let availability = await harness.manager.downloadAvailability(
            bookId: Self.bookId, userId: Self.accountA
        )
        #expect(
            availability == .failed(
                message: DownloadError.wifiRequired.errorDescription ?? "",
                fraction: 0
            ),
            "a failure with nowhere durable to land is a failure the user is never told about"
        )
    }

    @Test("a manifest failure on a first attempt survives the state refresh")
    func manifestFailureIsDurable() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-reclaim-manifest")
        await harness.api.setStub(.failure(.offline), for: "/book/books/\(Self.bookId)")

        let reported = await harness.runDownloadExpectingFailure()
        #expect(reported != nil)

        let availability = await harness.manager.downloadAvailability(
            bookId: Self.bookId, userId: Self.accountA
        )
        guard case .failed(let message, _) = availability else {
            Issue.record("Expected a durable failure, got \(availability)")
            return
        }
        #expect(message == reported)
    }

    @Test("the download control keeps the failure it just showed instead of reverting")
    func screenKeepsTheFailureItShowed() async throws {
        let harness = try await DownloadHarness.make(
            namespace: "account-v1-reclaim-control",
            wifiOnly: true,
            isOnWifi: { false }
        )
        let model = BookDetailModel(
            bookId: Self.bookId,
            repository: FakeBookDetailRepository(
                manifest: harness.manifest,
                state: BookDetailModelTests.inProgressState,
                entitlement: BookDetailModelTests.proEntitlement()
            ),
            downloadManager: harness.manager,
            accountID: Self.accountA
        )
        await model.fetch()
        #expect(model.hasAuthoritativeStartedState)

        model.startDownload()
        await waitUntil { model.downloadState == .failed(
            DownloadError.wifiRequired.errorDescription ?? ""
        ) }

        // The message is on screen before the model re-reads durable state, and
        // that re-read is what could retract it. The observer stays live until
        // the re-read has returned, so wait for that. The one message that tells
        // the user how to fix this must still be there afterwards.
        await waitUntil(timeout: .seconds(20)) { !model.downloadObserver.isLive }
        #expect(
            model.downloadState == .failed(DownloadError.wifiRequired.errorDescription ?? ""),
            "a control that reverts to 'Download for offline use' explains nothing"
        )
    }

    @Test("a failure the screen watched is not retracted by a session that can no longer answer")
    func observedFailureSurvivesSessionTeardown() async throws {
        let harness = try await DownloadHarness.make(
            namespace: "account-v1-reclaim-teardown",
            wifiOnly: true,
            isOnWifi: { false }
        )
        // A real run, a real refusal: this is the message the screen showed.
        let message = try #require(await harness.runDownloadExpectingFailure())

        // The account is torn down between the failure and the re-read — a sign
        // out or account switch on the next run loop. The manager now answers
        // "not downloaded" to every question, so the durable record it wrote is
        // no longer reachable through it.
        await harness.manager.invalidate()

        let model = BookDetailModel(
            bookId: Self.bookId,
            repository: FakeBookDetailRepository(
                manifest: harness.manifest,
                state: BookDetailModelTests.inProgressState,
                entitlement: BookDetailModelTests.proEntitlement()
            ),
            downloadManager: harness.manager,
            accountID: Self.accountA
        )
        await model.refreshDownloadState(observedFailure: message)

        #expect(
            model.downloadState == .failed(message),
            "a session that can no longer answer must not retract the reason the user was given"
        )
    }

    @Test("a tap a torn-down session cannot serve says so, instead of doing nothing")
    func tapOnATornDownSessionKeepsItsReason() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-reclaim-inactive-tap")
        let model = BookDetailModel(
            bookId: Self.bookId,
            repository: FakeBookDetailRepository(
                manifest: harness.manifest,
                state: BookDetailModelTests.inProgressState,
                entitlement: BookDetailModelTests.proEntitlement()
            ),
            downloadManager: harness.manager,
            accountID: Self.accountA
        )
        await model.fetch()
        #expect(model.hasAuthoritativeStartedState)

        // The account is torn down — a sign out, an account switch — before the
        // tap lands. The manager refuses new work and answers "not downloaded"
        // to every question, so nothing durable will ever exist for this tap.
        await harness.manager.invalidate()

        model.startDownload()
        // The observer leaves the slot live only until its trailing re-read has
        // returned, so this waits for the very re-read that could retract the
        // message rather than sampling the screen mid-flight.
        await waitUntil { !model.downloadObserver.isLive }

        #expect(
            model.downloadState == .failed(DownloadError.inactive.errorDescription ?? ""),
            "a tap that silently reverts to 'Download for offline use' tells the user nothing"
        )
    }

    @Test("a re-entered screen keeps the failure of the transfer it joined")
    func joinedTransferFailureSurvivesTheReRead() async throws {
        let message = "The transfer stopped."
        let operation = ReportedFailureOperation(message: message)
        var started = operation.started.stream.makeAsyncIterator()
        let harness = try await DownloadHarness.make(
            namespace: "account-v1-reclaim-joined-failure",
            operation: { bookId, _, emit in try await operation.run(bookId: bookId, emit: emit) }
        )
        // A transfer started elsewhere — the library row, the resume lane — that
        // is already reporting progress.
        let stream = await harness.manager.downloadBook(
            bookId: Self.bookId, userId: Self.accountA
        )
        _ = await started.next()

        // The screen is re-entered mid-transfer and joins the run in flight.
        let model = BookDetailModel(
            bookId: Self.bookId,
            repository: FakeBookDetailRepository(
                manifest: harness.manifest,
                entitlement: BookDetailModelTests.proEntitlement()
            ),
            downloadManager: harness.manager,
            accountID: Self.accountA
        )
        await model.refreshDownloadState()
        #expect(model.downloadState == .inProgress(fraction: 0.25))
        #expect(model.downloadObserver.isLive, "the screen is following the running transfer")

        // The run fails with nothing durable behind it, exactly as a run whose
        // failure write never landed does.
        operation.release.continuation.yield(())
        operation.release.continuation.finish()
        await waitUntil { !model.downloadObserver.isLive }

        #expect(
            model.downloadState == .failed(message),
            "the screen watched this transfer fail; a re-read with nothing to say cannot deny it"
        )

        var events = stream.makeAsyncIterator()
        while await events.next() != nil {}
    }

    // MARK: - Reclaiming everything the download wrote

    @Test("removing a download leaves the reader's cache for a book that was never downloaded")
    func deleteKeepsReaderCacheWhenNothingWasDownloaded() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-reclaim-reader-cache")
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        // The reader cached this chapter while reading online. No download of
        // this book has ever been started, so no download wrote these bytes.
        try await bg.upsertChapter(
            Fixtures.chapterEMHChapter, userId: Self.accountA, bookId: Self.bookId
        )

        try await harness.manager.deleteBookDownload(bookId: Self.bookId, userId: Self.accountA)

        let stillCached = try await bg.isChapterCached(
            bookId: Self.bookId,
            chapterNumber: Fixtures.chapterEMHChapter.number,
            userId: Self.accountA
        )
        #expect(
            stillCached,
            "removing a download this account never made took the reader's own cached chapter"
        )
    }

    @Test("every byte the storage total reports belongs to a row the user can remove")
    func reportedBytesAreAllListedAndReclaimable() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-reclaim-partial-row")
        let bg = BackgroundStore(modelContainer: harness.resources.controller.container)
        // A transfer that stopped half way: two chapters planned, one stored,
        // plus an audio file. Bytes on the device, no completion.
        try await bg.upsertBookDownload(
            bookId: Self.bookId, userId: Self.accountA, title: "Honest Book", chapterCount: 2
        )
        try await bg.upsertChapter(
            Fixtures.chapterEMHChapter, userId: Self.accountA, bookId: Self.bookId
        )
        try await bg.insertDownloadedSegment(
            segmentId: DownloadHarness.segmentStorageId,
            bookId: Self.bookId,
            chapterNumber: Fixtures.chapterEMHChapter.number,
            userId: Self.accountA,
            fileSize: 4096
        )
        try harness.resources.downloadFileStore.write(
            Data(repeating: 0xAB, count: 4096),
            named: DownloadHarness.segmentFileKey
        )

        let reported = await harness.manager.totalUsedBytes(userId: Self.accountA)
        #expect(reported > 0)
        #expect(
            await harness.manager.downloadedBooks(userId: Self.accountA).isEmpty,
            "a partial transfer is not available offline"
        )

        let rows = await harness.manager.storedDownloads(userId: Self.accountA)
        #expect(
            rows.reduce(Int64(0)) { $0 + $1.totalBytes } == reported,
            "storage the screen reports with no row to delete is storage the user can never get back"
        )
        #expect(rows.allSatisfy { $0.isComplete == false })

        for row in rows {
            try await harness.manager.deleteBookDownload(
                bookId: row.bookId, userId: Self.accountA
            )
        }
        #expect(await harness.manager.totalUsedBytes(userId: Self.accountA) == 0)
    }

    @Test("reported storage counts the quiz and manifest payloads the download wrote")
    func reportedStorageCountsQuizAndManifest() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-reclaim-bytes")
        try await harness.runDownloadToCompletion()

        let context = ModelContext(harness.resources.controller.container)
        let quizBytes = try Self.quizRows(in: context).reduce(Int64(0)) {
            $0 + Int64($1.dataJSON.utf8.count)
        }
        let manifestBytes = try Self.manifestRow(in: context)
            .map { Int64($0.dataJSON.utf8.count) } ?? 0
        #expect(quizBytes > 0)
        #expect(manifestBytes > 0)

        let reported = await harness.manager.totalUsedBytes(userId: Self.accountA)
        let segmentBytes = try Self.segmentFileBytes(harness: harness)
        let chapterBytes = try Self.chapterRows(in: context).reduce(Int64(0)) {
            $0 + Int64($1.dataJSON.utf8.count)
        }
        // The offline-playback plan records (WP-AUDIO-OFFLINE-01) are the newest
        // payload a download writes, so the sum this test enumerates has to name
        // them too — an equality that quietly stopped covering a payload would
        // be the exact drift it exists to catch.
        let planBytes = try #require(DownloadedAudioPlanFile.totalBytes(
            bookId: DownloadHarness.bookId, in: harness.resources.downloadFileStore
        ))
        #expect(planBytes > 0)
        #expect(
            reported == segmentBytes + chapterBytes + quizBytes + manifestBytes + planBytes,
            "storage the screen reports must be every byte the download put on the device"
        )
    }

    @Test("removing a download reclaims the quiz and manifest payloads it wrote")
    func deleteReclaimsQuizAndManifest() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-reclaim-delete")
        try await harness.runDownloadToCompletion()

        let context = ModelContext(harness.resources.controller.container)
        #expect(try Self.quizRows(in: context).isEmpty == false)
        #expect(try Self.manifestRow(in: context) != nil)

        try await harness.manager.deleteBookDownload(bookId: Self.bookId, userId: Self.accountA)

        let after = ModelContext(harness.resources.controller.container)
        #expect(
            try Self.quizRows(in: after).isEmpty,
            "a quiz payload no control can reach is storage the user can never get back"
        )
        #expect(try Self.manifestRow(in: after) == nil)
        #expect(await harness.manager.totalUsedBytes(userId: Self.accountA) == 0)
    }

    @Test("deleting all downloads reclaims their quiz and manifest payloads too")
    func deleteAllReclaimsQuizAndManifest() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-reclaim-delete-all")
        try await harness.runDownloadToCompletion()

        try await harness.manager.deleteAllBookDownloads(userId: Self.accountA)

        let after = ModelContext(harness.resources.controller.container)
        #expect(try Self.quizRows(in: after).isEmpty)
        #expect(try Self.manifestRow(in: after) == nil)
    }

    @Test("an unsubmitted quiz draft is user work, and removing a download keeps it")
    func deleteKeepsUnsubmittedQuizWork() async throws {
        let harness = try await DownloadHarness.make(namespace: "account-v1-reclaim-draft")
        try await harness.runDownloadToCompletion()

        // The reader answered this chapter's quiz offline; the answers have not
        // reached the server yet.
        let context = ModelContext(harness.resources.controller.container)
        let row = try #require(try Self.quizRows(in: context).first)
        row.statusRaw = QuizCacheStatus.draftPendingOnline.rawValue
        try context.save()

        try await harness.manager.deleteBookDownload(bookId: Self.bookId, userId: Self.accountA)

        let after = ModelContext(harness.resources.controller.container)
        #expect(
            try Self.quizRows(in: after).count == 1,
            "a claimed unit of user work must never be dropped by a storage reclaim"
        )
    }

    // MARK: - The offline-playback plan records (WP-AUDIO-OFFLINE-01)
    //
    // These tests run over `OfflineAudioHarness` — the production-shaped book,
    // two chapters over the ids the deployed route repeats — because what a
    // download stores and what deleting it reclaims are claims about a REAL
    // book, not about a one-chapter fixture.

    @Test("a clip the chapters really share is stored once, and both of them play it")
    func sharedClipIsStoredOnce() async throws {
        // Keying the file by the audio object must not punish correct sharing:
        // a greeting really is ONE object for every chapter, and storing it per
        // chapter would spend the listener's storage on copies.
        let harness = try await OfflineAudioHarness.make(namespace: "offline-shared")
        defer { harness.cleanUp() }
        try await harness.downloadBook()

        #expect(await harness.transferredObjectCount() == OfflineAudioHarness.objectPaths.count)
        #expect(
            await harness.transferredObjectCount()
                < OfflineAudioHarness.segmentIds(chapter: 1).count * 2,
            "a shared clip was stored once per chapter"
        )

        var greetingURLs: Set<URL> = []
        for chapter in [1, 2] {
            let model = harness.makeOfflinePlayer()
            await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: chapter)
            #expect(await OfflineAudioHarness.awaitPlan(model))
            let greeting = try #require(
                model.plan?.segments.first { $0.segmentId == OfflineAudioHarness.greetingId }
            )
            greetingURLs.insert(greeting.url)
            await model.stopForSessionBoundary()
        }
        #expect(greetingURLs.count == 1)
    }

    @Test("the plan records are counted as storage and reclaimed by delete")
    func planRecordsAreCountedAndReclaimed() async throws {
        // WP-DL-02's invariant, applied to the bytes this package adds: every
        // stored byte is counted and every counted byte is reclaimable. A plan
        // record no inventory saw and no delete removed would be exactly the
        // defect that got the first attempt at offline playback reduced out.
        let harness = try await OfflineAudioHarness.make(namespace: "offline-bytes")
        defer { harness.cleanUp() }
        try await harness.downloadBook()

        #expect(harness.planRecordKeys().count == 2)
        let recordBytes = try #require(DownloadedAudioPlanFile.totalBytes(
            bookId: OfflineAudioHarness.bookId, in: harness.resources.downloadFileStore
        ))
        #expect(recordBytes > 0)

        let total = await harness.manager.totalUsedBytes(userId: OfflineAudioHarness.accountA)
        let segmentBytes = harness.segmentFileBytes()
        #expect(segmentBytes > 0)
        #expect(total >= segmentBytes + recordBytes)

        try await harness.manager.deleteBookDownload(
            bookId: OfflineAudioHarness.bookId, userId: OfflineAudioHarness.accountA
        )

        #expect(harness.planRecordKeys().isEmpty)
        #expect(await harness.manager.totalUsedBytes(userId: OfflineAudioHarness.accountA) == 0)

        // And the chapter stops claiming it can be played offline.
        let model = harness.makeOfflinePlayer()
        await model.play(bookId: OfflineAudioHarness.bookId, chapterNumber: 1)
        #expect(model.phase == .offlineNotDownloaded)
        await model.stopForSessionBoundary()
    }

    @Test("an interrupted run's leftover plan records are still reclaimable")
    func interruptedLeftoversAreReclaimable() async throws {
        // A record written by a run that never finished has no row anywhere, so
        // it is enumerated from the directory or it is unreachable forever.
        let harness = try await OfflineAudioHarness.make(namespace: "offline-leftover")
        defer { harness.cleanUp() }
        try await harness.downloadBook()
        harness.writeOrphanPlanRecord(chapterNumber: 9)

        #expect(harness.planRecordKeys().count == 3)

        try await harness.manager.deleteBookDownload(
            bookId: OfflineAudioHarness.bookId, userId: OfflineAudioHarness.accountA
        )

        #expect(harness.planRecordKeys().isEmpty)
    }

    @Test("a plan record that cannot be written fails the transfer instead of being logged")
    func unwritablePlanRecordFailsTheTransfer() async throws {
        // AGENTS §15: a download is not complete until every durable record it
        // needs is committed. The plan record is what makes the stored audio
        // playable with no connection, and `DownloadInventory` knows nothing
        // about it — so a transfer that swallowed this failure would leave the
        // Downloads screen saying "downloaded" while the audio surface told the
        // same listener to download the book, and reconcile would never demote
        // it either.
        let harness = try await OfflineAudioHarness.make(namespace: "offline-unwritable")
        defer { harness.cleanUp() }

        // A DIRECTORY where chapter 2's record has to go: the write fails, the
        // way a full or unwritable store fails, and nothing else is disturbed.
        let blocked = harness.resources.downloadFileStore.url(
            for: DownloadedAudioPlanFile.key(bookId: OfflineAudioHarness.bookId, chapterNumber: 2)
        )
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)

        var failure: String?
        for await event in await harness.manager.downloadBook(
            bookId: OfflineAudioHarness.bookId, userId: OfflineAudioHarness.accountA
        ) {
            if case .failed(let message) = event.phase { failure = message }
            if case .complete = event.phase {
                Issue.record("Claimed complete without the record that makes it playable")
            }
        }

        #expect(failure != nil)
        #expect(
            await harness.manager.isDownloaded(
                bookId: OfflineAudioHarness.bookId, userId: OfflineAudioHarness.accountA
            ) == false
        )
    }

    // MARK: - Narration still to come (W8-IOS-SERVER-PARITY V8-03)

    /// Pending narration rides on the record's `errorMessage` column of a
    /// DOWNLOADED record. Every failure write replaces it, so a failure line can
    /// only ever show a real reason — here the missing-files one.
    @Test("pending narration is its own Book Detail state and never reaches a failure line")
    func pendingNarrationIsNeverDrawnAsAFailure() async throws {
        let stack = try await DownloadDeployedPlanTests.makeStack(namespace: "reclaim-pending-\(UUID().uuidString)")
        await stack.api.setStub(.failure(DownloadAudioCapTests.dailyCap), for: DownloadAudioCapTests.planPath(2))
        _ = await DownloadDeployedPlanTests.run(stack)
        #expect(await DownloadAudioCapTests.bookDetailState(stack) == .downloadedNarrationPending)

        // One of chapter 1's clips goes missing from under the record.
        let clip = try #require(try DownloadAudioCapTests.clipIds(chapter: 1).last)
        try stack.resources.downloadFileStore.remove(named: CachedDownloadedSegment.fileStoreKey(segmentId: clip))
        let availability = await stack.manager.downloadAvailability(
            bookId: DownloadDeployedPlanTests.bookId, userId: DownloadDeployedPlanTests.account
        )
        guard case .failed(let message, _) = availability else {
            Issue.record("a download missing a clip reads as \(availability)"); return
        }
        #expect(message == DownloadIntegrity.missingFilesMessage)
        #expect(await DownloadAudioCapTests.bookDetailState(stack) == .failed(DownloadIntegrity.missingFilesMessage))
        await stack.manager.cancelAll()
    }

    @Test("a remembered no-audio chapter is counted with the plan records and reclaimed by delete")
    func noAudioMarkerIsCountedAndReclaimed() async throws {
        let stack = try await DownloadDeployedPlanTests.makeStack(namespace: "reclaim-noaudio-\(UUID().uuidString)")
        await stack.api.setStub(.failure(.notFound), for: DownloadAudioCapTests.planPath(2))
        _ = await DownloadDeployedPlanTests.run(stack)

        let book = DownloadDeployedPlanTests.bookId
        let fileStore = stack.resources.downloadFileStore
        let marker = DownloadedAudioPlanFile.noAudioKey(bookId: book, chapterNumber: 2)
        #expect(fileStore.exists(marker))
        // The one enumeration the storage figure and delete (and the cap's
        // eviction, which calls delete) both read.
        #expect(DownloadedAudioPlanFile.keys(bookId: book, in: fileStore).contains(marker))

        try await stack.manager.deleteBookDownload(bookId: book, userId: DownloadDeployedPlanTests.account)
        #expect(!fileStore.exists(marker))
        #expect(await stack.manager.totalUsedBytes(userId: DownloadDeployedPlanTests.account) == 0)
        await stack.manager.cancelAll()
    }

    // MARK: - Store probes

    private static func quizRows(in context: ModelContext) throws -> [CachedQuizState] {
        let bid = bookId
        let uid = accountA
        return try context.fetch(
            FetchDescriptor<CachedQuizState>(
                predicate: #Predicate { $0.bookId == bid && $0.userId == uid }
            )
        )
    }

    private static func chapterRows(in context: ModelContext) throws -> [CachedChapter] {
        let bid = bookId
        let uid = accountA
        return try context.fetch(
            FetchDescriptor<CachedChapter>(
                predicate: #Predicate { $0.bookId == bid && $0.userId == uid }
            )
        )
    }

    private static func manifestRow(in context: ModelContext) throws -> CachedManifest? {
        let rowID = CachedManifest.makeRowId(userId: accountA, bookId: bookId)
        return try context.fetch(
            FetchDescriptor<CachedManifest>(predicate: #Predicate { $0.rowId == rowID })
        ).first
    }

    private static func segmentFileBytes(harness: DownloadHarness) throws -> Int64 {
        let url = harness.resources.downloadFileStore.url(
            for: DownloadHarness.segmentFileKey
        )
        return (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
    }
}
