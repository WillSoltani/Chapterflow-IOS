import UIKit
import XCTest

/// Reads the accessibility settings the device is actually in.
///
/// The XCUITest runner is an app on the same simulator as the app under test, so
/// a system-wide accessibility setting read here is the setting the app is
/// rendering under. That makes it a measurement rather than a restatement of the
/// command the lane script ran — the difference between "Reduce Motion was
/// requested" and "Reduce Motion is on".
///
/// Main-actor isolated because `UIAccessibility` and `UITraitCollection.current`
/// are: reading them off the main actor is what the SDK forbids, and the
/// matrix's whole claim is that these values are *measured* on the device the
/// app is rendering on.
@MainActor
enum AXEnvironmentProbe {

    /// Setting name (as the lane declares it) → whether the device is in it.
    static var observedSettings: [(name: String, isOn: Bool)] {
        [
            ("reduce_motion", UIAccessibility.isReduceMotionEnabled),
            ("reduce_transparency", UIAccessibility.isReduceTransparencyEnabled),
            ("increase_contrast", UIAccessibility.isDarkerSystemColorsEnabled),
            ("dark", UITraitCollection.current.userInterfaceStyle == .dark),
        ]
    }

    static var description: String {
        observedSettings.map { "\($0.name)=\($0.isOn)" }.joined(separator: " ")
    }
}

/// The Dynamic Type sizes every certified surface is measured at.
///
/// Both are **pinned by launch argument** rather than inherited from whatever
/// the simulator happens to be set to, so a certificate cannot silently be a
/// certificate about the default size twice.
enum AXTypeSize: String, CaseIterable {
    /// `UICTContentSizeCategoryL` — the shipping default.
    case standard
    /// `UICTContentSizeCategoryAccessibilityXXXL` — AX5, the largest size iOS
    /// offers and the one WP-AX-02 certifies through.
    case ax5

    var contentSizeCategoryName: String {
        switch self {
        case .standard: return "UICTContentSizeCategoryL"
        case .ax5: return "UICTContentSizeCategoryAccessibilityXXXL"
        }
    }

    var launchArguments: [String] {
        ["-UIPreferredContentSizeCategoryName", contentSizeCategoryName]
    }
}

/// Base class for the WP-AX-02 accessibility matrix.
///
/// It adds four things to ``JourneyTestCase``, and each one exists to stop a
/// specific way an accessibility certificate can be a lie:
///
/// 1. **Revision binding.** The matrix refuses to certify unless it is told the
///    exact revision it is running against (`CF_AX_MATRIX_REVISION`, supplied by
///    `scripts/accessibility-matrix.sh`). A certificate that does not name a
///    commit rots into a claim about an app nobody can identify.
/// 2. **Environment binding.** The lane declares which accessibility settings it
///    turned on; this class **measures** them on the device and fails when the
///    device disagrees. Nothing is reported as honoured that was not observed.
/// 3. **Two type sizes, pinned and verified.** Every surface is captured at the
///    default size and at AX5, and the AX5 pass has to prove it took effect by
///    changing the measured layout — not by having been asked for.
/// 4. **A routing ledger with no wildcards.** Findings that are not routed fail
///    the lane; routed rows that are no longer reproduced fail it too.
class AccessibilityMatrixTestCase: JourneyTestCase {

    // MARK: - Lane binding

    /// The exact revision this run certifies.
    static var certifiedRevision: String {
        ProcessInfo.processInfo.environment["CF_AX_MATRIX_REVISION"] ?? ""
    }

    /// The accessibility settings the lane says it enabled, comma separated.
    /// Empty means "the device defaults", which is itself a declaration.
    static var declaredEnvironment: String {
        ProcessInfo.processInfo.environment["CF_AX_MATRIX_ENVIRONMENT"] ?? ""
    }

    // MARK: - State

