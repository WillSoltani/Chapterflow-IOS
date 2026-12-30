import Foundation
import Testing
@testable import LibraryFeature
import Models
import CoreKit
import Fixtures

/// CL-169 — the paywall a book raises names the book.
///
/// Book Detail reads the shell's ``BookPaywallAction`` from the environment and
/// hands it to its model, whatever stack pushed it (Home, Library, Search, a
/// category, Discover, a deep link): every one of them builds the same
/// `BookDetailView`. Red-team K: revert either `AppRootView` gate closure to
/// `.lockedFeature(featureName: "Book")` and the source scan goes red.
@MainActor
@Suite("Book paywall context (CL-169)")
struct BookPaywallContextTests {

    /// Records the titles the paywall route was raised with.
    @MainActor final class Recorder {
        var titles: [String] = []
    }

    static func lockedEntitlement() -> EntitlementResponse {
        EntitlementResponse(
            entitlement: Entitlement(
                plan: .free, proStatus: nil, proSource: nil,
                freeBookSlots: 0, unlockedBookIds: [],
                unlockedBooksCount: 0, remainingFreeStarts: 0,
                currentPeriodEnd: nil, cancelAtPeriodEnd: nil,
                licenseKey: nil, licenseExpiresAt: nil
            ),
            paywall: nil
        )
    }

    static var notStarted: BookStateGetResponse {
        BookStateGetResponse(
            stateStatus: .notStarted,
            state: Fixtures.bookState.state,
            applicationStates: Fixtures.bookState.applicationStates
        )
    }

    static func lockedModel(manifest: BookManifest = Fixtures.bookManifest) async -> BookDetailModel {
        let repo = FakeBookDetailRepository(
            manifest: manifest,
            state: notStarted,
            entitlement: lockedEntitlement()
        )
        let model = BookDetailModel(bookId: manifest.bookId, repository: repo)
        await model.fetch()
        return model
    }

    /// The server keeps the plan PRO while a failed renewal is retried, and
    /// `start-book` accepts it, so the book opens and is not sold.
    @Test("A past-due Pro starts a new book and is not sold one")
    func pastDueProStarts() async {
        let repo = FakeBookDetailRepository(
            manifest: Fixtures.bookManifest,
            state: Self.notStarted,
            entitlement: EntitlementResponse(
                entitlement: Entitlement(
                    plan: .pro, proStatus: "past_due", proSource: "stripe",
                    freeBookSlots: 0, unlockedBookIds: [],
                    unlockedBooksCount: 0, remainingFreeStarts: 0,
                    currentPeriodEnd: nil, cancelAtPeriodEnd: nil,
                    licenseKey: nil, licenseExpiresAt: nil
                ),
                paywall: nil
            )
        )
        let model = BookDetailModel(bookId: Fixtures.bookManifest.bookId, repository: repo)
        await model.fetch()

        #expect(model.primaryAction == .startReading)
    }

    @Test("A locked book's primary action raises the paywall named for its manifest title")
    func titledGate() async {
        let model = await Self.lockedModel()
        #expect(model.primaryAction == .showPaywall)
        let recorder = Recorder()
        var untitledGates = 0
        model.bookPaywall = BookPaywallAction { recorder.titles.append($0) }
        model.onShowPaywall = { untitledGates += 1 }

        await model.performPrimaryAction()

        #expect(recorder.titles == [Fixtures.bookManifest.title])
        #expect(untitledGates == 0, "the title-less gate must not fire beside the titled one")
        #expect(!model.isPrimaryActionRouteUnavailable)
    }

    @Test("A book whose title is not loaded never raises a title-less gate")
    func noTitleNoGate() async throws {
        let untitled = try Self.manifest(retitled: "")
        let model = await Self.lockedModel(manifest: untitled)
        #expect(model.primaryAction == .showPaywall)
        let recorder = Recorder()
        var untitledGates = 0
        model.bookPaywall = BookPaywallAction { recorder.titles.append($0) }
        model.onShowPaywall = { untitledGates += 1 }

        await model.performPrimaryAction()

        #expect(recorder.titles.isEmpty)
        #expect(untitledGates == 0)
        #expect(model.isPrimaryActionRouteUnavailable, "the screen says the gate has no route instead")
    }

    /// The fixture manifest with its title replaced, decoded the way the app
    /// decodes the wire.
    static func manifest(retitled title: String) throws -> BookManifest {
        let data = try JSONEncoder().encode(Fixtures.bookManifest)
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["title"] = title
        let edited = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder.chapterFlow.decode(BookManifest.self, from: edited)
    }

    // MARK: - One environment route, set once, read by every Book Detail

    static var packagesRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LibraryFeatureTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // LibraryFeature
            .deletingLastPathComponent() // Packages
    }

    /// Every Swift source under `Packages/*/Sources`, keyed by path relative to
    /// `Packages/`.
    static func productionSources() throws -> [String: String] {
        let manager = FileManager.default
        var sources: [String: String] = [:]
        for package in try manager.contentsOfDirectory(atPath: packagesRoot.path) {
            let root = packagesRoot.appendingPathComponent(package).appendingPathComponent("Sources")
            guard let walker = manager.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let url as URL in walker where url.pathExtension == "swift" {
                let key = package + "/" + url.path.replacingOccurrences(of: root.path + "/", with: "")
                sources[key] = try String(contentsOf: url, encoding: .utf8)
            }
        }
        return sources
    }

    @Test("No production source constructs lockedFeature(featureName: \"Book\"); the shell maps the title to .bookDetail")
    func sourceScan() throws {
        let sources = try Self.productionSources()
        #expect(sources.count > 300, "the scan read \(sources.count) files under Packages/*/Sources: a scan that read nothing proves nothing")

        let untitledBookGates = sources.filter { $0.value.contains(#"lockedFeature(featureName: "Book")"#) }.keys.sorted()
        #expect(untitledBookGates.isEmpty, "a book gate still raises the title-less paywall: \(untitledBookGates)")

        let installs = sources.flatMap { file, text in
            Array(repeating: file, count: text.components(separatedBy: ".environment(\\.bookPaywall").count - 1)
        }
        #expect(installs == ["AppFeature/AppFeature/AppRootView.swift"], "the route must be set exactly once, by the shell: \(installs)")
        let root = try #require(sources["AppFeature/AppFeature/AppRootView.swift"])
        #expect(root.contains(".bookDetail(bookTitle:"), "the shell must present the book-titled context")
    }

    @Test("Book Detail hands the environment route to its model; Home and Library push that Book Detail")
    func bookDetailReadsTheRoute() throws {
        let sources = try Self.productionSources()
        let detail = try #require(sources["LibraryFeature/LibraryFeature/Views/BookDetailView.swift"])
        #expect(detail.contains("@Environment(\\.bookPaywall) private var bookPaywall"))
        #expect(detail.contains("model.bookPaywall = bookPaywall"))
        for host in ["HomeView.swift", "LibraryView+Routes.swift", "CategoryDetailView.swift"] {
            let source = try #require(sources["LibraryFeature/LibraryFeature/Views/\(host)"], "\(host) not found")
            #expect(source.contains("BookDetailView("), "\(host) no longer pushes Book Detail")
        }
    }
}
