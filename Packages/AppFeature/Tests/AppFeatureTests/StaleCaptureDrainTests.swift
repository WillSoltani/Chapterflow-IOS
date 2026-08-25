import AuthKit
import CoreKit
import Foundation
import Networking
import Persistence
import Testing
@testable import AppFeature

// MARK: - StaleCaptureDrainTests

/// What a drain is allowed to paint after the session it measured has ended.
///
/// The import's DURABLE half was guarded from the start: every commit runs
/// inside the scope's ``SessionWorkPermit``, so a sign-out landing mid-drain
/// writes nothing into the account that follows. The PRESENTED half was not.
/// `publish` set `captureImport`, `capturedItems` and `showCaptureBanner`
/// unconditionally, so a drain that started under A and returned under B put
/// A's held-capture reasons, A's counts and A's banner on the screen B is
/// looking at — the §15 wrong-account exposure the rest of this package spends
/// its effort closing, arriving through the one door nobody was watching.
///
/// The drain is asynchronous by design (AGENTS §9: it used to block the main
/// thread for seconds), so the window is real rather than theoretical: an
/// account switch needs only to complete inside it.
///
/// These are deterministic rather than raced. ``AppModel/measureStagedCaptures(from:)``
/// and ``AppModel/publish(_:)`` are the two halves the production drain
/// composes, so a completed sign-out can be landed BETWEEN them instead of
/// hoping a `Task.yield()` interleaves the right way on this particular run.
@MainActor
@Suite("Stale capture drain")
struct StaleCaptureDrainTests {

    // MARK: - The race, closed

    /// Start under A, finish under B. B is shown nothing of A's.
    @Test("a drain measured against A publishes nothing after B signs in")
    func staleDrainPublishesNothingToTheNextAccount() async throws {
        let session = try captureSession(subject: "stale-capture-a", marker: "a")
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { context in SessionScope(context: context) }
        )
        await model.reconcileCurrentSession()
        let (outbox, _) = makeOutbox([
            staged(id: "a-1", text: "the passage account A shared from Safari"),
            staged(id: "a-2", text: "a second passage of A's"),
        ])

        // Measured while A is the session — and there IS something to leak.
        let measurement = await model.measureStagedCaptures(from: outbox)
        #expect(measurement.summary.held.count == 2)
        #expect(!measurement.summary.isEmpty)

        // The sign-out completes, and B signs in, before anything is painted.
        try await signInAsB(model: model, session: session)

        model.publish(measurement)

