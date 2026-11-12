import Foundation
import Testing
@testable import LibraryFeature
import Models
import CoreKit
import Persistence
import Fixtures

/// CL-112 — Discover is reachable from Home, and every banner it draws opens a
/// real screen.
///
/// Red-team G: render a banner with a nil handler and these go red. Red-team F:
/// remove Home's entry or its destination and the routing pins below go red.
@MainActor
@Suite("Discover banner honesty and Home entry (CL-112)")
struct DiscoverBannerHonestyTests {

    /// Counts what the banners asked the shell to open.
    @MainActor final class Taps {
        var journeys = 0
        var events: [String] = []
        var loads = 0
    }

    static let event = SeasonalEvent(
        eventId: "spring-sprint",
        title: "Spring Reading Sprint",
        description: "Read five chapters this week",
        startsAt: nil,
        endsAt: nil,
        targetChapters: 5,
        dailyTarget: nil,
        badge: nil,
        bonusIp: nil
    )

    static func banners(_ taps: Taps, event: SeasonalEvent?) -> DiscoverBanners {
        DiscoverBanners(
            onShowJourneys: { taps.journeys += 1 },
            activeEvent: { event },
            loadActiveEvent: { taps.loads += 1 },
            onShowEvent: { taps.events.append($0.eventId) }
        )
    }

    static func discover(isGuest: Bool = false, banners: DiscoverBanners?) -> DiscoverView {
        DiscoverView(
            repository: FakeLibraryRepository(catalog: Fixtures.books),
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: AppPreferences(keyPrefix: "test.discover-banners."),
            store: KeyValueStore(keyPrefix: "test.discover-banners."),
            isGuest: isGuest,
            banners: banners
        )
    }

    // MARK: - Banners

    @Test("No handler → no Journeys banner and no Events banner")
    func noHandlerNoBanner() {
        let view = Self.discover(banners: nil)
        #expect(view.journeysBannerAction == nil)
        #expect(view.eventBanner == nil)
    }

    @Test("Zero or unknown events → no Events banner; Journeys still offered to a reader")
    func noEventNoEventsBanner() {
        let taps = Taps()
        let view = Self.discover(banners: Self.banners(taps, event: nil))
        #expect(view.eventBanner == nil)
        #expect(view.journeysBannerAction != nil)
    }

    @Test("A guest sees neither banner, whatever the shell hands down")
    func guestSeesNeither() {
        let taps = Taps()
        let view = Self.discover(isGuest: true, banners: Self.banners(taps, event: Self.event))
        #expect(view.journeysBannerAction == nil)
        #expect(view.eventBanner == nil)
    }

    @Test("A tap calls the handler once: Journeys opens the list, Events opens that event")
    func tapCallsHandlerOnce() throws {
        let taps = Taps()
        let view = Self.discover(banners: Self.banners(taps, event: Self.event))

        let journeys = try #require(view.journeysBannerAction)
        journeys()
        #expect(taps.journeys == 1)
        #expect(taps.events.isEmpty)

        let banner = try #require(view.eventBanner)
        #expect(banner.event.title == "Spring Reading Sprint")
        banner.open()
        #expect(taps.events == ["spring-sprint"])
        #expect(taps.journeys == 1)
    }

    @Test("No Coming Soon badge and no optional-chained banner handler ships")
    func noComingSoon() throws {
        let source = try Self.viewSource("DiscoverView.swift")
        #expect(!source.contains("Coming Soon"))
        #expect(!source.contains("onShowJourneys?()"))
        #expect(!source.contains("onShowEvents?()"))
    }

    // MARK: - Home's way in

    static func home(isGuest: Bool, interests: [String] = [], banners: DiscoverBanners? = nil) -> HomeView {
        let prefix = "test.home-discover.\(UUID().uuidString)."
        let preferences = AppPreferences(keyPrefix: prefix)
        preferences.interestIds = interests
        return HomeView(
            repository: FakeLibraryRepository(catalog: Fixtures.books),
            bookDetailRepository: PreviewData.bookDetailInProgress,
            preferences: preferences,
            store: KeyValueStore(keyPrefix: prefix),
            isGuest: isGuest,
            discoverBanners: banners
        )
    }

    @Test("Home's Discover is Home's own: same saved-books owner, stored interests, guest flag")
    func homeBuildsDiscoverFromItsOwnDependencies() {
        let reader = Self.home(isGuest: false, interests: ["productivity"])
        let discover = reader.discoverDestination()
        #expect(discover.testModel.savedBooksStore === reader.testModel.savedBooksStore)
        #expect(discover.testModel.userInterests == ["productivity"])

        let guest = Self.home(isGuest: true, banners: Self.banners(Taps(), event: Self.event))
        #expect(guest.discoverBanners == nil, "a guest's Home hands Discover no banners")
        let guestDiscover = guest.discoverDestination()
        #expect(guestDiscover.journeysBannerAction == nil)
        #expect(guestDiscover.eventBanner == nil)
    }

    @Test("A reader's Home forwards the session's banners to Discover")
    func readerHomeForwardsBanners() {
        let taps = Taps()
        let home = Self.home(isGuest: false, banners: Self.banners(taps, event: nil))
        let discover = home.discoverDestination()
        discover.journeysBannerAction?()
        #expect(taps.journeys == 1)
    }

    @Test("Home pushes .discover from one toolbar control and resolves it to Discover; no other stack pushes it")
    func onlyHomePushesDiscover() throws {
        let home = try Self.viewSource("HomeView.swift")
        #expect(home.contains(".toolbar { discoverToolbarItem }"), "Home draws no Discover control")
        #expect(home.components(separatedBy: "router.push(LibraryRoute.discover)").count - 1 == 1)
        let branch = try #require(home.components(separatedBy: "case .discover:").dropFirst().first)
        #expect(branch.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("discoverDestination()"))

        for file in ["LibraryView.swift", "LibraryView+Routes.swift", "CategoryDetailView.swift", "DiscoverView.swift"] {
            let source = try Self.viewSource(file)
            #expect(!source.contains("push(LibraryRoute.discover)"), "\(file) pushes Discover")
            #expect(!source.contains("push(.discover)"), "\(file) pushes Discover")
            if let branch = source.components(separatedBy: "case .discover:").dropFirst().first {
                let resolved = branch.components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty && !$0.hasPrefix("//") }
                #expect(resolved == "DiscoverRouteNotOfferedHere()", "\(file) resolves .discover to \(resolved ?? "nothing")")
            }
        }
    }

    static func viewSource(_ file: String) throws -> String {
        let views = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LibraryFeatureTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // LibraryFeature package
            .appendingPathComponent("Sources/LibraryFeature/Views")
        return try String(contentsOf: views.appendingPathComponent(file), encoding: .utf8)
    }
}
