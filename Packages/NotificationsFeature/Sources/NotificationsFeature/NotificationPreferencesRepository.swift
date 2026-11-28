import Foundation
import CoreKit
import Networking

// MARK: - Protocol

/// Reads and writes the user's server-side notification preferences.
///
/// Implementations must be `Sendable`; the live implementation is a struct.
public protocol NotificationPreferencesRepository: Sendable {
    /// Loads `settings.notifications` from `GET /book/me/settings`. A key (or the
    /// whole block, or the whole settings item) the server does not hold takes the
    /// value the server enforces for its absence
    /// (``NotificationPreferences/AbsentKey``). Any failure throws: the caller
    /// treats the preferences as unknown, never as a default.
    func fetchPreferences() async throws -> NotificationPreferences

    /// Sends exactly the changed keys (`PATCH /book/me/settings`) and returns the
    /// server's merged `settings.notifications` from the response. The caller
    /// confirms the save only when that value carries every sent key's value.
    func savePreferences(_ patch: NotificationPreferencesPatch) async throws -> NotificationPreferences
}

// MARK: - Live implementation

public struct LiveNotificationPreferencesRepository: NotificationPreferencesRepository {
    private let apiClient: any APIClientProtocol
    private let log = AppLog(category: .notifications)

    public init(apiClient: any APIClientProtocol) {
        self.apiClient = apiClient
    }

    public func fetchPreferences() async throws -> NotificationPreferences {
        let response: UserSettingsResponse = try await apiClient.send(Endpoints.getSettings())
        return response.notificationPreferences
    }

    public func savePreferences(_ patch: NotificationPreferencesPatch) async throws -> NotificationPreferences {
        let endpoint = try Endpoints.patchNotificationSettings(NotificationSettingsUpdate(patch: patch))
        let response: UserSettingsResponse = try await apiClient.send(endpoint)
        log.info("Notification preferences PATCH answered")
        return response.notificationPreferences
    }
}

#if DEBUG
// MARK: - Fake (for tests and previews)

public final class FakeNotificationPreferencesRepository: NotificationPreferencesRepository, @unchecked Sendable {
    /// What the fake server holds; a save merges into it.
    public var stubbedPreferences: NotificationPreferences
    /// Every patch the fake accepted, in order.
    public private(set) var savedPatches: [NotificationPreferencesPatch] = []
    /// Every save call, accepted or failed.
    public private(set) var saveAttempts = 0
    /// Makes fetch and save throw `AppError.offline`.
    public var shouldThrow: Bool = false
    /// When set, fetch throws it (wins over ``shouldThrow``).
    public var fetchError: AppError?
    /// When set, save throws it (wins over ``shouldThrow``).
    public var saveError: AppError?

    /// The default fake server holds no notification settings, so it answers with
    /// what the real server enforces for absence.
    public init(preferences: NotificationPreferences = .serverEnforcedWhenAbsent) {
        self.stubbedPreferences = preferences
    }

    public func fetchPreferences() async throws -> NotificationPreferences {
        if let fetchError { throw fetchError }
        if shouldThrow { throw AppError.offline }
        return stubbedPreferences
    }

    public func savePreferences(_ patch: NotificationPreferencesPatch) async throws -> NotificationPreferences {
        saveAttempts += 1
        if let saveError { throw saveError }
        if shouldThrow { throw AppError.offline }
        savedPatches.append(patch)
        stubbedPreferences = patch.applied(to: stubbedPreferences)
        return stubbedPreferences
    }
}
#endif
