import Foundation
import Observation
import CoreKit

/// Observable model driving ``PrivacySettingsView``: the two things a reading
/// partner may see (``PartnerVisibility``), as the server stores them.
///
/// - The toggles load from `settings.privacy.publicProfile` of
///   `GET /book/me/settings`. An absent key is off, as the server treats it. If
///   the read fails, the toggles are ``LoadState/unavailable(_:)``: nothing is
///   defaulted and nothing can be saved over a state the app never read.
/// - A change sends `PATCH /book/me/settings` with exactly the two stored keys
///   (CL-005 iOS half, invariant 22). It is ``SaveState/saved`` only when the
///   merged settings the server answers with hold what was sent; otherwise the
///   toggles show what the server stored and the state says why.
/// - Saves never overlap: a change made while one is in flight is sent, as the
///   latest snapshot, when that one answers.
///
/// Only these two toggles exist here (OD-30): the server stores nothing else
/// for partners, so nothing else is offered, sent, or shown as saved.
@Observable
@MainActor
public final class PrivacySettingsModel {

    public enum LoadState: Equatable {
        case loading
        case loaded
        /// The stored settings could not be read; the reason to show.
        case unavailable(String)
    }

    public enum SaveState: Equatable {
        case idle
        case saving
        case saved
        case error(String)
    }

    /// Shown when a save returned 200 but the stored toggles are not the ones sent.
    public static let notConfirmedMessage =
        "Your change wasn't confirmed by the server. Please try again."

    // MARK: - State

    public private(set) var loadState: LoadState = .loading
    /// What the toggles show: the server's stored value, or the reader's change
    /// while it is being saved. `nil` until the stored value has been read.
    public private(set) var visibility: PartnerVisibility?
    public private(set) var saveState: SaveState = .idle

    /// The last value the server confirmed it stores.
    private var stored: PartnerVisibility?
    private var isSending = false
    private var resendRequested = false

    // MARK: - Dependencies

    private let repository: any SocialRepository

    // MARK: - Init

    public init(repository: any SocialRepository) {
        self.repository = repository
    }

    // MARK: - Actions

    /// Reads the stored toggles. Safe to call again (Try Again).
    public func load() async {
        if loadState != .loaded { loadState = .loading }
        do {
            let value = try await repository.getPartnerVisibility()
            stored = value
            visibility = value
            loadState = .loaded
        } catch {
            guard let reason = Self.reason(error) else { return }
            if loadState != .loaded {
                stored = nil
                visibility = nil
                loadState = .unavailable(reason)
            }
        }
    }

    public func setShowStreak(_ isOn: Bool) async {
        guard var next = visibility, loadState == .loaded else { return }
        next.showStreak = isOn
        await save(next)
    }

    public func setShowBooksFinished(_ isOn: Bool) async {
        guard var next = visibility, loadState == .loaded else { return }
        next.showBooksFinished = isOn
        await save(next)
    }

    // MARK: - Private

    private func save(_ next: PartnerVisibility) async {
        visibility = next
        guard !isSending else {
            resendRequested = true
            return
        }
        isSending = true
        defer { isSending = false }
        repeat {
            resendRequested = false
            guard let wanted = visibility else { return }
            saveState = .saving
            do {
                let confirmed = try await repository.updatePartnerVisibility(wanted)
                stored = confirmed
                if resendRequested { continue }
                if confirmed == wanted {
                    saveState = .saved
                } else {
                    visibility = confirmed
                    saveState = .error(Self.notConfirmedMessage)
                }
            } catch {
                if resendRequested { continue }
                visibility = stored
                saveState = Self.reason(error).map(SaveState.error) ?? .idle
            }
        } while resendRequested
    }

    private static func reason(_ error: any Error) -> String? {
        if error is CancellationError { return nil }
        if let appError = error as? AppError {
            return appError.errorDescription ?? appError.code
        }
        return error.localizedDescription
    }
}
