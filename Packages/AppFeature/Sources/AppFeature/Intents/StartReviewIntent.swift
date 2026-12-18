import AppIntents
import CoreKit

// MARK: - StartReviewIntent

/// "Review now" — navigates to the spaced-repetition reviews tab.
///
/// Reviews are private authority, so on a signed-out device the typed route is
/// preserved and the sign-in gate is raised; it replays exactly once when the
/// matching account's scope opens (``AppRouter/replayPendingNavigationRequest``).
public struct StartReviewIntent: AppIntent {
    public static let title: LocalizedStringResource = "Review now"
    public static let description = IntentDescription(
        "Opens a spaced-repetition review session in ChapterFlow.",
        categoryName: "Reviews"
    )
    public static let openAppWhenRun = true

    public init() {}

    @MainActor
    static func prepareReviewNavigation(in store: IntentActionStore) {
        store.pendingAudioPlay = nil
        store.pendingRoute = .reviews
    }

    public func perform() async throws -> some IntentResult {
        await MainActor.run {
            Self.prepareReviewNavigation(in: IntentStoreScope.current)
        }
        // No count, no book title, no due-card content: the number of reviews
        // waiting is account-private and Siri may be speaking to a locked room.
        return .result(dialog: "Opening your review session.")
    }
}
