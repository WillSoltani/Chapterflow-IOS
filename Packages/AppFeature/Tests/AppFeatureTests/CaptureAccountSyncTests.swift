// swiftlint:disable file_length
import AuthKit
import CoreKit
import Foundation
import Networking
import os
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import AppFeature

// MARK: - CaptureAccountSyncTests

/// W3-NOTEBOOK red-team target T — the client half of CL-100 under OD-10
/// (Invariants 23 and 14).
///
/// Before this, a capture the Share or Action extension staged reached the
/// account's capture inbox on this device and stopped there. Nothing journaled
/// it, nothing uploaded it, and the captures screen had no way to say whether
/// the ACCOUNT held it, because nothing had ever asked the server.
///
/// The upload is a hand-off, not a transport: the composition journals one
/// `notebookWrite` capture create per capture under the deterministic
/// `CaptureMutationID.create` id and lets SyncEngine — the journal's only
/// dispatcher — send it. "In your account" is read from exactly one record:
/// the `MutationOutcomeLedger` entry SyncStore writes in the same save as the
/// server's 201 or 200. Anything else is "on this device".
///
/// The W1 capture body and entry are the W1-BE-NOTEBOOK brief's "Contracts →
/// New and extended shapes" capture shapes (the route exists only on
/// `w1/be-notebook`, reachable at the wave-3 `BACKEND=` head): a create carries
/// `{ type: "capture", captureId, kind, content, userNote?, sourceTitle?,
/// sourceURL?, capturedAt, bookId: null, chapterNumber: null }`, and a repeat
/// with the same `captureId` answers 200 with the STORED entry (first write
/// wins).
@MainActor
@Suite("Capture account sync (W3-NOTEBOOK target T, Invariant 23)")
struct CaptureAccountSyncTests {

    // MARK: - One create per capture

