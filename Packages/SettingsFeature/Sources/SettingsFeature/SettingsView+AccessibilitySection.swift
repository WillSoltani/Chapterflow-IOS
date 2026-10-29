import SwiftUI
import DesignSystem
import Persistence

// MARK: - Accessibility (CL-170, OD-18)
//
// Small on purpose. One control, whose effect is real and pinned: the reader's
// line spacing, the value `ReadingAppearance(preferences:)` reads for every
// prose block. The rest are read-only rows that show what iOS says right now —
// each read from the environment when the section renders, never a stored or
// assumed value — so a reader can see what ChapterFlow is following.

/// The reader's line-spacing steps. The same three values the reader's own
/// appearance panel offers, so a choice made here shows as selected there.
public enum ReaderLineSpacingChoice: Double, CaseIterable, Sendable {
    case compact = 2
    case normal = 6
    case spacious = 11

    /// The step nearest a stored spacing, so a value set elsewhere still
    /// selects the closest step instead of none.
    static func nearest(to spacing: Double) -> ReaderLineSpacingChoice {
        allCases.min { abs($0.rawValue - spacing) < abs($1.rawValue - spacing) } ?? .normal
    }

    var label: LocalizedStringKey {
        switch self {
        case .compact: return "Compact"
        case .normal: return "Normal"
        case .spacious: return "Spacious"
        }
    }
}

/// What the read-only rows say, computed from the values the environment holds
/// at render time.
enum AccessibilityStatusText {

    static func textSize(_ size: DynamicTypeSize) -> String {
        switch size {
        case .xSmall: return String(localized: "Extra Small")
        case .small: return String(localized: "Small")
        case .medium: return String(localized: "Medium")
        case .large: return String(localized: "Large (Default)")
        case .xLarge: return String(localized: "Extra Large")
        case .xxLarge: return String(localized: "Extra Extra Large")
        case .xxxLarge: return String(localized: "Extra Extra Extra Large")
        case .accessibility1: return String(localized: "Accessibility 1")
        case .accessibility2: return String(localized: "Accessibility 2")
        case .accessibility3: return String(localized: "Accessibility 3")
        case .accessibility4: return String(localized: "Accessibility 4")
        case .accessibility5: return String(localized: "Accessibility 5")
        @unknown default: return String(localized: "Custom")
        }
    }

    static func onOff(_ isOn: Bool) -> String {
        isOn ? String(localized: "On") : String(localized: "Off")
    }
}

/// The Accessibility section of signed-in Settings.
struct SettingsAccessibilitySection: View {
    /// This account's preferences; `nil` (no account model) hides the control.
    let preferences: AppPreferences?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Environment(\.legibilityWeight) private var legibilityWeight

    var body: some View {
        Section {
            if let preferences {
                Picker("Reader Line Spacing", selection: Self.lineSpacingBinding(preferences)) {
                    ForEach(ReaderLineSpacingChoice.allCases, id: \.self) { choice in
                        Text(choice.label).tag(choice)
                    }
                }
                .accessibilityIdentifier("settings.accessibility.lineSpacing")
            }

            statusRow("Text Size", value: AccessibilityStatusText.textSize(dynamicTypeSize))
            statusRow("Bold Text", value: AccessibilityStatusText.onOff(legibilityWeight == .bold))
            statusRow("Reduce Motion", value: AccessibilityStatusText.onOff(reduceMotion))
            statusRow("VoiceOver", value: AccessibilityStatusText.onOff(voiceOverEnabled))
        } header: {
            Text("Accessibility")
        } footer: {
            Text("ChapterFlow follows these iOS settings. Change them in the Settings app under Accessibility.")
                .foregroundStyle(.secondary)
        }
    }

    private func statusRow(_ title: LocalizedStringKey, value: String) -> some View {
        LabeledContent(title) {
            Text(value)
                .foregroundStyle(Color.cfSecondaryLabel)
        }
        .accessibilityElement(children: .combine)
    }

    /// The line-spacing control's binding: it reads and writes the reader's
    /// own preference, which the reader applies to every prose block.
    static func lineSpacingBinding(_ preferences: AppPreferences) -> Binding<ReaderLineSpacingChoice> {
        Binding(
            get: { ReaderLineSpacingChoice.nearest(to: preferences.readerLineSpacing) },
            set: { preferences.readerLineSpacing = $0.rawValue }
        )
    }
}

extension SettingsView {
    /// The signed-in form's Accessibility section.
    var accessibilitySection: some View {
        SettingsAccessibilitySection(preferences: settingsModel?.preferences)
    }
}
