// swiftlint:disable file_length
import XCTest

// MARK: - Environment keys

/// Environment variable keys used by the XCUITest stub infrastructure.
/// Set these in ``XCUIApplication.launchEnvironment`` before calling ``launch()``.
enum TestEnv {
    /// Set to "1" to register ``CFStubURLProtocol`` and serve fixture JSON for all requests.
    static let stubServer  = "CF_STUB_SERVER"
    /// Set with both hermetic flags to activate a fixed in-memory test session.
    static let bypassAuth  = "CF_UITEST_BYPASS_AUTH"
    /// Set with the stub server to select the explicit synthetic API/Cognito config.
    static let hermeticConfiguration = "CF_HERMETIC_TEST_CONFIGURATION"
    /// Set to exercise the invalid-configuration root using safe placeholders.
    static let invalidConfiguration = "CF_INVALID_TEST_CONFIGURATION"
    /// Holds required storage open so the lightweight first frame is observable.
    static let suspendBootstrapStorage = "CF_BOOTSTRAP_SUSPEND_STORAGE"
    /// Delays protected-data availability, then resumes bootstrap automatically.
    static let waitForProtectedData = "CF_BOOTSTRAP_WAIT_PROTECTED_DATA"
    /// Makes the first storage attempt fail; retry uses the live hermetic path.
    static let failBootstrapStorageOnce = "CF_BOOTSTRAP_FAIL_STORAGE_ONCE"
    /// Fails required session setup after storage succeeds.
    static let failBootstrapSession = "CF_BOOTSTRAP_FAIL_SESSION"
    /// A real on-disk store that is not a database: storage fails, Try Again
    /// included, until the consented reset runs (CL-063).
    static let damagedBootstrapStore = "CF_BOOTSTRAP_DAMAGED_STORE"
    /// The signed-in account's on-disk store is not a database: the account
    /// failure screen shows, Try Again included, until its consented reset.
    static let damagedAccountStore = "CF_SESSION_DAMAGED_ACCOUNT_STORE"
    /// Set to "1" to enable the optional smoke lane (hits real prod API, non-blocking).
    static let realAPI     = "CF_REAL_API"
    /// Set to "1", with the hermetic bypass, to delete the account's durable
    /// state before the app opens it. The declared WP-JOURNEY-01 testing seam —
    /// see ``CFAppLaunchSupport.resetHermeticAccountStateIfRequested``. Without
    /// it a durability journey can be satisfied by the *previous* run's data,
    /// and one journey's outbox residue is counted by the next one.
    static let resetAccountState = "CF_UITEST_RESET_ACCOUNT_STATE"
    /// Set to "1", with the hermetic bypass, to leave the account's onboarding
    /// flag UNSET so the first-run flow is actually presented — see
    /// ``CFAppLaunchSupport.seedHermeticAccountPreferencesIfNeeded``, which
    /// otherwise marks onboarding complete for every hermetic launch. The
    /// WP-ONB-03 first-run journey is the only lane that asks for it; without
    /// it no XCUITest in this target has ever seen the first thirty seconds of
    /// the product.
    static let firstRun = "CF_UITEST_FIRST_RUN"

    /// Comma-separated App Intent names, consumed one per activation, with the
    /// hermetic flags. Stands in for Siri: a UI test cannot ask Siri to run a
    /// shortcut and cannot hand a URL to an app that is already running, so the
    /// lane names the invocations at launch and the app performs the REAL
    /// intent on each activation. See ``HermeticIntentInvocation``.
    static let intentSequence = "CF_UITEST_INTENT_SEQUENCE"
}

// MARK: - WP-INTENTS-01 — shortcut invocation

