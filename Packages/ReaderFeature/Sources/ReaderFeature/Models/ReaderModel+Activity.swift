import DesignSystem
import Foundation
import Models

// MARK: - Lock-screen claim for the reading session
//
// WP-LIVEACTIVITY-01. `ReadingSessionActivityManager` and its two Activity
// definitions shipped fully built with zero callers, so the premium surface
// existed and never appeared. This is the wiring, and it is deliberately thin:
// the reader tells the hook what a claim MAY say and when the sitting is over,
// and nothing else. The session itself is still owned end-to-end by
// ``ReadingSessionController`` (WP-READTIME-01).

@MainActor
extension ReaderModel {

    /// Lets a lock-screen claim be made for this chapter, and says what it may
    /// state.
    ///
    /// Called once the chapter is really on screen — never from `load()`, and
    /// never from a failed or still-loading reader. An Activity is a claim that
    /// the reader is reading; a screen that has not yet resolved a chapter is
    /// not evidence of that.
    ///
    /// The progress closure holds this model WEAKLY. The hook lives on the
    /// session controller, which outlives the view in every teardown path the
    /// reader has, and a claim is allowed to survive that; the reader's own
    /// state is not.
    func attachReadingActivity(chapter: ResolvedChapter) {
        let hook = session.activityHook
            ?? ReadingActivityHook(surface: session.activitySurface)
        hook.chapterProgress = { [weak self] in self?.readPercent ?? 0 }
        session.activityHook = hook
        session.activitySubject = ReadingActivityHook.Subject(
            bookId: bookId,
            book: session.activitySubject?.book,
            chapterNumber: chapter.number,
            chapterTitle: chapter.title
        )
    }

    /// Tells the claim what this book is actually called.
    ///
    /// The reader fetches the manifest for its table of contents, and the
    /// manifest is the authoritative name and cover for the book being read —
    /// better than the App Group card, which names the book the account was
    /// LAST continuing and is silent about any other. It arrives after the
    /// session opened, so a claim that could not be made for want of a name is
    /// offered once more here. A claim that already exists is unaffected: an
    /// ActivityKit attribute cannot change after the request, and a second
    /// Activity for one sitting is exactly what the hook refuses.
    ///
    /// Re-checks the account scope. The manifest is fetched on a task that
    /// outlives the fetch it was started for, so it can land after a sign-out or
    /// an account deletion — and this is the one path that can OPEN a claim
    /// rather than close one. A claim made here for a scope that has stopped
    /// issuing tickets would put a signed-out account's book title on the lock
    /// screen, which is the exact failure the rest of this wiring exists to
    /// prevent.
    func nameReadingActivityBook(_ manifest: BookManifest) {
        guard (try? workPermit.begin()) != nil else { return }
        guard var subject = session.activitySubject, subject.bookId == manifest.bookId else {
            return
        }
        subject.book = ReadingActivityBookIdentity(
            title: manifest.title,
            emoji: manifest.cover?.emoji ?? "",
            color: CFCoverPalette.hex(serverHex: manifest.cover?.color, bookId: manifest.bookId) ?? ""
        )
        session.activitySubject = subject
        session.refreshActivityClaim()
    }
}
