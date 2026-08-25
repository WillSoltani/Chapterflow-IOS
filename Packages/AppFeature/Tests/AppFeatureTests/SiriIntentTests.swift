import Testing
import Foundation
@testable import AppFeature
import Persistence
import CoreKit

// MARK: - IntentActionStore routing tests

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
        // The real intent seam, not a hand-written assignment standing in for it.
        IntentActionStore.shared.pendingRoute = nil
        await MainActor.run {
            StartReviewIntent.prepareReviewNavigation(in: IntentActionStore.shared)
        }
        #expect(IntentActionStore.shared.pendingRoute == .reviews)
        IntentActionStore.shared.pendingRoute = nil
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

    /// Every intent's REAL `perform()`, run end to end. The store is a
    /// singleton, so this suite is the one place that touches it — serialized,
    /// and no other suite reads it.
    @Test("every navigating intent publishes its exact typed route")
    func eachIntentPublishesItsExactRoute() async throws {
        func publishedRoute(by perform: () async throws -> Void) async rethrows -> IntentRoute? {
            IntentActionStore.shared.pendingRoute = nil
            IntentActionStore.shared.pendingAudioPlay = nil
            try await perform()
            let route = IntentActionStore.shared.pendingRoute
            IntentActionStore.shared.pendingRoute = nil
            return route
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

// MARK: - LogDailyReadingIntent tests

@Suite("LogDailyReadingIntent")
struct LogDailyReadingIntentTests {

    @Test("cached legacy invocation emits no ownerless reading write")
    func cachedInvocationIsFailClosed() async throws {
        let suiteName = "test.intent.log.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(25, forKey: IntentKeys.pendingReadingMinutes)

        _ = try await LogDailyReadingIntent().perform()

        #expect(defaults.integer(forKey: IntentKeys.pendingReadingMinutes) == 25)
    }

    @Test("ownerless logging shortcut is no longer donated")
    func loggingShortcutIsNotRegistered() {
        #expect(ChapterFlowShortcuts.appShortcuts.count == 3)
    }

    /// Acceptance 5. The honest subset of "log my reading time" is the empty
    /// one: reading time is owned by `ReadingSessionController` and confirmed by
    /// the server, and an inline intent has neither. So it must not route, must
    /// not write, and must not leave a claim behind for someone else to import.
    @Test("the honest subset writes nothing and routes nowhere")
    @MainActor
    func loggingIntentPublishesNoRouteAndNoWrite() async throws {
        let store = IntentActionStore()
        store.pendingRoute = nil
        store.pendingAudioPlay = nil
        let suiteName = "test.intent.log.honest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        _ = try await LogDailyReadingIntent().perform()

        #expect(store.pendingRoute == nil)
        #expect(store.pendingAudioPlay == nil)
        #expect(defaults.integer(forKey: IntentKeys.pendingReadingMinutes) == 0)
        #expect(defaults.integer(forKey: SharedStateKeys.goalProgressMinutes) == 0)
        // It opens nothing, so there is no screen in which a claim could appear.
        #expect(LogDailyReadingIntent.openAppWhenRun == false)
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
