import Foundation
import CoreKit
import Models
import Networking
import Persistence

// MARK: - Models

/// The four native reading preferences, nested under `settings.reading` in
/// `GET /book/me/settings`.
///
/// All fields are optional so absent server keys fall back to the local
/// `AppPreferences` value without crashing (RF2 forward compatibility).
public struct UserReadingSettings: Codable, Sendable, Equatable {
    public var defaultDepth: String?
    public var readingTone: String?
    public var fontScale: Double?
    public var audioSpeed: Double?

    public init(
        defaultDepth: String? = nil,
        readingTone: String? = nil,
        fontScale: Double? = nil,
        audioSpeed: Double? = nil
    ) {
        self.defaultDepth = defaultDepth
        self.readingTone = readingTone
        self.fontScale = fontScale
        self.audioSpeed = audioSpeed
    }
}

/// What the account's settings document says about the optional-analytics
/// opt-in, `settings.privacy.analyticsParticipation` (OD-15).
public enum AnalyticsParticipationRecord: Equatable, Sendable {
    /// The key is absent, `null`, or the document itself is `null`. The server
    /// reads that as "not opted in" (`me/analytics/beacon/route.ts:45-49`:
    /// `privacy?.analyticsParticipation ?? false`).
    case absent
    /// The server holds this boolean.
    case recorded(Bool)
    /// Something is there that is not a boolean: unknown, never "not opted in".
    case unreadable
}

/// The two things this client reads from `GET /book/me/settings`.
public struct AccountSettingsSnapshot: Equatable, Sendable {
    /// The native reading preferences nested under `settings.reading`, or `nil`
    /// when the document has no `reading` block. A key the block does not hold
    /// is `nil` inside it, and leaves the local preference unchanged.
    public var reading: UserReadingSettings?
    public var analyticsParticipation: AnalyticsParticipationRecord

    public init(
        reading: UserReadingSettings? = nil,
        analyticsParticipation: AnalyticsParticipationRecord = .absent
    ) {
        self.reading = reading
        self.analyticsParticipation = analyticsParticipation
    }
}

/// The deployed settings document, `{"settings": <object|null>, "updatedAt": …}`
/// (`me/settings/route.ts:81-91` for GET, `:171-174` for the PATCH echo).
///
/// Reads `settings.reading.{defaultDepth, readingTone, fontScale, audioSpeed}`
/// (W1-BE-PROFILE-PREFS invariant 4) — never same-named keys at the top level of
/// `settings`, and none of the web client's other `reading.*` keys — and
/// `settings.privacy.analyticsParticipation`. Every field decodes on its own, so
/// one value of an unexpected type costs that value, never the whole document
/// (RF2 tolerance).
struct SettingsDocumentResponse: Decodable, Sendable {
    let snapshot: AccountSettingsSnapshot

    private enum RootKeys: String, CodingKey { case settings }
    private enum SettingsKeys: String, CodingKey { case reading, privacy }
    private enum ReadingKeys: String, CodingKey { case defaultDepth, readingTone, fontScale, audioSpeed }
    private enum PrivacyKeys: String, CodingKey { case analyticsParticipation }

    init(from decoder: any Decoder) throws {
        let root = try decoder.container(keyedBy: RootKeys.self)
        guard try root.decodeNilOrAbsent(forKey: .settings) == false else {
            snapshot = AccountSettingsSnapshot()
            return
        }
        guard let settings = try? root.nestedContainer(keyedBy: SettingsKeys.self, forKey: .settings) else {
            snapshot = AccountSettingsSnapshot(analyticsParticipation: .unreadable)
            return
        }
        snapshot = AccountSettingsSnapshot(
            reading: Self.reading(in: settings),
            analyticsParticipation: try Self.participation(in: settings)
        )
    }

