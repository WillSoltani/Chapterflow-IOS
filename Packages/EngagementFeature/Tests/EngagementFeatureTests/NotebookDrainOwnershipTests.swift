import CoreKit
import Foundation
import Models
import Networking
import Persistence
import SwiftData
import SyncEngine
import Testing
@testable import EngagementFeature

/// W3-NOTEBOOK (CR2-persistence-schema-and-data-actors-02) — the outbox drains
/// without the screen, Try Again really retries, and a queued delete stays
/// hidden until the server settles it.
///
/// At the base nothing in production called `NotebookModel.drainPendingMutations`,
/// Try Again re-armed only rows already at the retry ceiling (so a fresh failure
/// was never re-sent), and a refresh brought an offline-deleted entry back.
@Suite("Notebook drain ownership", .serialized)
struct NotebookDrainOwnershipTests {

    private typealias Support = NotebookUnifiedOutboxTests

    // MARK: L — drain without the screen, and a real Try Again

    @Test("a delete queued offline is sent by the next SyncEngine drain with no NotebookModel alive; Try Again after a fresh 500 re-sends the row")
    @MainActor
    func engineDrainsWithoutTheScreenAndTryAgainResends() async throws {
        let container = try Support.container()
        let server = Support.Server(entries: Support.entries)
        let (repo, engine) = Support.journaledRepo(server, container: container, connected: false)

        // Offline: journaled, nothing sent, no model anywhere.
        #expect(try await repo.deleteEntry(entryId: Support.highlightId) == .queued)
        #expect(await server.mutations().isEmpty)

        // Reconnect / foreground / session start all run the engine's drain.
        await engine.drainAndWait(userId: Support.account)
        #expect(await server.mutations().map(\.method) == [.delete])
        #expect(try Support.rows(in: container).isEmpty)

        // A fresh failure (one attempt, far below the ceiling)…
        _ = try await repo.editEntry(entryId: Support.noteId, content: "second thought", tags: [])
        await server.failMutations(with: .server(code: "boom", message: "", requestId: nil))
        await engine.drainAndWait(userId: Support.account)
        let failed = try #require(try Support.rows(in: container).first)
        #expect(failed.statusRaw == "failed")
        #expect(failed.attemptCount == 1)
        let model = NotebookModel(repository: repo)
        await model.load().value
        // …is a row Try Again can land, so Try Again is offered…
        #expect(model.retryableBlockedCount == 1)
        let before = await server.mutations().count

        // …and Try Again re-sends it.
        await server.failMutations(with: nil)
        await model.retryBlockedMutations()

        #expect(await server.mutations().count == before + 1)
        #expect(await server.mutations().last?.method == .patch)
        #expect(try Support.rows(in: container).isEmpty)
        #expect(model.retryableBlockedCount == 0)
        #expect(model.blockedMutationCount == 0)
    }

    @Test("Try Again is offered only when a failed or retry-ceilinged row exists; a held unrepresentable row offers none")
    func tryAgainIsOfferedOnlyForRowsARetryCanLand() async throws {
        let container = try Support.container()
        let context = ModelContext(container)
        context.insert(try Support.row(.highlightWrite, Support.highlightCreate,
                                       held: "sync.quarantine.unrepresentable_on_deployed_contract"))
        try context.save()
        let (repo, _) = Support.journaledRepo(Support.Server(entries: Support.entries), container: container, connected: true)

        let measured = await repo.unsavedWrites()

        #expect(measured == NotebookUnsavedWrites(unsaved: 1, retryable: 0))
    }

    // MARK: M — a queued delete stays hidden

    @Test("a refresh whose server list still contains an entry with a queued delete does not show it; a refused delete brings it back with a failure")
    @MainActor
    func queuedDeleteStaysHiddenAndARefusalBringsItBack() async throws {
        let container = try Support.container()
        let server = Support.Server(entries: Support.entries)
        let (repo, engine) = Support.journaledRepo(server, container: container, connected: false)
        let model = NotebookModel(repository: repo)
        await model.load().value
        #expect(model.allEntries.map(\.entryId).contains(Support.highlightId))

        await model.deleteEntry(entryId: Support.highlightId)
        #expect(model.mutationNotice == .queuedOffline)
        #expect(!model.allEntries.map(\.entryId).contains(Support.highlightId))

        // The server still lists it: the delete has not reached it yet.
        await model.refresh()
        #expect(!model.allEntries.map(\.entryId).contains(Support.highlightId))

        // A transient failure keeps the delete owed, and the entry hidden.
        await server.failMutations(with: .server(code: "boom", message: "", requestId: nil))
        await engine.drainAndWait(userId: Support.account)
        await model.refresh()
        #expect(!model.allEntries.map(\.entryId).contains(Support.highlightId))

        // The server refuses it: the entry comes back, marked not saved, and
        // the banner counts it.
        await server.failMutations(with: .notFound)
        await engine.drainAndWait(userId: Support.account)
        await model.refresh()
        #expect(model.allEntries.map(\.entryId).contains(Support.highlightId))
        #expect(model.isUnsynced(Support.highlightId))
        #expect(model.blockedMutationCount == 1)
    }

    @Test("a delete the server refuses at once leaves the entry on screen with the failure shown")
    @MainActor
    func liveRefusalKeepsTheEntryAndSaysSo() async throws {
        let container = try Support.container()
        let server = Support.Server(entries: Support.entries)
        await server.failMutations(with: .notFound)
        let (repo, _) = Support.journaledRepo(server, container: container, connected: true)
        let model = NotebookModel(repository: repo)
        await model.load().value

        await model.deleteEntry(entryId: Support.highlightId)

        #expect(model.allEntries.map(\.entryId).contains(Support.highlightId))
        #expect(model.mutationNotice == .writeFailed)
        #expect(model.isUnsynced(Support.highlightId))
        #expect(model.blockedMutationCount == 1)
    }
}
