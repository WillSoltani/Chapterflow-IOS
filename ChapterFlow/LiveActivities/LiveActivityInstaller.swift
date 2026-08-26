import EngagementFeature
import Foundation
import Persistence
import ReaderFeature

// MARK: - LiveActivityInstaller
//
// WP-LIVEACTIVITY-01. The one place the ActivityKit surfaces are attached to
// the feature packages that decide what may be claimed.
//
// Before this existed, `ReadingSessionActivityManager` and
// `StreakAtRiskActivityManager` had ZERO callers anywhere in the repository:
// two fully built premium surfaces that could never appear.

@MainActor
enum LiveActivityInstaller {

    /// Reconciles the lock screen with reality, then attaches the surfaces.
    ///
    /// Called once, from `ChapterFlowApp.init()`, before any feature can look
    /// for a surface. The order matters: anything still on the lock screen at
    /// launch was requested by a PREVIOUS run of this process, so no live
    /// session can confirm it and no account can be shown to still own it —
    /// including an account that has since been signed out or deleted, whose
    /// book title WP-ACCOUNT-02 identified this as the last place able to draw.
    /// It is withdrawn before anything new is attached.
    static func install() {
        ReadingSessionActivityManager.shared.endEverything()
        StreakAtRiskActivityManager.shared.endEverything()

        ReadingActivitySurface.shared.install(
            presenter: ReadingSessionActivityManager.shared,
            bookIdentity: { bookId in publishedBookIdentity(for: bookId) },
            streakAtRisk: { SharedStateReader().load().streakAtRisk }
        )
        StreakActivitySurface.shared.install(presenter: StreakAtRiskActivityManager.shared)
    }

    /// Names a book from the account's own published continue-reading card.
    ///
    /// This is the App Group snapshot the widgets already render, which means
    /// two things that matter here: it is this account's own state, and an
    /// account deletion erases and SEALS it (`SharedStateWriter.eraseSharedState`),
    /// so a deleted account cannot be named through this path afterwards.
    ///
    /// It answers for one book — the one the reader was last continuing. Any
    /// other book is `nil` here and is named by the reader's own manifest
    /// instead; if neither can name it, no claim is made at all.
    ///
    /// `nonisolated` because the surface reads it from whatever context is
    /// making the claim; `SharedStateReader` is a value over the thread-safe
    /// App Group `UserDefaults`, so there is no shared mutable state to isolate.
    private nonisolated static func publishedBookIdentity(
        for bookId: String
    ) -> ReadingActivityBookIdentity? {
        let snapshot = SharedStateReader().load()
        guard snapshot.continueBookId == bookId,
              let title = snapshot.continueBookTitle,
              !title.isEmpty else { return nil }
        return ReadingActivityBookIdentity(
            title: title,
            emoji: snapshot.continueBookCoverEmoji ?? "",
            color: snapshot.continueBookCoverColor ?? ""
        )
    }
}
