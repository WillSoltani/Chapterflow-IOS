import CoreKit
import Foundation
import Network
import Models
import Networking
import Persistence
import SwiftData
import os

// MARK: - Download orchestration
//
// Extracted from ``DownloadManager`` to keep that file inside the 600-line
// budget. This half performs one book's transfer; the other half owns run
// lifetime, subscribers, and verified inventory.

extension DownloadManager {

    func performDownload(bookId: String, userId: String) async throws {
        try Task.checkCancellation()

        // Wi-Fi-only is checked before EVERY request this run makes, not once
        // at the start (CL-022): a run that begins on Wi-Fi and walks onto
        // cellular must stop asking, and the segment transfers themselves are
        // additionally constrained per request (``DownloadNetworkPolicy``).
        let wifiOnly = await MainActor.run { preferences.downloadOverWifiOnly }
        try await requireTransferPath(wifiOnly: wifiOnly)

        // 1. Manifest
        publish(DownloadProgress(bookId: bookId, phase: .fetchingManifest, fractionCompleted: 0))
        let manifest: BookManifest = try await apiClient.send(
            Endpoints.getManifestForDownload(bookId: bookId)
        )
        try Task.checkCancellation()
        let bg = BackgroundStore(modelContainer: container)
        try await bg.upsertManifest(manifest, userId: userId)

        // What the server has said this account may open (CR2-…-02). The
        // chapter and quiz routes answer 403 `chapter_locked` past it
        // (`content-service.ts:235, :268`), so the run stops AT it instead of
        // failing on it — and never asks for a plan there either: the audio
        // route now runs the same check (`audio/route.ts:278-286` at backend
        // `220cc8ae`) and its typed 403 fails the run, while a deploy without
        // that check would narrate (billably) a chapter the reader cannot open.
        let chapters = manifest.chapters.sorted { $0.number < $1.number }
        let storedChapters = try await bg.storedChapterNumbers(bookId: bookId, userId: userId)
        var walk = ChapterWalk(
            chapters: chapters,
            boundary: DownloadUnlockedBoundary(
                cachedReport: try? await bg.cachedUnlockedThrough(bookId: bookId, userId: userId),
                storedChapters: storedChapters
            ),
            stored: storedChapters
        )

        // Create or re-open the CachedBookDownload record, then re-derive its
        // counters from what is actually stored. A resumed run must never add a
        // second copy of the bytes an earlier run already counted.
        try await bg.upsertBookDownload(
            bookId: bookId,
            userId: userId,
            title: manifest.title,
            chapterCount: walk.boundary.coveredCount(of: chapters)
        )
        // Segment files written by a build before they were named after the
        // audio object cannot be attributed to a chapter (see
        // ``DownloadedSegmentIdentity``), so this run cannot resume from them
        // and nothing may play them. They are removed HERE — reclaiming the
        // bytes and dropping the rows that counted them — rather than left to
        // sit uncounted beside the copies this run is about to fetch.
        try await bg.purgeUnattributableSegments(
            bookId: bookId, userId: userId, fileStore: fileStore
        )
        // Segments that finished while no run was alive to record them
        // (CL-023) are this run's to resume from, not to fetch again.
        await adoptLandedSegments(userId: userId)
        _ = try? await bg.reconcileDownload(bookId: bookId, userId: userId, fileStore: fileStore)

        try Task.checkCancellation()

        // 2. Chapters + quizzes, up to the server's unlocked boundary
        let requested = try await downloadUnlockedChapters(
            &walk, bookId: bookId, userId: userId, wifiOnly: wifiOnly, bg: bg
        )
        // A run that asked for nothing heard nothing new from the server: every
        // chapter it knows to be unlocked is already stored. That is exactly
        // the "Update" a partial download offers after a quiz pass here, on
        // the web or on another device — so ask once (``refreshUnlockedReport``)
        // and fetch whatever that report newly allows.
        if !requested, let probe = walk.boundary.probeChapter(in: chapters) {
            try await requireTransferPath(wifiOnly: wifiOnly)
            let before = walk.boundary
            walk.boundary.record(serverReport: await refreshUnlockedReport(bookId: bookId, chapterNumber: probe))
            if walk.boundary != before {
                try await downloadUnlockedChapters(
                    &walk, bookId: bookId, userId: userId, wifiOnly: wifiOnly, bg: bg
                )
            }
        }
        // The download covers exactly the chapters the server has unlocked;
        // the rest of the book is a later run's, once they unlock.
        let covered = chapters.filter { walk.boundary.allows($0.number) }
        try await bg.setChapterTarget(bookId: bookId, userId: userId, count: covered.count)
        _ = try? await bg.reconcileDownload(bookId: bookId, userId: userId, fileStore: fileStore)

        try Task.checkCancellation()

        // 3. Audio segments (resume-aware). Whatever the plan route refused,
        // the text and quizzes above stand (V8-03).
        let narrationPending = try await downloadAudioPhase(
            bookId: bookId, userId: userId, chapters: covered, wifiOnly: wifiOnly, bg: bg
        )

        try Task.checkCancellation()

        // 4. Verify before claiming. "Downloaded" is a statement about bytes on
        // this device, so it is only made once every covered chapter and every
        // planned segment has been re-read back out of storage.
        _ = try? await bg.reconcileDownload(bookId: bookId, userId: userId, fileStore: fileStore)
        guard try await isFullyStored(bookId: bookId, userId: userId, chapterTarget: covered.count, bg: bg)
        else {
            throw DownloadError.incomplete
        }

        try await bg.markDownloadComplete(bookId: bookId, userId: userId, narrationPending: narrationPending)
        publish(DownloadProgress(bookId: bookId, phase: .complete, fractionCompleted: 1))

        // Enforce the cap now the transfer is done. This executes inside the
        // run, whose registration is what keeps the pass from choosing this
        // very download as a candidate — evicting it would make the run wait on
        // its own task and never return.
        await enforceStorageCap(userId: userId)
    }

