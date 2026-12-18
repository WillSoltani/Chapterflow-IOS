import SwiftUI
import Foundation

// MARK: - Type scale

/// How a surface's text size answers the reader's Dynamic Type setting.
///
/// `DynamicTypeSize` is inert on macOS — `L0` proves it on the host that runs
/// this lane rather than assuming it — so an accessibility size has to be
/// expressed as a **point size** to be reachable here at all. The point sizes
/// below are iOS's own values for the style at the default size and at
/// `accessibility5`, from Apple's published Dynamic Type table. They are a
/// platform constant, not a measurement of this app, and they are used only to
/// put the text at a size the reader can really reach; every assertion in the
/// suite is a *ratio* between two strings measured at the same point size, so
/// a few points either way cannot manufacture a pass.
enum LocalizationTypeScale: Sendable {
    case dynamic(style: String, defaultPoint: CGFloat, accessibility5Point: CGFloat, weight: Font.Weight)
    /// A point size fixed in source, which therefore does **not** answer
    /// Dynamic Type at all — how the widget accessories ship.
    case fixed(point: CGFloat, weight: Font.Weight)

    static let footnote = LocalizationTypeScale.dynamic(
        style: "footnote", defaultPoint: 13, accessibility5Point: 44, weight: .regular
    )
    static let body = LocalizationTypeScale.dynamic(
        style: "body", defaultPoint: 17, accessibility5Point: 53, weight: .regular
    )
    /// `.system(size: 13, weight: .semibold)`, as written in the widget source.
    static let widgetAccessory = LocalizationTypeScale.fixed(point: 13, weight: .semibold)

    /// Every size this surface is measured at, smallest first.
    var measurementPoints: [CGFloat] {
        switch self {
        case .dynamic(_, let base, let accessibility, _):
            return [base, accessibility]
        case .fixed(let point, _):
            return [point]
        }
    }

    func font(at point: CGFloat) -> Font {
        switch self {
        case .dynamic(_, _, _, let weight), .fixed(_, let weight):
            return .system(size: point, weight: weight)
        }
    }

    var label: String {
        switch self {
        case .dynamic(let style, _, _, _):
            return style
        case .fixed(let point, _):
            return "fixed \(point) pt"
        }
    }
}

// MARK: - Registered surface

/// One surface whose **visible** copy WP-L10N-02 changed, quoted from source in
/// both revisions so the layout question can be settled by measurement.
struct LocalizationLayoutSurface: Sendable {

    /// Where the `Text` that renders this copy is written.
    ///
    /// Usually the literal *is* the call site, so the modifier chain follows the
    /// literal. It is not always: copy produced by a `String`-returning helper is
    /// rendered by a `Text(someValue)` elsewhere in the file, and a chain read
    /// from the literal would inspect a `switch` body instead of a view. Round 4
    /// found the clipping check silently narrowed to three of its four surfaces
    /// for exactly that reason.
    enum RenderSite: Sendable {
        /// The literal is the `Text` argument.
        case atTheLiteral
        /// The expression that renders it, quoted from source. Must appear
        /// exactly once in the surface's file outside whole-line comments, or
        /// the check fails rather than guessing.
        case expression(String)
    }

    enum Container: Sendable {
        /// Text that is free to wrap inside `width` points, minus a measured
        /// leading icon. `width` is what the surface's own paddings leave on the
        /// narrowest iPhone this app supports.
        case wrapping(width: CGFloat, leadingIcon: String?)
        /// One line whose container width belongs to WidgetKit on a real
        /// device — UNEVALUABLE here (D2-RUNTIME-ENVIRONMENT), so the claim is
        /// bounded to "no wider than what already shipped".
        case singleLine
        /// No layout claim is made: the rendered characters are unchanged, which
        /// L2 proves.
        case notMeasured
    }

    let id: String
    let file: String
    /// The literal exactly as it appears in the file today.
    let shipped: String
    /// The literal exactly as it appeared at `d9f92d0`, or — where the base
    /// assembled its sentence from locals — the sentence it produced.
    let replaced: String
    /// Set when `replaced` is already a rendered sentence rather than a literal.
    let replacedIsRendered: Bool
    let scale: LocalizationTypeScale
    /// Scale the leading icon inherits (badge icons declare no font, so they
    /// take the environment font, which is `body`).
    let iconScale: LocalizationTypeScale
    let container: Container
    let renderSite: RenderSite
    /// Largest ratio of shipped-to-replaced room this surface may need once
    /// expanded, at `accessibility5`. Measured, then pinned — see
    /// `docs/LOCALIZATION.md` §7B for the recorded numbers.
    let allowance: Double
    let reason: String

