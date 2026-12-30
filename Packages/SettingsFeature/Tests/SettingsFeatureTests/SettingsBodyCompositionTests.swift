import CoreKit
import Foundation
import os
@testable import Persistence
import Testing
@testable import SettingsFeature

// MARK: - SettingsBodyCompositionTests

/// That the Settings form actually MOUNTS the sections whose rows are the only
/// route to a surface.
///
/// The captures row was red-teamed by unwiring it, and two of its three links
/// held: `CaptureEntryPointTests` pins the shell passing `onShowCaptures:`, and
/// `SettingsRenderGuardTests` pins `offersCaptures(hasHandler:)` and the
/// handler reaching the host. The third link had nothing on it. Deleting the
/// single line `capturesSection` from `SettingsView.body` removes the only
/// durable route to the captures screen — leaving it reachable from a banner
/// that fades after five seconds — and every lane in the repository stays
/// green: no test reads `SettingsView.swift`, `offersCaptures`, `capturesBadge`
/// and the row's handler are all exercised on a `SettingsView` value without
/// going through `body`, and the render guard only asserts that a bitmap came
/// out, which it does with or without the section.
///
/// `privacyLegalSection` is asserted beside it because it carries
/// `blockedPeopleRow`, the app's one Unblock control (WP-SAFE-02 round 4), and
/// it had the identical gap — so the precedent did not close this one.
///
/// Read from source rather than rendered: `body` is opaque, the sections are
/// `ViewBuilder` properties, and the `SettingsView` the shell really builds
/// needs a graph-backed session scope this lane cannot construct
/// deterministically. The needles are assembled at runtime so the guard cannot
/// match its own explanation, and comment lines are stripped from the source so
/// it cannot match a comment.
@Suite("Settings body composition")
struct SettingsBodyCompositionTests {

