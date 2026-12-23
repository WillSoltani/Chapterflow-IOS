import XCTest

/// The red proof for the parts of the matrix that make a certificate
/// falsifiable rather than decorative.
///
/// ``AccessibilityRuleSelfTests`` proves every rule fails on a defect. What is
/// proved here is the machinery around the rules — the machinery whose failure
/// would not make a rule wrong, it would make the certificate *empty*:
///
/// - **Keys name one element.** Two controls that share an identifier must not
///   share a key, or one ledger row absorbs both and a third control with the
///   same defect is routed in silence.
/// - **AX5 has to have taken effect.** A pass that laid out identically to the
///   default pass has not certified AX5, and the check that says so is proved
///   to fail on two identical captures.
/// - **The ledger cannot rot into a suppression list.** A row that stops
///   reproducing is found; a row that still reproduces is not; and a finding no
///   row names stays unrouted.
/// - **A capture is taken at rest.** A screen that is leaving is told apart from
///   the one being certified, and the wait never hides a control that stays off
///   the side.
///
/// Each of these runs without an app, a simulator or a lane. The two lane-level
/// halves — the matrix going red on an unrouted defect and on a stale row — are
/// recorded as revision-stamped log excerpts in `docs/ACCESSIBILITY-MATRIX.md`.
final class AccessibilityExactnessSelfTests: XCTestCase {

    private let surface = "Self-test surface"

    // MARK: - Keys name one element, never a class of them

    /// Two book cards, each with a save control identified `bookmark`. Before
    /// the keys were disambiguated both keyed as `id:bookmark`, one ledger row
    /// absorbed both, and a third card with the same defect would have been
    /// routed in silence.
    private func twoCardsSharingAnIdentifier() -> AXNode {
        AXNode.capturedLike(
            AXNode.make(type: .other, children: [
                AXNode.make(type: .other, label: "Atomic Habits, by James Clear", children: [
                    AXNode.make(type: .button, identifier: "bookmark", label: "Save for later"),
                ]),
                AXNode.make(type: .other, label: "Deep Work, by Cal Newport", children: [
                    AXNode.make(type: .button, identifier: "bookmark", label: "Save for later"),
                ]),
            ])
        )
    }

    func testTwoControlsSharingAnIdentifierGetDifferentKeys() {
        let keys = twoCardsSharingAnIdentifier().flattened
            .filter { $0.identifier == "bookmark" }
            .map(\.key)
        XCTAssertEqual(
            keys,
            [
                "id:bookmark in \"Atomic Habits, by James Clear\"",
                "id:bookmark in \"Deep Work, by Cal Newport\"",
            ],
            "A key must name one control. Two controls that share an identifier "
                + "are told apart by what contains them."
        )
    }

    func testEveryKeyInACaptureIsUnique() {
        // Even when the containing label is shared too: the index path is unique
        // by construction, which is what makes exactness a guarantee rather than
        // a hope about how the app happens to be labelled.
        let tree = AXNode.capturedLike(
            AXNode.make(type: .other, label: "Saved books", children: [
                AXNode.make(type: .button, identifier: "bookmark", label: "Save for later"),
                AXNode.make(type: .button, identifier: "bookmark", label: "Save for later"),
                AXNode.make(type: .button, identifier: "bookmark", label: "Save for later"),
            ])
        )
        let keys = tree.flattened.map(\.key)
        XCTAssertEqual(
            Set(keys).count,
            keys.count,
            "Two nodes in one capture share a key: \(keys)"
        )
        XCTAssertEqual(
            keys.filter { $0.hasPrefix("id:bookmark") },
            ["id:bookmark at 0", "id:bookmark at 1", "id:bookmark at 2"]
        )
    }

    func testAThirdControlWithTheSameDefectIsNotRoutedByTheRowsForTheFirstTwo() {
        let ledgerKeysForTheFirstTwo: Set<String> = [
            "id:bookmark in \"Atomic Habits, by James Clear\"",
            "id:bookmark in \"Deep Work, by Cal Newport\"",
        ]
        let threeCards = AXNode.capturedLike(
            AXNode.make(type: .other, children: [
                AXNode.make(type: .other, label: "Atomic Habits, by James Clear", children: [
                    AXNode.make(type: .button, identifier: "bookmark", label: "Save for later"),
                ]),
                AXNode.make(type: .other, label: "Deep Work, by Cal Newport", children: [
                    AXNode.make(type: .button, identifier: "bookmark", label: "Save for later"),
                ]),
                AXNode.make(type: .other, label: "Third Book, by Someone Else", children: [
                    AXNode.make(type: .button, identifier: "bookmark", label: "Save for later"),
                ]),
            ])
        )
        let unrouted = threeCards.flattened
            .filter { $0.identifier == "bookmark" }
            .map(\.key)
            .filter { !ledgerKeysForTheFirstTwo.contains($0) }
        XCTAssertEqual(
            unrouted,
            ["id:bookmark in \"Third Book, by Someone Else\""],
            "A new defect of a kind already routed must still be a new finding"
        )
    }