    init(
        id: String,
        file: String,
        shipped: String,
        replaced: String,
        replacedIsRendered: Bool = false,
        scale: LocalizationTypeScale = .footnote,
        iconScale: LocalizationTypeScale = .body,
        container: Container = .notMeasured,
        renderSite: RenderSite = .atTheLiteral,
        allowance: Double = 1.0,
        reason: String = "rendering unchanged"
    ) {
        self.id = id
        self.file = file
        self.shipped = shipped
        self.replaced = replaced
        self.replacedIsRendered = replacedIsRendered
        self.scale = scale
        self.iconScale = iconScale
        self.container = container
        self.renderSite = renderSite
        self.allowance = allowance
        self.reason = reason
    }

    var renderedShipped: String { SourceCopy.rendered(shipped) }
    var renderedReplaced: String { replacedIsRendered ? replaced : SourceCopy.rendered(replaced) }

    /// The exact source text the clipping check anchors its modifier-chain read
    /// to — the `Text` the reader's copy passes through, not necessarily the
    /// place the literal is written.
    var renderAnchor: String {
        switch renderSite {
        case .atTheLiteral: return "Text(\"\(shipped)\")"
        case .expression(let expression): return expression
        }
    }

    func sourceContents() throws -> String {
        let url = try LocalizationLayoutRegister.repositoryRoot().appendingPathComponent(file)
        return try String(contentsOf: url, encoding: .utf8)
    }

    var isWrapping: Bool {
        if case .wrapping = container { return true }
        return false
    }

    /// Points left for the text after the surface's measured leading icon, at
    /// the same step of the type scale the text is being measured at.
    @MainActor
    func textWidth(total: CGFloat, icon: String?, step: Int) throws -> CGFloat {
        guard let icon else { return total }
        let points = iconScale.measurementPoints
        let iconPoint = points[min(step, points.count - 1)]
        return total - (try LayoutProbe.iconWidth(icon, font: iconScale.font(at: iconPoint)))
    }
}

// MARK: - Register

/// The exact inventory of visible copy WP-L10N-02 changed.
///
/// **Excluded, with reasons.** Accessibility labels (VoiceOver speaks them; they
/// have no layout), `Text` whose *type* changed with a byte-identical literal
/// (`SettingsView+SyncSection.syncPhaseLabel`), and `ProfileView.formatPoints`,
/// which replaced a hardcoded `%.1fk` with `.number.notation(.compactName)` —
/// a numeric abbreviation of the same glyph count carrying no translatable word.
///
/// **Widths.** `375` pt is the narrowest screen width among iPhones supported at
/// this app's iOS 18 deployment target (iPhone SE 2nd/3rd generation, iPhone 13
/// mini). Everything subtracted from it is read from the surface's own source:
/// the `ReviewsView` scroll stack's `.cfSpacing16` horizontal padding, each
/// badge's `.cfSpacing12` padding and `.cfSpacing8` `HStack` spacing. The
/// leading icon is not subtracted as a constant — it is measured at
/// `accessibility5`, where an SF Symbol is several times its default width.
enum LocalizationLayoutRegister {

    static let narrowestScreenWidth: CGFloat = 375
    /// 375 − 16×2 (scroll stack) − 12×2 (badge) − 8 (HStack spacing).
    static let reviewsBadgeWidth: CGFloat = 311
    /// 375 − 16×2 (scroll stack); the action section adds no padding of its own.
    static let reviewsFullWidth: CGFloat = 343

    // MARK: Copy whose rendering changed — measured

