import AuthKit
import CoreKit
import Foundation
import Networking
import Persistence
import SwiftData
import Testing
@testable import AppFeature

// MARK: - CaptureDestinationWiringTests

/// The LIVE wiring that decides what a reader with staged captures is told.
///
/// A red-team found this unguarded and said so precisely: no test anywhere
/// referenced ``SessionCoordinator/captureDestinationState``. Every capture test
/// drove `ExtensionCaptureImporter` with a hand-constructed
/// `CaptureDestinationState`, so reverting the coordinator to return
/// `.signedOut` for ANY non-ready auth state — collapsing `accountNotReady` back
/// into the bug the work package is named for, where a reader with a perfectly
/// valid session whose scope merely has not opened is told, permanently, to sign
/// in — left the whole AppFeature suite green.
///
/// These tests read the production property, on a real ``SessionCoordinator``,
/// in the three states it distinguishes.
@Suite("Capture destination wiring")
@MainActor
struct CaptureDestinationWiringTests {

    // MARK: - The three observations

    @Test("a signed-out session is read as signed out")
    func signedOutSessionIsSignedOut() async {
        let model = makeTestAppModel(
            session: SessionManager(tokenStore: InMemoryTokenStore()),
            scopeBuilder: { context in SessionScope(context: context) }
        )
        await model.reconcileCurrentSession()

        #expect(model.sessionCoordinator.captureDestinationState.heldReason == .noSignedInAccount)
    }

    /// The exact bug. The session is valid; the scope failed to build. Reporting
    /// that as "signed out" tells this reader to do something that would not
    /// help and that they have already done.
    @Test("a valid session whose scope failed to build is not reported as signed out")
    func scopeFailureIsNotReportedAsSignedOut() async throws {
        let session = try captureSignedInSession(subject: "capture-scope-failure")
        let model = makeTestAppModel(session: session) { _ in
            throw AccountPersistenceLoadFailure.persistentStoreOpenOrMigration
        }
        await model.reconcileCurrentSession()
        #expect(model.sessionScopePhase == .failure)
        #expect(model.activeSessionScope == nil)

        let state = model.sessionCoordinator.captureDestinationState

        #expect(state.heldReason == .accountNotReady)
        #expect(state.heldReason != .noSignedInAccount)
    }

    /// The same distinction one step earlier: a session that is signed in and
    /// whose scope carries no private graph yet.
    @Test("a session whose account is not open yet reports accountNotReady")
    func accountNotOpenYetIsNotReportedAsSignedOut() async throws {
        let session = try captureSignedInSession(subject: "capture-preparing")
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { context in SessionScope(context: context) }
        )
        await model.reconcileCurrentSession()
        #expect(model.sessionScopePhase == .active)

