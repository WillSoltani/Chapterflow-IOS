import Foundation
import SwiftUI
import Testing
@testable import DesignSystem

/// SPEC-VS-API conformance: the ratified `DESIGN_LANGUAGE_SPEC.md` token tables
/// are hardcoded here (mirroring the spec) and each is asserted to resolve to a
/// public `DesignSystem` API. A missing token is a compile failure in this
/// target (the strongest gap signal); a wrong mapping is a runtime failure.
/// This is the falsifiable acceptance for WP-DS-00 deliverable 7.
@Suite("Design spec token conformance")
struct SpecTokenConformanceTests {
    // MARK: Typography ramp (spec §Typography table)

    @Test("type ramp covers all 10 spec roles and maps 1:1 to Apple text styles")
    func typeRampMapping() {
        // (token, Apple text style) exactly as the spec table declares.
        let expected: [(CFTextStyle, Font.TextStyle)] = [
            (.display, .largeTitle),
            (.titleXL, .title),
            (.title, .title2),
            (.titleS, .title3),
            (.headline, .headline),
            (.body, .body),
            (.callout, .callout),
            (.subhead, .subheadline),
            (.footnote, .footnote),
            (.caption, .caption),
        ]
        #expect(CFTextStyle.allCases.count == expected.count)
        for (token, style) in expected {
            #expect(token.textStyle == style, "\(token) must map to \(style)")
            _ = token.font          // resolves
            _ = token.font(serif: true)
        }
    }

    @Test("display and reader roles expose a serif option")
    func serifOption() {
        // Serif is a distinct treatment, not identical to the sans default.
        #expect(CFTextStyle.display.font(serif: true) != CFTextStyle.display.font(serif: false))
    }

    // MARK: Space scale (spec §Spacing & layout)

    @Test("space scale exposes the 8 canonical inset values")
    func spaceScale() {
        let expected: [CGFloat] = [4, 8, 12, 16, 20, 24, 32, 48]
        #expect(Space.scale == expected)
        #expect(Space.xxs == 4)
        #expect(Space.xs == 8)
        #expect(Space.sm == 12)
        #expect(Space.md == 16)
        #expect(Space.lg == 20)
        #expect(Space.xl == 24)
        #expect(Space.xxl == 32)
        #expect(Space.xxxl == 48)
    }

    // MARK: Corner radius scale (spec §Materials, elevation, radius)

    @Test("corner radius scale is exactly 4/8/12/16 plus capsule")
    func radiusScale() {
        #expect(CFCornerRadius.badge == 4)
        #expect(CFCornerRadius.cover == 8)
        #expect(CFCornerRadius.control == 12)
        #expect(CFCornerRadius.card == 16)
        #expect(CFCornerRadius.fixedScale == [4, 8, 12, 16])
        // Capsule is a shape sentinel, not a fixed radius.
        #expect(CFCornerRadius.capsule.isInfinite)
    }

    // MARK: Single shadow token (spec §Materials, elevation, radius)

    @Test("single card shadow token = black 8% radius 8 y 2")
    func cardShadow() {
        let shadow = CFShadow.card
        #expect(shadow.opacity == 0.08)
        #expect(shadow.radius == 8)
        #expect(shadow.x == 0)
        #expect(shadow.y == 2)
    }

    // MARK: Color roles (spec §Color roles)

    @Test("every semantic color role resolves to a public token")
    func colorRoles() {
        // Referencing each proves the public API exists; a gap is a build break.
        _ = Color.cfSurfacePrimary
        _ = Color.cfSurfaceSecondary
        _ = Color.cfContentPrimary
        _ = Color.cfContentSecondary
        _ = Color.cfContentTertiary
        _ = Color.cfAccent
        _ = Color.cfStateSuccess
        _ = Color.cfStateWarning
        _ = Color.cfStateDanger
        // Elevated surfaces are materials, not opaque grays.
        _ = CFMaterial.elevated
    }

