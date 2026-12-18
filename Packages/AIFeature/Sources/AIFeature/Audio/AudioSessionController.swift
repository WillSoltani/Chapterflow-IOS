import Foundation

#if canImport(UIKit)
@preconcurrency import AVFoundation
#endif

// MARK: - The audio session, behind a seam the host lane can execute (CL-020, CL-085)
//
// `AVAudioSession` exists only on iOS, and `swift test` runs on the macOS host.
// When the player talked to it directly, every rule about the session — when it
// is activated, when it is released, what an interruption does — lived inside
// `#if canImport(UIKit)` and was compiled out of every lane the gate runs. So the
// rules are stated here in platform-neutral terms and ``AudioPlayerModel`` applies
// them to whatever controller it was given. Tests hand it a recorder; production
// hands it ``SystemAudioSessionController``, which is deliberately thin: it
// forwards three calls to `AVAudioSession` and turns three notifications into
// ``AudioSessionEvent``s, and does nothing else.

/// What the system tells the player about its audio session.
public enum AudioSessionEvent: Sendable, Equatable {
    /// Another audio client (a call, an alarm, Siri) took the session.
    case interruptionBegan
    /// The interruption is over. `shouldResume` is the system's own advice,
    /// `AVAudioSession.InterruptionOptions.shouldResume`.
    case interruptionEnded(shouldResume: Bool)
    /// The output route changed.
    case routeChanged(AudioRouteChangeReason)
    /// The media server restarted: every audio object the app held is invalid.
    case mediaServicesReset
}

/// The one route-change distinction playback acts on.
public enum AudioRouteChangeReason: Sendable, Equatable {
    /// The device audio was playing through went away (headphones unplugged, a
    /// Bluetooth device out of range). Playing on through the speaker is the
    /// thing the listener did not ask for.
    case oldDeviceUnavailable
    /// Every other reason, which changes nothing about playback.
    case other
}

/// The audio session operations the player performs, and the events it reacts to.
///
/// Main-actor isolated because ``AudioPlayerModel`` is, and because the calls
/// are synchronous: activation has to have happened BEFORE the first audible
/// sample, so it cannot be a fire-and-forget hop.
@MainActor
public protocol AudioSessionControlling: AnyObject {
    /// `setCategory(.playback, mode: .spokenAudio)`.
    func setSpokenAudioPlaybackCategory() throws
    /// `setActive(true)`.
    func activate() throws
    /// `setActive(false, options: .notifyOthersOnDeactivation)`: tells the audio
    /// the listener was playing before they pressed Listen that it may resume.
    func deactivateNotifyingOthers() throws
    /// A fresh stream of session events. The stream ends when its consumer is
    /// cancelled, which is how a session boundary releases the observers.
    func events() -> AsyncStream<AudioSessionEvent>
}

/// The production controller: `AVAudioSession.sharedInstance()` on iOS.
///
/// On a platform without `AVAudioSession` (the macOS host `swift test` runs on)
/// every call is a no-op and the event stream finishes at once — the host lanes
/// exercise the player's RULES through a recorder instead, and the one thing this
/// type adds, decoding the notifications' `userInfo`, is UNEVALUABLE there.
@MainActor
public final class SystemAudioSessionController: AudioSessionControlling {

    public init() {}

    public func setSpokenAudioPlaybackCategory() throws {
        #if canImport(UIKit)
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [])
        #endif
    }

    public func activate() throws {
        #if canImport(UIKit)
        try AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    public func deactivateNotifyingOthers() throws {
        #if canImport(UIKit)
        try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    public func events() -> AsyncStream<AudioSessionEvent> {
        #if canImport(UIKit)
        AsyncStream { continuation in
            let observers = [
                Self.forward(AVAudioSession.interruptionNotification, to: continuation) { info in
                    guard let raw = info?[AVAudioSessionInterruptionTypeKey] as? UInt,
                          let type = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
                    switch type {
                    case .began:
                        return .interruptionBegan
                    case .ended:
                        let options = AVAudioSession.InterruptionOptions(
                            rawValue: info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                        )
                        return .interruptionEnded(shouldResume: options.contains(.shouldResume))
                    @unknown default:
                        return nil
                    }
                },
                Self.forward(AVAudioSession.routeChangeNotification, to: continuation) { info in
                    guard let raw = info?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                          let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return nil }
                    return .routeChanged(reason == .oldDeviceUnavailable ? .oldDeviceUnavailable : .other)
                },
                Self.forward(AVAudioSession.mediaServicesWereResetNotification, to: continuation) { _ in
                    .mediaServicesReset
                }
            ]
            continuation.onTermination = { _ in observers.forEach { $0.cancel() } }
        }
        #else
        AsyncStream { $0.finish() }
        #endif
    }

    #if canImport(UIKit)
    /// One notification name, decoded on the main actor into at most one event.
    /// Only the scalar `userInfo` values are read, so nothing non-`Sendable`
    /// leaves the loop.
    private static func forward(
        _ name: Notification.Name,
        to continuation: AsyncStream<AudioSessionEvent>.Continuation,
        decode: @escaping @MainActor ([AnyHashable: Any]?) -> AudioSessionEvent?
    ) -> Task<Void, Never> {
        Task { @MainActor in
            for await notification in NotificationCenter.default.notifications(named: name) {
                if let event = decode(notification.userInfo) { continuation.yield(event) }
            }
        }
    }
    #endif
}
