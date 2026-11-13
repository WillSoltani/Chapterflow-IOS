import CoreKit
import Foundation
import Models
import Networking
import os
import Persistence
import ReaderFeature
import SocialFeature
import SwiftUI
import Testing
@testable import AppFeature
@testable import EngagementFeature

// W2-SURFACES — every engagement link and push opens the screen it names
// (CL-057, invariant 24), and the chapter-end Reflect CTA opens that chapter's
// Apply sheet (CL-044, invariant 21).
//
// RED PROOF at `fcb766b`: `AppRouter.handle(deepLink:)` sent `.journey`,
// `.event` and `.engagement` to `selectedTab = .home` and nothing else, and the
// server's own vocabulary (`progress/*`, `journeys/<id>`, `events`,
// `commitments`, `scenarios`, `partner`, `home`) parsed to `.unknown`. At the
// stage-3 head those parsed, but their router arms were `break`. Reverting
// the router destinations fails `engagementLinksOpenTheirScreenNeverBareHome`.

/// One row of the server's route table (`docs/ios/PUSH-CONTRACT.md` §5, plus
/// the id-less hubs `_lib/push-payload-core.ts` `routeSpecFor` emits).
struct EngagementLinkCase: Sendable, CustomTestStringConvertible {
    let url: String
    let tab: AppTab
    /// What the Profile stack holds afterwards (`nil`: nothing pushed).
    let profileRoute: ProfileRoute?
    let opensInbox: Bool
    /// `home` and `library` are public: a guest may open them.
    let isPrivate: Bool

    var testDescription: String { url }

    static func profile(_ url: String, _ route: ProfileRoute?) -> Self {
        Self(url: url, tab: .profile, profileRoute: route, opensInbox: false, isPrivate: true)
    }

    static func inbox(_ url: String) -> Self {
        Self(url: url, tab: .home, profileRoute: nil, opensInbox: true, isPrivate: true)
    }
}

let engagementLinkCases: [EngagementLinkCase] = [
    .profile("chapterflow://progress", nil),
    .profile("chapterflow://progress/streak", .streak),
    .profile("chapterflow://progress/tier", .tier),
    .profile("chapterflow://progress/achievements", .badges),
    .profile("chapterflow://journeys/j-habits", .journey(id: "j-habits")),
    .profile("chapterflow://events/autumn", .event(id: "autumn")),
    .profile("chapterflow://events", .seasonalEvent),
    .profile("chapterflow://commitments", .commitments),
    .profile("chapterflow://commitments/c-1", .commitment(id: "c-1")),
    .profile("chapterflow://partner", .partners),
    // Legacy spellings name the same screens.
    .profile("chapterflow://journey/j-habits", .journey(id: "j-habits")),
    .profile("chapterflow://event/autumn", .event(id: "autumn")),
    .profile("chapterflow://engagement", nil),
    .profile("chapterflow://profile", nil),
    // Scenarios are listed per chapter only: the inbox is the documented fallback.
    .inbox("chapterflow://scenarios"),
    .inbox("chapterflow://scenarios/s-1"),
    .inbox("chapterflow://notifications"),
    EngagementLinkCase(url: "chapterflow://home", tab: .home, profileRoute: nil, opensInbox: false, isPrivate: false),
    EngagementLinkCase(url: "chapterflow://library", tab: .library, profileRoute: nil, opensInbox: false, isPrivate: false),
]

@Suite("Engagement routing (CL-057)")
@MainActor
struct EngagementRoutingTests {

