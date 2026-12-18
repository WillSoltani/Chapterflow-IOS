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
///
/// `unavailable` is "could not be read" — a paused or ended manager, or a store
/// that threw. It is never `notDownloaded`: a screen told "not downloaded" offers
/// a download of a book that may be on the device already (CL-089).
public enum DownloadAvailability: Sendable, Equatable {
    case notDownloaded
    case queued
    case inProgress(fraction: Double)
    case interrupted(fraction: Double)
    case failed(message: String, fraction: Double)
    case downloaded
    case unavailable
}

/// Which of a book's chapters a download holds (CR2-…-02).
///
/// A download covers the chapters the server had unlocked when it ran, so a
/// book with locked chapters is "downloaded" for those chapters only, and a
/// surface that says so names how many.
public struct DownloadChapterCoverage: Sendable, Equatable {
    /// The first `coveredChapterCount` chapters of the book are stored.
    public let coveredChapterCount: Int
    /// The book's chapter count from its cached manifest, or `nil` when the
    /// manifest cannot be read (then no "of N" is claimed).
    public let bookChapterCount: Int?
    /// Whether narration was stored with the text. A Free account's download
    /// holds none (the plan route is Pro-only).
    public let includesNarration: Bool
    /// Whether the run that finished it was told to come back for some of the
    /// narration (a daily cap or a chapter not ready yet, V8-03).
    public let narrationPending: Bool

    public var coversWholeBook: Bool {
        bookChapterCount.map { coveredChapterCount >= $0 } ?? false
    }

    public init(
        coveredChapterCount: Int, bookChapterCount: Int?, includesNarration: Bool, narrationPending: Bool = false
    ) {
        self.coveredChapterCount = coveredChapterCount
        self.bookChapterCount = bookChapterCount
        self.includesNarration = includesNarration
        self.narrationPending = narrationPending
    }
}

/// The result of reading this account's verified inventory: measured, or not
/// readable at all. Never an empty list standing in for "could not read".
enum VerifiedInventoryRead: Sendable, Equatable {
    case measured([VerifiedDownload])
    case unavailable
}

/// A download holds bytes whose size cannot be measured (V1-08).
struct DownloadInventoryUnmeasured: Error {}

/// Every size the download layer records or totals is read here: the file
/// system's answer, or `nil` when it will not say. `nil` is unknown and is never
/// stored or summed as 0 (V1-08).
enum DownloadFileSize {
    /// Replaces the file-system read for the current task (tests only).
    @TaskLocal static var readerOverride: (@Sendable (URL) -> Int64?)?

    static func read(at url: URL) -> Int64? {
        if let readerOverride { return readerOverride(url) }
        return (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
    }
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
    /// The chapters this download covers (the unlocked ones when it ran).
    var chapterTarget = 0
    /// How many audio segments its plans named; 0 means no narration stored.
    var audioSegmentCount = 0
    /// A downloaded record whose run left narration to come (``DownloadNarrationPending``).
    var narrationPending = false
    /// `false` when a stored file's size could not be read now and none was
    /// recorded when it landed (V1-08): `totalBytes` is then not a measurement.
    var bytesMeasured = true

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
            isComplete: status == .downloaded,
            coveredChapterCount: status == .downloaded ? chapterTarget : nil,
            includesNarration: listedNarration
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
        // A download holding bytes whose size is unknown makes the inventory's
        // totals unknown: storage screens show "unavailable" and the cap reports
        // `.unmeasured` and evicts nothing, rather than counting those bytes as 0.
        guard verified.allSatisfy(\.bytesMeasured) else { throw DownloadInventoryUnmeasured() }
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
        var bytesMeasured = true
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
            if let size = Self.fileSize(at: fileStore.url(for: key)) ?? segment.fileSize {
                segmentBytes += size
            } else {
                bytesMeasured = false
            }
        }

        let chapters = (try? modelContext.fetch(
            FetchDescriptor<CachedChapter>(
                predicate: #Predicate { $0.bookId == bid && $0.userId == uid }
            )
        )) ?? []
        let chapterBytes = chapters.reduce(Int64(0)) { $0 + Int64($1.dataJSON.utf8.count) }

        record.downloadedChapterCount = chapters.count
        record.downloadedAudioSegmentCount = presentSegments
        // The offline-playback plan records (WP-AUDIO-OFFLINE-01) are bytes
        // on the device that `deleteBookDownload` reclaims, so the storage
        // figure has to include them — read from the DIRECTORY, which is
        // what makes an interrupted run's leftovers countable too.
        let planBytes = DownloadedAudioPlanFile.totalBytes(bookId: bid, in: fileStore)
        if let planBytes, bytesMeasured {
            record.totalBytes = segmentBytes + chapterBytes
                + reclaimableSidecarBytes(bookId: bid, userId: uid) + planBytes
        } else {
            // Not overwritten with a partial sum: the stored figure is never
            // presented while `bytesMeasured` is false.
            bytesMeasured = false
        }