    private(set) var typeSize: AXTypeSize = .standard
    private var captures: [String: [AXTypeSize: AXNode]] = [:]
    private var findings: [AXFinding] = []
    private var unrouted: [AXFinding] = []
    private var reproducedLedgerKeys: Set<String> = []
    private var certifiedSurfaces: [String] = []
    private var notCertified: [(surface: String, reason: String)] = []
    private var didFinish = false

    override var journeyLaunchEnvironment: [String: String] { [:] }

    override var extraLaunchArguments: [String] { typeSize.launchArguments }

    /// The `async` fixture hook — see ``CFUITestCase/setUp()``.
    ///
    /// It carries what used to be two hooks, `setUpWithError()` and `setUp()`,
    /// in the order XCTest ran them: the certifiability check FIRST, because a
    /// matrix run that is going to skip must skip before the app is launched,
    /// then the inherited launch, then this class's own allowance.
    override func setUp() async throws {
        try requireCertifiableEnvironment()
        try await super.setUp()
        // Two full passes over a surface group, each with its own 240 s journey
        // budget. This is the harness-level stop for the case the budget cannot
        // see, and it is a bound that fails rather than hangs.
        executionTimeAllowance = 900
    }

    /// Refuses to run unless the lane said what it is certifying.
    ///
    /// A **skip**, not a failure, and the distinction is deliberate. The generic
    /// `-only-testing:ChapterFlowUITests` lane in CI is not the matrix lane: it
    /// does not stamp a revision, and a matrix run there would be a certificate
    /// about an unnamed build. Failing would turn every generic UI-test run red
    /// for a reason that has nothing to do with the app.
    ///
    /// This cannot become a silent hole. `scripts/accessibility-matrix.sh`
    /// verifies that each of its runs actually emitted the expected number of
    /// certificates and fails the lane when it did not — so a matrix lane whose
    /// binding failed to propagate is red, not green-and-empty.
    private func requireCertifiableEnvironment() throws {
        guard !Self.certifiedRevision.isEmpty else {
            throw XCTSkip(
                """
                The accessibility matrix will not certify an unnamed revision, so \
                it does not run outside its own lane.

                Run it with scripts/accessibility-matrix.sh, which stamps \
                CF_AX_MATRIX_REVISION with the exact commit (suffixed -dirty when \
                the tree is not clean), sets and declares the accessibility \
                settings, and checks that certificates were actually produced.
                """
            )
        }
        assertDeclaredEnvironmentIsTheObservedOne()
    }

    override func tearDown() async throws {
        if !captures.isEmpty && !didFinish {
            XCTFail(
                "A matrix test captured surfaces and never called "
                    + "certifyAcrossTypeSizes() — the cross-size rules and the "
                    + "certificate would both have been skipped."
            )
        }
        try await super.tearDown()
    }

    // MARK: - Binding assertions

    /// Compares the settings the lane declared with the settings the device
    /// reports, and fails on any disagreement in either direction.
    ///
    /// The runner and the app under test are the same device, so a system
    /// accessibility setting read here is the one the app is rendering under.
    /// This is the whole reason the certificate is allowed to mention Reduce
    /// Motion at all: without it, "reduce motion honoured" would rest on a
    /// `simctl` command having been typed, not on the setting being on.
    private func assertDeclaredEnvironmentIsTheObservedOne() {
        let declared = Set(
            Self.declaredEnvironment
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        )
        for (name, observed) in AXEnvironmentProbe.observedSettings {
            let wasDeclared = declared.contains(name)
            XCTAssertEqual(
                wasDeclared,
                observed,
                """
                The lane declared CF_AX_MATRIX_ENVIRONMENT=\
                "\(Self.declaredEnvironment)" but the device reports \
                \(name) = \(observed). A certificate may not claim an \
                accessibility setting the device is not in, or omit one it is.
                """
            )
        }
    }

    // MARK: - Passes

