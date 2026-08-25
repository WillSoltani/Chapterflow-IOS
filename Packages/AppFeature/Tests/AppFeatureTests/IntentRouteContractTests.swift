import AuthKit
import CoreKit
import Foundation
import LibraryFeature
import Persistence
import Testing
@testable import AppFeature

// MARK: - WP-INTENTS-01 — the Siri surface, end to end
//
// Six intents shipped with zero plan coverage. The two defects this file was
// written against, both asserted on the ACTUAL `perform()` behaviour:
//
//   RED 1 — dead end. `StartDailyReadingIntent`/`StartAudioNarrationIntent`
//   published `DeepLink.library`, and `.library` was the one external
//   destination `AppRouter` never turned into an `AppNavigationRequest`: it fell
//   into the untyped tab-fallback arm. Invoked on a signed-out device, "open my
//   library" flipped the app into guest mode and selected a tab —
//   `pendingNavigationRequest` was nil and `showAuthGate` was false, so nothing
//   was preserved and nothing replayed after sign-in. The phrase named a shelf
//   the app then never opened.
//
//   RED 2 — a control that did not do what it appeared to. Because the fallback
//   only set `selectedTab`, invoking the same shortcut while the Library stack
//   held a book detail left the reader ON that detail. `libraryRouter.depth`
//   stayed 1. "Open my library" opened whatever was already there.
//
// Both are fixed by routing intents through the same typed machinery every other
// entry point uses: `IntentRoute` → `AppRouter.navigationRequest(from:)` →
// `AppNavigationRequest` → the one `route(_:)` body that owns gating, pending
// preservation and exactly-once replay. The mapping is total, so "resolves to a
// dead end" is no longer expressible.

// MARK: - Per-intent typed resolution

@Suite("WP-INTENTS-01 — intents resolve through typed routes", .serialized)
@MainActor
struct IntentTypedRouteTests {

    // The real `perform()` of every intent writes `IntentActionStore.shared`, so
    // the assertion that each one publishes its exact route lives in the ONE
    // serialized suite that owns that singleton (`IntentActionStoreRoutingTests`)
    // rather than racing it from here. Everything below drives the router
    // directly and needs no shared state.

    @Test("no intent route resolves to nothing")
    func everyIntentRouteHasATypedDestination() {
        let expected: [IntentRoute: AppNavigationRequest] = [
            .personalLibrary: .library(scope: .personal),
            .reviews: .review,
        ]
        #expect(expected.count == IntentRoute.allCases.count)
        for route in IntentRoute.allCases {
            #expect(AppRouter.navigationRequest(from: route) == expected[route])
        }
    }

    // MARK: Signed in — the exact screen

