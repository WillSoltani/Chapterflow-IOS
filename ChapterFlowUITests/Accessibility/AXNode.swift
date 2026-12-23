import XCTest

/// One node of the accessibility tree, as the WP-AX-02 matrix sees it.
///
/// The matrix reads the tree **once per surface** through
/// `XCUIElementSnapshot`, then evaluates every rule against the captured
/// values. That split is deliberate and it is what makes the certificate
/// falsifiable rather than anecdotal:
///
/// - a live `XCUIElement` query re-resolves against a moving app, so two rules
///   evaluated a second apart can disagree about the same control and neither
///   result is reproducible;
/// - the rules become pure functions of a value type, so every one of them is
///   proved to FAIL on a defect by ``AccessibilityRuleSelfTests`` without an
///   app, a simulator or a lane.
///
/// What a snapshot carries is what VoiceOver is handed: the element's type
/// (which iOS derives from its accessibility traits), its label, its value, its
/// frame, and whether it is enabled and selected. What it does NOT carry is the
/// raw `UIAccessibilityTraits` bitmask, custom actions, or the rendered glyphs —
/// so the matrix certifies traits through the resolved element type and states
/// the limits it cannot see in `docs/ACCESSIBILITY-MATRIX.md` rather than
/// implying coverage it does not have.
struct AXNode: Sendable {
    let type: XCUIElement.ElementType
    let identifier: String
    let label: String
    let value: String
    let placeholder: String
    let frame: CGRect
    let isEnabled: Bool
    let isSelected: Bool
    /// Index path from the captured root. The only stable identity an
    /// unlabelled, unidentified control has, and therefore the only way a
    /// routed defect about one can be pinned to a ledger row.
    let path: [Int]
    /// The nearest ancestor VoiceOver announces by name, captured so that two
    /// controls carrying the same identifier — the save control of two book
    /// cards, both `id:bookmark` — can be told apart by the thing that contains
    /// them. Empty when no ancestor is labelled.
    let scope: String
    /// Appended to ``identity`` to make ``key`` unique inside one capture. Set
    /// by ``disambiguatedKeys()``, empty otherwise.
    let qualifier: String
    let children: [AXNode]

    // MARK: - Identity

    /// What this node is called before any disambiguation.
    ///
    /// Identifier first because it survives a copy change; then the label; then
    /// the type and path, which is what is left for exactly the elements this
    /// matrix exists to find — the ones VoiceOver would announce as nothing.
    var identity: String {
        if !identifier.isEmpty { return "id:\(identifier)" }
        if !label.isEmpty { return "label:\(label)" }
        return "\(AXNode.name(for: type))@\(AXNode.pathText(path))"
    }

    /// How this node is named in a finding and in the routing ledger.
    ///
    /// **Unique within a capture**, which is what lets a ledger row be a claim
    /// about one element instead of about a class of them: before this existed,
    /// both book cards' save controls keyed as `id:bookmark`, one row absorbed
    /// both, and a third card with the same defect would have been routed
    /// silently. See ``disambiguatedKeys()`` for how uniqueness is reached.
    var key: String {
        qualifier.isEmpty ? identity : "\(identity) \(qualifier)"
    }

    var describedForReport: String {
        "\(AXNode.name(for: type)) \(key)"
    }

    // MARK: - Making keys exact

    /// Returns the same tree with every ``key`` made unique inside it.
    ///
    /// Applied to every capture. Uniqueness is reached in the order that keeps
    /// a routed row readable and stable for as long as it can be:
    ///
    /// 1. an identity nothing else in the capture shares is left alone;
    /// 2. otherwise the nearest labelled ancestor is named — `id:bookmark in
    ///    "Atomic Habits, by James Clear"` — which survives layout changes,
    ///    type-size changes and re-ordering, because it is about containment;
    /// 3. and where even that is shared, the index path is named, which is
    ///    unique by construction.
    ///
    /// Step 3 is what makes the exactness a guarantee rather than a hope, and
    /// ``AccessibilityRuleSelfTests`` proves all three steps and the uniqueness
    /// they produce.
    func disambiguatedKeys() -> AXNode {
        let all = flattened
        let identities = AXNode.counts(all.map(\.identity))
        let scoped = AXNode.counts(all.map(\.scopedIdentity))
        return qualifying(identities: identities, scoped: scoped)
    }

    /// The identity a node keeps **across captures**: what it is, plus what
    /// announces it.
    ///
    /// ``key`` cannot be used to match one capture against another, because
    /// whether it carries a qualifier depends on what else was in *that*
    /// capture: two book cards make both save controls `id:bookmark in "…"`,
    /// while a capture containing one card leaves it plain `id:bookmark`. Every
    /// base-vs-AX5 comparison therefore matches on this — a local property of
    /// the node and its ancestors — and reports the key.
    var scopedIdentity: String { "\(identity) \(AXNode.scopeQualifier(scope))" }

