import Foundation
import Models
import Persistence
import SwiftData

// MARK: - What the device can actually back

/// The download state of one book, derived from bytes that are actually on the
/// device rather than from what some earlier run intended to fetch.
///
/// `interrupted` is the honest name for "a previous run stopped and nothing is
/// transferring now": the partial content is still on disk, so the next attempt
/// resumes from it instead of starting over. It is deliberately distinct from
/// `failed`, which carries a reason the user can read.
public enum DownloadAvailability: Sendable, Equatable {
    case notDownloaded
    case queued
    case inProgress(fraction: Double)
    case interrupted(fraction: Double)
    case failed(message: String, fraction: Double)
    case downloaded
}

/// One download record after it has been checked against the file store.
///
/// Every number here is re-derived from stored content, so `totalBytes` is
/// exactly what deleting this download would reclaim.
struct VerifiedDownload: Sendable, Equatable {
    let bookId: String
    let title: String
    let status: BookDownloadStatus
    let totalBytes: Int64
    let completedAt: Date?
    let errorMessage: String?
    let fraction: Double

    var info: DownloadedBookInfo {
        DownloadedBookInfo(
            bookId: bookId,
            // A record opened by a failure that never reached the manifest has
            // no title yet; a row the user is asked to act on always needs a
            // name, so it falls back to the identifier rather than rendering
            // blank.
            title: title.isEmpty ? bookId : title,
            totalBytes: totalBytes,
            downloadedAt: completedAt,
            isComplete: status == .downloaded
        )
    }
}

/// The one claim this layer may retract on its own authority: a record that
/// says "downloaded" while the bytes it named are gone.
enum DownloadIntegrity {
    static let missingFilesMessage =
        "Some of this book is no longer on your device. Download it again to read offline."
}

/// Which of the payloads a download writes belong to the download itself.
///
/// A download writes segments, chapters, quizzes and the manifest. All of those
/// are the download's own cached copy — EXCEPT a quiz row the reader has since
/// answered: those saved choices are user work waiting to reach the server, and
/// reclaiming storage must never take them. Counting and deleting therefore run
/// off this one definition, so what the screen reports and what removal frees
/// cannot drift apart.
enum DownloadPayload {
    /// The only quiz cache status that carries no unsubmitted user answers.
    static let reclaimableQuizStatusRaw = QuizCacheStatus.ready.rawValue

    static func isReclaimable(_ quiz: CachedQuizState) -> Bool {
        quiz.statusRaw == reclaimableQuizStatusRaw
    }
}

// MARK: - Reconciliation

extension BackgroundStore {

    /// Re-derives every download record for `userId` from what is on disk and
    /// returns the corrected inventory.
    ///
    /// Reconciliation is a WRITE: a record that claims content the device does
    /// not hold is provably wrong, and leaving it in place would let a later
    /// read repeat the false claim. Segment rows whose file has vanished are
    /// dropped so the next run refetches exactly those segments.
    func reconcileDownloads(userId: String, fileStore: FileStore) throws -> [VerifiedDownload] {
        let uid = userId
        let descriptor = FetchDescriptor<CachedBookDownload>(
            predicate: #Predicate { $0.userId == uid }
        )
        let records = try modelContext.fetch(descriptor)
        guard !records.isEmpty else { return [] }
        let verified = records.map { reconcile(record: $0, fileStore: fileStore) }
        try modelContext.save()
        return verified
    }

    /// Reconciles a single book and returns its verified record, or `nil` when
    /// this account has no download record for it.
    func reconcileDownload(
        bookId: String,
        userId: String,
        fileStore: FileStore
    ) throws -> VerifiedDownload? {
        let rowId = CachedBookDownload.makeRowId(userId: userId, bookId: bookId)
        let descriptor = FetchDescriptor<CachedBookDownload>(
            predicate: #Predicate { $0.rowId == rowId }
        )
        guard let record = try modelContext.fetch(descriptor).first else { return nil }
        let verified = reconcile(record: record, fileStore: fileStore)
        try modelContext.save()
        return verified
    }

    /// Every book this account has a download record for, whatever its status.
    /// Partial and failed records own bytes too, so bulk delete must see them.
    func allDownloadBookIds(userId: String) throws -> [String] {
        let uid = userId
        let descriptor = FetchDescriptor<CachedBookDownload>(
            predicate: #Predicate { $0.userId == uid }
        )
        return try modelContext.fetch(descriptor).map(\.bookId)
    }

    /// The segment ids this account holds an actual file for.
    func presentSegmentIds(bookId: String, userId: String, fileStore: FileStore) throws -> Set<String> {
        let bid = bookId
        let uid = userId
        let descriptor = FetchDescriptor<CachedDownloadedSegment>(
            predicate: #Predicate { $0.bookId == bid && $0.userId == uid }
        )
        return Set(
            try modelContext.fetch(descriptor)
                .map(\.segmentId)
                .filter { fileStore.exists(CachedDownloadedSegment.fileStoreKey(segmentId: $0)) }
        )
    }