    static let lengthChanged: [LocalizationLayoutSurface] = [
        .init(
            id: "reviews.heldBadge",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsView.swift",
            shipped: #"This device still holds ^[\(model.heldGradeCount) grade](inflect: true) that couldn't be sent."#,
            replaced: #"\(model.heldGradeCount) grade\(model.heldGradeCount == 1 ? "" : "s") couldn't be sent. \(model.heldGradeCount == 1 ? "It's" : "They're") still saved here."#,
            container: .wrapping(
                width: reviewsBadgeWidth,
                leadingIcon: "exclamationmark.arrow.trianglehead.2.clockwise.rotate.90"
            ),
            allowance: 1.0,
            reason: "pronoun/verb agreement cannot be expressed in a catalog, so the sentence was "
                + "reworded around one counted noun"
        ),
        .init(
            id: "reviews.legacyHeldBadge",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsView.swift",
            shipped: #"This device still holds ^[\(model.legacyHeldGradeCount) review grade](inflect: true) from an earlier version. Without an account to match, none of it is sent."#,
            replaced: #"\(model.legacyHeldGradeCount) review grade\(model.legacyHeldGradeCount == 1 ? "" : "s") from an earlier version \(model.legacyHeldGradeCount == 1 ? "is" : "are") still on this device. \(model.legacyHeldGradeCount == 1 ? "It" : "They") can't be matched to an account, so \(model.legacyHeldGradeCount == 1 ? "it isn't" : "they aren't") sent."#,
            container: .wrapping(width: reviewsBadgeWidth, leadingIcon: "archivebox"),
            allowance: 1.0,
            reason: "four separate agreements collapsed into one counted noun"
        ),
        .init(
            id: "reviews.startBlockedMessage",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsView.swift",
            shipped: #"You've answered every card due today. ^[\(count) grade](inflect: true) still waiting to sync — the count above updates once the server has them."#,
            replaced: "You've answered every card due today. 88 grades are still waiting to sync — "
                + "the count above updates once the server has them.",
            replacedIsRendered: true,
            container: .wrapping(width: reviewsFullWidth, leadingIcon: nil),
            // The only surface here whose literal is not its call site: this
            // sentence is built by `copy(for:)` and reaches the reader through
            // `Text(message)` forty lines above. Anchoring the clipping check to
            // the literal read the `switch` body instead of the view, so that
            // check covered three of the four surfaces it named until round 4.
            renderSite: .expression("Text(message)"),
            allowance: 1.0,
            reason: "the base assembled this sentence from a local `grades` fragment; one whole "
                + "localizable sentence replaces it"
        ),
        .init(
            id: "session.doneWaitingToSync",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewSessionView.swift",
            shipped: #"^[\(model.pendingGradeCount) grade](inflect: true) still waiting to sync"#,
            replaced: #"\(model.pendingGradeCount) \(model.pendingGradeCount == 1 ? "grade is" : "grades are") still waiting to sync"#,
            container: .wrapping(width: narrowestScreenWidth, leadingIcon: nil),
            allowance: 1.0,
            reason: "verb agreement ('grade is'/'grades are') removed by rewording. The first "
                + "attempt here read \"This device still holds …\", which this guard measured at "
                + "2× the height at 13 pt and 1.5× at 44 pt bidi — two extra lines on a done state "
                + "that is a Spacer-balanced VStack, not a ScrollView. Shortened instead of "
                + "granted an allowance"
        ),
        .init(
            id: "app.extensionInboxBanner",
            file: "Packages/AppFeature/Sources/AppFeature/AppRootView+Banners.swift",
            shipped: #"^[\(summary.importedCount) capture](inflect: true) saved to ChapterFlow"#,
            replaced: #"\(count) items saved to Notebook"#,
            container: .singleLine,
            allowance: 1.26,
            reason: "registered by WP-L10N-02 as unchanged (the inflection rewrite of "
                + "\"N items saved to Notebook\" rendered identically). WP-EXT-02 replaced the "
                + "surface: the banner now reports what a drain of the extension outbox actually "
                + "measured, and its direct successor for the same state — captures reached the "
                + "account — names the destination the reader recognises instead of a Notebook "
                + "the capture never went to. Longer by four characters. Absolute fit is decided "
                + "by SwiftUI on a device: the pill is a top overlay that sizes to its content "
                + "and the label carries no clipping modifier, so expansion costs width and then "
                + "wraps (UNEVALUABLE here, D2-RUNTIME-ENVIRONMENT). What is measurable is the "
                + "growth against the copy it replaced: measured 1.255× accented and 1.244× bidi at "
                + "13 pt, 1.257× / 1.246× at 44 pt (accessibility5)"
        ),
        .init(
            id: "widget.streakAccessoryInline",
            file: "ChapterflowWidgets/StreakWidget.swift",
            shipped: #"^[\(snapshot.streakDays) day](inflect: true) streak ⚠️"#,
            replaced: #"\(snapshot.streakDays) \(snapshot.streakDays == 1 ? "day" : "day") streak\(snapshot.streakAtRisk ? " ⚠️" : "")"#,
            scale: .widgetAccessory,
            container: .singleLine,
            allowance: 1.09,
            reason: "both branches of the base ternary were \"day\", so this accessory read "
                + "\"12 day streak\" forever. The corrected plural is one grapheme wider: "
                + "measured 1.047× accented and 1.082× bidi at 13 pt. Absolute fit inside the "
                + "Lock Screen inline accessory is decided by WidgetKit on a device and is "
                + "UNEVALUABLE on this lane (D2-RUNTIME-ENVIRONMENT)"
        ),
    ]