    private func qualifying(identities: [String: Int], scoped: [String: Int]) -> AXNode {
        let resolved: String
        if identities[identity] == 1 {
            resolved = ""
        } else if !scope.isEmpty, scoped[scopedIdentity] == 1 {
            resolved = AXNode.scopeQualifier(scope)
        } else {
            resolved = "at \(AXNode.pathText(path))"
        }
        return AXNode(
            type: type,
            identifier: identifier,
            label: label,
            value: value,
            placeholder: placeholder,
            frame: frame,
            isEnabled: isEnabled,
            isSelected: isSelected,
            path: path,
            scope: scope,
            qualifier: resolved,
            children: children.map { $0.qualifying(identities: identities, scoped: scoped) }
        )
    }

    private static func scopeQualifier(_ scope: String) -> String { "in \"\(scope)\"" }

    private static func counts(_ values: [String]) -> [String: Int] {
        values.reduce(into: [:]) { counts, value in counts[value, default: 0] += 1 }
    }

    static func pathText(_ path: [Int]) -> String {
        path.map(String.init).joined(separator: ".")
    }

    // MARK: - Classification

    /// Elements a user acts on. Everything the rules about labels, state and
    /// target size apply to.
    var isInteractive: Bool {
        switch type {
        case .button, .link, .switch, .toggle, .slider, .stepper, .textField,
             .secureTextField, .searchField, .textView, .segmentedControl,
             .checkBox, .radioButton, .datePicker, .picker, .pickerWheel,
             .menuItem, .menuButton, .popUpButton, .tab:
            return true
        default:
            return false
        }
    }

    /// Elements whose whole purpose is to report a state or a position. These
    /// must announce a **value**, not merely a name: "Chapter position" without
    /// a value tells a VoiceOver user the control exists and nothing about where
    /// in the chapter they are.
    var announcesState: Bool {
        switch type {
        case .slider, .switch, .toggle, .progressIndicator, .pageIndicator:
            return true
        default:
            return false
        }
    }

    /// Elements a 44×44-point minimum target applies to.
    ///
    /// Scoped to the controls a finger must land on precisely. Deliberately
    /// excludes `.slider` — a system slider is under 44 pt tall by construction
    /// and is adjustable from VoiceOver without a touch at all, so measuring it
    /// here would produce a finding about Apple's control rather than about
    /// this app — and `.cell`/`.link`, whose targets are their rows.
    var hasTouchTargetRequirement: Bool {
        switch type {
        case .button, .switch, .toggle, .checkBox, .radioButton, .menuItem:
            return true
        default:
            return false
        }
    }

    // MARK: - Traversal

    /// Every node in the subtree, this one first.
    var flattened: [AXNode] {
        [self] + children.flatMap(\.flattened)
    }

    /// Every container in the subtree, this one first. Used by the rules that
    /// are about the relationship between siblings rather than about one node.
    var containers: [AXNode] {
        (children.isEmpty ? [] : [self]) + children.flatMap(\.containers)
    }

    /// A system bar whose item metrics UIKit owns: the navigation bar, the tab
    /// bar, and toolbars.
    var isSystemBar: Bool {
        switch type {
        case .navigationBar, .tabBar, .toolbar: return true
        default: return false
        }
    }

    /// A container that can carry content past its own bounds.
    var isScrollable: Bool {
        switch type {
        case .scrollView, .collectionView, .table: return true
        default: return false
        }
    }

    /// A scroller laid out as **one horizontal row** whose content is wider than
    /// it is — a chip rail, a shelf.
    ///
    /// Needed because the horizontal-clipping rule's premise ("nothing in this
    /// app scrolls sideways") is false for these, and only for these: content
    /// past the right edge of a horizontal rail is content the user scrolls to,
    /// not content they cannot reach. Derived from the layout rather than
    /// declared, so a rail that stops being a rail stops being exempt.
    var isHorizontalRail: Bool {
        guard isScrollable, let content = contentBounds else { return false }
        // Wider than it is, and no taller: content runs off to the side and not
        // downwards. Measured from the realized subtree rather than from the
        // direct children, because SwiftUI puts a stack between the scroll view
        // and its items and the shape of that nesting is not this rule's
        // business.
        return content.width > frame.width + 0.5 && content.height <= frame.height + 0.5
    }

