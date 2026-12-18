import AIFeature
import CoreKit
import Foundation
import Models
import Networking
import Persistence
import ReaderFeature
import SocialFeature
import SwiftUI
import Testing
@testable import AppFeature
@testable import LibraryFeature

// CR2-…-10 / OD-19 — `config/ios` `featureFlags` was decoded and never read, so
// no surface could be switched off remotely. These tests pin the switches at
// every composition seam: the pure decisions in `RemoteKillSwitches`, Book
// Detail's Ask predicate, the reader flow's one Ask predicate, the session
// graph's one Listen predicate, and the Profile composition (partners row,
// partner link, pair-accept link, shop route). Where the seam is a SwiftUI
// composition no host test renders, a source pin reads the composing line.

@MainActor
@Suite("Remote kill switches (OD-19)", .serialized)
struct RemoteKillSwitchesTests {

    // MARK: Inputs

    /// Every Profile route Profile can list, in the shell's order.
    private static let allProfileRoutes: [ProfileRoute] = [
        .streak, .dailyGoal, .badges, .tier, .insightPoints, .journeys, .seasonalEvent, .commitments,
    ]

    private static func killing(_ flag: FeatureFlags.Flag) -> FeatureFlags {
        RemoteKillSwitches.flags(from: IOSAppConfig(featureFlags: [flag.rawValue: false]))
    }

    /// The decision at every seam, so one switch's effect on all four surfaces
    /// can be compared with the base behaviour in one value.
    private struct Entries: Equatable {
        var bookDetailAsk: Bool
        var readerAsk: Bool
        var readerPassageAsk: Bool
        var listen: Bool
        var chapterEndListen: Bool
        var partnersLink: Bool
        var pairAcceptCode: String
        var pairLinkUnavailable: Bool
        var profileRoutes: [ProfileRoute]
    }

    private static func entries(_ flags: FeatureFlags) -> Entries {
        let flow = makeFlow(flags: flags)
        let audio = audioModel(isPro: true, flags: flags)
        let reader = flow.reader
        ReadingFlowView.wireNarration(readerModel: reader, audio: audio, onNeedsPro: {})
        return Entries(
            bookDetailAsk: BookDetailView.offersAsk(hasRepository: true, flags: flags),
            readerAsk: flow.offersAsk && reader.onAsk != nil,
            readerPassageAsk: reader.onAskAboutSelection != nil,
            listen: audio.offersListen,
            chapterEndListen: reader.onListen != nil,
            partnersLink: RemoteKillSwitches.opensPartners(flags: flags),
            pairAcceptCode: RemoteKillSwitches.pairAcceptCode(pending: "INVITE1", flags: flags),
            pairLinkUnavailable: RemoteKillSwitches.pairLinkIsUnavailable(pending: "INVITE1", flags: flags),
            profileRoutes: RemoteKillSwitches.profileRoutes(allProfileRoutes, flags: flags)
        )
    }

    /// What every seam decides at the base, for an entitled reader with an Ask destination.
    private static let baseEntries = Entries(
        bookDetailAsk: true,
        readerAsk: true,
        readerPassageAsk: true,
        listen: true,
        chapterEndListen: true,
        partnersLink: true,
        pairAcceptCode: "INVITE1",
        pairLinkUnavailable: false,
        profileRoutes: allProfileRoutes
    )