    @Test("each engagement link opens its screen, never a bare switch to Home", arguments: engagementLinkCases)
    func engagementLinksOpenTheirScreenNeverBareHome(_ link: EngagementLinkCase) async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "engagement-routes")
        // A stale screen on the Profile stack must not survive the link.
        model.selectedTab = .settings
        model.profileRouter.push(ProfileRoute.tier)
        model.profileRouter.push(ProfileRoute.badges)

        model.handle(url: try #require(URL(string: link.url)))

        expectDestination(link, on: model)
    }

    @Test("a link received with no scope replays to its screen after sign-in", arguments: engagementLinkCases.filter(\.isPrivate))
    func engagementLinkReplaysAfterAuth(_ link: EngagementLinkCase) async throws {
        let (model, session) = makeSignedOutRouteModel()
        model.handle(url: try #require(URL(string: link.url)))

        // Held for sign-in, not dropped and not opened without an account.
        #expect(model.pendingNavigationRequest != nil)
        #expect(model.showAuthGate)
        #expect(model.profileRouter.isAtRoot)

        try await activate(model: model, session: session, subject: "engagement-replay")
        model.replayPendingNavigationRequest()

        expectDestination(link, on: model)
        #expect(model.pendingNavigationRequest == nil)
    }

    private func expectDestination(_ link: EngagementLinkCase, on model: AppModel) {
        #expect(model.selectedTab == link.tab, "\(link.url) selected \(model.selectedTab)")
        #expect(model.showNotificationInbox == link.opensInbox, "\(link.url) inbox")
        if link.tab == .profile {
            let expected = link.profileRoute.map { NavigationPath([$0]) } ?? NavigationPath()
            #expect(model.profileRouter.path == expected, "\(link.url) pushed the wrong Profile screen")
        }
        if link.url != "chapterflow://home", link.tab == .home {
            #expect(model.showNotificationInbox, "\(link.url) must not be a bare tab switch to Home")
        }
    }

    // MARK: - Chapter end (invariant 21)

    @Test("the chapter-end Reflect opens the Apply sheet for the chapter the reader loaded")
    func chapterEndReflectOpensApplySheetForTheLoadedChapter() async throws {
        let reader = Self.makeReader(chapter: 1)
        reader.load()
        await settleOnMain(reason: "the fake chapter to load") {
            if case .loaded = reader.phase { return true }
            return false
        }
        guard case .loaded(let controls) = reader.phase else {
            Issue.record("the fake chapter must load, got \(reader.phase)")
            return
        }

        var opened: [ChapterApplyRequest] = []
        ReadingFlowView.wireReflect(readerModel: reader, available: true) { opened.append($0) }
        let onReflect = try #require(reader.onReflect, "an active scope must draw Reflect")
        onReflect()

        let request = try #require(opened.first)
        #expect(opened.count == 1)
        #expect(request.bookId == reader.bookId)
        #expect(request.chapterNumber == 1)
        #expect(request.examples.count == controls.resolvedChapter.examples.count)

        // Without a scope's chapter sheets the CTA is withdrawn, not left dead.
        ReadingFlowView.wireReflect(readerModel: reader, available: false) { opened.append($0) }
        #expect(reader.onReflect == nil)
    }

    @Test("with no reflections builder the Apply sheet draws no reflections part")
    func applySheetDrawsNoReflectionsPartWithoutABuilder() {
        let entry = Self.makeEntry(reports: FakeSocialRepository())
        let request = ChapterApplyRequest(bookId: "b-atomic-habits", chapterNumber: 1, examples: [])

        let bare = ChapterApplyHostView(request: request, entry: entry, reflections: nil)
        #expect(bare.parts == [.commitment, .scenarios])

        // The seam the integrator connects (WAVE_PLAN wiring[2]) adds exactly one part.
        let wired = ChapterApplyHostView(request: request, entry: entry) { _, _, _ in AnyView(Text("reflections")) }
        #expect(wired.parts == [.commitment, .scenarios, .reflections])
    }

    @Test("a community scenario report reaches the social report producer as community_scenario")
    func reportCarriesCommunityScenarioContentType() async {
        let social = FakeSocialRepository()
        let reporter = CommunityScenarioReporter(repository: social)
        let row = CommunityScenario(
            id: "community-sub-7",
            title: "Morning pages",
            scenario: "A scenario long enough to be a real community submission body for the route.",
            whatToDo: "Write three pages first.",
            whyItMatters: "It clears the noise.",
            scope: .work,
            authorName: nil,
            createdAt: Date(timeIntervalSince1970: 1_790_000_000)
        )

        let outcome = await reporter.submit(CommunityScenarioReportTarget(scenario: row), reason: .spam, details: "")

        #expect(outcome == .recorded)
        let recorded = await social.recordedReportContent
        #expect(recorded.count == 1)
        #expect(recorded.first?.contentId == "community-sub-7")
        #expect(recorded.first?.contentType == "community_scenario")
    }

    // MARK: - Support

    private static func makeReader(chapter: Int) -> ReaderModel {
        let suite = "EngagementRoutingTests.\(UUID().uuidString)"
        return ReaderModel(
            bookId: "b-atomic-habits",
            chapterNumber: chapter,
            variantFamily: .emh,
            repository: FakeReaderRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "a."),
            reachability: ReachabilityService(),
            connectivityCheck: { true }
        )
    }

    private static func makeEntry(reports: FakeSocialRepository) -> ChapterApplyEntry {
        let client = MockAPIClient()
        let commitments = CommitmentsModel(repository: CommitmentRepository(apiClient: client))
        return ChapterApplyEntry(
            hub: ChapterApplyHub(scenarioRepository: ScenarioRepository(apiClient: client), commitments: commitments),
            reporter: CommunityScenarioReporter(repository: reports)
        )
    }
}

