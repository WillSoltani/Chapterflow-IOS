import Foundation

// MARK: - TokenMirrorDebt

/// A token mirror delete the session could not confirm.
///
/// The unconditional session ends (`failClosed`, `transitionToSignedOut`) have
/// no way to refuse: the session is over either way. A Keychain item that
/// survives one of them is recorded here and settled before the next
/// restoration, so it can never be read back as evidence of a session.
///
/// Holds no token, account or identifier: one fact, "the item may still be there".
@MainActor
protocol TokenMirrorDebtStoring: Sendable {
    /// `true` while a surviving item has not been confirmed gone.
    var isOwed: Bool { get }
    func record()
    /// Clears the debt. Only a re-read that found no item, or a save that
    /// replaced it, may call this.
    func settle()
}

/// Device-level store: it must outlive the process, and no account owns it.
/// Global-actor isolation is what makes it `Sendable`.
@MainActor
struct UserDefaultsTokenMirrorDebtStore: TokenMirrorDebtStoring {
    static let key = "com.chapterflow.auth.tokenMirrorDebt"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isOwed: Bool { defaults.bool(forKey: Self.key) }

    func record() {
        defaults.set(true, forKey: Self.key)
    }

    func settle() {
        defaults.removeObject(forKey: Self.key)
    }
}

/// Records nothing and owes nothing. For call sites outside a real session
/// lifecycle (previews, isolated tests).
@MainActor
struct NoopTokenMirrorDebtStore: TokenMirrorDebtStoring {
    var isOwed: Bool { false }
    func record() {}
    func settle() {}
}

// MARK: - SessionEndRecords

/// What a session end leaves on the device for the next launch or the entry
/// surface to read.
///
/// `AuthService`'s public initializer, the one production uses, carries the
/// device records, so no composition step can leave them unwired. Its seam
/// initializer defaults to the inert records, so a scripted session in a test
/// never writes to the process's `UserDefaults.standard`.
@MainActor
struct SessionEndRecords {
    let notices: any AccountLifecycleNoticeStoring
    let mirrorDebt: any TokenMirrorDebtStoring

    static func device(defaults: UserDefaults = .standard) -> SessionEndRecords {
        SessionEndRecords(
            notices: UserDefaultsAccountLifecycleNoticeStore(defaults: defaults),
            mirrorDebt: UserDefaultsTokenMirrorDebtStore(defaults: defaults)
        )
    }

    static var inert: SessionEndRecords {
        SessionEndRecords(notices: NoopAccountLifecycleNoticeStore(), mirrorDebt: NoopTokenMirrorDebtStore())
    }
}
