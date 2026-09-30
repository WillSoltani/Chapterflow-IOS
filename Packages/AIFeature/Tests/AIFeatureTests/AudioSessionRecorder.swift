import Foundation
@testable import AIFeature

/// A recording ``AudioSessionControlling``: every call the model makes, in
/// order, plus a way to inject a failure and to deliver system events.
///
/// This is what lets the host `swift test` lane EXECUTE the session rules
/// (CL-020, CL-085). The production controller's own work — forwarding to
/// `AVAudioSession` and decoding notification `userInfo` — is iOS-only and is
/// not evaluated here.
@MainActor
final class RecordingAudioSession: AudioSessionControlling {

    enum Call: Equatable, CustomStringConvertible {
        case setCategory
        case activate
        case deactivateNotifyingOthers

        var description: String {
            switch self {
            case .setCategory: return "setCategory(.playback, .spokenAudio)"
            case .activate: return "setActive(true)"
            case .deactivateNotifyingOthers: return "setActive(false, .notifyOthersOnDeactivation)"
            }
        }
    }

    struct Refused: Error, LocalizedError {
        var errorDescription: String? { "session refused (test)" }
    }

    private(set) var calls: [Call] = []
    var failsCategory = false
    var failsActivation = false
    private var continuations: [AsyncStream<AudioSessionEvent>.Continuation] = []

    func setSpokenAudioPlaybackCategory() throws {
        calls.append(.setCategory)
        if failsCategory { throw Refused() }
    }

    func activate() throws {
        calls.append(.activate)
        if failsActivation { throw Refused() }
    }

    func deactivateNotifyingOthers() throws {
        calls.append(.deactivateNotifyingOthers)
    }

    func events() -> AsyncStream<AudioSessionEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: AudioSessionEvent.self)
        continuations.append(continuation)
        return stream
    }

    /// Delivers `event` to every live subscriber, as the system would.
    func send(_ event: AudioSessionEvent) {
        continuations.forEach { $0.yield(event) }
    }

    var hasSubscriber: Bool { !continuations.isEmpty }

    /// Whether anything asked for the session to be taken.
    var activatedAnything: Bool { calls.contains(.setCategory) || calls.contains(.activate) }

    func forgetCalls() { calls.removeAll() }
}

/// Bounded waits shared by the session suites.
///
/// Wall-clock polls rather than yields, for the reason
/// `AudioListenEntryTruthTests.settle` gives: the model's stream consumer is a
/// main-actor task, and under `--parallel` a yield-bounded gate can spend its
/// whole budget without letting that task run. ~2 s, then the caller's
/// assertion fails — never a hang.
@MainActor
enum AudioSessionWait {
    static func until(_ condition: @MainActor () -> Bool, maxPolls: Int = 2_000) async -> Bool {
        for _ in 0..<maxPolls {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    /// Waits for the model's own actor subscription (see
    /// `AudioListenEntryTruthTests.awaitSubscriber`).
    static func subscriber(_ model: AudioPlayerModel) async -> Bool {
        for _ in 0..<2_000 {
            if await model.player.awaitSubscriberForTest(maxYields: 0) { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return await model.player.awaitSubscriberForTest(maxYields: 0)
    }

    /// Lets tasks the model started in `init` (or a resume) run, so an eager
    /// activation scheduled there would be recorded before the assertion.
    static func quiesce() async {
        for _ in 0..<50 { try? await Task.sleep(for: .milliseconds(1)) }
    }
}
