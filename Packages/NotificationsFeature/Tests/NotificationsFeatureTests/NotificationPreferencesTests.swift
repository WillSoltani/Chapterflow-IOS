import Testing
import Foundation
import CoreKit
import Networking
@testable import NotificationsFeature

// MARK: - NotificationPreferences decoding

@Suite("NotificationPreferences")
struct NotificationPreferencesTests {

    // MARK: - Decoding

    @Test("decodes fully-specified JSON")
    func decodesFullJSON() throws {
        let json = """
        {
            "channels": { "push": true, "email": false },
            "readingReminderEnabled": true,
            "reminderTimeLocal": "21:30",
            "streakReminderEnabled": false,
            "badgeCelebrationEnabled": true,
            "weeklyDigestEnabled": true
        }
        """.data(using: .utf8)!

        let prefs = try JSONDecoder().decode(NotificationPreferences.self, from: json)
        #expect(prefs.channels.push == true)
        #expect(prefs.channels.email == false)
        #expect(prefs.readingReminderEnabled == true)
        #expect(prefs.reminderTimeLocal == "21:30")
        #expect(prefs.streakReminderEnabled == false)
        #expect(prefs.badgeCelebrationEnabled == true)
        #expect(prefs.weeklyDigestEnabled == true)
    }

    // Authorized inversion (brief "NotificationPreferencesTests cases that expect client
    // defaults for absent keys"): absent keys take the server's absent-key table.
    @Test("missing fields take the value the server enforces for absence — no crash")
    func missingFieldsFallback() throws {
        let json = "{}".data(using: .utf8)!
        let prefs = try JSONDecoder().decode(NotificationPreferences.self, from: json)
        #expect(prefs.readingReminderEnabled == false)
        #expect(prefs.channels.push == false)
        #expect(prefs.reviewReminderEnabled == true, "device-local, never decoded")
        #expect(prefs.quietHoursEnabled == false)
        #expect(prefs.quietHoursStart == nil)
        #expect(prefs.quietHoursEnd == nil)
    }

    @Test("a key with the wrong type is a decode failure, never a silent default")
    func wrongTypeThrows() {
        let json = #"{"readingReminderEnabled":"yes"}"#.data(using: .utf8)!
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(NotificationPreferences.self, from: json)
        }
        let channels = #"{"channels":true}"#.data(using: .utf8)!
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(NotificationPreferences.self, from: channels)
        }
    }

    @Test("decodes new P9.3 fields when present")
    func decodesP93Fields() throws {
        let json = """
        {
            "reviewReminderEnabled": false,
            "quietHoursEnabled": true,
            "quietHoursStart": "23:00",
            "quietHoursEnd": "07:30"
        }
        """.data(using: .utf8)!
        let prefs = try JSONDecoder().decode(NotificationPreferences.self, from: json)
        // reviewReminderEnabled has no server key (settings-patch-core.ts:54-65): a stray
        // value in the server block is ignored; the device-local store owns it.
        #expect(prefs.reviewReminderEnabled == true)
        #expect(prefs.quietHoursEnabled == true)
        #expect(prefs.quietHoursStart == "23:00")
        #expect(prefs.quietHoursEnd == "07:30")
    }

    @Test("partially-specified JSON fills rest with defaults")
    func partialJSON() throws {
        let json = """
        { "reminderTimeLocal": "07:00", "weeklyDigestEnabled": true }
        """.data(using: .utf8)!
        let prefs = try JSONDecoder().decode(NotificationPreferences.self, from: json)
        #expect(prefs.reminderTimeLocal == "07:00")
        #expect(prefs.weeklyDigestEnabled == true)
        #expect(prefs.streakReminderEnabled == true)  // absent = on (streak-at-risk.ts:64)
    }
}

// MARK: - FakeNotificationPreferencesRepository

@Suite("FakeNotificationPreferencesRepository")
struct FakePreferencesRepoTests {

    @Test("fetchPreferences returns stubbed prefs")
    func fetchReturnsStubbedPrefs() async throws {
        let prefs = NotificationPreferences.fixture(reminderTimeLocal: "09:00")
        let repo = FakeNotificationPreferencesRepository(preferences: prefs)
        let fetched = try await repo.fetchPreferences()
        #expect(fetched.reminderTimeLocal == "09:00")
    }

    @Test("savePreferences records the saved patch")
    func saveRecordsPrefs() async throws {
        let repo = FakeNotificationPreferencesRepository()
        let merged = try await repo.savePreferences(NotificationPreferencesPatch(streakReminderEnabled: false))
        #expect(repo.savedPatches.count == 1)
        #expect(repo.savedPatches.first?.streakReminderEnabled == false)
        #expect(merged.streakReminderEnabled == false)
    }