        #expect(model.sessionCoordinator.captureDestinationState.heldReason == .accountNotReady)
    }

    // MARK: - What the reader is told, end to end

    /// The production wiring joined to the drain that consumes it. A reader
    /// whose scope failed sees "Waiting for your account to open", never
    /// "Waiting for you to sign in".
    @Test("captures held for a failed scope say the account is not open, not sign in")
    func drainThroughLiveWiringHoldsWithTheObservedReason() async throws {
        let session = try captureSignedInSession(subject: "capture-drain-wiring")
        let model = makeTestAppModel(session: session) { _ in
            throw AccountPersistenceLoadFailure.persistentStoreOpenOrMigration
        }
        await model.reconcileCurrentSession()
        let (outbox, _) = makeOutbox([staged(id: "cap-1"), staged(id: "cap-2")])

        let summary = await ExtensionCaptureImporter(outbox: outbox)
            .drain(into: model.sessionCoordinator.captureDestinationState)

        #expect(summary.held.count == 2)
        #expect(summary.held.allSatisfy { $0.reason == .accountNotReady })
        #expect(summary.importedCount == 0)
    }

    // MARK: - Removal

    /// The live wiring for the only delete in the capture surface.
    ///
    /// The account's imported captures were APPEND-ONLY: `ImportedCaptureInbox`
    /// exposed no removal at all and `CapturedItemsView` rendered no delete
    /// affordance, under a ceiling that refuses rather than evicts. Once 500
    /// captures were held, nothing on any screen could make room, so the
    /// "Try Again" the failed group offers was structurally guaranteed to fail
    /// on every tap, forever. The behaviour of the removal itself is proved in
    /// `PersistenceTests.ImportedCaptureRemovalTests`; this pins that the
    /// production screen actually offers one and that it reaches the model.
    ///
    /// A composition guard rather than a rendered one: the graph-backed session
    /// scope that `activeCaptureDestination` needs cannot be built in this lane
    /// without the production scope factory's background work, which is not
    /// deterministic under `--parallel`.
    @Test("the captures screen offers a delete that reaches the account's store")
    func capturesScreenWiresRemoval() throws {
        let view = try appFeatureSource("CapturedItemsView.swift")
        // Assembled at runtime so the guard cannot match its own explanation.
        #expect(view.contains(".onDelete" + " { offsets in"))
        #expect(view.contains("onRemove(captures[index].id)"))
        #expect(view.contains("onRemove: { id in model.remove" + "ImportedCapture(id: id) }"))

        let model = try appFeatureSource("AppModel+Extensions.swift")
        #expect(model.contains("destination.inbox.remove(id: id)"))
        // Inside the scope's permit, like every other capture write.
        #expect(model.contains("destination.permit.commit(ticket)"))
    }

    @Test("removing a capture with no open account writes nothing")
    func removeWithoutAnAccountIsANoOp() async {
        let model = makeTestAppModel(
            session: SessionManager(tokenStore: InMemoryTokenStore()),
            scopeBuilder: { context in SessionScope(context: context) }
        )
        await model.reconcileCurrentSession()

        model.removeImportedCapture(id: "anything")

        #expect(model.capturedItems.isEmpty)
    }

    // MARK: - Where the inbox lives (CL-099)

    /// The production destination, on a real graph-backed scope. The inbox used
    /// to be built on the scope's `keyValueStore`, an account-PREFIXED view of
    /// the App Group `UserDefaults` suite both extensions and every widget open;
    /// it must now be built on the account's own SwiftData store.
    @Test("the active scope's capture destination builds its inbox on account-private storage: an insert through it leaves the App Group suite untouched")
    func activeDestinationKeepsCapturesOffTheAppGroup() async throws {
        let harness = try await CaptureStorageHarness.signedIn(subject: "capture-storage-\(UUID().uuidString)")
        defer { harness.cleanUp() }
        let scope = try #require(harness.model.activeSessionScope)
        let graph = try #require(scope.graph)
        let groupKey = captureStorageGroupKey(namespace: scope.context.storageNamespace)
        harness.forget(groupKey: groupKey)
        let destination = try #require(harness.model.sessionCoordinator.activeCaptureDestination)

        #expect(destination.inbox.insert(captureStorageCapture("wired-capture")) == .imported)

        let group = try #require(UserDefaults(suiteName: AppGroup.identifier))
        #expect(group.object(forKey: groupKey) == nil)
        // In the account's own store, under the account's own key.
        #expect(try captureStorageRowIDs(
            in: graph.persistence,
            accountID: scope.context.accountID
        ) == ["wired-capture"])
    }

    /// The migration runs through the production destination, out of the
    /// signed-in account's own legacy value only, the next account to sign in
    /// on the device is handed an inbox with none of it, and the first account
    /// finds its captures again when it signs back in.
    @Test("the active destination migrates its own account's App Group inbox, hands the next account none of it, and keeps it across sign-out")
    func activeDestinationMigratesOnlyItsOwnAccount() async throws {
        let subjectA = "capture-storage-a-\(UUID().uuidString)"
        let subjectB = "capture-storage-b-\(UUID().uuidString)"
        let config = makeTestValidatedConfig()
        let namespaceA = AccountContext(identity: try captureStorageIdentity(subjectA), config: config).storageNamespace
        let groupKeyA = captureStorageGroupKey(namespace: namespaceA)
        let group = try #require(UserDefaults(suiteName: AppGroup.identifier))
        group.set(try JSONEncoder().encode([captureStorageCapture("legacy-a")]), forKey: groupKeyA)
        defer { group.removeObject(forKey: groupKeyA) }
        let harness = try await CaptureStorageHarness.signedIn(subject: subjectA)
        defer { harness.cleanUp() }

        let destinationA = try #require(harness.model.sessionCoordinator.activeCaptureDestination)
        #expect(destinationA.inbox.storedIDs() == ["legacy-a"])
        #expect(group.object(forKey: groupKeyA) == nil)

        try await harness.switchAccount(to: subjectB)
        let scopeB = try #require(harness.model.activeSessionScope)
        #expect(scopeB.context.accountID == subjectB)
        let destinationB = try #require(harness.model.sessionCoordinator.activeCaptureDestination)
        #expect(destinationB.inbox.storedIDs() == [])
        #expect(!destinationB.inbox.contains(id: "legacy-a"))

        // Signing out never touched A's captures: they are owed to the account.
        try await harness.switchAccount(to: subjectA)
        let destinationAAgain = try #require(harness.model.sessionCoordinator.activeCaptureDestination)
        #expect(destinationAAgain.inbox.storedIDs() == ["legacy-a"])
    }
}

