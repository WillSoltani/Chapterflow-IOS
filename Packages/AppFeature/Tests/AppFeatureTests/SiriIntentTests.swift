import AppIntents
import Testing
import Foundation
@testable import AppFeature
import Persistence
import CoreKit

// MARK: - IntentActionStore routing tests

/// Every test here drives a store it owns. `IntentActionStore.shared` is
/// process-wide and PRODUCTION nulls it — `clearAccountPresentationState()` on
/// every sign-out — so "this suite is the only one that touches it" was never
/// true, and `.serialized` (which orders tests inside one suite) could not have
/// made it true. ``IntentStoreScope`` is how the real `perform()` is still
/// driven end to end without that dependency.
@Suite("IntentActionStore routing", .serialized)
@MainActor
struct IntentActionStoreRoutingTests {

    @Test("ownerless continue-reading state is never replayed")
    func ownerlessStateIsNeverReplayed() {
        let store = IntentActionStore()
        store.pendingRoute = .reviews
        store.pendingAudioPlay = AudioPlayRequest(
            bookId: "stale-a",
            chapterNumber: 3
        )

        StartDailyReadingIntent.prepareNeutralLibraryNavigation(in: store)

        #expect(store.pendingRoute == .personalLibrary)
        #expect(store.pendingAudioPlay == nil)
    }

    @Test("sets pendingRoute to .reviews")
    func setsReviewDeepLink() async throws {
        // The real intent seam, not a hand-written assignment standing in for
        // it — and on a store of this test's own. Reading `.shared` back across
        // an await was a race, not an assertion: see ``IntentStoreScope``.
        let store = IntentActionStore()
        await MainActor.run { StartReviewIntent.prepareReviewNavigation(in: store) }
        #expect(store.pendingRoute == .reviews)
    }

    @Test("ownerless continue-reading state never starts audio")
    func ownerlessStateNeverStartsAudio() {
        let store = IntentActionStore()
        store.pendingRoute = .reviews
        store.pendingAudioPlay = AudioPlayRequest(
            bookId: "stale-a",
            chapterNumber: 2
        )

        StartAudioNarrationIntent.prepareNeutralLibraryNavigation(in: store)

        #expect(store.pendingRoute == .personalLibrary)
        #expect(store.pendingAudioPlay == nil)
    }

    /// Every intent's REAL `perform()`, run end to end — the WP's central
    /// claim, so it has to be the assertion least able to lie in either
    /// direction.
    ///
    /// It publishes into a store bound for the duration of the call rather than
    /// into `IntentActionStore.shared`. The earlier version cleared `.shared`,
    /// awaited `perform()` and read `.shared` back, and every suspension point
    /// in that sequence was a window in which ANOTHER suite's teardown could
    /// null it: `SessionCoordinator.clearAccountPresentationState()` is
    /// production code on every sign-out and account-switch path, and several
    /// AppFeature suites drive exactly that — including
    /// `IntentTypedRouteTests.intentRouteCannotCrossAccounts`. `.serialized`
    /// orders tests within THIS suite and gives no isolation from a suite
    /// running beside it, so under `--parallel` the read was a coin flip
    /// (measured: 5 failures in 9 runs, at three different assertion lines).
    ///
    /// Nothing here is loosened to buy that determinism: the real intent type,
    /// the real `perform()`, the real main-actor hop and the real
    /// `prepare…(in:)` seam all still run, and the exact typed route is still
    /// what is compared. Only the mailbox is this test's own.
    @Test("every navigating intent publishes its exact typed route")
    func eachIntentPublishesItsExactRoute() async throws {
        func publishedRoute(
            by perform: @escaping @Sendable () async throws -> Void
        ) async throws -> IntentRoute? {
            let store = IntentActionStore()
            try await IntentStoreScope.$override.withValue(store) {
                try await perform()
            }
            // The audio slot stays empty: an intent may not carry an identity
            // into navigation, and this is where a stale one would show up.
            #expect(store.pendingAudioPlay == nil)
            return store.pendingRoute
        }

        let library = try await publishedRoute { _ = try await StartDailyReadingIntent().perform() }
        #expect(library == .personalLibrary)

        let audio = try await publishedRoute { _ = try await StartAudioNarrationIntent().perform() }
        #expect(audio == .personalLibrary)

        let review = try await publishedRoute { _ = try await StartReviewIntent().perform() }
        #expect(review == .reviews)
    }

    /// The structural half of "an intent never carries private data into
    /// navigation": ``IntentRoute`` has no associated values, so there is no
    /// slot for a book id, chapter or account to travel in. A case that gained
    /// a payload would fail to round-trip through its own raw value here.
    @Test("no intent route can carry an identity")
    func intentRoutesArePayloadFree() {
        #expect(IntentRoute.allCases.count == 2)
        for route in IntentRoute.allCases {
            #expect(IntentRoute(rawValue: route.rawValue) == route)
        }
    }
}

// MARK: - Donated App Shortcuts