    @Test("accent clears WCAG 4.5:1 against systemBackground in both schemes")
    func accentContrast() {
        // WCAG relative luminance from sRGB components.
        func luminance(_ c: Color.CFAccentRGB) -> Double {
            func lin(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(c.red) + 0.7152 * lin(c.green) + 0.0722 * lin(c.blue)
        }
        func contrast(_ a: Double, _ b: Double) -> Double {
            (max(a, b) + 0.05) / (min(a, b) + 0.05)
        }
        // systemBackground: white in Light, black in Dark.
        let white = 1.0
        let black = 0.0
        let lightRatio = contrast(luminance(Color.cfAccentLightRGB), white)
        let darkRatio = contrast(luminance(Color.cfAccentDarkRGB), black)
        #expect(lightRatio >= 4.5, "Light accent contrast \(lightRatio) < 4.5:1")
        #expect(darkRatio >= 4.5, "Dark accent contrast \(darkRatio) < 4.5:1")
        // The two variants must actually differ (accent is not a fixed literal).
        #expect(Color.cfAccentLightRGB != Color.cfAccentDarkRGB)
    }

    /// Small text and links in the accent sit on grouped pages too, such as the
    /// purchase screen's footer.
    @Test("accent clears WCAG 4.5:1 on a grouped page in both schemes, sheets included")
    func accentContrastOnGroupedPages() {
        func luminance(_ rgb: [Double]) -> Double {
            let linear = rgb.map { $0 <= 0.03928 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        func contrast(_ accent: Color.CFAccentRGB, on page: [Double]) -> Double {
            let pair = [luminance([accent.red, accent.green, accent.blue]), luminance(page.map { $0 / 255 })]
            return (pair.max()! + 0.05) / (pair.min()! + 0.05)
        }
        // systemGroupedBackground: #F2F2F7 in Light; black in Dark, #1C1C1E in a sheet.
        #expect(contrast(Color.cfAccentLightRGB, on: [242, 242, 247]) >= 4.5)
        #expect(contrast(Color.cfAccentDarkRGB, on: [0, 0, 0]) >= 4.5)
        #expect(contrast(Color.cfAccentDarkRGB, on: [28, 28, 30]) >= 4.5)
    }

    // MARK: Motion (spec §Motion)

    @Test("motion tokens exist and Reduce Motion collapses to easeOut 0.2")
    func motionTokens() {
        #expect(Motion.standard == .spring(duration: 0.35, bounce: 0.15))
        #expect(Motion.quick == .easeOut(duration: 0.2))
        #expect(Motion.celebrate == .spring(duration: 0.5, bounce: 0.3))
        // Reduce Motion fallback collapses any curve to easeOut 0.2.
        #expect(Motion.resolved(Motion.standard, reduceMotion: true) == .easeOut(duration: 0.2))
        #expect(Motion.resolved(Motion.celebrate, reduceMotion: true) == .easeOut(duration: 0.2))
        #expect(Motion.resolved(Motion.standard, reduceMotion: false) == Motion.standard)
    }

    // MARK: Haptics (spec §Haptics table)

    @Test("haptics map covers the 7 spec events with the specified feedback")
    func hapticsMap() {
        let expected: [(Haptics, SensoryFeedback)] = [
            (.primaryConfirm, .impact(weight: .medium)),
            (.selection, .selection),
            (.quizCorrect, .success),
            (.quizIncorrect, .warning),   // never .error — learning app, not alarm
            (.milestone, .success),
            (.bookmarkPlaced, .impact(weight: .light)),
            (.destructiveConfirm, .warning),
        ]
        #expect(Haptics.allCases.count == expected.count)
        for (event, feedback) in expected {
            #expect(event.feedback == feedback, "\(event) must map to \(feedback)")
        }
        // Milestone has a light-impact follow-up at +120ms (spec table).
        #expect(Haptics.milestone.followUp?.delayMilliseconds == 120)
        #expect(Haptics.milestone.followUp?.feedback == .impact(weight: .light))
        // Non-sequenced events have no follow-up.
        #expect(Haptics.selection.followUp == nil)
    }
}
