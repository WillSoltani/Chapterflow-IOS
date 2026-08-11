import Foundation
import Models

// The chapter boundary: prefetch, auto-advance, and the one place this actor
// forms a playback intent of its own.
//
// Relocated from `AudioPlayer.swift` (at its 600-line budget) with behaviour
// unchanged. It sits next to the repository work it depends on: the prefetch is
// a plan lookup — a download first, the network second — so an auto-advance can
// cross a chapter boundary with the radio off.

extension AudioPlayer {

    // MARK: - Auto-advance

    /// Prefetches the next chapter's plan so auto-advance is seamless.
    /// Called by ``AudioPlayerModel`` after the current chapter loads successfully.
    public func prefetchNextChapter() async {
        guard acceptsSessionWork, let plan else { return }
        let generation = lifecycleGeneration
        let next = plan.chapterNumber + 1
        // A downloaded next chapter needs no fetch, so auto-advance keeps
        // working with the radio off instead of stopping at a chapter boundary.
        if let downloaded = remoteRepository.downloadedPlan(bookId: plan.bookId, chapterNumber: next) {
            nextChapterPlan = downloaded
            isNextChapterDownloaded = true
            return
        }
        do {
            let fetchedPlan = try await remoteRepository.fetchPlan(
                bookId: plan.bookId,
                chapterNumber: next
            )
            guard generation == lifecycleGeneration, !Task.isCancelled else { return }
            nextChapterPlan = fetchedPlan
            isNextChapterDownloaded = false
        } catch {
            if generation == lifecycleGeneration {
                nextChapterPlan = nil
                isNextChapterDownloaded = false
            }
        }
    }

    func handleChapterEnd() async {
        guard acceptsSessionWork, !chapterEndReported else { return }
        let generation = lifecycleGeneration
        chapterEndReported = true
        sleepTimerTask?.cancel()
        emit(.chapterEnded(bookId: currentBookId, chapterNumber: currentChapterNumber))

        // Auto-advance if next plan is ready.
        if let next = nextChapterPlan {
            plan = next
            currentChapterNumber = next.chapterNumber
            isCurrentChapterDownloaded = isNextChapterDownloaded
            chapterEndReported = false
            let hints = next.segments.map { $0.durationSeconds ?? 60.0 }
            timeline = AudioTimeline(durations: hints)
            await rebuildQueue(from: 0, localOffset: 0)
            guard generation == lifecycleGeneration, acceptsSessionWork else { return }
            // Carries the NEW chapter's resolved answer. Chapter 1 downloaded
            // and chapter 2 not is the ordinary case, and without this the
            // badge kept asserting offline playability across the boundary.
            emit(.planLoaded(next, timeline, downloaded: isCurrentChapterDownloaded))
            // `play()`, not `player.play()`. Starting the next chapter is a
            // playback intent this actor formed on its own, and the actor is the
            // sole authority for that intent: driving `AVQueuePlayer` directly
            // emitted no `.playingChanged(true)`, so the model kept a PARKED
            // accrual and a paused lock screen while audio played — every
            // auto-advanced chapter credited zero listening.
            play()
            // Schedule next-next prefetch so the chain continues.
            Task { await self.prefetchNextChapter() }
        } else {
            pause()
        }
    }

}
