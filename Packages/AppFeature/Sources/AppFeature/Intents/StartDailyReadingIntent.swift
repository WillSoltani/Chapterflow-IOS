import AppIntents
import CoreKit

// MARK: - StartDailyReadingIntent

/// Opens ChapterFlow at the reader's own library index.
///
/// The intent deliberately opens the neutral library and never reads the App
/// Group continue-reading snapshot, so it cannot replay one account's book into
/// another scope — which is why ``IntentRoute`` carries no identity at all.
/// (WP-ID-01B gave that snapshot an owner stamp; only the Continue Reading
/// quick action reads it, through `SharedStateReader.loadOwned()`.)
///
/// The phrase names *my* library, so the route is private authority: on a
/// signed-out device it is preserved and replayed after sign-in rather than
/// answered with the public catalogue (``AppRouter``).
public struct StartDailyReadingIntent: AppIntent {
    public static let title: LocalizedStringResource = "Open my ChapterFlow library"
    public static let description = IntentDescription(
        "Opens your ChapterFlow library without using an unverified reading position.",
        categoryName: "Reading"
    )
    public static let openAppWhenRun = true

    public init() {}

    @MainActor
    static func prepareNeutralLibraryNavigation(in store: IntentActionStore) {
        store.pendingAudioPlay = nil
        store.pendingRoute = .personalLibrary
    }

    public func perform() async throws -> some IntentResult {
        await MainActor.run {
            Self.prepareNeutralLibraryNavigation(in: IntentStoreScope.current)
        }
        // Says only what it is about to do. Nothing account-derived is spoken,
        // so a locked or signed-out device hears the same sentence as an open
        // one (`IntentSurfaceGuardTests`).
        return .result(dialog: "Opening your library.")
    }
}
