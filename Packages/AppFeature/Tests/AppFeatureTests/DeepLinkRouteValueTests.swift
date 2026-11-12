import CoreKit
import Foundation
import SocialFeature
import SwiftUI
import Testing
@testable import AppFeature

// CL-061 (W6-WIRE-SAFETY). Every inbound route value passes `RouteValue` before
// it becomes a navigation request, a pending route, a `ReadingFlow` or a tab
// change, for every entry point. A rejected value changes nothing.
//
// The entry points and where each reaches the router:
// - custom scheme and widget URLs: `AppRootView` `.onOpenURL` -> `AppModel.handle(url:)`;
// - universal links: `.onContinueUserActivity(NSUserActivityTypeBrowsingWeb)` -> `handle(url:)`;
// - Spotlight: `.onContinueUserActivity(CSSearchableItemActionType)`, the item id
//   string parsed as a URL -> `handle(url:)`;
// - push: `PushRoutingBridge.onNotificationTapped` (wired by `wirePushRouting`) -> `handle(url:)`;
// - inbox rows: `NotificationInboxView(onOpenURL:)` -> `handle(url:)`;
// - quick actions and in-app callers: `handle(deepLink:)`;
// - Handoff `userInfo`: `handleHandoff(bookId:chapterNumber:variantFamilyRaw:)`.
//
// RED PROOF at `46ba9f7`: `AppRouter.isValidRouteValue` checked only for a
// non-empty value, so each bad book value below switched to Library and pushed
// a book detail, and a Handoff with `a/b`, `..` or `abc?x=1` queued a ReadingFlow.

/// One entry point, as the app delivers a URL to it.
enum RouteEntryPoint: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case customScheme
    case universalLink
    case spotlight
    case push
    case inbox
    case widget

    var testDescription: String { rawValue }

    /// The URL this entry point would carry for a link path such as `book/<v>`.
    func url(path: String) -> URL? {
        switch self {
        case .universalLink: URL(string: "https://app.chapterflow.ca/\(path)")
        // Spotlight's `CSSearchableItemActivityIdentifier` is the item's
        // `chapterflow://` URL string; push, inbox and widget URLs are too.
        case .customScheme, .spotlight, .push, .inbox, .widget: URL(string: "chapterflow://\(path)")
        }
    }

    /// Delivers `url` the way `AppRootView` / the push bridge / the inbox do.
    @MainActor
    func deliver(_ url: URL, to model: AppModel) {
        switch self {
        case .customScheme, .widget, .inbox, .push, .universalLink:
            model.handle(url: url)
        case .spotlight:
            // `AppRootView`: `URL(string: activity.userInfo[CSSearchableItemActivityIdentifier])`.
            guard let reparsed = URL(string: url.absoluteString) else { return }
            model.handle(url: reparsed)
        }
    }
}

/// A raw value as it appears in a link path (percent-encoded where needed).
let badLinkValues: [String] = [
    "abc%3Fx%3D1", "a%2Fb", "%2e%2e", "..", "a%23b", "a%5Cb", "a%20b", "a%01b", "caf%C3%A9",
    String(repeating: "a", count: 129),
]

/// The link forms that carry a value, with `{v}` standing for it.
let valueCarryingLinkForms: [String] = [
    "book/{v}", "book/{v}/chapter/2", "book/library/{v}", "pair/accept/{v}", "pair/{v}",
    "journey/{v}", "event/{v}", "journeys/{v}", "events/{v}", "commitments/{v}",
]

@Suite("Deep-link route values (CL-061)")
@MainActor
struct DeepLinkRouteValueTests {

    private func expectNothingChanged(_ model: AppModel, _ label: String) {
        #expect(model.selectedTab == .settings, "\(label) switched to \(model.selectedTab)")
        #expect(model.libraryRouter.isAtRoot, "\(label) pushed a library route")
        #expect(model.profileRouter.isAtRoot, "\(label) pushed a profile route")
        #expect(model.pendingNavigationRequest == nil, "\(label) queued \(String(describing: model.pendingNavigationRequest))")
        #expect(model.pendingHandoffFlow == nil, "\(label) queued a reading flow")
        #expect(model.pendingPairAcceptCode.isEmpty, "\(label) set a pair code")
        #expect(!model.showAuthGate, "\(label) raised the auth gate")
    }

