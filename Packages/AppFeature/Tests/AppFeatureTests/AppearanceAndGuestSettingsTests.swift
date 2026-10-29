import AuthKit
import Foundation
import Observation
import SwiftUI
import Testing
@testable import AppFeature
@testable import SettingsFeature
@testable import ReaderFeature
import Persistence

// MARK: - App appearance and guest Settings (CL-171, CL-170, OD-18)

/// Red-team K (guest Settings), Y (appearance drives the root), Z (appearance is
/// device-level) and M (the Accessibility control has a real reader effect).
@MainActor
@Suite("App appearance, guest Settings and the Accessibility control")
struct AppearanceAndGuestSettingsTests {

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.chapterflow.tests.appearance.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    // MARK: Y — the saved appearance drives the root

    @Test("the saved appearance drives the root color scheme, live and across relaunch")
    func savedAppearanceDrivesTheRootColorScheme() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppPreferences(defaults: defaults)
        let root = AppAppearanceModifier(store: store)

        #expect(store.themeMode == .system)
        #expect(root.resolvedColorScheme == nil, "System follows the device: no forced scheme")

        store.themeMode = .light
        #expect(root.resolvedColorScheme == .light)
        store.themeMode = .dark
        #expect(root.resolvedColorScheme == .dark)

        // A change applies at once: the root's read is observed, so writing the
        // store re-renders it without rebuilding the graph.
        let changed = ChangeFlag()
        withObservationTracking {
            _ = root.resolvedColorScheme
        } onChange: {
            changed.set()
        }
        store.themeMode = .system
        #expect(changed.value, "the root does not observe the saved appearance")
        #expect(root.resolvedColorScheme == nil)

