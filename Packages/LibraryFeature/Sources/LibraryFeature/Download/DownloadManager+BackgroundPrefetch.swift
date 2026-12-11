import CoreKit
import Foundation
import Persistence
import os

// MARK: - Background prefetch & resume

extension DownloadManager {

    // MARK: - Resume interrupted downloads

    /// Resumes any downloads that were interrupted (status `.downloading`).
    ///
    /// Called from a BGProcessing task. Processes one book at a time to stay
    /// within the limited CPU and network budget of background execution.
    /// Respects task cancellation between books.
    public func resumeInterruptedDownloads(userId: String) async {
        guard acceptsNewWork else { return }
        let bg = BackgroundStore(modelContainer: container)
        let bookIds = (try? await bg.interruptedDownloadBookIds(userId: userId)) ?? []
        guard !bookIds.isEmpty else { return }

        logger.info("BGSync: resuming \(bookIds.count) interrupted download(s)")
        for bookId in bookIds {
            if Task.isCancelled || !acceptsNewWork { break }
            for await event in await downloadBook(bookId: bookId, userId: userId) {
                if Task.isCancelled { break }
                if case .complete = event.phase { break }
                if case .failed = event.phase { break }
            }
        }
    }

    // MARK: - Prefetch next chapters

    /// Prefetches the next unread chapter for each in-progress book.
    ///
    /// Called from a BGProcessing task. Reads `CachedBookState` to determine
    /// which chapter the user is currently on, then downloads the following chapter
    /// if it isn't already cached. Skips books whose manifest isn't cached locally
    /// (the user hasn't opened them offline yet).
    ///
    /// Respects task cancellation between books.
    public func prefetchNextChapters(userId: String) async {
        _ = await prefetchNextChaptersTallied(userId: userId)
    }

    /// One BG prefetch pass, and what it came to. A refused chapter is skipped
    /// for this pass: never retried here, never compensated for by a request
    /// that would start the book, and logged only as part of one count-only
    /// line (invariant 41). Any other failure is a warning of its own.
    func prefetchNextChaptersTallied(userId: String) async -> BackgroundPrefetchTally {
        var tally = BackgroundPrefetchTally()
        guard acceptsNewWork else { return tally }
        let bg = BackgroundStore(modelContainer: container)
        let inProgress = (try? await bg.inProgressBookStates(userId: userId)) ?? []
        guard !inProgress.isEmpty else { return tally }

        logger.info("BGSync: prefetching next chapters for \(inProgress.count) book(s)")

        for entry in inProgress {
            if Task.isCancelled || !acceptsNewWork { break }
            switch await prefetchNextChapter(
                bookId: entry.bookId,
                currentChapterId: entry.currentChapterId,
                userId: userId,
                bg: bg
            ) {
            case .nothingToFetch: break
            case .prefetched: tally.prefetched += 1
            case .refused: tally.refused += 1
            case .failed: tally.failed += 1
            }
        }
        if tally.refused > 0 {
            logger.info("BGSync: prefetch skipped \(tally.refused) refused chapter(s)")
        }
        return tally
    }

    /// The refusal `error` stands for, logging a 400 once with no identifier: it
    /// is a client defect (invariant 42), not something the reader can fix.
    func readOnlyRefusal(_ error: any Error) -> DownloadRefusal? {
        let refusal = DownloadRefusal(readOnlyReadError: error)
        if refusal == .requestRejected {
            logger.error("Download: 1 read-only read rejected as invalid input")
        }
        return refusal
    }

    // MARK: - Private helpers

    private func prefetchNextChapter(
        bookId: String,
        currentChapterId: String,
        userId: String,
        bg: BackgroundStore
    ) async -> BackgroundPrefetchOutcome {
        guard acceptsNewWork, !Task.isCancelled else { return .nothingToFetch }
        // Need the manifest to map chapterId → number and find the next one.
        guard let manifest = try? await bg.cachedManifest(bookId: bookId, userId: userId),
              let currentIndex = manifest.chapters.firstIndex(where: { $0.chapterId == currentChapterId }),
              currentIndex + 1 < manifest.chapters.count else { return .nothingToFetch }

        let nextChapter = manifest.chapters[currentIndex + 1]

        // Skip if already cached.
        if (try? await bg.isChapterCached(
            bookId: bookId,
            chapterNumber: nextChapter.number,
            userId: userId
        )) == true { return .nothingToFetch }

        do {
            try await downloadChapter(
                bookId: bookId,
                chapterNumber: nextChapter.number,
                userId: userId,
                bg: bg
            )
            logger.info("BGSync: prefetched ch\(nextChapter.number) of \(bookId)")
            return .prefetched
        } catch is DownloadRefusal {
            // Counted by the caller's one count-only line.
            return .refused
        } catch {
            logger.warning("BGSync: prefetch failed for \(bookId) ch\(nextChapter.number): \(error)")
            return .failed
        }
    }
}

