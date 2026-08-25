import CoreKit
import Foundation
import Persistence
import Testing
@testable import AppFeature

// MARK: - ExtensionCaptureStateTests

/// The states a drain can be IN, and what each one is allowed to claim.
///
/// Separate from `ExtensionCaptureImportTests`, which is about the happy import
/// and the attribution rules, because these are the four failures WP-EXT-02's
/// review found: an App Group that could not be opened reported as an empty
/// outbox, a capture already placed re-asked about and reachable by a second
/// account, a confirmed placement whose refusal was discarded, and one reason
/// standing in for four different observations.
@MainActor
@Suite("Extension capture states")
struct ExtensionCaptureStateTests {
    // MARK: - Shared storage unreachable

    /// An App Group this process cannot open is not an empty outbox.
    ///
    /// The read path never consulted `isAvailable`, so a drain against an
    /// unaddressable store produced an EMPTY summary: no imports, nothing held,
    /// nothing quarantined. `isEmpty` was then true, the banner stayed down, and
    /// the captures screen drew "Nothing captured yet" for a reader the share
    /// sheet told "Saved" minutes earlier.
    @Test("a drain against a store this process cannot address reports unknown, not empty")
    func unreachableSharedStorageIsNotEmpty() async {
        let storage = ImportFakeStorage(.unavailable)
        let outbox = ExtensionOutbox(storage: storage)

        let summary = await ExtensionCaptureImporter(outbox: outbox).drain(into: .ready(makeDestination()))

        #expect(summary.sharedStorageIsUnavailable)
        #expect(!summary.isEmpty)
        #expect(summary.needsAttention)
        // And nothing is claimed about content that was never read.
        #expect(summary.importedCount == 0)
        #expect(summary.held.isEmpty)
        #expect(summary.quarantinedRowCount == 0)
        #expect(!summary.payloadIsUnreadable)
    }

    @Test("an unreachable store is never confused with an empty one")
    func unreachableAndEmptyAreDifferentSummaries() async {
        let unreachable = await ExtensionCaptureImporter(outbox: ExtensionOutbox(storage: ImportFakeStorage(.unavailable)))
            .drain(into: .ready(makeDestination()))
        let (empty, _) = makeOutbox([])
        let genuinelyEmpty = await ExtensionCaptureImporter(outbox: empty)
            .drain(into: .ready(makeDestination()))

        #expect(genuinelyEmpty.isEmpty)
        #expect(!unreachable.isEmpty)
        #expect(unreachable != genuinelyEmpty)
    }

    /// A store nothing can be read from is also a store nothing may be written
    /// to. The drain must not report a placement it could not have made.
    @Test("an unreachable store places nothing and writes nothing")
    func unreachableStoragePlacesNothing() async {
        let storage = ImportFakeStorage(.unavailable)
        let destination = makeDestination()

        _ = await ExtensionCaptureImporter(outbox: ExtensionOutbox(storage: storage))
            .drain(into: .ready(destination))

        #expect(destination.inbox.all().isEmpty)
        #expect(storage.readOutboxData() == nil)
    }

    // MARK: - Already placed: never re-asked

    /// One capture, two accounts — the sequence this closes.
    ///
    /// The reader confirms an unattributed row into A; the insert commits; the
    /// staged row's removal is refused, which is the truthful "Saved, still
    /// clearing" state. On the NEXT drain the same row decoded as unattributed
    /// again — the attribution gate ran BEFORE anything consulted the
    /// destination — so it left that group, re-entered "Where should these go?",
    /// and was listed simultaneously under "In your captures". Answering the
    /// question a second time while B was signed in committed the same capture
    /// into B as well; the id key is per-account, so nothing detected it.
    @Test("a capture already in this account's store is never re-asked about")
    func alreadyImportedCaptureIsNotReAsked() async {
        let (outbox, _) = makeOutbox([
            staged(id: "orphan", attribution: .unattributed(.noPublishedIdentity))
        ])
        // The clear cannot be taken: the "Saved, still clearing" state.
        let refusing = ExtensionOutbox(storage: RefusingAfterSeed(outbox: outbox))
        let accountA = makeDestination(fingerprint: accountAFingerprint)
        let confirmed = await ExtensionCaptureImporter(outbox: refusing)
            .placeConfirmed(captureID: "orphan", into: accountA)
        #expect(accountA.inbox.contains(id: "orphan"))
        #expect(confirmed.held.map(\.reason) == [.clearFailed(.notConfirmed)])

        // The next open. The row is still staged and still unattributed — and
        // must NOT be a question again.
        let next = await ExtensionCaptureImporter(outbox: refusing).drain(into: .ready(accountA))
        #expect(next.held.map(\.reason) == [.clearFailed(.notConfirmed)])
        #expect(next.held.allSatisfy { !$0.awaitsConfirmation })
        #expect(next.importedCount == 1)
    }

