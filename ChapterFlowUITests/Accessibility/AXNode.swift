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
    let children: [AXNode]

    // MARK: - Identity

    /// How this node is named in a finding and in the routing ledger.
    ///
    /// Identifier first because it survives a copy change; then the label; then
    /// the type and path, which is what is left for exactly the elements this
    /// matrix exists to find — the ones VoiceOver would announce as nothing.
    var key: String {
        if !identifier.isEmpty { return "id:\(identifier)" }
        if !label.isEmpty { return "label:\(label)" }
        return "\(AXNode.name(for: type))@\(path.map(String.init).joined(separator: "."))"
    }

    var describedForReport: String {
        "\(AXNode.name(for: type)) \(key)"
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
            node(from: try element.snapshot(), path: [])
        }
    }

    /// The system keyboard. Apple's UI, presented inside the app's window.
    ///
    /// Pruned from every capture: its internals (zero-sized `Padding-Left`
    /// spacers, `UIKeyboardLayoutStar` containers) are neither this app's
    /// layout nor this app's semantics, and measuring them would fill the
    /// certificate with findings no ChapterFlow package can act on.
    private static func isSystemKeyboard(_ snapshot: XCUIElementSnapshot) -> Bool {
        snapshot.elementType == .keyboard
            || snapshot.identifier.hasPrefix("UIKeyboard")
    }

    private static func node(from snapshot: XCUIElementSnapshot, path: [Int]) -> AXNode {
        let children = snapshot.children.enumerated()
            .filter { !isSystemKeyboard($1) }
            .map { index, child in node(from: child, path: path + [index]) }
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
            children: children
        )
    }
}