    private static func reading(in settings: KeyedDecodingContainer<SettingsKeys>) -> UserReadingSettings? {
        guard let block = try? settings.nestedContainer(keyedBy: ReadingKeys.self, forKey: .reading) else {
            return nil
        }
        return UserReadingSettings(
            defaultDepth: (try? block.decodeIfPresent(String.self, forKey: .defaultDepth)) ?? nil,
            readingTone: (try? block.decodeIfPresent(String.self, forKey: .readingTone)) ?? nil,
            fontScale: (try? block.decodeIfPresent(Double.self, forKey: .fontScale)) ?? nil,
            audioSpeed: (try? block.decodeIfPresent(Double.self, forKey: .audioSpeed)) ?? nil
        )
    }

    private static func participation(
        in settings: KeyedDecodingContainer<SettingsKeys>
    ) throws -> AnalyticsParticipationRecord {
        guard try settings.decodeNilOrAbsent(forKey: .privacy) == false else { return .absent }
        guard let privacy = try? settings.nestedContainer(keyedBy: PrivacyKeys.self, forKey: .privacy) else {
            return .unreadable
        }
        guard try privacy.decodeNilOrAbsent(forKey: .analyticsParticipation) == false else { return .absent }
        guard let value = try? privacy.decode(Bool.self, forKey: .analyticsParticipation) else {
            return .unreadable
        }
        return .recorded(value)
    }
}

private extension KeyedDecodingContainer {
    /// `true` when the key is missing or holds `null`.
    func decodeNilOrAbsent(forKey key: Key) throws -> Bool {
        guard contains(key) else { return true }
        return try decodeNil(forKey: key)
    }
}

/// The analytics-consent producer of `PATCH /book/me/settings` (registry
/// `settings.patch`): exactly `{"settings":{"privacy":{"analyticsParticipation":<bool>}}}`.
/// The route deep-merges it (`me/settings/route.ts:157-169`), so no other
/// `privacy.*` key is touched.
struct AnalyticsParticipationPatch: Encodable, Sendable {
    struct Privacy: Encodable, Sendable { let analyticsParticipation: Bool }
    struct Settings: Encodable, Sendable { let privacy: Privacy }
    let settings: Settings

    init(_ participates: Bool) {
        settings = Settings(privacy: Privacy(analyticsParticipation: participates))
    }
}

/// The answer both deployed account-lifecycle routes give
/// (`{ success: true, redirectTo: "/auth/logout" }`).
///
/// `success` is read rather than assumed: a 2xx whose body does not confirm the
/// action is not a confirmation, and returning normally from it would let the
/// client claim something the server never said.
struct AccountLifecycleResponse: Decodable, Sendable {
    let success: Bool?

    func requireConfirmed(action: String) throws {
        guard success == true else {
            throw AppError.server(
                code: "account_\(action)_unconfirmed",
                message: "The server did not confirm the account \(action).",
                requestId: nil
            )
        }
    }
}

// MARK: - Protocol

/// Data contract for settings-related API operations.
public protocol SettingsRepository: Sendable {
    /// Reads the account's settings document (`GET /book/me/settings`).
    ///
    /// Reading preferences are WRITTEN through the durable outbox
    /// (`ReadingSettingsJournaling` → SyncEngine), never by this repository.
    func getAccountSettings() async throws -> AccountSettingsSnapshot
    /// Writes the account's analytics opt-in and returns what the server's
    /// merged document now says (`PATCH /book/me/settings`). Only an echo equal
    /// to the value sent confirms the change.
    func patchAnalyticsParticipation(_ participates: Bool) async throws -> AnalyticsParticipationRecord
    /// Downloads the user's full data export as raw bytes (JSON).
    func exportData() async throws -> Data
    /// Deactivates the account (reversible — sign in to reactivate).
    func deactivateAccount() async throws
    /// Permanently deletes the account (server revokes Apple token via B8).
    func deleteAccount() async throws
}

/// A conformer that cannot reach the account's settings confirms nothing: both
/// reads and writes fail, so a load changes nothing and an opt-in stays denied.
public extension SettingsRepository {
    func getAccountSettings() async throws -> AccountSettingsSnapshot {
        throw AppError.notFound
    }

