// Render-guard snapshot tests for the Settings screen.
//
// Deterministic & hermetic: renders the real screen off-screen with
// `ImageRenderer` (constructed from plain value inputs — no network) and
// asserts a non-empty bitmap. No reference image is committed, so it can't flake
// across renderer versions / CI hosts while still catching layout traps and
// crashes across the light / dark / Dynamic-Type / device-size matrix.
// See docs/VISUAL-QA.md.

import SwiftUI
import Testing
@testable import SettingsFeature
import AuthKit
import CoreKit
import Persistence
import SyncEngine
import UniformTypeIdentifiers

// MARK: - Shared render-guard harness

@MainActor
private func assertRenders(
    _ view: some View,
    _ label: Comment,
    size: CGSize = RenderDevice.phone
) {
    let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
    renderer.scale = 2
#if canImport(AppKit)
    #expect(renderer.nsImage != nil, label)
#else
    #expect(renderer.uiImage != nil, label)
#endif
}

private enum RenderDevice {
    static let se = CGSize(width: 320, height: 568)
    static let phone = CGSize(width: 393, height: 852)
    static let proMax = CGSize(width: 440, height: 956)
    static let ipad = CGSize(width: 834, height: 1112)
}

@MainActor
private func assertMatrix<V: View>(_ name: String, _ make: () -> V) {
    assertRenders(make().environment(\.colorScheme, .light), "\(name) — light")
    assertRenders(make().environment(\.colorScheme, .dark), "\(name) — dark")
    assertRenders(make().environment(\.dynamicTypeSize, .xSmall), "\(name) — XS type")
    assertRenders(make().environment(\.dynamicTypeSize, .accessibility5), "\(name) — AX5 type")
    assertRenders(make(), "\(name) — iPhone SE", size: RenderDevice.se)
    assertRenders(make(), "\(name) — Pro Max", size: RenderDevice.proMax)
    assertRenders(make(), "\(name) — iPad", size: RenderDevice.ipad)
    assertRenders(make().environment(\.layoutDirection, .rightToLeft), "\(name) — RTL")
}

// MARK: - Settings

@MainActor
@Suite("Settings — render guards")
struct SettingsRenderGuardTests {

    @Test("SettingsView renders across the matrix (free user)")
    func freeMatrix() {
        assertMatrix("Settings (free)") {
            NavigationStack {
                SettingsView(isPro: false, remainingFreeStarts: 3)
            }
        }
    }