    @Test("signed-in library intent opens the library at its root")
    func signedInLibraryIntentOpensLibraryRoot() async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "intent-user-a")

        // RED 2: a detail the last session left behind must not be what the
        // reader is shown when they ask for their library.
        model.handle(deepLink: .book(id: "b-stale"))
        #expect(model.libraryRouter.depth == 1)

        model.handle(intentRoute: .personalLibrary)

        #expect(model.selectedTab == .library)
        #expect(model.libraryRouter.isAtRoot)
        #expect(!model.showAuthGate)
        #expect(model.pendingNavigationRequest == nil)
    }

    @Test("signed-in review intent opens the reviews tab")
    func signedInReviewIntentOpensReviews() async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "intent-user-b")

        model.handle(intentRoute: .reviews)

        #expect(model.selectedTab == .reviews)
        #expect(!model.showAuthGate)
        #expect(model.pendingNavigationRequest == nil)
    }

    @Test("repeating a shortcut leaves exactly one library, not a pile")
    func repeatedInvocationIsIdempotent() async throws {
        let (model, session) = makeSignedOutRouteModel()
        try await activate(model: model, session: session, subject: "intent-user-c")

        model.handle(intentRoute: .personalLibrary)
        model.handle(intentRoute: .personalLibrary)

        #expect(model.libraryRouter.isAtRoot)
        #expect(model.selectedTab == .library)
    }

    // MARK: Signed out — fail closed, route preserved

    @Test(
        "an unauthenticated intent preserves its exact route behind sign-in",
        arguments: [
            (IntentRoute.personalLibrary, AppNavigationRequest.library(scope: .personal)),
            (IntentRoute.reviews, AppNavigationRequest.review),
        ]
    )
    func unauthenticatedIntentFailsClosed(
        route: IntentRoute,
        request: AppNavigationRequest
    ) async throws {
        let (model, session) = makeSignedOutRouteModel()

        model.handle(intentRoute: route)

        // RED 1: the route the phrase named is preserved, and sign-in is what
        // the reader is shown — not a tab that quietly stands in for it.
        #expect(model.pendingNavigationRequest == request)
        #expect(model.showAuthGate)
        #expect(model.selectedTab == .home)

        // …and it replays exactly once when the account's scope opens.
        try await activate(model: model, session: session, subject: "late-user")
        model.replayPendingNavigationRequest()
        #expect(model.pendingNavigationRequest == nil)
        #expect(!model.showAuthGate)
        #expect(!model.isGuestMode)

        let landed = model.selectedTab
        model.replayPendingNavigationRequest()
        #expect(model.selectedTab == landed)
    }

    @Test("a signed-out intent shows no private surface while it waits")
    func unauthenticatedIntentShowsNoPrivateSurface() async throws {
        let (model, _) = makeSignedOutRouteModel()

        model.handle(intentRoute: .reviews)

        #expect(!model.hasActiveMatchingSessionScope)
        #expect(model.selectedTab != .reviews)
        #expect(model.selectedTab != .profile)
        #expect(model.pendingHandoffFlow == nil)
        #expect(model.presentedModalIsAbsentForIntentGate)
    }

    @Test("an intent route bound to account A cannot replay under account B")
    func intentRouteCannotCrossAccounts() async throws {
        let (model, session) = makeSignedOutRouteModel()
        model.handle(intentRoute: .reviews)
        try await activate(model: model, session: session, subject: "account-a")
        #expect(model.pendingNavigationRequest != nil)

        try session.establishHermeticSession(
            identity: try #require(SessionIdentity(
                subject: "account-b",
                username: "Route Tester",
                email: nil,
                source: .hermeticUITest
            )),
            tokens: StoredTokens(
                idToken: "id-account-b",
                accessToken: "access-account-b",
                refreshToken: "refresh-account-b",
                expiresAt: Date().addingTimeInterval(3_600)
            )
        )
        await model.reconcileCurrentSession()
        model.replayPendingNavigationRequest()

        #expect(model.pendingNavigationRequest == nil)
    }

    // MARK: The public catalogue keeps its own classification

    @Test("an untargeted library link still opens the public catalogue")
    func libraryDeepLinkStaysPublic() {
        let (model, _) = makeSignedOutRouteModel()

        model.handle(deepLink: .library)

        #expect(model.selectedTab == .library)
        #expect(model.isGuestMode)
        #expect(!model.showAuthGate)
        #expect(model.pendingNavigationRequest == nil)
    }
}

private extension AppModel {
    /// No modal may be raised by an intent that could not act.
    var presentedModalIsAbsentForIntentGate: Bool {
        !showNotificationInbox && !showPaywall && !showSubscriptionManagement
    }
}

// MARK: - Metadata audit

@Suite("WP-INTENTS-01 — intent metadata audit")
struct IntentMetadataAuditTests {

    /// The committed roster. Every App Intent this package declares must appear
    /// here, and ``everyDeclaredIntentIsAudited`` reads the sources to make sure
    /// a new one cannot be added without being audited.
    private static let audited: Set<String> = [
        "StartDailyReadingIntent",
        "StartAudioNarrationIntent",
        "StartReviewIntent",
        "LogDailyReadingIntent",
        "ReadingFocusFilter",
    ]

