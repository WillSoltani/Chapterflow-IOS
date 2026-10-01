import Foundation
import CoreKit
import Networking
import os

/// The reflection wire behind ``LiveSocialRepository`` (CL-114, invariants 1, 2,
/// 6 and 7; the CL-065 `getReflections` client half).
///
/// It keeps no state: the client, the account's outbox and the work permit
/// are the repository's, so it lives and ends with the session scope.
///
/// - A history read either returns what the server listed or throws (the
///   deployed 405, a 5xx, an unreadable body, offline). It is never `[]` for a
///   failure.
/// - A save reports only what that attempt established
///   (``ReflectionSaveOutcome``), and keeps the reflection on the device until
///   the server is known to hold its text or refused it.
/// - A queued item is sent only with its own `exampleId`; one without is never
///   sent and never deleted.
struct ReflectionSaveFlow: Sendable {
    let client: any APIClientProtocol
    let outbox: ReflectionOutbox
    let workPermit: SessionWorkPermit
    private let logger = Logger(subsystem: "com.chapterflow.ios", category: "ReflectionSaveFlow")

    init(client: any APIClientProtocol, outbox: ReflectionOutbox, workPermit: SessionWorkPermit) {
        self.client = client
        self.outbox = outbox
        self.workPermit = workPermit
    }

    // MARK: - History

    /// `GET /book/me/reflections/{bookId}/{n}`, one reflection per example.
    ///
    /// After a successful read, a local item whose text the server now holds
    /// for its example leaves the outbox (it is confirmed), and a `.sent` item
    /// the server does not hold turns `.pending` again: that server does not
    /// have it, so it is not saved yet.
    func history(bookId: String, chapterN: Int) async throws -> [ChapterReflection] {
        let response: ReflectionsResponse = try await client.send(
            Endpoints.getReflections(bookId: bookId, chapterN: chapterN)
        )
        try await settle(against: response.reflections, bookId: bookId, chapterN: chapterN)
        return response.reflections
    }

    private func settle(against server: [ChapterReflection], bookId: String, chapterN: Int) async throws {
        let held = Dictionary(
            server.compactMap { reflection in reflection.exampleId.map { ($0, Self.normalized(reflection.text)) } },
            uniquingKeysWith: { _, latest in latest }
        )
        var confirmed: Set<String> = []
        var notHeld: [PendingReflectionItem] = []
        for item in await outbox.all(bookId: bookId, chapterN: chapterN) {
            guard let exampleId = item.exampleId,
                  item.syncState == .pending || item.syncState == .sent else { continue }
            if held[exampleId] == Self.normalized(item.text) {
                confirmed.insert(item.localId)
            } else if item.syncState == .sent {
                var unsaved = item
                unsaved.syncState = .pending
                notHeld.append(unsaved)
            }
        }
        guard !confirmed.isEmpty || !notHeld.isEmpty else { return }
        let ticket = try workPermit.begin()
        try await outbox.removeAll(localIds: confirmed, ticket: ticket)
        for item in notHeld { try await outbox.update(item, ticket: ticket) }
    }

    // MARK: - Save

    /// Saves `text` for `exampleId`. The item is written to the outbox before
    /// the send, so a save in flight survives the app being killed.
    ///
    /// A save that is not refused supersedes any earlier local item for the
    /// same example: the server keeps one reflection per example, and the
    /// reader just replaced it. A refused save changes nothing that was there.
    func save(bookId: String, chapterN: Int, exampleId: String, text: String) async throws -> ReflectionSaveOutcome {
        let ticket = try workPermit.begin()
        let item = PendingReflectionItem(bookId: bookId, chapterN: chapterN, exampleId: exampleId, text: text)
        try await outbox.append(item, ticket: ticket)
        let superseded = Set(
            await outbox.all(bookId: bookId, chapterN: chapterN)
                .filter { $0.exampleId == exampleId && $0.localId != item.localId }
                .map(\.localId)
        )

        let response: PostReflectionResponse
        do {
            response = try await client.send(
                Endpoints.postReflection(bookId: bookId, chapterN: chapterN, exampleId: exampleId, text: text)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            switch ReflectionSaveFailure(error) {
            case .rejected(let rejection):
                try await outbox.removeAll(localIds: [item.localId], ticket: ticket)
                return .rejected(rejection)
            case .retryable:
                logger.warning("Reflection save not confirmed; kept pending for a later load")
                try await outbox.removeAll(localIds: superseded, ticket: ticket)
                return .pending(item)
            }
        }

        if let stored = response.reflection {
            try await outbox.removeAll(localIds: superseded.union([item.localId]), ticket: ticket)
            return .saved(stored, award: response.award)
        }
        var sent = item
        sent.syncState = .sent
        try await outbox.update(sent, ticket: ticket)
        try await outbox.removeAll(localIds: superseded, ticket: ticket)
        return .sentUnconfirmed(sent, award: response.award)
    }

    // MARK: - Retry

    /// Sends each `.pending` item that names its example, once. A final
    /// refusal turns the item `.rejected` (kept, with its reason); anything
    /// else leaves it pending. An item without `exampleId` is skipped, never
    /// sent with a guessed id and never deleted. Nothing here asks for AI
    /// feedback (invariant 20).
    func syncPending(bookId: String, chapterN: Int) async throws -> [PendingReflectionItem] {
        let ticket = try workPermit.begin()
        let queued = await outbox.all(bookId: bookId, chapterN: chapterN)
        for item in queued where item.syncState == .pending {
            guard let exampleId = item.exampleId else { continue }
            let response: PostReflectionResponse
            do {
                response = try await client.send(
                    Endpoints.postReflection(bookId: bookId, chapterN: chapterN, exampleId: exampleId, text: item.text)
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if case .rejected(let rejection) = ReflectionSaveFailure(error) {
                    var refused = item
                    refused.syncState = .rejected
                    refused.rejection = rejection
                    try await outbox.update(refused, ticket: ticket)
                }
                continue
            }
            if response.reflection != nil {
                try await outbox.removeAll(localIds: [item.localId], ticket: ticket)
            } else {
                var sent = item
                sent.syncState = .sent
                try await outbox.update(sent, ticket: ticket)
            }
        }
        return await outbox.all(bookId: bookId, chapterN: chapterN)
    }

    /// The text as the server stores it (trimmed), for comparing.
    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