    // MARK: Copy this package rewrote without changing what the reader sees

    static let unchanged: [LocalizationLayoutSurface] = [
        .init(
            id: "reviews.pendingBadge",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsView.swift",
            shipped: #"^[\(model.pendingGradeCount) grade](inflect: true) saved on this device, waiting to sync"#,
            replaced: #"\(model.pendingGradeCount) grade\(model.pendingGradeCount == 1 ? "" : "s") saved on this device, waiting to sync"#
        ),
        .init(
            id: "reviews.nothingToAnswerMessage",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsView.swift",
            shipped: "You've answered every card due today. The count above updates once we can "
                + "reach the server again.",
            replaced: "You've answered every card due today. The count above updates once we can "
                + "reach the server again.",
            replacedIsRendered: true
        ),
        .init(
            id: "session.doneReviewed",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewSessionView.swift",
            shipped: #"Reviewed ^[\(reviewed) card](inflect: true)"#,
            replaced: #"Reviewed \(reviewed) \(reviewed == 1 ? "card" : "cards")"#
        ),
        .init(
            id: "engagement.streakUnitLabel",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/Streak/StreakView.swift",
            shipped: "day streak",
            replaced: "day streak",
            replacedIsRendered: true
        ),
        .init(
            id: "engagement.dailyGoalHalfway",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/DailyGoal/DailyGoalState.swift",
            shipped: #"Halfway there — ^[\(minutesRemaining) more minute](inflect: true) to go."#,
            replaced: #"Halfway there — \(minutesRemaining) more minute\(minutesRemaining == 1 ? "" : "s") to go."#
        ),
        .init(
            id: "engagement.dailyGoalRemaining",
            file: "Packages/EngagementFeature/Sources/EngagementFeature/DailyGoal/DailyGoalState.swift",
            shipped: #"^[\(minutesRemaining) minute](inflect: true) to your \(goalMinutes)-minute goal."#,
            replaced: #"\(minutesRemaining) minute\(minutesRemaining == 1 ? "" : "s") to your \(goalMinutes)-minute goal."#
        ),
        .init(
            id: "reader.blockAnnotationBadge",
            file: "Packages/ReaderFeature/Sources/ReaderFeature/Views/Annotation/BlockAnnotationBadge.swift",
            shipped: #"^[\(count) highlight](inflect: true) in \(variantLabel) · \(toneLabel)"#,
            replaced: "88 highlights in 88 · 88",
            replacedIsRendered: true
        ),
        .init(
            id: "widget.streakAccessoryRectangular",
            file: "ChapterflowWidgets/StreakWidget.swift",
            shipped: #"^[\(snapshot.streakDays) day](inflect: true) streak"#,
            replaced: #"\(snapshot.streakDays) \(snapshot.streakDays == 1 ? "day" : "days") streak"#
        ),
        .init(
            id: "widget.reviewAccessoryRectangular",
            file: "ChapterflowWidgets/NextReviewWidget.swift",
            shipped: #"^[\(snapshot.dueReviewCount) card](inflect: true) due"#,
            replaced: #"\(snapshot.dueReviewCount) \(snapshot.dueReviewCount == 1 ? "card" : "cards") due"#
        ),
        .init(
            id: "widget.reviewAccessoryInline",
            file: "ChapterflowWidgets/NextReviewWidget.swift",
            shipped: #"^[\(count) review](inflect: true) due"#,
            replaced: #"\(count) review\(count == 1 ? "" : "s") due"#
        ),
        .init(
            id: "widget.reviewSmallDueLabel",
            file: "ChapterflowWidgets/NextReviewWidget.swift",
            shipped: #"^[\(n) card](inflect: true) due"#,
            replaced: #"\(n) cards due"#
        ),
    ]

    static var all: [LocalizationLayoutSurface] { lengthChanged + unchanged }

    // MARK: Repository root

    enum RegisterError: Error, CustomStringConvertible {
        case repositoryRootNotFound(String)

        var description: String {
            switch self {
            case .repositoryRootNotFound(let from):
                return "no AGENTS.md found walking up from \(from); the layout guard cannot reach "
                    + "the repository it claims to check"
            }
        }
    }

    static func repositoryRoot(from file: String = #filePath) throws -> URL {
        var url = URL(fileURLWithPath: file).deletingLastPathComponent()
        while url.path != "/" {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("AGENTS.md").path) {
                return url
            }
            url = url.deletingLastPathComponent()
        }
        throw RegisterError.repositoryRootNotFound(file)
    }
}
