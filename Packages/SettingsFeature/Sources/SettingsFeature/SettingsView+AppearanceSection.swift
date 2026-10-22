import SwiftUI
import DesignSystem
import Persistence

// MARK: - App appearance (OD-18, CL-171)

/// The device's app-appearance choice, as the root that applies it hands it
/// down (`AppRootView+Appearance.swift`). `nil` outside that root — a preview, a
/// host that applies no appearance — and then no Appearance control is drawn,
/// because a picker that changes nothing is not a control.
private struct AppAppearanceModeKey: EnvironmentKey {
    static var defaultValue: Binding<ThemeMode>? { nil }
}

public extension EnvironmentValues {
    /// The app-wide appearance (System, Light, Dark). Device-level: the same
    /// value before sign-in, for every account, and after sign-out.
    var appAppearanceMode: Binding<ThemeMode>? {
        get { self[AppAppearanceModeKey.self] }
        set { self[AppAppearanceModeKey.self] = newValue }
    }
}

/// System, Light or Dark for the whole app. Shown to guests and signed-in
/// readers alike; it reads and writes only the device-level value.
struct SettingsAppearanceSection: View {
    @Environment(\.appAppearanceMode) private var mode

    var body: some View {
        if let mode {
            Section {
                Picker("Appearance", selection: mode) {
                    ForEach(ThemeMode.allCases, id: \.self) { option in
                        Text(Self.label(for: option)).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.appearance")
                .accessibilityLabel("App appearance")
            } header: {
                Text("Appearance")
            } footer: {
                Text("Applies to the whole app on this device. The reader keeps its own Reader Theme.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    static func label(for mode: ThemeMode) -> LocalizedStringKey {
        switch mode {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
}

extension SettingsView {
    /// The signed-in form's Appearance section, the same one guests see.
    var appearanceSection: some View {
        SettingsAppearanceSection()
    }
}