    /// Intents whose whole purpose is to open a screen, and which therefore have
    /// to be reachable by voice — i.e. donated with phrases.
    private static let donated: Set<String> = [
        "StartDailyReadingIntent",
        "StartAudioNarrationIntent",
        "StartReviewIntent",
    ]

    @Test("every intent declared in the package is on the audited roster")
    func everyDeclaredIntentIsAudited() throws {
        let declared = try IntentSources.declaredIntentTypeNames()
        #expect(!declared.isEmpty)
        #expect(
            declared == Self.audited,
            """
            An App Intent was added or removed without updating this audit. A new \
            intent must be given a title, a phrase set and a parameter summary — \
            a half-declared intent is a Siri surface that reads as broken.
            """
        )
    }

    @Test("every intent has a non-empty title and description")
    func everyIntentHasTitleAndDescription() {
        let titles = [
            String(localized: StartDailyReadingIntent.title),
            String(localized: StartAudioNarrationIntent.title),
            String(localized: StartReviewIntent.title),
            String(localized: LogDailyReadingIntent.title),
            String(localized: ReadingFocusFilter.title),
        ]
        #expect(titles.count == Self.audited.count)
        for title in titles {
            #expect(!title.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    @Test("every donated intent carries phrases, a short title and an icon")
    func everyDonatedIntentHasAPhraseSet() throws {
        let declarations = try IntentSources.shortcutDeclarations()
        #expect(Set(declarations.keys) == Self.donated)
        for (name, body) in declarations {
            let phrases = body.components(separatedBy: "\\(.applicationName)").count - 1
            #expect(phrases >= 2, "\(name) needs at least two spoken phrasings")
            #expect(body.contains("shortTitle:"), "\(name) has no short title")
            #expect(body.contains("systemImageName:"), "\(name) has no icon")
        }
        #expect(ChapterFlowShortcuts.appShortcuts.count == Self.donated.count)
    }

    @Test("an intent with parameters declares a parameter summary")
    func parameterisedIntentsDeclareASummary() throws {
        var checked = 0
        for (name, source) in try IntentSources.intentSources() {
            guard IntentSources.code(of: source).contains("@Parameter") else { continue }
            checked += 1
            #expect(
                IntentSources.code(of: source).contains("static var parameterSummary"),
                "\(name) shows parameters in the Shortcuts editor with nothing to label them"
            )
        }
        // LogDailyReadingIntent + ReadingFocusFilter are the parameterised two;
        // a third arriving without a summary fails the loop above.
        #expect(checked == 2)
    }
}

// MARK: - What an intent hands back to the system

@Suite("WP-INTENTS-01 — intent responses and device-level state")
struct IntentSurfaceGuardTests {

    /// Siri may be speaking to a locked room, and a snippet is drawn on the lock
    /// screen. Every response this package returns therefore has to be a fixed
    /// sentence: no interpolation (which is how a title or a count gets in) and
    /// no view.
    @Test("no intent response interpolates content or renders a snippet")
    func responsesCarryNoContent() throws {
        for (name, source) in try IntentSources.intentSources() {
            let code = IntentSources.code(of: source)
            for line in code.components(separatedBy: .newlines) where line.contains("dialog:") {
                #expect(
                    !line.contains("\\("),
                    "\(name) interpolates into a spoken response: \(line)"
                )
            }
            #expect(!code.contains("snippetView"), "\(name) returns a snippet view")
            #expect(!code.contains("view:"), "\(name) returns a snippet view")
        }
    }

    /// Acceptance 1's other half, structurally: an intent cannot read the
    /// ownerless shared snapshot, so there is no private value for a response or
    /// a route to be built out of.
    @Test("no intent reads account or shared snapshot state")
    func intentsReadNoAccountState() throws {
        for (name, source) in try IntentSources.intentSources() {
            let code = IntentSources.code(of: source)
            #expect(!code.contains("SharedStateKeys"), "\(name) reads the shared snapshot")
            #expect(!code.contains("IntentKeys"), "\(name) touches ownerless intent state")
        }
    }

    /// Acceptance 4. WP-ACCOUNT-02 classified the Focus key as a device-level
    /// exclusion an account purge deliberately leaves behind. That stays true
    /// only while this intent writes that key and nothing else.
    @Test("the Focus filter writes exactly one device-level key")
    func focusFilterWritesOnlyTheDeviceKey() throws {
        let sources = try IntentSources.intentSources()
        let focus = try #require(sources["ReadingFocusFilter"])
        let code = IntentSources.code(of: focus)
        let writes = code
            .components(separatedBy: .newlines)
            .filter { $0.contains("forKey:") }
        #expect(writes.count == 1)
        #expect(writes.allSatisfy { $0.contains("FocusFilterKeys.isReadingFocusActive") })
        #expect(!AccountErasureExclusion.allCases.isEmpty)
        #expect(AccountErasureExclusion.allCases.contains(.deviceLevelSettings))

        // Nothing else in the package may reach for the App Group from an intent.
        for (name, source) in sources where name != "ReadingFocusFilter" {
            #expect(
                !IntentSources.code(of: source).contains("AppGroup.identifier"),
                "\(name) writes App Group state an account purge does not know about"
            )
        }
    }
}