    /// The union of every laid-out frame beneath this node.
    private var contentBounds: CGRect? {
        let frames = children.flatMap(\.flattened)
            .map(\.frame)
            .filter { $0.width > 0 && $0.height > 0 }
        guard let first = frames.first else { return nil }
        return frames.dropFirst().reduce(first) { $0.union($1) }
    }

    /// Where a node sits, for the rules whose expectation depends on it.
    struct Context: Sendable {
        /// Inside a navigation bar, tab bar or toolbar — UIKit owns the metrics.
        var inSystemBar = false
        /// Inside anything that scrolls — content may legitimately be off screen.
        var inScrollable = false
        /// Inside a horizontal rail — content may legitimately be off to the side.
        var inHorizontalRail = false
    }

    /// Every node in the subtree, paired with the context it is laid out in.
    ///
    /// One traversal for every context-dependent rule, so the exemptions are
    /// stated once, derived from the tree, and pinned by the self-tests — rather
    /// than each rule growing its own private idea of what to ignore.
    func flattenedWithContext(_ context: Context = Context()) -> [(node: AXNode, context: Context)] {
        var childContext = context
        childContext.inSystemBar = context.inSystemBar || isSystemBar
        childContext.inScrollable = context.inScrollable || isScrollable
        childContext.inHorizontalRail = context.inHorizontalRail || isHorizontalRail
        return [(self, context)]
            + children.flatMap { $0.flattenedWithContext(childContext) }
    }

    // MARK: - Capture

    /// Captures the accessibility tree under `element`.
    ///
    /// Throws rather than returning an empty tree: a capture that silently
    /// yielded nothing would certify every surface it could not read, which is
    /// the exact false-success this package exists to prevent.
    /// `XCUIElement.snapshot()` is main-actor isolated and XCTest runs test
    /// methods on the main thread, so the isolation is asserted rather than
    /// hopped to — a hop would let the app move between the assertion and the
    /// read, which is the race the single-capture design exists to remove.
    static func capture(_ element: XCUIElement) throws -> AXNode {
        try MainActor.assumeIsolated {
            node(from: try element.snapshot(), path: [], scope: "").disambiguatedKeys()
        }
    }

    /// The system keyboard. Apple's UI, presented inside the app's window.
    ///
    /// Pruned from every capture: its internals (zero-sized `Padding-Left`
    /// spacers, `UIKeyboardLayoutStar` containers) are neither this app's
    /// layout nor this app's semantics, and measuring them would fill the
    /// certificate with findings no ChapterFlow package can act on.
    @MainActor
    private static func isSystemKeyboard(_ snapshot: XCUIElementSnapshot) -> Bool {
        snapshot.elementType == .keyboard
            || snapshot.identifier.hasPrefix("UIKeyboard")
    }

    /// Main-actor isolated because `XCUIElementSnapshot`'s accessors are, and
    /// this walk runs inside ``capture(_:)``'s `MainActor.assumeIsolated` block.
    /// Declaring it keeps the assumption checked at the one place that makes it,
    /// instead of re-asserting it implicitly at every property read below.
    @MainActor
    private static func node(
        from snapshot: XCUIElementSnapshot,
        path: [Int],
        scope: String
    ) -> AXNode {
        // What this node's own children are contained by: this node when it is
        // announced by name, otherwise whatever contains this one.
        let childScope = snapshot.label.isEmpty ? scope : snapshot.label
        let children = snapshot.children.enumerated()
            .filter { !isSystemKeyboard($1) }
            .map { index, child in node(from: child, path: path + [index], scope: childScope) }
        return AXNode(
            type: snapshot.elementType,
            identifier: snapshot.identifier,
            label: snapshot.label,
            value: string(from: snapshot.value),
            placeholder: snapshot.placeholderValue ?? "",
            frame: snapshot.frame,
            isEnabled: snapshot.isEnabled,
            isSelected: snapshot.isSelected,
            path: path,
            scope: scope,
            qualifier: "",
            children: children
        )
    }

    private static func string(from value: Any?) -> String {
        switch value {
        case let text as String: return text
        case let number as NSNumber: return number.stringValue
        case .none: return ""
        case let other?: return String(describing: other)
        }
    }

    // MARK: - Type names

    /// A readable name for an element type, so a finding says `button` rather
    /// than the raw `XCUIElement.ElementType` rawValue.
    static func name(for type: XCUIElement.ElementType) -> String {
        names[type] ?? "type\(type.rawValue)"
    }

