import XCTest

/// The matrix's own red proof, kept permanently in the suite.
///
/// A rule that has never been seen to fail is a rule nobody can trust: the
/// certificate would read the same whether the rule worked or was quietly
/// vacuous. Every rule the matrix certifies with is therefore exercised here
/// against a tree that violates it, and against one that does not.
///
/// These run without an app, a simulator or a lane — which is the point of
/// keeping the rules as pure functions of ``AXNode``. They are the reason a
/// green matrix means something even on a run where the app happens to be clean.
final class AccessibilityRuleSelfTests: XCTestCase {

    private let surface = "Self-test surface"

    // MARK: - No control is invisible to VoiceOver

    func testAnUnlabelledControlIsFound() {
        let tree = AXNode.make(type: .other, children: [
            AXNode.make(type: .button, path: [0]),
        ])
        assertOnly(.unlabelledControl, in: tree)
    }

    func testAControlThatWrapsLabelledContentIsNotFlagged() {
        let tree = AXNode.make(type: .other, children: [
            AXNode.make(type: .button, path: [0], children: [
                AXNode.make(type: .staticText, label: "Start Reading", path: [0, 0]),
            ]),
        ])
        XCTAssertTrue(AccessibilityRules.unlabelledControls(tree.flattened, surface: surface).isEmpty)
    }

    func testADisabledControlIsNotFlaggedForItsLabel() {
        // A disabled control is not an action a user can reach, so an empty
        // label on one is not the defect this rule is about. Keeping it out
        // stops the rule producing findings nobody can act on.
        let tree = AXNode.make(type: .button, isEnabled: false)
        XCTAssertTrue(AccessibilityRules.unlabelledControls(tree.flattened, surface: surface).isEmpty)
    }

    // MARK: - Labels describe what the control does

    func testAnSFSymbolNameAnnouncedAsALabelIsFound() {
        let tree = AXNode.make(type: .button, label: "chevron.right")
        assertOnly(.machineLabel, in: tree)
    }

    func testATestIdentifierAnnouncedAsALabelIsFound() {
        let tree = AXNode.make(type: .button, label: "book-detail-primary-action")
        assertOnly(.machineLabel, in: tree)
    }

    func testHumanLabelsWithPunctuationAreNotFlagged() {
        for label in ["Play", "1.5x", "Submit — 1 of 2 answered", "Good — 3 days", "e-book"] {
            let tree = AXNode.make(type: .button, label: label)
            XCTAssertTrue(
                AccessibilityRules.machineLabels(tree.flattened, surface: surface).isEmpty,
                "\"\(label)\" is a human label and must not be reported as machinery"
            )
        }
    }

    // MARK: - State controls announce their state

    func testASliderWithNoValueIsFound() {
        let tree = AXNode.make(type: .slider, label: "Chapter position")
        assertOnly(.statelessValue, in: tree)
    }

    func testASwitchWithNoValueIsFound() {
        let tree = AXNode.make(type: .switch, label: "Paginated reading")
        assertOnly(.statelessValue, in: tree)
    }

    func testASliderThatReportsItsPositionIsNotFlagged() {
        let tree = AXNode.make(type: .slider, label: "Chapter position", value: "42 percent read")
        XCTAssertTrue(AccessibilityRules.statelessValues(tree.flattened, surface: surface).isEmpty)
    }

    // MARK: - The current choice in a group is announced

    /// A self-test group, so the rule's outcomes are provable without depending
    /// on how this app happens to be labelled today. The committed table is
    /// exercised through ``evaluate`` by
    /// ``testStrippingTheSelectedTraitFromEveryChipIsFound()``.
    private var chipGroup: [AXSelectionGroup] {
        [
            AXSelectionGroup(
                surface: surface,
                name: "the self-test chips",
                members: ["label:All", "label:Saved", "label:Productivity"],
                owner: "the self-test"
            ),
        ]
    }

    private func chips(selected: [String]) -> AXNode {
        AXNode.capturedLike(
            AXNode.make(type: .other, children: ["All", "Saved", "Productivity"].map { label in
                AXNode.make(type: .button, label: label, isSelected: selected.contains(label))
            })
        )
    }

