import CoreKit
import Fixtures
import Foundation
import Models
import Networking
import Testing
@testable import LibraryFeature

/// Offline must never be reported as "the account has nothing".
///
/// `LiveLibraryRepository.getSaved()` used to answer `[]` when the device was
/// unreachable. That empty array is indistinguishable from a genuine server
/// answer, so ``SavedBooksStore`` adopted it as CONFIRMED truth: every bookmark
/// disappeared from Home / Library / Discover / Book Detail the moment a
/// refresh ran offline, and the next tap on a book the server still holds as
/// saved was written as a fresh SAVE against a set the app only believed was
/// empty. That is exactly the erasure AGENTS §15 forbids.
///
/// These tests pin the contract at both layers: the transport signals offline,
/// and the store commits only what a server actually answered.
@Suite("Saved lane — offline is unknown, never empty")
struct SavedLaneOfflineTruthTests {

    static let savedBookId = "b-atomic-habits"
    static let savedPath = "/book/me/saved"

    // MARK: - Transport contract

    @Test("getSaved signals offline instead of fabricating an empty saved set")
    func getSavedThrowsOffline() async throws {
        let repository = makeRepository(client: MockAPIClient(), isConnected: { false })

        let error = await captureAppError { _ = try await repository.getSaved() }

        #expect(error?.code == AppError.offline.code)
    }

    @Test("getSaved and toggleSaved answer offline the SAME way")
    func readAndWriteAgreeOffline() async throws {
        let repository = makeRepository(client: MockAPIClient(), isConnected: { false })

        let readError = await captureAppError { _ = try await repository.getSaved() }
        let writeError = await captureAppError {
            _ = try await repository.toggleSaved(bookId: Self.savedBookId, saved: false)
        }

        #expect(readError?.code == AppError.offline.code)
        #expect(readError?.code == writeError?.code)
    }

    @Test("getProgressOverview signals offline instead of answering 'no progress'")
    func getProgressThrowsOffline() async throws {
        let repository = makeRepository(client: MockAPIClient(), isConnected: { false })

        let error = await captureAppError { _ = try await repository.getProgressOverview() }

        #expect(error?.code == AppError.offline.code)
    }

    @Test("online reads still return exactly what the server answered")
    func onlineReadsPassThrough() async throws {
        let client = MockAPIClient()
        try await client.setStub(
            SavedBooksResponse(savedBookIds: [Self.savedBookId]), for: Self.savedPath)
        try await client.setStub(
            ProgressOverviewResponse(progress: []), for: "/book/me/progress")
        let repository = makeRepository(client: client, isConnected: { true })

        #expect(try await repository.getSaved() == [Self.savedBookId])
        #expect(try await repository.getProgressOverview().progress.isEmpty)
    }

    @Test("an account that genuinely saved nothing still gets a confirmed empty set")
    @MainActor
    func genuinelyEmptyAccountConfirms() async throws {
        let client = MockAPIClient()
        try await client.setStub(SavedBooksResponse(savedBookIds: []), for: Self.savedPath)
        let store = SavedBooksStore(
            repository: makeRepository(client: client, isConnected: { true }))

        try await store.load()

        #expect(store.hasConfirmedSet)
        #expect(store.savedBookIds.isEmpty)
        #expect(store.isSaved(Self.savedBookId) == false)
    }

    // MARK: - Store + transport, end to end

    /// The headline regression: refresh while offline, keep every bookmark.
    @Test("an offline refresh keeps the confirmed bookmarks")
    @MainActor
    func offlineRefreshKeepsBookmarks() async throws {
        let probe = ConnectivityProbe(isConnected: true)
        let store = try await makeStore(probe: probe, saved: [Self.savedBookId])
        try await store.load()
        #expect(store.isSaved(Self.savedBookId) == true)

        probe.set(false)
        let error = await captureAppError { try await store.load() }

        #expect(error?.code == AppError.offline.code)
        #expect(store.isSaved(Self.savedBookId) == true)
        #expect(store.confirmedValue(Self.savedBookId) == true)
        #expect(store.hasConfirmedSet)
    }