    @Test("the Settings form mounts the sections that are the only route to their surface")
    func bodyMountsTheRoutedSections() throws {
        let body = try settingsFormBody()
        let captures = "captures" + "Section"
        let privacy = "privacyLegal" + "Section"

        #expect(
            body.contains(captures),
            """
            SettingsView.body no longer mounts the captures section — the captures screen is \
            reachable only from a banner that fades, which is the state WP-EXT-02 exists to end.
            """
        )
        #expect(
            body.contains(privacy),
            """
            SettingsView.body no longer mounts the privacy & safety section — the app's only \
            Unblock control goes with it.
            """
        )
    }

    /// The guard is only worth having if it actually reads the form. If the
    /// extracted region is empty or does not contain the sections that were
    /// never in question, the needles above prove nothing.
    @Test("the guard reads the real form body")
    func theGuardReadsTheForm() throws {
        let body = try settingsFormBody()

        #expect(body.contains("Form {"))
        #expect(body.contains("account" + "Section"))
        #expect(body.contains("danger" + "ZoneSection"))
    }

    /// CR2-…-09 / OD-15, red-team A: the signed-in Privacy section carries the one
    /// analytics toggle, and the toggle is bound to this account's consent — its
    /// displayed value is the server-confirmed one, and flipping it runs the
    /// consent loop, never a bare local write.
    @Test("the Privacy section mounts the analytics toggle, bound to the account's consent")
    func settingsPrivacySectionBindsTheAnalyticsToggle() throws {
        let file = try settingsSource("SettingsView+PrivacySafetySection.swift")
        let section = try declarationBody(named: "var privacyLegal" + "Section", in: file)
        #expect(
            section.contains("analyticsConsent" + "Row"),
            "the Privacy section no longer mounts the analytics consent row"
        )

        let row = try declarationBody(named: "var analyticsConsent" + "Row", in: file)
        #expect(row.contains("Toggle" + "("), "the analytics consent row has no toggle")
        #expect(
            row.contains("analyticsParticipation" + "Confirmed"),
            "the toggle must display the server-confirmed value, never the target"
        )
        #expect(
            row.contains("setAnalytics" + "Consent("),
            "flipping the toggle must run the consent loop"
        )
        #expect(row.contains("ChapterFlow account"), "the copy must say the choice applies to the account")
    }

    /// CL-170 / OD-18, red-team L: signed-in Settings mounts a Support section
    /// and an Accessibility section.
    @Test("the Settings form mounts the Support and Accessibility sections")
    func bodyMountsSupportAndAccessibility() throws {
        let body = try settingsFormBody()
        #expect(body.contains("support" + "Section"), "SettingsView.body no longer mounts the Support section")
        #expect(
            body.contains("accessibility" + "Section"),
            "SettingsView.body no longer mounts the Accessibility section"
        )
    }

    /// OD-18 / CL-171, invariant 35: the signed-in form shows the one Appearance
    /// control, the same section guest Settings shows.
    @Test("the Settings form mounts the Appearance section")
    func bodyMountsTheAppearanceSection() throws {
        let body = try settingsFormBody()
        #expect(body.contains("appearance" + "Section"), "SettingsView.body no longer mounts the Appearance section")
        let section = try declarationBody(
            named: "var appearance" + "Section",
            in: try settingsSource("SettingsView+AppearanceSection.swift")
        )
        #expect(section.contains("SettingsAppearance" + "Section()"))
    }

    /// The playbook's §4 Settings row says signed-in Settings ships its
    /// sections in this order. The form's top-level section lines, read in
    /// order, are exactly that list: a swapped, added or dropped section fails.
    @Test("the Settings form mounts its sections in the documented order")
    func bodyMountsTheSectionsInTheDocumentedOrder() throws {
        let mounted = try settingsFormBody()
            .components(separatedBy: .newlines)
            .filter { $0.wholeMatch(of: /[a-z][A-Za-z]*Section/) != nil }
        let documented = [
            "account", "subscription", "appearance", "reading", "push", "downloads", "captures", "sync",
            "privacyLegal", "accessibility", "data", "support", "about", "dangerZone", "signOut"
        ].map { $0 + "Section" }
        #expect(mounted == documented, "SettingsView.body no longer mounts the sections in the documented order")
    }

    /// The Notifications section is the way back for a reader iOS was never asked
    /// for: it offers the button from the delivery summary, only while the
    /// permission is open, and asks through the session's notification model.
    @Test("the Notifications section offers Turn On Notifications only while the permission is open")
    func pushSectionOffersTurnOn() throws {
        let open = SettingsView(isPro: false, pushStatus: .notDetermined, pushRegistrationState: .permissionMissing)
        #expect(open.pushDeliverySummary(.notDetermined).showsTurnOn)
        #expect(!open.pushDeliverySummary(.denied).showsTurnOn)
        #expect(!open.pushDeliverySummary(.authorized).showsTurnOn)

        let section = try declarationBody(
            named: "var push" + "Section",
            in: try settingsSource("SettingsView+PushSection.swift")
        )
        // A reader who allowed notifications in iOS Settings still has the account's
        // switch off: the section reads that switch, and unknown stays unknown.
        let summary = try declarationBody(
            named: "func pushDelivery" + "Summary",
            in: try settingsSource("SettingsView+PushSection.swift")
        )
        #expect(summary.contains("accountPush: notificationSettingsModel?.accountPush" + "Switch ?? .unknown"))
        let row = try declarationBody(named: "if summary.shows" + "TurnOn", in: section)
        #expect(row.contains("await model.request" + "Permission()"), "the button does not ask iOS")
        #expect(row.contains("Label(\"Turn On Notifications\""))
        #expect(row.contains(".cfTap" + "Target()"))
        #expect(row.contains(".accessibilityLabel(\"Turn On Notifications\")"))
    }

    /// CR2-…-12, red-team P: an export failure is rendered in Settings, in the
    /// Data section where the export was asked for.
    @Test("an export failure is rendered in the Data section")
    func anExportFailureIsRendered() throws {
        let section = try declarationBody(
            named: "var data" + "Section",
            in: try settingsSource("SettingsView.swift")
        )
        #expect(section.contains("model.export" + "Failure"), "the Data section does not read the export failure")
        #expect(section.contains("exportFailure" + "Row("), "the Data section does not draw the export failure")
    }
}