    /// Fetches every chapter inside the boundary that is not stored yet,
    /// widening the boundary from each response's report as it goes. Returns
    /// whether it sent any request — a run that sent none learned nothing new.
    @discardableResult
    private func downloadUnlockedChapters(
        _ walk: inout ChapterWalk,
        bookId: String,
        userId: String,
        wifiOnly: Bool,
        bg: BackgroundStore
    ) async throws -> Bool {
        var requested = false
        for (idx, chapter) in walk.chapters.enumerated() {
            try Task.checkCancellation()
            guard walk.boundary.allows(chapter.number) else { break }
            let total = walk.boundary.coveredCount(of: walk.chapters)
            publish(DownloadProgress(
                bookId: bookId,
                phase: .downloadingChapters(current: idx + 1, total: total),
                fractionCompleted: Double(idx) / Double(max(1, total)) * 0.5
            ))
            // Resume, don't restart: a chapter already stored is not refetched.
            guard !walk.stored.contains(chapter.number) else { continue }
            try await requireTransferPath(wifiOnly: wifiOnly)
            requested = true
            let reported = try await downloadChapter(
                bookId: bookId, chapterNumber: chapter.number, userId: userId, bg: bg, fromRun: true
            )
            walk.stored.insert(chapter.number)
            walk.boundary.record(serverReport: reported)
        }
        return requested
    }

    /// The server's current `unlockedThroughChapterNumber`, asked of the
    /// highest chapter already known to be unlocked — never above it, so the
    /// boundary rule (invariant 27) holds for this request too. Writes nothing.
    ///
    /// The QUIZ route is asked first because its response may be cached for
    /// only 10 s (`private, max-age=10`), while the chapter route's may be
    /// served from the URL cache for 5 min (`private, max-age=300`) — and the
    /// reader fetched that chapter, with its pre-quiz report, moments ago. The
    /// chapter route answers for a chapter with no quiz. Like every download
    /// request these are the read-only mode (`prefetch=1`), so they start
    /// nothing server-side; a refusal reads as no answer. `nil` when neither
    /// answered: the run keeps what it knows rather than failing a download
    /// that is intact.
    private func refreshUnlockedReport(bookId: String, chapterNumber: Int) async -> Int? {
        if let quiz: QuizResponse = try? await apiClient.send(
            Endpoints.getQuizForDownload(bookId: bookId, chapterNumber: chapterNumber)
        ) {
            return quiz.progress.unlockedThroughChapterNumber
        }
        let chapter: ChapterResponse? = try? await apiClient.send(
            Endpoints.getChapterForDownload(bookId: bookId, chapterNumber: chapterNumber)
        )
        return chapter?.progress.unlockedThroughChapterNumber
    }