/// What one book's next-chapter prefetch came to.
enum BackgroundPrefetchOutcome: Sendable {
    /// No next chapter, no cached manifest, already cached, or the pass stopped.
    case nothingToFetch
    case prefetched
    /// The server refused the read-only read (``DownloadRefusal``): skipped.
    case refused
    case failed
}

/// The counts one BG prefetch pass ends with.
struct BackgroundPrefetchTally: Sendable, Equatable {
    var prefetched = 0
    var refused = 0
    var failed = 0
}

// MARK: - Refusals of the read-only read (H5, invariants 41-42)

/// Why the server refused a download's read-only chapter or quiz GET
/// (`prefetch=1`; backend `f6c776d` `_lib/ensure-book-started-core.ts:96-120`).
///
/// Each ends that download with what the reader can do, never as offline and
/// never retried by the app: the BG prefetch skips the chapter, and a run fails
/// once with this message. Nothing compensates by starting the book.
public enum DownloadRefusal: LocalizedError, Sendable, Equatable {
    /// 403 `book_not_started`: the account has no progress row for the book.
    case bookNotStarted
    /// 403 `book_not_unlocked`: a Free account that has not unlocked the book.
    case bookNotUnlocked
    /// 403 `chapter_locked`: past the account's unlocked chapter.
    case chapterLocked
    /// 400 `invalid_input` / `invalid_chapter`: the request itself was wrong, a
    /// client defect. Generic copy; the server's wording is not shown.
    case requestRejected

    /// The refusal `error` stands for, or `nil` when it is not one.
    ///
    /// `book_not_unlocked` is an `AppError.ForbiddenReason` (V5-19), so the typed
    /// reason is read as itself. Until the W8 backend deploy guarantees that code,
    /// a bare `.forbidden` on these two GETs is still read as `.bookNotUnlocked`:
    /// it has no other source here (backend `f6c776d`): `forbidden_origin` is
    /// checked for unsafe methods only (`_lib/http.ts:72-74`); `pro_required` is
    /// the audio route's (typed, and not a refusal here); the admin `forbidden`
    /// (`_lib/admin-auth.ts:12`) is not on these routes; `blocked` maps to
    /// `.server`; and the origin-verify 403 (`middleware.ts:110-114`) answers
    /// only a request that bypassed CloudFront, which the app never sends. That
    /// bare arm is removed only after the W8 deploy. `account_deleted` and
    /// `email_verification_required` keep their own handling, so they are not
    /// refusals here.
    init?(readOnlyReadError error: any Error) {
        guard let appError = error as? AppError else { return nil }
        switch appError.forbiddenReason {
        case .bookNotStarted?:
            self = .bookNotStarted
        case .chapterLocked?:
            self = .chapterLocked
        case .bookNotUnlocked?:
            self = .bookNotUnlocked
        case .emailVerificationRequired?, .accountDeleted?, .proRequired?, .bookNotAccessible?:
            // `book_not_accessible` is the Ask route's (V8-01), never these GETs'.
            return nil
        case nil:
            switch appError {
            case .forbidden: self = .bookNotUnlocked
            case .invalidInput: self = .requestRejected
            default: return nil
            }
        }
    }

    public var errorDescription: String? {
        switch self {
        case .bookNotStarted:
            return "Start reading this book first, then download it for offline reading."
        case .bookNotUnlocked:
            return "Unlock this book to download it for offline reading."
        case .chapterLocked:
            return "This chapter is locked, so it can't be downloaded yet."
        case .requestRejected:
            return "This book couldn't be downloaded."
        }
    }
}
