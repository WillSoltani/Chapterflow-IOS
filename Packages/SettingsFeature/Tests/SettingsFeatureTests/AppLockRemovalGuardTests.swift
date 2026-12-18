// WP-LOCK-01 — the App Lock control that protected nothing, and the guard that
// keeps it from coming back.
//
// THE DEFECT, STATED FIRST.
//
// Settings shipped a "Security" section holding a Face ID / Touch ID toggle.
// Its getter and setter were a `UserDefaults` boolean and nothing else in the
// app ever read that boolean: no coordinator, no scene-phase handler, no
// privacy cover. A user who switched it on was told their reading was protected
// and it was not — the app opened straight into the library after background,
// relaunch and app-switcher, exactly as it did with the switch off.
//
// D2-APP-LOCK resolves it by removing the control now. A real App Lock is a
// post-launch feature and is specified, as a deferral rather than a loss, in
// `docs/ios/SECURITY-PRIVACY-AUDIT.md` § "Deferred: App Lock".
//
// WHAT THIS SUITE ENFORCES.
//
// Two things. First, the invariant, in the only form a package test can hold
// it: Settings may offer a biometric-lock affordance exactly when the app
// composes something that performs the lock. Today it offers none and composes
// none, so the invariant holds — and when a real coordinator is wired the same
// guard goes quiet and lets the control return. It forbids the lie, not the
// feature.
//
// Second, the flag readers of the shipped build already hold. Settings source
// may only ever DELETE `appLockEnabled`, never read or write it, and the
// deletion runs on the live composition path rather than in a helper nobody
// calls. `SettingsModel.purgeLegacyAppLockPreference` says why deleting beats
// leaving it inert.
//
// WHAT IT CANNOT SEE, STATED BECAUSE IT IS EASY TO OVERREAD.
//
// The evidence is a literal scan of `.swift` files under a closed list of
// roots, so it is complete only with respect to that derivation. It matches
// text in comments and string literals; an affordance or a coordinator spelled
// a way the closed pattern list does not match is invisible to it; and it
// proves nothing about runtime behaviour — only about what the source composes.
// `scanIsNotVacuous` fails if a root ever stops resolving, because a scan that
// read no files would otherwise pass every other assertion here for free.

import Foundation
import Testing
@testable import SettingsFeature
import AuthKit
import CoreKit
import Persistence

// MARK: - Derivation

enum AppLockScan {

    struct Site: CustomStringConvertible, Sendable {
        let path: String
        let line: Int
        let text: String

        var description: String {
            "\(path):\(line) — \(text.trimmingCharacters(in: .whitespaces))"
        }
    }

    enum ScanError: Error, CustomStringConvertible {
        case noRepositoryRoot
        case rootReadNothing(String)

        var description: String {
            switch self {
            case .noRepositoryRoot:
                return "repository root not found from #filePath — the scan cannot measure"
            case let .rootReadNothing(root):
                return "\(root) yielded no Swift source — the scan cannot measure"
            }
        }
    }

    /// The defaults key the removed control wrote.
    static let legacyDefaultsKey = "appLockEnabled"

    /// The only spelling under which the legacy key may still appear: a removal.
    static let permittedLegacyKeyUse = "removeObject(forKey:"

    /// Literals that render a biometric-lock affordance. A closed list.
    static let affordanceLiterals = ["Face ID", "Touch ID", "faceid"]

    /// Constructing something that can perform the lock: the residue class that
    /// exists today, and the coordinator the post-launch package prescribes
    /// (`docs/ios/SECURITY-PRIVACY-AUDIT.md` §9). A closed list — a coordinator
    /// under a third name must be added here in the same commit that wires it,
    /// or this guard will keep failing a control that is now honest.
    static let coordinatorConstructions = ["AppLockManager(", "AppLockCoordinator("]

    /// Where a Settings affordance can be declared.
    static let settingsSourceRoot = "Packages/SettingsFeature/Sources"

    /// Where the app composes what it runs: the composition layer and the host.
    static let compositionRoots = ["Packages/AppFeature/Sources", "ChapterFlow"]

    static let repositoryRoot: URL? = {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        let marker = url.appendingPathComponent("ChapterFlow.xcodeproj")
        return FileManager.default.fileExists(atPath: marker.path) ? url : nil
    }()

    /// Every line of every `.swift` file under `relativeRoot`, addressed.
    static func lines(under relativeRoot: String) throws -> [Site] {
        guard let root = repositoryRoot else { throw ScanError.noRepositoryRoot }
        let base = root.appendingPathComponent(relativeRoot)
        guard let walker = FileManager.default.enumerator(atPath: base.path) else {
            throw ScanError.rootReadNothing(relativeRoot)
        }
        var sites: [Site] = []
        for case let relative as String in walker where relative.hasSuffix(".swift") {
            guard !relative.hasPrefix(".build/"), !relative.contains("/.build/") else { continue }
            let url = base.appendingPathComponent(relative)
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            for (index, line) in text.components(separatedBy: .newlines).enumerated() {
                sites.append(Site(path: "\(relativeRoot)/\(relative)", line: index + 1, text: line))
            }
        }
        guard !sites.isEmpty else { throw ScanError.rootReadNothing(relativeRoot) }
        return sites
    }

    /// Lines under Settings that mention the legacy defaults key at all.
    static func legacyKeySites() throws -> [Site] {
        try lines(under: settingsSourceRoot).filter { $0.text.contains(legacyDefaultsKey) }
    }

    /// Lines under Settings that render a biometric-lock affordance.
    static func affordanceSites() throws -> [Site] {
        try lines(under: settingsSourceRoot).filter { site in
            affordanceLiterals.contains { site.text.contains($0) }
        }
    }