/// A donated shortcut opens the exact screen it names — from a cold launch (Siri
/// launched the app) and from a warm one (Siri brought it to the front).
///
/// Cold and warm are genuinely different code paths here: the cold invocation
/// lands before the account's session scope is active, so its typed route is
/// preserved and replayed when scope opens; the warm one routes immediately.
/// Both are asserted on the tab the app actually ends up showing.
///
/// ## What this lane does NOT prove
///
/// `HermeticIntentInvocation.consumeNext()` fires from `startRootServices`, so
/// its "cold" invocation always lands AFTER the root view's first body pass has
/// installed the `.onChange` observer. That is one ordering a cold launch can
/// produce, not the only one: Siri launches the app and then calls `perform()`,
/// which can land the route BEFORE the first body pass — and `.onChange` never
/// delivers a value that was already there. This lane cannot construct that
/// ordering, because the seam it uses to stand in for Siri is itself on the
/// activation path. `ColdLaunchIntentRouteTests` in `AppFeatureTests` is what
/// covers it, against `AppModel.consumePendingIntentRoute(from:)` — the drain
/// added on the same seam as the quick action (#6) and the Focus flag (#7b).
final class ShortcutInvocationUITests: CFUITestCase {
    override var extraLaunchEnvironment: [String: String] {
        [TestEnv.intentSequence: "startReview,openLibrary"]
    }

    func testDonatedShortcutOpensTheNamedScreenColdThenWarm() {
        assertShellLoaded()

        // Cold: the app was launched by "Review now".
        assertTabSelected(AppTabTitle.reviews)

        // Warm: already running, then "Open my library".
        XCUIDevice.shared.press(.home)
        app.activate()
        assertTabSelected(AppTabTitle.library)
    }

    /// W4-WIDGETS-INTENTS. The App Shortcut routes still land with the provider
    /// shipped through `AppIntentsPackage` and the quick-action scene delegate
    /// installed, and a route is replayed exactly once: a third activation, with
    /// the intent sequence used up, leaves the reader where the last one put them.
    func testAnExhaustedIntentSequenceReplaysNothingOnTheNextActivation() {
        assertShellLoaded()
        assertTabSelected(AppTabTitle.reviews)

        XCUIDevice.shared.press(.home)
        app.activate()
        assertTabSelected(AppTabTitle.library)

        XCUIDevice.shared.press(.home)
        app.activate()
        assertTabSelected(AppTabTitle.library)
        XCTAssertFalse(
            app.tabBars.buttons[AppTabTitle.reviews].isSelected,
            "A consumed shortcut route was replayed on a later activation"
        )
    }

    /// Bounded, and it FAILS rather than hangs: `wait(for:timeout:)` records a
    /// failure when the predicate never becomes true.
    private func assertTabSelected(
        _ title: String,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let tab = app.tabBars.buttons[title]
        XCTAssertTrue(
            tab.waitForExistence(timeout: timeout),
            "The \(title) tab never appeared",
            file: file,
            line: line
        )
        let selected = expectation(
            for: NSPredicate(format: "isSelected == true"),
            evaluatedWith: tab
        )
        wait(for: [selected], timeout: timeout)
    }

    private enum AppTabTitle {
        static let reviews = "Reviews"
        static let library = "Library"
    }
}

// MARK: - Bootstrap state machine

final class BootstrapPreparingUITests: CFUITestCase {
    override var needsAuth: Bool { false }
    override var extraLaunchEnvironment: [String: String] {
        [TestEnv.suspendBootstrapStorage: "1"]
    }

    func testFirstFrameAppearsBeforeRequiredStorageCompletes() {
        assertExists(
            app.descendants(matching: .any)["bootstrap-preparing"],
            message: "Preparing surface should be the first actionable frame"
        )
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        XCTAssertFalse(app.buttons["Sign In"].exists)
    }
}

final class BootstrapStorageRecoveryUITests: CFUITestCase {
    override var extraLaunchEnvironment: [String: String] {
        [TestEnv.failBootstrapStorageOnce: "1"]
    }