    /// The blocked-people row is a safety remedy: it is the only reachable way
    /// back to somebody the app has filtered out of every other surface. So it
    /// is offered exactly when it is wired, and never as a row that does
    /// nothing (AGENTS §14).
    @Test("the blocked-people row is offered only when the host wired a route")
    func blockedPeopleRowFollowsItsWiring() {
        #expect(SettingsView.offersBlockedPeople(hasHandler: true))
        #expect(
            !SettingsView.offersBlockedPeople(hasHandler: false),
            "Settings would show a Blocked People row that goes nowhere"
        )
    }

    /// NEW finding (W4-SETTINGS-ANALYTICS), red-team T: the Privacy Settings row
    /// rendered unconditionally and called an `onShowPrivacySettings` no
    /// production host passes, so tapping it did nothing. It now follows the
    /// blocked-people rule: offered exactly when a route is wired.
    @Test("the Privacy Settings row is offered only when the host wired a route")
    func privacySettingsRowIsOfferedOnlyWhenWired() throws {
        let section = try declarationBody(
            named: "var privacyLegal" + "Section",
            in: try settingsSource("SettingsView+PrivacySafetySection.swift")
        )
        #expect(
            section.contains("if Self.offersPrivacy" + "Settings(hasHandler: onShowPrivacySettings != nil)"),
            "the Privacy Settings row must be guarded by its wiring"
        )
        #expect(SettingsView.offersPrivacySettings(hasHandler: true))
        #expect(
            !SettingsView.offersPrivacySettings(hasHandler: false),
            "Settings would show a Privacy Settings row that goes nowhere"
        )
    }

    /// Invariant 2: the toggle speaks the confirmed value, or that a change is
    /// being saved — never the value a change in flight is aiming at.
    @Test("the analytics toggle's spoken value is the confirmed one, or Saving while in flight")
    func analyticsToggleNeverSpeaksTheTarget() {
        #expect(SettingsView.analyticsConsentAccessibilityValue(confirmed: false, pending: true) == "Saving")
        #expect(SettingsView.analyticsConsentAccessibilityValue(confirmed: true, pending: true) == "Saving")
        #expect(SettingsView.analyticsConsentAccessibilityValue(confirmed: true, pending: false) == "On")
        #expect(SettingsView.analyticsConsentAccessibilityValue(confirmed: false, pending: false) == "Off")
    }

    /// Invariant 4: a failed opt-out is never worded as success, and says the
    /// device stopped while the account did not change.
    @Test("an unsaved opt-out says the device stopped and the account was not updated")
    func unsavedOptOutIsNeverSuccess() {
        let optOut = SettingsView.analyticsConsentIssueMessage(.optOutNotSaved)
        #expect(optOut.contains("stopped collecting"))
        #expect(optOut.contains("wasn't updated"))
        let optIn = SettingsView.analyticsConsentIssueMessage(.optInNotConfirmed)
        #expect(optIn.contains("still off"))
    }

    @Test("SettingsView renders the signed-in Privacy section with the consent loop in every state")
    func analyticsConsentMatrix() throws {
        let identity = try #require(SessionIdentity(
            subject: "render-consent", username: "r", email: nil, source: .hermeticUITest
        ))
        guard case let .valid(config) = AppConfig(
            apiBaseURL: "https://api.chapterflow.test",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_ChapterFlowTests",
            cognitoClientID: "ChapterFlowRenderConsent1234567890",
            cognitoDomain: "chapterflow-tests.auth.us-east-1.amazoncognito.com"
        ).validate() else {
            Issue.record("static test configuration must validate")
            return
        }
        let suite = "test.render.consent.\(UUID().uuidString)"
        let model = SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)),
            onSignOut: {},
            accountContext: AccountContext(identity: identity, config: config)
        )
        model.analyticsConsentPendingTarget = true
        model.analyticsConsentIssue = .optOutNotSaved
        assertMatrix("Settings (analytics consent)") {
            NavigationStack {
                SettingsView(isPro: false, settingsModel: model)
            }
        }
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    @Test("SettingsView renders with the blocked-people route wired")
    func blockedPeopleRowMatrix() {
        assertMatrix("Settings (blocked people)") {
            NavigationStack {
                SettingsView(isPro: false, onShowBlockedPeople: {})
            }
        }
    }

    // MARK: - Captures (WP-EXT-02)

    /// The captures row follows the blocked-people rule, and for the same
    /// reason: it is the only PERMANENT route to the captures surface. The
    /// other route is the drain banner, which is drawn once per import and
    /// fades after five seconds. An unwired row would leave the surface
    /// reachable only by luck, and would say so to nobody.
    @Test("the captures row is offered only when the host wired a route")
    func capturesRowFollowsItsWiring() {
        #expect(SettingsView.offersCaptures(hasHandler: true))
        #expect(
            !SettingsView.offersCaptures(hasHandler: false),
            "Settings would show a Captures row that goes nowhere"
        )
    }

    /// Tapping the row must reach the host. Proved by invoking the handler the
    /// row invokes, on a real instance, rather than by trusting the label.
    @Test("the captures row's handler reaches the host that wired it")
    func capturesRowHandlerReachesTheHost() {
        var opened = 0
        let view = SettingsView(isPro: false, onShowCaptures: { opened += 1 })

        view.onShowCaptures?()
        view.onShowCaptures?()

        #expect(opened == 2)
    }

    /// The badge is a measurement or it is nothing.
    ///
    /// `nil` in means no import has run yet this launch. That is "not looked",
    /// not "nothing waiting" — the same distinction the captures screen's
    /// loading state exists for — so it draws no badge rather than a zero the
    /// app never observed. A measured zero draws no badge either, because there
    /// is nothing to act on.
    @Test("the captures badge is drawn only from a measurement above zero")
    func capturesBadgeIsMeasuredNotGuessed() {
        #expect(SettingsView.capturesBadge(waitingCount: nil) == nil)
        #expect(
            SettingsView.capturesBadge(waitingCount: 0) == nil,
            "a measured zero drew a badge with nothing behind it"
        )
        #expect(SettingsView.capturesBadge(waitingCount: 1) == 1)
        #expect(SettingsView.capturesBadge(waitingCount: 7) == 7)
    }

    @Test("SettingsView renders the captures route, badged and unbadged")
    func capturesRowMatrix() {
        assertMatrix("Settings (captures, nothing waiting)") {
            NavigationStack {
                SettingsView(isPro: false, onShowCaptures: {})
            }
        }
        assertMatrix("Settings (captures waiting)") {
            NavigationStack {
                SettingsView(isPro: false, capturesWaitingCount: 12, onShowCaptures: {})
            }
        }
    }

    @Test("SettingsView renders the Pro state")
    func proMatrix() {
        assertMatrix("Settings (Pro)") {
            NavigationStack {
                SettingsView(
                    isPro: true,
                    currentPeriodEnd: Date(timeIntervalSince1970: 1_800_000_000),
                    cancelAtPeriodEnd: false
                )
            }
        }
    }
}