    /// And the consequence, stated as the thing that must not happen: account B
    /// answering a question that was already answered for A.
    @Test("a capture already placed in this account cannot be placed into it twice")
    func alreadyImportedCaptureIsNotPlacedAgain() async {
        let (outbox, _) = makeOutbox([
            staged(id: "orphan", attribution: .unattributed(.noPublishedIdentity))
        ])
        let refusing = ExtensionOutbox(storage: RefusingAfterSeed(outbox: outbox))
        let accountA = makeDestination(fingerprint: accountAFingerprint)
        _ = await ExtensionCaptureImporter(outbox: refusing)
            .placeConfirmed(captureID: "orphan", into: accountA)

        // The reader confirms it again — the only route the screen still
        // offers is a retry of the removal, but prove the placement is a no-op
        // rather than a second copy.
        let again = await ExtensionCaptureImporter(outbox: refusing)
            .placeConfirmed(captureID: "orphan", into: accountA)

        #expect(accountA.inbox.all().count == 1)
        #expect(again.importedCount == 1)
    }

    // MARK: - Confirmed placement: the outcome is not discarded

    /// The reader taps "Add to this account" and the placement is refused. The
    /// refusal used to be thrown away: the drain that followed re-classified the
    /// still-staged row as unattributed, so the row reappeared exactly where it
    /// was, unchanged, and no reason was ever stated anywhere.
    @Test("a confirmed placement that is refused says so instead of re-asking")
    func refusedConfirmationStatesItsReason() async {
        let (outbox, _) = makeOutbox([
            staged(id: "orphan", attribution: .unattributed(.noPublishedIdentity))
        ])
        let destination = makeDestination()
        for index in 0..<ImportedCaptureLimits.maxCaptures {
            _ = destination.inbox.insert(
                ImportedCapture(staged: staged(id: "filler-\(index)"), importedAt: Date())
            )
        }

        let summary = await ExtensionCaptureImporter(outbox: outbox)
            .placeConfirmed(captureID: "orphan", into: destination)

        #expect(summary.held.map(\.reason) == [.importFailed(.inboxFull)])
        #expect(summary.held.allSatisfy { $0.isRetryable })
        // The row is exactly as it was, and the failure is reachable as a
        // failure rather than dressed up as an unanswered question.
        #expect(outbox.readForImport().rows.map(\.id) == ["orphan"])
        #expect(HeldCaptureGroup.grouped(summary.held).map(\.id)
            == [HeldCaptureGroup.Kind.failed.rawValue])
    }

    @Test("a confirmed placement that committed but could not clear is reported as saved")
    func confirmationThatCannotClearIsReportedAsSaved() async {
        let (outbox, _) = makeOutbox([
            staged(id: "orphan", attribution: .unattributed(.noPublishedIdentity))
        ])
        let refusing = ExtensionOutbox(storage: RefusingAfterSeed(outbox: outbox))
        let destination = makeDestination()

        let summary = await ExtensionCaptureImporter(outbox: refusing)
            .placeConfirmed(captureID: "orphan", into: destination)

        #expect(summary.importedCount == 1)
        #expect(summary.held.map(\.reason) == [.clearFailed(.notConfirmed)])
        #expect(destination.inbox.contains(id: "orphan"))
    }

    @Test("a confirmed placement that succeeds is counted once, not twice")
    func confirmationIsCountedOnce() async {
        let (outbox, _) = makeOutbox([
            staged(id: "orphan", attribution: .unattributed(.noPublishedIdentity))
        ])
        let destination = makeDestination()

        let summary = await ExtensionCaptureImporter(outbox: outbox)
            .placeConfirmed(captureID: "orphan", into: destination)

        #expect(summary.importedCount == 1)
        #expect(summary.held.isEmpty)
        #expect(destination.inbox.all().map(\.id) == ["orphan"])
    }

    // MARK: - Destination states: four facts, not one

    /// A valid session whose scope failed to build is not a signed-out one, and
    /// the copy for the two is opposite. Telling this reader to sign in is an
    /// instruction that never comes true.
    @Test("an account that is not open yet is held as that, never as signed out")
    func accountNotReadyIsNotSignedOut() async {
        let (outbox, _) = makeOutbox([staged(id: "mine")])

        let summary = await ExtensionCaptureImporter(outbox: outbox).drain(into: .accountNotReady)

        #expect(summary.held.allSatisfy { $0.reason == .accountNotReady })
        #expect(summary.held.allSatisfy { $0.reason != .noSignedInAccount })
        #expect(outbox.readForImport().rows.map(\.id) == ["mine"])
    }

    @Test("each observed destination state gets its own designed screen state")
    func destinationStatesAreDistinctOnScreen() async {
        let signedOut = HeldCaptureGroup.grouped(
            [HeldCapture(staged: staged(id: "a"), reason: .noSignedInAccount)]
        )
        let notReady = HeldCaptureGroup.grouped(
            [HeldCapture(staged: staged(id: "b"), reason: .accountNotReady)]
        )
        let interrupted = HeldCaptureGroup.grouped(
            [HeldCapture(staged: staged(id: "c"), reason: .scopeClosedMidDrain)]
        )

        #expect(signedOut.map(\.id) == [HeldCaptureGroup.Kind.signedOut.rawValue])
        #expect(notReady.map(\.id) == [HeldCaptureGroup.Kind.accountNotReady.rawValue])
        #expect(interrupted.map(\.id) == [HeldCaptureGroup.Kind.interrupted.rawValue])
        #expect(Set([signedOut, notReady, interrupted].flatMap { $0.map(\.id) }).count == 3)
    }

    // MARK: - Cost

    /// AGENTS §9: the drain does not block the main actor with JSON work
    /// proportional to rows × inbox size.
    ///
    /// Per capture the old drain did four full passes over the account's inbox
    /// and three over the outbox. At the declared bounds — 200 staged rows, a
    /// 500-capture inbox — that is watchdog territory on a foreground
    /// transition. This pins the property that fixes it: the store is touched a
    /// number of times that does NOT grow with the number of captures in a
    /// chunk.
    @Test("the drain's store cost does not grow with the number of staged captures")
    func drainCostDoesNotGrowWithCaptureCount() async {
        func passes(forRows count: Int) async -> Int {
            let rows = (0..<count).map { staged(id: "cap-\($0)") }
            let (outbox, storage) = makeOutbox(rows)
            storage.resetCounts()
            let summary = await ExtensionCaptureImporter(outbox: outbox)
                .drain(into: .ready(makeDestination()))
            // A cost measured over a drain that imported nothing would be
            // meaningless, so the work is asserted before the cost is.
            #expect(summary.importedCount == count)
            return storage.accessCount
        }

        let one = await passes(forRows: 1)
        let chunk = await passes(forRows: ExtensionCaptureImportLimits.maxCapturesPerPass)
        #expect(one == chunk, "the drain's store cost grows with the capture count")
        #expect(chunk <= 8, "one chunk should be a handful of store passes, not \(chunk)")
    }

    /// Chunked, and every chunk still drained: bounding the pass must not turn
    /// into silently dropping the remainder.
    @Test("a drain larger than one chunk still imports every capture")
    func drainSpanningChunksImportsEverything() async {
        let count = ExtensionCaptureImportLimits.maxCapturesPerPass * 2 + 3
        let (outbox, _) = makeOutbox((0..<count).map { staged(id: "cap-\($0)") })
        let destination = makeDestination()

        let summary = await ExtensionCaptureImporter(outbox: outbox).drain(into: .ready(destination))

        #expect(summary.importedCount == count)
        #expect(summary.held.isEmpty)
        #expect(destination.inbox.all().count == count)
        #expect(outbox.readForImport().rows.isEmpty)
    }
}

