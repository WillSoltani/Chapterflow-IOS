import Foundation
import Testing
@testable import Persistence

// V5-02 (CL-029 implementation; OWNER_DECISIONS §O O10 addendum, "yes, purge
// them"): an account's erasure purges the UNATTRIBUTED captures staged inside
// that account's capture session windows, and nothing else unattributed.
//
// The windows are written at fixed instants through the record's own seam, and
// every purge here runs on a fixed clock, so each boundary is exact: a window
// includes both ends, an open window ends at the purge's time, and nothing is
// widened for clock skew.

private let windowA = AccountFingerprint.of(accountSubject: erasedAccountSubject)
private let windowB = AccountFingerprint.of(accountSubject: "account-b")
private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

private func at(_ seconds: Double) -> Date { epoch.addingTimeInterval(seconds) }

private func row(_ text: String, at seconds: Double, _ attribution: CaptureAttribution) -> PendingExtensionItem {
    PendingExtensionItem(kind: .text, text: text, createdAt: at(seconds), attribution: attribution)
}

private let unattributed = CaptureAttribution.unattributed(.noPublishedIdentity)

private struct BoundaryCase {
    let text: String
    let seconds: Double
    let survives: Bool
}

@MainActor
private func purge(_ group: HermeticAppGroup, at seconds: Double) -> AppGroupAccountPurge {
    let now = at(seconds)
    return AppGroupAccountPurge(
        sharedState: group.writer, staging: group.suite, containerRoot: group.containerRoot,
        widgets: group.widgets, now: { now }
    )
}

@MainActor
private func texts(_ group: HermeticAppGroup) -> Set<String> { Set(group.outbox.readAll().map(\.text)) }

@Suite("Capture session windows — erasure purge (V5-02)")
@MainActor
struct CaptureSessionWindowPurgeTests {

    @Test("an unattributed capture staged inside the erased account's window is purged")
    func unattributedRowInsideErasedWindowIsPurged() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        // A's session opens at 0; a scope failure clears the key under the
        // still-valid session, so the extension stages unattributed at 50.
        let identity = SharedCaptureIdentityStore(suiteName: group.suiteName, now: { at(0) })
        #expect(identity.publish(accountSubject: erasedAccountSubject))
        #expect(identity.clear())
        group.outbox.write(row("staged inside A's session", at: 50, unattributed))
        #expect(identity.publish(accountSubject: erasedAccountSubject))

        let outcome = await purge(group, at: 100).purge(accountFingerprint: windowA, storageNamespace: "v5-02-in")