    private func isFullyStored(
        bookId: String,
        userId: String,
        chapterTarget: Int,
        bg: BackgroundStore
    ) async throws -> Bool {
        let storedChapters = try await bg.storedChapterCount(bookId: bookId, userId: userId)
        guard storedChapters >= chapterTarget else { return false }
        let present = try await bg.presentSegmentIds(
            bookId: bookId, userId: userId, fileStore: fileStore
        )
        let planned = try await bg.plannedSegmentCount(bookId: bookId, userId: userId)
        return present.count >= planned
    }

    /// Plans every covered chapter's narration, then fetches the missing
    /// segments. Returns whether some narration is still to come (V8-03).
    private func downloadAudioPhase(
        bookId: String,
        userId: String,
        chapters: [BookManifestChapter],
        wifiOnly: Bool,
        bg: BackgroundStore
    ) async throws -> Bool {
        // Only segments whose FILE is present count as already downloaded.
        let storedSegIds = try await bg.presentSegmentIds(
            bookId: bookId, userId: userId, fileStore: fileStore
        )
        // Keyed by the AUDIO OBJECT, so a clip a book genuinely shares between
        // chapters — greeting, book intro, transition, closing — is one entry
        // stored once, and two chapters' different summaries are two entries
        // rather than one file with a winner. Counting distinct objects is also
        // what makes the completion check below reachable: the durable segment
        // row is unique per stored name, so a count of plan LINES could never be
        // matched by the rows a multi-chapter book leaves behind, and every such
        // download ended as "did not finish" with every byte already on disk.
        var plannedIds: Set<String> = []
        var segmentsToFetch: [PlannedSegmentDownload] = []
        // What the plan route's refusals said about narration this run
        // (``DownloadPlanRefusal``): a 403 `pro_required` (invariant 28) or any
        // 429 sends no further plan request, a 404 is remembered for its
        // chapter, a 5xx skips only its chapter. The run then completes with
        // text and quizzes either way.
        var tally = DownloadNarrationTally()

        for chapter in chapters {
            try Task.checkCancellation()
            // A chapter whose plan record and every file it names are already
            // on the device costs no plan GET (CL-083, invariant 16): the plan
            // route is billable, and everything a fresh plan would be used for
            // — fresh URLs to fetch missing segments — has nothing to fetch.
            if let stored = DownloadedAudioPlanFile.storedSegmentIds(
                bookId: bookId, chapterNumber: chapter.number, in: fileStore
            ), stored.isSubset(of: storedSegIds) {
                plannedIds.formUnion(stored)
                continue
            }
            // Nor does a chapter the route has said has no narration (404).
            if DownloadedAudioPlanFile.isRememberedWithoutAudio(
                bookId: bookId, chapterNumber: chapter.number, in: fileStore
            ) { continue }
            guard !tally.stopsAsking else { continue }
            try await requireTransferPath(wifiOnly: wifiOnly)
            // The deployed route answers with the RAW plan (`audio/route.ts:549`);
            // pinned by `DownloadDeployedPlanTests.audioPhaseDecodesDeployedBody`.
            let plan: AudioNarrationPlan
            do {
                plan = try await apiClient.send(
                    Endpoints.getAudioPlanFreshURLs(bookId: bookId, chapterNumber: chapter.number)
                )
            } catch {
                // Anything that is not a plan refusal fails the run as before.
                guard let refusal = DownloadPlanRefusal.classify(error) else { throw error }
                tally.record(refusal)
                if refusal == .noAudio {
                    DownloadedAudioPlanFile.rememberNoAudio(
                        bookId: bookId, chapterNumber: chapter.number, in: fileStore
                    )
                }
                continue
            }
            // This run is the only thing that will ever see this plan for a
            // downloaded chapter, and none of it can be re-derived offline: the
            // segment ORDER, the roles and the durations (WP-AUDIO-OFFLINE-01).
            // Written here, in the file store this manager owns, so the bytes
            // are sized by `reconcileDownload` and reclaimed by
            // `deleteBookDownload` like every other downloaded byte. The
            // presigned URLs are deliberately NOT written — they expire.
            //
            // A write that fails FAILS THE TRANSFER. The record is what makes
            // the stored audio playable at all when there is no connection, so
            // a download that reported itself complete without one would be
            // claiming a durable asset it never committed (AGENTS §15) — and
            // the Downloads screen would then say "downloaded" while the audio
            // surface told the same listener to download it.
            try DownloadedAudioPlanFile.write(plan, in: fileStore)
            for seg in plan.segments {
                // A segment whose plan names no object cannot be filed under a
                // name that identifies it, and a name that identifies nothing is
                // how one chapter ends up narrating another's audio.
                guard let storageId = DownloadedSegmentIdentity.storageId(for: seg) else {
                    throw DownloadError.unidentifiableAudio
                }
                guard plannedIds.insert(storageId).inserted else { continue }
                if !storedSegIds.contains(storageId) {
                    segmentsToFetch.append(PlannedSegmentDownload(
                        chapterNumber: chapter.number, segment: seg, storageId: storageId
                    ))
                }
            }
        }

        let plannedCount = plannedIds.count
        try await bg.setAudioSegmentCount(bookId: bookId, userId: userId, count: plannedCount)
        let alreadyDownloaded = plannedCount - segmentsToFetch.count

        // Room for what the plan says it will write, checked BEFORE the first
        // byte moves (CL-087): the chapters are already stored, so what is
        // left to place is the sum of the segments' `contentLength`.
        try checkCapacity(for: segmentsToFetch)

        for (idx, entry) in segmentsToFetch.enumerated() {
            try Task.checkCancellation()
            let done = alreadyDownloaded + idx
            let fraction = 0.5 + Double(done) / Double(max(1, plannedCount)) * 0.5
            publish(DownloadProgress(
                bookId: bookId,
                phase: .downloadingAudio(current: done + 1, total: plannedCount),
                fractionCompleted: fraction
            ))
            try await requireTransferPath(wifiOnly: wifiOnly)
            // A transfer that fails still fails the run: only a plan refusal
            // is the server's word about narration.
            try await downloadSegment(entry, bookId: bookId, userId: userId, wifiOnly: wifiOnly, bg: bg)
        }
        return tally.narrationPending
    }