    func testOneOfTwoIdenticallyIdentifiedControlsLostAtAX5IsFound() {
        // The collision this closes also blinded `lostControls`: a survivor set
        // keyed on a shared key could not see one of the two disappear.
        let base = twoCardsSharingAnIdentifier()
        let large = AXNode.capturedLike(
            AXNode.make(type: .other, children: [
                AXNode.make(type: .other, label: "Atomic Habits, by James Clear", children: [
                    AXNode.make(type: .button, identifier: "bookmark", label: "Save for later"),
                ]),
                AXNode.make(type: .other, label: "Deep Work, by Cal Newport"),
            ])
        )
        let findings = AccessibilityRules.lostControls(base: base, large: large, surface: surface)
        XCTAssertEqual(findings.map(\.element), ["id:bookmark in \"Deep Work, by Cal Newport\""])
    }

    func testAControlIsNotReportedLostWhenOnlyItsQualifierChanged() {
        // The other half of comparing two captures: at the default size one card
        // is realized and its save control needs no qualifier; at AX5 two are,
        // and both do. The control did not go anywhere, and a comparison made on
        // the KEY would have reported it lost — which is why cross-capture
        // matching is on `scopedIdentity`, a property of the node and its
        // ancestors rather than of the capture it appeared in.
        let base = AXNode.capturedLike(
            AXNode.make(type: .other, children: [
                AXNode.make(type: .other, label: "Atomic Habits, by James Clear", children: [
                    AXNode.make(type: .button, identifier: "bookmark", label: "Save for later"),
                ]),
            ])
        )
        XCTAssertEqual(
            base.flattened.first { $0.identifier == "bookmark" }?.key,
            "id:bookmark",
            "One card on the surface needs no qualifier"
        )
        let large = twoCardsSharingAnIdentifier()
        XCTAssertTrue(
            AccessibilityRules.lostControls(base: base, large: large, surface: surface).isEmpty
        )
    }

    // MARK: - AX5 has to have taken effect

    func testTwoIdenticalCapturesAreNotAcceptedAsAnAX5Pass() {
        let capture = AXNode.capturedLike(
            AXNode.make(type: .other, children: [
                AXNode.make(
                    type: .staticText,
                    label: "Atomic Habits",
                    frame: CGRect(x: 16, y: 100, width: 370, height: 22)
                ),
            ])
        )
        let effect = AccessibilityRules.largeTypeEffect(base: capture, large: capture)
        XCTAssertFalse(
            effect.grew,
            "A surface that laid out identically at AX5 has not certified AX5"
        )
        XCTAssertEqual(effect.sharedElements, 1)
    }

    func testASurfaceThatLaysOutTallerAtAX5IsAcceptedAsAnAX5Pass() {
        let base = AXNode.capturedLike(
            AXNode.make(type: .other, children: [
                AXNode.make(
                    type: .staticText,
                    label: "Atomic Habits",
                    frame: CGRect(x: 16, y: 100, width: 370, height: 22)
                ),
            ])
        )
        let large = AXNode.capturedLike(
            AXNode.make(type: .other, children: [
                AXNode.make(
                    type: .staticText,
                    label: "Atomic Habits",
                    frame: CGRect(x: 16, y: 100, width: 370, height: 58)
                ),
            ])
        )
        XCTAssertTrue(AccessibilityRules.largeTypeEffect(base: base, large: large).grew)
    }

    // MARK: - A capture is taken at rest

    private let screen = CGRect(x: 0, y: 0, width: 402, height: 874)

    /// A screen with one button at `minX`, as a capture of the application.
    private func screenWithButton(
        minX: CGFloat,
        value: String = "",
        leaving: [AXNode] = []
    ) -> AXNode {
        AXNode.capturedLike(
            AXNode.make(type: .other, label: "ChapterFlow", frame: screen, children: leaving + [
                AXNode.make(
                    type: .button,
                    label: "Resend code",
                    value: value,
                    frame: CGRect(x: minX, y: 500, width: 200, height: 44)
                ),
            ])
        )
    }