// MARK: - Helpers

/// One AppFeature source file, comments stripped, for the composition guards.
private func appFeatureSource(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // AppFeatureTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // AppFeature (package)
        .appending(path: "Sources/AppFeature/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.hasPrefix("//") }
        .joined(separator: "\n")
}

// MARK: - Capture storage harness

/// A signed-in account over the production scope factory, with every request
/// answered offline so nothing leaves the process.
@MainActor
private final class CaptureStorageHarness {
    let model: AppModel
    private let session: SessionManager
    private let persistenceRoot: URL
    private var namespaces: [String] = []
    private var groupKeys: [String] = []

    private init(model: AppModel, session: SessionManager, persistenceRoot: URL) {
        self.model = model
        self.session = session
        self.persistenceRoot = persistenceRoot
    }

    static func signedIn(subject: String) async throws -> CaptureStorageHarness {
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: captureStorageTokens(subject: subject)),
            refresher: StubTokenRefresher(),
            hermeticIdentity: try captureStorageIdentity(subject)
        )
        let config = makeTestValidatedConfig()
        let root = FileManager.default.temporaryDirectory
            .appending(path: "cf-capture-storage-\(UUID().uuidString)")
        let factory = DefaultSessionScopeFactory(
            config: config,
            apiClientFactory: LiveAPIClientFactory(
                config: config.value,
                session: CaptureStorageOfflineURLProtocol.session(),
                observer: NoopAPIClientObserver()
            ),
            session: session,
            persistenceLoader: InMemoryAccountPersistenceLoader(root: root),
            reachability: ReachabilityService(),
            backgroundBroker: SessionBackgroundWorkBroker()
        )
        let model = makeTestAppModel(session: session) { context in
            do {
                return try await factory.make(context: context)
            } catch {
                Issue.record("the production scope factory failed: \(error)")
                throw error
            }
        }
        let harness = CaptureStorageHarness(model: model, session: session, persistenceRoot: root)
        await model.reconcileCurrentSession()
        try harness.recordActiveNamespace()
        return harness
    }

    /// Signs `subject` in on the same device after a sign-out.
    func switchAccount(to subject: String) async throws {
        await model.signOut()
        try session.establishHermeticSession(
            identity: try captureStorageIdentity(subject),
            tokens: captureStorageTokens(subject: subject)
        )
        await model.reconcileCurrentSession()
        try recordActiveNamespace()
    }

    /// An App Group key this test may have caused to exist, removed at the end.
    func forget(groupKey: String) {
        groupKeys.append(groupKey)
    }

    private func recordActiveNamespace() throws {
        #expect(model.sessionScopePhase == .active)
        let scope = try #require(model.activeSessionScope)
        #expect(model.hasActiveMatchingSessionScope)
        namespaces.append(scope.context.storageNamespace)
    }

    func cleanUp() {
        let group = UserDefaults(suiteName: AppGroup.identifier)
        for key in groupKeys { group?.removeObject(forKey: key) }
        try? FileManager.default.removeItem(at: persistenceRoot)
        guard let support = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false
        ) else { return }
        for namespace in namespaces {
            try? FileManager.default.removeItem(
                at: support.appending(path: "com.chapterflow/accounts/\(namespace)", directoryHint: .isDirectory)
            )
        }
    }
}