        // Nothing of A's reached B: no measurement, no count, no list, no banner
        // and no sheet opened on B's behalf.
        #expect(model.captureImport == nil)
        #expect(model.capturesWaitingCount == nil)
        #expect(model.capturedItems.isEmpty)
        #expect(!model.showCaptureBanner)
        #expect(!model.showCapturedItems)
    }

    /// A sign-out and a sign-in back into the SAME account is still a different
    /// session. The measurement was taken against a scope that has since been
    /// quiesced and invalidated, and its held reasons describe that scope.
    @Test("a drain measured against a scope that closed publishes nothing to its successor")
    func staleDrainIsStaleEvenForTheSameAccount() async throws {
        let session = try captureSession(subject: "stale-capture-same", marker: "same")
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { context in SessionScope(context: context) }
        )
        await model.reconcileCurrentSession()
        let (outbox, _) = makeOutbox([staged(id: "same-1")])

        let measurement = await model.measureStagedCaptures(from: outbox)
        #expect(measurement.summary.held.count == 1)

        await model.signOut()
        try session.establishHermeticSession(
            identity: try captureIdentity(subject: "stale-capture-same"),
            tokens: captureTokens(marker: "same-again")
        )
        await model.reconcileCurrentSession()
        #expect(model.activeSessionScope?.context.accountID == "stale-capture-same")

        model.publish(measurement)

        #expect(model.captureImport == nil)
        #expect(!model.showCaptureBanner)
    }

    // MARK: - Not a blanket refusal

    /// The guard has to let the ordinary drain through, or the fix is just the
    /// capture surface never appearing at all.
    @Test("a drain whose session is still the session publishes normally")
    func currentDrainStillPublishes() async throws {
        let session = try captureSession(subject: "stale-capture-live", marker: "live")
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { context in SessionScope(context: context) }
        )
        await model.reconcileCurrentSession()
        let (outbox, _) = makeOutbox([staged(id: "live-1"), staged(id: "live-2")])

        let measurement = await model.measureStagedCaptures(from: outbox)
        model.publish(measurement)

        #expect(model.captureImport?.held.count == 2)
        #expect(model.capturesWaitingCount == 2)
        #expect(model.showCaptureBanner)
    }

    /// And the refusal is not a dead end: the rows the discarded measurement
    /// described are still staged, so B's own drain measures them against B and
    /// publishes that.
    @Test("what a discarded measurement described is still there for the next account's drain")
    func discardedMeasurementLosesNothing() async throws {
        let session = try captureSession(subject: "stale-capture-recover", marker: "recover")
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { context in SessionScope(context: context) }
        )
        await model.reconcileCurrentSession()
        let (outbox, _) = makeOutbox([staged(id: "recover-1")])

        let measurement = await model.measureStagedCaptures(from: outbox)
        try await signInAsB(model: model, session: session)
        model.publish(measurement)
        #expect(model.captureImport == nil)

        // B's own drain, over the same still-staged rows.
        await model.importStagedCaptures(from: outbox)

        #expect(outbox.readForImport().rows.map(\.id) == ["recover-1"])
        #expect(model.captureImport?.held.count == 1)
        #expect(model.showCaptureBanner)
    }

    // MARK: - The other publisher

    /// `placeConfirmedCapture` publishes across an `await` too, and it needs a
    /// graph-backed destination this lane cannot build deterministically. So
    /// this pins the one thing that cannot be checked any other way: that its
    /// identity is taken BEFORE the await rather than re-read after it, which
    /// would compare the new session against itself and always agree.
    @Test("the confirmed placement takes its session identity before the await, not after")
    func confirmedPlacementCapturesTheIdentityBeforeTheAwait() throws {
        let source = try extensionsSource()
        // Sliced from the function's own declaration, because the drain half
        // takes the same identity earlier in the file and a whole-file search
        // would find that one and pass whatever this function does.
        let declaration = "public func place" + "ConfirmedCapture(id: String) async {"
        let start = try #require(source.range(of: declaration)?.upperBound)
        let body = String(source[start...])

        let capture = "let identity = sessionCoordinator.capture" + "MeasurementIdentity"
        let placement = "await importer.place" + "Confirmed(captureID: id, into: destination)"
        let captureIndex = try #require(body.range(of: capture)?.lowerBound)
        let placementIndex = try #require(body.range(of: placement)?.lowerBound)
        #expect(captureIndex < placementIndex)
    }
}

// MARK: - Helpers

/// Completes a sign-out and signs account B in, both to completion.
@MainActor
private func signInAsB(model: AppModel, session: SessionManager) async throws {
    await model.signOut()
    try session.establishHermeticSession(
        identity: try captureIdentity(subject: "stale-capture-b"),
        tokens: captureTokens(marker: "b")
    )
    await model.reconcileCurrentSession()
    #expect(model.activeSessionScope?.context.accountID == "stale-capture-b")
}

@MainActor
private func captureSession(subject: String, marker: String) throws -> SessionManager {
    SessionManager(
        tokenStore: InMemoryTokenStore(tokens: captureTokens(marker: marker)),
        refresher: StubTokenRefresher(),
        hermeticIdentity: try captureIdentity(subject: subject)
    )
}

private func captureIdentity(subject: String) throws -> SessionIdentity {
    try #require(SessionIdentity(
        subject: subject,
        username: "Reader",
        email: nil,
        source: .cognitoUserPool
    ))
}

private func captureTokens(marker: String) -> StoredTokens {
    StoredTokens(
        idToken: "id-\(marker)",
        accessToken: "access-\(marker)",
        refreshToken: "refresh-\(marker)",
        expiresAt: Date().addingTimeInterval(3_600)
    )
}

/// `AppModel+Extensions.swift`, comment lines stripped, for the ordering guard.
private func extensionsSource() throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // AppFeatureTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // AppFeature (package root)
        .appending(path: "Sources/AppFeature/AppModel+Extensions.swift")
    return try String(contentsOf: url, encoding: .utf8)
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.hasPrefix("//") }
        .joined(separator: "\n")
}
