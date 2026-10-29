import Testing
import Foundation
@testable import AppFeature
import AuthKit
import Persistence
import CoreKit

// MARK: - QuickActionBridge

/// Every test drives a bridge of its own: `QuickActionBridge.shared` is
/// process-wide and production clears it on every sign-out.
@Suite("QuickActionBridge")
struct QuickActionBridgeTests {

    @Test("a fresh bridge holds nothing")
    func startsNil() {
        #expect(QuickActionBridge().pendingShortcutType == nil)
    }

    @Test("a declared item is kept once and handed back once")
    func roundTrips() {
        let bridge = QuickActionBridge()
        #expect(bridge.deliver(shortcutType: QuickActionBridge.ShortcutType.continueReading))
        #expect(bridge.takePendingShortcutType() == "com.chapterflow.ios.continue-reading")
        #expect(bridge.takePendingShortcutType() == nil)
    }

    /// "Ask the Book" was removed (no book-independent Ask exists, OD-09). A
    /// cached press of it, or any other undeclared type, is not kept.
    @Test("an undeclared item is not kept")
    func undeclaredItemIsDropped() {
        let bridge = QuickActionBridge()
        #expect(!bridge.deliver(shortcutType: "com.chapterflow.ios.ask"))
        #expect(bridge.pendingShortcutType == nil)
    }
}

// MARK: - AppModel.consumeQuickAction

@Suite("AppModel — consumeQuickAction")
@MainActor
struct AppModelQuickActionTests {

    @Test("consumeQuickAction routes Reviews and clears the bridge")
    func consumeClears() async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "qa-clear")
        let bridge = QuickActionBridge()
        bridge.deliver(shortcutType: QuickActionBridge.ShortcutType.reviews)
        model.consumeQuickAction(from: bridge, snapshot: QuickActionSnapshot.empty())
        #expect(bridge.pendingShortcutType == nil)
        #expect(model.selectedTab == .reviews)
    }

    @Test("consumeQuickAction is a no-op when the bridge is empty")
    func noopWhenEmpty() {
        let model = makeTestAppModel()
        let tabBefore = model.selectedTab
        model.consumeQuickAction(from: QuickActionBridge(), snapshot: QuickActionSnapshot.empty())
        #expect(model.selectedTab == tabBefore)
    }

    // MARK: Continue Reading (Invariant 18, red-team R)

    /// The snapshot states a Continue Reading press can meet, and whether each
    /// proves the chapter belongs to the account whose scope is active.
    enum SnapshotState: String, CaseIterable, Sendable {
        case owned, anotherAccountsStamp, unstampedLegacy, noPublishedIdentity
        case malformedStamp, publishedIdentityOutlivedItsScope, ownedWithoutAChapter
    }

    @Test(
        "Continue Reading opens the owned chapter only when the snapshot is the active account's",
        arguments: SnapshotState.allCases
    )
    func continueReadingOpensTheOwnedChapterOnlyWhenOwned(state: SnapshotState) async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "qa-owner")
        let snapshot = QuickActionSnapshot(state: state, activeSubject: "qa-owner")
        defer { snapshot.remove() }
        let bridge = QuickActionBridge()
        bridge.deliver(shortcutType: QuickActionBridge.ShortcutType.continueReading)

        model.consumeQuickAction(from: bridge, snapshot: snapshot.reader)

        #expect(model.selectedTab == .library)
        #expect(bridge.pendingShortcutType == nil)
        if state == .owned {
            #expect(model.pendingHandoffFlow?.bookId == "book-owned")
            #expect(model.pendingHandoffFlow?.chapterNumber == 7)
        } else {
            // The reader's own library, at its root, and no book guessed.
            #expect(model.pendingHandoffFlow == nil)
            #expect(model.libraryRouter.isAtRoot)
        }
    }

    @Test("signed out, Continue Reading asks for sign-in and keeps the personal library")
    func continueReadingSignedOutOpensNoBook() {
        let (model, _) = makeSignedOutRouteModel()
        let snapshot = QuickActionSnapshot(state: .owned, activeSubject: "qa-owner")
        defer { snapshot.remove() }
        let bridge = QuickActionBridge()
        bridge.deliver(shortcutType: QuickActionBridge.ShortcutType.continueReading)

        model.consumeQuickAction(from: bridge, snapshot: snapshot.reader)

        #expect(model.pendingHandoffFlow == nil)
        #expect(model.pendingNavigationRequest == .library(scope: .personal))
        #expect(model.showAuthGate)
    }

    /// The cold-launch state: `startRootServices()` consumes the tap before the
    /// session scope is active, while the restored identity already names the
    /// snapshot's owner. Ownership is compared with the ACTIVE scope's account,
    /// so no book is opened: the tap opens the reader's own library. This is the
    /// only test in which the scope guard alone decides the route.
    @Test("Continue Reading with an identity but no active scope opens no book")
    func continueReadingBeforeTheScopeIsActiveOpensNoBook() throws {
        let (model, session) = makeSignedOutRouteModel()
        let identity = try #require(SessionIdentity(
            subject: "qa-owner",
            username: "Quick Action Tester",
            email: nil,
            source: .hermeticUITest
        ))
        try session.establishHermeticSession(
            identity: identity,
            tokens: StoredTokens(
                idToken: "id-qa-owner",
                accessToken: "access-qa-owner",
                refreshToken: "refresh-qa-owner",
                expiresAt: Date().addingTimeInterval(3_600)
            )
        )
        try #require(session.currentIdentity?.subject == "qa-owner")
        try #require(!model.hasActiveMatchingSessionScope)
        let snapshot = QuickActionSnapshot(state: .owned, activeSubject: "qa-owner")
        defer { snapshot.remove() }
        let bridge = QuickActionBridge()
        bridge.deliver(shortcutType: QuickActionBridge.ShortcutType.continueReading)

        model.consumeQuickAction(from: bridge, snapshot: snapshot.reader)

        #expect(bridge.pendingShortcutType == nil)
        #expect(model.pendingHandoffFlow == nil)
        #expect(model.pendingNavigationRequest == .library(scope: .personal))
    }

    // MARK: Every declared item (red-team R)

    /// Reads the shipped `Config/Info.plist`. Each item must be one the bridge
    /// declares, and pressing it on a signed-in account must land where its
    /// title says. An item whose title has no known honest destination fails,
    /// which is what re-adding "Ask the Book" would do.
    @Test("every Info.plist quick action has an honest route")
    func everyDeclaredShortcutItemHasAnHonestRoute() async throws {
        let plist = try QuickActionSources.infoPlist()
        let items = try #require(plist["UIApplicationShortcutItems"] as? [[String: Any]])
        let declared = items.compactMap { $0["UIApplicationShortcutItemType"] as? String }
        #expect(declared.count == items.count)
        #expect(Set(declared) == QuickActionBridge.ShortcutType.declared)

        let honestTab: [String: AppTab] = ["Continue Reading": .library, "Reviews": .reviews]
        for item in items {
            let title = try #require(item["UIApplicationShortcutItemTitle"] as? String)
            let type = try #require(item["UIApplicationShortcutItemType"] as? String)
            let expected = try #require(honestTab[title], "\(title) has no honest destination")
            let (model, session) = makeSignedOutRouteModel()
            try await activate(model: model, session: session, subject: "qa-items")
            let bridge = QuickActionBridge()
            #expect(bridge.deliver(shortcutType: type))
            model.consumeQuickAction(from: bridge, snapshot: QuickActionSnapshot.empty())
            #expect(model.selectedTab == expected, "\(title) did not open \(expected)")
        }

        // The comment above the array claims only what ships: no dynamic item.
        let text = try QuickActionSources.text(atRepositoryPath: "Config/Info.plist")
        #expect(!text.contains("IntentDonationManager"))
        #expect(!text.contains("Ask the Book"))
        let sources = try QuickActionSources.appFeatureSourceTexts()
        #expect(!sources.isEmpty)
        #expect(sources.allSatisfy { !QuickActionSources.code(of: $0).contains("shortcutItems") })
    }
}