    func testStorageFailureRetriesToTheSingleLiveShell() {
        assertExists(
            app.descendants(matching: .any)["bootstrap-storage-unavailable"],
            message: "Required storage failure should have a dedicated surface"
        )
        XCTAssertTrue(app.staticTexts["Support code: CF-BOOT-STORAGE-STORE-001"].exists)
        XCTAssertFalse(app.tabBars.firstMatch.exists)

        let retry = app.buttons["bootstrap-retry"]
        assertExists(retry)
        retry.tap()

        assertShellLoaded()
        XCTAssertFalse(app.descendants(matching: .any)["bootstrap-storage-unavailable"].exists)
    }
}

final class BootstrapProtectedDataRecoveryUITests: CFUITestCase {
    override var extraLaunchEnvironment: [String: String] {
        [TestEnv.waitForProtectedData: "1"]
    }

    func testProtectedDataWaitRecoversWithoutManualRetry() {
        assertExists(
            app.descendants(matching: .any)["bootstrap-protected-data-waiting"],
            message: "Protected data should use a distinct waiting surface"
        )
        XCTAssertFalse(app.buttons["bootstrap-retry"].exists)
        XCTAssertFalse(app.tabBars.firstMatch.exists)

        assertShellLoaded()
        XCTAssertFalse(
            app.descendants(matching: .any)["bootstrap-protected-data-waiting"].exists
        )
    }
}

final class BootstrapSessionFailureUITests: CFUITestCase {
    override var needsAuth: Bool { false }
    override var extraLaunchEnvironment: [String: String] {
        [TestEnv.failBootstrapSession: "1"]
    }

    func testRequiredSessionFailureNeverPublishesAuthOrTabShell() {
        assertExists(
            app.descendants(matching: .any)["bootstrap-session-configuration-failed"],
            message: "Required session failure should have a dedicated surface"
        )
        XCTAssertTrue(app.staticTexts["Support code: CF-BOOT-SESSION-001"].exists)
        XCTAssertTrue(app.buttons["bootstrap-retry"].exists)
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        XCTAssertFalse(app.buttons["Sign In"].exists)
    }
}

final class BootstrapPrecedenceUITests: CFUITestCase {
    override var needsAuth: Bool { false }
    override var extraLaunchEnvironment: [String: String] {
        [
            TestEnv.invalidConfiguration: "1",
            TestEnv.failBootstrapStorageOnce: "1",
        ]
    }

    func testInvalidConfigurationPrecedesStorageInjection() {
        assertExists(
            app.descendants(matching: .any)["invalid-development-configuration"],
            message: "Invalid configuration must fail before storage starts"
        )
        XCTAssertFalse(app.descendants(matching: .any)["bootstrap-storage-unavailable"].exists)
        XCTAssertFalse(app.buttons["bootstrap-retry"].exists)
    }
}

// MARK: - Base test class

/// Base class for all ChapterFlow XCUITests.
///
/// Subclasses automatically get:
/// - ``CF_STUB_SERVER=1`` → all network calls return fixture data.
/// - ``CF_UITEST_BYPASS_AUTH=1`` when ``needsAuth`` is true → the app
///   presents as signed-in without performing a real Cognito handshake.
///
/// Override ``needsAuth`` to control the auth seeding and
/// ``extraLaunchEnvironment`` to pass additional env vars.
///
/// ## Why this class is `@MainActor`
///
/// `XCUIApplication` and `XCUIElement` are main-actor isolated in the Xcode 26
/// SDK, and XCTest drives a UI test case — `setUp`, the test method, `tearDown`
/// — on the main thread. Before WP-XCUI-CONC-01 that fact lived in a comment,
/// so the compiler saw every `app.…` in this target as a nonisolated read of
/// main-actor state and said so 799 times. A comment is not a guarantee: it
/// cannot stop the next helper from being called off the main thread, and the
/// noise it left behind is exactly the volume in which a *real* isolation
/// defect goes unnoticed.
///
/// Declaring the isolation instead makes the compiler enforce what the comment
/// asserted. Subclasses inherit it, so every flow and journey case in this
/// target is checked without repeating the annotation, and anything that ever
/// does try to touch `app` from another executor is a build error here rather
/// than a race in the lane.
@MainActor
class CFUITestCase: XCTestCase {