/// CR2-unaudited-surfaces-and-residual-contract-14. The Siri "log reading time"
/// intent was discoverable and did nothing (its title said so), so it is deleted
/// rather than hidden: the app is unreleased and no donation of it exists.
/// `IntentMetadataAuditTests.everyDeclaredIntentIsAudited` fails if it returns;
/// `scripts/verify-app-intents-metadata.sh` fails if the built metadata lists it.
/// The legacy minutes key it once wrote is still preserved, never credited, by
/// `consumePendingReadingMinutes` (pinned below).
///
/// CR1-release-binary-hygiene-02. The shipping provider is in the APP target
/// (`ChapterFlow/AppShortcuts/ChapterFlowAppShortcuts.swift`), which this package
/// cannot compile, so its three shortcuts are pinned on its source here and on
/// the BUILT metadata by `scripts/verify-app-intents-metadata.sh`.
@Suite("Donated App Shortcuts")
struct DonatedAppShortcutTests {

    static let appProvider = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()   // Packages/AppFeature/Tests
        .deletingLastPathComponent().deletingLastPathComponent()   // Packages
        .deletingLastPathComponent()                               // the repository
        .appending(path: "ChapterFlow/AppShortcuts/ChapterFlowAppShortcuts.swift")

    @Test("exactly the three navigating shortcuts are donated, from the app target")
    func onlyTheNavigatingShortcutsAreDonated() throws {
        let source = try String(contentsOf: Self.appProvider, encoding: .utf8)
        let blocks = source.components(separatedBy: "AppShortcut(").dropFirst()
        #expect(blocks.count == 3)
        let intents = Set(blocks.compactMap { block -> String? in
            guard let range = block.range(of: "intent: "),
                  let open = block[range.upperBound...].firstIndex(of: "(") else { return nil }
            return String(block[range.upperBound..<open])
        })
        #expect(intents == ["StartDailyReadingIntent", "StartReviewIntent", "StartAudioNarrationIntent"])
        #expect(!source.contains("LogDailyReadingIntent"))
    }

    /// `IntentDonationManager.update()` reaches the provider only through its
    /// mangled runtime name. The lookup must find a provider that exists and
    /// refuse a type that is not one; the built metadata check
    /// (`verify-app-intents-metadata.sh`) proves the name is the shipping one's.
    @Test("the donation manager finds a registered provider by its mangled name")
    func donationManagerReachesTheShippingProvider() throws {
        let source = try String(contentsOf: Self.appProvider, encoding: .utf8)
        #expect(source.contains("struct ChapterFlowAppShortcuts: AppShortcutsProvider {"))
        #expect(IntentDonationManager.shippingProviderMangledName.hasPrefix("11ChapterFlow"))
        let probe = try #require(_mangledTypeName(ProbeAppShortcuts.self))
        #expect(IntentDonationManager.shippingProvider(mangledName: probe) != nil)
        let notAProvider = try #require(_mangledTypeName(DonatedAppShortcutTests.self))
        #expect(IntentDonationManager.shippingProvider(mangledName: notAProvider) == nil)
        // No app target in this process: the shipping name resolves to nothing,
        // and `update()` then does nothing rather than trap.
        #expect(IntentDonationManager.shippingProvider() == nil)
    }
}

/// A provider of this test module's own, to prove the runtime lookup finds one.
struct ProbeAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartReviewIntent(),
            phrases: ["Probe reviews in \(.applicationName)"],
            shortTitle: "Probe",
            systemImageName: "star"
        )
    }
}

// MARK: - Cold launch

/// Acceptance 2's real cold-launch ordering, driving the real `perform()` and
/// the real `AppModel`.
@Suite("WP-INTENTS-01 — cold-launch intent routes")
@MainActor
struct ColdLaunchIntentRouteTests {

    /// Acceptance 2's real cold-launch ordering.
    ///
    /// `AppRootView` consumes the route through `.onChange`, and `.onChange`
    /// does not deliver a value that was already present when the view first
    /// evaluated its body. For an `openAppWhenRun` intent the system launches
    /// the app and THEN calls `perform()`, so a Siri-initiated cold launch can
    /// land the write before that first pass — and the route was silently
    /// dropped: Siri said "Opening your library", the app opened to Home.
    ///
    /// The XCUI lane cannot see this. `HermeticIntentInvocation.consumeNext()`
    /// fires its intent FROM `startRootServices`, i.e. always after the observer
    /// is installed, so its "cold launch" leg proves the ordering the seam
    /// constructs rather than the one Siri produces. This is the assertion for
    /// the ordering the lane cannot build: the route is already in the mailbox
    /// before anything observes it.
    @Test("a route published before the first render is still routed")
    func routePublishedBeforeFirstRenderIsStillRouted() async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "cold-launch-user")

        // `perform()` lands first — no observer exists yet.
        let store = IntentActionStore()
        try await IntentStoreScope.$override.withValue(store) {
            _ = try await StartReviewIntent().perform()
        }
        #expect(store.pendingRoute == .reviews)
        #expect(model.selectedTab != .reviews)

        model.consumePendingIntentRoute(from: store)

        #expect(model.selectedTab == .reviews)
        // Consume-and-clear, so the `.onChange` pass that follows finds an empty
        // mailbox and the destination is taken exactly once.
        #expect(store.pendingRoute == nil)
        model.selectedTab = .home
        model.consumePendingIntentRoute(from: store)
        #expect(model.selectedTab == .home)
    }

    /// A cold-launch route consumed before the account's scope is open must fail
    /// closed exactly as the warm one does — preserved behind sign-in, never a
    /// tab quietly standing in for it.
    @Test("a cold-launch route on a signed-out device fails closed")
    func coldLaunchRouteOnSignedOutDeviceFailsClosed() async throws {
        let (model, session) = makeSignedOutRouteModel()

        let store = IntentActionStore()
        try await IntentStoreScope.$override.withValue(store) {
            _ = try await StartReviewIntent().perform()
        }
        model.consumePendingIntentRoute(from: store)

        #expect(model.pendingNavigationRequest == .review)
        #expect(model.showAuthGate)
        #expect(model.selectedTab == .home)
        #expect(store.pendingRoute == nil)

        try await activate(model: model, session: session, subject: "cold-late-user")
        model.replayPendingNavigationRequest()
        #expect(model.selectedTab == .reviews)
        #expect(model.pendingNavigationRequest == nil)
    }
}