    /// Refuses a transfer the device cannot hold, as a typed failure the user
    /// can act on. An unreadable capacity is not "no room": nothing is refused
    /// on a number nobody measured.
    private func checkCapacity(for segments: [PlannedSegmentDownload]) throws {
        let planned = segments.reduce(Int64(0)) { $0 + Int64($1.segment.contentLength ?? 0) }
        guard planned > 0, let available = availableCapacity(), planned > available else { return }
        throw DownloadError.insufficientStorage(neededBytes: planned, availableBytes: available)
    }

    /// Refuses the next request when Wi-Fi-only is on and the current path is
    /// not a satisfied, non-expensive Wi-Fi path (``DownloadNetworkPolicy``).
    func requireTransferPath(wifiOnly: Bool) async throws {
        guard wifiOnly else { return }
        guard await isOnWifi() else { throw DownloadError.wifiRequired }
    }

    /// Fetches one chapter and its quiz into the store and returns the
    /// server's latest `unlockedThroughChapterNumber` report from them.
    ///
    /// The ONE place a chapter is requested for offline use, in the routes'
    /// read-only mode (`prefetch=1`, set by `Endpoints.getChapterForDownload`
    /// and `getQuizForDownload`; H5). A refusal of that mode — `book_not_started`,
    /// `book_not_unlocked`, `chapter_locked` — ends this chapter as a
    /// ``DownloadRefusal`` naming what the reader can do, sent once and never
    /// compensated for by a request that would start the book. The boundary
    /// logic above decides from the reported number, never from the error.
    ///
    /// `fromRun` is false for the background prefetch, which has no run to
    /// check the transfer policy and the boundary for it: it is refused here
    /// before any request, exactly as a run would refuse it.
    @discardableResult
    func downloadChapter(
        bookId: String,
        chapterNumber: Int,
        userId: String,
        bg: BackgroundStore,
        fromRun: Bool = false
    ) async throws -> Int? {
        if !fromRun {
            let wifiOnly = await MainActor.run { preferences.downloadOverWifiOnly }
            try await requireTransferPath(wifiOnly: wifiOnly)
            let boundary = DownloadUnlockedBoundary(
                cachedReport: try? await bg.cachedUnlockedThrough(bookId: bookId, userId: userId),
                storedChapters: try await bg.storedChapterNumbers(bookId: bookId, userId: userId)
            )
            guard boundary.allows(chapterNumber) else { throw DownloadError.notUnlocked }
        }
        let response: ChapterResponse
        do {
            response = try await apiClient.send(
                Endpoints.getChapterForDownload(bookId: bookId, chapterNumber: chapterNumber)
            )
        } catch {
            throw readOnlyRefusal(error) ?? error
        }
        try Task.checkCancellation()
        try await bg.upsertChapter(response.chapter, userId: userId, bookId: bookId)
        // `BookProgress` decodes an absent value as 1. That default confirms
        // nothing past chapter 1, which is exactly what `record(serverReport:)`
        // makes of it: a report never lowers what is already known.
        var reported = response.progress.unlockedThroughChapterNumber

        // Quiz
        do {
            let quizResponse: QuizResponse = try await apiClient.send(
                Endpoints.getQuizForDownload(bookId: bookId, chapterNumber: chapterNumber)
            )
            try Task.checkCancellation()
            try await bg.upsertQuiz(
                quizResponse.quiz, userId: userId, bookId: bookId, chapterNumber: chapterNumber
            )
            reported = max(reported, quizResponse.progress.unlockedThroughChapterNumber)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A refusal is the server's word about this chapter, not "no quiz".
            if let refusal = readOnlyRefusal(error) { throw refusal }
            // A chapter with no quiz (404 `content_not_found`) is stored without
            // one. A transient failure is tolerated the same way, as before H5.
            logger.info("No quiz for chapter \(chapterNumber) of \(bookId): \(error)")
        }
        return reported
    }

