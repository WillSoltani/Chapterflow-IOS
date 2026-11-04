import AuthKit
import CoreKit
import Foundation
import Observation
import Persistence
import SwiftData
import SyncEngine

// MARK: - CaptureAccountState

/// Where one imported capture is, as far as anything has confirmed.
///
/// Two states and no third, because there are only two things the app can
/// know. A capture in the inbox is on this device — that was read back when it
/// was imported. It is in the account only once the server answered its create
/// (a 201, or a 200 for a capture it already held) and SyncStore recorded that
/// answer. A create that is journaled, sent, failed, refused or never answered
/// is all the same fact from here: on this device.
enum CaptureAccountState: Equatable {
    case inAccount
    case onThisDevice

    init(captureID: String, inAccountIDs: Set<String>) {
        self = inAccountIDs.contains(captureID) ? .inAccount : .onThisDevice
    }
}

/// What reporting a confirmed local removal journaled.
enum CaptureRemovalJournal: Equatable {
    /// The server holds the capture: one `DELETE ?id=capture:<id>` is journaled.
    case deleteJournaled
    /// Its create is still owed. The removal is recorded, and the DELETE is
    /// journaled once that create is confirmed — never before it, because the
    /// two are not in one causal stream and a DELETE could overtake its create.
    case deferredUntilConfirmed
    /// Nothing was ever confirmed or is owed for it: nothing on the server to undo.
    case nothingOnServer
    /// The scope closed, or the journal could not be read or written.
    case notJournaled
}

// MARK: - CaptureAccountSync

/// Uploads each capture in the signed-in account's capture inbox to the
/// account, once (W3-NOTEBOOK Invariant 23, the client half of CL-100 under
/// OD-10).
///
/// ### A hand-off, not a transport
///
/// It journals one `notebookWrite` capture create per capture, under the
/// deterministic ``CaptureMutationID/create(captureId:)`` id, and asks
/// SyncEngine — the journal's only dispatcher — to drain. It never POSTs. The
/// create is insert-if-absent: a capture with an open create, or one the server
/// is recorded to hold, gets nothing new however many drains, launches and
/// imports see it, so a capture has at most one open create.
///
/// ### "In the account" has one source
///
/// The ``MutationOutcomeLedger`` record SyncStore writes in the same save as
/// the server's answer (`sync.outcome.<accountId>.notebookWrite.capture:<id>`).
/// Not the journal row's absence, which also follows a quarantine; not the
/// request having been sent. That record lives in the account's private store
/// and is erased with it (``AccountLocalStore/mutationOutcomeLedger``); the
/// deferred-removal records this type writes live under
/// ``AccountScopedCache`` (`account.<accountId>.capture.upload.removed.<id>`),
/// erased by ``AccountLocalStore/accountScopedCache``. Neither key is the
/// inbox's own (`extensions.imported-captures`), and neither is in the App
/// Group.
///
/// ### Whose state it is
///
/// One instance per session graph, built for that graph's account and permit.
/// The captures screen reaches it only through the active capture
/// destination's permit (``CaptureImportDestination/accountSync``), and it
/// publishes nothing once that permit has closed — the capture-measurement
/// identity rule: a state measured for account A is shown to A only.
@MainActor
@Observable
final class CaptureAccountSync {

    /// The captures this account's server is recorded to hold, by capture id,
    /// as last measured while this session was open.
    private(set) var inAccountIDs: Set<String> = []

    let accountID: String
    private let container: ModelContainer
    private let permit: SessionWorkPermit
    private let handOff: @Sendable () async -> Void
    /// Reads which captures the ledger records as held. Throws when the ledger
    /// cannot be read: unknown, never "none held" (V3-08).
    private let readHeld: @MainActor (String, ModelContext) throws -> Set<String>
    /// Confirmed local removals whose journal write failed. Kept and journaled
    /// again on the next pass, never dropped (V3-08). Process memory only: a
    /// relaunch before the next pass loses them (disclosed).
    private(set) var owedRemovals: Set<String> = []

    /// - Parameter handOff: asks the account's SyncEngine to drain and returns
    ///   when that pass is done (`SyncEngine.drainPendingWork(userId:)`).
    init(
        accountID: String,
        container: ModelContainer,
        permit: SessionWorkPermit,
        readHeld: @escaping @MainActor (String, ModelContext) throws -> Set<String> = CaptureAccountSync.heldIDs,
        drainStatus: SyncStatus? = nil,
        handOff: @escaping @Sendable () async -> Void
    ) {
        self.accountID = accountID
        self.container = container
        self.permit = permit
        self.readHeld = readHeld
        self.handOff = handOff
        CaptureAccountSyncRegistry.register(self, for: permit)
        if let drainStatus { observeDrains(of: drainStatus) }
    }