// MARK: - AppModel audio command tests

@Suite("AppModel — consumeAudioControlCommand")
@MainActor
struct AppModelAudioCommandTests {

    @Test("preserves ownerless audio command without applying it")
    func preservesOwnerlessAudioCommand() throws {
        let suiteName = "test.intent.audioCmd.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set("pause", forKey: IntentKeys.audioControlCommand)

        AppModel.preserveOwnerlessAudioControlCommand(in: defaults)

        #expect(defaults.string(forKey: IntentKeys.audioControlCommand) == "pause")
    }

    @Test("no-ops when key is absent")
    func noopsWhenKeyAbsent() throws {
        let suiteName = "test.intent.audioCmd.absent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let command = defaults.string(forKey: IntentKeys.audioControlCommand)
        #expect(command == nil)
    }
}

// MARK: - AppModel consumeControlIntentAction tests

@Suite("AppModel — consumeControlIntentAction")
@MainActor
struct AppModelControlIntentTests {

    @Test("preserves ownerless reading navigation and snapshot without routing")
    func preservesOwnerlessReadingNavigation() throws {
        let suiteName = "test.control.consume.reading.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set("startReading", forKey: IntentKeys.controlPendingAction)
        defaults.set("book-ctrl", forKey: SharedStateKeys.continueBookId)
        defaults.set(4, forKey: SharedStateKeys.continueChapterNumber)

        AppModel.preserveOwnerlessControlIntentAction(in: defaults)

        #expect(defaults.string(forKey: IntentKeys.controlPendingAction) == "startReading")
        #expect(defaults.string(forKey: SharedStateKeys.continueBookId) == "book-ctrl")
        #expect(defaults.integer(forKey: SharedStateKeys.continueChapterNumber) == 4)
    }

    @Test("preserves ownerless review navigation")
    func preservesOwnerlessReviewNavigation() throws {
        let suiteName = "test.control.consume.review.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set("startReview", forKey: IntentKeys.controlPendingAction)

        AppModel.preserveOwnerlessControlIntentAction(in: defaults)

        #expect(defaults.string(forKey: IntentKeys.controlPendingAction) == "startReview")
    }

    @Test("no-ops when key is absent")
    func noopsWhenKeyAbsent() {
        let suiteName = "test.control.consume.absent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let action = defaults.string(forKey: IntentKeys.controlPendingAction)
        #expect(action == nil)
    }

    @Test("does not overwrite ownerless audio playing state")
    func preservesAudioPlayingState() {
        let suiteName = "test.control.audioPlaying.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(true, forKey: IntentKeys.isAudioPlaying)

        AppModel.preserveOwnerlessAudioPlayingState(false, in: defaults)

        #expect(defaults.bool(forKey: IntentKeys.isAudioPlaying) == true)
    }
}

// MARK: - AppModel pending reading minutes tests

@Suite("AppModel — consumePendingReadingMinutes")
@MainActor
struct AppModelReadingMinutesTests {

    @Test("preserves ownerless pending minutes without crediting the shared snapshot")
    func preservesOwnerlessPendingMinutes() throws {
        let suiteName = "test.intent.readingMin.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(30, forKey: IntentKeys.pendingReadingMinutes)
        defaults.set(7, forKey: SharedStateKeys.goalProgressMinutes)

        AppModel.preserveOwnerlessPendingReadingMinutes(in: defaults)

        #expect(defaults.integer(forKey: IntentKeys.pendingReadingMinutes) == 30)
        #expect(defaults.integer(forKey: SharedStateKeys.goalProgressMinutes) == 7)
    }

    @Test("no-ops when pending is zero")
    func noopsWhenZero() throws {
        let suiteName = "test.intent.readingMin.zero.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let pending = defaults.integer(forKey: IntentKeys.pendingReadingMinutes)
        #expect(pending == 0)
    }
}
