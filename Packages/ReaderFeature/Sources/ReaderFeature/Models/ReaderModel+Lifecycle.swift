import Foundation
import CoreKit

// MARK: - Screen and scene lifecycle

/// The points at which ``ReaderModel`` must commit what the reader has earned.
///
/// Split out of `ReaderModel.swift` so the three exit paths sit together and the
/// orchestrator file stays within the file-length budget. They exist because the
/// reader's writes are debounced and the process does not always get to run
/// again:
///
/// | Exit | Delivered by | Covered | Reading time |
/// |---|---|---|---|
/// | Reader closed / dismissed | `onDisappear` | ``ReaderModel/onDisappear()`` | the final interval is posted live; what the server did not take goes to the outbox |
/// | App backgrounded, then force-quit or killed | `scenePhase == .background` | ``ReaderModel/onEnterBackground()`` | inside a background-task assertion (``readingBackgroundTask``), every claimed interval is written to the outbox **before** any request; one is then posted live under its row's key and the row retired on acceptance (CL-018) |
/// | Foreground crash / jetsam | nothing | not coverable from the client | what was measured since the last accepted report is lost |
///
/// Outside the account scope (signed out, A → B) no path transmits anything:
/// every claimed interval goes to account A's own outbox.
@MainActor
extension ReaderModel {

    /// Stops accruing reading time and fires the teardown writes: the reader's
    /// position, its accrued reading time, and the cursor advance.
    /// Call from `.onDisappear` on the hosting view.
    ///
    /// Safe to call more than once — SwiftUI can deliver `onDisappear` repeatedly
    /// for one presentation, and the reading time is reported exactly once
    /// regardless. All three writes are made to survive this model being released
    /// in the same teardown pass that delivered `onDisappear`.
    public func onDisappear() {
        // The sitting is over, so the claim it put on the lock screen is too.
        // Deliberately NOT in `commitPendingWork()`: `onEnterBackground()` owes
        // the same writes but is not an ending — the lock screen is exactly
        // where a backgrounded reading session should still be visible.
        //
        // A reader popped because the ACCOUNT went away is a different
        // withdrawal from one the user closed, and the surface is told which:
        // a scope that has stopped issuing tickets is a signed-out or deleted
        // account, and its Activity is not merely finished, it is disowned.
        session.endActivity(
            reason: (try? workPermit.begin()) != nil ? .sessionEnded : .scopeEnded
        )
        session.stopReporting()
        stopConnectivityWatch()
        scrollSaveTask?.cancel()
        loadTask?.cancel()
        bookStateTask?.cancel()
        recommendationTask?.cancel()
        navTask?.cancel()
        progressRefreshTask?.cancel()

        commitPendingWork()
    }

    /// Commits everything the reader owes, because the process may never run
    /// again. Call when the scene reaches `.background`.
    ///
    /// SwiftUI does not deliver `onDisappear` when a scene is backgrounded, and a
    /// backgrounded app can be force-quit from the app switcher — or killed by
    /// the system — with no further callback of any kind. The debounce task that
    /// normally writes the scroll position dies with the process, so the position
    /// is flushed synchronously here, the accrual window is banked and reported,
    /// and a pending chapter advance is sent. Without this, a scroll followed by a
    /// force quit inside the debounce window resumed at the previously flushed
    /// block and dropped the accrued reading time with it.
    ///
    /// The in-flight loads are deliberately *not* cancelled: the reader is still
    /// on screen and must be intact when the app returns to the foreground.
    ///
    /// Honest limit: this closes backgrounding and background force-quit. A crash
    /// or jetsam while the app is in the *foreground* still loses at most the
    /// current ``ReaderModel/scrollSaveDelay`` window, because nothing precedes it.
    ///
    /// Reading time takes the background order (CL-018): the assertion is begun
    /// first, then every claimed interval is made durable in the outbox, and
    /// only then does a request start — so a kill mid-POST loses nothing.
    public func onEnterBackground() {
        session.stopReporting()
        // Nothing may poll while the app is not on screen; the treatment is
        // re-read on the way back in, before the reader is visible again.
        stopConnectivityWatch()
        scrollSaveTask?.cancel()

        commitPendingWork(leavingForeground: true)
    }

    /// Where the background commit asks iOS for the time to finish — the
    /// AppFeature host injects `UIApplication`'s background tasks through
    /// `ReadingFlowView`. Defaults to no time, which leaves the commit durable
    /// first but unasserted (previews, tests, macOS).
    public var readingBackgroundTask: any ReadingBackgroundTask {
        get { session.backgroundTask }
        set { session.backgroundTask = newValue }
    }

    /// Resumes reading-time accrual after the scene returns to `.active`.
    ///
    /// A fresh window starts at *now*, so the time the app spent in the
    /// background is skipped rather than back-filled, and the window closed by
    /// ``onEnterBackground()`` is never reported twice (WP-READER-02 item 3b).
    /// Nothing resumes unless a chapter is actually on screen: a loading or
    /// failed reader must not accrue reading time.
    public func onEnterForeground() {
        // Connectivity is the first thing that can have changed while the app was
        // away, so the treatment resumes regardless of what the phase is.
        startConnectivityWatch()
        guard case .loaded(let controlsModel) = phase else { return }
        guard let ticket = try? workPermit.begin() else { return }
        session.start(ticket: ticket, chapterId: controlsModel.resolvedChapter.chapterId)
    }

    /// Writes through everything the reader has earned but not yet committed.
    ///
    /// Shared by every exit path, because they owe the same three writes and a
    /// path that forgot one is exactly how a reader loses their place.
    private func commitPendingWork(leavingForeground: Bool = false) {
        // No live session scope (signed out, or A → B): nothing may be
        // TRANSMITTED, because the write would be attributed to whoever is
        // signed in now.
        guard let ticket = try? workPermit.begin() else {
            // But measured reading time must still be answered for. `end(ticket:
            // nil)` takes the interval out of the accrual and routes it to
            // account A's OWN outbox, which drains when account A signs back in.
            // Returning here without this call is how a sign-out — or a reader
            // popped after one — silently deletes reading the user really did;
            // the controller's out-of-scope hand-off had no production caller
            // that could reach it, because `begin()` throws once the permit is
            // invalidated and every other exit path goes through here.
            //
            // The lock screen goes with it. WP-ACCOUNT-02 identified Live
            // Activities as the one remaining surface that could still be
            // drawing a signed-out — or deleted — account's book title, and a
            // scope that has stopped issuing tickets is exactly that account.
            session.endActivity(reason: .scopeEnded)
            session.end(ticket: nil, leavingForeground: leavingForeground)
            return
        }
        // Write the reader's place through synchronously. The debounce that keeps
        // fast scrolling off UserDefaults must not swallow the last position when
        // the screen — or the process — goes away inside the debounce window.
        flushPendingScrollPosition(ticket: ticket)
        session.end(ticket: ticket, leavingForeground: leavingForeground)

        if case .loaded(let controlsModel) = phase {
            patchCursorIfNeeded(
                chapterId: controlsModel.resolvedChapter.chapterId,
                ticket: ticket
            )
        }
    }
}