// MARK: - HeldCaptureStateTests

/// The designed states the captures screen renders (G-3).
///
/// Grouping is where a held capture becomes a sentence the reader can act on,
/// so the classification is tested rather than eyeballed: putting a capture that
/// IS saved under "couldn't file this" would be a false statement dressed as a
/// layout detail.
@MainActor
@Suite("Held capture states")
struct HeldCaptureStateTests {

    private func held(_ id: String, _ reason: HeldCapture.Reason) -> HeldCapture {
        HeldCapture(staged: staged(id: id), reason: reason)
    }

    @Test("every reason a capture can be held for lands in exactly one designed state")
    func everyReasonIsClassified() {
        let reasons: [HeldCapture.Reason] = [
            .noSignedInAccount,
            .capturedForAnotherAccount,
            .unattributed(.noPublishedIdentity),
            .importFailed(.inboxFull),
            .clearFailed(.notConfirmed),
        ]
        let groups = HeldCaptureGroup.grouped(
            reasons.enumerated().map { held("cap-\($0.offset)", $0.element) }
        )

        #expect(groups.count == reasons.count)
        #expect(groups.flatMap(\.captures).count == reasons.count)
        #expect(Set(groups.map(\.id)).count == reasons.count)
    }

    /// A capture that reached the account's store must never be described as
    /// one that did not.
    @Test("a clear failure is its own state, never grouped with a failed import")
    func clearFailureIsNotGroupedWithFailures() {
        let groups = HeldCaptureGroup.grouped([
            held("saved", .clearFailed(.notConfirmed)),
            held("refused", .importFailed(.inboxFull)),
        ])

        let saved = groups.first { $0.captures.contains { $0.id == "saved" } }
        let refused = groups.first { $0.captures.contains { $0.id == "refused" } }
        #expect(saved?.id != refused?.id)
        #expect(saved?.id == HeldCaptureGroup.Kind.stillClearing.rawValue)
        #expect(refused?.id == HeldCaptureGroup.Kind.failed.rawValue)
    }