    func testAGroupWhereNothingAnnouncesTheCurrentChoiceIsFound() {
        // The regression the rest of the matrix cannot see: a chip that is not
        // the current choice and a chip whose `.accessibilityAddTraits(.isSelected)`
        // was deleted are the same node.
        let findings = AccessibilityRules.selectionGroups(
            chips(selected: []),
            surface: surface,
            declared: chipGroup
        )
        XCTAssertEqual(findings.map(\.rule), [.unannouncedSelection])
        XCTAssertEqual(findings.first?.element, "group:the self-test chips")
    }

    func testAGroupWithExactlyOneSelectedMemberIsNotFlagged() {
        XCTAssertTrue(
            AccessibilityRules.selectionGroups(
                chips(selected: ["All"]),
                surface: surface,
                declared: chipGroup
            ).isEmpty
        )
    }

    func testAGroupWhereTwoMembersClaimTheCurrentChoiceIsFound() {
        // Mutually exclusive means one. Two is a different defect from none —
        // VoiceOver reports two current filters — and it is reported as such.
        let findings = AccessibilityRules.selectionGroups(
            chips(selected: ["All", "Saved"]),
            surface: surface,
            declared: chipGroup
        )
        XCTAssertEqual(findings.map(\.rule), [.unannouncedSelection])
        XCTAssertTrue(
            findings.first?.detail.contains("2 of them announce themselves as selected") == true,
            "The finding must say what it measured, got: \(findings)"
        )
    }

    func testAGroupMemberThatIsNotOnTheSurfaceIsReportedRatherThanSkipped() {
        // A declaration that quietly stopped matching would certify nothing
        // while looking exactly like a group that passed.
        let twoOfThree = AXNode.capturedLike(
            AXNode.make(type: .other, children: [
                AXNode.make(type: .button, label: "All", isSelected: true),
                AXNode.make(type: .button, label: "Saved"),
            ])
        )
        let findings = AccessibilityRules.selectionGroups(
            twoOfThree,
            surface: surface,
            declared: chipGroup
        )
        XCTAssertEqual(findings.map(\.rule), [.unmeasurableSelectionGroup])
        XCTAssertTrue(
            findings.first?.detail.contains("label:Productivity") == true,
            "The finding must name the member it could not find, got: \(findings)"
        )
    }

    func testAGroupOnAnotherSurfaceIsNotMeasuredHere() {
        XCTAssertTrue(
            AccessibilityRules.selectionGroups(
                chips(selected: []),
                surface: "A surface no group is declared for",
                declared: chipGroup
            ).isEmpty
        )
    }

    /// The committed table, through the entry point the matrix uses.
    ///
    /// Built from the app's real reader chips: strip
    /// `.accessibilityAddTraits(.isSelected)` from `ReaderToolbar`'s depth chips
    /// and this is the tree that reaches the rules — every other rule green,
    /// and the current depth no longer announced.
    func testStrippingTheSelectedTraitFromEveryChipIsFound() {
        let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
        func chip(_ label: String, row: Int, selected: Bool) -> AXNode {
            AXNode.make(
                type: .button,
                label: label,
                frame: CGRect(x: 16, y: 100 + row * 60, width: 370, height: 44),
                isSelected: selected
            )
        }
        let depth = AccessibilitySelectionGroups.readerDepthChipKeys
        let tone = AccessibilitySelectionGroups.readerToneChipKeys
        let labels = (depth + tone).map { String($0.dropFirst("label:".count)) }
        let toolbar = AXNode.capturedLike(
            AXNode.make(type: .other, frame: screen, children: labels.enumerated().map { row, label in
                // Exactly one tone chip still announces itself; no depth chip does.
                chip(label, row: row, selected: label == "Gentle tone")
            })
        )
        let findings = AccessibilityRules.evaluate(toolbar, surface: "Reader — scroll mode")
        XCTAssertEqual(findings.map(\.rule), [.unannouncedSelection])
        XCTAssertEqual(findings.first?.element, "group:the reader's depth chips")
    }