        // It survives relaunch: a new store over the same defaults reads it back.
        store.themeMode = .dark
        let relaunched = AppAppearanceModifier(store: AppPreferences(defaults: defaults))
        #expect(relaunched.resolvedColorScheme == .dark)
    }

    @Test("the ready root applies the appearance modifier, which forces the saved scheme")
    func readyRootAppliesTheAppearanceModifier() throws {
        let lines = try appFeatureSource("ConfiguredAppRootView.swift")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        let readyCase = try #require(lines.firstIndex { $0.hasPrefix("case .ready(") })
        let mount = lines[readyCase + 1]
        #expect(mount.hasPrefix("AppRootView(model: model)"))
        #expect(mount.contains(".app" + "Appearance()"), "the ready root no longer applies the app appearance")
        #expect(mount.contains(".analyticsConsent" + "Prompt(model)"))

        let modifier = try appFeatureSource("AppRootView+Appearance.swift")
        let body = try sourceDeclarationBody(named: "func body(content: Content)", in: modifier)
        #expect(body.contains(".preferredColorScheme(resolved" + "ColorScheme)"))
        #expect(body.contains(".environment(\\.appAppearance" + "Mode"))
    }

    // MARK: Z — device-level, for guests and every account

    @Test("a guest sets the appearance with no account-scoped object")
    func guestCanSetAppearanceWithoutAnAccount() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        // The device store the root holds: unprefixed, no account.
        let device = AppPreferences(defaults: defaults)
        device.themeMode = .dark

        #expect(defaults.string(forKey: AppPreferences.deviceThemeModeKey) == "dark")
        let themeKeys = defaults.dictionaryRepresentation().keys.filter { $0.localizedCaseInsensitiveContains("themeMode") }
        #expect(themeKeys == [AppPreferences.deviceThemeModeKey], "stored under \(themeKeys)")
        #expect(!AppPreferences.deviceThemeModeKey.hasPrefix("account."))

        // The guest Settings tab builds only GuestSettingsView, which holds no
        // account object; its Appearance control is the root's device binding.
        let guestCase = try guestSettingsCase()
        #expect(guestCase.contains("GuestSettings" + "View(onCreateAccount:"))
        let guestView = try settingsFeatureSource("GuestSettingsView.swift")
        #expect(guestView.contains("SettingsAppearance" + "Section()"))
        for needle in ["SettingsModel", "AppPreferences(", "AccountContext", "keyPrefix"] {
            #expect(!guestView.contains(needle), "guest Settings reaches \(needle)")
        }
        let section = try settingsFeatureSource("SettingsView+AppearanceSection.swift")
        #expect(section.contains("@Environment(\\.appAppearance" + "Mode) private var mode"))
    }

    @Test("the appearance is the same before sign-in, for every account and after sign-out")
    func appearanceSurvivesSignInAndSignOut() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // A guest picks Dark on the device.
        let device = AppPreferences(defaults: defaults)
        device.themeMode = .dark

        // Sign in as A: the account's own preferences see the device value.
        let accountA = AppPreferences(defaults: defaults, keyPrefix: "account.ns-a.")
        #expect(accountA.themeMode == .dark)
        accountA.readingTone = .gentle

        // Sign out, sign in as B, and as a guest: still the device value.
        let accountB = AppPreferences(defaults: defaults, keyPrefix: "account.ns-b.")
        #expect(accountB.themeMode == .dark)
        let guest = AppPreferences(defaults: defaults, keyPrefix: "guest.")
        #expect(guest.themeMode == .dark)

        // Erasing an account's namespace (every `account.<ns>.` key) leaves it.
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("account.") {
            defaults.removeObject(forKey: key)
        }
        #expect(AppAppearanceModifier(store: AppPreferences(defaults: defaults)).resolvedColorScheme == .dark)
        #expect(defaults.dictionaryRepresentation().keys.allSatisfy {
            !($0.hasPrefix("account.") && $0.contains("themeMode"))
        })
    }

    // MARK: K — guest Settings is a reduced Settings, not a wall

    @Test("guest Settings renders legal and About, and no account section")
    func guestSettingsRendersLegalAndAboutAndNoAccountSection() throws {
        let guestCase = try guestSettingsCase()
        #expect(guestCase.contains("GuestSettings" + "View(onCreateAccount: requireAuthClosure)"))
        #expect(!guestCase.contains("GuestTab" + "EmptyView"), "guest Settings is a sign-up wall again")
        #expect(!guestCase.contains("to access " + "settings"))

        let guestView = try settingsFeatureSource("GuestSettingsView.swift")
        let body = try sourceDeclarationBody(named: "public struct GuestSettingsView", in: guestView)
        for needle in ["LegalLinkRows()", "SettingsAboutSection()", "SettingsAppearanceSection()",
                       "Section(\"Privacy & Legal\")", "onCreateAccount"] {
            #expect(body.contains(needle), "guest Settings is missing \(needle)")
        }
        for needle in ["subscriptionSection", "readingSection", "downloadsSection", "capturesSection",
                       "syncSection", "analyticsConsent", "dataSection", "dangerZoneSection",
                       "signOutSection", "SettingsModel"] {
            #expect(!body.contains(needle), "guest Settings shows \(needle)")
        }
        // The playbook's §4 Settings row: guest Settings ships a create-account
        // row, Appearance, Privacy & Legal and About, in that order.
        let documented = ["guest-settings-create-account", "SettingsAppearanceSection()",
                          "Section(\"Privacy & Legal\")", "SettingsAboutSection()"]
        let positions = documented.compactMap { body.range(of: $0)?.lowerBound }
        #expect(positions.count == documented.count)
        #expect(positions == positions.sorted(), "guest Settings no longer ships its sections in the documented order")
        // The legal rows use the same constants signed-in Settings uses.
        let privacy = try settingsFeatureSource("SettingsView+PrivacySafetySection.swift")
        let legal = try sourceDeclarationBody(named: "struct LegalLinkRows", in: privacy)
        for constant in ["LegalURL.privacy", "LegalURL.terms", "LegalURL.refund", "LegalURL.dataRights"] {
            #expect(legal.contains(constant))
        }
        #expect(privacy.contains("LegalLinkRows()"), "signed-in Settings no longer shares the legal rows")
    }

    // MARK: M — the Accessibility control has a reader effect

    @Test("the line-spacing control changes the reader's appearance")
    func lineSpacingControlChangesReaderAppearance() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = AppPreferences(defaults: defaults, keyPrefix: "account.ns-a.")
        let control = SettingsAccessibilitySection.lineSpacingBinding(preferences)

        control.wrappedValue = .spacious
        #expect(ReadingAppearance(preferences: preferences).lineSpacing == 11)
        control.wrappedValue = .compact
        #expect(ReadingAppearance(preferences: preferences).lineSpacing == 2)
        control.wrappedValue = .normal
        #expect(ReadingAppearance(preferences: preferences).lineSpacing == 6)

        // The steps are the reader panel's own, so a choice here shows selected there.
        #expect(ReaderLineSpacingChoice.allCases.map(\.rawValue) == LineSpacingOption.allCases.map(\.value))
    }

    // MARK: Export leftovers (CR2-…-12, invariant 23)

    @Test("the ready root starts the once-per-launch export sweep, whoever is signed in")
    func readyRootStartsTheExportLeftoverSweep() throws {
        let lines = try appFeatureSource("ConfiguredAppRootView.swift")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
        let readyCase = try #require(lines.firstIndex { $0.hasPrefix("case .ready(") })
        let mount = lines[readyCase + 1]
        #expect(mount.hasPrefix("AppRootView(model: model)"))
        // On the root itself, not inside a signed-in branch: it runs for a
        // guest, a signed-out launch and every account alike.
        #expect(mount.contains(".exportLeftover" + "Sweep()"), "the ready root no longer sweeps leftover exports")

        let modifier = try appFeatureSource("AppRootView+Appearance.swift")
        let body = try sourceDeclarationBody(named: "func exportLeftoverSweep(", in: modifier)
        #expect(body.contains("sweep.startOnce()"))
        // The whole body, so a branch that never reaches the call cannot hide it.
        #expect(body == "{\ntask { sweep.startOnce() }\n}", "the sweep modifier no longer just starts the sweep")
        #expect(modifier.contains("_ sweep: SettingsExportLaunchSweep = .shared"))
    }

    @Test("ending the session scope releases its Settings model, which removes an unclosed export")
    func sessionScopeEndReleasesTheSettingsModel() async throws {
        let identity = try #require(SessionIdentity(
            subject: "export-scope-account",
            username: "Reader",
            email: nil,
            source: .cognitoUserPool
        ))
        let session = SessionManager(
            tokenStore: InMemoryTokenStore(tokens: StoredTokens(
                idToken: "id-export",
                accessToken: "access-export",
                refreshToken: "refresh-export",
                expiresAt: Date().addingTimeInterval(3_600)
            )),
            refresher: StubTokenRefresher(),
            hermeticIdentity: identity,
            hermeticSignOut: { true }
        )
        let model = makeTestAppModel(
            session: session,
            scopeBuilder: { SessionScope(context: $0) },
            sessionFeatureModelsBuilder: { scope, model in makeTestSessionFeatureModels(scope: scope, model: model) }
        )
        await model.reconcileCurrentSession()
        weak let settings = model.activeSessionFeatureModels?.settings
        #expect(settings != nil)

        await model.signOut()

        // `SettingsModel.deinit` is what removes the export
        // (`SettingsExportLifecycleTests.exportIsRemovedWhenTheSessionScopeEnds`);
        // this pins that the scope's end actually reaches it.
        #expect(settings == nil, "the ended scope's Settings model is still alive, so its export stays on disk")
    }

    // MARK: - Source helpers

    /// The `.settings` case of `guestTabContent(for:)`, up to the end of the switch.
    private func guestSettingsCase() throws -> String {
        let source = try appFeatureSource("AppRootView+TabContent.swift")
        let guest = try sourceDeclarationBody(named: "func guestTabContent(for tab: AppTab)", in: source)
        let start = try #require(guest.range(of: "case .settings:"))
        return String(guest[start.lowerBound...])
    }

    private func appFeatureSource(_ name: String) throws -> String {
        try strippedSource(packageRoot().appending(path: "Sources/AppFeature/\(name)"))
    }

    private func settingsFeatureSource(_ name: String) throws -> String {
        try strippedSource(
            packageRoot()
                .deletingLastPathComponent()
                .appending(path: "SettingsFeature/Sources/SettingsFeature/\(name)")
        )
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // AppFeatureTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // AppFeature
    }

    private func strippedSource(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("//") }
            .joined(separator: "\n")
    }

    private func sourceDeclarationBody(named: String, in source: String) throws -> String {
        let start = try #require(source.range(of: named), "no declaration \(named)")
        let open = try #require(source[start.upperBound...].firstIndex(of: "{"), "no body for \(named)")
        var depth = 0
        var index = open
        while index < source.endIndex {
            switch source[index] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 { return String(source[open...index]) }
            default: break
            }
            index = source.index(after: index)
        }
        Issue.record("unbalanced braces in \(named)")
        return ""
    }
}

/// Records that an observation fired (the `onChange` closure is `@Sendable`).
private final class ChangeFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    var value: Bool { lock.withLock { fired } }
    func set() { lock.withLock { fired = true } }
}
