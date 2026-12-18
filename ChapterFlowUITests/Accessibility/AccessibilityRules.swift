import XCTest

/// One thing a certified surface got wrong, named precisely enough to route.
///
/// A finding is never "this screen has an accessibility problem". It carries the
/// surface, the rule that failed, the element it failed on and the measured
/// values, because the package's job is to hand a defect to the package that
/// owns the source — not to fix it here.
struct AXFinding: Equatable, CustomStringConvertible {
    let surface: String
    let rule: AXRule
    let element: String
    let detail: String

    var ledgerKey: String { "\(surface)|\(rule.rawValue)|\(element)" }

    var description: String {
        "[\(surface)] \(rule.rawValue) — \(element): \(detail)"
    }
}

/// The rules the matrix certifies. Each one states an expectation a VoiceOver,
/// Switch Control or low-vision user depends on, and each one is proved to fail
/// on a defect by ``AccessibilityRuleSelfTests``.
enum AXRule: String, CaseIterable {
    /// A control VoiceOver would announce as nothing at all.
    case unlabelledControl = "unlabelled-control"
    /// A control that announces machinery — an SF Symbol name or a test
    /// identifier — instead of what it does.
    case machineLabel = "machine-label"
    /// A control whose whole purpose is to report a state or position, with no
    /// value to report. A toggle that does not announce its state, or a progress
    /// control that does not announce where it is.
    case statelessValue = "stateless-value"
    /// A mutually-exclusive group of controls whose current choice is not
    /// announced: no member reports itself selected, or more than one does.
    /// The `stateless-value` rule cannot see this — every one of these controls
    /// is a `Button`, and it announces its state through the selected trait.
    case unannouncedSelection = "unannounced-selection"
    /// A declared selection group the capture could not measure, because a
    /// member it names is not on the surface. Reported rather than skipped: a
    /// declaration that quietly stopped matching would certify nothing while
    /// looking exactly like a group that passed.
    case unmeasurableSelectionGroup = "unmeasurable-selection-group"
    /// A touch target below the 44×44-point minimum.
    case undersizedTarget = "undersized-target"
    /// An element clipped off the side of the screen — the Dynamic Type failure
    /// that hides a control rather than shrinking it.
    case horizontallyClipped = "horizontally-clipped"
    /// An element collapsed to nothing while still being announced.
    case collapsedElement = "collapsed-element"
    /// Accessibility order disagreeing with reading order, so VoiceOver walks
    /// the surface in an order the eye does not.
    case focusOrderInversion = "focus-order-inversion"
    /// A control that was certified at the default type size and is gone at AX5.
    case controlLostAtLargeType = "control-lost-at-large-type"
}

/// The rule engine.
///
/// Pure functions of a captured ``AXNode`` tree: no `XCUIApplication`, no
/// waiting, no I/O. Everything that makes the matrix a *matrix* rather than a
/// pile of assertions lives here, and all of it is exercised without a
/// simulator by ``AccessibilityRuleSelfTests``.
enum AccessibilityRules {

    /// Geometry tolerance, in points. Layout arithmetic lands fractions of a
    /// point off; nothing a user can see is smaller than this.
    static let epsilon: CGFloat = 0.5

    /// Apple's minimum comfortable touch target (AGENTS §14).
    static let minimumTargetSide: CGFloat = 44

    /// Evaluates every rule against one captured surface.
    ///
    /// - Parameters:
    ///   - root: the captured tree. Its frame is the bound "on screen" is
    ///     measured against, so a surface captured from the application element
    ///     is measured against the device, not against a guess.
    ///   - surface: the certified surface's name, carried into every finding.
    static func evaluate(_ root: AXNode, surface: String) -> [AXFinding] {
        let all = root.flattened
        var findings: [AXFinding] = []
        findings += unlabelledControls(all, surface: surface)
        findings += machineLabels(all, surface: surface)
        findings += statelessValues(all, surface: surface)
        findings += selectionGroups(root, surface: surface)
        findings += undersizedTargets(root, surface: surface)
        findings += clipped(root, surface: surface)
        findings += collapsed(all, surface: surface)
        findings += focusOrder(root, surface: surface)
        return findings
    }