    func testEveryDeclaredSelectionGroupIsWellFormed() {
        var seen: Set<String> = []
        for group in AccessibilitySelectionGroups.all {
            XCTAssertTrue(
                seen.insert("\(group.surface)|\(group.name)").inserted,
                "Duplicate selection group \(group.surface) — \(group.name)"
            )
            XCTAssertFalse(group.surface.isEmpty, "A selection group must name its surface")
            XCTAssertFalse(group.owner.isEmpty, "A selection group must name its owning package")
            XCTAssertGreaterThanOrEqual(
                group.members.count,
                2,
                "\(group.name) is a claim about a choice between controls, so it needs at least two"
            )
            XCTAssertEqual(
                Set(group.members).count,
                group.members.count,
                "\(group.name) names the same member twice: \(group.members)"
            )
            XCTAssertEqual(
                AccessibilitySelectionGroups.groups(for: group.surface)
                    .filter { $0.name == group.name }
                    .count,
                1
            )
        }
    }

    // MARK: - Touch targets

    func testAnUndersizedButtonIsFound() {
        let tree = AXNode.make(
            type: .button,
            label: "Close",
            frame: CGRect(x: 0, y: 0, width: 24, height: 24)
        )
        assertOnly(.undersizedTarget, in: tree)
    }

    func testAButtonAtExactlyFortyFourPointsIsNotFlagged() {
        let tree = AXNode.make(
            type: .button,
            label: "Close",
            frame: CGRect(x: 0, y: 0, width: 44, height: 44)
        )
        XCTAssertTrue(AccessibilityRules.undersizedTargets(tree, surface: surface).isEmpty)
    }

    func testASliderIsNotMeasuredAgainstTheTouchTargetMinimum() {
        // Documented scope, asserted so it cannot drift: a system slider is
        // under 44 pt tall by construction and is adjustable from VoiceOver
        // without a touch, so measuring it here would file a finding about
        // Apple's control rather than about this app.
        let tree = AXNode.make(
            type: .slider,
            label: "Chapter position",
            value: "4 percent read",
            frame: CGRect(x: 0, y: 0, width: 300, height: 28)
        )
        XCTAssertTrue(AccessibilityRules.undersizedTargets(tree, surface: surface).isEmpty)
    }

    func testASmallToolbarItemIsExemptButTheSameButtonInContentIsNot() {
        // The exemption is narrow, and this pins both halves of it. A
        // `ToolbarItem` is laid out by UIKit at the navigation bar's own item
        // height, which no feature code sets — measured at 36 pt on the three
        // toolbar buttons this app puts in a bar (docs/ACCESSIBILITY-MATRIX.md).
        // The identical button in content is the app's own layout, and is
        // measured.
        let small = CGRect(x: 0, y: 0, width: 39, height: 36)
        let inBar = AXNode.make(type: .other, children: [
            AXNode.make(type: .navigationBar, path: [0], children: [
                AXNode.make(type: .button, label: "Open notification inbox", frame: small, path: [0, 0]),
            ]),
        ])
        XCTAssertTrue(
            AccessibilityRules.undersizedTargets(inBar, surface: surface).isEmpty,
            "A navigation-bar item's height is UIKit's, not the app's"
        )

        let inContent = AXNode.make(type: .other, children: [
            AXNode.make(type: .button, label: "Open notification inbox", frame: small, path: [0]),
        ])
        XCTAssertEqual(
            AccessibilityRules.undersizedTargets(inContent, surface: surface).map(\.rule),
            [.undersizedTarget],
            "The same control in content is the app's own layout and is measured"
        )
    }

    // MARK: - Dynamic Type layout

    func testAnElementPushedOffTheSideOfTheScreenIsFound() {
        let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
        let tree = AXNode.make(type: .other, frame: screen, children: [
            AXNode.make(
                type: .button,
                label: "Start a review session with 2 cards",
                frame: CGRect(x: 300, y: 100, width: 200, height: 50),
                path: [0]
            ),
        ])
        let findings = AccessibilityRules.evaluate(tree, surface: surface)
        XCTAssertEqual(findings.map(\.rule), [.horizontallyClipped])
    }

    func testAnElementInsideTheScreenIsNotFlagged() {
        let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
        let tree = AXNode.make(type: .other, frame: screen, children: [
            AXNode.make(
                type: .button,
                label: "Start Reading",
                frame: CGRect(x: 16, y: 100, width: 370, height: 50),
                path: [0]
            ),
        ])
        XCTAssertTrue(AccessibilityRules.evaluate(tree, surface: surface).isEmpty)
    }