    /// Stores one segment's bytes under the name of the OBJECT they came from,
    /// and records that name — so the row, the file and the plan record all
    /// agree on which audio this is.
    private func downloadSegment(
        _ planned: PlannedSegmentDownload,
        bookId: String,
        userId: String,
        wifiOnly: Bool,
        bg: BackgroundStore
    ) async throws {
        let fileKey = CachedDownloadedSegment.fileStoreKey(segmentId: planned.storageId)
        let destURL = fileStore.url(for: fileKey)
        // The tag rides on the task (`taskDescription`), so a transfer that
        // finishes after this process is gone still lands under this name in
        // this account's store (CL-023, ``SegmentTaskTag``).
        let tag = SegmentTaskTag(
            account: segmentSession.sessionIdentifier,
            fileKey: fileKey,
            storageId: planned.storageId,
            bookId: bookId,
            chapterNumber: planned.chapterNumber
        )
        try await segmentSession.download(
            from: planned.segment.url, to: destURL, tag: tag, wifiOnly: wifiOnly
        )
        try Task.checkCancellation()
        // Only record a segment the file store can actually hand back.
        guard fileStore.exists(fileKey) else { throw DownloadError.incomplete }
        // A size the file system will not report is recorded as unknown, never
        // as a measured 0 (V1-08); the inventory then reads as unmeasured.
        let fileSize = DownloadFileSize.read(at: destURL)
        try await bg.insertDownloadedSegment(
            segmentId: planned.storageId,
            bookId: bookId,
            chapterNumber: planned.chapterNumber,
            userId: userId,
            fileSize: fileSize
        )
    }
}

// MARK: - Where a run's chapter walk stands

/// The book's chapters in order, the boundary the run may not cross, and the
/// chapters already on the device — the state one chapter walk reads and
/// widens, and a second walk (after a fresh report) continues from.
struct ChapterWalk {
    let chapters: [BookManifestChapter]
    var boundary: DownloadUnlockedBoundary
    var stored: Set<Int>
}

