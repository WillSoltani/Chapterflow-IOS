import Foundation

// MARK: - How this model learns what the actor did
//
// Relocated from `AudioPlayerModel.swift` (which is at its 600-line budget).
//
// There are TWO channels, and they are not interchangeable:
//
//  • The stream below carries everything the actor decides on its own — a
//    segment boundary, an expiry recovery, a chapter end, an item failure. It is
//    the only way to hear about those, and it is subscribed by a task.
//  • An AWAITED call (`play(bookId:…)`) additionally ADOPTS the actor's snapshot
//    when it returns. Subscription happens in a `Task` created in `init`, so a
//    load that finishes before that task first runs announces into a stream
//    nobody is reading yet, and the announcement is delivered to nobody. That
//    window was mostly hidden by the network round trip inside every load; a
//    chapter played from a DOWNLOAD has no round trip, so it opened wide, and
//    the mini-player sat on "Preparing audio…" over audio that was already
//    playing (WP-AUDIO-OFFLINE-01).
//
// Adoption goes through `handle(_:)`, the same code path the stream drives, so a
// later duplicate announcement settles on the values already applied rather than
// re-running anything.
extension AudioPlayerModel {

    func observePlayerUpdates() async {
        for await update in await player.updates() {
            handle(update)
        }
    }
}
