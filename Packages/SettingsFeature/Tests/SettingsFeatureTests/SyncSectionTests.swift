import Foundation
import SwiftUI
import SyncEngine
import Testing
@testable import SettingsFeature

// CL-078 (invariants 9-11, 13). The held count is its own row, in plural copy, and
// Try Again never claims rows it cannot send. The `sync.failure.*` half of
// invariant 10 is W4's: `SettingsRenderGuardTests.noSyncFailureCodeRendersOrSpeaksVerbatim`
// and `failureVocabularyListsEverySyncFailureLiteral`, kept green here. This suite
// adds the held row's half.

@MainActor
@Suite("Settings sync section")
struct SyncSectionTests {

    private func status(
        held: Int,
        retryable: Int = 0,
        phase: SyncPhase = .idle,
        pending: Int = 0
    ) -> SyncStatus {
        let status = SyncStatus()
        status.phase = phase
        status.pendingCount = pending
        status.quarantinedCount = held
        status.retryableQuarantinedCount = retryable
        return status
    }

    @Test("two held writes show their count, in the plural, with an enabled Try Again that counts them")
    func heldWritesShowCountAndRetry() throws {
        let content = try #require(
            SyncHeldWritesContent(status: status(held: 2, retryable: 2), canRetry: true, isOffline: false)
        )
        #expect(content.title == "2 items could not be sent")
        #expect(content.detail == nil)
        #expect(content.retryAccessibilityLabel == "Try sending 2 items again")
        #expect(content.isRetryEnabled)
    }

    @Test("one held write reads in the singular")
    func oneHeldWriteIsSingular() throws {
        let content = try #require(
            SyncHeldWritesContent(status: status(held: 1, retryable: 1), canRetry: true, isOffline: false)
        )
        #expect(content.title == "1 item could not be sent")
        #expect(content.retryAccessibilityLabel == "Try sending 1 item again")
    }

    @Test("nothing held draws no row, however long the backlog")
    func noHeldRowsNoRow() {
        #expect(SyncHeldWritesContent(status: status(held: 0, pending: 40), canRetry: true, isOffline: false) == nil)
    }

    @Test("the backlog and the held count are never merged into one number")
    func pendingAndHeldStayApart() throws {
        let content = try #require(
            SyncHeldWritesContent(status: status(held: 2, retryable: 2, pending: 40), canRetry: true, isOffline: false)
        )
        #expect(content.title == "2 items could not be sent")
        #expect(!content.title.contains("42"))
    }

    @Test("rows held for a structural reason are said to be unsendable, and no retry is offered for them")
    func structuralRowsOfferNoRetry() throws {
        let content = try #require(
            SyncHeldWritesContent(status: status(held: 2), canRetry: true, isOffline: false)
        )
        #expect(content.title == "2 items could not be sent")
        #expect(content.detail == "2 items can't be sent and will stay on this device.")
        #expect(content.retryAccessibilityLabel == nil)
        #expect(!content.isRetryEnabled)
    }

    @Test("a mix counts each side, and Try Again claims only the rows it can send")
    func mixedRowsCountEachSide() throws {
        let content = try #require(
            SyncHeldWritesContent(status: status(held: 3, retryable: 2), canRetry: true, isOffline: false)
        )
        #expect(content.title == "3 items could not be sent")
        #expect(content.detail == "1 item can't be sent and will stay on this device.")
        #expect(content.retryAccessibilityLabel == "Try sending 2 items again")
    }

    @Test("the control is disabled while a drain runs")
    func retryDisabledWhileDraining() throws {
        let content = try #require(
            SyncHeldWritesContent(status: status(held: 2, retryable: 2, phase: .syncing), canRetry: true, isOffline: false)
        )
        #expect(content.retryAccessibilityLabel != nil)
        #expect(!content.isRetryEnabled)
    }

    @Test("the control is disabled offline, so a retry cannot pose as a queued offline write")
    func retryDisabledOffline() throws {
        let content = try #require(
            SyncHeldWritesContent(status: status(held: 2, retryable: 2), canRetry: true, isOffline: true)
        )
        #expect(!content.isRetryEnabled)
    }

    @Test("no action wired means no control: a button that did nothing would be worse than none")
    func unwiredRetryOffersNoControl() throws {
        let content = try #require(
            SyncHeldWritesContent(status: status(held: 2, retryable: 2), canRetry: false, isOffline: false)
        )
        #expect(content.retryAccessibilityLabel == nil)
        #expect(!content.isRetryEnabled)
    }

    @Test("no sync code reaches the held row, whatever lastError holds")
    func rawFailureCodeNeverRendered() throws {
        // Every status shape the held row can take: some, all or none of the
        // held rows retryable, offline or not, with a retry on offer or not.
        let shapes = [(3, 1), (3, 3), (3, 0), (1, 1)]
        for code in SyncFailureVocabulary.allCodes {
            for (held, retryable) in shapes {
                for (canRetry, isOffline) in [(true, false), (true, true), (false, false)] {
                    let status = status(held: held, retryable: retryable, phase: .error)
                    status.lastError = code
                    let content = try #require(SyncHeldWritesContent(status: status, canRetry: canRetry, isOffline: isOffline))
                    for text in [content.title, content.detail, content.retryAccessibilityLabel].compactMap({ $0 }) {
                        #expect(!text.contains("sync."), "\(code) reached \(text) (held \(held), retryable \(retryable))")
                        #expect(!text.contains(code))
                    }
                }
            }
        }
    }

    @Test("the 409 code has its own sentence")
    func inProgressHasACopySentence() {
        let sentence = SyncFailureCopy.knownSentence(for: "sync.failure.idempotency_in_progress")
        #expect(sentence != nil)
        #expect(sentence != SyncFailureCopy.generic)
    }

    @Test("the sync section mounts the held row and the shell wires its retry")
    func heldRowIsMountedAndWired() throws {
        let packages = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let section = try String(
            contentsOf: packages.appending(path: "SettingsFeature/Sources/SettingsFeature/SettingsView+SyncSection.swift"),
            encoding: .utf8
        )
        let mount = "SyncHeldWritesRow" + "(content:"
        #expect(section.components(separatedBy: mount).count == 2)
        let shell = try String(
            contentsOf: packages.appending(path: "AppFeature/Sources/AppFeature/AppRootView+SettingsTab.swift"),
            encoding: .utf8
        )
        #expect(shell.contains("onRetryHeldWrites: {"))
        #expect(shell.contains("retryHeldWrites()"))
        #expect(shell.contains("heldWritesRetryIsOffline:"))
    }

    @Test("no unmounted sync indicator remains")
    func indicatorIsGone() {
        let packages = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let indicator = packages.appending(path: "SyncEngine/Sources/SyncEngine/SyncStatusIndicatorView.swift")
        #expect(!FileManager.default.fileExists(atPath: indicator.path))
    }
}