    /// The session graph's upload, handing off to that graph's engine.
    convenience init(context: AccountContext, container: ModelContainer, permit: SessionWorkPermit, syncEngine: SyncEngine) {
        let accountID = context.accountID
        self.init(accountID: accountID, container: container, permit: permit, drainStatus: syncEngine.status) { [syncEngine] in
            await syncEngine.drainPendingWork(userId: accountID)
        }
    }

    /// Re-measures after every pass the engine finishes, not only after this
    /// type's own upload passes: a foreground or reconnect drain can confirm a
    /// create or apply a DELETE too (V3-08). Stops when the session closes.
    private func observeDrains(of status: SyncStatus) {
        withObservationTracking {
            _ = status.phase
            _ = status.lastSyncedDate
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, Self.isOpen(self.permit) else { return }
                self.refreshInAccount()
                self.observeDrains(of: status)
            }
        }
    }

    /// This capture's state as last published.
    func state(of captureID: String) -> CaptureAccountState {
        CaptureAccountState(captureID: captureID, inAccountIDs: inAccountIDs)
    }

    // MARK: - The pass

    /// Journals what the destination's inbox still owes the account, hands it
    /// to SyncEngine, and re-measures.
    ///
    /// Refuses a destination that is not this session's: another permit, or
    /// another account's fingerprint.
    func upload(from destination: CaptureImportDestination) async {
        guard destination.permit === permit,
              destination.fingerprint == AccountFingerprint.of(accountSubject: accountID),
              Self.isOpen(permit) else { return }
        let captures = destination.inbox.all()
        journalCreates(for: captures)
        journalOwedRemovals()
        journalConfirmedRemovals()
        refreshInAccount()
        let owed = captures.contains { !inAccountIDs.contains($0.id) } || !removalIDs().isEmpty || !owedRemovals.isEmpty
        guard owed else { return }
        await handOff()
        // A create confirmed by that pass may unblock a removal the reader made
        // while it was still owed; that DELETE goes out now, not next launch.
        if journalConfirmedRemovals() > 0 { await handOff() }
        refreshInAccount()
    }

    /// Drains what a removal journaled, then re-measures. A removal whose
    /// journal write failed is journaled again first.
    func handOffAndRefresh() async {
        journalOwedRemovals()
        await handOff()
        refreshInAccount()
    }

    /// Journals again every confirmed removal whose journal write failed.
    private func journalOwedRemovals() {
        for captureId in owedRemovals.sorted() {
            _ = journalRemoval(captureId: captureId)
        }
    }

    /// Journals one capture create for each capture that has no open create and
    /// is not recorded as held. Returns how many it journaled.
    @discardableResult
    func journalCreates(for captures: [ImportedCapture]) -> Int {
        guard !captures.isEmpty else { return 0 }
        return commit { context in
            // The journal first, then the ledger. SyncStore records a
            // confirmation before it removes the row that carried it, so a
            // capture with no row in the first read and no record in the
            // second was never confirmed — and one confirmed in between is in
            // the second read.
            let open = try Self.openCreateIDs(in: context)
            let held = try readHeld(accountID, context)
            var journaled = 0
            for capture in captures where !open.contains(capture.id) && !held.contains(capture.id) {
                context.insert(try PendingMutation.make(
                    mutationId: CaptureMutationID.create(captureId: capture.id),
                    userId: accountID,
                    kind: .notebookWrite,
                    payload: NotebookCaptureWritePayload(
                        captureId: capture.id,
                        kind: capture.kind.rawValue,
                        content: capture.text,
                        userNote: capture.userNote,
                        sourceTitle: capture.sourceTitle,
                        sourceURL: capture.sourceURL,
                        capturedAt: capture.capturedAt
                    )
                ))
                journaled += 1
            }
            return journaled
        } ?? 0
    }

    /// Journals what removing a capture the server may hold requires. Call it
    /// only after the inbox CONFIRMED the local removal.
    @discardableResult
    func journalRemoval(captureId: String) -> CaptureRemovalJournal {
        let outcome: CaptureRemovalJournal? = commit { context in
            // A ledger that cannot be read aborts the commit (.notJournaled):
            // read as "not held", it would drop the DELETE a held capture is owed.
            if try readHeld(accountID, context).contains(captureId) {
                try stageDelete(captureId: captureId, in: context)
                return .deleteJournaled
            }
            guard try Self.rowExists(CaptureMutationID.create(captureId: captureId), in: context) else {
                return .nothingOnServer
            }
            let key = removalKey(captureId)
            if try Self.fetchKey(key, in: context) == nil {
                context.insert(CachedKeyValue(key: key, value: captureId))
            }
            return .deferredUntilConfirmed
        }
        if outcome == .deleteJournaled, Self.isOpen(permit) { inAccountIDs.remove(captureId) }
        if outcome == nil, Self.isOpen(permit) {
            owedRemovals.insert(captureId)
        } else {
            owedRemovals.remove(captureId)
        }
        return outcome ?? .notJournaled
    }

    /// Re-reads which captures the server is recorded to hold and publishes it,
    /// unless this session has closed. Checked here, at the publish, and not
    /// only where the pass began: a drain is awaited in between.
    func refreshInAccount() {
        guard Self.isOpen(permit) else { return }
        // Unreadable keeps the last measurement rather than publishing "none held".
        guard let measured = try? readHeld(accountID, ModelContext(container)) else { return }
        if measured != inAccountIDs { inAccountIDs = measured }
    }

    // MARK: - Deferred removals

    /// Journals the DELETE for every recorded removal whose create has since
    /// been confirmed, and forgets removals nothing is owed for any more.
    @discardableResult
    private func journalConfirmedRemovals() -> Int {
        let pending = removalIDs()
        guard !pending.isEmpty else { return 0 }
        return commit { context in
            let held = try readHeld(accountID, context)
            var journaled = 0
            for captureId in pending {
                if held.contains(captureId) {
                    try stageDelete(captureId: captureId, in: context)
                    journaled += 1
                } else if try !Self.rowExists(CaptureMutationID.create(captureId: captureId), in: context),
                          let marker = try Self.fetchKey(removalKey(captureId), in: context) {
                    context.delete(marker)
                }
            }
            return journaled
        } ?? 0
    }

    /// The recorded deferred removals. An unreadable store reads as none here
    /// only for the "is anything owed" check; the records themselves stay on
    /// disk and are journaled by the next pass that can read them.
    private func removalIDs() -> [String] {
        let prefix = removalKey("")
        let descriptor = FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key.starts(with: prefix) })
        return ((try? ModelContext(container).fetch(descriptor)) ?? []).map { String($0.key.dropFirst(prefix.count)) }
    }

    private func removalKey(_ captureId: String) -> String {
        AccountScopedCache.key(userId: accountID, name: "capture.upload.removed.\(captureId)")
    }

    /// The DELETE, the ledger record it supersedes and any removal record, in
    /// one save.
    private func stageDelete(captureId: String, in context: ModelContext) throws {
        let mutationId = CaptureMutationID.delete(captureId: captureId)
        if try !Self.rowExists(mutationId, in: context) {
            context.insert(try PendingMutation.make(
                mutationId: mutationId,
                userId: accountID,
                kind: .notebookDelete,
                payload: NotebookDeletePayload(serverEntryId: Self.entryID(captureId))
            ))
        }
        MutationOutcomeLedger.stageConsume(
            userId: accountID, kind: .notebookWrite, subjectIds: [Self.entryID(captureId)], in: context
        )
        if let marker = try Self.fetchKey(removalKey(captureId), in: context) { context.delete(marker) }
    }

    // MARK: - Storage

    /// One journal write inside the session's permit, in a fresh context, saved
    /// or not at all. `nil` when the scope closed or the write failed — nothing
    /// was journaled, and nothing claims it was.
    private func commit<Value>(_ write: (ModelContext) throws -> Value) -> Value? {
        guard let ticket = try? permit.begin() else { return nil }
        do {
            return try permit.commit(ticket) {
                let context = ModelContext(container)
                let value = try write(context)
                if context.hasChanges { try context.save() }
                return value
            }
        } catch {
            // No direct os.Logger here: docs/diagnostic-emission-inventory.json
            // (CoreKit DiagnosticEmissionInventoryTests) is the census of those,
            // and it is outside this package's write roots. The caller sees
            // nil: a create that was not journaled leaves the capture on this
            // device, and the next upload pass journals it again; a removal
            // reports .notJournaled.
            return nil
        }
    }

    private static func isOpen(_ permit: SessionWorkPermit) -> Bool {
        (try? permit.begin()) != nil
    }

    private static func entryID(_ captureId: String) -> String { "capture:\(captureId)" }

    /// The captures the ledger records as applied for this account. Unlike
    /// `MutationOutcomeLedger.appliedSubjects`, a fetch that fails throws.
    static func heldIDs(accountID: String, in context: ModelContext) throws -> Set<String> {
        guard !accountID.isEmpty else { return [] }
        let ledgerPrefix = MutationOutcomeLedger.kindPrefix(userId: accountID, kind: .notebookWrite)
        let rows = try context.fetch(
            FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key.starts(with: ledgerPrefix) })
        )
        let prefix = entryID("")
        return Set(rows.compactMap { row -> String? in
            guard let record = try? JSONDecoder().decode(MutationOutcomeRecord.self, from: Data(row.value.utf8)),
                  record.wasApplied else { return nil }
            let subject = String(row.key.dropFirst(ledgerPrefix.count))
            return subject.hasPrefix(prefix) ? String(subject.dropFirst(prefix.count)) : nil
        })
    }

    /// The capture ids with a create in this store's journal, whatever its status.
    private static func openCreateIDs(in context: ModelContext) throws -> Set<String> {
        let prefix = CaptureMutationID.create(captureId: "")
        let descriptor = FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.mutationId.starts(with: prefix) })
        return Set(try context.fetch(descriptor).map { String($0.mutationId.dropFirst(prefix.count)) })
    }

    private static func rowExists(_ mutationId: String, in context: ModelContext) throws -> Bool {
        var descriptor = FetchDescriptor<PendingMutation>(predicate: #Predicate { $0.mutationId == mutationId })
        descriptor.fetchLimit = 1
        return try context.fetchCount(descriptor) > 0
    }

    private static func fetchKey(_ key: String, in context: ModelContext) throws -> CachedKeyValue? {
        var descriptor = FetchDescriptor<CachedKeyValue>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        return try context.fetch(descriptor).first
    }
}

