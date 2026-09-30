import Foundation
import Models
import Networking
import Persistence

// MARK: - Download orchestration
//
// Extracted from ``DownloadManager`` to keep that file inside the 600-line
// budget. This half performs one book's transfer; the other half owns run
// lifetime, subscribers, and verified inventory.

extension DownloadManager {

    func performDownload(bookId: String, userId: String) async throws {
        try Task.checkCancellation()

        // Wifi-only check
        let wifiOnly = await MainActor.run { preferences.downloadOverWifiOnly }
        if wifiOnly {
            guard isOnWifi() else {
                throw DownloadError.wifiRequired
            }
        }

        // 1. Manifest
        publish(DownloadProgress(bookId: bookId, phase: .fetchingManifest, fractionCompleted: 0))
        let manifest: BookManifest = try await apiClient.send(
            Endpoints.getManifestForDownload(bookId: bookId)
        )
        try Task.checkCancellation()
        let bg = BackgroundStore(modelContainer: container)
        try await bg.upsertManifest(manifest, userId: userId)

        // Create or re-open the CachedBookDownload record, then re-derive its
        // counters from what is actually stored. A resumed run must never add a
        // second copy of the bytes an earlier run already counted.
        let chapterCount = manifest.chapters.count
        try await bg.upsertBookDownload(
            bookId: bookId,
            userId: userId,
            title: manifest.title,
            chapterCount: chapterCount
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
        _ = try? await bg.reconcileDownload(bookId: bookId, userId: userId, fileStore: fileStore)

        try Task.checkCancellation()

        // 2. Chapters + quizzes
        for (idx, chapter) in manifest.chapters.enumerated() {
            try Task.checkCancellation()
            let fraction = Double(idx) / Double(max(1, chapterCount)) * 0.5
            publish(DownloadProgress(
                bookId: bookId,
                phase: .downloadingChapters(current: idx + 1, total: chapterCount),
                fractionCompleted: fraction
            ))
            // Resume, don't restart: a chapter already stored is not refetched.
            let stored = (try? await bg.isChapterCached(
                bookId: bookId, chapterNumber: chapter.number, userId: userId
            )) ?? false
            if !stored {
                try await downloadChapter(
                    bookId: bookId,
                    chapterNumber: chapter.number,
                    userId: userId,
                    bg: bg
                )
            }
        }
        _ = try? await bg.reconcileDownload(bookId: bookId, userId: userId, fileStore: fileStore)

        try Task.checkCancellation()

        // 3. Audio segments (resume-aware)
        try await downloadAudioPhase(bookId: bookId, userId: userId, manifest: manifest, bg: bg)

        try Task.checkCancellation()

        // 4. Verify before claiming. "Downloaded" is a statement about bytes on
        // this device, so it is only made once every chapter and every planned
        // segment has been re-read back out of storage.
        _ = try? await bg.reconcileDownload(bookId: bookId, userId: userId, fileStore: fileStore)
        guard try await isFullyStored(bookId: bookId, userId: userId, manifest: manifest, bg: bg)
        else {
            throw DownloadError.incomplete
        }

        try await bg.markDownloadComplete(bookId: bookId, userId: userId)
        publish(DownloadProgress(bookId: bookId, phase: .complete, fractionCompleted: 1))

        // Enforce the cap now the transfer is done. This executes inside the
        // run, whose registration is what keeps the pass from choosing this
        // very download as a candidate — evicting it would make the run wait on
        // its own task and never return.
        await enforceStorageCap(userId: userId)
    }

    private func isFullyStored(
        bookId: String,
        userId: String,
        manifest: BookManifest,
        bg: BackgroundStore
    ) async throws -> Bool {
        let storedChapters = try await bg.storedChapterCount(bookId: bookId, userId: userId)
        guard storedChapters >= manifest.chapters.count else { return false }
        let present = try await bg.presentSegmentIds(
            bookId: bookId, userId: userId, fileStore: fileStore
        )
        let planned = try await bg.plannedSegmentCount(bookId: bookId, userId: userId)
        return present.count >= planned
    }

    private func downloadAudioPhase(
        bookId: String,
        userId: String,
        manifest: BookManifest,
        bg: BackgroundStore
    ) async throws {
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

        for chapter in manifest.chapters {
            try Task.checkCancellation()
            // The deployed route answers with the RAW plan (`audio/route.ts:549`);
            // pinned by `DownloadDeployedPlanTests.audioPhaseDecodesDeployedBody`.
            let plan: AudioNarrationPlan = try await apiClient.send(
                Endpoints.getAudioPlanFreshURLs(bookId: bookId, chapterNumber: chapter.number)
            )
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

        for (idx, entry) in segmentsToFetch.enumerated() {
            try Task.checkCancellation()
            let done = alreadyDownloaded + idx
            let fraction = 0.5 + Double(done) / Double(max(1, plannedCount)) * 0.5
            publish(DownloadProgress(
                bookId: bookId,
                phase: .downloadingAudio(current: done + 1, total: plannedCount),
                fractionCompleted: fraction
            ))
            try await downloadSegment(entry, bookId: bookId, userId: userId, bg: bg)
        }
    }

    func downloadChapter(
        bookId: String,
        chapterNumber: Int,
        userId: String,
        bg: BackgroundStore
    ) async throws {
        let response: ChapterResponse = try await apiClient.send(
            Endpoints.getChapterForDownload(bookId: bookId, chapterNumber: chapterNumber)
        )
        try Task.checkCancellation()
        try await bg.upsertChapter(response.chapter, userId: userId, bookId: bookId)

        // Quiz
        do {
            let quizResponse: QuizResponse = try await apiClient.send(
                Endpoints.getQuizForDownload(bookId: bookId, chapterNumber: chapterNumber)
            )
            try Task.checkCancellation()
            try await bg.upsertQuiz(
                quizResponse.quiz, userId: userId, bookId: bookId, chapterNumber: chapterNumber
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Quiz may not exist for every chapter — log and continue
            logger.info("No quiz for chapter \(chapterNumber) of \(bookId): \(error)")
        }
    }

    /// Stores one segment's bytes under the name of the OBJECT they came from,
    /// and records that name — so the row, the file and the plan record all
    /// agree on which audio this is.
    private func downloadSegment(
        _ planned: PlannedSegmentDownload,
        bookId: String,
        userId: String,
        bg: BackgroundStore
    ) async throws {
        let fileKey = CachedDownloadedSegment.fileStoreKey(segmentId: planned.storageId)
        let destURL = fileStore.url(for: fileKey)
        try await segmentSession.download(from: planned.segment.url, to: destURL)
        try Task.checkCancellation()
        // Only record a segment the file store can actually hand back.
        guard fileStore.exists(fileKey) else { throw DownloadError.incomplete }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: destURL.path)[.size] as? Int64) ?? 0
        try await bg.insertDownloadedSegment(
            segmentId: planned.storageId,
            bookId: bookId,
            chapterNumber: planned.chapterNumber,
            userId: userId,
            fileSize: fileSize
        )
    }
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

// MARK: - NetworkReachability helper

enum NetworkReachability {
    static func isOnWifi() -> Bool {
        // A lightweight check using getifaddrs is sufficient here;
        // a full NWPathMonitor integration belongs in a future CoreKit module.
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return false }
        defer { freeifaddrs(ifaddr) }
        var current: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let addr = current {
            let name = String(cString: addr.pointee.ifa_name)
            if name.hasPrefix("en") { return true }  // en0 = Wi-Fi on iOS
            current = addr.pointee.ifa_next
        }
        return false
    }
}