// MARK: - Composition seams (invariants 20, 26)

@Suite("Engagement surface composition seams")
@MainActor
struct EngagementSurfaceSeamTests {

    /// Invariant 26 at the composition seam: the tier guard reads THIS
    /// account's store under THIS account's key, so account A having
    /// celebrated a tier cannot suppress account B's own promotion.
    @Test("the tier celebration guard is per account")
    func tierCelebrationGuardIsPerAccount() async throws {
        let graphA = try await makeEngagementSeamGraph(urlSession: SurfaceWireURLProtocol.session())
        let graphB = try await makeEngagementSeamGraph(urlSession: SurfaceWireURLProtocol.session())
        // A has already celebrated analyst; B last celebrated reader.
        try graphA.keyValueStore.set("analyst", forKey: TierModel.celebratedTierKey(account: graphA.context.accountID))
        try graphB.keyValueStore.set("reader", forKey: TierModel.celebratedTierKey(account: graphB.context.accountID))

        let ownerA = makeOwner(graph: graphA)
        let ownerB = makeOwner(graph: graphB)
        ownerA.engagementSurfaces?.tier.load()
        ownerB.engagementSurfaces?.tier.load()

        // The server says analyst for both: B was promoted, A was not.
        #expect(await firstCelebration(of: ownerB) == .tierUp(newTier: "analyst", previousTier: "reader"))
        #expect(ownerA.celebrations.currentEvent == nil)
    }

    /// OD-07: the standalone dashboard is not a screen. Its model produces the
    /// widgets' snapshot; its view has no production constructor anywhere.
    ///
    /// `nonisolated` and pruned: a source walk on the main actor that descended
    /// into `.build` trees held the main actor for ~10 s and starved the
    /// suite's main-actor lifecycle tests.
    @Test("the standalone DashboardView has no production constructor")
    nonisolated func dashboardViewHasNoProductionConstructor() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let pruned: Set<String> = [".build", "Tests", ".git", "DerivedData", ".l10n-derived", ".swiftpm"]
        var scanned = 0
        var offenders: [String] = []
        for top in ["Packages", "ChapterFlow", "ChapterflowWidgets", "SharedExtensionKit"] {
            let base = repoRoot.appending(path: top)
            guard let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil) else { continue }
            for case let file as URL in files {
                if pruned.contains(file.lastPathComponent) {
                    files.skipDescendants()
                    continue
                }
                guard file.pathExtension == "swift" else { continue }
                scanned += 1
                let text = try String(contentsOf: file, encoding: .utf8)
                let relative = file.path.replacingOccurrences(of: repoRoot.path, with: "")
                offenders += Self.dashboardViewConstructorLines(in: text).map { "\(relative):\($0)" }
            }
        }
        #expect(scanned > 500, "the scan must actually read the sources (read \(scanned))")
        #expect(offenders.isEmpty, "DashboardView is constructed outside previews: \(offenders)")
    }

    /// Pins the scanner itself: the repo holds no offender today, so without
    /// planted ones the scan above would pass whether or not the preview
    /// exemption ever ends. Each planted line sits where a never-reset
    /// exemption would hide it.
    @Test("the DashboardView scan resumes after each #Preview block closes")
    nonisolated func dashboardViewScanResumesAfterEachPreview() {
        let source = """
        import SwiftUI
        #Preview("one line") { DashboardView(model: .preview) }
        let afterOneLinePreview = DashboardView(model: live)
        #Preview("multi line")
        {
            VStack {
                DashboardView(model: .preview)
            }
        }
        struct Host: View {
            var body: some View { DashboardView(model: live) }
        }
        #Preview { DashboardView(model: .preview) }
        """
        #expect(Self.dashboardViewConstructorLines(in: source) == [3, 11])
    }

    /// The 1-based lines of `text` that construct `DashboardView(` outside a
    /// `#Preview { … }` block. The exemption starts at a line beginning with
    /// `#Preview` and ends when that block's brace depth returns to 0, so
    /// production code after a preview is still scanned.
    nonisolated static func dashboardViewConstructorLines(in text: String) -> [Int] {
        var lines: [Int] = []
        var inPreviews = false
        var previewDepth = 0
        var previewOpened = false
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            if !inPreviews, line.hasPrefix("#Preview") {
                inPreviews = true
                previewDepth = 0
                previewOpened = false
            }
            if line.contains("DashboardView("), !inPreviews {
                lines.append(index + 1)
            }
            if inPreviews {
                for character in line {
                    if character == "{" {
                        previewDepth += 1
                        previewOpened = true
                    } else if character == "}" {
                        previewDepth -= 1
                    }
                }
                if previewOpened, previewDepth <= 0 { inPreviews = false }
            }
        }
        return lines
    }
}