    @Test("a capture in the inbox journals one capture create keyed by its extension id, including one held before the first drain")
    func oneCreatePerCaptureKeyedByTheExtensionID() async throws {
        let harness = try await makeHarness(answer: .offline)
        // Imported by an earlier build: in the inbox before anything here ran.
        let earlier = capture(id: "3f2504e0-0000-4000-8000-000000000001", note: "for the essay", url: "https://example.com/a")
        #expect(harness.destination.inbox.insert(earlier) == .imported)

        await harness.sync.upload(from: harness.destination)

        let rows = try harness.captureCreates()
        #expect(rows.map(\.mutationId) == [CaptureMutationID.create(captureId: earlier.id)])
        let payload = try #require(rows.first).decodePayload(as: NotebookCaptureWritePayload.self)
        #expect(payload == NotebookCaptureWritePayload(
            captureId: earlier.id,
            kind: "text",
            content: earlier.text,
            userNote: "for the essay",
            sourceTitle: earlier.sourceTitle,
            sourceURL: "https://example.com/a",
            capturedAt: earlier.capturedAt
        ))
        // The wire half: SyncEngine sent it, as a capture, with no book.
        let post = try #require(await harness.server.requests.first)
        #expect(post.method == .post)
        #expect(post.idempotencyKey == CaptureMutationID.create(captureId: earlier.id))
        let postBody = try #require(post.httpBody)
        let body = try #require(try JSONSerialization.jsonObject(with: postBody) as? [String: Any])
        #expect(body["type"] as? String == "capture")
        #expect(body["captureId"] as? String == earlier.id)
        #expect(body["bookId"] is NSNull)
        #expect(body["chapterNumber"] is NSNull)

        // A new import joins it with its own create; the earlier one gets no second.
        let later = capture(id: "3f2504e0-0000-4000-8000-000000000002")
        #expect(harness.destination.inbox.insert(later) == .imported)
        await harness.sync.upload(from: harness.destination)

        #expect(Set(try harness.captureCreates().map(\.mutationId)) == [
            CaptureMutationID.create(captureId: earlier.id),
            CaptureMutationID.create(captureId: later.id),
        ])
    }

    @Test("a second drain, launch or import journals nothing more for a capture already owed or already held")
    func repeatedPassesJournalNothingMore() async throws {
        let harness = try await makeHarness(answer: .offline)
        let item = capture(id: "3f2504e0-0000-4000-8000-000000000003")
        #expect(harness.destination.inbox.insert(item) == .imported)

        await harness.sync.upload(from: harness.destination)
        let first = try #require(try harness.captureCreates().first)
        let attemptsAfterFirst = first.attemptCount
        await harness.sync.upload(from: harness.destination)
        await harness.sync.upload(from: harness.destination)

        // Still one open create, and it was not re-inserted over itself (an
        // upsert would have reset its attempt budget to zero).
        let rows = try harness.captureCreates()
        #expect(rows.count == 1)
        #expect(try #require(rows.first).attemptCount >= attemptsAfterFirst)
        #expect(harness.sync.journalCreates(for: [item]) == 0)

        // Once the server holds it, no pass opens another create or sends one.
        await harness.server.answer(.created)
        await harness.sync.upload(from: harness.destination)
        let sentWhenConfirmed = await harness.server.posts.count
        await harness.sync.upload(from: harness.destination)
        #expect(harness.sync.journalCreates(for: [item]) == 0)
        #expect(try harness.captureCreates().isEmpty)
        #expect(await harness.server.posts.count == sentWhenConfirmed)
    }

    // MARK: - Confirmation

    @Test(
        "a 201 create and a 200 already-held both confirm the capture as in the account",
        arguments: ["201 created", "200 already held"]
    )
    func createdAndAlreadyHeldBothConfirm(_ answer: String) async throws {
        let harness = try await makeHarness(answer: answer == "201 created" ? .created : .alreadyHeld)
        let item = capture(id: "3f2504e0-0000-4000-8000-000000000004")
        #expect(harness.destination.inbox.insert(item) == .imported)
        #expect(harness.sync.state(of: item.id) == .onThisDevice)

        await harness.sync.upload(from: harness.destination)

        #expect(harness.sync.state(of: item.id) == .inAccount)
        #expect(harness.sync.inAccountIDs == [item.id])
        #expect(try harness.captureCreates().isEmpty)
        #expect(harness.ledgerSubjects() == ["capture:\(item.id)"])
    }

    @Test("the captures screen says in-account only after the server confirms; until then, and after a refusal, on this device")
    func inAccountOnlyAfterConfirmation() async throws {
        let harness = try await makeHarness(answer: .offline)
        let item = capture(id: "3f2504e0-0000-4000-8000-000000000005")
        #expect(harness.destination.inbox.insert(item) == .imported)

        // Journaled and sent, but never answered: owed, not held.
        await harness.sync.upload(from: harness.destination)
        #expect(!(try harness.captureCreates().isEmpty))
        #expect(harness.sync.state(of: item.id) == .onThisDevice)
        #expect(CaptureAccountState(captureID: item.id, inAccountIDs: harness.sync.inAccountIDs) == .onThisDevice)
        // Invariant 14: the owed upload is in the one unsaved-writes count.
        #expect(try await harness.engine.notebookUnsavedWriteCount(userId: harness.accountID) == 1)

        // Refused by the server: still not in the account.
        await harness.server.answer(.refused)
        await harness.sync.upload(from: harness.destination)
        #expect(harness.sync.state(of: item.id) == .onThisDevice)

        await harness.server.answer(.created)
        await harness.engine.retryNotebookWrites(userId: harness.accountID)
        await harness.sync.upload(from: harness.destination)
        #expect(harness.sync.state(of: item.id) == .inAccount)
        #expect(CaptureAccountState(captureID: item.id, inAccountIDs: harness.sync.inAccountIDs) == .inAccount)
        #expect(try await harness.engine.notebookUnsavedWriteCount(userId: harness.accountID) == 0)
    }

    // MARK: - V3-08: an unreadable ledger is unknown, never "not held"

    @Test("a removal made while the ledger cannot be read is kept owed and its DELETE sent once it can")
    func removalWithAnUnreadableLedgerIsKeptOwed() async throws {
        let ledger = LedgerSwitch()
        let harness = try await makeHarness(answer: .created, ledger: ledger)
        let item = capture(id: "3f2504e0-0000-4000-8000-0000000000a1")
        #expect(harness.destination.inbox.insert(item) == .imported)
        await harness.sync.upload(from: harness.destination)
        #expect(harness.sync.state(of: item.id) == .inAccount)

        ledger.failing = true
        #expect(harness.destination.inbox.remove(id: item.id) == .removed)
        // Read as "not held", the base answered .nothingOnServer and dropped the DELETE.
        #expect(harness.sync.journalRemoval(captureId: item.id) == .notJournaled)
        #expect(harness.sync.owedRemovals == [item.id])
        #expect(try harness.rows(kind: .notebookDelete).isEmpty)
        // An unreadable ledger keeps the last measurement; it never publishes "none held".
        harness.sync.refreshInAccount()
        #expect(harness.sync.state(of: item.id) == .inAccount)

        ledger.failing = false
        await harness.sync.handOffAndRefresh()
        let sent = try #require(await harness.server.requests.last)
        #expect(sent.method == .delete)
        #expect(sent.query == [URLQueryItem(name: "id", value: "capture:\(item.id)")])
        #expect(harness.sync.owedRemovals.isEmpty)
        #expect(try harness.rows(kind: .notebookDelete).isEmpty)
    }

    @Test("a drain the upload did not start still refreshes the in-account state")
    func inAccountStateRefreshesAfterAnyDrain() async throws {
        let harness = try await makeHarness(answer: .created, observesDrains: true)
        let item = capture(id: "3f2504e0-0000-4000-8000-0000000000a2")
        #expect(harness.destination.inbox.insert(item) == .imported)
        #expect(harness.sync.journalCreates(for: [item]) == 1)
        #expect(harness.sync.state(of: item.id) == .onThisDevice)

        // A foreground drain, not this type's pass, confirms the create.
        await harness.engine.drainAndWait(userId: harness.accountID)
        for _ in 0..<200 where harness.sync.state(of: item.id) != .inAccount {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(harness.sync.state(of: item.id) == .inAccount)
    }

    // MARK: - Removal

    @Test("removing a capture the server holds journals DELETE ?id=capture:<id> and leaves the account state")
    func removingAHeldCaptureJournalsTheDelete() async throws {
        let harness = try await makeHarness(answer: .created)
        let item = capture(id: "3f2504e0-0000-4000-8000-000000000006")
        #expect(harness.destination.inbox.insert(item) == .imported)
        await harness.sync.upload(from: harness.destination)
        #expect(harness.sync.state(of: item.id) == .inAccount)

        #expect(harness.destination.inbox.remove(id: item.id) == .removed)
        #expect(harness.sync.journalRemoval(captureId: item.id) == .deleteJournaled)

        let delete = try #require(try harness.rows(kind: .notebookDelete).first)
        #expect(delete.mutationId == CaptureMutationID.delete(captureId: item.id))
        #expect(try delete.decodePayload(as: NotebookDeletePayload.self)
            == NotebookDeletePayload(serverEntryId: "capture:\(item.id)"))
        #expect(harness.sync.state(of: item.id) == .onThisDevice)
        // Journaled once, however often the removal is reported.
        #expect(harness.sync.journalRemoval(captureId: item.id) == .nothingOnServer)
        #expect(try harness.rows(kind: .notebookDelete).count == 1)

        await harness.sync.handOffAndRefresh()
        let sent = try #require(await harness.server.requests.last)
        #expect(sent.method == .delete)
        #expect(sent.query == [URLQueryItem(name: "id", value: "capture:\(item.id)")])
        #expect(sent.idempotencyKey == CaptureMutationID.delete(captureId: item.id))
        #expect(try harness.rows(kind: .notebookDelete).isEmpty)
    }

    @Test("removing a capture whose create is still owed sends the DELETE after that create is confirmed, never before")
    func removingBeforeConfirmationDefersTheDelete() async throws {
        let harness = try await makeHarness(answer: .offline)
        let item = capture(id: "3f2504e0-0000-4000-8000-000000000007")
        #expect(harness.destination.inbox.insert(item) == .imported)
        await harness.sync.upload(from: harness.destination)

        #expect(harness.destination.inbox.remove(id: item.id) == .removed)
        #expect(harness.sync.journalRemoval(captureId: item.id) == .deferredUntilConfirmed)
        #expect(try harness.rows(kind: .notebookDelete).isEmpty)

        await harness.server.answer(.created)
        await harness.sync.upload(from: harness.destination)

        let methods = await harness.server.requests.map(\.method)
        let lastPost = try #require(methods.lastIndex(of: .post))
        let delete = try #require(methods.firstIndex(of: .delete))
        #expect(lastPost < delete)
        #expect(methods.filter { $0 == .delete }.count == 1)
        #expect(try harness.pendingRows().isEmpty)
        #expect(harness.ledgerSubjects().isEmpty)

        // A capture nothing ever journaled has nothing on the server to undo.
        #expect(harness.sync.journalRemoval(captureId: "never-uploaded") == .nothingOnServer)
        #expect(try harness.pendingRows().isEmpty)
    }

    // MARK: - Erasure and identity

    @Test("account erasure leaves the upload state empty when it is read again")
    func accountErasureEmptiesTheUploadState() async throws {
        let harness = try await makeHarness(answer: .created)
        let held = capture(id: "3f2504e0-0000-4000-8000-000000000008")
        let owed = capture(id: "3f2504e0-0000-4000-8000-000000000009")
        #expect(harness.destination.inbox.insert(held) == .imported)
        await harness.sync.upload(from: harness.destination)
        await harness.server.answer(.offline)
        #expect(harness.destination.inbox.insert(owed) == .imported)
        await harness.sync.upload(from: harness.destination)
        #expect(harness.destination.inbox.remove(id: owed.id) == .removed)
        #expect(harness.sync.journalRemoval(captureId: owed.id) == .deferredUntilConfirmed)
        #expect(!harness.ledgerSubjects().isEmpty)
        #expect(!harness.uploadKeys().isEmpty)

        // The account-keyed sweep the erasure runs first reaches every record: each lives under a
        // prefix an existing store case names (`.mutationOutcomeLedger`, `.accountScopedCache`).
        try UserDataWipe.wipe(userId: harness.accountID, context: harness.resources.controller.mainContext)
        #expect(harness.uploadKeys().isEmpty)
        try UserDataWipe.eraseAccountPrivateStore(userId: harness.accountID, resources: harness.resources)
        harness.sync.refreshInAccount()

        #expect(harness.ledgerSubjects().isEmpty)
        #expect(harness.uploadKeys().isEmpty)
        #expect(harness.sync.inAccountIDs.isEmpty)
        #expect(harness.sync.state(of: held.id) == .onThisDevice)
    }

    @Test("an upload state measured for an account is not published once that account's scope has closed")
    func uploadStateIsPublishedForItsOwnSessionOnly() async throws {
        let harness = try await makeHarness(answer: .created, closesScopeAfterDrain: true)

        // Another account's destination never reaches this account's upload.
        let other = makeDestination(fingerprint: accountBFingerprint)
        #expect(other.accountSync == nil)
        #expect(other.inbox.insert(capture(id: "b-capture")) == .imported)
        await harness.sync.upload(from: other)
        #expect(try harness.pendingRows().isEmpty)
        #expect(await harness.server.requests.isEmpty)

        let item = capture(id: "3f2504e0-0000-4000-8000-00000000000a")
        #expect(harness.destination.inbox.insert(item) == .imported)
        await harness.sync.upload(from: harness.destination)

        // The server confirmed it — the ledger says so — but the session the
        // drain ran for ended under it, so nothing about it was painted.
        #expect(harness.ledgerSubjects() == ["capture:\(item.id)"])
        #expect(harness.sync.inAccountIDs.isEmpty)
    }

    // MARK: - Production composition

    @Test("the session graph registers its upload for its own permit, so the session's capture destination reaches it")
    func productionGraphRegistersItsUpload() async throws {
        let graph = try await makeEngagementSeamGraph()
        let destination = CaptureImportDestination(
            fingerprint: AccountFingerprint.of(accountSubject: graph.context.accountID),
            inbox: makeDestination().inbox,
            permit: graph.permit
        )
        #expect(destination.accountSync === graph.captureAccountSync)
        // A destination carrying any other permit is not this session's.
        #expect(makeDestination(fingerprint: destination.fingerprint).accountSync == nil)
    }

    @Test("an import through the app model uploads the capture, and removing it through the model sends the DELETE")
    func appModelImportUploadsAndRemovalDeletes() async throws {
        let account = try await makeLiveAccount()
        let model = account.model
        let destination = try #require(model.sessionCoordinator.activeCaptureDestination)
        let id = "3f2504e0-0000-4000-8000-00000000000b"
        let (outbox, _) = makeOutbox([
            staged(id: id, text: "kept from Safari", attribution: .account(fingerprint: destination.fingerprint)),
        ])

        // Unanswered first: imported to this device, owed to the account.
        CaptureLiveServer.answer(.offline, for: account.token)
        await model.importStagedCaptures(from: outbox)
        #expect(model.capturedItems.map(\.id) == [id])
        #expect(CaptureAccountState(captureID: id, inAccountIDs: model.capturesInAccount) == .onThisDevice)

        // The next foreground pass lands it.
        CaptureLiveServer.answer(.created, for: account.token)
        await model.importStagedCaptures(from: outbox)
        #expect(CaptureAccountState(captureID: id, inAccountIDs: model.capturesInAccount) == .inAccount)
        let posts = CaptureLiveServer.requests(for: account.token).filter { $0.method == "POST" }
        #expect(!posts.isEmpty)
        #expect(posts.allSatisfy { $0.captureId == id })

        model.removeImportedCapture(id: id)
        #expect(model.capturedItems.isEmpty)
        for _ in 0..<400 where !CaptureLiveServer.requests(for: account.token).contains(where: { $0.method == "DELETE" }) {
            try? await Task.sleep(for: .milliseconds(25))
        }
        let deletes = CaptureLiveServer.requests(for: account.token).filter { $0.method == "DELETE" }
        #expect(deletes.map(\.entryId) == ["capture:\(id)"])
    }
}