        if record.status == .downloaded, !Self.isComplete(record) {
            record.status = .failed
            record.errorMessage = DownloadIntegrity.missingFilesMessage
            record.completedAt = nil
        }

        // A downloaded record's column holds no reason to show, only the pending
        // marker, which leaves this function as a flag (``DownloadNarrationPending``).
        let downloaded = record.status == .downloaded
        var verified = VerifiedDownload(
            bookId: record.bookId,
            title: record.title,
            status: record.status,
            totalBytes: record.totalBytes,
            completedAt: record.completedAt,
            errorMessage: downloaded ? nil : record.errorMessage,
            fraction: record.fractionCompleted
        )
        verified.chapterTarget = record.chapterCount
        verified.audioSegmentCount = record.audioSegmentCount
        verified.narrationPending = downloaded && record.errorMessage == DownloadNarrationPending.marker
        verified.bytesMeasured = bytesMeasured
        return verified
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
        DownloadFileSize.read(at: url)
    }
}

// MARK: - Segments that finished with no run alive (CL-023)

/// The note a background transfer leaves beside the bytes it stored after its
/// run was gone (``SegmentDownloadSession``): which book and chapter they are.
/// The next inventory read turns it into the durable row that counts them.
struct LandedSegmentMarker: Codable, Sendable, Equatable {
    static let prefix = "landedseg_"

    let storageId: String
    let fileKey: String
    let bookId: String
    let chapterNumber: Int

    init(tag: SegmentTaskTag) {
        storageId = tag.storageId
        fileKey = tag.fileKey
        bookId = tag.bookId
        chapterNumber = tag.chapterNumber
    }

    static func key(storageId: String) -> String { "\(prefix)\(storageId).json" }
}

extension BackgroundStore {

    /// Records every landed segment of a book this account still has a
    /// download record for, and reclaims the rest (their download was deleted
    /// while they were in flight). Returns how many were recorded.
    @discardableResult
    func adoptLandedSegments(userId: String, fileStore: FileStore) throws -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: fileStore.root.path)) ?? []
        var adopted = 0
        for name in names where name.hasPrefix(LandedSegmentMarker.prefix) {
            guard let data = try? fileStore.read(named: name),
                  let marker = try? JSONDecoder().decode(LandedSegmentMarker.self, from: data) else {
                try? fileStore.remove(named: name)
                continue
            }
            if fileStore.exists(marker.fileKey) {
                if try hasDownloadRecord(bookId: marker.bookId, userId: userId) {
                    // Unknown stays unknown (nil), never a measured 0 (V1-08).
                    let size = DownloadFileSize.read(at: fileStore.url(for: marker.fileKey))
                    try insertDownloadedSegment(
                        segmentId: marker.storageId,
                        bookId: marker.bookId,
                        chapterNumber: marker.chapterNumber,
                        userId: userId,
                        fileSize: size
                    )
                    adopted += 1
                } else {
                    try? fileStore.remove(named: marker.fileKey)
                }
            }
            try? fileStore.remove(named: name)
        }
        return adopted
    }
}

// MARK: - Browse-cache prune (CL-136)

/// The bounded time-to-live prune of the browse cache.
///
/// Opening a book caches its manifest, every chapter read and the quiz fetched,
/// whether or not the book is ever downloaded, and before this pass nothing but
/// an account erasure ever removed those rows: the account store grew with every
/// book browsed. The pass removes a row only when ALL of these hold:
///
/// - it is a `CachedChapter`, a `CachedManifest`, or a `CachedQuizState` whose
///   status is ``DownloadPayload/reclaimableQuizStatusRaw`` (a quiz holding the
///   reader's unsubmitted answers is user work, and stays);
/// - its book has no download record of any status (a download's payload is
///   the download's own, reclaimed by delete and eviction, never by this pass);
/// - its book is not one the caller spares (the book the audio player holds);
/// - it was cached longer ago than ``timeToLive``.
///
/// It reads and deletes no other model, so annotations, notebook entries,
/// reading state and pending mutations are out of its reach entirely. It runs
/// when the account scope activates, before the feature models are installed,
/// so no chapter of this account can be open in the reader while it runs.
/// Each pass removes at most ``batchLimit`` rows of each kind; the rest wait
/// for the next activation. The account store stays backed up: its outbox and
/// user work cannot be rebuilt, so nothing here marks it excluded from backup.
enum BrowseCachePrune {
    static let timeToLive: TimeInterval = 30 * 24 * 60 * 60
    static let batchLimit = 200
}

/// How many rows of each kind one prune pass removed.
struct BrowseCachePruneResult: Sendable, Equatable {
    let chapters: Int
    let manifests: Int
    let quizzes: Int
}

extension BackgroundStore {

