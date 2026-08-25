import Foundation
import OSLog
import Persistence

private let log = Logger(subsystem: "com.chapterflow", category: "extensions")

// MARK: - Extension outbox import

extension AppModel {

    /// Imports every capture the Share and Action extensions staged, then
    /// clears only the rows whose import was confirmed.
    ///
    /// Called on each `.active` transition and on the first render after a cold
    /// launch, so a capture made while the app was not running reaches the
    /// account on the next open.
    ///
    /// ### Import before clear
    ///
    /// Each row is written into the signed-in account's own store, that write is
    /// confirmed by a re-read, and only then is the staged row dropped. A
    /// process killed mid-import leaves the row staged and the next open runs
    /// the same sequence; the destination is keyed by the capture id, so the
    /// repeat is refused as already held rather than filed twice.
    ///
    /// ### What is NOT imported
    ///
    /// A row stamped for another account, a row no account could be named for,
    /// and a row whose import was refused all stay staged and are surfaced with
    /// their reason. Signing out retains every row: they are the reader's work,
    /// not the session's.
    ///
    /// ### Cost
    ///
    /// Asynchronous, chunked and yielding. It used to be a synchronous call
    /// straight out of `.onChange(of: scenePhase)` that did four full JSON
    /// passes over the account's inbox and three over the outbox PER capture —
    /// tens of seconds of blocked main thread at the declared bounds, and
    /// several hundred milliseconds at ordinary ones, on every foreground
    /// transition (AGENTS §9). Each chunk is now a fixed number of passes
    /// whatever its size, and the main actor is yielded between chunks.
    ///
    /// Nothing here logs captured content, a source URL or a capture id.
    public func importStagedCaptures() async {
        let importer = ExtensionCaptureImporter(outbox: ExtensionOutbox())
        let summary = await importer.drain(into: sessionCoordinator.captureDestinationState)
        publish(summary)
    }

    /// Files one unattributed capture into the signed-in account, because the
    /// reader said so.
    ///
    /// The confirmation is what an unattributed row lacks; it is granted per
    /// capture and never inferred from a session (D2-EXTENSION-ATTRIBUTION).
    /// Does nothing when no account is signed in — there would be nowhere to
    /// put it and nothing to ask.
    public func placeConfirmedCapture(id: String) async {
        guard let destination = sessionCoordinator.activeCaptureDestination else { return }
        let importer = ExtensionCaptureImporter(outbox: ExtensionOutbox())
        publish(await importer.placeConfirmed(captureID: id, into: destination))
    }

    /// Drops one capture the reader chose to remove, and redraws from the store.
    ///
    /// The only delete in the capture surface, and the only way to make room in
    /// a full inbox: ``ImportedCaptureLimits`` refuses rather than evicts, so
    /// without this a reader at the ceiling met a "Try Again" that could never
    /// once succeed. Runs inside the scope's permit for the same reason every
    /// other capture write does — a sign-out landing here must not write into
    /// the account that follows.
    ///
    /// The list is re-read from the store afterwards rather than adjusted in
    /// memory. A removal the store refused therefore leaves the capture on
    /// screen, which is the truth: it is still held.
    public func removeImportedCapture(id: String) {
        guard let destination = sessionCoordinator.activeCaptureDestination,
              let ticket = try? destination.permit.begin() else { return }
        _ = try? destination.permit.commit(ticket) {
            destination.inbox.remove(id: id)
        }
        capturedItems = destination.inbox.all()
    }

    /// Retries the captures a previous pass could not place, exactly as they
    /// were staged. A retry may only claim what THIS attempt confirmed, so it
    /// runs the whole import again rather than reusing the last verdict.
    public func retryHeldCaptures() async {
        await importStagedCaptures()
    }

    /// Records what the drain measured, and opens the captures screen when
    /// something is waiting on the reader.
    private func publish(_ summary: CaptureImportSummary) {
        captureImport = summary
        capturedItems = sessionCoordinator.activeCaptureDestination?.inbox.all() ?? []
        showCaptureBanner = !summary.isEmpty
        // Counts only. A capture's content, its source and its id are the
        // reader's; none of them goes to the log.
        log.notice(
            """
            Extension capture drain: imported \(summary.importedCount, privacy: .public), \
            held \(summary.held.count, privacy: .public), \
            quarantined \(summary.quarantinedRowCount, privacy: .public), \
            sharedStorageUnavailable \(summary.sharedStorageIsUnavailable, privacy: .public)
            """
        )
    }
}