    private(set) var app: XCUIApplication! // swiftlint:disable:this implicitly_unwrapped_optional

    /// Return `true` (default) to launch with the triple-gated synthetic session.
    /// Return `false` to start the app in the unauthenticated state.
    var needsAuth: Bool { true }

    /// Additional launch-environment entries applied before ``app.launch()``.
    var extraLaunchEnvironment: [String: String] { [:] }

    /// Additional launch **arguments** applied before ``app.launch()``.
    ///
    /// Separate from ``extraLaunchEnvironment`` because the settings that have
    /// to be pinned per launch — `-UIPreferredContentSizeCategoryName` for the
    /// WP-AX-02 accessibility matrix — are read by UIKit from the argument
    /// domain, not from the environment. Empty for every existing subclass, so
    /// nothing that ran before this existed launches differently.
    var extraLaunchArguments: [String] { [] }

    /// What `setUp`'s launch path did to the real app, in order, as
    /// ``HermeticLaunchEvent`` values (V2-19). Read by
    /// ``HermeticLaunchWiringTests``; nothing else depends on it.
    private(set) var hermeticLaunchEvents: [String] = []

    /// Test seam for ``HermeticLaunchAdoptedInstanceWiringTests`` only (V2-19):
    /// `true` makes the guard's first check report the invalid-configuration
    /// root, so the real terminate-and-relaunch path runs against the real
    /// app. The second check always reads the real screen. `false` for every
    /// other test case.
    class var simulatesAdoptedInstanceAtLaunch: Bool { false }

