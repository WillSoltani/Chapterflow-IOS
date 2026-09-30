import Foundation
import Observation
import Models
import CoreKit

/// Observable model driving ``ProfileView`` (own-profile tab).
///
/// Loads the profile identity, the badges and each figure as INDEPENDENT lanes
/// (CR1-thin-feature-correctness-14): every lane is applied as it answers, and
/// one lane failing never replaces what the others loaded.
///
/// - The full-screen error (``Phase/error(_:)``) appears only when
///   `GET /book/me/profile` fails and no profile has loaded yet.
/// - A failure after the profile is on screen (a refresh, or a badges or figure
///   lane) keeps everything already loaded and sets ``loadNotice`` instead.
/// - A figure whose lane has not answered, failed, or answered without an
///   integer stays `nil` in ``stats``: unknown, never 0.
///
/// All mutations happen on the main actor; the repository is actor-isolated.
@Observable
@MainActor
public final class ProfileModel {

    public enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case error(String)
    }

    // MARK: - State

    public private(set) var phase: Phase = .idle
    public private(set) var profile: OwnProfile?
    public private(set) var badges: [BadgeItem] = []
    /// Each figure from its own route; `nil` is unknown.
    public private(set) var stats = ProfileStats()
    /// Non-blocking: set when the last load could not load or refresh some part
    /// of a profile that is on screen (the reason of the first failure). What
    /// was already loaded stays.
    public private(set) var loadNotice: String?

    // MARK: - Edit profile state

    public var editDisplayName: String = ""
    public private(set) var isSaving: Bool = false
    public private(set) var saveError: String?

    // MARK: - Privacy settings

    /// The user's current privacy settings, or the privacy-respecting defaults
    /// when the server hasn't returned them yet.
    public var currentPrivacySettings: PrivacySettings {
        profile?.privacySettings ?? .default
    }

    // MARK: - Dependencies

    private let repository: any SocialRepository
    /// Identifies the newest ``load()``. A lane of a superseded load (two
    /// overlapping pulls) never writes over a newer one.
    private var loadGeneration = 0

    // MARK: - Init

    public init(repository: any SocialRepository) {
        self.repository = repository
    }

    // MARK: - Actions

    /// Loads the profile, the badges and the five figures as independent lanes.
    /// Safe to call repeatedly (refreshable).
    public func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        if profile == nil { phase = .loading }

        var firstFailure: String?
        let repository = self.repository
        await withTaskGroup(of: LaneOutcome.self) { group in
            group.addTask { .profile(await Self.capture { try await repository.getMyProfile() }) }
            group.addTask { .badges(await Self.capture { try await repository.getMyBadgeAwards() }) }
            group.addTask { .streak(await Self.capture { try await repository.getMyCurrentStreak() }) }
            group.addTask { .books(await Self.capture { try await repository.getMyBooksCompleted() }) }
            group.addTask { .points(await Self.capture { try await repository.getMyFlowPointsBalance() }) }
            group.addTask { .tier(await Self.capture { try await repository.getMyTier() }) }

            for await outcome in group where generation == loadGeneration {
                if let failure = apply(outcome), firstFailure == nil {
                    firstFailure = failure
                }
            }
        }

        guard generation == loadGeneration, !Task.isCancelled else { return }
        loadNotice = (phase == .loaded) ? firstFailure : nil
    }

    /// Persists `editDisplayName` via `PATCH /book/me/settings` and refreshes
    /// the profile view.
    public func saveDisplayName() async {
        guard !isSaving else { return }
        isSaving = true
        saveError = nil
        defer { isSaving = false }
        do {
            let body = UpdateSettingsBody(displayName: editDisplayName.trimmingCharacters(in: .whitespaces))
            let updated = try await repository.updateSettings(body)
            profile = updated
        } catch let appError as AppError {
            saveError = appError.errorDescription ?? appError.code
        } catch {
            saveError = error.localizedDescription
        }
    }

    // MARK: - Lanes

    private enum LaneOutcome: Sendable {
        case profile(Result<OwnProfile, any Error>)
        case badges(Result<ProfileBadgeAwards, any Error>)
        case streak(Result<Int?, any Error>)
        case books(Result<Int?, any Error>)
        case points(Result<Int?, any Error>)
        case tier(Result<ProfileTier?, any Error>)
    }

    private nonisolated static func capture<Value: Sendable>(
        _ operation: @Sendable () async throws -> Value
    ) async -> Result<Value, any Error> {
        do {
            return .success(try await operation())
        } catch {
            return .failure(error)
        }
    }

    /// Applies one lane. Returns the failure's user-facing reason, or `nil`
    /// when the lane succeeded or was cancelled (a cancelled lane is not a
    /// failure the reader needs to hear about, and changes nothing).
    private func apply(_ outcome: LaneOutcome) -> String? {
        switch outcome {
        case .profile(.success(let loaded)):
            profile = loaded
            editDisplayName = loaded.displayName ?? ""
            phase = .loaded
        case .profile(.failure(let error)):
            guard let reason = Self.reason(error) else { return nil }
            // The full-screen error only when nothing has loaded yet.
            if profile == nil { phase = .error(reason) }
            return reason
        case .badges(.success(let awards)):
            badges = awards.earned
            stats.badgeCount = awards.count
        case .streak(.success(let value)):
            stats.currentStreak = value
        case .books(.success(let value)):
            stats.booksFinished = value
        case .points(.success(let value)):
            stats.flowPoints = value
        case .tier(.success(let value)):
            stats.tier = value
        case .badges(.failure(let error)),
             .streak(.failure(let error)),
             .books(.failure(let error)),
             .points(.failure(let error)),
             .tier(.failure(let error)):
            // Keep whatever this lane loaded before: unknown stays unknown, a
            // stated figure stays stated.
            return Self.reason(error)
        }
        return nil
    }

    private static func reason(_ error: any Error) -> String? {
        if error is CancellationError || Task.isCancelled { return nil }
        if let appError = error as? AppError {
            return appError.errorDescription ?? appError.code
        }
        return error.localizedDescription
    }
}
