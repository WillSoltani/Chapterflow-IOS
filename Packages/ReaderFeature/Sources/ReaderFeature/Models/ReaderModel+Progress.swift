import Foundation
import CoreKit

// MARK: - Durable reading progress

/// Position persistence and server-cursor advance for ``ReaderModel``.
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
}
