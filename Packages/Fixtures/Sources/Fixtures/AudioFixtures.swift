import Foundation
import Models

public extension Fixtures {

    // MARK: - Audio narration

    /// A pre-decoded audio narration plan for Atomic Habits ch.1.
    ///
    /// `audio_plan.json` is the DEPLOYED shape of `GET …/audio?mode=plan`: the
    /// raw plan (`audio/route.ts:549`, no `{ plan }` envelope) whose segments
    /// carry `type` (`audio-narration-core.ts:537-561`). Values are synthetic.
    /// Like the route, it sends no chapter or book title, so a surface built on
    /// it shows the "Chapter N" fallback rather than an invented title.
    static let audioPlan: AudioNarrationPlan = load("audio_plan")
}