// MARK: - Settings surfaces (W4-SETTINGS-ANALYTICS stage 3)

/// Export (CR2-…-12, red-team O and P), the sync row's copy (CL-079, N), Support
/// and Accessibility (CL-170, L and M) and guest Settings (CL-171, K).
@MainActor
@Suite("Settings — export, sync copy, support, accessibility, guest")
struct SettingsSurfaceTests {

    // MARK: Export file (O)

    private func makeExportModel(
        _ repository: FakeSettingsRepository,
        root: URL,
        accountID: String = "settings-export-account"
    ) throws -> SettingsModel {
        SettingsModel(
            repository: repository,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.settings.surfaces.\(UUID().uuidString)")),
            onSignOut: {},
            accountContext: try makeDeletionAccountContext(accountID: accountID),
            exportAccountsRoot: root
        )
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "settings-export-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    @Test("the export is shared as a named JSON file holding the bytes exactly as received")
    func exportIsSharedAsANamedJSONFile() async throws {
        let bytes = Data("{\n  \"exportedAt\" : \"2026-10-22T00:00:00.000Z\",\n  \"books\" : [ ]\n}".utf8)
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try makeExportModel(FakeSettingsRepository(exportData: bytes), root: root)
        let before = SettingsExportStore.filename(on: Date())

        await model.requestExport()

        let file = try #require(model.exportFile, "a successful export must offer a file to share")
        let after = SettingsExportStore.filename(on: Date())
        #expect(file.filename == before || file.filename == after)
        #expect(file.filename.wholeMatch(of: /chapterflow-export-\d{4}-\d{2}-\d{2}\.json/) != nil)
        #expect(file.contentType == .json)
        #expect(UTType(filenameExtension: file.url.pathExtension) == .json)
        #expect(try Data(contentsOf: file.url) == bytes, "the bytes are written exactly as received")
        #expect(file.url.isFileURL)
        // Owned by this account: under <root>/<namespace>/Export, never a shared temporary path.
        let namespace = try makeDeletionAccountContext(accountID: "settings-export-account").storageNamespace
        #expect(file.url.deletingLastPathComponent().lastPathComponent == "Export")
        #expect(file.url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == namespace)
        #expect(file.url.path.hasPrefix(root.path))
        #expect(SettingsExportStore.protectedWritingOptions.contains(.completeFileProtection))
        #if os(iOS)
        #expect(SettingsExportStore.writingOptions == SettingsExportStore.protectedWritingOptions)
        #endif
        let store = try settingsSource("SettingsModel+Export.swift")
        #expect(store.contains("#if os(iOS)\nreturn protectedWritingOptions\n#else"), "iOS must write the export protected")
        #expect(model.exportFailure == nil)
    }

    @Test("the export file is removed when the share sheet closes, and at the next launch at the latest")
    func exportFileIsRemovedAfterSharing() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = try makeExportModel(FakeSettingsRepository(), root: root)
        await model.requestExport()
        let url = try #require(model.exportFile).url
        #expect(FileManager.default.fileExists(atPath: url.path))

        model.exportShareDidClose()

        #expect(model.exportFile == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path), "a closed share sheet leaves no export behind")

        // A file a closed sheet never got to remove (the process ended first)
        // goes at the next launch, whichever account (or none) is signed in:
        // building another session's model is not what removes it, the launch
        // sweep is (`SettingsExportLifecycleTests`).
        let second = try makeExportModel(FakeSettingsRepository(), root: root)
        await second.requestExport()
        let leftover = try #require(second.exportFile).url
        _ = try makeExportModel(FakeSettingsRepository(), root: root, accountID: "another-account")
        #expect(FileManager.default.fileExists(atPath: leftover.path), "building a model swept a file a live sheet may hold")
        let launch = SettingsExportLaunchSweep(accountsRoot: root)
        _ = await launch.start(cutoff: Date().addingTimeInterval(60), onMainThread: nil)?.value
        #expect(!FileManager.default.fileExists(atPath: leftover.path), "the next launch sweeps a leftover export")
    }