    /// Removes this book's segment rows whose stored file name cannot identify
    /// the audio behind it, and the files with them.
    ///
    /// Those are the segments a build before ``DownloadedSegmentIdentity`` left
    /// on the device: named from the plan's segment id alone, which the backend
    /// does not make unique across a book's chapters, so the bytes in them
    /// cannot be attributed to any one chapter and must never be played as one.
    /// Removing them reclaims what they occupy and drops the rows that counted
    /// it, so the transfer that follows re-fetches every segment under a name
    /// that says whose audio it is — and the storage figure never carries two
    /// copies of the same chapter.
    func purgeUnattributableSegments(
        bookId: String,
        userId: String,
        fileStore: FileStore
    ) throws {
        let bid = bookId
        let uid = userId
        let rows = try modelContext.fetch(
            FetchDescriptor<CachedDownloadedSegment>(
                predicate: #Predicate { $0.bookId == bid && $0.userId == uid }
            )
        )
        var removedAny = false
        for row in rows where !DownloadedSegmentIdentity.isObjectKeyed(row.segmentId) {
            try? fileStore.remove(
                named: CachedDownloadedSegment.fileStoreKey(segmentId: row.segmentId)
            )
            modelContext.delete(row)
            removedAny = true
        }
        if removedAny { try modelContext.save() }
    }

    /// How many of this book's chapters are stored for this account.
    func storedChapterCount(bookId: String, userId: String) throws -> Int {
        let bid = bookId
        let uid = userId
        return try modelContext.fetchCount(
            FetchDescriptor<CachedChapter>(
                predicate: #Predicate { $0.bookId == bid && $0.userId == uid }
            )
        )
    }

    // MARK: - Private

    private func reconcile(record: CachedBookDownload, fileStore: FileStore) -> VerifiedDownload {
        let bid = record.bookId
        let uid = record.userId
        let segments = (try? modelContext.fetch(
            FetchDescriptor<CachedDownloadedSegment>(
                predicate: #Predicate { $0.bookId == bid && $0.userId == uid }
            )
        )) ?? []

        var segmentBytes: Int64 = 0
        var presentSegments = 0
        for segment in segments {
            let key = CachedDownloadedSegment.fileStoreKey(segmentId: segment.segmentId)
            guard fileStore.exists(key) else {
                // The file is gone; the row would otherwise make the next run
                // skip a segment it does not have.
                modelContext.delete(segment)
                continue
            }
            presentSegments += 1
            segmentBytes += Self.fileSize(at: fileStore.url(for: key)) ?? segment.fileSize
        }

        let chapters = (try? modelContext.fetch(
            FetchDescriptor<CachedChapter>(
                predicate: #Predicate { $0.bookId == bid && $0.userId == uid }
            )
        )) ?? []
        let chapterBytes = chapters.reduce(Int64(0)) { $0 + Int64($1.dataJSON.utf8.count) }

        record.downloadedChapterCount = chapters.count
        record.downloadedAudioSegmentCount = presentSegments
        record.totalBytes = segmentBytes + chapterBytes
            + reclaimableSidecarBytes(bookId: bid, userId: uid)
            // The offline-playback plan records (WP-AUDIO-OFFLINE-01) are bytes
            // on the device that `deleteBookDownload` reclaims, so the storage
            // figure has to include them — read from the DIRECTORY, which is
            // what makes an interrupted run's leftovers countable too.
            + DownloadedAudioPlanFile.totalBytes(bookId: bid, in: fileStore)

        if record.status == .downloaded, !Self.isComplete(record) {
            record.status = .failed
            record.errorMessage = DownloadIntegrity.missingFilesMessage
            record.completedAt = nil
        }

        return VerifiedDownload(
            bookId: record.bookId,
            title: record.title,
            status: record.status,
            totalBytes: record.totalBytes,
            completedAt: record.completedAt,
            errorMessage: record.errorMessage,
            fraction: record.fractionCompleted
        )
    }

    /// The quiz and manifest JSON a download wrote alongside its chapters.
    ///
    /// These are bytes on the device like any other, and removal reclaims them,
    /// so the reported total has to include them or "delete" would free more
    /// than the screen ever admitted was there.
    private func reclaimableSidecarBytes(bookId: String, userId: String) -> Int64 {
        let bid = bookId
        let uid = userId
        let quizzes = (try? modelContext.fetch(
            FetchDescriptor<CachedQuizState>(
                predicate: #Predicate { $0.bookId == bid && $0.userId == uid }
            )
        )) ?? []
        let quizBytes = quizzes
            .filter(DownloadPayload.isReclaimable)
            .reduce(Int64(0)) { $0 + Int64($1.dataJSON.utf8.count) }

        let manifestRowId = CachedManifest.makeRowId(userId: userId, bookId: bookId)
        let manifest = (try? modelContext.fetch(
            FetchDescriptor<CachedManifest>(
                predicate: #Predicate { $0.rowId == manifestRowId }
            )
        ))?.first
        let manifestBytes = manifest.map { Int64($0.dataJSON.utf8.count) } ?? 0

        return quizBytes + manifestBytes
    }

    private static func isComplete(_ record: CachedBookDownload) -> Bool {
        record.chapterCount > 0
            && record.downloadedChapterCount >= record.chapterCount
            && record.downloadedAudioSegmentCount >= record.audioSegmentCount
    }

    private static func fileSize(at url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int64
    }
}
