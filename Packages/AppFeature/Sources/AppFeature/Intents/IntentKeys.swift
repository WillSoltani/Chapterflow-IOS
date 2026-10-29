/// Key namespace for App Intent ↔ AppModel communication via App Group UserDefaults.
enum IntentKeys {
    /// Legacy offline reading minutes, written only by the deleted Siri
    /// "log reading time" intent (removed with CR2-…-14: it was discoverable
    /// and did nothing). No shipping producer writes this key. It has no owner;
    /// WP-ID-01A preserves any stored value without crediting an account, and
    /// the account purge removes it.
    static let pendingReadingMinutes = "appIntent.pendingReadingMinutes"

    /// Legacy ownerless audio command. Values: `"play"`, `"pause"`. It is
    /// preserved without playback changes. WP-ID-01B gave the widget snapshot
    /// an owner, not this key, and no shipping producer writes it; whatever
    /// registers an audio control must give it an owner first.
    static let audioControlCommand = "audioControlCommand"

    /// Pending navigation action written by P8.9 control intents.
    /// Values: `"startReading"`, `"startReview"`. This legacy ownerless action
    /// is preserved without routing. The controls stay unregistered and their
    /// intents write nothing; WP-ID-01B did not give this key an owner.
    static let controlPendingAction = "controlIntent.pendingAction"

    /// Legacy ownerless audio-playing state. WP-ID-01A does not overwrite it
    /// with account-private playback, and WP-ID-01B did not give it an owner;
    /// an audio control must introduce ownership before it reads this.
    static let isAudioPlaying = "controlIntent.isAudioPlaying"
}
