import Foundation
import Models

// MARK: - Billable plan fetches (CL-083)
//
// `GET …/audio?mode=plan` is BILLABLE: the deployed route generates and caches
// ElevenLabs narration on demand. Every plan GET this actor makes on its own is
// spent on the listener's behalf, so two rules hold here:
//
// 1. The next chapter is bought only once the listener has shown real intent —
//    they have played at least half of the chapter, or reached its last minute.
//    A downloaded next chapter needs no network and is exempt.
// 2. No automatic path — prefetch, expiry recovery, the prefetch chained after
//    an auto-advance — sends a second plan GET for the same (book, chapter)
//    within 60 s. Only an explicit user action (Listen, Try again: both reach
//    `loadChapter`; Download: the download manager) goes around the cap.
//
// Pinned by `AudioBillableFetchTests` with a counting repository.

/// The 60 s per-(book, chapter) cap on automatic plan GETs.
struct AudioPlanFetchCap: Sendable {

    struct Key: Hashable, Sendable {
        let bookId: String
        let chapterNumber: Int
    }

    /// How long an automatic plan GET blocks the next one for the same chapter.
    static let window: TimeInterval = 60

    private var lastAutomaticFetch: [Key: Date] = [:]
    /// Chapters whose automatic refresh failed: nothing automatic refetches them
    /// again until the listener asks (CL-084, invariant 18).
    private var exhausted: Set<Key> = []

    /// Records an automatic GET for `key` at `now` and answers whether it may
    /// be sent.
    mutating func admitAutomatic(_ key: Key, at now: Date) -> Bool {
        guard !exhausted.contains(key) else { return false }
        if let last = lastAutomaticFetch[key], now.timeIntervalSince(last) < Self.window {
            return false
        }
        lastAutomaticFetch[key] = now
        return true
    }

    /// A failed automatic refresh: no further automatic GET for `key`.
    mutating func exhaust(_ key: Key) {
        exhausted.insert(key)
    }

    /// An explicit request for `key` (Listen, Try again) re-opens it.
    mutating func noteExplicitRequest(_ key: Key) {
        exhausted.remove(key)
    }
}

/// An automatic plan GET the cap refused. Never shown: callers translate it.
struct AutomaticPlanFetchRefused: Error {}

extension AudioPlayer {

    /// Share of the chapter the listener must have played before the next
    /// chapter's plan is bought.
    static let prefetchListenedFraction = 0.5
    /// …or how close to the end they must be, whichever comes first.
    static let prefetchTailSeconds = 60.0

    /// Whether the position in the loaded chapter shows real listening intent:
    /// at least half of the timeline, or within its last 60 s. A chapter no
    /// longer than a minute uses the half-way mark alone, so a short chapter
    /// does not buy the next one the moment it loads.
    var hasEarnedNextChapterPrefetch: Bool {
        let total = timeline.totalDuration
        guard total > 0 else { return false }
        let half = total * Self.prefetchListenedFraction
        let tailStart = total - Self.prefetchTailSeconds
        let threshold = tailStart > 0 ? Swift.min(half, tailStart) : half
        return currentGlobalTime >= threshold
    }

    /// Fetches a plan on an AUTOMATIC path, through the 60 s cap.
    ///
    /// - Throws: ``AutomaticPlanFetchRefused`` when the cap refuses, without
    ///   touching the network; otherwise whatever the repository throws.
    func fetchPlanAutomatically(bookId: String, chapterNumber: Int) async throws -> AudioNarrationPlan {
        let key = AudioPlanFetchCap.Key(bookId: bookId, chapterNumber: chapterNumber)
        guard planFetchCap.admitAutomatic(key, at: now()) else {
            throw AutomaticPlanFetchRefused()
        }
        return try await remoteRepository.fetchPlan(bookId: bookId, chapterNumber: chapterNumber)
    }

    /// Starts the next chapter's prefetch once per chapter, the first time the
    /// periodic time observer sees the listener past the threshold.
    func startNextChapterPrefetchIfEarned() {
        guard acceptsSessionWork, let plan, hasEarnedNextChapterPrefetch else { return }
        let key = AudioPlanFetchCap.Key(bookId: plan.bookId, chapterNumber: plan.chapterNumber)
        guard nextChapterPrefetchStartedFor != key else { return }
        nextChapterPrefetchStartedFor = key
        Task { await self.prefetchNextChapter() }
    }

    // MARK: - Next-chapter prefetch
    //
    // Relocated from `AudioPlayer+RepositoryWork.swift` and gated (CL-083).

    /// Prefetches the next chapter's plan so auto-advance is seamless.
    ///
    /// Called by ``AudioPlayerModel`` after a chapter loads, after an
    /// auto-advance, and by the time observer once the listener has earned it.
    /// The download owner is asked first, on the same rule as `loadChapter`
    /// (WP-AUDIO-OFFLINE-01): a downloaded next chapter is queued from the
    /// device with no request at all, at any point in the chapter. Only a
    /// streamed next chapter waits for ``hasEarnedNextChapterPrefetch`` and goes
    /// through the automatic cap.
    public func prefetchNextChapter() async {
        guard acceptsSessionWork, let plan else { return }
        let generation = lifecycleGeneration
        let next = plan.chapterNumber + 1
        if let held = nextChapterPlan {
            // Already holding THIS chapter's successor: nothing to buy.
            if held.bookId == plan.bookId, held.chapterNumber == next { return }
            // A plan for any other chapter is not "the next one" any more (an
            // auto-advance just consumed it, or another chapter was loaded), and
            // the boundary must not advance into it.
            nextChapterPlan = nil
            nextChapterMediaTypes = [:]
        }
        let availability = await downloadedAudio(bookId: plan.bookId, chapterNumber: next)
        guard generation == lifecycleGeneration, !Task.isCancelled,
              self.plan?.bookId == plan.bookId, self.plan?.chapterNumber == plan.chapterNumber
        else { return }
        if case .playable(let downloaded) = availability {
            nextChapterPlan = downloaded.plan
            nextChapterMediaTypes = downloaded.mediaTypes
            return
        }
        guard hasEarnedNextChapterPrefetch else { return }
        nextChapterPrefetchStartedFor = AudioPlanFetchCap.Key(
            bookId: plan.bookId, chapterNumber: plan.chapterNumber
        )
        do {
            let fetchedPlan = try await fetchPlanAutomatically(bookId: plan.bookId, chapterNumber: next)
            guard generation == lifecycleGeneration, !Task.isCancelled else { return }
            nextChapterPlan = fetchedPlan
            nextChapterMediaTypes = [:]
        } catch {
            if generation == lifecycleGeneration {
                nextChapterPlan = nil
                nextChapterMediaTypes = [:]
            }
        }
    }
}
