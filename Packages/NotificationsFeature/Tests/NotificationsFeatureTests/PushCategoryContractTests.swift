import Foundation
import Testing
@preconcurrency import UserNotifications
@testable import NotificationsFeature

/// CR2-third-party-extensions-policy-04 / CL-040 (invariants 20-22): the
/// categories this app registers are the server's `aps.category` strings, and
/// every registered action does something. Platform-neutral: every test here
/// runs under host `swift test` (nothing is behind `canImport(UIKit)`).
@Suite("Push category contract")
struct PushCategoryContractTests {

    /// `routeSpecFor`'s `category` per type, copied from deployed backend
    /// `app/app/api/book/_lib/push-payload-core.ts:95-257` (`ef6f6a7ee`):
    /// `badge_earned` `:112,122,131`; `tier_up` `:142`; `streak_milestone` `:153`;
    /// `insight_spark` `:163`; `reading_reminder` `:173`; `streak_at_risk` `:186`;
    /// `partner_nudge` `:198`; `commitment_followup` `:212`; `event_reminder` `:224`;
    /// `scenario_approved` / `scenario_rejected` `:240`; `default` `:252`.
    static let serverCategoryByType: [(type: String, category: String)] = [
        ("badge_earned", "ACHIEVEMENT"),
        ("tier_up", "TIER_UP"),
        ("streak_milestone", "STREAK"),
        ("insight_spark", "INSIGHT_SPARK"),
        ("reading_reminder", "READING_REMINDER"),
        ("streak_at_risk", "STREAK_AT_RISK"),
        ("partner_nudge", "PARTNER_NUDGE"),
        ("commitment_followup", "COMMITMENT_FOLLOWUP"),
        ("event_reminder", "EVENT_REMINDER"),
        ("scenario_approved", "SCENARIO_REVIEW"),
        ("scenario_rejected", "SCENARIO_REVIEW"),
        ("a_type_the_server_adds_later", "GENERAL"),
    ]

    @Test("every server push type maps to the server's category string")
    func serverTypesMapToServerCategories() {
        let wrong = Self.serverCategoryByType.compactMap { row -> String? in
            let client = PushNotificationType(rawValue: row.type).categoryIdentifier
            return client == row.category ? nil : "\(row.type): client \(client), server \(row.category)"
        }
        #expect(wrong.isEmpty, "\(wrong)")
    }

    @Test("the registered category set contains every server category")
    func registeredSetContainsEveryServerCategory() {
        let registered = PushCategoryTable.registered.map(\.identifier)
        let serverCategories = Set(Self.serverCategoryByType.map(\.category))
        #expect(Set(registered).isSuperset(of: serverCategories), "missing \(serverCategories.subtracting(registered))")
        #expect(Set(PushCategoryIdentifier.server) == serverCategories)
        #expect(registered.count == Set(registered).count, "a category is registered twice: \(registered)")
        // Exactly the server's categories plus the one local-only category.
        #expect(Set(registered) == serverCategories.union([PushCategoryIdentifier.reviewDue]))
    }

    @Test("every type, local or server, lands in a registered category")
    func everyTypeHasARegisteredCategory() {
        let registered = Set(PushCategoryTable.registered.map(\.identifier))
        let types = PushNotificationType.known + [.unknown("a_type_the_server_adds_later")]
        let orphans = types.filter { !registered.contains($0.categoryIdentifier) }.map(\.rawValue)
        #expect(orphans.isEmpty, "types whose category is not registered: \(orphans)")
    }

    @Test("review_due uses its own category, which no server category uses")
    func reviewDueCategoryIsLocalOnly() {
        let reviewDue = PushNotificationType.reviewDue.categoryIdentifier
        #expect(reviewDue == PushCategoryIdentifier.reviewDue)
        #expect(!Set(Self.serverCategoryByType.map(\.category)).contains(reviewDue))
    }

    @Test("the content extension's category is the badge_earned server category")
    func contentExtensionCategoryIsAchievement() throws {
        let plist = try ExtensionConfigurationFiles.plist("NotificationContent/Info.plist")
        let attributes = (plist["NSExtension"] as? [String: Any])?["NSExtensionAttributes"] as? [String: Any]
        let category = attributes?["UNNotificationExtensionCategory"] as? String
        #expect(category == PushNotificationType.badgeEarned.categoryIdentifier)
        #expect(category == "ACHIEVEMENT")
    }

    // MARK: - Actions (invariant 20)

    /// A payload shaped like a deployed push (`buildApnsPayload`,
    /// `push-payload-core.ts:321-339`), so an "open" action is checked against
    /// the destination a tap on the same push opens.
    private static func payload(forCategory category: String) -> [AnyHashable: Any] {
        let type = serverCategoryByType.first { $0.category == category }?.type ?? "review_due"
        var userInfo: [AnyHashable: Any] = ["type": type]
        if category == PushCategoryIdentifier.achievement {
            userInfo["route"] = "chapterflow://journeys/j-habits"
            userInfo["data"] = ["journeyId": "j-habits"]
        }
        return userInfo
    }

