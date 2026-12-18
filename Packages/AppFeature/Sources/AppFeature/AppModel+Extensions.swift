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
    /// ### Then to the account
    ///
    /// What the account's inbox holds afterwards is journaled for upload, once
    /// per capture, and handed to SyncEngine (``CaptureAccountSync``).
    ///
    /// Nothing here logs captured content, a source URL or a capture id.
    public func importStagedCaptures() async {
        await importStagedCaptures(from: ExtensionOutbox())
    }

    /// The same drain over an explicit outbox.
    ///
    /// The seam exists so a test can drive the WHOLE production path — drain,
    /// publish, waiting count, banner, list — without reaching for the one
    /// process-wide App Group defaults suite. Two suites seeding that suite
    /// concurrently see each other's rows, and the resulting failure looks like
    /// a flake rather than the collision it is.
    func importStagedCaptures(from outbox: ExtensionOutbox) async {
        let measurement = await measureStagedCaptures(from: outbox)
        publish(measurement)
        // Then to the account, for the session the drain measured and no other
        // (``uploadImportedCaptures(measuredAgainst:)``, W3-NOTEBOOK Invariant 23).
        await uploadImportedCaptures(measuredAgainst: measurement.identity)
    }

    /// Drains the outbox and records WHICH session the result describes,
    /// without painting anything.
    ///
    /// Split from the publish because the two happen at different times and
    /// the account can change in between — and because a test can only land a
    /// COMPLETED sign-out between a measurement and its publish if the two are
    /// separately callable. Racing them through one `await` and hoping the
    /// interleaving falls the right way under `--parallel` proves nothing on
    /// the run where it does not.
    ///
    /// The destination and the identity are read back to back with no
    /// suspension between them, so the identity names exactly the session the
    /// drain is about to measure against.
    func measureStagedCaptures(from outbox: ExtensionOutbox) async -> CaptureMeasurement {
        let destination = sessionCoordinator.captureDestinationState
        let identity = sessionCoordinator.captureMeasurementIdentity
        let importer = ExtensionCaptureImporter(outbox: outbox)
        return CaptureMeasurement(
            summary: await importer.drain(into: destination),
            identity: identity
        )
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
        // Taken before the await, for the same reason the drain takes it
        // before the drain: this is the session the placement is measured
        // against, and it is the one the publish must still find.
        let identity = sessionCoordinator.captureMeasurementIdentity
        let importer = ExtensionCaptureImporter(outbox: ExtensionOutbox())
        publish(CaptureMeasurement(
            summary: await importer.placeConfirmed(captureID: id, into: destination),
            identity: identity
        ))
        await uploadImportedCaptures(measuredAgainst: identity)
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
    /// screen, which is the truth: it is still held. A confirmed removal of a
    /// capture the server holds journals its `DELETE ?id=capture:<id>`
    /// (``journalCaptureRemoval(id:from:)``).
    public func removeImportedCapture(id: String) {
        guard let destination = sessionCoordinator.activeCaptureDestination,
              let ticket = try? destination.permit.begin() else { return }
        let removal = try? destination.permit.commit(ticket) {
            destination.inbox.remove(id: id)
        }
        capturedItems = destination.inbox.all()
        // The account's copy follows only a removal the store confirmed.
        if removal == .removed { journalCaptureRemoval(id: id, from: destination) }
    }

    // MARK: - The durable entry

    /// How many captures the last drain measured as still waiting on the reader
    /// — held, refused, or captured with no account to name.
    ///
    /// `nil` until a drain has run, and that distinction is the whole point:
    /// before anything has been measured there is no count, and rendering a
    /// zero for it would be the app claiming an observation it never made. The
    /// captures already imported are NOT in this number — they are filed, not
    /// waiting, and badging them would ask the reader to act on work that is
    /// finished.
    public var capturesWaitingCount: Int? { captureImport?.held.count }

    /// Opens the captures screen from a permanent entry point.
    ///
    /// The banner was the only route in, and it is drawn once per drain and
    /// fades after five seconds when the drain only imported. So a capture that
    /// arrived while the reader was looking elsewhere reached a screen with no
    /// way to navigate to it. This is the way that does not expire; it takes the
    /// banner down with it, because the reader is now looking at the thing the
    /// banner was pointing at.
    public func presentCapturedItems() {
        showCaptureBanner = false
        showCapturedItems = true
    }

    /// Drops the last drain's measurement because the account it was measured
    /// against is not the account looking now.
    ///
    /// A drain that ran before this device had an open account held every row
    /// with ``HeldCapture/Reason/noSignedInAccount`` — true when it was
    /// measured, and a false statement the instant a reader signs in. Without
    /// this, the captures screen tells somebody who IS signed in to sign in,
    /// and the banner counts rows against a destination that no longer exists,
    /// until the re-drain publishes. Returning to "nothing measured yet" is the
    /// honest intermediate state, and it is the one the loading body exists to
    /// draw.
    ///
    /// Presentation only. The staged rows and the account's own capture store
    /// are untouched — they are the reader's work — and an open captures sheet
    /// stays open and shows its loading state rather than being yanked shut
    /// under the reader's hand.
    func invalidateCaptureMeasurement() {
        guard captureImport != nil else { return }
        captureImport = nil
        capturedItems = []
        showCaptureBanner = false
    }

    /// Retries the captures a previous pass could not place, exactly as they
    /// were staged. A retry may only claim what THIS attempt confirmed, so it
    /// runs the whole import again rather than reusing the last verdict.
    public func retryHeldCaptures() async {
        await importStagedCaptures()
    }

    /// Records what the drain measured, and opens the captures screen when
    /// something is waiting on the reader — unless the session it measured
    /// against has ended, in which case it records nothing at all.
    ///
    /// Work measured against one session is never published after that session
    /// ends. The drain's durable writes were already held to this by the
    /// scope's permit; this holds its PRESENTATION to it too, so a drain that
    /// raced a sign-out cannot paint the previous account's held-capture text,
    /// counts or banner into the screen the next account is looking at.
    ///
    /// Nothing is lost by refusing. The import clears only what it confirmed,
    /// so every staged row a discarded measurement described is still staged,
    /// and the drain the next account's scope activation runs measures them
    /// again — against that account.
    ///
    /// Internal rather than private so a test can drive it after a completed
    /// sign-out; see ``measureStagedCaptures(from:)``.
    func publish(_ measurement: CaptureMeasurement) {
        guard sessionCoordinator.captureMeasurementIdentity == measurement.identity else {
            // Not even counts: they were counted for somebody else.
            log.notice("Extension capture drain discarded: the session it measured against ended")
            return
        }
        let summary = measurement.summary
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
