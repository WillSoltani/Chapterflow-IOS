import Foundation

// MARK: - Download-specific endpoint extensions
//
// These endpoints exist separately from Endpoint.swift to keep that file
// under the 600-line cap.  All four are used by DownloadManager at download
// time; they MUST NOT be used for normal online reads (use the originals instead).
//
// The chapter and quiz factories send the routes' read-only mode, `prefetch=1`
// (H5; W1-BE-NOTEBOOK, backend `f6c776d` `_lib/ensure-book-started-core.ts:131-143`):
// a download or a background prefetch is not reading, so it must never call
// `ensureUserBookStarted` — no cursor move, no `lastOpenedAt`, no free slot, no
// start. These two are the ONLY place the flag is set, and the reader's own opens
// (`Endpoints.getChapter`, `Endpoints.getQuiz`) never carry it, so the server still
// records the reading the reader did (pinned by `DownloadPrefetchModeTests`). The
// deployed server (`ef6f6a7ee`) ignores the parameter, so the no-cursor-move
// guarantee starts at the W8 backend deploy. The read-only mode refuses with 403
// `book_not_started`, `book_not_unlocked` or `chapter_locked` instead of starting the
// book (`DownloadRefusal` reads them).

public extension Endpoints {

    /// The read-only mode's one spelling: `1` (absent, `0` and `false` select the
    /// recording mode; any other value is a 400 `invalid_input`).
    static let downloadPrefetchQuery = [URLQueryItem(name: "prefetch", value: "1")]

    /// Re-fetches the book manifest to get the current chapter list.
    /// Called once per `downloadBook` to seed the download plan.
    static func getManifestForDownload(bookId: String) -> Endpoint {
        Endpoint(method: .get, path: "/book/books/\(bookId.pathSegment)", requiresAuth: false)
    }

    /// Fetches full chapter content (all depth variants + tones) for offline
    /// storage, in the read-only mode.
    /// The server always returns `contentVariants` for all variants so a single
    /// request captures everything needed for variant-switching offline.
    static func getChapterForDownload(bookId: String, chapterNumber: Int) -> Endpoint {
        Endpoint(
            method: .get,
            path: "/book/books/\(bookId.pathSegment)/chapters/\(chapterNumber)",
            query: downloadPrefetchQuery,
            requiresAuth: true
        )
    }

    /// Fetches the chapter quiz for offline storage, in the read-only mode.
    static func getQuizForDownload(bookId: String, chapterNumber: Int) -> Endpoint {
        Endpoint(
            method: .get,
            path: "/book/books/\(bookId.pathSegment)/chapters/\(chapterNumber)/quiz",
            query: downloadPrefetchQuery,
            requiresAuth: true
        )
    }

    /// Re-fetches the audio narration plan to get fresh presigned segment URLs.
    ///
    /// Presigned URLs expire after a short window; this endpoint MUST be called
    /// immediately before downloading that chapter's audio segments — never cache
    /// the presigned URLs across sessions or resume attempts.
    ///
    /// CONTRACT: this is the same `GET …/audio?mode=plan` route as
    /// ``Endpoints/getAudioPlan(bookId:chapterNumber:)`` and it returns the RAW
    /// `AudioNarrationPlan` (audio/route.ts:549), with no `{ plan: … }` envelope.
    /// Its one production consumer — `DownloadManager+Orchestration` — decodes
    /// `AudioNarrationPlan` directly (ledger `audio-plan.get` [response_envelope],
    /// closed; pinned by `DownloadDeployedPlanTests`). The route is BILLABLE: it
    /// renders narration on demand.
    static func getAudioPlanFreshURLs(bookId: String, chapterNumber: Int) -> Endpoint {
        Endpoint(
            method: .get,
            path: "/book/books/\(bookId.pathSegment)/chapters/\(chapterNumber)/audio",
            query: [URLQueryItem(name: "mode", value: "plan")],
            requiresAuth: true
        )
    }
}