    @Test("every registered action identifier is handled")
    func everyRegisteredActionIsHandled() {
        var unhandled: [String] = []
        for category in PushCategoryTable.registered {
            let userInfo = Self.payload(forCategory: category.identifier)
            let tap = PushNotificationHandler.routingURL(
                userInfo: userInfo, actionIdentifier: UNNotificationDefaultActionIdentifier
            )
            for action in category.actions {
                let resolved = PushResponseRouting.action(actionIdentifier: action.identifier, userInfo: userInfo)
                #expect(PushCategoryTable.disposition(forActionIdentifier: action.identifier) == action.disposition)
                switch action.disposition {
                case .snooze:
                    if resolved != .snooze { unhandled.append("\(category.identifier)/\(action.identifier): \(resolved)") }
                    #expect(!action.opensApp, "Snooze must not launch the app to the foreground")
                case .openNotificationDestination:
                    if resolved != .route(tap) { unhandled.append("\(category.identifier)/\(action.identifier): \(resolved)") }
                    #expect(action.opensApp)
                case .openReviews:
                    if resolved != .route(URL(string: "chapterflow://review")!) {
                        unhandled.append("\(category.identifier)/\(action.identifier): \(resolved)")
                    }
                    #expect(action.opensApp)
                }
            }
        }
        #expect(unhandled.isEmpty, "registered actions that fall through: \(unhandled)")
    }

    @Test("an open action opens the same destination as a tap on the same push")
    func openActionMatchesTap() {
        let userInfo: [AnyHashable: Any] = ["type": "badge_earned", "route": "chapterflow://journeys/j-habits"]
        #expect(
            PushResponseRouting.action(actionIdentifier: PushActionIdentifier.open, userInfo: userInfo)
                == .route(URL(string: "chapterflow://journeys/j-habits")!)
        )
    }

    @Test("Snooze is registered only on reminder categories, and its title promises no interval")
    func snoozePlacementAndTitle() {
        let snoozing = PushCategoryTable.registered
            .filter { $0.actions.contains { $0.disposition == .snooze } }
            .map(\.identifier)
        #expect(Set(snoozing) == [
            PushCategoryIdentifier.readingReminder, PushCategoryIdentifier.streakAtRisk,
            PushCategoryIdentifier.commitmentFollowup, PushCategoryIdentifier.reviewDue,
        ])
        let titles = PushCategoryTable.registered.flatMap(\.actions).filter { $0.disposition == .snooze }.map(\.title)
        for title in titles {
            let statesANumber = title.contains { $0.isNumber }
            #expect(!statesANumber, "Snooze title states an interval: \(title)")
            for word in ["hour", "minute", "tonight", "evening", "later today"] {
                #expect(!title.lowercased().contains(word), "Snooze title promises a time: \(title)")
            }
        }
    }

    @Test("the system dismiss action opens nothing")
    func dismissOpensNothing() {
        #expect(
            PushResponseRouting.action(
                actionIdentifier: UNNotificationDismissActionIdentifier, userInfo: ["type": "badge_earned"]
            ) == .dismissed
        )
    }
}

/// Reads the app's real plists and entitlements by walking up from `#filePath`
/// to the repository root (the `KeychainEntitlementTests` approach).
enum ExtensionConfigurationFiles {

    static func repositoryRoot(filePath: String = #filePath) throws -> URL {
        var url = URL(fileURLWithPath: filePath)
        for _ in 0..<8 {
            url.deleteLastPathComponent()
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("ChapterFlow.xcodeproj").path) {
                return url
            }
        }
        throw CocoaError(.fileNoSuchFile)
    }

    static func plist(_ relativePath: String) throws -> [String: Any] {
        let data = try Data(contentsOf: try repositoryRoot().appendingPathComponent(relativePath))
        let value = try PropertyListSerialization.propertyList(from: data, format: nil)
        return try #require(value as? [String: Any], "\(relativePath) is not a dictionary plist")
    }
}

// MARK: - The locally scheduled kinds (invariant 16)

extension PushCategoryContractTests {

    /// Copied from the backend at the W5 base, `infra/lambda/lib/cron-push.ts:66-70`
    /// @ f6c776d (branch `w1/be-infra-iap`):
    /// ```ts
    /// export const IOS_LOCALLY_SCHEDULED_NOTIFICATION_TYPES: ReadonlySet<string> = new Set([
    ///   "reading_reminder",
    ///   "streak_at_risk",
    ///   "commitment_followup",
    /// ]);
    /// ```
    static let cronIOSLocalExclusions: Set<String> = ["reading_reminder", "streak_at_risk", "commitment_followup"]

    @Test("the local kinds are the cron's iOS exclusion constant plus review_due, which no server path sends")
    func localKindsMirrorTheCronExclusion() {
        let local = Set(LocalReminderKinds.locallyScheduledTypes.map(\.rawValue))
        #expect(local == Self.cronIOSLocalExclusions.union(["review_due"]))
        // `review_due` has no server category: no server route pushes it.
        #expect(!Self.serverCategoryByType.contains { $0.type == "review_due" })
        #expect(!Self.serverCategoryByType.map(\.category).contains(PushNotificationType.reviewDue.categoryIdentifier))
    }
}