    /// The other half of the same bug: with the saved set wrongly believed
    /// empty, the next tap writes SAVE for a book the server already holds.
    @Test("after an offline refresh a tap un-saves, never re-saves")
    @MainActor
    func offlineRefreshDoesNotInvertTheNextWrite() async throws {
        let probe = ConnectivityProbe(isConnected: true)
        let client = MockAPIClient()
        try await client.setStub(
            SavedBooksResponse(savedBookIds: [Self.savedBookId]), for: Self.savedPath)
        let store = SavedBooksStore(
            repository: makeRepository(client: client, isConnected: probe.check))
        try await store.load()

        probe.set(false)
        try? await store.load()
        probe.set(true)
        try await client.setStub(SavedBooksResponse(savedBookIds: []), for: Self.savedPath)
        let outcome = await store.toggle(Self.savedBookId)

        #expect(outcome == .confirmed(false))
        let writes = await client.recordedEndpoints.filter { $0.method == .post }
        #expect(writes.count == 1)
        #expect(try savedFlag(of: #require(writes.last)) == false)
        #expect(store.isSaved(Self.savedBookId) == false)
    }

    @Test("reconnecting then refreshing converges on server truth")
    @MainActor
    func reconnectConvergesOnServerTruth() async throws {
        let probe = ConnectivityProbe(isConnected: true)
        let client = MockAPIClient()
        try await client.setStub(
            SavedBooksResponse(savedBookIds: [Self.savedBookId]), for: Self.savedPath)
        let store = SavedBooksStore(
            repository: makeRepository(client: client, isConnected: probe.check))
        try await store.load()

        probe.set(false)
        try? await store.load()
        // Meanwhile the account changed on another device.
        try await client.setStub(
            SavedBooksResponse(savedBookIds: ["b-deep-work"]), for: Self.savedPath)
        probe.set(true)
        try await store.load()

        #expect(store.savedBookIds == ["b-deep-work"])
        #expect(store.isSaved(Self.savedBookId) == false)
    }

    @Test("a non-offline read failure also leaves the confirmed set intact")
    @MainActor
    func failedLoadNeverErasesConfirmedSet() async throws {
        let repository = FakeLibraryRepository(savedBookIds: [Self.savedBookId])
        let store = SavedBooksStore(repository: repository)
        try await store.load()

        await repository.setForcedError(
            .server(code: "internal", message: "boom", requestId: nil))
        let error = await captureAppError { try await store.load() }

        #expect(error != nil)
        #expect(store.hasConfirmedSet)
        #expect(store.savedBookIds == [Self.savedBookId])
    }

    // MARK: - Helpers

    private func makeRepository(
        client: any APIClientProtocol,
        isConnected: @escaping @Sendable () -> Bool
    ) -> LiveLibraryRepository {
        LiveLibraryRepository(
            client: client,
            reachability: ReachabilityService(),
            connectivityCheck: isConnected
        )
    }

    @MainActor
    private func makeStore(
        probe: ConnectivityProbe,
        saved: [String]
    ) async throws -> SavedBooksStore {
        let client = MockAPIClient()
        try await client.setStub(SavedBooksResponse(savedBookIds: saved), for: Self.savedPath)
        return SavedBooksStore(
            repository: makeRepository(client: client, isConnected: probe.check))
    }

    private func savedFlag(of endpoint: Endpoint) throws -> Bool {
        struct Body: Decodable { let bookId: String; let saved: Bool }
        let data = try #require(endpoint.httpBody)
        return try JSONCoding.decoder.decode(Body.self, from: data).saved
    }

    private func captureAppError(
        isolation: isolated (any Actor)? = #isolation,
        _ work: () async throws -> Void
    ) async -> AppError? {
        do {
            try await work()
            return nil
        } catch let error as AppError {
            return error
        } catch {
            return nil
        }
    }
}

/// A flippable connectivity source for `LiveLibraryRepository`'s injected probe.
/// The closure is called from actor-isolated code, so the flag is lock-guarded.
/// concurrency-invariant: `connected` is only ever read/written under `lock`.
private final class ConnectivityProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var connected: Bool

    init(isConnected: Bool) {
        self.connected = isConnected
    }

    var check: @Sendable () -> Bool {
        { [self] in
            lock.lock()
            defer { lock.unlock() }
            return connected
        }
    }

    func set(_ isConnected: Bool) {
        lock.lock()
        defer { lock.unlock() }
        connected = isConnected
    }
}