    // MARK: - No control is invisible to VoiceOver

    static func unlabelledControls(_ nodes: [AXNode], surface: String) -> [AXFinding] {
        nodes.compactMap { node in
            guard node.isInteractive, node.isEnabled else { return nil }
            guard announcedName(of: node).isEmpty else { return nil }
            // A control whose own name is empty is still announced if it wraps
            // labelled content — VoiceOver reads the subtree. Only a control
            // with nothing at all underneath it is silent.
            guard node.flattened.allSatisfy({ announcedName(of: $0).isEmpty }) else { return nil }
            return AXFinding(
                surface: surface,
                rule: .unlabelledControl,
                element: node.key,
                detail: "an enabled \(AXNode.name(for: node.type)) at "
                    + rect(node.frame) + " has no label, value or placeholder, "
                    + "and nothing underneath it does either — VoiceOver announces nothing"
            )
        }
    }

    /// What VoiceOver has to work with for this node alone.
    static func announcedName(of node: AXNode) -> String {
        for candidate in [node.label, node.value, node.placeholder]
        where !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return candidate
        }
        return ""
    }

    // MARK: - Labels describe what the control does

    static func machineLabels(_ nodes: [AXNode], surface: String) -> [AXFinding] {
        nodes.compactMap { node in
            guard node.isInteractive else { return nil }
            let label = node.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let kind = machineLabelKind(label) else { return nil }
            return AXFinding(
                surface: surface,
                rule: .machineLabel,
                element: node.key,
                detail: "a \(AXNode.name(for: node.type)) announces \"\(label)\", "
                    + "which is \(kind), not what the control does"
            )
        }
    }

    /// Classifies a label that names machinery rather than meaning, or `nil`
    /// when the label is human.
    ///
    /// Both shapes are real regressions rather than hypotheticals: an
    /// `Image(systemName:)` inside a `Button` with no `accessibilityLabel`
    /// announces the SF Symbol name, and an `accessibilityIdentifier` applied
    /// where a label was meant announces the test hook.
    static func machineLabelKind(_ label: String) -> String? {
        guard !label.isEmpty, !label.contains(" ") else { return nil }
        if isMachineSegmented(label, separator: ".") { return "an SF Symbol name" }
        if isMachineSegmented(label, separator: "-") { return "a test identifier" }
        return nil
    }

    private static func isMachineSegmented(_ label: String, separator: Character) -> Bool {
        let segments = label.split(separator: separator, omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return false }
        // Every segment must be machine-shaped (lowercase letters and digits),
        // and at least two must be words — so "1.5x" and "3-4" stay human.
        let machineShaped = segments.allSatisfy { segment in
            !segment.isEmpty && segment.allSatisfy { $0.isLowercase || $0.isNumber }
        }
        let words = segments.filter { $0.count >= 2 && $0.allSatisfy(\.isLetter) }
        return machineShaped && words.count >= 2
    }

    // MARK: - State controls announce their state

    static func statelessValues(_ nodes: [AXNode], surface: String) -> [AXFinding] {
        nodes.compactMap { node in
            guard node.announcesState else { return nil }
            guard node.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            return AXFinding(
                surface: surface,
                rule: .statelessValue,
                element: node.key,
                detail: "a \(AXNode.name(for: node.type)) labelled "
                    + "\"\(node.label)\" announces no value, so VoiceOver states "
                    + "that the control exists and nothing about what it is set to"
            )
        }
    }

    // MARK: - The current choice in a group is announced

    /// Certifies the selected state of the mutually-exclusive control groups
    /// declared for `surface` (``AccessibilitySelectionGroups``).
    ///
    /// This is the other half of "a toggle must announce its state", and it has
    /// to be asserted **positively**, about a group. ``statelessValues(_:surface:)``
    /// covers the controls iOS resolves as a slider, switch, toggle, progress or
    /// page indicator — on the certified surfaces that is exactly one element,
    /// the reader's `Chapter position` slider. Every *other* state-carrying
    /// control this app ships on those surfaces is a `Button` that announces its
    /// state through the selected trait: `LibraryView`'s category and Saved
    /// chips, `ReaderToolbar`'s depth and tone chips, `QuizChoiceButton`.
    ///
    /// No rule that looks at one node can certify those. A chip that is simply
    /// not the current choice and a chip whose `.accessibilityAddTraits(.isSelected)`
    /// was deleted produce the identical node — same type, label, frame, and
    /// `isSelected == false`. Strip the trait from every chip in the app and
    /// every other rule here stays green. What a capture CAN show is that,
    /// across a group of controls only one of which can be the current choice,
    /// exactly one says so.
    ///
    /// - Parameter declared: the groups to measure. Defaults to the committed
    ///   table; the self-tests pass their own so that the rule's four outcomes
    ///   are provable without depending on how this app happens to be labelled
    ///   today — while `testStrippingTheSelectedTraitFromEveryChipIsFound`
    ///   still exercises the committed table through ``evaluate(_:surface:)``.
    static func selectionGroups(
        _ root: AXNode,
        surface: String,
        declared: [AXSelectionGroup] = AccessibilitySelectionGroups.all
    ) -> [AXFinding] {
        let byKey = Dictionary(
            root.flattened.map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return declared.filter { $0.surface == surface }.compactMap { group in
            finding(for: group, byKey: byKey)
        }
    }

    private static func finding(
        for group: AXSelectionGroup,
        byKey: [String: AXNode]
    ) -> AXFinding? {
        let missing = group.members.filter { byKey[$0] == nil }
        guard missing.isEmpty else {
            return AXFinding(
                surface: group.surface,
                rule: .unmeasurableSelectionGroup,
                element: group.element,
                detail: "\(group.name) is declared as \(group.members.count) mutually "
                    + "exclusive controls, and \(missing.count) of them "
                    + "(\(missing.joined(separator: ", "))) are not on the surface — so "
                    + "which one is the current choice was not measured. Either a control "
                    + "was renamed, and the declaration is what must change, or it is gone, "
                    + "which is \(group.owner)'s defect"
            )
        }
        let selected = group.members.filter { byKey[$0]?.isSelected == true }
        guard selected.count != 1 else { return nil }
        let measured = selected.isEmpty
            ? "not one of them announces itself as selected, so VoiceOver reads the "
                + "current choice exactly as it reads the ones the user did not choose"
            : "\(selected.count) of them announce themselves as selected "
                + "(\(selected.joined(separator: ", "))), so VoiceOver reports more than "
                + "one current choice"
        return AXFinding(
            surface: group.surface,
            rule: .unannouncedSelection,
            element: group.element,
            detail: "\(group.name) is \(group.members.count) mutually exclusive controls "
                + "(\(group.members.joined(separator: ", "))) and \(measured). Owner: "
                + group.owner
        )
    }

    // MARK: - Targets a finger can land on

    /// Measures the controls whose geometry the APP chooses.
    ///
    /// Items inside a system bar are excluded: a `ToolbarItem` is laid out by
    /// UIKit at the bar's own item height, which no feature code sets, so a
    /// finding about one would be a finding about Apple's navigation bar. The
    /// exemption is narrow (inside a `navigationBar`/`tabBar`/`toolbar` subtree
    /// only), pinned by a self-test so it cannot widen, and the values it
    /// exempts are recorded as observations in `docs/ACCESSIBILITY-MATRIX.md`
    /// rather than dropped.
    static func undersizedTargets(_ root: AXNode, surface: String) -> [AXFinding] {
        root.flattenedWithContext().compactMap { node, context in
            guard !context.inSystemBar else { return nil }
            guard node.hasTouchTargetRequirement, node.isEnabled else { return nil }
            let size = node.frame.size
            // A collapsed control is reported by its own rule; measuring it here
            // as well would file the same defect twice.
            guard size.width > epsilon, size.height > epsilon else { return nil }
            guard size.width < minimumTargetSide - epsilon
                || size.height < minimumTargetSide - epsilon
            else { return nil }
            return AXFinding(
                surface: surface,
                rule: .undersizedTarget,
                element: node.key,
                detail: "a \(AXNode.name(for: node.type)) measures "
                    + String(format: "%.1f×%.1f", size.width, size.height)
                    + " pt, below the 44×44 minimum"
            )
        }
    }

    // MARK: - Nothing pushed off the side of the screen

    /// Elements the layout has pushed off the side of the screen.
    ///
    /// Vertical overflow is what a scroll view is for. Horizontal overflow is
    /// not — **except** inside a horizontal rail (a chip row, a shelf), where
    /// content past the right edge is content the user scrolls to. That
    /// exemption is derived from the tree (``AXNode/isHorizontalRail``) rather
    /// than declared, so a layout that stops being a rail stops being exempt.
    static func clipped(_ root: AXNode, surface: String) -> [AXFinding] {
        let bounds = root.frame
        return root.flattenedWithContext().compactMap { node, context in
            guard !context.inHorizontalRail else { return nil }
            guard !node.label.isEmpty || node.isInteractive else { return nil }
            guard node.frame.width > epsilon, node.frame.height > epsilon else { return nil }
            guard node.frame.minX < bounds.minX - epsilon
                || node.frame.maxX > bounds.maxX + epsilon
            else { return nil }
            return AXFinding(
                surface: surface,
                rule: .horizontallyClipped,
                element: node.key,
                detail: "\(AXNode.name(for: node.type)) at \(rect(node.frame)) "
                    + "extends past the screen \(rect(bounds))"
            )
        }
    }

    static func collapsed(_ nodes: [AXNode], surface: String) -> [AXFinding] {
        nodes.compactMap { node in
            guard node.isInteractive, node.isEnabled else { return nil }
            guard !announcedName(of: node).isEmpty else { return nil }
            guard node.frame.width <= epsilon || node.frame.height <= epsilon else { return nil }
            return AXFinding(
                surface: surface,
                rule: .collapsedElement,
                element: node.key,
                detail: "\(AXNode.name(for: node.type)) is still announced but measures "
                    + String(format: "%.1f×%.1f", node.frame.width, node.frame.height) + " pt"
            )
        }
    }

    // MARK: - Focus order follows reading order

    /// Flags a container whose children are handed to VoiceOver in an order the
    /// eye does not read them in.
    ///
    /// Only unambiguous inversions are reported, and only inside containers that
    /// are laid out as a stack — if any two announced children overlap on both
    /// axes the container is a composition (a ZStack, an overlay, a pager) whose
    /// visual order is not a reading order, and it is skipped rather than
    /// guessed at. What is left is the case a VoiceOver user actually feels:
    /// swiping forward jumps to something that is entirely above, or entirely to
    /// the left of, what was just read.
    static func focusOrder(_ root: AXNode, surface: String) -> [AXFinding] {
        root.containers.flatMap { container -> [AXFinding] in
            let announced = container.children.filter { child in
                child.flattened.contains { !announcedName(of: $0).isEmpty }
            }
            guard announced.count >= 2 else { return [] }
            guard !hasOverlappingPair(announced) else { return [] }
            return zip(announced, announced.dropFirst()).compactMap { first, second in
                inversion(from: first, to: second, in: container, surface: surface)
            }
        }
    }

    private static func inversion(
        from first: AXNode,
        to second: AXNode,
        in container: AXNode,
        surface: String
    ) -> AXFinding? {
        let direction: String
        if second.frame.maxY <= first.frame.minY + epsilon {
            direction = "entirely above"
        } else if overlapsVertically(first.frame, second.frame),
                  second.frame.maxX <= first.frame.minX + epsilon {
            direction = "entirely to the left of"
        } else {
            return nil
        }
        return AXFinding(
            surface: surface,
            rule: .focusOrderInversion,
            element: container.key,
            detail: "VoiceOver reads \(first.describedForReport) at \(rect(first.frame)) "
                + "before \(second.describedForReport) at \(rect(second.frame)), "
                + "which is \(direction) it"
        )
    }

    private static func hasOverlappingPair(_ nodes: [AXNode]) -> Bool {
        for (index, node) in nodes.enumerated() {
            for other in nodes.dropFirst(index + 1) where node.frame.intersects(other.frame) {
                let overlap = node.frame.intersection(other.frame)
                if overlap.width > epsilon && overlap.height > epsilon { return true }
            }
        }
        return false
    }

    private static func overlapsVertically(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        lhs.minY < rhs.maxY - epsilon && rhs.minY < lhs.maxY - epsilon
    }

    // MARK: - Dynamic Type

    /// Controls that were certified at the default type size and are no longer
    /// announced at an accessibility type size.
    ///
    /// The AX5 failure this catches is the one a screenshot hides: a control
    /// that does not shrink, does not truncate and does not overlap — it simply
    /// stops being laid out, and the user loses the action.
    ///
    /// Scoped to controls **outside** any scrolling container, and the scope is
    /// a correctness requirement rather than a convenience: XCUITest reports the
    /// realized hierarchy, so a row inside a lazy list that has moved below the
    /// fold at AX5 is absent from the snapshot while being perfectly reachable
    /// by scrolling. Reporting that would be reporting a defect the app does not
    /// have. What remains — fixed chrome, sticky action bars, headers — is
    /// exactly what must survive AX5, because there is nowhere to scroll to it.
    static func lostControls(
        base: AXNode,
        large: AXNode,
        surface: String
    ) -> [AXFinding] {
        // Matched on ``AXNode/scopedIdentity`` rather than on ``AXNode/key``:
        // a key's qualifier depends on what else was in its own capture, so two
        // captures cannot be compared by it. What this cannot see — and says so
        // rather than implying otherwise — is one of two controls that share
        // BOTH an identity and a container disappearing.
        let survivors = Set(large.flattened.filter(\.isInteractive).map(\.scopedIdentity))
        return base.flattenedWithContext()
            .filter { !$0.context.inScrollable }
            .map(\.node)
            .filter { $0.isInteractive && $0.isEnabled && !announcedName(of: $0).isEmpty }
            .filter { !survivors.contains($0.scopedIdentity) }
            .map { node in
                AXFinding(
                    surface: surface,
                    rule: .controlLostAtLargeType,
                    element: node.key,
                    detail: "\(AXNode.name(for: node.type)) is offered at the default "
                        + "type size and is not present at AX5"
                )
            }
    }

    // MARK: - Did AX5 take effect

    /// What the AX5 pass measured against the default pass.
    struct LargeTypeEffect: Equatable {
        /// Elements announced on the surface at both type sizes.
        let sharedElements: Int
        /// Whether at least one of them is taller at AX5.
        let grew: Bool
    }

    /// Measures whether the AX5 pass was actually rendered at AX5.
    ///
    /// A pure function so the check that makes "certified through AX5" mean
    /// something can itself be proved to FAIL — on two identical captures — by
    /// ``AccessibilityRuleSelfTests``, rather than only ever being watched to
    /// pass on a lane where the app happens to scale.
    static func largeTypeEffect(base: AXNode, large: AXNode) -> LargeTypeEffect {
        let baseHeights = announcedTextHeights(base)
        let largeHeights = announcedTextHeights(large)
        let grew = baseHeights.contains { key, height in
            guard let largeHeight = largeHeights[key] else { return false }
            return largeHeight > height + epsilon
        }
        return LargeTypeEffect(sharedElements: baseHeights.count, grew: grew)
    }

    /// Keyed on ``AXNode/scopedIdentity`` for the same reason
    /// ``lostControls(base:large:surface:)`` is: this compares two captures, and
    /// a key carries a qualifier only when its own capture needed one.
    private static func announcedTextHeights(_ root: AXNode) -> [String: CGFloat] {
        var heights: [String: CGFloat] = [:]
        for node in root.flattened
        where node.type == .staticText && !node.label.isEmpty && node.frame.height > 0 {
            let identity = node.scopedIdentity
            heights[identity] = max(heights[identity] ?? 0, node.frame.height)
        }
        return heights
    }

    // MARK: - Formatting

    static func rect(_ frame: CGRect) -> String {
        String(
            format: "(%.0f, %.0f, %.0f×%.0f)",
            frame.minX, frame.minY, frame.width, frame.height
        )
    }
}