    /// One bounded pass of ``BrowseCachePrune`` for `userId`.
    func pruneStaleBrowseCache(
        userId: String,
        cachedBefore cutoff: Date,
        sparing spared: Set<String>,
        limit: Int
    ) throws -> BrowseCachePruneResult {
        let uid = userId
        let downloaded = try modelContext.fetch(
            FetchDescriptor<CachedBookDownload>(predicate: #Predicate { $0.userId == uid })
        ).map(\.bookId)
        let kept = Array(spared.union(downloaded))
        let reclaimable = DownloadPayload.reclaimableQuizStatusRaw

        var chapters = FetchDescriptor<CachedChapter>(predicate: #Predicate {
            $0.userId == uid && $0.cachedAt < cutoff && !kept.contains($0.bookId)
        })
        chapters.fetchLimit = limit
        var manifests = FetchDescriptor<CachedManifest>(predicate: #Predicate {
            $0.userId == uid && $0.cachedAt < cutoff && !kept.contains($0.bookId)
        })
        manifests.fetchLimit = limit
        var quizzes = FetchDescriptor<CachedQuizState>(predicate: #Predicate {
            $0.userId == uid && $0.cachedAt < cutoff && $0.statusRaw == reclaimable
                && !kept.contains($0.bookId)
        })
        quizzes.fetchLimit = limit

        let staleChapters = try modelContext.fetch(chapters)
        let staleManifests = try modelContext.fetch(manifests)
        let staleQuizzes = try modelContext.fetch(quizzes)
        staleChapters.forEach { modelContext.delete($0) }
        staleManifests.forEach { modelContext.delete($0) }
        staleQuizzes.forEach { modelContext.delete($0) }
        if !(staleChapters.isEmpty && staleManifests.isEmpty && staleQuizzes.isEmpty) {
            try modelContext.save()
        }
        return BrowseCachePruneResult(
            chapters: staleChapters.count,
            manifests: staleManifests.count,
            quizzes: staleQuizzes.count
        )
    }
}

// MARK: - The unlocked boundary a run may not cross

/// The highest chapter the server has said this account may open.
///
/// Every source it is built from is the server's: a chapter or quiz response's
/// `progress.unlockedThroughChapterNumber`, the same report as the reader wrote
/// it (`CachedProgress`, written only from fresh server responses by
/// `LiveReaderRepository.cacheProgress`), and a chapter this account already
/// holds — which the chapter route served only because it was unlocked. With
/// none of them, only chapter 1 is known. Unlocks never regress, so a report
/// lower than what is known lowers nothing.
struct DownloadUnlockedBoundary: Sendable, Equatable {

    private(set) var throughChapter: Int

    init(cachedReport: Int?, storedChapters: Set<Int>) {
        throughChapter = max(1, cachedReport ?? 1, storedChapters.max() ?? 1)
    }

    mutating func record(serverReport: Int?) {
        guard let serverReport else { return }
        throughChapter = max(throughChapter, serverReport)
    }

    func allows(_ chapterNumber: Int) -> Bool { chapterNumber <= throughChapter }

    /// The chapter to ask for a fresh report: the last unlocked one, when the
    /// book has chapters beyond it. `nil` when the boundary already covers the
    /// whole book — there is nothing a new report could add.
    func probeChapter(in chapters: [BookManifestChapter]) -> Int? {
        guard chapters.contains(where: { !allows($0.number) }) else { return nil }
        return chapters.last(where: { allows($0.number) })?.number
    }

    func coveredCount(of chapters: [BookManifestChapter]) -> Int {
        chapters.filter { allows($0.number) }.count
    }
}

// MARK: - Store reads the boundary needs

extension BackgroundStore {

    /// The numbers of this book's chapters stored for this account.
    func storedChapterNumbers(bookId: String, userId: String) throws -> Set<Int> {
        let bid = bookId
        let uid = userId
        return Set(try modelContext.fetch(
            FetchDescriptor<CachedChapter>(
                predicate: #Predicate { $0.bookId == bid && $0.userId == uid }
            )
        ).map(\.number))
    }

    /// The server's last `unlockedThroughChapterNumber` for this book, as the
    /// reader cached it from a chapter response, or `nil` when none is cached.
    func cachedUnlockedThrough(bookId: String, userId: String) throws -> Int? {
        let rowId = "\(userId):\(bookId)"   // `CachedProgress.makeRowId`, as the reader writes it
        let descriptor = FetchDescriptor<CachedProgress>(predicate: #Predicate { $0.rowId == rowId })
        return try modelContext.fetch(descriptor).first?.toDomain().unlockedThroughChapterNumber
    }

    /// How many chapters this download covers: the unlocked ones at the time
    /// of the run (``DownloadUnlockedBoundary``), not the whole manifest.
    func setChapterTarget(bookId: String, userId: String, count: Int) throws {
        let rowId = CachedBookDownload.makeRowId(userId: userId, bookId: bookId)
        let desc = FetchDescriptor<CachedBookDownload>(predicate: #Predicate { $0.rowId == rowId })
        guard let record = try modelContext.fetch(desc).first, record.chapterCount != count else { return }
        record.chapterCount = count
        try modelContext.save()
    }
}