    func testAHorizontalRailsOverflowIsExemptButAFixedRowsIsNot() {
        // A chip rail's content past the right edge is content the user scrolls
        // to. The identical overflow in a container that is NOT a rail is
        // content they cannot reach. The rail is recognised from its layout —
        // one row, content wider than the container — not from a declaration.
        let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
        func row(scrollable: Bool) -> AXNode {
            AXNode.make(type: .other, frame: screen, children: [
                AXNode.make(
                    type: scrollable ? .scrollView : .other,
                    frame: CGRect(x: 0, y: 300, width: 402, height: 74),
                    path: [0],
                    // A stack between the scroller and its items, which is what
                    // SwiftUI actually produces — the rail must be recognised
                    // through it.
                    children: [
                        AXNode.make(
                            type: .other,
                            frame: CGRect(x: 0, y: 300, width: 402, height: 74),
                            path: [0, 0],
                            children: [
                                AXNode.make(
                                    type: .button,
                                    label: "All",
                                    frame: CGRect(x: 16, y: 300, width: 250, height: 74),
                                    path: [0, 0, 0]
                                ),
                                AXNode.make(
                                    type: .button,
                                    label: "Productivity",
                                    frame: CGRect(x: 307, y: 300, width: 250, height: 74),
                                    path: [0, 0, 1]
                                ),
                            ]
                        ),
                    ]
                ),
            ])
        }
        XCTAssertTrue(
            AccessibilityRules.clipped(row(scrollable: true), surface: surface).isEmpty,
            "Overflow inside a horizontal rail is scrollable content"
        )
        XCTAssertEqual(
            AccessibilityRules.clipped(row(scrollable: false), surface: surface).map(\.rule),
            [.horizontallyClipped],
            "The same overflow in a fixed row is unreachable content"
        )
    }

    func testAControlInsideAScrollerIsNotReportedLostAtAX5() {
        // XCUITest reports the realized hierarchy, so a lazy row that has moved
        // below the fold at AX5 is absent while remaining perfectly reachable.
        // Reporting it would be reporting a defect the app does not have.
        let base = AXNode.make(type: .scrollView, children: [
            AXNode.make(type: .button, label: "Chapter 1", path: [0]),
        ])
        let large = AXNode.make(type: .scrollView, children: [])
        XCTAssertTrue(
            AccessibilityRules.lostControls(base: base, large: large, surface: surface).isEmpty
        )

        let fixed = AXNode.make(type: .other, children: [
            AXNode.make(type: .button, label: "Chapter 1", path: [0]),
        ])
        XCTAssertEqual(
            AccessibilityRules.lostControls(
                base: fixed,
                large: AXNode.make(type: .other),
                surface: surface
            ).map(\.rule),
            [.controlLostAtLargeType],
            "A control in fixed chrome has nowhere to scroll to, so losing it is a defect"
        )
    }

    func testACollapsedButStillAnnouncedControlIsFound() {
        let tree = AXNode.make(
            type: .button,
            label: "Take the quiz for this chapter",
            frame: CGRect(x: 0, y: 0, width: 200, height: 0)
        )
        assertOnly(.collapsedElement, in: tree)
    }

    func testAControlOfferedAtDefaultTypeAndMissingAtAX5IsFound() {
        let base = AXNode.make(type: .other, children: [
            AXNode.make(type: .button, label: "Listen", path: [0]),
            AXNode.make(type: .button, label: "Take the quiz", path: [1]),
        ])
        let large = AXNode.make(type: .other, children: [
            AXNode.make(type: .button, label: "Take the quiz", path: [0]),
        ])
        let findings = AccessibilityRules.lostControls(base: base, large: large, surface: surface)
        XCTAssertEqual(findings.count, 1)
        XCTAssertEqual(findings.first?.rule, .controlLostAtLargeType)
        XCTAssertEqual(findings.first?.element, "label:Listen")
    }

    func testNoControlIsReportedLostWhenAllSurvive() {
        let tree = AXNode.make(type: .other, children: [
            AXNode.make(type: .button, label: "Take the quiz", path: [0]),
        ])
        XCTAssertTrue(
            AccessibilityRules.lostControls(base: tree, large: tree, surface: surface).isEmpty
        )
    }

