import Foundation
import CoreKit
import Models

// MARK: - Durable reading progress

/// Position persistence, server-cursor advance, and adopting server progress
/// (including the contents it gates) for ``ReaderModel``.
///
/// Split out of `ReaderModel.swift` so the durability rules live together and
/// the orchestrator file stays within the file-length budget. Both writes obey
/// the same rule: a position or advance is only treated as committed once it is
/// applied or durably queued, and a transient failure retries rather than
/// discarding the reader's place (AGENTS §15).
@MainActor
extension ReaderModel {

    /// Writes any not-yet-persisted scroll position through to the repository.
    ///
    /// Synchronous and idempotent: the pending value is claimed before the write,
    /// so a flush racing the debounce timer cannot write the same position twice
    /// and cannot lose it either.
    func flushPendingScrollPosition(ticket: UInt64) {
        guard let blockIndex = pendingScrollBlockIndex else { return }
        pendingScrollBlockIndex = nil
        guard (try? workPermit.validate(ticket)) != nil else { return }
        repository.saveScrollPosition(
            bookId: bookId,
            chapterNumber: chapterNumber,
            blockIndex: blockIndex
        )
    }

    /// PATCHes the server cursor when the current chapter number exceeds
    /// the last patched value. Forward-only; never sends a lower number.
    ///
    /// The advance is recorded only once the write is confirmed. A failed PATCH
    /// leaves `lastPatchedChapterNumber` where it was, so the next chapter-end
    /// scroll (or close) retries instead of silently dropping the reader's place.
    /// Repeated scroll events coalesce onto the in-flight request rather than
    /// fanning out into duplicates, and a request that arrives mid-flight is
    /// replayed once the current one settles.
    func patchCursorIfNeeded(chapterId: String, ticket: UInt64? = nil) {
        guard chapterNumber > lastPatchedChapterNumber else { return }
        guard let ticket = ticket ?? (try? workPermit.begin()) else { return }
        guard cursorPatchTask == nil else {
            // One request is already in flight. Remember that another arrived so
            // it is honoured after the current one settles, instead of being
            // dropped — the whole point is that the advance is never lost.
            cursorPatchRequested = true
            return
        }
        startCursorPatch(chapterId: chapterId, ticket: ticket)
    }

    /// Runs one cursor PATCH to completion.
    ///
    /// The task captures `self` **strongly** on purpose. The most common way a
    /// chapter-end advance is sent is `onDisappear`, and SwiftUI releases the
    /// reader's `@State` model in the same teardown pass that delivers it — a
    /// weak capture resolves to `nil` on exactly the exit path that matters, and
    /// the reader's cross-device place never moves. The retain ends when the
    /// request settles, so it cannot leak.
    private func startCursorPatch(chapterId: String, ticket: UInt64) {
        cursorPatchRequested = false
        let bId = bookId
        let repo = repository
        let target = chapterNumber
        cursorPatchTask = Task { @MainActor [self] in
            guard (try? self.workPermit.validate(ticket)) != nil else {
                self.cursorPatchTask = nil
                return
            }
            var committed = false
            do {
                try await repo.patchBookCursor(bookId: bId, chapterId: chapterId)
                committed = true
            } catch {
                // Neither applied nor durably queued — see
                // `LiveReaderRepository.patchBookCursor`, which only throws once
                // the write could not even be persisted for later convergence.
            }
            self.cursorPatchTask = nil
            // The advance either landed or was queued for later convergence. Both
            // are honest outcomes, and which one happened is what the offline
            // treatment reports — re-read the outbox now rather than leaving a
            // queued advance invisible until the next poll.
            self.refreshQueuedWritesSoon()
            if committed {
                self.cursorPatchRequested = false
                try? self.workPermit.commit(ticket) {
                    self.lastPatchedChapterNumber = target
                }
            } else if self.cursorPatchRequested {
                self.patchCursorIfNeeded(chapterId: chapterId, ticket: ticket)
            }
        }
    }

    // MARK: - Server progress and the contents

    /// Adopts server-confirmed progress; never lowers the confirmed forward cursor.
    func adoptServerProgress(_ progress: BookProgress, ticket: UInt64) throws {
        try workPermit.commit(ticket) {
            serverCursorChapterNumber = progress.currentChapterNumber
            lastPatchedChapterNumber = max(lastPatchedChapterNumber, progress.currentChapterNumber)
            // Knowledge-complete comes from server progress (never computed client-side).
            isKnowledgeComplete = progress.completedChapters.contains(chapterNumber)
        }
    }

    /// Best-effort fetch of `BookManifest` to populate the in-reader ToC.
    ///
    /// Creates and wires `navModel` when the manifest loads. Failures are
    /// silently swallowed — the ToC is optional chrome; the reader still works.
    func fetchNavModel(progress: BookProgress, ticket: UInt64) {
        navTask?.cancel()
        let bId = bookId
        let repo = repository
        let chapterNum = chapterNumber
        navTask = Task { [weak self] in
            guard let self else { return }
            guard let manifest = try? await repo.getBookManifest(bookId: bId) else { return }
            guard !Task.isCancelled else { return }
            let model = ChapterNavModel(
                manifest: manifest,
                progress: progress,
                currentChapterNumber: chapterNum
            )
            try? self.workPermit.commit(ticket) {
                model.onNavigateToChapter = self.onNavigateToChapter
                self.navModel = model
            }
            // The manifest is also where this book's real name comes from.
            self.nameReadingActivityBook(manifest)
        }
    }

    /// Re-reads this book's server progress after a server-graded pass, from the
    /// side-effect-free `GET /book/me/progress` and never a chapter GET (which
    /// runs `ensureUserBookStarted`), so Next and the contents rows unlock from
    /// server data alone. Unknown (no row, an error) adopts nothing.
    ///
    /// Ticketed and cancelled with the screen: a late answer never lands on a
    /// reader that has been torn down or replaced by another chapter's.
    public func refreshServerProgress() {
        guard let ticket = try? workPermit.begin() else { return }
        progressRefreshTask?.cancel()
        let bId = bookId
        let repo = repository
        progressRefreshTask = Task { [weak self] in
            guard let report = try? await repo.fetchBookProgress(bookId: bId) else { return }
            guard let self, !Task.isCancelled else { return }
            try? self.adoptServerProgress(report, ticket: ticket)
            try? self.workPermit.commit(ticket) {
                self.navModel?.adoptServerProgress(report)
            }
        }
    }
}