// MARK: - AppModel.consumeFocusFilter

/// The device-level flag `consumeFocusFilter()` mirrors. No ChapterFlow Focus
/// filter writes it any more (CL-106); the key survives for the mirror and for
/// `AppGroupErasureContractTests`.
@Suite("AppModel — consumeFocusFilter")
@MainActor
struct AppModelFocusFilterTests {

    @Test("reads true from App Group defaults")
    func readsTrueFromDefaults() {
        let suiteName = "test.focus.active.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(true, forKey: FocusFilterKeys.isReadingFocusActive)

        let isActive = defaults.bool(forKey: FocusFilterKeys.isReadingFocusActive)
        #expect(isActive == true)
    }

    @Test("reads false when key is absent")
    func readsFalseWhenAbsent() {
        let suiteName = "test.focus.absent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let isActive = defaults.bool(forKey: FocusFilterKeys.isReadingFocusActive)
        #expect(isActive == false)
    }

    @Test("FocusFilterKeys constant matches expected string")
    func keyConstantIsStable() {
        #expect(FocusFilterKeys.isReadingFocusActive == "focusFilter.isReadingFocusActive")
    }
}

// MARK: - Snapshot fixture

/// A uniquely named suite holding one snapshot state, removed by the test.
struct QuickActionSnapshot {
    let suiteName = "test.qa.snapshot.\(UUID().uuidString)"
    var reader: SharedStateReader { SharedStateReader(suiteName: suiteName) }

    /// A suite with nothing in it: no owner, so no chapter.
    static func empty() -> SharedStateReader {
        SharedStateReader(suiteName: "test.qa.empty.\(UUID().uuidString)")
    }

    init(state: AppModelQuickActionTests.SnapshotState, activeSubject: String) {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return }
        let active = AccountFingerprint.of(accountSubject: activeSubject)
        let other = AccountFingerprint.of(accountSubject: "qa-someone-else")
        defaults.set("book-owned", forKey: SharedStateKeys.continueBookId)
        if state != .ownedWithoutAChapter {
            defaults.set(7, forKey: SharedStateKeys.continueChapterNumber)
        }
        let (stamp, published): (String?, String?) = switch state {
        case .owned, .ownedWithoutAChapter: (active, active)
        case .anotherAccountsStamp: (other, active)
        case .unstampedLegacy: (nil, active)
        case .noPublishedIdentity: (active, nil)
        case .malformedStamp: (active.uppercased(), active)
        case .publishedIdentityOutlivedItsScope: (other, other)
        }
        if let stamp { defaults.set(stamp, forKey: SharedStateKeys.ownerStamp) }
        if let published { defaults.set(published, forKey: SharedCaptureIdentityStore.fingerprintKey) }
    }

    func remove() {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }
}