// MARK: - Harness

/// What the fake notebook route answers a capture POST with.
private enum ServerAnswer: Sendable {
    /// 201 with the entry just written.
    case created
    /// 200 with the STORED entry: first write wins, so its content and
    /// timestamps are the earlier ones, not the ones this request carried.
    case alreadyHeld
    /// No answer reached the app.
    case offline
    /// 400 — the route refused the body.
    case refused
}

@MainActor
private struct Harness {
    let accountID: String
    let resources: AccountPersistenceResources
    let server: CaptureNotebookServer
    let engine: SyncEngine
    let destination: CaptureImportDestination
    let sync: CaptureAccountSync

    func pendingRows() throws -> [PendingMutation] {
        try ModelContext(resources.controller.container).fetch(FetchDescriptor<PendingMutation>())
    }

    func rows(kind: MutationKind) throws -> [PendingMutation] {
        try pendingRows().filter { $0.kind == kind }
    }

    func captureCreates() throws -> [PendingMutation] {
        try rows(kind: .notebookWrite).filter { $0.mutationId.hasPrefix("capture-create:") }
    }

    func ledgerSubjects() -> Set<String> {
        MutationOutcomeLedger.appliedSubjects(
            userId: accountID,
            kind: .notebookWrite,
            in: ModelContext(resources.controller.container)
        )
    }