// MARK: - Helpers

private struct MissingSourceRegion: Error, CustomStringConvertible {
    let what: String
    var description: String { "SettingsFeature source: could not find \(what)" }
}

/// The body of `SettingsView`, from its declaration to the navigation title
/// that closes the `Form`, with comment lines stripped.
private func settingsFormBody() throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // SettingsFeatureTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // SettingsFeature (package root)
        .appending(path: "Sources/SettingsFeature/SettingsView.swift")
    let source = try String(contentsOf: url, encoding: .utf8)
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.hasPrefix("//") }
        .joined(separator: "\n")
    guard let start = source.range(of: "public var body: some View {")?.upperBound else {
        throw MissingSourceRegion(what: "the body declaration")
    }
    guard let end = source.range(of: ".navigationTitle(\"Settings\")", range: start..<source.endIndex)?.lowerBound
    else {
        throw MissingSourceRegion(what: "the end of the form")
    }
    return String(source[start..<end])
}

/// One SettingsFeature source file, with comment lines stripped.
func settingsSource(_ name: String) throws -> String {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // SettingsFeatureTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // SettingsFeature (package root)
        .appending(path: "Sources/SettingsFeature/\(name)")
    return try String(contentsOf: url, encoding: .utf8)
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.hasPrefix("//") }
        .joined(separator: "\n")
}

/// The braced body of the first declaration whose text starts with `named`,
/// matched brace for brace so a nested block cannot end it early.
func declarationBody(named: String, in source: String) throws -> String {
    guard let start = source.range(of: named) else {
        throw MissingSourceRegion(what: "the declaration `\(named)`")
    }
    guard let open = source[start.upperBound...].firstIndex(of: "{") else {
        throw MissingSourceRegion(what: "the body of `\(named)`")
    }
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
    throw MissingSourceRegion(what: "the end of `\(named)`")
}

// MARK: - Export file lifecycle (CR2-…-12, invariant 23)

/// The export file is personal data: it goes when the share sheet closes
/// (`SettingsSurfaceTests.exportFileIsRemovedAfterSharing`), when the session
/// scope that wrote it ends, and, if the process ended first, at the next
/// launch whichever account (or none) is signed in. Every test uses its own
/// temporary accounts root, never the host's production one.
@MainActor
@Suite("Settings — export file lifecycle")
struct SettingsExportLifecycleTests {

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory.appending(path: "settings-export-life-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func makeExportModel(_ root: URL) throws -> SettingsModel {
        SettingsModel(
            repository: FakeSettingsRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.settings.export.\(UUID().uuidString)")),
            onSignOut: {},
            accountContext: try makeDeletionAccountContext(accountID: "settings-export-life-account"),
            exportAccountsRoot: root
        )
    }

    /// Writes `<root>/<namespace>/<directory>/<name>` last modified at `written`.
    private func plantExport(
        _ root: URL,
        namespace: String,
        directory: String = SettingsExportStore.directoryName,
        name: String = "chapterflow-export-2026-01-01.json",
        written: Date
    ) throws -> URL {
        let folder = root.appending(path: namespace, directoryHint: .isDirectory)
            .appending(path: directory, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: name, directoryHint: .notDirectory)
        try Data("{}".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: url.path)
        return url
    }

