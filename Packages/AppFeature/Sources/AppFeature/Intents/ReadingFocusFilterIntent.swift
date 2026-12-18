import Foundation

// MARK: - FocusFilterKeys

/// UserDefaults key namespace for the device's Reading Focus flag in the App Group.
///
/// ## No Focus filter ships (CL-106)
///
/// This file used to declare `ReadingFocusFilter`, a `SetFocusFilterIntent` whose
/// copy promised that ChapterFlow would narrow what it shows and hide its social
/// side while a Focus was on. Nothing in the app ever did either: no view read
/// the flag it wrote, and the overlay meant to show it was never mounted. A filter
/// listed under Settings → Focus that changes nothing is itself a false claim, so
/// the intent is gone and the app's App Intents metadata offers no Focus filter
/// (`scripts/verify-app-intents-metadata.sh` fails if one returns;
/// `IntentRouteContractTests.readingFocusClaimsOnlyPerformedBehaviour` fails on
/// the old copy).
///
/// The key stays because `AppModel.consumeFocusFilter()` still mirrors it on every
/// activation, and because an install that ran the old filter may hold a value.
/// It describes the **device's** Focus, never an account, which is why
/// WP-ACCOUNT-02 classifies it under `AccountErasureExclusion.deviceLevelSettings`
/// (`AppGroupErasureContractTests`). Nothing in this app writes it now.
public enum FocusFilterKeys {
    public static let isReadingFocusActive = "focusFilter.isReadingFocusActive"
}