        #expect(!texts(group).contains("staged inside A's session"))
        #expect(outcome.erased.contains(.appGroupExtensionStaging))
        #expect(outcome.unattributedCaptureResidue == 0)
    }

    @Test("an unattributed capture outside every window survives and is disclosed as residue")
    func rowOutsideEveryWindowSurvivesAndIsDisclosed() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        #expect(CaptureSessionWindows.open(for: windowA, at: at(100), in: group.suite))
        #expect(CaptureSessionWindows.closeAll(at: at(200), in: group.suite))
        group.outbox.write(row("before A's session", at: 50, unattributed))
        group.outbox.write(row("during A's session", at: 150, unattributed))
        group.outbox.write(row("after A's session", at: 250, .unattributed(.legacyUnstamped)))

        let outcome = await purge(group, at: 300).purge(accountFingerprint: windowA, storageNamespace: "v5-02-out")

        #expect(texts(group) == ["before A's session", "after A's session"])
        #expect(outcome.unattributedCaptureResidue == 2)
        #expect(!AccountErasureReceipt(
            erased: AccountLocalStore.allCases, failed: [], unattributedCaptureResidue: outcome.unattributedCaptureResidue
        ).isComplete)
    }

    @Test("an unattributed capture inside another account's window survives, as does that account's row")
    func rowInsideAnotherAccountsWindowSurvives() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        // A's session 0-100, then B's from 100 (a publish for B closes A's).
        #expect(CaptureSessionWindows.open(for: windowA, at: at(0), in: group.suite))
        #expect(CaptureSessionWindows.open(for: windowB, at: at(100), in: group.suite))
        group.outbox.write(row("inside A's window", at: 40, unattributed))
        group.outbox.write(row("inside B's window", at: 150, unattributed))
        group.outbox.write(row("B's own, inside A's window", at: 40, .account(fingerprint: windowB)))

        _ = await purge(group, at: 200).purge(accountFingerprint: windowA, storageNamespace: "v5-02-other")

        #expect(texts(group) == ["inside B's window", "B's own, inside A's window"])
    }

    @Test("a capture inside the erased account's window AND another account's survives and is counted as residue")
    func rowInsideOverlappingWindowsSurvivesAsResidue() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        // A's first session 0-1800. The clock is set back: B opens at 600 and
        // stays open until A signs in again at 2000, which closes B there. A
        // publish closes the previous window at the instant it opens the next,
        // so 2000 is inside both A's second window and B's.
        #expect(CaptureSessionWindows.open(for: windowA, at: at(0), in: group.suite))
        #expect(CaptureSessionWindows.closeAll(at: at(1800), in: group.suite))
        #expect(CaptureSessionWindows.open(for: windowB, at: at(600), in: group.suite))
        #expect(CaptureSessionWindows.open(for: windowA, at: at(2000), in: group.suite))
        group.outbox.write(row("inside A's window only", at: 300, unattributed))
        group.outbox.write(row("inside A's and B's (clock moved back)", at: 1200, unattributed))
        group.outbox.write(row("at the instant B closed and A opened", at: 2000, unattributed))
        group.outbox.write(row("inside A's second window only", at: 2050, unattributed))
        let windows = try #require(CaptureSessionWindows.read(in: group.suite))
        let staged = try #require(group.suite.data(forKey: ExtensionOutbox.outboxKey))

        let outcome = await purge(group, at: 2100).purge(accountFingerprint: windowA, storageNamespace: "v5-02-overlap")

        let shared: Set = ["inside A's and B's (clock moved back)", "at the instant B closed and A opened"]
        #expect(texts(group) == shared)
        #expect(outcome.erased.contains(.appGroupExtensionStaging))
        #expect(outcome.unattributedCaptureResidue == 2)

        // The outbox's own seam answers the same: it takes the same two rows.
        group.suite.set(staged, forKey: ExtensionOutbox.outboxKey)
        #expect(group.outbox.purgeRows(attributedTo: windowA, sessionWindows: windows, at: at(2100)) == .purged)
        #expect(texts(group) == shared)
    }

    @Test("both ends of a window are inside, nothing beyond them is, and an open window ends at the purge")
    func windowBoundariesAreExactAndNeverWidened() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        #expect(CaptureSessionWindows.open(for: windowA, at: at(100), in: group.suite))
        #expect(CaptureSessionWindows.closeAll(at: at(200), in: group.suite))
        #expect(CaptureSessionWindows.open(for: windowA, at: at(300), in: group.suite))
        let cases: [BoundaryCase] = [
            BoundaryCase(text: "a millisecond before it opened", seconds: 99.999, survives: true),
            BoundaryCase(text: "at the instant it opened", seconds: 100, survives: false),
            BoundaryCase(text: "at the instant it closed", seconds: 200, survives: false),
            BoundaryCase(text: "a millisecond after it closed", seconds: 200.001, survives: true),
            BoundaryCase(text: "inside the open window", seconds: 350, survives: false),
            BoundaryCase(text: "at the purge's own instant", seconds: 400, survives: false),
            BoundaryCase(text: "after the purge's instant (a skewed clock)", seconds: 400.001, survives: true),
        ]
        for item in cases { group.outbox.write(row(item.text, at: item.seconds, unattributed)) }

        _ = await purge(group, at: 400).purge(accountFingerprint: windowA, storageNamespace: "v5-02-bounds")

        let left = texts(group)
        for item in cases {
            #expect(left.contains(item.text) == item.survives, "\(item.text): survives=\(left.contains(item.text))")
        }
    }

    @Test("the window record outlives a purge that failed, and a confirmed purge removes only its own windows")
    func windowRecordOutlivesAFailedPurgeAndOnlyItsOwn() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        #expect(CaptureSessionWindows.open(for: windowA, at: at(0), in: group.suite))
        #expect(CaptureSessionWindows.open(for: windowB, at: at(100), in: group.suite))
        // Bytes this build cannot walk: the purge refuses them, so the
        // captures are not confirmed gone and A's windows must stay.
        group.suite.set(Data("not a json array".utf8), forKey: ExtensionOutbox.outboxKey)

        let failed = await purge(group, at: 200).purge(accountFingerprint: windowA, storageNamespace: "v5-02-fail")

        #expect(failed.failed.contains(.appGroupExtensionStaging))
        #expect(CaptureSessionWindows.read(in: group.suite)?.map(\.fingerprint) == [windowA, windowB])

        group.suite.removeObject(forKey: ExtensionOutbox.outboxKey)
        group.outbox.write(row("inside A's window", at: 50, unattributed))
        let confirmed = await purge(group, at: 200).purge(accountFingerprint: windowA, storageNamespace: "v5-02-fail")

        #expect(confirmed.erased.contains(.appGroupExtensionStaging))
        #expect(texts(group).isEmpty)
        let left = try #require(CaptureSessionWindows.read(in: group.suite))
        #expect(left.map(\.fingerprint) == [windowB])
        #expect(left.first?.openedAt == at(100))
        #expect(left.first?.closedAt == nil)
    }

    @Test("a window record that cannot be read scopes nothing and is never reported cleared")
    func unreadableWindowRecordIsRefused() async throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        group.suite.set(Data("garbage".utf8), forKey: CaptureSessionWindows.key)
        group.outbox.write(row("unattributed", at: 50, unattributed))
        group.outbox.write(row("A's own", at: 50, .account(fingerprint: windowA)))
        let staged = group.suite.data(forKey: ExtensionOutbox.outboxKey)

        let outcome = await purge(group, at: 100).purge(accountFingerprint: windowA, storageNamespace: "v5-02-unread")

        #expect(outcome.failed.contains(.appGroupExtensionStaging))
        // Refused before any rewrite: the staging is exactly as it was.
        #expect(group.suite.data(forKey: ExtensionOutbox.outboxKey) == staged, "an unscoped purge rewrote the staging")
        #expect(texts(group).contains("A's own"))
        #expect(texts(group).contains("unattributed"))
        #expect(group.suite.data(forKey: CaptureSessionWindows.key) == Data("garbage".utf8))
    }

    @Test("the launch purge applies the window rule and removes the erased account's windows")
    func launchPurgeAppliesTheWindowRule() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "cf-window-launch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        #expect(CaptureSessionWindows.open(for: windowA, at: at(0), in: group.suite))
        #expect(CaptureSessionWindows.closeAll(at: at(100), in: group.suite))
        group.outbox.write(row("inside A's window", at: 50, unattributed))
        group.outbox.write(row("outside every window", at: 150, unattributed))
        let launch = AccountStoragePurge(accountsRoot: root, defaultsSuites: [group.suite], appGroup: purge(group, at: 200))

        #expect(await launch.purge(storageNamespace: "v5-02-launch", accountID: erasedAccountSubject))

        #expect(texts(group) == ["outside every window"])
        #expect(launch.unattributedCaptureResidue() == 1)
        #expect(CaptureSessionWindows.read(in: group.suite) == [])
    }

    @Test("the outbox's own purge seam applies the same rule")
    func outboxPurgeRowsSharesTheRule() throws {
        let group = try HermeticAppGroup()
        defer { group.tearDown() }
        let windows = [
            CaptureSessionWindow(fingerprint: windowA, openedAt: at(0), closedAt: at(100)),
            CaptureSessionWindow(fingerprint: windowB, openedAt: at(100), closedAt: nil),
        ]
        group.outbox.write(row("inside A's window", at: 50, unattributed))
        group.outbox.write(row("inside B's window", at: 150, unattributed))
        group.outbox.write(row("A's own", at: 150, .account(fingerprint: windowA)))

        #expect(group.outbox.purgeRows(attributedTo: windowA, sessionWindows: windows, at: at(200)) == .purged)
        #expect(texts(group) == ["inside B's window"])
    }
}

// MARK: - The key list (target E)

extension AppGroupSurfaceGuardTests {

    @Test("the capture session window key is erased with the extension staging, narrowed, never wholesale")
    func captureSessionWindowKeyIsNarrowedStaging() {
        #expect(AppGroupAccountKeys.extensionStaging.contains(CaptureSessionWindows.key))
        #expect(!AppGroupAccountKeys.removedWholesale.contains(CaptureSessionWindows.key))
        #expect(CaptureSessionWindows.key == "capture.sessionWindows")
    }
}