// MARK: - One segment a run still has to fetch

/// A segment to transfer, with the name its bytes will be stored under.
///
/// The storage id travels WITH the segment rather than being re-derived at the
/// point of writing: the file, the durable row and the plan record all have to
/// agree on which audio this is, and one value they all come from is how that
/// stays true.
struct PlannedSegmentDownload {
    let chapterNumber: Int
    let segment: AudioSegment
    let storageId: String
}

// MARK: - Wi-Fi only, decided from the path (CL-022)

/// The facts about the current network path that Wi-Fi-only depends on.
///
/// A value, so the production rule (``DownloadNetworkPolicy``) is testable
/// over any path, including ones a test machine is never on.
struct DownloadPathSnapshot: Sendable, Equatable {
    let isSatisfied: Bool
    let usesWiFi: Bool
    let usesCellular: Bool
    let isExpensive: Bool

    init(isSatisfied: Bool, usesWiFi: Bool, usesCellular: Bool, isExpensive: Bool) {
        self.isSatisfied = isSatisfied
        self.usesWiFi = usesWiFi
        self.usesCellular = usesCellular
        self.isExpensive = isExpensive
    }

    init(_ path: NWPath) {
        self.init(
            isSatisfied: path.status == .satisfied,
            usesWiFi: path.usesInterfaceType(.wifi),
            usesCellular: path.usesInterfaceType(.cellular),
            isExpensive: path.isExpensive
        )
    }
}

/// The one rule "Download over Wi-Fi only" means.
///
/// It replaces a `getifaddrs` check that any interface named `en*` passed —
/// on a phone that is true on cellular too, since Wi-Fi's `en0` exists whether
/// or not it is the route. A personal hotspot is Wi-Fi AND expensive, and is
/// refused like cellular.
enum DownloadNetworkPolicy {

    /// Whether a Wi-Fi-only transfer may start on this path. An unknown path
    /// is not a Wi-Fi path.
    static func permitsWifiOnlyTransfer(_ path: DownloadPathSnapshot?) -> Bool {
        guard let path else { return false }
        return path.isSatisfied && path.usesWiFi && !path.usesCellular && !path.isExpensive
    }

    /// The request a segment transfer is started with. With Wi-Fi-only on it
    /// may not use a cellular or expensive path — for its whole lifetime, so a
    /// transfer already in flight when the device leaves Wi-Fi waits instead
    /// of continuing on cellular. The constraint is per request because a
    /// background session's configuration is fixed at creation, while the
    /// setting can change at any time.
    static func segmentRequest(for url: URL, wifiOnly: Bool) -> URLRequest {
        var request = URLRequest(url: url)
        request.allowsCellularAccess = !wifiOnly
        request.allowsExpensiveNetworkAccess = !wifiOnly
        return request
    }
}

/// The device's current path, from `NWPathMonitor`, built inside the download
/// layer (CoreKit is not this package's to change).
final class DownloadPathMonitor: Sendable {

    static let shared = DownloadPathMonitor()

    private let monitor = NWPathMonitor()
    private let latest = OSAllocatedUnfairLock<DownloadPathSnapshot?>(initialState: nil)

    private init() {
        monitor.pathUpdateHandler = { [latest] path in
            latest.withLock { $0 = DownloadPathSnapshot(path) }
        }
        monitor.start(queue: DispatchQueue(label: "com.chapterflow.ios.download-path"))
    }

    /// The current path, waiting briefly for the monitor's first report. `nil`
    /// when none arrived: unknown, which ``DownloadNetworkPolicy`` refuses.
    func currentSnapshot() async -> DownloadPathSnapshot? {
        for _ in 0..<20 {
            if let snapshot = latest.withLock({ $0 }) { return snapshot }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return latest.withLock { $0 }
    }

    /// The production answer behind `DownloadManager.isOnWifi`.
    static func permitsWifiOnlyTransfer() async -> Bool {
        DownloadNetworkPolicy.permitsWifiOnlyTransfer(await shared.currentSnapshot())
    }
}
