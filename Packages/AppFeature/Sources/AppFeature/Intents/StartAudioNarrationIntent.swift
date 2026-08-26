import AppIntents
import CoreKit

// MARK: - StartAudioNarrationIntent

/// Opens ChapterFlow's library so the user can choose audio in-app.
///
/// Continue-reading snapshots in the App Group are ownerless legacy state. Until
/// WP-ID-01B binds that state to an account, this intent deliberately opens the
/// neutral library and never turns that snapshot into an audio request — the
/// audio slot is explicitly cleared here so a stale request cannot ride along.
///
/// Same private-authority classification as ``StartDailyReadingIntent``: a
/// signed-out device gets sign-in with the route preserved, not a catalogue
/// standing in for the listening list the phrase named.
public struct StartAudioNarrationIntent: AppIntent {
    public static let title: LocalizedStringResource = "Browse audio in ChapterFlow"
    public static let description = IntentDescription(
        "Opens your library so you can choose a book to listen to.",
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
        return .result(dialog: "Opening your library. Select a book to listen to.")
    }
}