// MARK: - Profile facts survive one failed check (invariant 18, doctrine: a
// control that appears to do something must do it)

@Suite("Profile facts retry")
@MainActor
struct ProfileFactsRetryTests {

    /// The session-owned event model outlives one failed check: Profile asking
    /// again (it does on every appearance) reads the server again, so a reader
    /// offline at launch is not left without the Event row for the whole scope.
    @Test("one failed event check does not hide a running event for the rest of the scope")
    func profileListsTheEventAfterARetriedCheck() async throws {
        EventOutageURLProtocol.eventsDown.withLock { $0 = true }
        let graph = try await makeEngagementSeamGraph(urlSession: EventOutageURLProtocol.session())
        let owner = makeOwner(graph: graph)
        let surfaces = try #require(owner.engagementSurfaces)

        surfaces.loadProfileFacts()
        await settleOnMain(reason: "the failed event check") {
            if case .error = surfaces.seasonalEvent.loadState { return true }
            return false
        }
        if case .error = surfaces.seasonalEvent.loadState { } else {
            Issue.record("the outage must fail the check, got \(surfaces.seasonalEvent.loadState)")
        }
        #expect(!surfaces.profileRoutes.contains(.seasonalEvent))

        EventOutageURLProtocol.eventsDown.withLock { $0 = false }
        surfaces.loadProfileFacts() // Profile appears again
        await settleOnMain(reason: "the retried event check") { surfaces.seasonalEvent.activeEvent != nil }
        #expect(surfaces.profileRoutes.contains(.seasonalEvent), "one failed check hid the event for the whole scope")
    }
}

