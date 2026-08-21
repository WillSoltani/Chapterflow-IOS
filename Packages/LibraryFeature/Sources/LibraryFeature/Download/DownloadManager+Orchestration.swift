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
        var allSegmentCount = 0
        var segmentsToFetch: [(chapterNumber: Int, segment: AudioSegment)] = []

        for chapter in manifest.chapters {
            try Task.checkCancellation()
            let plan: AudioNarrationResponse = try await apiClient.send(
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
            // A write that fails does not fail the transfer: the audio is still
            // worth having, and the chapter then reports itself as not playable
            // offline rather than claiming a plan it does not hold.
            do {
                try DownloadedAudioPlanFile.write(plan.plan, in: fileStore)
            } catch {
                logger.info("Audio plan record not stored for chapter \(chapter.number): \(error)")
            }
            for seg in plan.plan.segments {
                allSegmentCount += 1
                if !storedSegIds.contains(seg.segmentId) {
                    segmentsToFetch.append((chapter.number, seg))
                }
            }
        }

        try await bg.setAudioSegmentCount(bookId: bookId, userId: userId, count: allSegmentCount)
        let alreadyDownloaded = allSegmentCount - segmentsToFetch.count

        for (idx, entry) in segmentsToFetch.enumerated() {
            try Task.checkCancellation()
            let done = alreadyDownloaded + idx
            let fraction = 0.5 + Double(done) / Double(max(1, allSegmentCount)) * 0.5
            publish(DownloadProgress(
                bookId: bookId,
                phase: .downloadingAudio(current: done + 1, total: allSegmentCount),
                fractionCompleted: fraction
            ))
            try await downloadSegment(
                segment: entry.segment,
                bookId: bookId,
                chapterNumber: entry.chapterNumber,
                userId: userId,
                bg: bg
            )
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

    private func downloadSegment(
        segment: AudioSegment,
        bookId: String,
        chapterNumber: Int,
        userId: String,
        bg: BackgroundStore
    ) async throws {
        let fileKey = CachedDownloadedSegment.fileStoreKey(segmentId: segment.segmentId)
        let destURL = fileStore.url(for: fileKey)
        try await segmentSession.download(from: segment.url, to: destURL)
        try Task.checkCancellation()
        // Only record a segment the file store can actually hand back.
        guard fileStore.exists(fileKey) else { throw DownloadError.incomplete }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: destURL.path)[.size] as? Int64) ?? 0
        try await bg.insertDownloadedSegment(
            segmentId: segment.segmentId,
            bookId: bookId,
            chapterNumber: chapterNumber,
            userId: userId,
            fileSize: fileSize
        )
    }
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
