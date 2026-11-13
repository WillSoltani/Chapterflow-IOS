import CoreKit
import EngagementFeature
import Foundation
import Models
import Networking
import os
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

    /// The router's two checks are each pinned alone. `DeepLink` parsing already
    /// refuses these values, so the links below are built in process, and each
    /// check is driven directly: one removed, its own test goes red.
    @Test("a refused value never becomes a navigation request", arguments: [
        DeepLink.book(id: "a/b"), .chapter(bookId: "a#b", chapter: 2), .chapter(bookId: "atomic-habits", chapter: 0),
        .pairAccept(code: "AB 2C"), .journey(id: "%2e%2e"), .event(id: "e/1"), .commitment(id: "c?1"),
    ])
    func refusedValueBecomesNoRequest(_ link: DeepLink) {
        #expect(AppRouter.navigationRequest(from: link) == nil, "\(link) became a request")
    }

    @Test("the same links with good values do become requests (control)")
    func goodValuesBecomeRequests() {
        #expect(AppRouter.navigationRequest(from: .book(id: "atomic-habits")) == .book(id: "atomic-habits"))
        #expect(AppRouter.navigationRequest(from: .chapter(bookId: "atomic-habits", chapter: 2))
            == .chapter(bookId: "atomic-habits", chapter: 2))
        #expect(AppRouter.navigationRequest(from: .pairAccept(code: "AB2CD3EF")) == .pairAccept(code: "AB2CD3EF"))
        #expect(AppRouter.navigationRequest(from: .journey(id: "j-habits")) == .profile(.journey(id: "j-habits")))
        #expect(AppRouter.navigationRequest(from: .event(id: "autumn")) == .profile(.event(id: "autumn")))
        #expect(AppRouter.navigationRequest(from: .commitment(id: "c-1")) == .profile(.commitment(id: "c-1")))
    }

    @Test("route refuses a request carrying a bad value, whatever produced it", arguments: [
        AppNavigationRequest.book(id: "a/b"), .chapter(bookId: "atomic-habits", chapter: 0), .pairAccept(code: ".."),
        .profile(.journey(id: "a?b")), .profile(.event(id: "a#b")), .profile(.commitment(id: "")),
    ])
    func routeRefusesABadRequest(_ request: AppNavigationRequest) {
        for signedIn in [true, false] {
            let router = AppRouter()
            router.selectedTab = .settings
            router.route(
                request,
                hasActiveScope: signedIn,
                currentAccountID: signedIn ? "acct-route" : nil,
                authIsSignedOutOrUnknown: !signedIn
            )
            let label = "\(request) signedIn=\(signedIn)"
            #expect(router.selectedTab == .settings, "\(label) switched to \(router.selectedTab)")
            #expect(router.libraryRouter.isAtRoot, "\(label) pushed a library route")
            #expect(router.profileRouter.isAtRoot, "\(label) pushed a profile route")
            #expect(router.pendingNavigationRequest == nil, "\(label) queued a pending route")
            #expect(router.pendingHandoffFlow == nil, "\(label) queued a reading flow")
            #expect(router.pendingPairAcceptCode.isEmpty, "\(label) set a pair code")
            #expect(!router.showAuthGate, "\(label) raised the auth gate")
        }
    }

    @Test("route takes a request with good values (control)")
    func routeTakesAGoodRequest() {
        let router = AppRouter()
        router.selectedTab = .settings
        router.route(.book(id: "atomic-habits"), hasActiveScope: true, currentAccountID: "acct-route", authIsSignedOutOrUnknown: false)
        #expect(router.selectedTab == .library)
        #expect(!router.libraryRouter.isAtRoot)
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

// MARK: - Id link reads (V2-08): support and more rows of `EngagementIdLinkReadTests`
//
// That suite lives in EngagementRoutingTests.swift; these are here because of
// that file's 600-line budget (`swiftlint --strict` file_length).

/// The view a builder wrapped in `AnyView`, when it is a `V`.
@MainActor
func builtView<V>(_ type: V.Type, from view: AnyView?) -> V? {
    guard let view, let storage = Mirror(reflecting: view).children.first?.value else { return nil }
    return Mirror(reflecting: storage).children.first { $0.value is V }?.value as? V
}

/// Answers `GET /book/events/active` and `GET /book/me/commitments` from
/// scripted answers, in order, and counts the reads of each.
final class LinkReadClient: APIClientProtocol, @unchecked Sendable {
    // concurrency-invariant: `state` is only read and written through its lock.
    enum Answer: @unchecked Sendable {
        case value(any Sendable)
        case failure(AppError)
    }

    private struct State {
        var answers: [String: [Answer]] = [:]
        var reads: [String: Int] = [:]
    }

    static let events = "/book/events/active"
    static let commitments = "/book/me/commitments"

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    func script(_ path: String, _ answers: Answer...) {
        state.withLockUnchecked { $0.answers[path, default: []].append(contentsOf: answers) }
    }

    func reads(_ path: String) -> Int { state.withLockUnchecked { $0.reads[path, default: 0] } }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        let answer = state.withLockUnchecked { state -> Answer? in
            state.reads[endpoint.path, default: 0] += 1
            guard var queue = state.answers[endpoint.path], !queue.isEmpty else { return nil }
            let next = queue.removeFirst()
            state.answers[endpoint.path] = queue
            return next
        }
        switch answer {
        case .value(let value)?:
            guard let typed = value as? T else {
                throw AppError.server(code: "scripted_type", message: "\(type(of: value)) is not \(T.self)", requestId: nil)
            }
            return typed
        case .failure(let error)?:
            throw error
        case nil:
            throw AppError.server(code: "unscripted", message: "no answer scripted for \(endpoint.path)", requestId: nil)
        }
    }
}

