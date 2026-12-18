import Foundation
import SwiftData
import Models
import Persistence

// MARK: - BackgroundStore extensions for DownloadManager
//
// Counters and byte totals are NOT accumulated here. They are re-derived from
// stored content by `reconcileDownload` (see DownloadInventory.swift), so a
// resumed or retried run can never add a second copy of what an earlier run
// already counted.

extension BackgroundStore {

    func upsertManifest(_ manifest: BookManifest, userId: String) throws {
        let rowId = CachedManifest.makeRowId(userId: userId, bookId: manifest.bookId)
        let desc = FetchDescriptor<CachedManifest>(
            predicate: #Predicate { $0.rowId == rowId }
        )
        let existing = try modelContext.fetch(desc).first
        if let existing {
            let data = try JSONEncoder().encode(manifest)
            existing.dataJSON = String(bytes: data, encoding: .utf8) ?? ""
            existing.cachedAt = Date()
        } else {
            modelContext.insert(try CachedManifest.from(manifest, userId: userId))
        }
        try modelContext.save()
    }

    func upsertChapter(_ chapter: Chapter, userId: String, bookId: String) throws {
        let rowId = CachedChapter.makeRowId(userId: userId, bookId: bookId, number: chapter.number)
        let desc = FetchDescriptor<CachedChapter>(predicate: #Predicate { $0.rowId == rowId })
        let existing = try modelContext.fetch(desc).first
        if let existing {
            let data = try JSONEncoder().encode(chapter)
            existing.dataJSON = String(bytes: data, encoding: .utf8) ?? ""
            existing.cachedAt = Date()
        } else {
            modelContext.insert(try CachedChapter.from(chapter, userId: userId, bookId: bookId))
        }
        try modelContext.save()
    }

    func upsertQuiz(
        _ quiz: QuizClientSession,
        userId: String,
        bookId: String,
        chapterNumber: Int
    ) throws {
        let rowId = CachedQuizState.makeRowId(
            userId: userId, bookId: bookId, chapterNumber: chapterNumber
        )
        let desc = FetchDescriptor<CachedQuizState>(predicate: #Predicate { $0.rowId == rowId })
        let existing = try modelContext.fetch(desc).first
        if let existing {
            let data = try JSONEncoder().encode(quiz)
            existing.dataJSON = String(bytes: data, encoding: .utf8) ?? ""
            existing.cachedAt = Date()
        } else {
            modelContext.insert(
                try CachedQuizState.from(quiz, userId: userId, bookId: bookId, chapterNumber: chapterNumber)
            )
        }
        try modelContext.save()
    }

    /// Opens (or re-opens) the durable record for a transfer.
    ///
    /// Re-opening a record clears the previous run's terminal state — including
    /// a stale completion — because the book is demonstrably not finished while
    /// a new run is fetching it.
    func upsertBookDownload(
        bookId: String,
        userId: String,
        title: String,
        chapterCount: Int
    ) throws {
        let rowId = CachedBookDownload.makeRowId(userId: userId, bookId: bookId)
        let desc = FetchDescriptor<CachedBookDownload>(predicate: #Predicate { $0.rowId == rowId })
        let existing = try modelContext.fetch(desc).first
        if let existing {
            existing.title = title
            existing.chapterCount = chapterCount
            existing.status = .downloading
            existing.errorMessage = nil
            existing.completedAt = nil
        } else {
            let record = CachedBookDownload(
                rowId: rowId,
                userId: userId,
                bookId: bookId,
                title: title
            )
            record.chapterCount = chapterCount
            modelContext.insert(record)
        }
        try modelContext.save()
    }

    func setAudioSegmentCount(bookId: String, userId: String, count: Int) throws {
        let rowId = CachedBookDownload.makeRowId(userId: userId, bookId: bookId)
        let desc = FetchDescriptor<CachedBookDownload>(predicate: #Predicate { $0.rowId == rowId })
        if let record = try modelContext.fetch(desc).first {
            record.audioSegmentCount = count
            try modelContext.save()
        }
    }

    /// How many audio segments the last plan said this book needs.
    func plannedSegmentCount(bookId: String, userId: String) throws -> Int {
        let rowId = CachedBookDownload.makeRowId(userId: userId, bookId: bookId)
        let desc = FetchDescriptor<CachedBookDownload>(predicate: #Predicate { $0.rowId == rowId })
        return try modelContext.fetch(desc).first?.audioSegmentCount ?? 0
    }

    /// Settles a finished transfer. `narrationPending` (V8-03) is stored with no
    /// schema change as ``DownloadNarrationPending/marker`` in the `errorMessage`
    /// column of this now-downloaded record; see that type for why no failure
    /// line can ever be given it.
    func markDownloadComplete(bookId: String, userId: String, narrationPending: Bool = false) throws {
        let rowId = CachedBookDownload.makeRowId(userId: userId, bookId: bookId)
        let desc = FetchDescriptor<CachedBookDownload>(predicate: #Predicate { $0.rowId == rowId })
        if let record = try modelContext.fetch(desc).first {
            record.status = .downloaded
            record.errorMessage = narrationPending ? DownloadNarrationPending.marker : nil
            record.completedAt = Date()
            try modelContext.save()
        }
    }

    /// Settles a transfer the user explicitly stopped.
    ///
    /// An explicit cancel is not the app-kill interruption that
    /// ``interruptedDownloadBookIds`` looks for. Whatever landed stays on the
    /// device and stays resumable — `.idle` with progress still reads as
    /// paused-tap-to-resume — but the OS-scheduled processing lane must never
    /// spend network and storage restarting a transfer the user stopped.
    ///
    /// Only a `.downloading` record is settled, so a run that completed in the
    /// same breath as the tap keeps the completion it earned.
    func markDownloadStopped(bookId: String, userId: String) throws {
        let rowId = CachedBookDownload.makeRowId(userId: userId, bookId: bookId)
        let desc = FetchDescriptor<CachedBookDownload>(predicate: #Predicate { $0.rowId == rowId })
        guard let record = try modelContext.fetch(desc).first,
              record.status == .downloading else { return }
        record.status = .idle
        record.errorMessage = nil
        record.completedAt = nil
        try modelContext.save()
    }

    /// Records why a transfer stopped, opening the record when the run failed
    /// before one existed.
    ///
    /// A Wi-Fi-only refusal and a manifest request that never returns both fail
    /// ahead of ``upsertBookDownload``. Writing only into an existing row would
    /// drop exactly those reasons, and a reason with nowhere to land is a reason
    /// the user is never given: the control would settle back to "Download for
    /// offline use" and repeat the same refusal on the next tap.
    ///
    /// The opened row owns no bytes — the title is filled in by the first run
    /// that gets far enough to read the manifest.
    func markDownloadFailed(bookId: String, userId: String, message: String) throws {
        let rowId = CachedBookDownload.makeRowId(userId: userId, bookId: bookId)
        let desc = FetchDescriptor<CachedBookDownload>(predicate: #Predicate { $0.rowId == rowId })
        let record: CachedBookDownload
        if let existing = try modelContext.fetch(desc).first {
            record = existing
        } else {
            record = CachedBookDownload(
                rowId: rowId,
                userId: userId,
                bookId: bookId,
                title: ""
            )
            modelContext.insert(record)
        }
        record.status = .failed
        record.errorMessage = message
        record.completedAt = nil
        try modelContext.save()
    }

    func insertDownloadedSegment(
        segmentId: String,
        bookId: String,
        chapterNumber: Int,
        userId: String,
        fileSize: Int64?
    ) throws {
        let existingDesc = FetchDescriptor<CachedDownloadedSegment>(
            predicate: #Predicate { $0.segmentId == segmentId }
        )
        if let existing = try modelContext.fetch(existingDesc).first {
            existing.fileSize = fileSize
            existing.downloadedAt = Date()
        } else {
            modelContext.insert(CachedDownloadedSegment(
                segmentId: segmentId,
                bookId: bookId,
                chapterNumber: chapterNumber,
                userId: userId,
                fileSize: fileSize
            ))
        }
        try modelContext.save()
    }

    /// Whether this account has a download record for `bookId` at all.
    ///
    /// The record is what makes chapters, quizzes and the manifest for this book
    /// a download's footprint rather than the reader's own cache, so reclaiming
    /// storage asks this first.
    func hasDownloadRecord(bookId: String, userId: String) throws -> Bool {
        let rowId = CachedBookDownload.makeRowId(userId: userId, bookId: bookId)
        let desc = FetchDescriptor<CachedBookDownload>(predicate: #Predicate { $0.rowId == rowId })
        return try modelContext.fetchCount(desc) > 0
    }

    func segmentIds(bookId: String, userId: String) throws -> [String] {
        let desc = FetchDescriptor<CachedDownloadedSegment>(
            predicate: #Predicate { $0.bookId == bookId && $0.userId == userId }
        )
        return try modelContext.fetch(desc).map(\.segmentId)
    }
}
