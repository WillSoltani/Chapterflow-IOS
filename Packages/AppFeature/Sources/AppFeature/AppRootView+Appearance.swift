import SwiftUI
import Persistence
import SettingsFeature

// MARK: - App appearance at the ready root (OD-18, CL-171)

/// The device's appearance store: one instance for the process, unprefixed, so
/// guests and every account read and write the same device-level value
/// (`AppPreferences.themeMode`, stored under `AppPreferences.deviceThemeModeKey`).
@MainActor
enum DeviceAppearance {
    static let store = AppPreferences()
}

/// Applies the saved app appearance (System, Light, Dark) once, at the ready
/// root, and hands the Settings Appearance control its binding.
///
/// - Light and Dark force that scheme on every screen under the root, sheets
///   and full-screen covers included: `preferredColorScheme` set here applies to
///   the root's window, and a presentation with no preference of its own takes
///   the window's.
/// - The one exception is the reader page under a non-System Reader Theme: the
///   reader's cover sets its own scheme (`ReadingAppearance.readerAppearance`),
///   which applies to that presentation, and screens outside the reader show
///   the app appearance again once it closes.
/// - System sets no preference, so the device's scheme shows.
///
/// A change applies at once: the modifier reads the observable store, so
/// writing it re-renders the root without rebuilding the graph. It survives
/// relaunch because the store reads the saved value back.
///
/// Screens shown before the root is ready (bootstrap, protected-data wait,
/// configuration and storage failures) are outside this modifier and follow
/// the device's scheme.
struct AppAppearanceModifier: ViewModifier {
    let store: AppPreferences

    /// The scheme the root forces: `nil` for System.
    var resolvedColorScheme: ColorScheme? {
        Self.colorScheme(for: store.themeMode)
    }

    static func colorScheme(for mode: ThemeMode) -> ColorScheme? {
        switch mode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    func body(content: Content) -> some View {
        content
            .environment(\.appAppearanceMode, Binding(
                get: { store.themeMode },
                set: { store.themeMode = $0 }
            ))
            .preferredColorScheme(resolvedColorScheme)
    }
}

extension View {
    /// Applies the device's saved app appearance. Mounted once, on the ready
    /// root in `ConfiguredAppRootView`.
    func appAppearance(_ store: AppPreferences = DeviceAppearance.store) -> some View {
        modifier(AppAppearanceModifier(store: store))
    }
}

// MARK: - Export leftovers, once per launch (CR2-…-12, invariant 23)

extension View {
    /// Starts the once-per-launch sweep of data-export files any account left
    /// behind when the process ended before a share sheet closed. Mounted once,
    /// on the ready root in `ConfiguredAppRootView`, so it runs at every launch
    /// that reaches the app, whichever account (or none) is signed in. The sweep
    /// runs off the main actor and keeps any file this launch writes.
    func exportLeftoverSweep(_ sweep: SettingsExportLaunchSweep = .shared) -> some View {
        task { sweep.startOnce() }
    }
}