/// Every request fails as offline: the graph's background work must not reach
/// a network, and this suite asserts nothing about it.
private final class CaptureStorageOfflineURLProtocol: URLProtocol, @unchecked Sendable {
    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CaptureStorageOfflineURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }
    override func stopLoading() {}
}

/// The account-prefixed App Group key the inbox used to be written under.
private func captureStorageGroupKey(namespace: String) -> String {
    "account.\(namespace).\(ImportedCaptureInbox.storeKey)"
}

/// Tokens whose id token is an unsigned JWT with `sub` = `subject`: the live
/// stack hands the id token on only when its `sub` is the scope's account.
private func captureStorageTokens(subject: String) -> StoredTokens {
    func encoded(_ json: String) -> String {
        Data(json.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    return StoredTokens(
        idToken: encoded(#"{"alg":"none","typ":"JWT"}"#) + "."
            + encoded(#"{"sub":"\#(subject)","name":"Reader"}"#) + ".unsigned",
        accessToken: "access-\(subject)",
        refreshToken: "refresh-\(subject)",
        expiresAt: Date().addingTimeInterval(3_600)
    )
}

private func captureStorageIdentity(_ subject: String) throws -> SessionIdentity {
    try #require(SessionIdentity(subject: subject, username: "Reader", email: nil, source: .cognitoUserPool))
}

private func captureStorageCapture(_ id: String) -> ImportedCapture {
    ImportedCapture(
        id: id,
        kind: .text,
        text: "a passage worth keeping",
        capturedAt: Date(timeIntervalSince1970: 1_700_000_000),
        importedAt: Date(timeIntervalSince1970: 1_700_000_100)
    )
}

/// The capture ids in the account's own row, read from the store itself.
private func captureStorageRowIDs(in resources: AccountPersistenceResources, accountID: String) throws -> [String] {
    let key = AccountScopedCache.key(userId: accountID, name: ImportedCaptureInbox.storeKey)
    var descriptor = FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == key })
    descriptor.fetchLimit = 1
    guard let row = try ModelContext(resources.controller.container).fetch(descriptor).first else { return [] }
    return try JSONDecoder().decode([ImportedCapture].self, from: Data(row.value.utf8)).map(\.id)
}

@MainActor
private func captureSignedInSession(subject: String) throws -> SessionManager {
    SessionManager(
        tokenStore: InMemoryTokenStore(tokens: StoredTokens(
            idToken: "id-\(subject)",
            accessToken: "access-\(subject)",
            refreshToken: "refresh-\(subject)",
            expiresAt: Date().addingTimeInterval(3_600)
        )),
        refresher: StubTokenRefresher(),
        hermeticIdentity: try #require(SessionIdentity(
            subject: subject,
            username: "Reader",
            email: nil,
            source: .cognitoUserPool
        ))
    )
}

// MARK: - ColdLaunchCaptureDrainTests