// MARK: - Source access

/// Reads the package's own sources. Same idiom as `AppGroupErasureContractTests`
/// and `CaptureEntryPointTests`: the claims above are claims about the code, so
/// a new file that breaks them has to fail here rather than pass unnoticed.
private enum IntentSources {

    static func sourcesRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AppFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // AppFeature (package)
            .appending(path: "Sources/AppFeature")
    }

    /// Every `.swift` file under the package's product sources.
    static func allSourceFiles() throws -> [URL] {
        let root = sourcesRoot()
        guard let walker = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: nil
        ) else {
            throw IntentSourceError.unreadable(root.path)
        }
        return walker
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
    }

    /// Type name → file text, for every type declaring an App Intent conformance.
    static func intentSources() throws -> [String: String] {
        var result: [String: String] = [:]
        for file in try allSourceFiles() {
            let text = try String(contentsOf: file, encoding: .utf8)
            for name in intentTypeNames(in: text) { result[name] = text }
        }
        return result
    }

    static func declaredIntentTypeNames() throws -> Set<String> {
        Set(try intentSources().keys)
    }

    /// The `AppShortcut` blocks in the provider, keyed by the intent they donate.
    static func shortcutDeclarations() throws -> [String: String] {
        let file = sourcesRoot().appending(path: "Intents/ChapterFlowShortcutsProvider.swift")
        let text = try String(contentsOf: file, encoding: .utf8)
        var result: [String: String] = [:]
        for block in text.components(separatedBy: "AppShortcut(").dropFirst() {
            guard let range = block.range(of: "intent: ") else { continue }
            let after = block[range.upperBound...]
            guard let open = after.firstIndex(of: "(") else { continue }
            result[String(after[after.startIndex..<open])] = String(block)
        }
        return result
    }

    /// Source with comment lines removed, so prose naming a forbidden symbol is
    /// never mistaken for code that uses it.
    static func code(of source: String) -> String {
        source
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") && !$0.hasPrefix("///") && !$0.hasPrefix("*") }
            .joined(separator: "\n")
    }

    private static func intentTypeNames(in text: String) -> [String] {
        let conformances = ["AppIntent", "SetFocusFilterIntent"]
        var names: [String] = []
        for line in code(of: text).components(separatedBy: .newlines) {
            guard line.contains("struct ") else { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let inherited = line[colon...]
                .dropFirst()
                .replacingOccurrences(of: "{", with: "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard inherited.contains(where: { conformances.contains($0) }) else { continue }
            let head = line[line.startIndex..<colon]
            guard let structRange = head.range(of: "struct ") else { continue }
            names.append(
                String(head[structRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            )
        }
        return names
    }

    enum IntentSourceError: Error {
        case unreadable(String)
    }
}
