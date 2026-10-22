@testable import AuthKit
import CoreKit
import Foundation
import Networking
import Persistence
import SwiftUI
import Testing
@testable import AppFeature

/// OFFLINE-RESTORE (CR2-networking-auth-core-01), red-team D: the shell's
/// session indicator (W4-SESSION-NETWORK Invariant 4).
///
/// A session restored from local evidence (Cognito unreachable, Amplify's
/// local user and the token mirror agree) is visibly "offline / not yet
/// verified" through at most one non-blocking indicator whose copy says
/// offline and never "Reconnecting…". A verified session shows neither. The
/// indicator clears on the first authenticated success.
@Suite("Session indicator")
@MainActor
struct SessionIndicatorTests {
    private let subject = "indicator-a"

    @Test("a local-evidence session renders the offline indicator, not 'Reconnecting…', and a verified session renders neither")
    func localEvidenceShowsOfflineAndVerifiedShowsNothing() async throws {
        let mirror = makeStackTokens(subject: subject, marker: "mirror")
        let store = InMemoryTokenStore(tokens: mirror)
        let cognito = OfflineCognitoSessionClient(
            localUser: CognitoUserSnapshot(userId: subject, username: "reader", email: nil)
        )
        let session = SessionManager(authService: AuthService(
            config: makeStackConfig(host: "auth.chapterflow.test").value,
            tokenStore: store,
            sessionClient: cognito
        ))
        await session.restoreSession()
        let identity = try makeStackIdentity(subject)
        try #require(session.authState == .signedIn(identity))
        try #require(session.isRestoredFromLocalEvidence)

        #expect(SessionStatusIndicator(session: session) == .offline)
        #expect(await cognito.signOutCallCount == 0)

        // The first authenticated success through the production stack verifies it.
        let host = makeStackHost()
        let urlSession = ScriptedStackURLProtocol.session(host: host) { _ in
            ScriptedHTTPReply(status: 200, body: DeployedAuthWire.ok("ok"))
        }
        let scope = try await makeProductionSessionScope(
            session: session, identity: identity, host: host, urlSession: urlSession
        )
        let client = try #require(scope.graph?.apiClient)
        let _: StackEcho = try await client.send(Endpoint(method: .get, path: "/book/me/streak"))

        #expect(!session.isRestoredFromLocalEvidence)
        #expect(SessionStatusIndicator(session: session) == nil, "a verified session shows no indicator")
        #expect(try store.load() == mirror, "verification by a 2xx keeps the mirror bytes")
    }

    @Test("the indicator resolves to exactly one state, and local evidence always reads offline")
    func resolution() throws {
        let identity = try makeStackIdentity(subject)
        #expect(SessionStatusIndicator.resolve(authState: .signedIn(identity), isRestoredFromLocalEvidence: true) == .offline)
        #expect(SessionStatusIndicator.resolve(authState: .reconnecting, isRestoredFromLocalEvidence: true) == .offline,
                "a local-evidence session never says Reconnecting…")
        #expect(SessionStatusIndicator.resolve(authState: .reconnecting, isRestoredFromLocalEvidence: false) == .reconnecting)
        #expect(SessionStatusIndicator.resolve(authState: .signedIn(identity), isRestoredFromLocalEvidence: false) == nil)
        #expect(SessionStatusIndicator.resolve(authState: .signedOut, isRestoredFromLocalEvidence: false) == nil)
        #expect(SessionStatusIndicator.resolve(authState: .unknown, isRestoredFromLocalEvidence: false) == nil)
    }

    @Test("the offline copy says offline and never 'Reconnecting'")
    func offlineCopy() {
        let copy = String(localized: OfflineSessionContent.message)
        #expect(copy == "You're offline. Showing saved books.")
        #expect(copy.localizedCaseInsensitiveContains("offline"))
        #expect(!copy.localizedCaseInsensitiveContains("reconnecting"))
    }

    @Test("the offline indicator renders on the smallest phone and at AX5")
    func offlineIndicatorRenders() {
        assertIndicatorRenders(OfflineSessionBanner())
        assertIndicatorRenders(
            OfflineSessionBanner()
                .environment(\.dynamicTypeSize, .accessibility5)
                .transaction {
                    $0.animation = nil
                    $0.disablesAnimations = true
                }
        )
    }

    @Test("the overlay DRAWS the offline banner for a local-evidence session, the reconnecting pill for an outage, and nothing once verified")
    func overlayDrawsTheResolvedIndicator() async throws {
        let mirror = makeStackTokens(subject: subject, marker: "mirror")
        let cognito = OfflineCognitoSessionClient(
            localUser: CognitoUserSnapshot(userId: subject, username: "reader", email: nil)
        )
        let offline = SessionManager(authService: AuthService(
            config: makeStackConfig(host: "auth.chapterflow.test").value,
            tokenStore: InMemoryTokenStore(tokens: mirror),
            sessionClient: cognito
        ))
        await offline.restoreSession()
        try #require(SessionStatusIndicator(session: offline) == .offline)

        let drawnOffline = drawnViewTypeNames(SessionStatusOverlay(session: offline))
        #expect(drawn(drawnOffline, OfflineSessionBanner.self), "an offline session must see the offline banner: \(drawnOffline)")
        #expect(!drawn(drawnOffline, ReconnectingBanner.self), "never the Reconnecting… pill")

        let verified = SessionManager(tokenStore: InMemoryTokenStore())
        try verified.establishSessionForTesting(identity: try makeStackIdentity(subject), tokens: mirror)
        let drawnVerified = drawnViewTypeNames(SessionStatusOverlay(session: verified))
        #expect(!drawn(drawnVerified, OfflineSessionBanner.self), "a verified session draws no indicator")
        #expect(!drawn(drawnVerified, ReconnectingBanner.self))
        #expect(drawn(drawnVerified, EmptyView.self))

        await verified.reportSessionError(.verifierUnavailable)
        try #require(verified.authState == .reconnecting)
        let drawnOutage = drawnViewTypeNames(SessionStatusOverlay(session: verified))
        #expect(drawn(drawnOutage, ReconnectingBanner.self), "a verifier outage draws the reconnecting pill")
        #expect(!drawn(drawnOutage, OfflineSessionBanner.self))
    }

    @Test("the shell overlay mounts the session indicator, not the reconnecting pill alone")
    func shellMountsTheIndicator() throws {
        let source = try appRootViewSourceWithoutComments()
        #expect(source.contains(".overlay(alignment: .top) { SessionStatusOverlay(session: model.session) }"))
        #expect(!source.contains("if model.session.authState == .reconnecting {"),
                "the overlay must route through SessionStatusOverlay, not the reconnecting state alone")
    }

    private func assertIndicatorRenders(_ view: some View) {
        let size = CGSize(width: 320, height: 568)
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 2
        #if canImport(AppKit)
        #expect(renderer.nsImage?.size == size)
        #else
        #expect(renderer.uiImage?.size == size)
        #endif
    }
}

/// `AppRootView.swift`, comment lines stripped so a pin cannot match prose.
func appRootViewSourceWithoutComments() throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // AppFeatureTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // AppFeature (package root)
        .appending(path: "Sources/AppFeature/AppRootView.swift")
    return try String(contentsOf: url, encoding: .utf8)
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.hasPrefix("//") }
        .joined(separator: "\n")
}