    /// ## Why the fixture hooks are the `async` ones
    ///
    /// `XCTestCase.setUp()` and `tearDown()` come from Objective-C XCTest and
    /// are `nonisolated`. A synchronous override cannot add isolation — Swift
    /// rejects an override whose isolation differs from the declaration it
    /// overrides — so a sync `setUp()` in this class would keep launching the
    /// app from a nonisolated context and keep emitting the warnings this
    /// package removes. Hopping inside it does not work either: `self` is
    /// task-isolated and non-`Sendable` there, so handing it to a main-actor
    /// closure is a `sending 'self' risks causing data races` error.
    ///
    /// `setUp() async throws` and `tearDown() async throws` are the hooks that
    /// CAN carry the class's isolation, because the caller awaits them. XCTest
    /// runs them for every test in the documented order (async setUp, then
    /// `setUpWithError()`, then sync `setUp()`; teardown in reverse), and every
    /// override in this target uses the async pair so the whole fixture chain
    /// runs in one declared, compiler-checked place. Ordering inside the chain
    /// is unchanged from the synchronous version it replaced.
    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment[TestEnv.stubServer] = "1"
        app.launchEnvironment[TestEnv.hermeticConfiguration] = "1"
        if needsAuth {
            app.launchEnvironment[TestEnv.bypassAuth] = "1"
        }
        for (key, value) in extraLaunchEnvironment {
            app.launchEnvironment[key] = value
        }
        app.launchArguments += extraLaunchArguments
        launchHermeticInstance()
    }

    /// Launches the app and makes sure the instance under test is the one this
    /// test launched with its hermetic environment (V2-19).
    ///
    /// ## Why the first launch could be someone else's process
    ///
    /// `xcodebuild` reinstalls the app right before the first test. When the
    /// previous run left a Live Activity (a streak or reader journey starts
    /// one, and `LiveActivityInstaller` only withdraws it on the *next*
    /// launch), the reinstall dismisses it and `liveactivitiesd` opens the app
    /// in the background, in the same few milliseconds as this test's launch
    /// request. SpringBoard's "terminate for debugging launch request" runs
    /// before that background process exists, so nothing is terminated, and
    /// the activation then adopts the background process: the system launched
    /// it, so it has none of the launch environment above. It resolves the
    /// template `Secrets.xcconfig` and draws "ChapterFlow Needs Setup"
    /// (`invalid-development-configuration`), and the test times out on the
    /// tab shell (W4-CI-LANES reproduced it twice in a row with the app left
    /// installed: `repro2-E1a`/`E1b`, simulator log in `repro2-E1a-simlog.txt`).
    ///
    /// The hermetic configuration is valid by construction, so that root can
    /// only mean the instance was not launched by this test, unless the test
    /// asked for it (`CF_INVALID_TEST_CONFIGURATION`). Then the instance is
    /// terminated and launched once more; the one-shot system launch is spent,
    /// so the second launch is this test's own. Nothing is waited on longer and
    /// nothing is retried on any other symptom: a second adopted instance fails
    /// the test with that cause instead of timing out on an unrelated wait.
    ///
    /// Every call the guard makes on the real app is appended to
    /// ``hermeticLaunchEvents``, so ``HermeticLaunchWiringTests`` can pin that
    /// `setUp` launches through this method: a `setUp` that calls
    /// `app.launch()` directly leaves the record empty and fails those tests.
    private func launchHermeticInstance(file: StaticString = #filePath, line: UInt = #line) {
        let invalidRoot = app.descendants(matching: .any)["invalid-development-configuration"]
        var checks = 0
        let simulatesAdoptedInstance = Self.simulatesAdoptedInstanceAtLaunch
        let guardrail = HermeticLaunchGuard(
            requestedInvalidConfiguration: app.launchEnvironment[TestEnv.invalidConfiguration] == "1",
            launch: {
                self.hermeticLaunchEvents.append(HermeticLaunchEvent.launch)
                self.app.launch()
            },
            terminate: {
                self.hermeticLaunchEvents.append(HermeticLaunchEvent.terminate)
                self.app.terminate()
            },
            showsInvalidConfiguration: {
                checks += 1
                let shows = (simulatesAdoptedInstance && checks == 1) || invalidRoot.exists
                self.hermeticLaunchEvents.append(
                    shows ? HermeticLaunchEvent.checkInvalid : HermeticLaunchEvent.checkValid
                )
                return shows
            }
        )
        let failure = guardrail.launchHermeticInstance { note in
            XCTContext.runActivity(named: note) { _ in }
        }
        if let failure {
            XCTFail(failure, file: file, line: line)
        }
    }

    /// Optional-chained, and that is load-bearing rather than defensive habit.
    ///
    /// The async teardown hook runs even when `setUp` threw — which is how a
    /// subclass's `XCTSkip` reaches here (``AccessibilityMatrixTestCase``
    /// declines to certify an unnamed revision, so it skips in every generic
    /// lane). A skipped test never launched, so there is nothing to terminate;
    /// force-unwrapping `app` there killed the runner process, and XCTest
    /// restarted the whole bundle and resumed from the crash point: the lane
    /// executed 83 of its 98 tests, and every suite line still read "0
    /// failures" while a trailing "Failing tests:" block named the four. A
    /// crash in teardown must not be able to delete other tests' results.
    override func tearDown() async throws {
        app?.terminate()
        try await super.tearDown()
    }

    // MARK: - Convenience assertions

    /// Waits for `element` to exist within `timeout` seconds.
    @discardableResult
    func waitFor(_ element: XCUIElement, timeout: TimeInterval = 15) -> Bool {
        element.waitForExistence(timeout: timeout)
    }

    /// Asserts that `element` exists within `timeout` seconds; fails the test if not.
    func assertExists(
        _ element: XCUIElement,
        message: String = "",
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let msg = message.isEmpty ? "\(element.description) should exist" : message
        XCTAssert(element.waitForExistence(timeout: timeout), msg, file: file, line: line)
    }

    /// Asserts the main tab bar is visible (confirms the app reached the shell).
    func assertShellLoaded(file: StaticString = #filePath, line: UInt = #line) {
        assertExists(app.tabBars.firstMatch, message: "Main tab bar should appear", file: file, line: line)
    }
}