    /// Places the running app composes something that can perform the lock.
    static func enforcementSites() throws -> [Site] {
        try compositionRoots.flatMap { root in
            try lines(under: root).filter { site in
                coordinatorConstructions.contains { site.text.contains($0) }
            }
        }
    }
}

private enum AppLockFixtureError: Error {
    case invalidConfiguration
}

// MARK: - Guards

@Suite("Settings — App Lock removal (WP-LOCK-01)")
struct AppLockRemovalGuardTests {

    /// A scan that reads nothing passes every filter below without measuring
    /// anything. This is the assertion that refuses that vacuous pass.
    @Test("the scan reads real source — a vacuous pass is refused")
    func scanIsNotVacuous() throws {
        let settings = try AppLockScan.lines(under: AppLockScan.settingsSourceRoot)
        #expect(
            settings.count >= 500,
            "read \(settings.count) lines of SettingsFeature source — the scan is not reading the tree"
        )
        for root in AppLockScan.compositionRoots {
            let count = try AppLockScan.lines(under: root).count
            #expect(count >= 100, "read \(count) lines under \(root) — the scan is not reading the tree")
        }
    }

    /// The invariant. It is satisfied by removing the control (today) or by
    /// wiring a coordinator that performs the lock (post-launch); it is
    /// violated only by a control that claims what nothing performs.
    @Test("Settings offers a biometric-lock affordance only when the app composes one")
    func affordanceFollowsEnforcement() throws {
        let affordances = try AppLockScan.affordanceSites()
        let enforcement = try AppLockScan.enforcementSites()
        #expect(
            affordances.isEmpty || !enforcement.isEmpty,
            """
            Settings renders \(affordances.count) biometric-lock affordance(s) while the app \
            composes \(enforcement.count) coordinator(s) that could perform the lock. A control \
            that appears to protect the reader must actually protect them (AGENTS §14). Either \
            remove the affordance or wire the enforcement; do not ship the claim alone.
            \(affordances.map(\.description).joined(separator: "\n"))
            """
        )
    }

    /// Users of the shipped build have the flag on disk. Settings may delete
    /// it; it may never read it back, because the decision it records was made
    /// about a protection that did not exist.
    @Test("the legacy defaults flag is only ever removed, never read or written")
    func legacyFlagIsOnlyRemoved() throws {
        let sites = try AppLockScan.legacyKeySites()
        let reads = sites.filter { !$0.text.contains(AppLockScan.permittedLegacyKeyUse) }
        #expect(
            reads.isEmpty,
            """
            \(reads.count) site(s) read or write "\(AppLockScan.legacyDefaultsKey)". That boolean \
            records a consent the app never honoured; the only honest use of it is deletion.
            \(reads.map(\.description).joined(separator: "\n"))
            """
        )
    }

    // MARK: - The flag already on disk

    /// A reader of the shipped build may hold `appLockEnabled = true`. The
    /// decision it records was made about a protection that never ran, so it is
    /// deleted by `SettingsModel.purgeLegacyAppLockPreference`. Wave 5 removed
    /// AppLockManager. The purge prevents the legacy flag carrying a choice
    /// forward to a future App Lock feature.
    @Test("the purge deletes the flag a shipped build left behind")
    @MainActor
    func purgeDeletesTheLegacyFlag() throws {
        let suiteName = "test.applock.purge.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }

        defaults.set(true, forKey: AppLockScan.legacyDefaultsKey)
        #expect(
            defaults.object(forKey: AppLockScan.legacyDefaultsKey) != nil,
            "the fixture must start from the state this exists for"
        )

        SettingsModel.purgeLegacyAppLockPreference(in: defaults)

        #expect(
            defaults.object(forKey: AppLockScan.legacyDefaultsKey) == nil,
            "the flag survived the purge"
        )
    }

    /// The purge is only honest if it runs. The composition root builds exactly
    /// one `SettingsModel` per authenticated session scope, so constructing one
    /// is the production path — this asserts the deletion happens there, not
    /// only when a test calls the helper directly.
    @Test("composing Settings purges the flag, on the live path and not on demand")
    @MainActor
    func composingSettingsPurgesTheLegacyFlag() throws {
        let key = AppLockScan.legacyDefaultsKey
        let previous = UserDefaults.standard.object(forKey: key)
        defer {
            if let previous {
                UserDefaults.standard.set(previous, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        UserDefaults.standard.set(true, forKey: key)

        _ = try Self.makeModel()

        #expect(
            UserDefaults.standard.object(forKey: key) == nil,
            "SettingsModel.init did not delete the flag the removed control wrote"
        )
    }

    // MARK: - Fixture

    @MainActor
    private static func makeModel() throws -> SettingsModel {
        let identity = try #require(SessionIdentity(
            subject: "applock-guard-account",
            username: "applock-guard-reader",
            email: "applock-guard@example.test",
            source: .hermeticUITest
        ))
        let config = AppConfig(
            apiBaseURL: "https://api.chapterflow.test",
            cognitoRegion: "us-east-1",
            cognitoUserPoolID: "us-east-1_ChapterFlowTests",
            cognitoClientID: "ChapterFlowAppLockTests1234567890",
            cognitoDomain: "chapterflow-tests.auth.us-east-1.amazoncognito.com"
        )
        guard case let .valid(validated) = config.validate() else {
            throw AppLockFixtureError.invalidConfiguration
        }
        return SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(
                defaults: UserDefaults(suiteName: "test.applock.\(UUID().uuidString)")
            ),
            onSignOut: {},
            accountContext: AccountContext(identity: identity, config: validated)
        )
    }
}
