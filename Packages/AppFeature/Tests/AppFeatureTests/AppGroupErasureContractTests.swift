import AuthKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

/// WP-ACCOUNT-02 round 3 — the App Group content this package owns, and the
/// erasure that lives one package below it.
///
/// `Persistence` cannot import `AppFeature`, so ``AppGroupAccountKeys`` spells
/// the App-Intent keys out as literals. This suite is what stops the two
/// copies drifting: it sees both, and it fails when `IntentKeys` gains a key
/// the purge would not remove — a key that would leave a deleted account's
/// reading minutes or playback state in the group the widgets share.
@Suite("App Group erasure contract")
struct AppGroupErasureContractTests {

    @Test("every App-Intent key the app writes is a key the erasure removes")
    func intentKeysAreErased() {
        let declared = [
            IntentKeys.pendingReadingMinutes,
            IntentKeys.audioControlCommand,
            IntentKeys.controlPendingAction,
            IntentKeys.isAudioPlaying,
        ]
        #expect(Set(declared) == Set(AppGroupAccountKeys.intentArtifacts))
        #expect(Set(AppGroupAccountKeys.extensionStaging).isSuperset(of: Set(declared)))
    }

    /// The list above is written by hand, so it can go stale exactly the way
    /// the Persistence copy can. This reads `IntentKeys` itself: a fifth key
    /// declared there fails here until it is erased too.
    @Test("IntentKeys declares no key beyond the four the erasure knows")
    func intentKeysSourceDeclaresNothingElse() throws {
        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AppFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // AppFeature (package)
            .appending(path: "Sources/AppFeature/Intents/IntentKeys.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let pattern = try NSRegularExpression(pattern: "static let [A-Za-z]+ = \"([^\"]+)\"")
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let values = pattern.matches(in: text, range: range).compactMap { match -> String? in
            guard let found = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[found])
        }

        #expect(values.count == 4)
        #expect(Set(values) == Set(AppGroupAccountKeys.intentArtifacts))
    }

    /// The Focus key is the one App Group value this package writes that an
    /// erasure deliberately leaves: it describes the device's Focus, not the
    /// account. It is named in ``AccountErasureExclusion/deviceLevelSettings``,
    /// and it must not quietly become account content the purge misses.
    @Test("the Focus filter key is not erasable account content")
    func focusFilterKeyIsExcludedNotForgotten() {
        #expect(!AppGroupAccountKeys.extensionStaging.contains(
            FocusFilterKeys.isReadingFocusActive
        ))
        #expect(!SharedStateKeys.all.contains(FocusFilterKeys.isReadingFocusActive))
        #expect(AccountErasureExclusion.allCases.contains(.deviceLevelSettings))
    }

    // MARK: - Composition

    @Test("the composition root erases the real App Group, and unseals for the next account")
    func compositionRootWiresTheAppGroupPurge() throws {
        let composition = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: "Sources/AppFeature/SessionFeatureModels.swift")
        let source = try String(contentsOf: composition, encoding: .utf8)
        let code = source
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
            .joined(separator: "\n")

        // Assembled at runtime so this guard cannot match its own explanation.
        let productionPurge = "appGroup: ." + "production()"
        let unseal = "SharedStateWriter.shared.resume" + "Publishing()"
        // A hermetic App Group here would erase a test suite instead of the
        // group the widgets and extensions actually share.
        #expect(code.contains(productionPurge))
        // A new account's session lifts the seal the deleted account's purge
        // put on the publisher; without this the next account's widgets would
        // stay empty for the life of the process.
        #expect(code.contains(unseal))
    }

    // MARK: - Capture attribution (D2-EXTENSION-ATTRIBUTION)

    /// The Share and Action extensions cannot read this account's tokens and
    /// must never guess an account, so the app has to TELL them who is signed
    /// in — through the App Group, the one surface the processes share. A
    /// version of this that compiles and is never called is exactly the failure
    /// this test exists to catch: the previous extension-side read was
    /// unreachable on every real device and nothing noticed.
    @Test("an active session publishes the capture fingerprint, and sign-out takes it away")
    @MainActor
    func activeSessionPublishesTheCaptureFingerprint() async throws {
        let identity = SharedCaptureIdentityStore(
            suiteName: "cf-capture-contract-\(UUID().uuidString)"
        )
        let session = try captureTestSession(subject: "account-a")
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { SessionScope(context: $0) },
            captureIdentity: identity
        )
        // Nothing published before a session: a capture now is held, not stamped.
        #expect(identity.publishedFingerprint() == nil)

        await model.reconcileCurrentSession()

        #expect(model.sessionScopePhase == .active)
        #expect(
            identity.publishedFingerprint()
                == AccountFingerprint.of(accountSubject: "account-a")
        )

        await model.signOut()

        // And it does not outlive the session. A fingerprint left behind is a
        // name the extension would stamp a capture with while nobody is signed
        // in — the guess D2-EXTENSION-ATTRIBUTION forbids.
        #expect(identity.publishedFingerprint() == nil)
    }

    @Test("a sign-out that fails leaves the session, and its name, standing")
    @MainActor
    func failedSignOutKeepsThePublishedFingerprint() async throws {
        let identity = SharedCaptureIdentityStore(
            suiteName: "cf-capture-contract-\(UUID().uuidString)"
        )
        let session = try captureTestSession(subject: "account-a", signOutSucceeds: false)
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { SessionScope(context: $0) },
            captureIdentity: identity
        )
        await model.reconcileCurrentSession()

        await model.signOut()

        // The reader is still signed in — the session was handed back — so a
        // capture made now is still theirs and must still say so.
        #expect(model.sessionScopePhase == .active)
        #expect(
            identity.publishedFingerprint()
                == AccountFingerprint.of(accountSubject: "account-a")
        )
    }

    @Test("B's session names B, never the account before it")
    @MainActor
    func nextAccountReplacesThePublishedFingerprint() async throws {
        let identity = SharedCaptureIdentityStore(
            suiteName: "cf-capture-contract-\(UUID().uuidString)"
        )
        let session = try captureTestSession(subject: "account-a")
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { SessionScope(context: $0) },
            captureIdentity: identity
        )
        await model.reconcileCurrentSession()
        await model.signOut()

        try session.establishHermeticSession(
            identity: try captureTestIdentity(subject: "account-b"),
            tokens: captureTestTokens(marker: "b")
        )
        await model.reconcileCurrentSession()

        #expect(
            identity.publishedFingerprint()
                == AccountFingerprint.of(accountSubject: "account-b")
        )
        #expect(
            identity.publishedFingerprint()
                != AccountFingerprint.of(accountSubject: "account-a")
        )
    }
}

// MARK: - Session fixtures

@MainActor
private func captureTestSession(
    subject: String,
    signOutSucceeds: Bool = true
) throws -> SessionManager {
    SessionManager(
        tokenStore: InMemoryTokenStore(tokens: captureTestTokens(marker: subject)),
        refresher: StubTokenRefresher(),
        hermeticIdentity: try captureTestIdentity(subject: subject),
        hermeticSignOut: { signOutSucceeds }
    )
}

private func captureTestIdentity(subject: String) throws -> SessionIdentity {
    try #require(SessionIdentity(
        subject: subject,
        username: "Reader",
        email: nil,
        source: .cognitoUserPool
    ))
}

private func captureTestTokens(marker: String) -> StoredTokens {
    StoredTokens(
        idToken: "id-\(marker)",
        accessToken: "access-\(marker)",
        refreshToken: "refresh-\(marker)",
        expiresAt: Date().addingTimeInterval(3_600)
    )
}