    func testAScreenThatDidNotMoveIsAtRest() {
        XCTAssertEqual(
            AXRest.verdict(from: screenWithButton(minX: 24), to: screenWithButton(minX: 24.3)),
            .atRest
        )
    }

    func testAScreenStillSlidingInIsMoving() {
        XCTAssertEqual(
            AXRest.verdict(from: screenWithButton(minX: 60), to: screenWithButton(minX: 24)),
            .moving("button label:Resend code")
        )
    }

    func testAScreenThatIsRemovedBetweenTheCapturesIsMoving() {
        let previous = AXNode.make(type: .button, label: "Create an account")
        XCTAssertEqual(
            AXRest.verdict(
                from: screenWithButton(minX: 24, leaving: [previous]),
                to: screenWithButton(minX: 24)
            ),
            .moving("3 elements became 2")
        )
    }

    func testAnElementReplacedByAnotherInTheSamePlaceIsMoving() {
        let first = AXNode.make(type: .other, identifier: "onboarding-valueprop-1")
        let second = AXNode.make(type: .other, identifier: "onboarding-valueprop-2")
        XCTAssertEqual(
            AXRest.verdict(from: first, to: second),
            .moving("other id:onboarding-valueprop-2")
        )
    }

    func testAnOutgoingScreenThatStandsStillPastTheSideIsNotAtRest() {
        // What a UIKit push publishes from its first frame to its last: the
        // outgoing screen at its final place, 30 % past the leading edge.
        let previous = AXNode.make(
            type: .button,
            label: "Create an account",
            frame: CGRect(x: -89, y: 502, width: 338, height: 64)
        )
        let pushing = screenWithButton(minX: 24, leaving: [previous])
        XCTAssertEqual(
            AXRest.verdict(from: pushing, to: pushing),
            .pastTheSide("label:Create an account"),
            "Two equal captures of a push in progress must not pass for a settled screen"
        )
    }

    func testAValueThatChangesInPlaceIsNotMovement() {
        XCTAssertEqual(
            AXRest.verdict(
                from: screenWithButton(minX: 24, value: "0:01"),
                to: screenWithButton(minX: 24, value: "0:02")
            ),
            .atRest
        )
    }

    func testAControlThatRestsPastTheSideIsStillReported() {
        // The wait may only delay a capture. When it ends the control is still
        // in the tree and the rule still finds it.
        let defect = screenWithButton(minX: 300)
        XCTAssertEqual(AXRest.verdict(from: defect, to: defect), .pastTheSide("label:Resend code"))
        XCTAssertEqual(
            AccessibilityRules.evaluate(defect, surface: surface).map(\.rule),
            [.horizontallyClipped]
        )
    }

    // MARK: - The routing ledger

    func testAStaleLedgerRowIsFound() {
        guard let routed = AccessibilityLedger.routed.first else { return }
        XCTAssertEqual(
            AccessibilityLedger.staleRows(
                certifiedSurfaces: [routed.surface],
                reproduced: []
            ).contains(where: { $0.ledgerKey == routed.ledgerKey }),
            true,
            "A row claiming a defect the run certified without reproducing is stale"
        )
    }

    func testAReproducedLedgerRowIsNotReportedStale() {
        guard let routed = AccessibilityLedger.routed.first else { return }
        XCTAssertFalse(
            AccessibilityLedger.staleRows(
                certifiedSurfaces: [routed.surface],
                reproduced: Set(AccessibilityLedger.routed(for: routed.surface).map(\.ledgerKey))
            ).contains { $0.ledgerKey == routed.ledgerKey }
        )
    }

    func testARowIsNotReportedStaleOnASurfaceTheRunDidNotCertify() {
        guard let routed = AccessibilityLedger.routed.first else { return }
        XCTAssertTrue(
            AccessibilityLedger.staleRows(certifiedSurfaces: [], reproduced: []).isEmpty,
            "A surface that was not certified proves nothing about \(routed.surface)"
        )
    }

    func testAFindingWithNoLedgerRowIsUnrouted() {
        let invented = AXFinding(
            surface: "A surface no ledger row names",
            rule: .undersizedTarget,
            element: "id:nothing-routes-this",
            detail: "measured on this run"
        )
        XCTAssertEqual(AccessibilityLedger.unrouted([invented]), [invented])
    }
}
