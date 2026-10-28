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

    // MARK: Cold launch — the seam is wired
    //
    // The two behavioural cold-launch assertions live in `SiriIntentTests`
    // alongside the other tests that drive a real `perform()`; this file keeps
    // the one that pins the seam being CALLED.

    /// The seam is worth nothing unless it is CALLED on the cold-launch pass.
    /// Entries #6 and #7b are consumed from `startRootServices` precisely because
    /// the initial value never arrives as a change; #7 shipped without the
    /// equivalent, which IS the defect. Asserted on the source because driving
    /// `startRootServices` from here would read the process-wide singleton this
    /// file deliberately does not depend on (see ``IntentStoreScope``).
    @Test("the cold-launch pass consumes the pending intent route")
    func startRootServicesConsumesThePendingIntentRoute() throws {
        let text = try String(
            contentsOf: IntentSources.sourcesRoot().appending(path: "AppModel.swift"),
            encoding: .utf8
        )
        let declaration = try #require(text.range(of: "func startRootServices()"))
        let rest = text[declaration.upperBound...]
        let end = rest.range(of: "\n    }")?.lowerBound ?? rest.endIndex
        let body = String(rest[rest.startIndex..<end])

        // The two that already had it, so a body that stopped matching this
        // shape fails loudly here instead of silently passing the line below.
        #expect(body.contains("consumeQuickAction()"))
        #expect(body.contains("consumeFocusFilter()"))
        #expect(
            body.contains("consumePendingIntentRoute()"),
            "startRootServices does not drain the App Intent route, so a Siri cold launch that lands perform() before the first body pass opens the wrong screen"
        )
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

    /// The committed roster. Every App Intent **declared under
    /// `Packages/AppFeature/Sources/AppFeature`** must appear here, and
    /// ``everyDeclaredIntentIsAudited`` reads those sources to make sure a new
    /// one cannot be added without being audited.
    ///
    /// That root is the whole scope, and the guarantee is no wider. The app also
    /// declares intents this scan never sees — `ChapterflowWidgets`
    /// (`ToggleAudioControlIntent`) and `ChapterFlow/LiveActivities`
    /// (`PauseAudioIntent`, `ResumeAudioIntent`) — which are other targets and
    /// outside this WP's write ceiling. They are unaudited, and saying so here
    /// is the honest version: a test whose message claims the app has no
    /// half-declared intent, while scanning one directory, is a false success.
    private static let audited: Set<String> = [
        "StartDailyReadingIntent",
        "StartAudioNarrationIntent",
        "StartReviewIntent",
    ]

    /// Intents whose whole purpose is to open a screen, and which therefore have
    /// to be reachable by voice — i.e. donated with phrases.
    private static let donated: Set<String> = [
        "StartDailyReadingIntent",
        "StartAudioNarrationIntent",
        "StartReviewIntent",
    ]

    @Test("every intent declared in AppFeature is on the audited roster")
    func everyDeclaredIntentIsAudited() throws {
        let declared = try IntentSources.declaredIntentTypeNames()
        #expect(!declared.isEmpty)
        #expect(
            declared == Self.audited,
            """
            An App Intent was added to or removed from Packages/AppFeature/Sources/AppFeature \
            without updating this audit. A new intent must be given a title, a phrase set and \
            a parameter summary — a half-declared intent is a Siri surface that reads as \
            broken. (Scope: this scan reads that directory only; the widget and Live Activity \
            targets declare intents it does not see.)
            """
        )
    }

    /// The roster is only as good as the scan that builds it, and every guard in
    /// this file is built on the roster — so a declaration the scan misses is
    /// not a failure, it is a silent pass. These are the spellings that used to
    /// be missed: a conformance wrapped onto a continuation line, and the intent
    /// protocols that are not literally `AppIntent`. One of them ships in this
    /// app today (`ToggleAudioControlIntent: SetValueIntent`, `@Parameter`, no
    /// summary), so this is not a hypothetical shape.
    @Test(
        "the roster scan sees every intent spelling, not just the two in use",
        arguments: [
            ("struct Wrapped:\n    AppIntent {\n}", "Wrapped"),
            ("public struct Toggled: SetValueIntent {\n}", "Toggled"),
            ("struct Live: LiveActivityIntent, Sendable {\n}", "Live"),
            ("struct Opener: OpenIntent {\n}", "Opener"),
            ("struct Ctrl:\n    ControlConfigurationIntent {\n}", "Ctrl"),
            ("final class Boxed: AppIntent {\n}", "Boxed"),
        ]
    )
    func rosterScanSeesEveryIntentSpelling(source: String, expected: String) throws {
        #expect(try IntentSources.intentTypeNames(in: source) == [expected])
    }

    /// …and does not invent one. A plain type is not an intent, and prose naming
    /// a conformance in a doc comment is not a declaration.
    @Test(
        "the roster scan claims nothing that is not an intent",
        arguments: [
            "struct Plain: Sendable, Equatable {\n}",
            "/// struct Ghost: AppIntent {\n",
            "struct Query: EntityQuery {\n}",
        ]
    )
    func rosterScanRecognisesNoNonIntent(source: String) throws {
        #expect(try IntentSources.intentTypeNames(in: source).isEmpty)
    }

    @Test("every intent has a non-empty title and description")
    func everyIntentHasTitleAndDescription() {
        let titles = [
            String(localized: StartDailyReadingIntent.title),
            String(localized: StartAudioNarrationIntent.title),
            String(localized: StartReviewIntent.title),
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
        #expect(declarations.count == Self.donated.count)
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
        // No shipped intent takes a parameter since the two that did (the Siri
        // reading-time logger and the Reading Focus filter) were deleted. One
        // arriving without a summary fails the loop; with one, it fails here,
        // so its summary is reviewed rather than slipping in.
        #expect(checked == 0)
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

    /// Acceptance 4, after CL-106: with the Focus filter gone, no intent may
    /// reach the App Group at all (a purge would not know what it wrote).
    @Test("no intent writes App Group state")
    func noIntentWritesTheAppGroup() throws {
        let sources = try IntentSources.intentSources()
        #expect(!sources.isEmpty)
        for (name, source) in sources {
            let code = IntentSources.code(of: source)
            #expect(!code.contains("AppGroup.identifier"), "\(name) reaches the App Group")
            #expect(!code.contains("forKey:"), "\(name) writes a defaults key")
        }
        #expect(AccountErasureExclusion.allCases.contains(.deviceLevelSettings))
    }
}

// MARK: - CL-106 — the Reading Focus claims only what the app performs

@Suite("CL-106 — Reading Focus claims")
struct ReadingFocusClaimTests {

    /// The base filter's copy. The app performs none of it, so none ships, and
    /// no Focus filter ships (one in Settings → Focus that does nothing is a claim).
    static let claims = ["suppresses social features", "suppress social features", "only reading content"]

    /// Scans every `.swift` file under `ChapterFlow`, `ChapterflowWidgets`,
    /// `SharedExtensionKit` and each `Packages/*/Sources`, skipping `.build` and
    /// `Tests`. Comments count for the copy (a doc is a claim too); only code
    /// counts for a `SetFocusFilterIntent`. A root that yields no file fails.
    @Test("no shipped source claims a Focus behaviour or declares a Focus filter")
    func readingFocusClaimsOnlyPerformedBehaviour() throws {
        let root = IntentSources.repositoryRoot()
        let packages = try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "Packages").path)
            .filter { !$0.hasPrefix(".") }.map { "Packages/\($0)/Sources" }
        #expect(packages.count >= 19)
        var violations: [String] = []
        for scanned in ["ChapterFlow", "ChapterflowWidgets", "SharedExtensionKit"] + packages {
            let files = try IntentSources.swiftFiles(under: root.appending(path: scanned))
            #expect(!files.isEmpty, "\(scanned) yielded no Swift file: the scan certified nothing there")
            for file in files {
                let text = try String(contentsOf: file, encoding: .utf8)
                let name = "\(scanned)/\(file.lastPathComponent)"
                violations += Self.claims.filter { text.lowercased().contains($0) }.map { "\(name): \($0)" }
                if IntentSources.code(of: text).contains("SetFocusFilterIntent") {
                    violations.append("\(name): declares a Focus filter")
                }
            }
        }
        #expect(violations.isEmpty, "\(violations)")
    }
}