// MARK: - V2-19 launch guard

/// The entries of ``CFUITestCase/hermeticLaunchEvents``.
enum HermeticLaunchEvent {
    static let launch = "launch"
    static let terminate = "terminate"
    static let checkValid = "check: hermetic"
    static let checkInvalid = "check: invalid-configuration root"
}

/// The decision ``CFUITestCase/launchHermeticInstance(file:line:)`` makes,
/// separated from `XCUIApplication` so ``HermeticLaunchGuardTests`` can pin it
/// without a simulator. See that method for the cause it handles.
@MainActor
struct HermeticLaunchGuard {
    let requestedInvalidConfiguration: Bool
    let launch: () -> Void
    let terminate: () -> Void
    let showsInvalidConfiguration: () -> Bool

    static let relaunchNote =
        "V2-19: the launched instance shows the invalid-configuration root without the hermetic environment "
        + "(a system-launched process was adopted); terminating it and launching this test's own instance"
    static let adoptedTwiceFailure =
        "V2-19: the app still runs without the hermetic launch environment after one relaunch "
        + "(invalid-development-configuration is shown); the instance under test is not the one this test launched"

    /// Returns `nil` when the instance under test is this test's own, or the
    /// failure to report. Launches at most twice.
    func launchHermeticInstance(record: (String) -> Void) -> String? {
        launch()
        guard !requestedInvalidConfiguration, showsInvalidConfiguration() else {
            return nil
        }
        record(Self.relaunchNote)
        terminate()
        launch()
        return showsInvalidConfiguration() ? Self.adoptedTwiceFailure : nil
    }
}

/// Pins ``HermeticLaunchGuard`` without launching the app (V2-19).
@MainActor
final class HermeticLaunchGuardTests: XCTestCase {
    private final class Probe {
        var events: [String] = []
        var invalidRootByLaunch: [Bool] = []
        var launches = 0
    }

    private struct Outcome {
        let events: [String]
        let failure: String?
        let notes: [String]
    }

    private func run(
        invalidRootByLaunch: [Bool],
        requestedInvalidConfiguration: Bool = false
    ) -> Outcome {
        let probe = Probe()
        probe.invalidRootByLaunch = invalidRootByLaunch
        let guardrail = HermeticLaunchGuard(
            requestedInvalidConfiguration: requestedInvalidConfiguration,
            launch: {
                probe.launches += 1
                probe.events.append("launch")
            },
            terminate: { probe.events.append("terminate") },
            showsInvalidConfiguration: {
                probe.events.append("check")
                return probe.invalidRootByLaunch[probe.launches - 1]
            }
        )
        var notes: [String] = []
        let failure = guardrail.launchHermeticInstance { notes.append($0) }
        return Outcome(events: probe.events, failure: failure, notes: notes)
    }

    func testTheTestsOwnInstanceIsKeptAsLaunched() {
        let outcome = run(invalidRootByLaunch: [false])
        XCTAssertEqual(outcome.events, ["launch", "check"])
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.notes, [])
    }

    func testAnAdoptedInstanceIsTerminatedAndRelaunchedOnce() {
        let outcome = run(invalidRootByLaunch: [true, false])
        XCTAssertEqual(outcome.events, ["launch", "check", "terminate", "launch", "check"])
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.notes, [HermeticLaunchGuard.relaunchNote])
    }

    func testASecondAdoptedInstanceFailsWithTheCauseAndIsNotRetriedAgain() {
        let outcome = run(invalidRootByLaunch: [true, true, true])
        XCTAssertEqual(outcome.events, ["launch", "check", "terminate", "launch", "check"])
        XCTAssertEqual(outcome.failure, HermeticLaunchGuard.adoptedTwiceFailure)
    }

    func testARequestedInvalidConfigurationIsNeverRelaunched() {
        let outcome = run(invalidRootByLaunch: [true], requestedInvalidConfiguration: true)
        XCTAssertEqual(outcome.events, ["launch"])
        XCTAssertNil(outcome.failure)
        XCTAssertEqual(outcome.notes, [])
    }
}