extension EngagementIdLinkReadTests {

    static func running(_ id: String?) -> LinkReadClient.Answer {
        .value(ActiveEventResponse(event: id.map(EngagementIdLinkTests.event)))
    }

    static func listing(_ ids: String...) -> LinkReadClient.Answer {
        .value(CommitmentsResponse(commitments: ids.map(EngagementIdLinkTests.commitment)))
    }

    static func eventModel(_ client: LinkReadClient) -> SeasonalEventModel {
        SeasonalEventModel(repository: SeasonalEventRepository(apiClient: client), celebrationPresenter: CelebrationPresenter())
    }

    static func commitmentsModel(_ client: LinkReadClient) -> CommitmentsModel {
        CommitmentsModel(repository: CommitmentRepository(apiClient: client))
    }

    // MARK: An event link judges from its own read

    @Test("an event that started after the scope loaded is shown running, never 'not running'")
    func eventStartedSinceTheScopeLoadedIsRunning() async {
        let client = LinkReadClient()
        client.script(LinkReadClient.events, Self.running(nil), Self.running("autumn"))
        let model = Self.eventModel(client)
        await model.refresh() // Profile's check, earlier in the session: nothing running
        #expect(model.isKnownToHaveNoActiveEvent)

        let link = EventLink(model: model, eventId: "autumn")
        #expect(EngagementIdLinkTests.name(link.resolution) == "loading", "a verdict before this link's own read")
        await link.open()
        #expect(client.reads(LinkReadClient.events) == 2, "the link did not read the server")
        #expect(EngagementIdLinkTests.name(link.resolution) == "running")
    }

    @Test("an event link says 'not running' only from the server's answer to its own read")
    func notRunningComesFromThisLinksRead() async {
        let client = LinkReadClient()
        client.script(LinkReadClient.events, Self.running("autumn"), Self.running("autumn"))
        let model = Self.eventModel(client)
        await model.refresh()

        let link = EventLink(model: model, eventId: "winter")
        await link.open()
        #expect(EngagementIdLinkTests.name(link.resolution) == "notRunning")
    }

