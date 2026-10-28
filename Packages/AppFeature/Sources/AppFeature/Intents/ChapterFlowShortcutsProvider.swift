import AppIntents
import SwiftUI
import DesignSystem

// MARK: - IntentDonationManager

/// Re-registers ChapterFlow's App Shortcuts with the system. Idempotent — safe
/// to call on every launch (`AppModel.startRootServices()` does).
///
/// The shipping `AppShortcutsProvider` is `ChapterFlowAppShortcuts` in the app
/// target (`ChapterFlow/AppShortcuts/ChapterFlowAppShortcuts.swift`): Xcode
/// extracts App Shortcuts into the app's metadata only from there
/// (CR1-release-binary-hygiene-02). This package cannot name a type of the
/// module that links it, so it finds the provider by its mangled type name and
/// does nothing when that name resolves to no provider (a host without the app
/// target, such as `swift test`). `DonatedAppShortcutTests` pins the lookup
/// against a provider of its own; `scripts/verify-app-intents-metadata.sh` fails
/// unless the BUILT app's `autoShortcutProviderMangledName` equals this name.
public enum IntentDonationManager {
    /// `ChapterFlow.ChapterFlowAppShortcuts`, mangled (the runtime resolves only
    /// the mangled form of a non-standard-library type).
    static let shippingProviderMangledName = "11ChapterFlow0aB12AppShortcutsV"

    @MainActor
    public static func update() {
        guard let provider = shippingProvider() else { return }
        refreshParameters(of: provider)
    }

    /// The App Shortcuts provider with this mangled name in this process, if any.
    static func shippingProvider(
        mangledName: String = shippingProviderMangledName
    ) -> (any AppShortcutsProvider.Type)? {
        _typeByName(mangledName) as? any AppShortcutsProvider.Type
    }

    @MainActor
    private static func refreshParameters<Provider: AppShortcutsProvider>(of provider: Provider.Type) {
        Provider.updateAppShortcutParameters()
    }
}

// MARK: - Preview

/// Design-review aid: shows the three App Shortcut tiles `ChapterFlowAppShortcuts`
/// ships, so icons and titles can be checked without launching the Shortcuts app.
private struct ShortcutsPreviewView: View {
    private struct ShortcutTile: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String
        let icon: String
        let accent: Color
    }

    private let tiles: [ShortcutTile] = [
        .init(title: "Open Library", subtitle: "Opens your ChapterFlow library",
              icon: "book.fill", accent: .cfAccent),
        .init(title: "Review Now", subtitle: "Opens a spaced-repetition review session",
              icon: "star.fill", accent: .yellow),
        .init(title: "Browse Audio", subtitle: "Opens your library to choose audio",
              icon: "headphones", accent: .purple),
    ]

    var body: some View {
        NavigationStack {
            List(tiles) { tile in
                HStack(spacing: .cfSpacing12) {
                    Image(systemName: tile.icon)
                        .font(.title2)
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(tile.accent, in: RoundedRectangle(cornerRadius: .cfRadius8))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tile.title)
                            .font(.cfBody)
                        Text(tile.subtitle)
                            .font(.cfFootnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }
            .navigationTitle("ChapterFlow Shortcuts")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            #endif
        }
    }
}

#Preview("Shortcuts — light") {
    ShortcutsPreviewView()
}

#Preview("Shortcuts — dark") {
    ShortcutsPreviewView()
        .preferredColorScheme(.dark)
}

#Preview("Shortcuts — XXL type") {
    ShortcutsPreviewView()
        .dynamicTypeSize(.accessibility3)
}