    /// Every key-value row in this account's store that names a capture, wherever its key lives.
    func uploadKeys() -> [String] {
        let rows = (try? ModelContext(resources.controller.container).fetch(FetchDescriptor<CachedKeyValue>())) ?? []
        return rows.map(\.key).filter { $0.contains("capture") }
    }
}

/// Makes the ledger read fail on demand (V3-08): a SwiftData fetch on an
/// in-memory store cannot be made to fail otherwise.
private final class LedgerSwitch: @unchecked Sendable {
    struct Unreadable: Error {}
    var failing = false
}

@MainActor
private func makeHarness(
    answer: ServerAnswer,
    closesScopeAfterDrain: Bool = false,
    ledger: LedgerSwitch? = nil,
    observesDrains: Bool = false
) async throws -> Harness {
    let accountID = "capture-sync-\(UUID().uuidString.lowercased())"
    let resources = try await InMemoryAccountPersistenceLoader(
        root: FileManager.default.temporaryDirectory.appending(path: "cf-capture-sync-\(UUID().uuidString)")
    ).load(storageNamespace: "capturesync\(UUID().uuidString.prefix(8))")
    let server = CaptureNotebookServer(answer: answer)
    let engine = SyncEngine(apiClient: server, container: resources.controller.container)
    let permit = SessionWorkPermit()
    let sync = CaptureAccountSync(
        accountID: accountID,
        container: resources.controller.container,
        permit: permit,
        readHeld: { account, context in
            if ledger?.failing == true { throw LedgerSwitch.Unreadable() }
            return try CaptureAccountSync.heldIDs(accountID: account, in: context)
        },
        drainStatus: observesDrains ? engine.status : nil,
        handOff: { [engine] in
            await engine.drainPendingWork(userId: accountID)
            if closesScopeAfterDrain { permit.quiesce() }
        }
    )
    return Harness(
        accountID: accountID,
        resources: resources,
        server: server,
        engine: engine,
        destination: makeDestination(fingerprint: AccountFingerprint.of(accountSubject: accountID), permit: permit),
        sync: sync
    )
}