    @Test("a group offers a retry only when something in it is retryable")
    func retryIsOfferedOnlyWhereItMeansSomething() {
        let waiting = HeldCaptureGroup.grouped([held("theirs", .capturedForAnotherAccount)])
        #expect(waiting.allSatisfy { !$0.isRetryable })

        let failed = HeldCaptureGroup.grouped([held("refused", .importFailed(.encodingFailed))])
        #expect(failed.allSatisfy { $0.isRetryable })
    }

    /// A control that appears to do something must actually do it.
    ///
    /// `.importFailed(.inboxUnreadable)` used to be retryable like every other
    /// import failure, which put a "Try Again" under captures whose retry
    /// re-reads the same undecodable bytes and refuses for the same reason —
    /// guaranteed to fail on every tap, forever, with nothing on any screen able
    /// to repair it.
    @Test("no retry is offered for the one failure a retry could never resolve")
    func unresolvableFailureOffersNoRetry() {
        let unreadable = HeldCaptureGroup.grouped([held("a", .importFailed(.inboxUnreadable))])

        #expect(unreadable.count == 1)
        #expect(unreadable.allSatisfy { !$0.isRetryable })
        #expect(unreadable[0].captures.map(\.id) == ["a"])
    }

    /// The same group, told the truth about what a retry needs first. A full
    /// inbox is recoverable — the reader can remove captures — but only if the
    /// sentence says so; "trying again picks up the same item" implied a
    /// recovery that, before the removal seam existed, the build did not offer.
    @Test("a full inbox is explained differently from an ordinary refusal")
    func fullInboxSaysWhatARetryNeedsFirst() {
        let full = HeldCaptureGroup.grouped([held("a", .importFailed(.inboxFull))])
        let tooLarge = HeldCaptureGroup.grouped([held("a", .importFailed(.inboxTooLarge))])
        let ordinary = HeldCaptureGroup.grouped([held("a", .importFailed(.encodingFailed))])
        let unreadable = HeldCaptureGroup.grouped([held("a", .importFailed(.inboxUnreadable))])

        #expect(full[0].explanation != ordinary[0].explanation)
        #expect(tooLarge[0].explanation == full[0].explanation)
        #expect(unreadable[0].explanation != ordinary[0].explanation)
        #expect(unreadable[0].explanation != full[0].explanation)
        // A full inbox still offers the retry: the reader can make room now.
        #expect(full.allSatisfy { $0.isRetryable })
    }

    /// A mixed group keeps the general sentence — it has at least one member a
    /// plain retry can still resolve, so a targeted instruction would be wrong
    /// for the rest.
    @Test("a mixed failure group keeps the general explanation and its retry")
    func mixedFailureGroupKeepsTheGeneralSentence() {
        let mixed = HeldCaptureGroup.grouped([
            held("full", .importFailed(.inboxFull)),
            held("encode", .importFailed(.encodingFailed)),
        ])
        let ordinary = HeldCaptureGroup.grouped([held("a", .importFailed(.encodingFailed))])

        #expect(mixed.count == 1)
        #expect(mixed[0].explanation == ordinary[0].explanation)
        #expect(mixed[0].isRetryable)
    }

    @Test("nothing is grouped when nothing is held")
    func noHeldCapturesMeansNoGroups() {
        #expect(HeldCaptureGroup.grouped([]).isEmpty)
    }
}