/// `SurfaceWireURLProtocol`'s deployed answers, except that `GET /book/events/active`
/// fails in transport while ``eventsDown`` is on (offline at launch). Only
/// ``ProfileFactsRetryTests/profileListsTheEventAfterARetriedCheck()``
/// uses this class, so the switch is not shared with any other test.
final class EventOutageURLProtocol: URLProtocol, @unchecked Sendable {
    // concurrency-invariant: `eventsDown` is only read and written through its lock.
    static let eventsDown = OSAllocatedUnfairLock(initialState: false)

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EventOutageURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let path = url.path
        if path.hasSuffix("/book/events/active"), Self.eventsDown.withLock({ $0 }) {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let body: Data? = if path.hasSuffix("/book/me/tier") {
            SurfaceWireURLProtocol.tier
        } else if path.hasSuffix("/book/events/active") {
            SurfaceWireURLProtocol.activeEvents
        } else {
            DeployedEngagementWire.body(
                forPath: path,
                streak: DeployedEngagementWire.streak(current: 3, lastActiveDate: "2026-09-25")
            )
        }
        if let response = HTTPURLResponse(
            url: url, statusCode: body == nil ? 404 : 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: body ?? Data(#"{"error":{"code":"not_found"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

// MARK: - Id links open the named item (V2-08, W6-WIRE-SAFETY)
//
// RED PROOF at `46ba9f7`: `AppRouter.engagementRequest` mapped `.event(id)` to
// `.profile(.seasonalEvent)` (the running event, whatever the id) and
// `.commitment(id)` to `.profile(.commitments)` (the list). The three rows
// above for events/autumn, event/autumn and commitments/c-1 changed from the
// hub to the id-carrying routes (Invariant 8); every other row is unchanged.

@Suite("Engagement id links (V2-08)")
@MainActor
struct EngagementIdLinkTests {

    static func event(_ id: String) -> SeasonalEvent {
        SeasonalEvent(
            eventId: id, title: "Autumn Reading", description: nil, startsAt: nil, endsAt: nil,
            targetChapters: nil, dailyTarget: nil, badge: nil, bonusIp: nil
        )
    }

    static func commitment(_ id: String) -> Commitment {
        Commitment(
            id: id, bookId: "atomic-habits", chapterId: "atomic-habits-ch01", ifStatement: "If I sit down, then I read",
            thenStatement: "", followUpDate: Date(timeIntervalSinceNow: 86_400), status: .active, outcome: nil,
            reflection: nil, createdAt: Date(), chapterNumber: 1
        )
    }

    /// A comparable name for a resolution (`AppError` is not `Equatable` here).
    static func name(_ resolution: EngagementItemLink.EventResolution) -> String {
        switch resolution {
        case .loading: "loading"
        case .running: "running"
        case .notRunning: "notRunning"
        case .failed(let error): if case .offline = error { "failed(offline)" } else { "failed(\(error))" }
        }
    }

    static func name(_ resolution: EngagementItemLink.CommitmentResolution) -> String {
        switch resolution {
        case .loading: "loading"
        case .found(let commitment): "found(\(commitment.id))"
        case .notFound: "notFound"
        case .failed(let error): if case .offline = error { "failed(offline)" } else { "failed(\(error))" }
        }
    }

    @Test("events/<other id> while event X runs shows the not-running state", arguments: [
        "chapterflow://events/winter", "chapterflow://event/winter",
    ])
    func otherEventIdShowsNotRunning(_ url: String) async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "event-id-links")
        model.handle(url: try #require(URL(string: url)))

        // The link names its event, never the hub that shows whichever one runs.
        #expect(model.profileRouter.path == NavigationPath([ProfileRoute.event(id: "winter")]), "\(url)")
        let autumnRunning = SeasonalEventModel.LoadState.loaded(event: Self.event("autumn"), progress: nil)
        #expect(Self.name(EngagementItemLink.event(id: "winter", in: autumnRunning)) == "notRunning")
        #expect(Self.name(EngagementItemLink.event(id: "autumn", in: autumnRunning)) == "running")
    }

    @Test("an event link resolves only from what the server answered")
    func eventResolutionIsHonest() {
        #expect(Self.name(EngagementItemLink.event(id: "autumn", in: .loading)) == "loading")
        #expect(Self.name(EngagementItemLink.event(id: "autumn", in: .loaded(event: nil, progress: nil))) == "notRunning")
        #expect(Self.name(EngagementItemLink.event(id: "autumn", in: .error(.offline))) == "failed(offline)")
    }

    @Test("commitments/<id> opens its check-in; an unknown id shows not-found")
    func commitmentIdOpensItsCheckIn() async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "commitment-id-links")
        model.handle(url: try #require(URL(string: "chapterflow://commitments/c-1")))

        #expect(model.profileRouter.path == NavigationPath([ProfileRoute.commitment(id: "c-1")]))
        let loaded = CommitmentsModel.LoadState.loaded([Self.commitment("c-0"), Self.commitment("c-1")])
        #expect(Self.name(EngagementItemLink.commitment(id: "c-1", in: loaded)) == "found(c-1)")
        #expect(Self.name(EngagementItemLink.commitment(id: "c-9", in: loaded)) == "notFound")
    }

    @Test("a commitment link resolves only from what the server answered")
    func commitmentResolutionIsHonest() {
        #expect(Self.name(EngagementItemLink.commitment(id: "c-1", in: .idle)) == "loading")
        #expect(Self.name(EngagementItemLink.commitment(id: "c-1", in: .loading)) == "loading")
        #expect(Self.name(EngagementItemLink.commitment(id: "c-1", in: .loaded([]))) == "notFound")
        #expect(Self.name(EngagementItemLink.commitment(id: "c-1", in: .error(.offline))) == "failed(offline)")
    }

    @Test("the Profile stack builds a screen for an event or commitment by id from the scope's own surfaces")
    func idRoutesHaveDestinations() async throws {
        let graph = try await makeEngagementSeamGraph()
        let owner = makeOwner(graph: graph)
        let surfaces = try #require(owner.engagementSurfaces)
        for route in [ProfileRoute.event(id: "autumn"), .commitment(id: "c-1"), .seasonalEvent, .commitments] {
            #expect(EngagementItemLink.destination(route, surfaces: surfaces, returnToProfile: {}) != nil, "\(route)")
        }
        #expect(EngagementItemLink.destination(.streak, surfaces: surfaces, returnToProfile: {}) == nil)
    }

    @Test("the hubs keep their destinations")
    func hubsKeepTheirDestinations() async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "hub-links")
        model.handle(url: try #require(URL(string: "chapterflow://events")))
        #expect(model.profileRouter.path == NavigationPath([ProfileRoute.seasonalEvent]))
        model.handle(url: try #require(URL(string: "chapterflow://commitments")))
        #expect(model.profileRouter.path == NavigationPath([ProfileRoute.commitments]))
    }
}

// MARK: - Id link screens and reads (V2-08): a link judges from its own forced
// read and its Try Again reads again. `LinkReadClient`, `builtView`, the fixtures
// and more rows of this suite are in DeepLinkRouteValueTests.swift (line budget).

@Suite("Engagement id link screens and reads (V2-08)")
@MainActor
struct EngagementIdLinkReadTests {

    // MARK: The Profile stack builds the by-id screens (red-team G, H at the view)

    @Test("an event or commitment id route builds the by-id screen for that id from the scope's own models")
    func idRoutesBuildTheByIdScreens() async throws {
        let graph = try await makeEngagementSeamGraph()
        let owner = makeOwner(graph: graph)
        let surfaces = try #require(owner.engagementSurfaces)
        func built(_ route: ProfileRoute) -> AnyView? {
            AppRootView.profileDestination(
                route, models: owner, socialRepository: { graph.socialRepository }, openBook: { _ in }, returnToProfile: {}
            )
        }

        let event = try #require(builtView(EventLinkView.self, from: built(.event(id: "autumn"))),
                                 "events/autumn must open the event it names, not the hub")
        #expect(event.eventId == "autumn")
        #expect(event.model === surfaces.seasonalEvent)

        let commitment = try #require(builtView(CommitmentLinkView.self, from: built(.commitment(id: "c-1"))),
                                      "commitments/c-1 must open that commitment, not the list")
        #expect(commitment.commitmentId == "c-1")
        #expect(commitment.model === surfaces.commitments)

        // The hubs keep their screens.
        #expect(builtView(SeasonalEventLinkView.self, from: built(.seasonalEvent)) != nil)
        #expect(builtView(CommitmentsView.self, from: built(.commitments)) != nil)
    }