    /// Runs `body` with the app freshly launched at `size`.
    ///
    /// The relaunch is what pins the type size: `UIPreferredContentSizeCategoryName`
    /// is read at launch, so changing it in place would leave the app at the
    /// size it started with while the test believed otherwise.
    func pass(
        _ size: AXTypeSize,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () throws -> Void
    ) rethrows {
        typeSize = size
        app.launchArguments = size.launchArguments
        app.terminate()
        robot.waitUntil("the app to terminate before the \(size) pass", timeout: 30, file: file, line: line) {
            self.app.state == .notRunning
        }
        app.launch()
        budget.start()
        try body()
    }

    /// Waits up to `seconds` for `condition`, and reports whether it held.
    ///
    /// Bounded and **non-asserting**, which is the point: the matrix has steps
    /// whose outcome is information rather than a verdict — did the sheet
    /// present, did the pager advance, did the quiz offer submission — and each
    /// of those is recorded by ``recordNotCertified(_:reason:)`` instead of
    /// ending the journey. It cannot hang: `XCTWaiter`'s timeout is the bound.
    @discardableResult
    func settle(for seconds: TimeInterval, until condition: @escaping () -> Bool) -> Bool {
        if condition() { return true }
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in condition() },
            object: nil
        )
        return XCTWaiter.wait(for: [expectation], timeout: seconds) == .completed
    }

    // MARK: - Certification

    /// How far apart the two captures that decide "at rest" are taken.
    private static let restInterval: TimeInterval = 0.5
    /// The longest one surface may take to come to rest. A push at a tenth of
    /// the normal speed takes about five seconds.
    private static let restBound: TimeInterval = 10

    /// Captures `element` once the screen has come to rest (``AXRest``).
    ///
    /// Existence becomes true while the incoming screen is still arriving, and
    /// the outgoing one is in the tree until the transition ends. Bounded, by
    /// ``restBound`` and by what is left of the journey's budget: a surface that
    /// never comes to rest is still captured and judged, and the log says so.
    private func captureAtRest(_ surface: String, of element: XCUIElement) throws -> AXNode {
        let started = Date()
        let bound = min(Self.restBound, budget.limit - budget.elapsed)
        var earlier = try AXNode.capture(element)
        while true {
            _ = XCTWaiter.wait(
                for: [XCTestExpectation(description: "the interval between two captures")],
                timeout: Self.restInterval
            )
            let later = try AXNode.capture(element)
            let verdict = AXRest.verdict(from: earlier, to: later)
            if verdict == .atRest { return later }
            let waited = Date().timeIntervalSince(started)
            if waited >= bound {
                print(
                    "CF-AX-NOT-AT-REST: \(surface) at \(typeSize.rawValue) never came to rest in "
                        + String(format: "%.1f", waited) + " s (\(verdict)); captured as it was"
                )
                return later
            }
            earlier = later
        }
    }

    /// Captures `element` as `surface` once it has come to rest, evaluates every
    /// rule, and records the result for the certificate.
    ///
    /// Capturing the application element rather than a subtree is deliberate:
    /// the frame the rules measure "on screen" against is then the device's, and
    /// chrome that overlays the surface (the tab bar, the mini player) is part
    /// of what a user meets there.
    func certify(
        _ surface: String,
        of element: XCUIElement? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard checkBudget(for: surface, file: file, line: line) else { return }
        let root: AXNode
        do {
            root = try captureAtRest(surface, of: element ?? app)
        } catch {
            XCTFail(
                "Could not read the accessibility tree for \(surface): \(error). "
                    + "A surface that cannot be read is not a surface that passes.",
                file: file,
                line: line
            )
            return
        }
        captures[surface, default: [:]][typeSize] = root
        if !certifiedSurfaces.contains(surface) { certifiedSurfaces.append(surface) }
        record(
            AccessibilityRules.evaluate(root, surface: surface),
            at: typeSize,
            file: file,
            line: line
        )
    }

    /// Records that a surface exists and was NOT certified, with the reason.
    ///
    /// The alternative — quietly not certifying it — is the failure mode this
    /// whole package is against: a certificate that lists what it managed to
    /// check and is silent about what it could not. Every call here appears in
    /// the certificate under `notCertified`.
    func recordNotCertified(_ surface: String, reason: String) {
        guard !notCertified.contains(where: { $0.surface == surface }) else { return }
        notCertified.append((surface, reason))
    }

    /// Runs the rules that need both type sizes, then emits the certificate.
    ///
    /// Must be called by every matrix test; ``tearDown()`` fails the test when it
    /// was not, so a surface cannot be captured and then quietly not certified.
    func certifyAcrossTypeSizes(file: StaticString = #filePath, line: UInt = #line) {
        didFinish = true
        // Navigation is over, so every remaining assertion is a report rather
        // than a step: they all run, and the certificate names all of them.
        continueAfterFailure = true
        for surface in certifiedSurfaces {
            guard let base = captures[surface]?[.standard],
                  let large = captures[surface]?[.ax5]
            else {
                // A surface reached in one pass and not the other is only
                // acceptable when the run said why it was not reached; that
                // record is already in the certificate.
                if notCertified.contains(where: { $0.surface == surface }) { continue }
                XCTFail(
                    "\(surface) was certified at one type size only, with no recorded "
                        + "reason. WP-AX-02 certifies every surface at the default size "
                        + "and at AX5, or records why it could not.",
                    file: file,
                    line: line
                )
                continue
            }
            assertLargeTypeTookEffect(surface: surface, base: base, large: large, file: file, line: line)
            record(
                AccessibilityRules.lostControls(base: base, large: large, surface: surface),
                at: .ax5,
                file: file,
                line: line
            )
        }
        assertEveryRoutedDefectIsStillReproduced(file: file, line: line)
        reportUnroutedDefects(file: file, line: line)
        emitCertificate()
    }

    // MARK: - Recording

    /// Records findings without failing yet.
    ///
    /// Deliberately not one `XCTFail` per finding: `continueAfterFailure` is
    /// false for these journeys (a failed navigation step must stop rather than
    /// drive an app that is not where the test thinks it is), so failing on the
    /// first defect would abort the journey and report ONE defect per run. A
    /// matrix that can only ever show you its first finding is a matrix you have
    /// to run N times to read. Everything is collected and reported together by
    /// ``certifyAcrossTypeSizes(file:line:)``.
    private func record(
        _ newFindings: [AXFinding],
        at size: AXTypeSize,
        file: StaticString,
        line: UInt
    ) {
        for finding in newFindings {
            findings.append(finding)
            guard let routed = AccessibilityLedger.route(finding) else {
                unrouted.append(
                    AXFinding(
                        surface: finding.surface,
                        rule: finding.rule,
                        element: finding.element,
                        detail: "\(finding.detail) [at \(size.rawValue) type size]"
                    )
                )
                continue
            }
            reproducedLedgerKeys.insert(routed.ledgerKey)
        }
    }

    private func reportUnroutedDefects(file: StaticString, line: UInt) {
        guard !unrouted.isEmpty else { return }
        let listed = unrouted.map { "  - \($0)" }.joined(separator: "\n")
        XCTFail(
            """
            \(unrouted.count) accessibility defect(s) on certified surfaces, none of \
            them routed:

            \(listed)

            WP-AX-02 certifies; it does not fix source. Either the owning package \
            fixes it, or it is added to AccessibilityLedger.routed with its exact \
            surface, rule, element, owner and the expectation it fails — after which \
            this matrix reports CERTIFIED_WITH_ROUTED_DEFECTS, never CERTIFIED.
            """,
            file: file,
            line: line
        )
    }

    /// Fails when a routed row for a certified surface was not reproduced.
    ///
    /// The ledger is a set of claims about live defects, so a row that no longer
    /// reproduces is a false statement in a committed file, whether the defect
    /// was fixed or the row was speculative.
    private func assertEveryRoutedDefectIsStillReproduced(file: StaticString, line: UInt) {
        let stale = AccessibilityLedger.staleRows(
            certifiedSurfaces: certifiedSurfaces,
            reproduced: reproducedLedgerKeys
        )
        for routed in stale {
            XCTFail(
                """
                Stale routing ledger row: \(routed.ledgerKey)
                owned by \(routed.owner)

                The matrix certified \(routed.surface) and did not reproduce this \
                defect. Remove the row — a ledger that outlives its defect \
                makes the certificate claim damage the app no longer has.
                """,
                file: file,
                line: line
            )
        }
    }

    /// Proves the AX5 pass was actually rendered at AX5.
    ///
    /// The measurement is the product's own layout — at least one element that
    /// is on the surface at both sizes has to be taller at AX5 — and it is made
    /// by ``AccessibilityRules/largeTypeEffect(base:large:)``, a pure function
    /// the self-tests prove FAILS on two identical captures. What lives here is
    /// only the reporting, so this assertion is not the one thing in the matrix
    /// that has never been seen red.
    private func assertLargeTypeTookEffect(
        surface: String,
        base: AXNode,
        large: AXNode,
        file: StaticString,
        line: UInt
    ) {
        let effect = AccessibilityRules.largeTypeEffect(base: base, large: large)
        XCTAssertTrue(
            effect.grew,
            """
            \(surface) laid out identically at AX5 and at the default type size, \
            across \(effect.sharedElements) shared elements. Either the surface uses \
            fixed sizes that do not scale, or the AX5 launch argument did not \
            take — and in both cases the matrix has NOT certified AX5.
            """,
            file: file,
            line: line
        )
    }

    private func checkBudget(for surface: String, file: StaticString, line: UInt) -> Bool {
        robot.checkBudget("certifying \(surface)", file: file, line: line)
    }

    // MARK: - Certificate

    /// The mutually-exclusive control groups whose selected state this run
    /// measured, as the certificate reports them.
    ///
    /// Reported because a passing selection claim is otherwise invisible: a
    /// certificate with no `unannounced-selection` finding reads identically
    /// whether the groups were measured and correct or no group was declared
    /// for these surfaces at all. The count is the declarations this run
    /// actually evaluated — groups on surfaces it certified — not the size of
    /// the table.
    private var measuredSelectionGroups: String {
        let groups = certifiedSurfaces.flatMap { AccessibilitySelectionGroups.groups(for: $0) }
        guard !groups.isEmpty else { return "0 — none declared for these surfaces" }
        var names: [String] = []
        for name in groups.map(\.name) where !names.contains(name) { names.append(name) }
        return "\(groups.count) (\(names.joined(separator: ", ")))"
    }

    /// Prints the machine-readable certificate line the lane script collects.
    ///
    /// Printed rather than written to disk on purpose: the certificate belongs
    /// to the *run*, and a file inside the checkout would be a certificate that
    /// survives the revision it was made for.
    private func emitCertificate() {
        let verdict: String
        if !unrouted.isEmpty {
            verdict = "NOT_CERTIFIED"
        } else if findings.isEmpty {
            verdict = "CERTIFIED"
        } else {
            verdict = "CERTIFIED_WITH_ROUTED_DEFECTS"
        }
        let routedLines = findings.map { finding -> String in
            let owner = AccessibilityLedger.route(finding)?.owner ?? "UNROUTED"
            return "      - \(finding) [owner: \(owner)]"
        }
        let body = ([
            "CF-AX-CERTIFICATE",
            "  test: \(name)",
            "  revision: \(Self.certifiedRevision)",
            "  environment: \(Self.declaredEnvironment.isEmpty ? "device-defaults" : Self.declaredEnvironment)",
            "  observed: \(AXEnvironmentProbe.description)",
            "  typeSizes: \(AXTypeSize.allCases.map(\.contentSizeCategoryName).joined(separator: ", "))",
            "  surfaces: \(certifiedSurfaces.joined(separator: ", "))",
            "  selectionGroups: \(measuredSelectionGroups)",
            "  verdict: \(verdict)",
            "  routedDefects: \(findings.count)",
            "  notCertified: \(notCertified.count)",
        ]
            + notCertified.map { "      - \($0.surface): \($0.reason)" }
            + routedLines).joined(separator: "\n")
        print(body)
    }
}