    @Test("shouldThrow causes fetch to throw AppError.offline")
    func shouldThrowOnFetch() async {
        let repo = FakeNotificationPreferencesRepository()
        repo.shouldThrow = true
        do {
            _ = try await repo.fetchPreferences()
            Issue.record("Expected throw")
        } catch let error as AppError {
            if case .offline = error { /* expected */ } else {
                Issue.record("Wrong AppError case: \(error)")
            }
        } catch {
            Issue.record("Wrong error type: \(error)")
        }
    }

    @Test("shouldThrow causes save to throw AppError.offline")
    func shouldThrowOnSave() async {
        let repo = FakeNotificationPreferencesRepository()
        repo.shouldThrow = true
        do {
            _ = try await repo.savePreferences(NotificationPreferencesPatch(streakReminderEnabled: false))
            Issue.record("Expected throw")
        } catch let error as AppError {
            if case .offline = error { /* expected */ } else {
                Issue.record("Wrong AppError case: \(error)")
            }
        } catch {
            Issue.record("Wrong error type: \(error)")
        }
    }
}

// MARK: - LiveNotificationPreferencesRepository (via MockAPIClient)

@Suite("LiveNotificationPreferencesRepository")
struct LivePreferencesRepoTests {

    // Authorized inversion: the fixture was the wrong top-level shape; it now nests
    // the block under `settings` as the deployed route does (settings/route.ts:81-91
    // at ef6f6a7ee, :45-55 at f6c776d). Intent kept: the block is read from settings.
    @Test("fetchPreferences decodes the notifications block from settings")
    func fetchDecodes() async throws {
        let json = """
        {
            "settings": {
                "notifications": {
                    "channels": { "push": true, "email": true },
                    "readingReminderEnabled": false,
                    "reminderTimeLocal": "08:00",
                    "streakReminderEnabled": true,
                    "badgeCelebrationEnabled": false,
                    "weeklyDigestEnabled": false
                }
            },
            "updatedAt": "2026-01-01T00:00:00.000Z"
        }
        """.data(using: .utf8)!

        let mockClient = MockAPIClient()
        await mockClient.setStub(.success(json), for: "/book/me/settings")

        let repo = LiveNotificationPreferencesRepository(apiClient: mockClient)
        let prefs = try await repo.fetchPreferences()
        #expect(prefs.readingReminderEnabled == false)
        #expect(prefs.reminderTimeLocal == "08:00")
        #expect(prefs.badgeCelebrationEnabled == false)
    }

    // Authorized inversion: an absent block is the server's absent-key table, not a client default.
    @Test("fetchPreferences returns the server's absent-key values when the notifications block is absent")
    func fetchDefaultWhenMissing() async throws {
        let json = #"{"settings":{},"updatedAt":null}"#.data(using: .utf8)!
        let mockClient = MockAPIClient()
        await mockClient.setStub(.success(json), for: "/book/me/settings")

        let repo = LiveNotificationPreferencesRepository(apiClient: mockClient)
        let prefs = try await repo.fetchPreferences()
        #expect(prefs == .serverEnforcedWhenAbsent)
    }

    @Test("fetchPreferences throws on an undecodable body, never a default")
    func fetchThrowsOnDecodeFailure() async {
        let mockClient = MockAPIClient()
        await mockClient.setStub(
            .success(#"{"settings":{"notifications":{"channels":"on"}}}"#.data(using: .utf8)!),
            for: "/book/me/settings"
        )
        let repo = LiveNotificationPreferencesRepository(apiClient: mockClient)
        await #expect(throws: AppError.self) {
            _ = try await repo.fetchPreferences()
        }
    }

    @Test("savePreferences sends PATCH to /book/me/settings")
    func saveSendsPatch() async throws {
        let mockClient = MockAPIClient()
        await mockClient.setStub(
            .success(#"{"settings":{"notifications":{"weeklyDigestEnabled":true}},"updatedAt":null}"#.data(using: .utf8)!),
            for: "/book/me/settings"
        )

        let repo = LiveNotificationPreferencesRepository(apiClient: mockClient)
        let merged = try await repo.savePreferences(NotificationPreferencesPatch(weeklyDigestEnabled: true))
        #expect(merged.weeklyDigestEnabled == true)

        let recorded = await mockClient.recordedEndpoints
        let patchCall = recorded.first { $0.method == .patch && $0.path == "/book/me/settings" }
        #expect(patchCall != nil)
    }
}