// MARK: - Registry

/// Which upload belongs to which session permit.
///
/// The capture destination is assembled in `SessionCoordinator` from the
/// active matching scope and carries that scope's permit, the same instance the
/// session graph was built with. Keying by it means the captures screen can
/// only ever reach the upload of the session it is drawing; a closed scope's
/// entry dies with its graph.
@MainActor
private enum CaptureAccountSyncRegistry {
    private struct Entry {
        weak var sync: CaptureAccountSync?
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]

    static func register(_ sync: CaptureAccountSync, for permit: SessionWorkPermit) {
        entries = entries.filter { $0.value.sync != nil }
        entries[ObjectIdentifier(permit)] = Entry(sync: sync)
    }

    static func sync(for permit: SessionWorkPermit) -> CaptureAccountSync? {
        entries[ObjectIdentifier(permit)]?.sync
    }
}

extension CaptureImportDestination {
    /// This destination's account upload, or `nil` when no session graph was
    /// built with this destination's permit for this destination's account.
    var accountSync: CaptureAccountSync? {
        guard let sync = CaptureAccountSyncRegistry.sync(for: permit),
              AccountFingerprint.of(accountSubject: sync.accountID) == fingerprint else { return nil }
        return sync
    }
}

// MARK: - AppModel hooks

extension AppModel {

    /// The captures the active session's account is recorded to hold. Empty —
    /// "on this device" for every capture — when no session is open.
    var capturesInAccount: Set<String> {
        sessionCoordinator.activeCaptureDestination?.accountSync?.inAccountIDs ?? []
    }

    /// The post-import hook: uploads what the import left in the account's
    /// inbox, for the session the import was measured against and no other.
    func uploadImportedCaptures(measuredAgainst identity: CaptureMeasurementIdentity) async {
        guard sessionCoordinator.captureMeasurementIdentity == identity,
              let destination = sessionCoordinator.activeCaptureDestination,
              let sync = destination.accountSync else { return }
        await sync.upload(from: destination)
    }

    /// The post-removal hook, after the inbox confirmed the removal. A removal
    /// whose journal write failed is kept owed and tried again with the hand-off.
    func journalCaptureRemoval(id: String, from destination: CaptureImportDestination) {
        guard let sync = destination.accountSync else { return }
        switch sync.journalRemoval(captureId: id) {
        case .deleteJournaled, .notJournaled:
            Task { await sync.handOffAndRefresh() }
        case .deferredUntilConfirmed, .nothingOnServer:
            break
        }
    }
}
