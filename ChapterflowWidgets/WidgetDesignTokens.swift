import SwiftUI
import UIKit

// MARK: - Widget design tokens (CL-102)
//
// The ONE token-definition site for the ChapterflowWidgets target: every
// widget, control and Live Activity reads its colour, radius, spacing and type
// from here. The extension cannot link Packages/DesignSystem (RF4), so the
// values DesignSystem owns are mirrored, and
// Packages/Persistence/Tests/PersistenceTests/WidgetDesignTokenMirrorTests.swift
// compares the mirrored numbers with `Color+CF.swift` by source read.
//
// This is also the one file scripts/design-lint.sh exempts in this target, the
// same way it exempts DesignSystem: raw literals are allowed here and nowhere
// else in ChapterflowWidgets. Every font defined here is a text-style
// (Dynamic Type) font; a fixed point size is not allowed even here.

/// sRGB components of a mirrored colour, kept as numbers so the mirror test can
/// read them beside DesignSystem's `CFAccentRGB`.
struct WidgetRGB: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
}

enum WidgetPalette {
    /// Mirrors DesignSystem `Color.cfAccentLightRGB` (Color+CF.swift).
    static let accentLightRGB = WidgetRGB(red: 0.18, green: 0.40, blue: 0.82)
    /// Mirrors DesignSystem `Color.cfAccentDarkRGB` (Color+CF.swift).
    static let accentDarkRGB = WidgetRGB(red: 0.36, green: 0.54, blue: 0.90)
    /// Flame orange for streak indicators. Widget-only: DesignSystem has no
    /// flame token to mirror.
    static let flameRGB = WidgetRGB(red: 1.00, green: 0.45, blue: 0.15)

    /// The accent components for a colour scheme: light and dark resolve to
    /// DesignSystem's two values, never to one of them in both.
    static func accentRGB(isDark: Bool) -> WidgetRGB {
        isDark ? accentDarkRGB : accentLightRGB
    }
}

extension Color {
    /// Brand accent, scheme-adaptive like DesignSystem's `Color.cfAccent`: the
    /// trait collection WidgetKit and ActivityKit render with picks the light
    /// or the dark components.
    static let cfWidgetAccent = Color(uiColor: UIColor { traits in
        let rgb = WidgetPalette.accentRGB(isDark: traits.userInterfaceStyle == .dark)
        return UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
    })

    /// Flame orange for streak indicators.
    static let cfWidgetFlame = Color(
        red: WidgetPalette.flameRGB.red,
        green: WidgetPalette.flameRGB.green,
        blue: WidgetPalette.flameRGB.blue
    )
}

// MARK: - Corner radii

/// Widget-local corner radii. Proportional radii (`size * 0.14`) stay at their
/// call sites because they are geometry, not tokens.
enum WidgetRadius {
    /// A thin progress track.
    static let track: CGFloat = 2
    /// The book cover in a Dynamic Island expanded region.
    static let compactCover: CGFloat = 6
    /// The book cover on the Lock Screen presentation.
    static let cover: CGFloat = 8
    /// A Control Center tile (preview stand-in).
    static let tile: CGFloat = 16
}

// MARK: - Spacing

extension CGFloat {
    static let wS4: CGFloat = 4
    static let wS8: CGFloat = 8
    static let wS12: CGFloat = 12
    static let wS16: CGFloat = 16
}

// MARK: - Type (Dynamic Type text styles only)

extension Font {
    /// The count a small or medium widget leads with (streak days, due cards).
    /// Callers pair it with `.minimumScaleFactor` so it fits its family at
    /// large text sizes.
    static let widgetHeroNumeral = Font.system(.largeTitle, design: .rounded, weight: .bold)

    /// A count in the rounded numeral face at a text style.
    static func widgetNumeral(_ style: Font.TextStyle) -> Font {
        Font.system(style, design: .rounded, weight: .bold)
    }

    /// An elapsed or countdown timer: monospaced so the digits do not jitter
    /// as they tick.
    static func widgetTimer(_ style: Font.TextStyle) -> Font {
        Font.system(style, design: .monospaced, weight: .semibold)
    }
}