    private static let names: [XCUIElement.ElementType: String] = [
        .button: "button",
        .link: "link",
        .switch: "switch",
        .toggle: "toggle",
        .slider: "slider",
        .stepper: "stepper",
        .textField: "textField",
        .secureTextField: "secureTextField",
        .searchField: "searchField",
        .textView: "textView",
        .segmentedControl: "segmentedControl",
        .checkBox: "checkBox",
        .radioButton: "radioButton",
        .staticText: "staticText",
        .image: "image",
        .cell: "cell",
        .tab: "tab",
        .tabBar: "tabBar",
        .navigationBar: "navigationBar",
        .progressIndicator: "progressIndicator",
        .pageIndicator: "pageIndicator",
        .scrollView: "scrollView",
        .other: "other",
        .any: "any",
    ]
}

// MARK: - Coming to rest

/// What two captures of one surface, taken a moment apart, say about whether
/// the screen has come to rest.
///
/// Two facts are needed, because a transition shows itself in two ways. SwiftUI
/// publishes the frames it animates through, so the tree differs from one
/// capture to the next. A UIKit push does not: the tree reports where each
/// screen will END, so the outgoing one stands still, partly past the side of
/// the screen, until the push completes and removes it. Two equal captures
/// alone would call that settled and certify the previous screen.
///
/// This decides only WHEN to capture. It never drops an element: what is still
/// past the side when the wait ends is captured, and
/// ``AccessibilityRules/clipped(_:surface:)`` reports it.
enum AXRest: Equatable {
    /// Nothing moved and nothing hangs past the side of the screen.
    case atRest
    /// The tree changed between the two captures.
    case moving(String)
    /// Nothing moved, but this element is past the side of the screen: either a
    /// screen that is leaving, or a real defect. Only waiting tells them apart.
    case pastTheSide(String)

    /// Movement below this is rounding, in points.
    static let tolerance: CGFloat = 0.5

    /// Compares structure, identifiers and frames. A label or a value that
    /// changes in place (a clock, a progress value) is not movement.
    static func verdict(from earlier: AXNode, to later: AXNode) -> AXRest {
        let before = earlier.flattened
        let after = later.flattened
        guard before.count == after.count else {
            return .moving("\(before.count) elements became \(after.count)")
        }
        for (old, new) in zip(before, after)
        where old.type != new.type || old.path != new.path
            || old.identifier != new.identifier || moved(old.frame, new.frame) {
            return .moving(new.describedForReport)
        }
        if let finding = AccessibilityRules.clipped(later, surface: "").first {
            return .pastTheSide(finding.element)
        }
        return .atRest
    }

    private static func moved(_ old: CGRect, _ new: CGRect) -> Bool {
        abs(old.minX - new.minX) > tolerance
            || abs(old.minY - new.minY) > tolerance
            || abs(old.width - new.width) > tolerance
            || abs(old.height - new.height) > tolerance
    }
}

// MARK: - Test-only construction

extension AXNode {
    /// Builds a node directly, for the rule self-tests.
    ///
    /// The self-tests must be able to construct a defect the real app does not
    /// currently have — a rule nothing can make fail is not a rule.
    static func make(
        type: XCUIElement.ElementType,
        identifier: String = "",
        label: String = "",
        value: String = "",
        placeholder: String = "",
        frame: CGRect = CGRect(x: 0, y: 0, width: 100, height: 60),
        isEnabled: Bool = true,
        isSelected: Bool = false,
        path: [Int] = [0],
        children: [AXNode] = []
    ) -> AXNode {
        AXNode(
            type: type,
            identifier: identifier,
            label: label,
            value: value,
            placeholder: placeholder,
            frame: frame,
            isEnabled: isEnabled,
            isSelected: isSelected,
            path: path,
            scope: "",
            qualifier: "",
            children: children
        )
    }

    /// Builds a subtree the way ``capture(_:)`` does — scopes derived from the
    /// labels above each node, then keys disambiguated — from nodes made by
    /// ``make(type:identifier:label:value:placeholder:frame:isEnabled:isSelected:path:children:)``.
    ///
    /// The self-tests need the real derivation, not a hand-written `scope`, or
    /// they would prove the disambiguation works on trees only they can build.
    static func capturedLike(_ root: AXNode) -> AXNode {
        scoping(root, path: [], scope: "").disambiguatedKeys()
    }

    private static func scoping(_ node: AXNode, path: [Int], scope: String) -> AXNode {
        let childScope = node.label.isEmpty ? scope : node.label
        return AXNode(
            type: node.type,
            identifier: node.identifier,
            label: node.label,
            value: node.value,
            placeholder: node.placeholder,
            frame: node.frame,
            isEnabled: node.isEnabled,
            isSelected: node.isSelected,
            path: path,
            scope: scope,
            qualifier: "",
            children: node.children.enumerated().map { index, child in
                scoping(child, path: path + [index], scope: childScope)
            }
        )
    }
}