/// Pins the wiring the struct tests above cannot see (V2-19): `CFUITestCase.setUp`
/// launches through ``HermeticLaunchGuard`` on the real app. If `setUp` called
/// `app.launch()` directly, ``CFUITestCase/hermeticLaunchEvents`` would be empty
/// and this test fails, whether or not the adoption race happens in that run.
final class HermeticLaunchWiringTests: CFUITestCase {
    func testSetUpLaunchesTheRealAppThroughTheHermeticLaunchGuard() {
        let ownInstance = [HermeticLaunchEvent.launch, HermeticLaunchEvent.checkValid]
        // The adoption race is timing-dependent; when it does fire for this
        // test, the guard's one relaunch is the only other accepted record.
        let adoptedThenOwn = [
            HermeticLaunchEvent.launch, HermeticLaunchEvent.checkInvalid,
            HermeticLaunchEvent.terminate, HermeticLaunchEvent.launch, HermeticLaunchEvent.checkValid,
        ]
        XCTAssertTrue(
            hermeticLaunchEvents == ownInstance || hermeticLaunchEvents == adoptedThenOwn,
            "setUp did not launch through HermeticLaunchGuard: \(hermeticLaunchEvents)"
        )
        XCTAssertEqual(app.state, .runningForeground)
        assertShellLoaded()
        XCTAssertFalse(app.descendants(matching: .any)["invalid-development-configuration"].exists)
    }
}

/// Drives the guard's relaunch path against the real app (V2-19): the first
/// check is forced to see an adopted instance, so `setUp` must terminate it and
/// launch again, and the instance left under test must be the hermetic one: it
/// reaches the tab shell, which the invalid-configuration root never draws.
final class HermeticLaunchAdoptedInstanceWiringTests: CFUITestCase {
    override class var simulatesAdoptedInstanceAtLaunch: Bool { true }

    func testAnAdoptedFirstInstanceIsTerminatedAndTheRelaunchIsTheTestsOwn() {
        XCTAssertEqual(
            hermeticLaunchEvents,
            [
                HermeticLaunchEvent.launch, HermeticLaunchEvent.checkInvalid,
                HermeticLaunchEvent.terminate, HermeticLaunchEvent.launch, HermeticLaunchEvent.checkValid,
            ]
        )
        XCTAssertEqual(app.state, .runningForeground)
        assertShellLoaded()
        XCTAssertFalse(app.descendants(matching: .any)["invalid-development-configuration"].exists)
    }
}

/// CL-063: a store that will not open offers a consented reset. Try Again alone
/// never gets past the failure; the reset shows what it keeps before deleting,
/// and confirming it reaches the shell through the production salvage and reset.
final class BootstrapStoreResetUITests: CFUITestCase {
    override var extraLaunchEnvironment: [String: String] {
        [TestEnv.damagedBootstrapStore: "1"]
    }