// MARK: - Measured before "All synced" (W6-WIRE-SAFETY, V5-39)

/// A status that nothing has measured (a fresh one, as the engine publishes it at
/// launch) never reads or speaks an empty outbox; once the engine measured one,
/// it does, as before.
@MainActor
@Suite("Settings sync section: measured before All synced")
struct SyncSectionMeasuredTests {

    private let view = SettingsView(isPro: false, remainingFreeStarts: 0)

    @Test("Text equality tells the labels apart (control)")
    func textEqualityDistinguishesLabels() {
        #expect(Text("All synced") == Text("All synced"))
        #expect(Text("All synced") != Text("Not checked yet"))
    }

    @Test("a never-measured status never reads All synced")
    func neverMeasuredIsNotAllSynced() {
        let fresh = SyncStatus()
        #expect(view.syncPhaseLabel(fresh) != Text("All synced"))
        #expect(view.syncAccessibilityLabel(fresh) != Text("Sync is up to date"))
        #expect(view.syncPhaseLabel(fresh) == Text("Not checked yet"))
        #expect(view.syncAccessibilityLabel(fresh) == Text("Sync has not been checked yet"))
        #expect(view.syncStatusIcon(fresh) != Image(systemName: "checkmark.icloud"))
    }

    @Test("a measured empty outbox reads All synced, as before")
    func measuredEmptyOutboxIsAllSynced() {
        let measured = SyncStatus()
        measured.isPendingCountMeasured = true
        #expect(view.syncPhaseLabel(measured) == Text("All synced"))
        #expect(view.syncAccessibilityLabel(measured) == Text("Sync is up to date"))
        #expect(view.syncStatusIcon(measured) == Image(systemName: "checkmark.icloud"))
    }

    @Test("a pass whose count was not measured speaks no count")
    func unmeasuredPassSpeaksNoCount() {
        let syncing = SyncStatus()
        syncing.phase = .syncing
        syncing.pendingCount = 3
        #expect(view.measuredPendingCount(syncing) == nil, "an unmeasured count would be spoken")
        #expect(view.syncAccessibilityLabel(syncing) == Text("Syncing\u{2026}"))
        syncing.isPendingCountMeasured = true
        // The spoken count is pinned by value: two `Text`s built from the same
        // interpolated, inflected key compare unequal when this suite runs
        // filtered (red-team r0 control, `ctl-SettingsFeature`), so equality on
        // that `Text` is no evidence either way.
        #expect(view.measuredPendingCount(syncing) == 3)
        #expect(view.syncAccessibilityLabel(syncing) != Text("Syncing\u{2026}"), "a measured count was not spoken")
    }

    @Test("the badge draws only a measured, non-zero backlog")
    func badgeDrawsOnlyAMeasuredBacklog() {
        let status = SyncStatus()
        status.phase = .syncing
        status.pendingCount = 3
        #expect(view.syncBadgeCount(status) == nil, "a count nobody measured was drawn")
        status.isPendingCountMeasured = true
        #expect(view.syncBadgeCount(status) == 3)
        status.pendingCount = 0
        #expect(view.syncBadgeCount(status) == nil, "an empty measured backlog drew a badge")
    }
}
