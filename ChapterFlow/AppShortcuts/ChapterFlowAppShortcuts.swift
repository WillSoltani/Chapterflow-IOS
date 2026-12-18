//
//  ChapterFlowAppShortcuts.swift
//  ChapterFlow
//

import AppIntents
import AppFeature

// MARK: - ChapterFlowAppShortcuts (CR1-release-binary-hygiene-02)

/// ChapterFlow's App Shortcuts: the Siri phrases and Spotlight tiles for the
/// three navigating intents AppFeature declares.
///
/// It lives in the APP target because that is the only place Xcode extracts an
/// `AppShortcutsProvider` into the app's own `Metadata.appintents`. While it
/// lived in the AppFeature package, the package's metadata listed three shortcuts
/// and the built app listed none (`autoShortcuts = []`), so no phrase reached
/// Siri or Spotlight; an `AppIntentsPackage` conformance on both sides did not
/// change that (the app's extraction merges a static package's actions, never
/// its shortcuts). `scripts/verify-app-intents-metadata.sh` reads the built
/// Debug and Release products and fails unless the app lists exactly three.
///
/// The phrases are literals because extraction reads them at compile time.
/// `IntentDonationManager.update()` (AppFeature, called from
/// `AppModel.startRootServices()`) finds this type by its runtime name,
/// `ChapterFlow.ChapterFlowAppShortcuts`; `DonatedAppShortcutTests` pins that
/// name and this file's three shortcuts.
struct ChapterFlowAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartDailyReadingIntent(),
            phrases: [
                "Open my library in \(.applicationName)",
                "Browse my books in \(.applicationName)",
            ],
            shortTitle: "Open Library",
            systemImageName: "book.fill"
        )
        AppShortcut(
            intent: StartReviewIntent(),
            phrases: [
                "Review now with \(.applicationName)",
                "Start my reviews in \(.applicationName)",
                "Do my reviews in \(.applicationName)",
            ],
            shortTitle: "Review Now",
            systemImageName: "star.fill"
        )
        AppShortcut(
            intent: StartAudioNarrationIntent(),
            phrases: [
                "Browse audio in \(.applicationName)",
                "Open audio books in \(.applicationName)",
            ],
            shortTitle: "Browse Audio",
            systemImageName: "headphones"
        )
    }
}