    @Test("leftover exports go at the next launch, for every account, with nobody signed in")
    func leftoverExportsGoAtTheNextLaunchWhoeverIsSignedIn() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let launch = Date()
        let earlier = launch.addingTimeInterval(-3_600)
        // Two accounts' leftovers from an earlier launch. Neither account is
        // signed in: no SettingsModel is built in this test.
        let accountA = try plantExport(root, namespace: "account-a", written: earlier)
        let accountB = try plantExport(root, namespace: "account-b", name: "chapterflow-export-2026-01-02.json", written: earlier)
        // What the sweep must never touch: another file in an Export directory,
        // an export-named file outside one, and a file this launch wrote.
        let notes = try plantExport(root, namespace: "account-a", name: "notes.json", written: earlier)
        let elsewhere = try plantExport(root, namespace: "account-a", directory: "Downloads", written: earlier)
        let current = try plantExport(root, namespace: "account-b", name: "chapterflow-export-2026-10-22.json", written: launch.addingTimeInterval(1))

        let sweep = SettingsExportLaunchSweep(accountsRoot: root)
        let removed = await sweep.start(cutoff: launch, onMainThread: nil)?.value

        #expect(removed == 2)
        #expect(!FileManager.default.fileExists(atPath: accountA.path), "account A's leftover survived the launch")
        #expect(!FileManager.default.fileExists(atPath: accountB.path), "account B's leftover survived the launch")
        #expect(FileManager.default.fileExists(atPath: notes.path))
        #expect(FileManager.default.fileExists(atPath: elsewhere.path))
        #expect(FileManager.default.fileExists(atPath: current.path), "the sweep removed a file this launch wrote")
    }

    @Test("the launch sweep runs once per launch, off the main actor")
    func launchSweepRunsOncePerLaunchOffTheMainActor() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try plantExport(root, namespace: "account-a", written: Date().addingTimeInterval(-3_600))
        let sweep = SettingsExportLaunchSweep(accountsRoot: root)
        let ranOnMain = OSAllocatedUnfairLock<Bool?>(initialState: nil)

        let task = sweep.start(cutoff: Date(), onMainThread: { onMain in ranOnMain.withLock { $0 = onMain } })
        #expect(task != nil, "the first call did not start the sweep")
        _ = await task?.value
        #expect(ranOnMain.withLock { $0 } == false, "the sweep did its file I/O on the main thread")
        #expect(!FileManager.default.fileExists(atPath: first.path))

        // Once per launch: a later call (the ready root appearing again) sweeps nothing.
        let second = try plantExport(root, namespace: "account-a", written: Date().addingTimeInterval(-3_600))
        #expect(sweep.startOnce() == nil)
        #expect(FileManager.default.fileExists(atPath: second.path))
    }

    @Test("an export nobody closed is removed when its session scope releases the model")
    func exportIsRemovedWhenTheSessionScopeEnds() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var model: SettingsModel? = try makeExportModel(root)
        await model?.requestExport()
        let url = try #require(model?.exportFile).url
        #expect(FileManager.default.fileExists(atPath: url.path))
        weak let released = model

        model = nil

        #expect(released == nil, "the test still holds the model")
        #expect(!FileManager.default.fileExists(atPath: url.path), "the scope ended and the export stayed on disk")
    }

    /// The production entry point: `startOnce()` cuts off at the moment it is
    /// called, so an earlier launch's file goes and a file written after it stays.
    @Test("startOnce sweeps what was written before it was called and keeps what came after")
    func startOnceSweepsEarlierFilesAndKeepsLaterOnes() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let leftover = try plantExport(root, namespace: "account-a", written: Date().addingTimeInterval(-3_600))
        let later = try plantExport(
            root,
            namespace: "account-b",
            name: "chapterflow-export-2026-10-23.json",
            written: Date().addingTimeInterval(3_600)
        )
        let sweep = SettingsExportLaunchSweep(accountsRoot: root)

        let task = try #require(sweep.startOnce(), "the first startOnce() did not start the sweep")
        let removed = await task.value

        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: leftover.path), "startOnce() left an earlier launch's export")
        #expect(FileManager.default.fileExists(atPath: later.path), "startOnce() removed a file written after it")
    }

    /// A file whose age cannot be read is personal data nobody is known to be
    /// sharing: the sweep removes it. A file that carries the export prefix but
    /// is not `.json` is not an export: the sweep keeps it.
    @Test("the sweep removes a file of unreadable age and keeps an export-named file that is not JSON")
    func sweepRemovesUnknownAgeAndKeepsNonJSON() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cutoff = Date()
        // Written after the cutoff, so only an unreadable age can make it go.
        let unknownAge = try plantExport(root, namespace: "account-a", written: cutoff.addingTimeInterval(3_600))
        let notJSON = try plantExport(
            root,
            namespace: "account-a",
            name: "chapterflow-export-2026-01-01.txt",
            written: cutoff.addingTimeInterval(-3_600)
        )

        let removed = SettingsExportStore.removeLeftovers(accountsRoot: root, writtenBefore: cutoff) { file in
            file.lastPathComponent == unknownAge.lastPathComponent ? nil : SettingsExportStore.lastWritten(file)
        }

        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: unknownAge.path), "the sweep kept an export of unknown age")
        #expect(FileManager.default.fileExists(atPath: notJSON.path), "the sweep removed a file that is not a JSON export")
    }

    /// Without an injected root the sweep and the writer use the root every
    /// account-owned store lives under, the same one Persistence opens.
    @Test("the production export root is the Persistence accounts root")
    func productionRootIsThePersistenceAccountsRoot() throws {
        let exportRoot = try #require(SettingsExportStore.productionAccountsRoot())
        let persistenceRoot = try DefaultAccountPersistenceLoader.productionAccountsRoot()
        #expect(exportRoot.standardizedFileURL.path == persistenceRoot.standardizedFileURL.path)
    }

    /// An export nobody closed is no longer offered once a different one is
    /// held, so taking custody of the new file removes the earlier one.
    @Test("holding a new export removes the earlier unclosed one, and holding the same one keeps it")
    func holdingANewExportRemovesTheEarlierOne() throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let earlier = try plantExport(root, namespace: "account-a", written: Date())
        let newer = try plantExport(root, namespace: "account-a", name: "chapterflow-export-2026-01-02.json", written: Date())
        let custody = SettingsExportCustody()

        custody.hold(earlier)
        custody.hold(earlier)
        #expect(FileManager.default.fileExists(atPath: earlier.path), "holding the same file again removed it")

        custody.hold(newer)

        #expect(!FileManager.default.fileExists(atPath: earlier.path), "the earlier unclosed export stayed on disk")
        #expect(FileManager.default.fileExists(atPath: newer.path))
        #expect(custody.heldURL == newer)
    }

    /// The session ends while the export is fetched and written: nobody will
    /// share the file, so it is removed at once and never offered.
    @Test("an export written after its session ended is removed and never offered")
    func exportWrittenAfterTheSessionEndedIsRemoved() async throws {
        let root = temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let permit = SessionWorkPermit()
        let context = try makeDeletionAccountContext(accountID: "settings-export-life-account")
        let model = SettingsModel(
            repository: SessionEndingExportRepository(permit: permit),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "test.settings.export.\(UUID().uuidString)")),
            onSignOut: {},
            accountContext: context,
            workPermit: permit,
            exportAccountsRoot: root
        )

        await model.requestExport()

        let directory = try #require(SettingsExportStore.directory(accountsRoot: root, namespace: context.storageNamespace))
        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        withExtendedLifetime(model) {
            #expect(model.exportFile == nil, "an export was offered after its session ended")
            #expect(model.exportCustody.heldURL == nil)
            #expect(left.isEmpty, "the export written after the session ended stayed on disk: \(left)")
        }
    }
}

/// Ends the session (invalidates its work permit) while the export is in
/// flight, then returns the bytes, so the model writes a file nobody will share.
private struct SessionEndingExportRepository: SettingsRepository {
    let permit: SessionWorkPermit

    func exportData() async throws -> Data {
        permit.invalidate()
        return Data("{}".utf8)
    }

    func deactivateAccount() async throws {}

    func deleteAccount() async throws {}
}