/// The cold-launch half of "next time you open the app".
///
/// `importStagedCaptures()` had exactly two call sites, both `.onChange`
/// handlers — `scenePhase` and `sessionScopePhase` — and both need a
/// TRANSITION. On a cold launch where no scope ever activates (signed out, or a
/// scope that failed to build) neither fires: nothing looked at the outbox,
/// `showCaptureBanner` was never set, and that banner is the ONLY route to
/// `CapturedItemsView`. So the two designed states this package builds for
/// exactly that reader — "Waiting for you to sign in" and "Waiting for your
/// account to open" — were unreachable in the states they describe, and the
/// share sheet's promise that ChapterFlow "will add it to your captures the
/// next time you open the app" was not kept on that open. Only a
/// background→foreground cycle recovered it.
///
/// The drain is one half of that fix. The other half is WHERE the surface is
/// mounted: this suite proves the model looked and asked for the banner, and
/// `CaptureSurfaceReachabilityTests` proves the banner and the sheet are
/// applied on the root chain rather than inside the signed-in tab shell, which
/// is not on screen in either of the states above.
///
/// `.serialized`: these drive the real App Group defaults suite
/// (`AppGroup.identifier`) through the production `ExtensionOutbox`.
@Suite("Cold-launch capture drain", .serialized)
@MainActor
struct ColdLaunchCaptureDrainTests {

    private func seedOutbox(_ rows: [PendingExtensionItem]) {
        UserDefaults(suiteName: AppGroup.identifier)?
            .set(try! JSONEncoder().encode(rows), forKey: ExtensionOutbox.outboxKey)
    }

    private func clearOutbox() {
        UserDefaults(suiteName: AppGroup.identifier)?.removeObject(forKey: ExtensionOutbox.outboxKey)
    }

    /// Bounded: it gives up and returns `false`, so the expectation FAILS rather
    /// than the test hanging. Five seconds of checks rather than of clock time, so a
    /// sibling test that holds the main actor does not use them up.
    private func settles(_ condition: @MainActor () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    @Test("a cold launch with no scope activation still drains and surfaces the captures")
    func coldLaunchDrainsWithoutAnyTransition() async {
        clearOutbox()
        defer { clearOutbox() }
        seedOutbox([
            PendingExtensionItem(
                id: "cold-launch-capture",
                kind: .text,
                text: "a passage worth keeping",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                attribution: .unattributed(.noPublishedIdentity)
            )
        ])
        let model = makeTestAppModel(
            session: SessionManager(tokenStore: InMemoryTokenStore()),
            scopeBuilder: { context in SessionScope(context: context) }
        )
        #expect(model.captureImport == nil)   // nothing measured yet

        model.startRootServices()             // production cold-launch seam

        #expect(await settles { model.captureImport != nil })
        let summary = model.captureImport
        #expect(summary?.held.count == 1)
        #expect(summary?.importedCount == 0)
        // The drain asks for the banner. Asking is all this can prove — a flag
        // is not a mounted view, and while both routes to the surface lived
        // inside `mainTabView` this flag was set on a cold launch with nothing
        // on screen able to read it. The mount itself is pinned separately, by
        // `CaptureSurfaceReachabilityTests.surfaceIsMountedAboveTheAuthGate`.
        #expect(model.showCaptureBanner)
        #expect(summary?.needsAttention == true)
    }

    /// Import before clear still holds on this path: a row nothing could be
    /// placed for is left exactly where it was staged.
    @Test("a cold-launch drain with nowhere to put a capture clears nothing")
    func coldLaunchDrainKeepsTheStagedRow() async {
        clearOutbox()
        defer { clearOutbox() }
        seedOutbox([
            PendingExtensionItem(
                id: "cold-launch-retained",
                kind: .link,
                text: "https://example.com/article",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                attribution: .unattributed(.noPublishedIdentity)
            )
        ])
        let model = makeTestAppModel(
            session: SessionManager(tokenStore: InMemoryTokenStore()),
            scopeBuilder: { context in SessionScope(context: context) }
        )

        model.startRootServices()
        #expect(await settles { model.captureImport != nil })

        #expect(ExtensionOutbox().readForImport().rows.map(\.id) == ["cold-launch-retained"])
    }
}