    /// A reader flow with an Ask destination, wired the production way.
    private static func makeFlow(flags: FeatureFlags) -> ReadingFlowModel {
        let suite = "RemoteKillSwitchesTests.\(UUID().uuidString)"
        let repo = FakeReaderRepository()
        repo.chapterResponsesByNumber[1] = .success(FakeReaderRepository.makeChapterResponse(
            number: 1, chapterId: "ch-1", title: "Chapter 1", unlockedThrough: 1
        ))
        let factory = ReadingFlowReaderFactory(
            bookId: "atomic-habits",
            variantFamily: .emh,
            readerRepository: repo,
            annotationRepository: nil,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "p."),
            store: KeyValueStore(defaults: UserDefaults(suiteName: suite + ".kv")!),
            workPermit: SessionWorkPermit(),
            reachability: ReachabilityService(),
            analytics: NoopAnalyticsClient(),
            connectivityCheck: { true }
        )
        let ai = FakeAIRepository(accountID: "u-switch", consentNamespace: "switch-\(UUID().uuidString)")
        return ReadingFlowModel(
            chapter: 1,
            factory: factory,
            chapterApplyAvailable: false,
            destinations: ReadingFlowDestinations(aiRepository: ai, featureFlags: { flags }),
            onDismiss: {},
            onQuizPassed: {}
        )
    }

    /// The player with the predicate exactly as `SessionScope` composes it.
    private static func audioModel(isPro: Bool, flags: FeatureFlags) -> AudioPlayerModel {
        let suite = "RemoteKillSwitchesTests.audio.\(UUID().uuidString)"
        return AudioPlayerModel(
            player: AudioPlayer(repository: FakeAudioRepository()),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)!, keyPrefix: "a."),
            offersListen: { RemoteKillSwitches.offersListen(isPro: isPro, flags: flags) }
        )
    }

    private static var appFeatureSources: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/AppFeature")
    }

    private static func source(_ relative: String, in base: URL = appFeatureSources) throws -> String {
        try String(contentsOf: base.appending(path: relative), encoding: .utf8)
    }

    // MARK: - No config, absent keys

    @Test("no config ever held means every surface is enabled")
    func noConfigMeansEnabled() {
        let none = RemoteKillSwitches.flags(from: nil)
        #expect(none == FeatureFlags())
        for flag in FeatureFlags.Flag.allCases {
            #expect(none.isEnabled(flag), "\(flag.rawValue) is off with no config")
        }
        // An unbound reader (no config service yet) is the same state.
        #expect(RemoteKillSwitches().flags == FeatureFlags())
        #expect(Self.entries(none) == Self.baseEntries)
        // The view default outside the ready root (previews, test hosts) too.
        #expect(EnvironmentValues().featureFlags == FeatureFlags())
    }

    @Test("an absent or true key keeps the surface exactly as at the base")
    func anAbsentFlagKeepsTheSurface() {
        let configs: [IOSAppConfig] = [
            IOSAppConfig(),
            IOSAppConfig(featureFlags: ["some_other_switch": false, "referrals": false]),
            IOSAppConfig(featureFlags: Dictionary(uniqueKeysWithValues: FeatureFlags.Flag.allCases.map { ($0.rawValue, true) })),
        ]
        for config in configs {
            #expect(Self.entries(RemoteKillSwitches.flags(from: config)) == Self.baseEntries, "\(config.featureFlags)")
        }
        // Each gate still decides on the base inputs: no destination, no Ask;
        // no confirmed Pro, no Listen.
        let on = FeatureFlags()
        #expect(BookDetailView.offersAsk(hasRepository: false, flags: on) == false)
        #expect(RemoteKillSwitches.offersAsk(hasDestination: false, flags: on) == false)
        #expect(RemoteKillSwitches.offersListen(isPro: false, flags: on) == false)
        #expect(RemoteKillSwitches.pairLinkIsUnavailable(pending: "", flags: on) == false)
    }

    // MARK: - A false key removes that surface's entry points, and only those

    @Test("a false key removes every entry point of that surface and no other", arguments: FeatureFlags.Flag.allCases)
    func aFalseFlagRemovesEveryEntryPoint(_ flag: FeatureFlags.Flag) {
        var expected = Self.baseEntries
        switch flag {
        case .aiTutor:
            // Book Detail's toolbar Ask, the chapter-end Ask and the passage Ask.
            expected.bookDetailAsk = false
            expected.readerAsk = false
            expected.readerPassageAsk = false
        case .audioNarration:
            // The single Listen predicate: the reader toolbar's Listen reads it,
            // and the chapter-end Listen is wired from it.
            expected.listen = false
            expected.chapterEndListen = false
        case .social:
            // The partner link opens "not available right now"; the accept sheet
            // never sees the code, and the link raises the unavailable alert.
            expected.partnersLink = false
            expected.pairAcceptCode = ""
            expected.pairLinkUnavailable = true
        case .shop:
            expected.profileRoutes = Self.allProfileRoutes.filter { $0 != .insightPoints }
        }
        #expect(Self.entries(Self.killing(flag)) == expected)
    }

    // MARK: - The source the switches read

    @Test("the switches read the config service's config, fresh or cached")
    func theSwitchesReadTheHeldConfig() async throws {
        let store = KeyValueStore(defaults: UserDefaults(suiteName: "RemoteKillSwitchesTests.config.\(UUID().uuidString)"))
        let client = MockAPIClient()
        try await client.setStub(IOSAppConfig(featureFlags: ["ai_tutor": false]), for: "/book/config/ios")
        let service = AppConfigService(apiClient: client, currentVersion: "1.0.0", store: store)
        let reader = RemoteKillSwitches()
        #expect(reader.flags.isEnabled(.aiTutor), "an unbound reader is not 'no config'")
        reader.bind(service)
        #expect(reader.flags.isEnabled(.aiTutor), "nothing fetched yet must mean enabled")

        await service.refresh()
        #expect(reader.flags.isEnabled(.aiTutor) == false, "the served false did not reach the switch")
        #expect(reader.flags.isEnabled(.social))

        // A later launch that cannot reach the server keeps the cached switch.
        let offline = MockAPIClient()
        await offline.setStub(.failure(.offline), for: "/book/config/ios")
        let relaunched = AppConfigService(apiClient: offline, currentVersion: "1.0.0", store: store)
        await relaunched.refresh()
        let cachedReader = RemoteKillSwitches(configService: relaunched)
        #expect(cachedReader.flags.isEnabled(.aiTutor) == false, "the cached config's switch was lost offline")
    }

    // MARK: - Composition seams (source pins where no host test renders)

    @Test("the ready root, the session graph and Profile compose the switches")
    func compositionSitesReadTheSwitches() throws {
        let ready = try Self.source("ConfiguredAppRootView.swift")
        let readyLine = try #require(
            ready.components(separatedBy: "\n").first { $0.contains("AppRootView(model: model)") },
            "no ready-root line"
        )
        #expect(readyLine.contains(".remoteKillSwitches(model.appConfigService)"), "the ready root injects no switches")

        let scope = try Self.source("SessionScope.swift")
        #expect(scope.contains(
            "offersListen: { [weak entitlementService] in RemoteKillSwitches.offersListen(isPro: entitlementService?.isPro ?? false, flags: RemoteKillSwitches.current) }"
        ), "the session graph's Listen predicate ignores the narration switch")

        let tabs = try Self.source("AppRootView+TabContent.swift")
        #expect(tabs.contains("routes: RemoteKillSwitches.profileRoutes("), "Profile lists the shop route regardless of its switch")
        #expect(tabs.contains("guard RemoteKillSwitches.opensPartners(flags: flags) else {\n                return AnyView(RemoteSurfaceUnavailableView())"),
                "a partner link ignores the social switch")
        #expect(tabs.contains("RemoteKillSwitches.pairAcceptCode(pending: model.pendingPairAcceptCode, flags: flags)"),
                "the accept sheet sees a pair code while partners are off")
        #expect(tabs.contains("RemoteKillSwitches.pairLinkIsUnavailable(pending: model.pendingPairAcceptCode, flags: flags)"),
                "a pair link on a switched-off surface lands on nothing")

        let social = Self.appFeatureSources
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "SocialFeature/Sources/SocialFeature")
        let profile = try Self.source("Views/ProfileView.swift", in: social)
        #expect(profile.contains("if featureFlags.isEnabled(.social) {\n                    readingPartnersRow\n                }"),
                "Profile draws Reading Partners regardless of the social switch")
        #expect(profile.components(separatedBy: "readingPartnersRow").count == 3, "a second partners entry entered Profile")
    }

    /// Book Detail's toolbar Ask is a SwiftUI toolbar no host test renders, so
    /// the pure `offersAsk` predicate alone proves nothing about the button:
    /// this pins that the one toolbar entry draws only through it, with the
    /// flags read from the environment the ready root injects.
    @Test("Book Detail's Ask toolbar button draws only through the ai_tutor predicate")
    func bookDetailAskButtonReadsTheSwitch() throws {
        let library = Self.appFeatureSources
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "LibraryFeature/Sources/LibraryFeature")
        let detail = try Self.source("Views/BookDetailView.swift", in: library)
        #expect(detail.contains("@Environment(\\.featureFlags) private var featureFlags"),
                "Book Detail does not read the served switches")

        let start = try #require(detail.range(of: "private var askToolbarButton: some ToolbarContent {"),
                                 "no Ask toolbar entry in Book Detail")
        let end = try #require(detail.range(of: "private func presentAskSheet(", range: start.upperBound..<detail.endIndex),
                               "no Ask presenter after the toolbar entry")
        let toolbar = detail[start.upperBound..<end.lowerBound]
        let condition = try #require(
            toolbar.components(separatedBy: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("if ") },
            "the Ask toolbar button is drawn unconditionally"
        )
        #expect(condition.trimmingCharacters(in: .whitespaces)
                == "if Self.offersAsk(hasRepository: aiRepository != nil, flags: featureFlags) {",
                "the Ask toolbar button ignores the ai_tutor switch: \(condition)")
        let gate = try #require(toolbar.range(of: condition))
        let item = try #require(toolbar.range(of: "ToolbarItem("), "the Ask toolbar entry draws no item")
        #expect(item.lowerBound > gate.upperBound, "a toolbar item is drawn before the ai_tutor gate")
        // The gated button is the only way Book Detail presents Ask.
        #expect(detail.components(separatedBy: "presentAskSheet(").count == 3,
                "a second, ungated Ask entry entered Book Detail")
    }
}