    // MARK: A commitment link judges from its own read and presents its check-in

    @Test("a commitment made after the list loaded is found and its check-in presented, once")
    func commitmentMadeSinceTheListLoadedIsFound() async throws {
        let client = LinkReadClient()
        client.script(LinkReadClient.commitments, Self.listing("c-0"), Self.listing("c-0", "c-1"))
        let model = Self.commitmentsModel(client)
        await model.refresh() // the list as it was earlier in the session

        let link = CommitmentLink(model: model, commitmentId: "c-1")
        #expect(EngagementIdLinkTests.name(link.resolution) == "loading")
        await link.open()
        #expect(client.reads(LinkReadClient.commitments) == 2, "the link did not read the server")
        #expect(EngagementIdLinkTests.name(link.resolution) == "found(c-1)")
        #expect(link.checkIn?.id == "c-1", "the check-in for the named commitment was not presented")

        link.checkIn = nil // the reader closes the sheet
        await link.open()  // the screen appears again
        #expect(link.checkIn == nil, "the check-in was presented a second time")
        #expect(client.reads(LinkReadClient.commitments) == 2, "appearing again re-read and dropped the verdict")
    }

    @Test("Try Again after a failed first load reads the server again and opens the commitment")
    func commitmentRetryAfterAFailedLoadReadsAgain() async {
        let client = LinkReadClient()
        client.script(LinkReadClient.commitments, .failure(.offline), .failure(.offline), Self.listing("c-1"))
        let model = Self.commitmentsModel(client)
        model.load() // the first load, from the scope or the hub: it fails
        await settleOnMain(reason: "the failed first load") {
            if case .error = model.loadState { return true }
            return false
        }
        #expect(client.reads(LinkReadClient.commitments) == 1)

        let link = CommitmentLink(model: model, commitmentId: "c-1")
        await link.open()
        #expect(client.reads(LinkReadClient.commitments) == 2)
        #expect(EngagementIdLinkTests.name(link.resolution) == "failed(offline)")

        await link.retry()
        #expect(client.reads(LinkReadClient.commitments) == 3, "Try Again did not read the server")
        #expect(EngagementIdLinkTests.name(link.resolution) == "found(c-1)")
        #expect(link.checkIn?.id == "c-1")
    }
}
