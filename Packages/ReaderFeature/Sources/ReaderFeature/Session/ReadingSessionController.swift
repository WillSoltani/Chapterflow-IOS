import Foundation
import CoreKit

/// Sole owner of one reader screen's reading-session lifecycle.
///
/// The reader model delegates start / heartbeat / end to this type so exactly one
/// object decides whether a session exists. That single ownership is what makes
/// the following invariants checkable (WP-READER-02):
///
/// - **Exactly one `end` per `start`.** The active session is *claimed* (set to
///   `nil`) synchronously on the main actor before the `end` call is awaited, so a
///   repeated `onDisappear`, a re-entrant `load()`, and a teardown racing each
///   other can never post two `end` events for one session.
/// - **No orphaned sessions.** Starting while a session is active ends the previous
///   one first; lifecycle operations run in FIFO order through `enqueue`, so a
///   rapid open/close/open cannot interleave into `start, start, end`.
/// - **Nothing outlives the account session.** Every heartbeat tick re-validates the
///   ``SessionWorkPermit`` and stops the loop when the scope is quiesced or
///   invalidated — account A's reading time is never posted with account B's
///   credentials. The loop also exits when its owner is deallocated, so no timer
///   survives the screen that created it.
/// - **No reading-time inflation.** Heartbeats are suppressed after
///   ``inactivityThreshold`` seconds without reader activity, and a session that
///   is already closed never heartbeats again.
@MainActor
final class ReadingSessionController {

    /// Seconds of reader inactivity after which heartbeats are suppressed.
    /// Avoids counting idle time (e.g. the reader walked away with the app open).
    nonisolated static let inactivityThreshold: TimeInterval = 60

    /// A session the server has acknowledged (or attempted) for one chapter.
    private struct ActiveSession {
        let chapterId: String
        let sessionId: String?
    }

    // MARK: - Dependencies

    private let bookId: String
    private let repository: any ReaderRepository
    private let workPermit: SessionWorkPermit
    /// Wall-clock seam for activity accounting. Tests inject a controllable clock
    /// so inactivity suppression is provable without waiting a real minute.
    private let now: @Sendable () -> Date

    // MARK: - State

    private var activeSession: ActiveSession?
    private var lifecycleTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var lastActivityDate: Date = .distantPast

    /// Interval between heartbeats. Production is 30 s; tests shorten it.
    var heartbeatInterval: Duration = .seconds(30)

    // MARK: - Init

    init(
        bookId: String,
        repository: any ReaderRepository,
        workPermit: SessionWorkPermit,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.bookId = bookId
        self.repository = repository
        self.workPermit = workPermit
        self.now = now
    }

    // MARK: - Activity

    /// Records reader activity so the heartbeat loop keeps counting.
    func markActivity() {
        lastActivityDate = now()
    }

    // MARK: - Lifecycle

    /// Opens a session for `chapterId`, closing any session already open.
    ///
    /// Safe to call repeatedly: operations are serialized, so `start` following an
    /// earlier `start` always produces `end(previous)` then `start(new)`.
    func start(chapterId: String, ticket: UInt64) {
        markActivity()
        enqueue { [weak self] in
            guard let self else { return }
            await self.closeActiveSession(ticket: ticket)
            guard (try? self.workPermit.validate(ticket)) != nil else { return }

            let sessionId = await self.repository.startReadingSession(
                bookId: self.bookId,
                chapterId: chapterId
            )
            guard !Task.isCancelled else {
                await self.postEnd(chapterId: chapterId, sessionId: sessionId, ticket: ticket)
                return
            }
            guard (try? self.workPermit.validate(ticket)) != nil else {
                // The account scope died while the session was opening. We cannot
                // post the matching `end` — the request would carry the next
                // account's credentials — so drop the session locally and let the
                // server expire it rather than crediting the wrong reader.
                return
            }
            self.activeSession = ActiveSession(chapterId: chapterId, sessionId: sessionId)
            self.startHeartbeats(ticket: ticket)
        }
    }

    /// Closes the active session, if any, exactly once.
    func end(ticket: UInt64?) {
        stopHeartbeats()
        enqueue { [weak self] in
            guard let self else { return }
            await self.closeActiveSession(ticket: ticket)
        }
    }

    // MARK: - Heartbeats

    /// Starts the heartbeat loop for the currently active session.
    private func startHeartbeats(ticket: UInt64) {
        stopHeartbeats()
        guard activeSession != nil else { return }
        let interval = heartbeatInterval
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                // The owner is gone: the loop must not outlive the screen.
                guard let self else { return }
                // The account scope changed (sign-out / A→B): stop, never post.
                guard (try? self.workPermit.validate(ticket)) != nil else { return }
                // The session was closed: a closed session never heartbeats again.
                guard let session = self.activeSession else { return }
                guard self.now().timeIntervalSince(self.lastActivityDate)
                    < Self.inactivityThreshold else { continue }
                await self.repository.postReadingHeartbeat(
                    bookId: self.bookId,
                    chapterId: session.chapterId,
                    sessionId: session.sessionId
                )
            }
        }
    }

    /// Stops the heartbeat loop. Idempotent.
    func stopHeartbeats() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    // MARK: - Private

    /// Claims the active session on the main actor and then posts its `end`.
    ///
    /// The claim happens before the first suspension point, which is what makes
    /// `end` exactly-once under concurrent callers.
    private func closeActiveSession(ticket: UInt64?) async {
        guard let session = activeSession else { return }
        activeSession = nil
        stopHeartbeats()
        await postEnd(chapterId: session.chapterId, sessionId: session.sessionId, ticket: ticket)
    }

    private func postEnd(chapterId: String, sessionId: String?, ticket: UInt64?) async {
        // Without a live ticket the write would be attributed to whichever account
        // is signed in now — drop it instead of crediting the wrong reader.
        guard let ticket, (try? workPermit.validate(ticket)) != nil else { return }
        await repository.endReadingSession(
            bookId: bookId,
            chapterId: chapterId,
            sessionId: sessionId
        )
    }

    /// Serializes lifecycle operations so they can never interleave.
    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = lifecycleTask
        lifecycleTask = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }
}