    @Test("a link whose value fails validation changes nothing, signed in", arguments: RouteEntryPoint.allCases)
    func badValueChangesNothingSignedIn(_ entry: RouteEntryPoint) async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "route-values-\(entry.rawValue)")
        for form in valueCarryingLinkForms {
            for value in badLinkValues {
                let path = form.replacingOccurrences(of: "{v}", with: value)
                guard let url = entry.url(path: path) else { continue }
                model.selectedTab = .settings
                entry.deliver(url, to: model)
                expectNothingChanged(model, "\(entry.rawValue) \(url.absoluteString)")
            }
        }
    }

    @Test("a link whose value fails validation changes nothing, signed out", arguments: RouteEntryPoint.allCases)
    func badValueChangesNothingSignedOut(_ entry: RouteEntryPoint) async throws {
        let (model, _) = makeSignedOutRouteModel()
        for form in valueCarryingLinkForms {
            for value in badLinkValues {
                let path = form.replacingOccurrences(of: "{v}", with: value)
                guard let url = entry.url(path: path) else { continue }
                model.selectedTab = .settings
                entry.deliver(url, to: model)
                expectNothingChanged(model, "\(entry.rawValue) \(url.absoluteString)")
            }
        }
    }

    /// The router validates what it is HANDED too, so a `DeepLink` built in
    /// process (quick actions, in-app callers) cannot carry a bad value.
    @Test("a constructed deep link with a bad value changes nothing", arguments: [
        DeepLink.book(id: "a/b"), .book(id: "abc?x=1"), .book(id: ".."), .book(id: "library"),
        .chapter(bookId: "a#b", chapter: 2), .chapter(bookId: "atomic-habits", chapter: 0),
        .pairAccept(code: "AB 2C"), .journey(id: "%2e%2e"), .event(id: "e/1"), .commitment(id: "c?1"),
        .book(id: String(repeating: "b", count: 129)), .book(id: "a\u{1}b"),
    ])
    func constructedDeepLinkIsValidated(_ link: DeepLink) async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "route-values-constructed")
        model.selectedTab = .settings
        model.handle(deepLink: link)
        expectNothingChanged(model, "\(link)")
    }

    @Test("every request the router accepts carries validated values")
    func carriesValidRouteValuesCoversEveryValueKind() {
        #expect(!AppRouter.carriesValidRouteValues(.book(id: "a/b")))
        #expect(!AppRouter.carriesValidRouteValues(.chapter(bookId: "ok", chapter: 0)))
        #expect(!AppRouter.carriesValidRouteValues(.pairAccept(code: "..")))
        #expect(!AppRouter.carriesValidRouteValues(.profile(.journey(id: "a?b"))))
        #expect(!AppRouter.carriesValidRouteValues(.profile(.event(id: "a#b"))))
        #expect(!AppRouter.carriesValidRouteValues(.profile(.commitment(id: ""))))
        #expect(AppRouter.carriesValidRouteValues(.book(id: "atomic-habits")))
        #expect(AppRouter.carriesValidRouteValues(.profile(.seasonalEvent)))
        #expect(AppRouter.carriesValidRouteValues(.profile(nil)))
        // App Intent routes carry no value; both still pass through `route(_:)`.
        #expect(AppRouter.carriesValidRouteValues(AppRouter.navigationRequest(from: .personalLibrary)))
        #expect(AppRouter.carriesValidRouteValues(AppRouter.navigationRequest(from: .reviews)))
    }

    @Test("legitimate values still navigate", arguments: RouteEntryPoint.allCases)
    func legitimateValuesStillNavigate(_ entry: RouteEntryPoint) async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "route-values-good-\(entry.rawValue)")
        model.selectedTab = .settings
        entry.deliver(try #require(entry.url(path: "book/atomic-habits")), to: model)
        #expect(model.selectedTab == .library)
        #expect(!model.libraryRouter.isAtRoot)
    }

    // MARK: Handoff (red-team F)

    @Test("a Handoff whose bookId fails validation queues no ReadingFlow", arguments: [
        "a/b", "..", ".", "abc?x=1", "a#b", "a%2Fb", "", "caf\u{e9}", String(repeating: "x", count: 129), "library",
    ])
    func handoffValidatesTheBookId(_ bookId: String) {
        let (model, _) = makeSignedOutRouteModel()
        model.handleHandoff(bookId: bookId, chapterNumber: 1, variantFamilyRaw: nil)
        #expect(model.pendingHandoffFlow == nil, "queued \(String(describing: model.pendingHandoffFlow))")
    }

    @Test("a Handoff with a non-positive chapter queues nothing; a valid one is queued")
    func handoffValidatesTheChapter() {
        let (model, _) = makeSignedOutRouteModel()
        model.handleHandoff(bookId: "atomic-habits", chapterNumber: 0, variantFamilyRaw: nil)
        #expect(model.pendingHandoffFlow == nil)
        model.handleHandoff(bookId: "atomic-habits", chapterNumber: 3, variantFamilyRaw: nil)
        #expect(model.pendingHandoffFlow?.bookId == "atomic-habits")
        #expect(model.pendingHandoffFlow?.chapterNumber == 3)
    }
}
