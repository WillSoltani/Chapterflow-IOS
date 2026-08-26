import AppIntents
import CoreKit
import Foundation
import Persistence

// MARK: - ReadingFocusFilter

/// "Reading Focus" system filter — surfaces only reading content and suppresses
/// social features while a compatible Focus mode is active on the device.
///
/// Configure from: Settings → Focus → [Any Focus] → Add Filter → ChapterFlow.
/// The system calls `perform()` when the Focus activates or deactivates.
/// The main app reads the stored state via `AppModel.consumeFocusFilter()` on
/// each foreground activation.
///
/// ## Device-level, deliberately
///
/// The one key written here describes the **device's** Focus, not an account,
/// which is why WP-ACCOUNT-02 classifies it under
/// `AccountErasureExclusion.deviceLevelSettings`: an account deletion leaves it
/// alone because it was never that account's content. Keeping that
/// classification true means this intent must write that key and nothing else —
/// no account-scoped prefix, no `SharedStateKeys` value — or a purge would start
/// missing account data it believes it removed. `IntentSurfaceGuardTests` reads
/// this file and fails on any other write.
public struct ReadingFocusFilter: SetFocusFilterIntent {
    public static let title: LocalizedStringResource = "Reading Focus"
    public static let description = IntentDescription(
        "Filters ChapterFlow to show only reading content and suppresses social features while this Focus is active."
    )

    /// When `true`, the social (Profile) tab is replaced with a reading-only view
    /// and the notification badge is hidden. When `nil` the Focus is deactivating.
    @Parameter(title: "Suppress Social Features")
    public var suppressSocial: Bool?

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Suppress social features: \(\.$suppressSocial)")
    }

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "Reading Focus")
    }

    public func perform() async throws -> some IntentResult {
        let isActive = suppressSocial ?? false
        UserDefaults(suiteName: AppGroup.identifier)?
            .set(isActive, forKey: FocusFilterKeys.isReadingFocusActive)
        return .result()
    }
}

// MARK: - FocusFilterKeys

/// UserDefaults key namespace for Focus filter state stored in the App Group.
public enum FocusFilterKeys {
    public static let isReadingFocusActive = "focusFilter.isReadingFocusActive"
}