private func capture(id: String, note: String? = nil, url: String? = nil) -> ImportedCapture {
    ImportedCapture(
        id: id,
        kind: .text,
        text: "A line worth keeping",
        userNote: note,
        sourceTitle: "An article",
        sourceURL: url,
        capturedAt: Date(timeIntervalSince1970: 1_790_000_000),
        importedAt: Date(timeIntervalSince1970: 1_790_000_100)
    )
}

/// The W1 capture entry (W1-BE-NOTEBOOK "Contracts → New and extended shapes").
private func captureEntryJSON(captureId: String, content: String, createdAt: String) -> String {
    #"{"entry":{"id":"capture:\#(captureId)","type":"capture","bookId":null,"bookTitle":null,"chapterNumber":null,"chapterTitle":null,"content":"\#(content)","tags":[],"createdAt":"\#(createdAt)","updatedAt":"\#(createdAt)","kind":"text","capturedAt":"2026-09-21T11:58:00.000Z","mutable":true}}"#
}

/// A notebook route that answers each request by what it carries.
private actor CaptureNotebookServer: APIClientProtocol {
    private(set) var requests: [Endpoint] = []
    private var answer: ServerAnswer

    init(answer: ServerAnswer) { self.answer = answer }

    var posts: [Endpoint] { requests.filter { $0.method == .post } }

    func answer(_ next: ServerAnswer) { answer = next }

    func send<T: Decodable & Sendable>(_ endpoint: Endpoint) async throws -> T {
        requests.append(endpoint)
        if endpoint.method == .delete {
            return try JSONDecoder().decode(T.self, from: Data(#"{"deleted":true}"#.utf8))
        }
        let body = (endpoint.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        let captureId = body["captureId"] as? String ?? ""
        switch answer {
        case .offline:
            throw AppError.offline
        case .refused:
            throw AppError.server(code: "invalid_input", message: "refused", requestId: nil)
        case .created:
            let content = body["content"] as? String ?? ""
            let json = captureEntryJSON(captureId: captureId, content: content, createdAt: "2026-09-21T12:00:00.000Z")
            return try JSONDecoder().decode(T.self, from: Data(json.utf8))
        case .alreadyHeld:
            let json = captureEntryJSON(captureId: captureId, content: "the first write", createdAt: "2026-09-01T08:00:00.000Z")
            return try JSONDecoder().decode(T.self, from: Data(json.utf8))
        }
    }
}

// MARK: - Live account (the real production graph)

@MainActor
private struct LiveAccount {
    let model: AppModel
    let token: String
}

@MainActor
private func makeLiveAccount() async throws -> LiveAccount {
    let subject = "capture-sync-live-\(UUID().uuidString)"
    let token = liveIDToken(subject: subject)
    CaptureLiveServer.answer(.offline, for: token)
    let identity = try #require(SessionIdentity(subject: subject, username: "Reader", email: nil, source: .cognitoUserPool))
    let session = SessionManager(
        tokenStore: InMemoryTokenStore(tokens: StoredTokens(
            idToken: token,
            accessToken: "access-\(subject)",
            refreshToken: "refresh-\(subject)",
            expiresAt: Date().addingTimeInterval(3_600)
        )),
        refresher: StubTokenRefresher(),
        hermeticIdentity: identity
    )
    let config = makeTestValidatedConfig()
    let factory = DefaultSessionScopeFactory(
        config: config,
        apiClientFactory: LiveAPIClientFactory(
            config: config.value,
            session: CaptureLiveServer.session(),
            observer: NoopAPIClientObserver()
        ),
        session: session,
        persistenceLoader: InMemoryAccountPersistenceLoader(
            root: FileManager.default.temporaryDirectory.appending(path: "cf-capture-live-\(UUID().uuidString)")
        ),
        reachability: ReachabilityService(),
        backgroundBroker: SessionBackgroundWorkBroker()
    )
    let model = makeTestAppModel(session: session) { context in
        try await factory.make(context: context)
    }
    await model.reconcileCurrentSession()
    try #require(model.hasActiveMatchingSessionScope)
    return LiveAccount(model: model, token: token)
}

private func liveIDToken(subject: String) -> String {
    func encoded(_ json: String) -> String {
        Data(json.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    return encoded(#"{"alg":"none","typ":"JWT"}"#) + "."
        + encoded(#"{"sub":"\#(subject)","name":"Reader"}"#) + ".unsigned"
}

/// The notebook route behind the REAL live networking stack, per account
/// bearer. Every other path answers 404.
private final class CaptureLiveServer: URLProtocol, @unchecked Sendable {
    // `@unchecked`: instances are created and driven by the URL loading
    // system; the only shared state is `accounts`, guarded by its own lock.
    struct Request: Sendable {
        let method: String
        let captureId: String?
        let entryId: String?
    }

    private struct Account {
        var answer: ServerAnswer
        var requests: [Request] = []
    }

    private static let accounts = OSAllocatedUnfairLock(initialState: [String: Account]())

    static func answer(_ answer: ServerAnswer, for token: String) {
        accounts.withLock { $0[token, default: Account(answer: answer)].answer = answer }
    }

    static func requests(for token: String) -> [Request] {
        accounts.withLock { $0[token]?.requests ?? [] }
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CaptureLiveServer.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let token = request.value(forHTTPHeaderField: "Authorization")?
            .replacingOccurrences(of: "Bearer ", with: "") ?? ""
        let (status, body) = respond(url: url, token: token)
        let headers = ["Content-Type": "application/json"]
        if let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func respond(url: URL, token: String) -> (Int, String) {
        let notFound = (404, #"{"error":{"code":"not_found","message":"no route"}}"#)
        guard url.path.hasSuffix("/book/me/notebook"),
              let answer = Self.accounts.withLock({ $0[token]?.answer }) else { return notFound }
        let method = request.httpMethod ?? "GET"
        let fields = (requestBody().flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
        let entryId = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "id" })?.value
        let captureId = fields["captureId"] as? String
        Self.accounts.withLock {
            $0[token]?.requests.append(Request(method: method, captureId: captureId, entryId: entryId))
        }
        switch (method, answer) {
        case ("DELETE", _):
            return (200, #"{"deleted":true}"#)
        case ("POST", .created):
            return (201, captureEntryJSON(captureId: captureId ?? "", content: "kept", createdAt: "2026-09-21T12:00:00.000Z"))
        case ("POST", .alreadyHeld):
            return (200, captureEntryJSON(captureId: captureId ?? "", content: "kept", createdAt: "2026-09-01T08:00:00.000Z"))
        case ("POST", .refused):
            return (400, #"{"error":{"code":"invalid_input","message":"refused"}}"#)
        default:
            return (503, #"{"error":{"code":"unavailable","message":"try later"}}"#)
        }
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read > 0 else { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