    @Test("a failed read leaves an event link unknown, never 'not running'; Try Again reads again")
    func failedEventReadIsUnknownAndRetryReadsAgain() async {
        let client = LinkReadClient()
        client.script(LinkReadClient.events, Self.running(nil), .failure(.offline), Self.running("autumn"))
        let model = Self.eventModel(client)
        await model.refresh()

        let link = EventLink(model: model, eventId: "autumn")
        await link.open()
        #expect(EngagementIdLinkTests.name(link.resolution) == "failed(offline)")
        await link.retry()
        #expect(client.reads(LinkReadClient.events) == 3)
        #expect(EngagementIdLinkTests.name(link.resolution) == "running")
    }

    @Test("a commitment link says 'not found' only from the server's answer to its own read")
    func notFoundComesFromThisLinksRead() async {
        let client = LinkReadClient()
        client.script(LinkReadClient.commitments, Self.listing("c-0"), Self.listing("c-0"))
        let model = Self.commitmentsModel(client)
        await model.refresh()

        let link = CommitmentLink(model: model, commitmentId: "c-9")
        await link.open()
        #expect(EngagementIdLinkTests.name(link.resolution) == "notFound")
        #expect(link.checkIn == nil)
    }

    @Test("an offline read served from the cache leaves a commitment link unknown, never 'not found'")
    func cachedOfflineAnswerIsNotNotFound() async throws {
        let client = LinkReadClient()
        client.script(LinkReadClient.commitments, Self.listing("c-0"), .failure(.offline))
        let model = Self.commitmentsModel(client)
        await model.refresh()
        try await Task.sleep(for: .milliseconds(5)) // the link opens strictly after the list was answered

        let link = CommitmentLink(model: model, commitmentId: "c-1")
        await link.open()
        #expect(EngagementIdLinkTests.name(link.resolution) == "failed(offline)")
    }
}

// MARK: - No answer time is no answer (red-team R8)

extension EngagementIdLinkReadTests {

    @Test("a loaded state with no server answer time is unknown, never 'not running' or 'not found'")
    func noAnswerTimeIsNeverAVerdict() {
        let returned = EngagementLinkRead.Phase.returned(startedAt: Date(timeIntervalSince1970: 1_000))
        #expect(!EngagementLinkRead.answered(since: Date(timeIntervalSince1970: 1_000), nil))
        #expect(!EngagementLinkRead.answered(since: .distantPast, nil), "no answer time counted as an answer")

        let event = EngagementItemLink.event(
            id: "autumn", in: .loaded(event: nil, progress: nil), read: returned, freshness: nil, refreshFailure: nil
        )
        #expect(EngagementIdLinkTests.name(event) == "failed(offline)", "an unconfirmed 'not running'")

        let commitment = EngagementItemLink.commitment(
            id: "c-1", in: .loaded([EngagementIdLinkTests.commitment("c-0")]), read: returned,
            freshness: nil, refreshFailure: nil
        )
        #expect(EngagementIdLinkTests.name(commitment) == "failed(offline)", "an unconfirmed 'not found'")
    }
}

// MARK: - The screens' own controls (red-team V1-V4)
//
// `EventLinkView` and `CommitmentLinkView` hosted in a window, so their own
// `.task` runs, not the link model alone; Try Again is the closure the screen's
// body hands its failure state (`EngagementItemFailureView.retry`, the action of
// `CFErrorState`'s button). Each model already holds an earlier answer, so the
// model's own `load()` is a no-op: only the link's forced read reaches the server.

#if canImport(AppKit)
import AppKit

extension EngagementIdLinkReadTests {

    @Test("the event link screen reads the server when it appears")
    func eventScreenReadsWhenItAppears() async {
        let client = LinkReadClient()
        client.script(LinkReadClient.events, Self.running(nil), Self.running("autumn"))
        let model = Self.eventModel(client)
        await model.refresh() // Profile's earlier check: nothing running

        let hosted = HostedLinkScreen(EventLinkView(model: model, eventId: "autumn", returnToProfile: {}))
        defer { hosted.close() }
        await hosted.pump { client.reads(LinkReadClient.events) >= 2 }
        #expect(client.reads(LinkReadClient.events) == 2, "the screen appeared without this link's own read")
    }

