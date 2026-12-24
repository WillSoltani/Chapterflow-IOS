import SwiftUI
import DesignSystem

// MARK: - Chrome that floats over the page

/// What the reader's floating chrome — ``ReaderToolbar`` and ``ChapterEndCTA`` —
/// has in common.
enum ReaderFloatingChrome {
    /// The largest text size the floating chrome grows to. It covers the page
    /// and takes the touches that land on it, so above this size there was
    /// almost no page left to read, scroll or swipe on: at AX5 the toolbar left
    /// 41 pt of it, with its own labels cut short. The page has no such limit.
    static let largestTextSize = DynamicTypeSize.accessibility1
}

// MARK: - Where a tap landed

/// The three bands a tap on the reading surface can land in
/// (DESIGN_LANGUAGE_SPEC §Reader: *"chrome … hides on scroll-down / tap-center,
/// returns on scroll-up / tap"*).
///
/// A pure function of one x coordinate and one width, so the rule can be graded
/// without a rendered view and without a device — which is the only way a
/// gesture rule ever stays graded.
public enum ReaderTapZone: Equatable, CaseIterable, Sendable {
    case leading
    case center
    case trailing

    /// The centre band's share of the column's width.
    ///
    /// Half. The two side bands are a quarter each, which is a shade over
    /// 97 pt on a 390 pt column — comfortably past the 44 pt minimum target and
    /// still narrow enough that the centre is what a thumb resting mid-page
    /// actually hits. Tighten it and immersion becomes a control you have to aim
    /// for; widen it and the side bands stop being reachable.
    public static let centerFraction: CGFloat = 0.5

    /// Which band `x` falls in, for a column of `width`.
    ///
    /// A non-positive width has no bands to divide: it answers ``center``,
    /// because the failure mode that matters is a tap that does nothing at all,
    /// and the centre action is the one every state can perform (it either
    /// enters immersion or leaves it).
    public static func zone(atX x: CGFloat, width: CGFloat) -> ReaderTapZone {
        guard width > 0 else { return .center }
        let side = width * (1 - centerFraction) / 2
        if x < side { return .leading }
        if x > width - side { return .trailing }
        return .center
    }
}

// MARK: - What a tap does

/// What the reading surface does with a tap — the whole rule, in one place, as
/// a value.
///
/// Before WP-READER-03 a tap **anywhere** toggled the toolbar and nothing else,
/// so the reader's immersion (`isFocusModeActive`, which is what hides the
/// navigation bar and the status bar) was reachable only from a button inside
/// the very chrome it hides. The spec asks for tap-centre.
public enum ReaderTapAction: Equatable, Sendable {
    /// Enter or leave immersion: all chrome, including the navigation and
    /// status bars.
    case toggleChrome
    /// Show or hide the reading toolbar only, leaving the navigation bar alone.
    case toggleToolbar

    /// The action for a tap in `zone`, given whether chrome is currently hidden.
    ///
    /// One rule that is not about zones at all comes first: **while chrome is
    /// hidden, every tap brings it back.** A reader who has hidden the chrome
    /// has no visible control left, so a side tap that merely toggled a toolbar
    /// nobody can see would be a tap that appears to do nothing — and there
    /// would be no way out of immersion except to guess where the centre is.
    public static func action(for zone: ReaderTapZone, chromeHidden: Bool) -> ReaderTapAction {
        guard !chromeHidden else { return .toggleChrome }
        switch zone {
        case .center: return .toggleChrome
        case .leading, .trailing: return .toggleToolbar
        }
    }
}

// MARK: - Motion

/// The reader's chrome and highlight-wash motion, resolved against Reduce
/// Motion — the one place either curve is chosen.
///
/// Both are stated as values rather than applied inline so the Reduce Motion
/// branch is assertable without rendering anything, which is what
/// DESIGN_LANGUAGE_SPEC §Conformance asks of every named transition.
enum ReaderMotion {

    /// Chrome appearing and disappearing. `easeOut 0.2` — the spec's curve for
    /// a state/opacity change, and already the Reduce Motion fallback, so this
    /// one is the same either way and says so.
    static func chrome(reduceMotion: Bool) -> Animation {
        Motion.resolved(Motion.quick, reduceMotion: reduceMotion)
    }

    /// The citation highlight wash. A spring normally — the wash is the app
    /// answering "you are here", and it should arrive with some weight —
    /// collapsing to the cross-fade curve under Reduce Motion.
    static func wash(reduceMotion: Bool) -> Animation {
        Motion.resolved(Motion.standard, reduceMotion: reduceMotion)
    }

    /// The wash as a `Transaction`, which is what a caller applies and therefore
    /// what a test should grade.
    ///
    /// `disablesAnimations` stays `false` in both branches deliberately: Reduce
    /// Motion means *cross-fade instead of movement*, not *no transition*. A
    /// wash that snapped on and off would be a flash, which is worse for the
    /// people the setting exists for than the fade it replaces.
    static func washTransaction(reduceMotion: Bool) -> Transaction {
        var transaction = Transaction(animation: wash(reduceMotion: reduceMotion))
        transaction.disablesAnimations = false
        return transaction
    }

    /// The wash's transition. Under Reduce Motion it is a pure cross-fade; the
    /// standard path scales the tint in very slightly so the landing reads as
    /// arriving rather than as appearing.
    static func washTransition(reduceMotion: Bool) -> AnyTransition {
        reduceMotion
            ? .opacity
            : .opacity.combined(with: .scale(scale: 0.98))
    }
}