// MARK: - Source access

/// Reads the package's own sources. Same idiom as `AppGroupErasureContractTests`
/// and `CaptureEntryPointTests`: the claims above are claims about the code, so
/// a new file that breaks them has to fail here rather than pass unnoticed.
///
/// **Root: `Packages/AppFeature/Sources/AppFeature` only.** Every guard in this
/// file is scoped to what ``sourcesRoot()`` walks; intents declared in the
/// widget, Live Activity or extension targets are not read and not covered.
private enum IntentSources {

    /// `Sources/AppFeature` → `Sources` → `AppFeature` → `Packages` → the repository.
    static func repositoryRoot() -> URL {
        (0..<4).reduce(sourcesRoot()) { url, _ in url.deletingLastPathComponent() }
    }

    /// Product `.swift` files under `directory`, never `.build` or `Tests`.
    static func swiftFiles(under directory: URL) throws -> [URL] {
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            throw IntentSourceError.unreadable(directory.path)
        }
        return walker.compactMap { $0 as? URL }.filter {
            $0.pathExtension == "swift" && !$0.path.contains("/.build/") && !$0.path.contains("/Tests/")
        }
    }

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
            for name in try intentTypeNames(in: text) { result[name] = text }
        }
        return result
    }

    static func declaredIntentTypeNames() throws -> Set<String> {
        Set(try intentSources().keys)
    }

    /// The `AppShortcut` blocks in the shipping provider, which lives in the app
    /// target (CR1-release-binary-hygiene-02), keyed by the intent they donate.
    static func shortcutDeclarations() throws -> [String: String] {
        let file = repositoryRoot().appending(path: "ChapterFlow/AppShortcuts/ChapterFlowAppShortcuts.swift")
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

    /// Every protocol that makes a type an App Intent, not just the two this
    /// package happens to use.
    ///
    /// The system surfaces a `SetValueIntent`, a `LiveActivityIntent`, a
    /// `ControlConfigurationIntent`, an `AudioPlaybackIntent` or an `OpenIntent`
    /// in the Shortcuts editor exactly like an `AppIntent`, so an unaudited one
    /// is the same half-declared Siri surface. A roster that recognised only
    /// `AppIntent` and `SetFocusFilterIntent` did not fail on those — it passed
    /// silently, which is the worse of the two ways to be wrong. This app
    /// already contains an instance of the missed class:
    /// `ChapterflowWidgets/ControlWidgetIntents.swift` declares
    /// `ToggleAudioControlIntent: SetValueIntent` with a `@Parameter` and no
    /// `parameterSummary`. It is outside this scan's root (see
    /// ``sourcesRoot()``) and outside this WP's write ceiling, but a new one
    /// arriving *inside* `Sources/AppFeature` must not slip through the same gap.
    static let intentConformances: Set<String> = [
        "AppIntent",
        "SetFocusFilterIntent",
        "SetValueIntent",
        "OpenIntent",
        "LiveActivityIntent",
        "ControlConfigurationIntent",
        "AudioPlaybackIntent",
        "AudioStartingIntent",
        "AudioRecordingIntent",
        "CameraCaptureIntent",
        "SnippetIntent",
        "ForegroundContinuableIntent",
        "ProgressReportingIntent",
        "WidgetConfigurationIntent",
    ]

    /// Type names declaring an App Intent conformance.
    ///
    /// Matched over the comment-stripped source with newlines flattened, so a
    /// declaration whose conformance sits on a continuation line — the ordinary
    /// result of a long generic or a `swiftlint` line-length wrap — is seen. The
    /// previous line-at-a-time scan required `struct`, the colon and the
    /// conformance to share one physical line, so wrapping a declaration was
    /// enough to leave a new intent unaudited.
    static func intentTypeNames(in text: String) throws -> [String] {
        let flattened = code(of: text).replacingOccurrences(of: "\n", with: " ")
        let pattern = try NSRegularExpression(
            pattern: #"\b(?:struct|enum|(?:final\s+)?class)\s+([A-Za-z_][A-Za-z0-9_]*)\s*(?:<[^>{]*>)?\s*:([^{]*)\{"#
        )
        let range = NSRange(flattened.startIndex..<flattened.endIndex, in: flattened)
        var names: [String] = []
        for match in pattern.matches(in: flattened, range: range) {
            guard let nameRange = Range(match.range(at: 1), in: flattened),
                  let inheritedRange = Range(match.range(at: 2), in: flattened) else { continue }
            // A `where` clause is a constraint, never a conformance.
            let inherited = String(flattened[inheritedRange])
                .components(separatedBy: " where ")[0]
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                // `Foo<Bar>` conforms to `Foo`.
                .map { String($0.split(separator: "<")[0]) }
            guard inherited.contains(where: { intentConformances.contains($0) }) else { continue }
            names.append(String(flattened[nameRange]))
        }
        return names
    }

    enum IntentSourceError: Error {
        case unreadable(String)
    }
}