    @Test("the share sheet is handed the export file, typed JSON, never raw bytes")
    func exportShareSheetCarriesTheFile() throws {
        let view = try settingsSource("SettingsView.swift")
        #expect(view.contains("ExportShareItem(file: file)"))
        #expect(view.contains("exportShareDidClose()"))
        #expect(!view.contains("ShareSheet(items: [data])"))
        let item = try settingsSource("SettingsModel+Export.swift")
        let typed = try declarationBody(named: "dataTypeIdentifierForActivityType", in: item)
        #expect(typed.contains("file.contentType.identifier"))
    }

    // MARK: Export failures (P)

    private func failure(for error: any Error) async throws -> SettingsExportFailure? {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = FakeSettingsRepository()
        repository.exportError = error
        let model = try makeExportModel(repository, root: root)
        await model.requestExport()
        #expect(model.exportFile == nil)
        return model.exportFailure
    }

    @Test("an export failure that is not an AppError says it could not be prepared, never offline")
    func aNonAppErrorExportFailureIsNotOffline() async throws {
        #expect(try await failure(for: CocoaError(.fileReadUnknown)) == .couldNotPrepare)
        #expect(try await failure(for: URLError(.badServerResponse)) == .couldNotPrepare)
        #expect(try await failure(for: AppError.server(code: "export_failed", message: "", requestId: nil)) == .couldNotPrepare)
        #expect(try await failure(for: AppError.decoding(CocoaError(.coderReadCorrupt))) == .couldNotPrepare)
        #expect(SettingsExportFailure.couldNotPrepare.message.localizedCaseInsensitiveContains("offline") == false)
    }

    @Test("a device with no connection says offline")
    func anOfflineExportSaysOffline() async throws {
        #expect(try await failure(for: AppError.offline) == .offline)
        // `sendData` keeps the transport's own error, so this is how offline arrives in production.
        #expect(try await failure(for: URLError(.notConnectedToInternet)) == .offline)
        #expect(SettingsExportFailure.offline.message.localizedCaseInsensitiveContains("offline"))
    }

    @Test("401 reauth_required asks the reader to sign in again")
    func reauthRequiredAsksToSignInAgain() async throws {
        #expect(try await failure(for: AppError.reauthRequired) == .signInAgain)
        #expect(SettingsExportFailure.signInAgain.message.localizedCaseInsensitiveContains("sign in again"))
    }

    @Test("429 rate_limited names the daily export limit")
    func dailyLimitIsNamed() async throws {
        let envelope = AppError.ServerEnvelope(code: "rate_limited", message: "Export limit reached.", requestId: "req-1")
        #expect(try await failure(for: AppError.rateLimited(retryAfter: nil, envelope: envelope, scope: .daily)) == .dailyLimitReached)
        #expect(SettingsExportFailure.dailyLimitReached.message.localizedCaseInsensitiveContains("daily limit"))
        #expect(SettingsExportFailure.dailyLimitReached.message.localizedCaseInsensitiveContains("export"))
    }