    // MARK: - Focus order

    func testFocusOrderThatJumpsUpTheScreenIsFound() {
        let tree = AXNode.make(type: .other, frame: CGRect(x: 0, y: 0, width: 402, height: 874), children: [
            AXNode.make(
                type: .staticText,
                label: "Second paragraph",
                frame: CGRect(x: 16, y: 200, width: 370, height: 40),
                path: [0]
            ),
            AXNode.make(
                type: .staticText,
                label: "Chapter heading",
                frame: CGRect(x: 16, y: 100, width: 370, height: 40),
                path: [1]
            ),
        ])
        assertOnly(.focusOrderInversion, in: tree)
    }

    func testReadingOrderIsNotFlagged() {
        let tree = AXNode.make(type: .other, frame: CGRect(x: 0, y: 0, width: 402, height: 874), children: [
            AXNode.make(
                type: .staticText,
                label: "Chapter heading",
                frame: CGRect(x: 16, y: 100, width: 370, height: 40),
                path: [0]
            ),
            AXNode.make(
                type: .staticText,
                label: "Second paragraph",
                frame: CGRect(x: 16, y: 200, width: 370, height: 40),
                path: [1]
            ),
        ])
        XCTAssertTrue(AccessibilityRules.evaluate(tree, surface: surface).isEmpty)
    }

    func testOverlappingCompositionsAreNotJudgedAsReadingOrder() {
        // A ZStack, an overlay or a pager has no reading order to disagree with,
        // so the rule declines to guess rather than producing a finding whose
        // owner could not act on it.
        let tree = AXNode.make(type: .other, frame: CGRect(x: 0, y: 0, width: 402, height: 874), children: [
            AXNode.make(
                type: .staticText,
                label: "Page two",
                frame: CGRect(x: 0, y: 100, width: 402, height: 400),
                path: [0]
            ),
            AXNode.make(
                type: .staticText,
                label: "Page one",
                frame: CGRect(x: 0, y: 100, width: 402, height: 400),
                path: [1]
            ),
        ])
        XCTAssertTrue(AccessibilityRules.evaluate(tree, surface: surface).isEmpty)
    }

    // MARK: - The routing ledger

    func testEveryLedgerRowIsUniqueAndFullyNamed() {
        var seen: Set<String> = []
        for routed in AccessibilityLedger.routed {
            XCTAssertTrue(
                seen.insert(routed.ledgerKey).inserted,
                "Duplicate routing ledger row \(routed.ledgerKey)"
            )
            XCTAssertFalse(routed.surface.isEmpty, "A routed defect must name its surface")
            XCTAssertFalse(routed.element.isEmpty, "A routed defect must name its element")
            XCTAssertFalse(routed.owner.isEmpty, "A routed defect must name its owning package")
            XCTAssertFalse(
                routed.expectation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "A routed defect must state the expectation it fails"
            )
        }
    }

    func testTheLedgerRoutesOnlyTheExactFindingItNames() {
        guard let routed = AccessibilityLedger.routed.first else {
            // An empty ledger is the intended steady state; there is then no
            // routing behaviour to prove beyond the rules above.
            return
        }
        let exact = AXFinding(
            surface: routed.surface,
            rule: routed.rule,
            element: routed.element,
            detail: "measured on this run"
        )
        XCTAssertNotNil(AccessibilityLedger.route(exact))

        let neighbouring = AXFinding(
            surface: routed.surface,
            rule: routed.rule,
            element: routed.element + " (a different control)",
            detail: "measured on this run"
        )
        XCTAssertNil(
            AccessibilityLedger.route(neighbouring),
            "The ledger must route one named element, never a class of them"
        )
    }

    // MARK: - Helpers

    private func assertOnly(
        _ rule: AXRule,
        in tree: AXNode,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let findings = AccessibilityRules.evaluate(tree, surface: surface)
        XCTAssertEqual(
            findings.map(\.rule),
            [rule],
            "Expected exactly one \(rule.rawValue) finding, got: \(findings)",
            file: file,
            line: line
        )
    }
}
