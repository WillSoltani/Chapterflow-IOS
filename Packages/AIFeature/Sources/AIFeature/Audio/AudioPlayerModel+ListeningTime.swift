import Foundation
import Networking

// WP-CONTRACT-03 — truthful listening-time accounting.
//
// `POST /book/me/reading-sessions` performs an unconditional
// `ADD totalActiveMs :delta` (`app/app/api/book/_lib/book-metrics-repo.ts:111`)
// onto the SAME daily total the product reports as minutes read, and reads no
// `Idempotency-Key` header. So every millisecond posted from here has to be a
// millisecond the listener actually spent, and it has to be posted at most once.
//
// The previous producer computed `currentGlobalTime - listeningStartTime`, i.e.
// MEDIA position. That inflated two ways:
//   • playback rate — 30 s of wall clock at 2.0x advanced media by 60 s and
//     posted 60000 ms;
//   • seeks — `listeningStartTime` was never re-anchored, so skipping forward
//     ten minutes credited ~600000 ms of listening that never happened.
// Both are gone: this file measures WALL CLOCK through the injected NET-02
// seam and re-anchors on every event that moves the playhead.

extension AudioPlayerModel {

    // MARK: - Measurement

    /// Starts measuring at the current instant, KEEPING whatever the previous
    /// sitting measured and the server has not accepted yet.
    ///
    /// `play()` runs on every chapter change, and it used to replace the
    /// accrual wholesale. That threw away real listening: a chapter finished
    /// offline (or with a failing post in flight) banked its minutes here, and
    /// picking the next chapter — the most ordinary thing a listener does —
    /// silently deleted them. The bank is not chapter-scoped; it is time the
    /// user actually spent, and the deployed route credits it to the DAY
    /// (`…/reading-sessions/route.ts:56-60`), not to a chapter.
    ///
    /// Re-anchoring instead of replacing also keeps an interval that is still
    /// on the wire owned by the sender that holds its token, so its
    /// `confirmPost`/`releasePost` still lands on the accrual that minted it.
    /// ``ReadingSessionAccrual/resume(at:)`` never credits the gap between the
    /// two sittings — only time measured from this instant forward.
    ///
    /// The one place that DOES discard is `stopForSessionBoundary()`: the
    /// account is gone, so its unposted minutes belong to nobody.
    ///
    /// What a carried interval is ATTRIBUTED to: whatever chapter — or book —
    /// is playing when the server finally accepts it. That is exact for the
    /// number the user sees, because the route credits the reading DAY at
    /// user scope (`ADD totalActiveMs :delta`, `book-metrics-repo.ts:111`) and
    /// reads the increment's own `occurredAt` for the day bucket. It is
    /// approximate for the opt-in usage analytics the route also writes, which
    /// tag `deltaMs` with the REQUEST's `bookId` (`route.ts:96-115`): carrying
    /// across a book change can tag one interval to the newer book. Losing the
    /// time outright was the worse answer; flushing at the boundary is part of
    /// the durable hand-off routed to WP-AUDIO-02.
    ///
    /// Carrying is only truthful because ``AudioPlayerModel/play(bookId:chapterNumber:offlineDirectory:startAt:)``
    /// calls ``parkListening()`` before it loads. The bank this resumes on top
    /// of therefore ends at the old chapter's last audible instant; the silent
    /// plan fetch and queue rebuild in between are outside every interval.
    func beginListening() {
        listeningAccrual.resume(at: listeningClock())
    }

    /// Banks the stretch since the previous observation and re-anchors.
    ///
    /// Called on seek, skip, and rate change: the elapsed wall clock up to that
    /// moment is real listening and is kept, while the playhead jump that
    /// follows contributes nothing because position is never consulted.
    /// A no-op while parked, so an idle player can never resume crediting here.
    func observeListening() {
        guard listeningAccrual.isMeasuring else { return }
        listeningAccrual.observeActivity(at: listeningClock())
    }

    /// Banks what was really listened to and STOPS the clock. Everything that
    /// happens after this — a pause, an interruption, an unplugged headphone, a
    /// session boundary, the silent load of the next chapter — contributes zero.
    func parkListening() {
        listeningAccrual.park(at: listeningClock())
    }

    /// Restarts measurement without crediting the parked gap.
    func resumeListening() {
        listeningAccrual.resume(at: listeningClock())
    }

    // MARK: - Heartbeat

    /// Starts the 30-second posting loop.
    ///
    /// The tick only decides *when* to offer time; the accrual decides how
    /// much, and a gap longer than
    /// ``ReadingSessionContract/maxCountedGapSeconds`` (a suspended app) folds
    /// to nothing rather than being credited.
    func startHeartbeat() {
        stopHeartbeat()
        sessionHeartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self, self.acceptsSessionWork else { break }
                self.postAccruedListening("heartbeat")
            }
        }
    }

    func stopHeartbeat() {
        sessionHeartbeatTask?.cancel()
        sessionHeartbeatTask = nil
    }

    // MARK: - Transport

    /// Offers the measured increment to the server, once.
    ///
    /// ``ReadingSessionAccrual/beginPost(at:)`` is single-flight: while an
    /// interval is on the wire a second caller is answered `nil` rather than a
    /// second copy, because the route adds every delivery it receives. Time is
    /// released on acceptance — and on a cancellation that reached the wire,
    /// which is indistinguishable from acceptance on a route with no
    /// idempotency key; a genuine failure re-offers the SAME interval (same
    /// token, same `deltaMs`) on the next tick instead of losing it.
    func postAccruedListening(_ event: String) {
        guard acceptsSessionWork else { return }
        guard let post = listeningAccrual.beginPost(at: listeningClock()) else { return }
        let taskID = UUID()
        sessionEventTasks[taskID] = Task { @MainActor [weak self, player, sessionId] in
            let accepted = await player.postListeningSession(
                event: event,
                sessionId: sessionId,
                // Wall-clock milliseconds, already clamped to the deployed
                // 1…3_600_000 range by the accrual.
                listeningSeconds: Double(post.deltaMs) / 1000
            )
            guard let self else { return }
            if accepted {
                self.listeningAccrual.confirmPost(post.token)
            } else {
                // Provably unrecorded: nothing reached the wire, or the server
                // refused it. The listening accrual is never handed off — no
                // durable owner exists for listening time — so the release
                // always keeps the interval here for the next tick and answers
                // `nil`.
                _ = self.listeningAccrual.releasePost(post.token)
            }
            self.sessionEventTasks.removeValue(forKey: taskID)
        }
    }

    /// Awaits every session post currently in flight.
    ///
    /// Test seam. Production joins these tasks only at a lifecycle boundary
    /// (``AudioPlayerModel/pauseForSessionBoundary()`` /
    /// ``AudioPlayerModel/stopForSessionBoundary()``, which cancel them), but a
    /// test that asserts what reached the WIRE has to observe the hand-off
    /// itself: the accrual's own bookkeeping stays truthful even if the number
    /// is inflated on its way to `postListeningSession`.
    func awaitSessionPosts() async {
        while let (taskID, task) = sessionEventTasks.first {
            await task.value
            sessionEventTasks.removeValue(forKey: taskID)
        }
    }
}