    func testStoreFailureOffersConsentedResetAndReachesTheShell() {
        let failure = app.descendants(matching: .any)["bootstrap-storage-unavailable"]
        assertExists(failure, message: "A store that will not open should reach the storage failure surface")
        XCTAssertTrue(app.staticTexts["Support code: CF-BOOT-STORAGE-STORE-001"].exists)

        // Try Again alone re-runs the same failing open.
        let retry = app.buttons["bootstrap-retry"]
        assertExists(retry)
        retry.tap()
        assertExists(failure, message: "Try Again alone must not get past a damaged store")
        XCTAssertFalse(shellIsShowing(), "Try Again alone must not reach the tab shell")

        let reset = app.buttons["store-reset"]
        assertExists(reset, message: "A damaged store should offer the consented reset")
        reset.tap()

        let confirmation = app.alerts["Reset Library on This Device?"]
        assertExists(confirmation, message: "The reset must ask before deleting anything")
        XCTAssertTrue(
            confirmation.staticTexts.containing(
                NSPredicate(format: "label CONTAINS %@", "can't read every unsent change")
            ).firstMatch.exists,
            "An unreadable store must say plainly that unsent changes may be lost"
        )
        // An alert's button can surface twice in the accessibility tree.
        confirmation.buttons["Reset"].firstMatch.tap()

        // The shell in either size class: a tab bar on iPhone, the top tab row
        // on a regular-width iPad (OD-16), which exposes no TabBar.
        XCTAssertTrue(waitUntil(timeout: 60) { self.shellIsShowing() }, "The reset should reach the tab shell")
        XCTAssertFalse(failure.exists)
    }
}

/// CL-063, the account half: a signed-in account whose store will not open
/// reaches the account failure screen, which offers the same consented reset.
/// The screen finds the reset through the environment `ConfiguredAppRootView`
/// mounts on the shell, so this journey fails if that mount, the view's
/// controls or the account seam is missing.
final class AccountStoreResetUITests: CFUITestCase {
    override var extraLaunchEnvironment: [String: String] {
        [TestEnv.damagedAccountStore: "1"]
    }

    func testAccountStoreFailureOffersConsentedResetAndReachesTheShell() {
        let failure = app.descendants(matching: .any)["session-scope-recovery"]
        assertExists(failure, message: "An account store that will not open should reach the account failure screen")

        // Try Again alone re-runs the same failing open.
        let retry = app.buttons["session-scope-retry"]
        assertExists(retry)
        retry.tap()
        assertExists(failure, message: "Try Again alone must not get past a damaged account store")
        XCTAssertFalse(shellIsShowing(), "Try Again alone must not reach the tab shell")

        let reset = app.buttons["store-reset"]
        assertExists(reset, message: "A damaged account store should offer the consented reset")
        reset.tap()

        let confirmation = app.alerts["Reset Library on This Device?"]
        assertExists(confirmation, message: "The reset must ask before deleting anything")
        XCTAssertTrue(
            confirmation.staticTexts.containing(
                NSPredicate(format: "label CONTAINS %@", "can't read every unsent change")
            ).firstMatch.exists,
            "An unreadable store must say plainly that unsent changes may be lost"
        )
        confirmation.buttons["Reset"].firstMatch.tap()

        XCTAssertTrue(waitUntil(timeout: 60) { self.shellIsShowing() }, "The reset should reach the tab shell")
        XCTAssertFalse(failure.exists)
    }
}

private extension CFUITestCase {
    /// The tab shell is up: a tab bar, or at least two primary tabs on screen
    /// as controls the user could hit (the regular-width shell's signature,
    /// the same test `JourneyRobot.waitForShell` makes).
    func shellIsShowing() -> Bool {
        if app.tabBars.firstMatch.exists { return true }
        let hittableTabs = JourneyRobot.primaryTabTitles.filter { title in
            app.buttons.matching(NSPredicate(format: "label == %@", title))
                .allElementsBoundByIndex.contains { $0.isHittable }
        }
        return hittableTabs.count >= 2
    }

    /// Polls `condition` until it holds or `timeout` passes; cannot hang.
    func waitUntil(timeout: TimeInterval, _ condition: @escaping () -> Bool) -> Bool {
        if condition() { return true }
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in condition() }, object: nil)
        return XCTWaiter.wait(for: [expectation], timeout: timeout) == .completed
    }
}
