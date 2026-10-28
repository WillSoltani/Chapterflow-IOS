/// Key namespace for App Intent ↔ AppModel communication via App Group UserDefaults.
enum IntentKeys {
    /// Legacy offline reading minutes, written only by the deleted Siri
    /// "log reading time" intent (removed with CR2-…-14: it was discoverable
    /// and did nothing). No shipping producer writes this key. It has no owner;
    /// WP-ID-01A preserves any stored value without crediting an account, and
    /// the account purge removes it.
    static let pendingReadingMinutes = "appIntent.pendingReadingMinutes"

    /// Legacy ownerless audio command preserved for WP-ID-01B migration.
    /// Values: `"play"`, `"pause"`. This legacy ownerless command is preserved
    /// without playback changes until WP-ID-01B adds ownership.
    static let audioControlCommand = "audioControlCommand"

    /// Pending navigation action written by P8.9 control intents.
    /// Values: `"startReading"`, `"startReview"`. This legacy ownerless action
    /// is preserved without routing until WP-ID-01B adds ownership.
    static let controlPendingAction = "controlIntent.pendingAction"

    /// Legacy ownerless audio-playing state. WP-ID-01A does not overwrite it
    /// with account-private playback; WP-ID-01B must introduce ownership.
    static let isAudioPlaying = "controlIntent.isAudioPlaying"
}