    @Test("an export failure renders in Settings")
    func anExportFailureRenders() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = FakeSettingsRepository()
        repository.exportError = AppError.reauthRequired
        let model = try makeExportModel(repository, root: root)
        await model.requestExport()
        #expect(model.exportFailure == .signInAgain)
        assertMatrix("Settings (export failed)") {
            NavigationStack {
                SettingsView(planState: .unknown, onRetryPlan: nil, settingsModel: model)
            }
        }
    }

    // MARK: Sync copy (N)

    @Test("no sync failure or quarantine code is ever rendered or spoken verbatim")
    func noSyncFailureCodeRendersOrSpeaksVerbatim() throws {
        let codes = SyncFailureVocabulary.allCodes
        #expect(codes.count >= 10, "the vocabulary must list the engine's codes")
        for code in codes {
            #expect(SyncFailureCopy.knownSentence(for: code) != nil, "\(code) has no sentence of its own")
            let status = SyncStatus()
            status.phase = .error
            status.lastError = code
            let label = SettingsView.syncFailureSentence(status)
            let spoken = SettingsView.syncFailureAccessibilityText(status, relative: "2 minutes ago")
            let spokenFresh = SettingsView.syncFailureAccessibilityText(status, relative: nil)
            for text in [label, spoken, spokenFresh] {
                #expect(!text.contains("sync."), "\(code) leaked into \(text)")
                #expect(!text.contains(code))
            }
        }
        // An unknown string, and no code at all, read as the one generic sentence.
        let unknown = SyncStatus()
        unknown.phase = .error
        unknown.lastError = "sync.failure.some_future_code"
        #expect(SettingsView.syncFailureSentence(unknown) == SyncFailureCopy.generic)
        unknown.lastError = nil
        #expect(SettingsView.syncFailureSentence(unknown) == SyncFailureCopy.generic)

        // The row and its VoiceOver label go through those functions, never the raw code.
        let section = try settingsSource("SettingsView+SyncSection.swift")
        let label = try declarationBody(named: "func syncPhaseLabel", in: section)
        let spoken = try declarationBody(named: "func syncAccessibilityLabel", in: section)
        #expect(label.contains("Self.syncFailure" + "Sentence(status)"))
        #expect(spoken.contains("Self.syncFailure" + "AccessibilityText(status"))
        #expect(!label.contains("lastError"), "the row must not draw the code")
        #expect(!spoken.contains("lastError"), "VoiceOver must not speak the code")
    }

    /// The vocabulary claims to list every failure code. A claim of
    /// exhaustiveness must be exhaustive: this scans every `"sync.failure.`
    /// literal in the SyncEngine sources and refuses to pass on an empty scan.
    @Test("the failure vocabulary lists every sync.failure literal in the SyncEngine sources")
    func failureVocabularyListsEverySyncFailureLiteral() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // SettingsFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // SettingsFeature
            .deletingLastPathComponent()   // Packages
            .appending(path: "SyncEngine/Sources", directoryHint: .isDirectory)
        let enumerator = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var scannedFiles = 0
        var literals: Set<String> = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            scannedFiles += 1
            let text = try String(contentsOf: url, encoding: .utf8)
            var cursor = text.startIndex
            while let open = text.range(of: "\"sync.failure.", range: cursor..<text.endIndex) {
                let body = text.index(after: open.lowerBound)
                guard let close = text[body...].firstIndex(of: "\"") else { break }
                literals.insert(String(text[body..<close]))
                cursor = close
            }
        }
        #expect(scannedFiles > 0, "the scan read no SyncEngine source file")
        #expect(!literals.isEmpty, "the scan found no sync.failure literal")
        let listed = Set(SyncFailureVocabulary.failureCodes)
        #expect(literals.subtracting(listed).isEmpty, "unlisted failure codes: \(literals.subtracting(listed).sorted())")
        #expect(listed.subtracting(literals).isEmpty, "listed codes the engine no longer has: \(listed.subtracting(literals).sorted())")
        #expect(SyncFailureVocabulary.quarantineCodes.count == Set(SyncFailureVocabulary.quarantineCodes).count)
        #expect(SyncFailureVocabulary.quarantineCodes.allSatisfy { $0.hasPrefix("sync.quarantine.") })
    }

    // MARK: Support (L)

    @Test("Contact Support carries the app version and build and no account identifier")
    func contactSupportCarriesVersionAndNoAccountIdentifier() throws {
        let url = try #require(SupportContact.mailtoURL(version: "1.4.2", build: "317"))
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.scheme == "mailto")
        #expect(components.path == "support@chapterflow.ca")
        #expect(SupportContact.address == "support@chapterflow.ca")
        let items = components.queryItems ?? []
        #expect(Set(items.map(\.name)) == ["subject", "body"])
        let body = try #require(items.first { $0.name == "body" }?.value)
        #expect(body.contains("1.4.2"))
        #expect(body.contains("317"))
        let everything = (items.compactMap(\.value)).joined(separator: "\n")
        #expect(!everything.contains("@"), "the message must carry no email address")
        #expect(!everything.localizedCaseInsensitiveContains("account"))
        #expect(!everything.localizedCaseInsensitiveContains("token"))

        // Nothing account-scoped can reach the section that composes it.
        let section = try settingsSource("SettingsView+SupportSection.swift")
        for needle in ["userEmail", "settingsModel", "accountContext", "accountID", "storageNamespace",
                       "idToken", "identifierForVendor", "currentIdToken"] {
            #expect(!section.contains(needle), "the Support section reads \(needle)")
        }
        #expect(section.contains("ChapterFlowWebLinks.support"))
    }

    // MARK: Accessibility (M)

    @Test("the line-spacing control writes the reader's line-spacing preference")
    func lineSpacingControlWritesTheReaderPreference() {
        let preferences = AppPreferences(defaults: UserDefaults(suiteName: "test.settings.a11y.\(UUID().uuidString)"))
        let binding = SettingsAccessibilitySection.lineSpacingBinding(preferences)
        #expect(binding.wrappedValue == .normal)
        binding.wrappedValue = .spacious
        #expect(preferences.readerLineSpacing == ReaderLineSpacingChoice.spacious.rawValue)
        binding.wrappedValue = .compact
        #expect(preferences.readerLineSpacing == ReaderLineSpacingChoice.compact.rawValue)
        preferences.readerLineSpacing = 10
        #expect(binding.wrappedValue == .spacious, "a value set elsewhere selects the nearest step")
    }

    @Test("every read-only Accessibility row shows what the system says at render time")
    func accessibilityRowsReadTheSystem() throws {
        #expect(AccessibilityStatusText.textSize(.large) != AccessibilityStatusText.textSize(.accessibility3))
        #expect(AccessibilityStatusText.textSize(.xSmall) != AccessibilityStatusText.textSize(.xxxLarge))
        #expect(AccessibilityStatusText.onOff(true) != AccessibilityStatusText.onOff(false))

        let file = try settingsSource("SettingsView+AccessibilitySection.swift")
        let section = try declarationBody(named: "var body: some View", in: file)
        for (environment, row) in [
            ("@Environment(\\.dynamicTypeSize) private var dynamicTypeSize", "textSize(dynamicTypeSize)"),
            ("@Environment(\\.accessibilityReduceMotion) private var reduceMotion", "onOff(reduceMotion)"),
            ("@Environment(\\.accessibilityVoiceOverEnabled) private var voiceOverEnabled", "onOff(voiceOverEnabled)"),
            ("@Environment(\\.legibilityWeight) private var legibilityWeight", "onOff(legibilityWeight == .bold)")
        ] {
            #expect(file.contains(environment), "missing \(environment)")
            #expect(section.contains(row), "a row does not read \(row)")
        }
        #expect(section.contains("Self.lineSpacing" + "Binding(preferences)"), "the control is not bound")
    }

    @Test("Support and Accessibility render across the matrix")
    func supportAndAccessibilityRender() throws {
        let model = SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.settings.surfaces.render")),
            onSignOut: {},
            accountContext: try makeDeletionAccountContext(),
            exportAccountsRoot: temporaryRoot()
        )
        assertMatrix("Settings (support, accessibility, appearance)") {
            NavigationStack {
                SettingsView(planState: .unknown, onRetryPlan: nil, settingsModel: model)
            }
            .environment(\.appAppearanceMode, .constant(.dark))
        }
    }

    // MARK: Guest Settings (K)

    @Test("guest Settings renders legal, About and Appearance across the matrix")
    func guestSettingsRenders() {
        assertMatrix("Guest Settings") {
            GuestSettingsView(onCreateAccount: {})
                .environment(\.appAppearanceMode, .constant(.system))
        }
    }

    @Test("guest Settings holds no account-scoped object or section")
    func guestSettingsHoldsNoAccountObject() throws {
        let guest = try settingsSource("GuestSettingsView.swift")
        let view = try declarationBody(named: "public struct GuestSettingsView", in: guest)
        for needle in ["LegalLinkRows()", "SettingsAboutSection()", "SettingsAppearanceSection()", "onCreateAccount"] {
            #expect(view.contains(needle), "guest Settings is missing \(needle)")
        }
        for needle in ["SettingsModel", "AppPreferences", "AccountContext", "storageNamespace", "keyPrefix",
                       "subscriptionSection", "readingSection", "downloadsSection", "capturesSection",
                       "syncSection", "analyticsConsent", "dataSection", "dangerZoneSection", "signOutSection",
                       "privacyLegalSection"] {
            #expect(!view.contains(needle), "guest Settings reaches \(needle)")
        }
    }
}
