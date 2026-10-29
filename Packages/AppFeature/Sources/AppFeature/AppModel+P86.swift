import Foundation
import CoreKit
import Persistence

// MARK: - P8.6: Quick Actions + Focus flag

extension AppModel {

    // MARK: - Quick Actions

    /// Routes a pending Home-screen quick action, which `QuickActionSceneDelegate`
    /// wrote into ``QuickActionBridge`` from the scene that received it.
    ///
    /// Called on the activation seam — `startRootServices()` for the cold launch
    /// and the `scenePhase` `.active` branch for every foreground — and
    /// consume-and-clear, so each tap routes exactly once.
    public func consumeQuickAction() {
        consumeQuickAction(from: .shared, snapshot: SharedStateReader())
    }

    /// Each declared item opens what its title names (Invariant 18):
    ///
    /// - **Continue Reading** opens the continue book's chapter only when the App
    ///   Group snapshot is provably the active scope's own (``SharedStateReader/loadOwned()``,
    ///   whose owner stamp must name the signed-in account) and names a book and a
    ///   chapter. In every other case — signed out, a scope not yet active, a
    ///   snapshot written by another account or by none — it opens the reader's
    ///   own library, behind sign-in when needed. It never guesses a book.
    /// - **Reviews** opens reviews.
    ///
    /// A type the bridge does not declare is never stored, so nothing else routes.
    func consumeQuickAction(from bridge: QuickActionBridge, snapshot reader: SharedStateReader) {
        guard let type = bridge.takePendingShortcutType() else { return }
        switch type {
        case QuickActionBridge.ShortcutType.continueReading:
            if let chapter = ownedContinueReadingChapter(from: reader) {
                handle(deepLink: chapter)
            } else {
                handle(intentRoute: .personalLibrary)
            }
        case QuickActionBridge.ShortcutType.reviews:
            handle(deepLink: .review)
        default:
            break
        }
    }

    /// The continue-reading chapter, when the snapshot proves it belongs to the
    /// account whose scope is active now; `nil` otherwise.
    ///
    /// The owner is compared with the ACTIVE scope's account, not only with the
    /// published identity: a published fingerprint that outlived its scope must
    /// not open one reader's book for another.
    func ownedContinueReadingChapter(from reader: SharedStateReader) -> DeepLink? {
        guard hasActiveMatchingSessionScope,
              let subject = environment.session.currentIdentity?.subject else { return nil }
        let owner = SharedSnapshotOwnership.owned(
            accountFingerprint: AccountFingerprint.of(accountSubject: subject)
        )
        guard reader.ownership() == owner,
              let snapshot = reader.loadOwned(),
              reader.ownership() == owner,
              let bookId = snapshot.continueBookId, !bookId.isEmpty,
              let chapter = snapshot.continueChapterNumber, chapter > 0 else { return nil }
        return .chapter(bookId: bookId, chapter: chapter)
    }

    // MARK: - Focus flag

    /// Mirrors the device-level `FocusFilterKeys.isReadingFocusActive` flag into
    /// `isReadingFocusActive` on every activation.
    ///
    /// No ChapterFlow Focus filter ships (CL-106), so nothing in this app writes
    /// the flag any more and it reads `false` unless an earlier build left a value.
    /// No view reads `isReadingFocusActive` either; both are listed for
    /// W6-RELEASE-HYGIENE's dead-code pass.
    public func consumeFocusFilter() {
        let isActive = UserDefaults(suiteName: AppGroup.identifier)?
            .bool(forKey: FocusFilterKeys.isReadingFocusActive) ?? false
        isReadingFocusActive = isActive
    }
}