    @Test("Try Again on the event link screen reads the server again")
    func eventScreenTryAgainReadsAgain() async throws {
        let client = LinkReadClient()
        client.script(LinkReadClient.events, Self.running(nil), .failure(.offline), Self.running("autumn"))
        let model = Self.eventModel(client)
        await model.refresh()

        let screen = EventLinkView(model: model, eventId: "autumn", returnToProfile: {})
        let hosted = HostedLinkScreen(screen)
        defer { hosted.close() }
        await hosted.pump { client.reads(LinkReadClient.events) >= 2 && drawn(EngagementItemFailureView.self, in: screen.body) != nil }
        #expect(client.reads(LinkReadClient.events) == 2)
        let failure = try #require(drawn(EngagementItemFailureView.self, in: screen.body), "the failed read did not draw Try Again")
        #expect(failure.title == "Couldn't Load This Event")
        failure.retry()
        await hosted.pump { client.reads(LinkReadClient.events) >= 3 }
        #expect(client.reads(LinkReadClient.events) == 3, "Try Again did not read the server")
    }

    @Test("the commitment link screen reads the server when it appears")
    func commitmentScreenReadsWhenItAppears() async {
        let client = LinkReadClient()
        client.script(LinkReadClient.commitments, Self.listing("c-0"), Self.listing("c-0"))
        let model = Self.commitmentsModel(client)
        await model.refresh() // the list as it was earlier in the session

        let hosted = HostedLinkScreen(CommitmentLinkView(model: model, commitmentId: "c-1", returnToProfile: {}))
        defer { hosted.close() }
        await hosted.pump { client.reads(LinkReadClient.commitments) >= 2 }
        #expect(client.reads(LinkReadClient.commitments) == 2, "the screen appeared without this link's own read")
    }

    @Test("Try Again on the commitment link screen reads the server again")
    func commitmentScreenTryAgainReadsAgain() async throws {
        let client = LinkReadClient()
        client.script(LinkReadClient.commitments, Self.listing("c-0"), .failure(.offline), Self.listing("c-0"))
        let model = Self.commitmentsModel(client)
        await model.refresh()

        let screen = CommitmentLinkView(model: model, commitmentId: "c-1", returnToProfile: {})
        let hosted = HostedLinkScreen(screen)
        defer { hosted.close() }
        await hosted.pump {
            client.reads(LinkReadClient.commitments) >= 2 && drawn(EngagementItemFailureView.self, in: screen.body) != nil
        }
        #expect(client.reads(LinkReadClient.commitments) == 2)
        let failure = try #require(
            drawn(EngagementItemFailureView.self, in: screen.body), "the failed read did not draw Try Again"
        )
        #expect(failure.title == "Couldn't Load This Commitment")
        failure.retry()
        await hosted.pump { client.reads(LinkReadClient.commitments) >= 3 }
        #expect(client.reads(LinkReadClient.commitments) == 3, "Try Again did not read the server")
    }
}

/// The first `V` in a view value's tree. A screen's `body` read outside the
/// window reads the same link object as the window's copy (`@State` holds a
/// reference made in `init`).
@MainActor
func drawn<V>(_ type: V.Type, in value: Any, depth: Int = 0) -> V? {
    if let match = value as? V { return match }
    let mirror = Mirror(reflecting: value)
    // Models and other references are not part of what the body draws.
    guard depth < 24, mirror.displayStyle != .class else { return nil }
    for child in mirror.children {
        if let match = drawn(type, in: child.value, depth: depth + 1) { return match }
    }
    return nil
}

/// A link screen in an on-screen window, so its `.task` runs.
@MainActor
final class HostedLinkScreen {
    private let window: NSWindow
    private let host: NSView

    init(_ view: some View) {
        _ = NSApplication.shared
        host = NSHostingView(rootView: view.frame(width: 390, height: 844))
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 390, height: 844), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
    }

    /// Lays out and yields until `condition` holds, for up to 5 s.
    func pump(until condition: @MainActor () -> Bool) async {
        for _ in 0..<500 where !condition() {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func close() {
        window.orderOut(nil)
        window.contentView = nil
    }
}
#endif