    func patchAnalyticsParticipation(_ participates: Bool) async throws -> AnalyticsParticipationRecord {
        throw AppError.notFound
    }
}

// MARK: - Live implementation

public struct LiveSettingsRepository: SettingsRepository {
    private let client: any APIClientProtocol

    public init(client: any APIClientProtocol) {
        self.client = client
    }

    public func getAccountSettings() async throws -> AccountSettingsSnapshot {
        let response: SettingsDocumentResponse = try await client.send(Endpoints.getSettings())
        return response.snapshot
    }

    public func patchAnalyticsParticipation(_ participates: Bool) async throws -> AnalyticsParticipationRecord {
        let endpoint = try Endpoints.updateSettings(AnalyticsParticipationPatch(participates))
        let response: SettingsDocumentResponse = try await client.send(endpoint)
        return response.snapshot.analyticsParticipation
    }

    public func exportData() async throws -> Data {
        try await client.sendData(Endpoints.getExport())
    }

    public func deactivateAccount() async throws {
        let endpoint = try Endpoints.deactivateAccount()
        let response: AccountLifecycleResponse = try await client.send(endpoint)
        try response.requireConfirmed(action: "deactivate")
    }

    public func deleteAccount() async throws {
        let endpoint = try Endpoints.deleteAccount()
        let response: AccountLifecycleResponse = try await client.send(endpoint)
        try response.requireConfirmed(action: "delete")
    }
}

#if DEBUG
// MARK: - Fake implementation (tests & previews)

public final class FakeSettingsRepository: SettingsRepository, @unchecked Sendable {
    public var stubbedSettings: UserReadingSettings?
    public var stubbedExportData: Data
    public var shouldFail: Bool
    /// The specific failure to throw. When `nil` and `shouldFail` is set, the
    /// fake throws ``AppError/offline`` as it always has.
    public var failure: AppError?
    /// What the export throws, when set: any error, `AppError` or not.
    public var exportError: (any Error)?
    /// What the fake's settings document says about the analytics opt-in.
    public var stubbedAnalyticsParticipation: AnalyticsParticipationRecord = .absent
    /// What the fake's PATCH echoes. `nil` (the default) is a confirming server:
    /// it echoes the value it was sent.
    public var analyticsPatchEcho: AnalyticsParticipationRecord?
    /// Every analytics opt-in value written, in order.
    public private(set) var patchedAnalyticsParticipation: [Bool] = []
    public private(set) var deactivateCalled = false
    public private(set) var deleteCalled = false

    public init(
        settings: UserReadingSettings? = UserReadingSettings(
            defaultDepth: "medium",
            readingTone: "direct",
            fontScale: 1.0,
            audioSpeed: 1.0
        ),
        exportData: Data = Data("{\"userId\":\"preview\",\"books\":[]}".utf8),
        shouldFail: Bool = false
    ) {
        self.stubbedSettings = settings
        self.stubbedExportData = exportData
        self.shouldFail = shouldFail
    }

    public func getAccountSettings() async throws -> AccountSettingsSnapshot {
        if shouldFail { throw AppError.offline }
        return AccountSettingsSnapshot(
            reading: stubbedSettings,
            analyticsParticipation: stubbedAnalyticsParticipation
        )
    }

    public func patchAnalyticsParticipation(_ participates: Bool) async throws -> AnalyticsParticipationRecord {
        if shouldFail { throw AppError.offline }
        patchedAnalyticsParticipation.append(participates)
        let echo = analyticsPatchEcho ?? .recorded(participates)
        stubbedAnalyticsParticipation = echo
        return echo
    }

    public func exportData() async throws -> Data {
        if let exportError { throw exportError }
        if shouldFail { throw AppError.offline }
        return stubbedExportData
    }

    public func deactivateAccount() async throws {
        if let failure { throw failure }
        if shouldFail { throw AppError.offline }
        deactivateCalled = true
    }

    public func deleteAccount() async throws {
        if let failure { throw failure }
        if shouldFail { throw AppError.offline }
        deleteCalled = true
    }
}
#endif
