import Foundation
@preconcurrency import UserNotifications

// MARK: - Category identifiers

/// The `UNNotificationCategory` identifiers this app registers.
///
/// Every server category is the exact `aps.category` string the backend sets
/// (`routeSpecFor`, backend `app/app/api/book/_lib/push-payload-core.ts:95-257`,
/// deployed `ef6f6a7ee`), so a server push attaches to a category this app
/// registered (OD-14). ``reviewDue`` is the one local-only category.
public enum PushCategoryIdentifier {
    /// `badge_earned` (`push-payload-core.ts:112,122,131`).
    public static let achievement = "ACHIEVEMENT"
    /// `tier_up` (`:142`).
    public static let tierUp = "TIER_UP"
    /// `streak_milestone` (`:153`).
    public static let streak = "STREAK"
    /// `insight_spark` (`:163`).
    public static let insightSpark = "INSIGHT_SPARK"
    /// `reading_reminder` (`:173`).
    public static let readingReminder = "READING_REMINDER"
    /// `streak_at_risk` (`:186`).
    public static let streakAtRisk = "STREAK_AT_RISK"
    /// `partner_nudge` (`:198`).
    public static let partnerNudge = "PARTNER_NUDGE"
    /// `commitment_followup` (`:212`).
    public static let commitmentFollowup = "COMMITMENT_FOLLOWUP"
    /// `event_reminder` (`:224`).
    public static let eventReminder = "EVENT_REMINDER"
    /// `scenario_approved` and `scenario_rejected` (`:240`).
    public static let scenarioReview = "SCENARIO_REVIEW"
    /// Any other type (`:252`).
    public static let general = "GENERAL"

    /// Local-only: review-due reminders, which no server route pushes
    /// (`push-payload-core.ts` has no `review_due` case). No server category
    /// uses this string.
    public static let reviewDue = "CF_REVIEW_DUE"

    /// Every category string the server sets, in `routeSpecFor` source order.
    public static let server: [String] = [
        achievement, tierUp, streak, insightSpark, readingReminder, streakAtRisk,
        partnerNudge, commitmentFollowup, eventReminder, scenarioReview, general,
    ]
}

// MARK: - Actions

/// What a registered notification action does when the user picks it.
/// Every registered action has exactly one (invariant 20): nothing falls through.
public enum PushActionDisposition: Sendable, Equatable {
    /// Opens the notification's own destination — the same screen a tap opens.
    case openNotificationDestination
    /// Opens the Reviews tab.
    case openReviews
    /// Re-delivers the notification later and opens nothing (``NotificationSnoozePolicy``).
    case snooze
}

/// One `UNNotificationAction`, described without UIKit so the contract runs
/// under host `swift test`.
public struct PushActionSpec: Sendable, Equatable {
    public let identifier: String
    /// The button title. It names only what the action does: a Snooze title
    /// promises no interval, because the interval depends on the time of day and
    /// on quiet hours.
    public let title: String
    public let disposition: PushActionDisposition

    /// Whether iOS brings the app to the foreground for this action. Every
    /// action that opens a screen does; Snooze runs in the background.
    public var opensApp: Bool { disposition != .snooze }
}

/// One `UNNotificationCategory`, described without UIKit.
public struct PushCategorySpec: Sendable, Equatable {
    public let identifier: String
    public let actions: [PushActionSpec]
}

// MARK: - The table

/// The single table of registered categories and their actions.
/// ``PushCategoryRegistrar`` is a thin UIKit adapter over it, and
/// ``PushResponseRouting`` resolves every response through it.
///
/// An "open" action exists only where its title names the screen every push of
/// that category opens. Reminder categories carry Snooze and no open action: a
/// tap already opens the reminder's destination.
public enum PushCategoryTable {

    /// Every category this app registers: each server category plus the
    /// local-only review-due category. Titles are resolved on each read so they
    /// follow the current locale.
    public static var registered: [PushCategorySpec] {
        [
            PushCategorySpec(identifier: PushCategoryIdentifier.achievement, actions: [open(view)]),
            PushCategorySpec(identifier: PushCategoryIdentifier.tierUp, actions: [open(viewProgress)]),
            PushCategorySpec(identifier: PushCategoryIdentifier.streak, actions: [open(viewProgress)]),
            PushCategorySpec(identifier: PushCategoryIdentifier.insightSpark, actions: [open(viewProgress)]),
            PushCategorySpec(identifier: PushCategoryIdentifier.readingReminder, actions: [snooze]),
            PushCategorySpec(identifier: PushCategoryIdentifier.streakAtRisk, actions: [snooze]),
            PushCategorySpec(identifier: PushCategoryIdentifier.partnerNudge, actions: []),
            PushCategorySpec(identifier: PushCategoryIdentifier.commitmentFollowup, actions: [snooze]),
            PushCategorySpec(identifier: PushCategoryIdentifier.eventReminder, actions: []),
            PushCategorySpec(identifier: PushCategoryIdentifier.scenarioReview, actions: [open(viewSubmission)]),
            PushCategorySpec(identifier: PushCategoryIdentifier.general, actions: []),
            PushCategorySpec(identifier: PushCategoryIdentifier.reviewDue, actions: [reviewNow, snooze]),
        ]
    }

    /// The disposition of a registered action identifier, or `nil` when no
    /// registered category carries it.
    public static func disposition(forActionIdentifier identifier: String) -> PushActionDisposition? {
        for category in registered {
            if let action = category.actions.first(where: { $0.identifier == identifier }) {
                return action.disposition
            }
        }
        return nil
    }

    // MARK: - Action builders

    // `ACHIEVEMENT` opens progress/achievements, a journey or an event depending
    // on the badge (`push-payload-core.ts:104-134`), so its title names no screen.
    private static var view: String { String(localized: "View") }
    // `TIER_UP`, `STREAK` and `INSIGHT_SPARK` open progress/tier, progress/streak
    // and progress (`:137-166`).
    private static var viewProgress: String { String(localized: "View Progress") }
    // `SCENARIO_REVIEW` opens the submission (`:229-246`).
    private static var viewSubmission: String { String(localized: "View Submission") }

    private static func open(_ title: String) -> PushActionSpec {
        PushActionSpec(
            identifier: PushActionIdentifier.open,
            title: title,
            disposition: .openNotificationDestination
        )
    }

    private static var reviewNow: PushActionSpec {
        PushActionSpec(
            identifier: PushActionIdentifier.reviewNow,
            title: String(localized: "Review Now"),
            disposition: .openReviews
        )
    }

    private static var snooze: PushActionSpec {
        PushActionSpec(
            identifier: PushActionIdentifier.snooze,
            title: String(localized: "Snooze"),
            disposition: .snooze
        )
    }
}

// MARK: - PushResponseRouting

/// What a notification response does, decided without UIKit (invariant 20).
public enum PushResponseAction: Sendable, Equatable {
    /// Open this destination.
    case route(URL)
    /// Re-deliver the notification later; open nothing.
    case snooze
    /// The system's dismiss action: nothing to open. No registered category asks
    /// for it (none sets `customDismissAction`), so this only guards a stray one.
    case dismissed
}

public enum PushResponseRouting {

    /// Resolves a response's action identifier against ``PushCategoryTable``.
    ///
    /// - Snooze opens nothing.
    /// - Every other registered action, the default tap, and an unregistered
    ///   identifier (a notification delivered under an older category set) open
    ///   ``PushNotificationHandler/routingURL(userInfo:actionIdentifier:)`` — the
    ///   W2-SURFACES route parsing, unchanged.
    public static func action(
        actionIdentifier: String,
        userInfo: [AnyHashable: Any]
    ) -> PushResponseAction {
        if actionIdentifier == UNNotificationDismissActionIdentifier { return .dismissed }
        switch PushCategoryTable.disposition(forActionIdentifier: actionIdentifier) {
        case .snooze:
            return .snooze
        case .openNotificationDestination, .openReviews, nil:
            return .route(PushNotificationHandler.routingURL(userInfo: userInfo, actionIdentifier: actionIdentifier))
        }
    }
}

// MARK: - Dispatch

/// What ``PushResponseDispatch/dispatch(actionIdentifier:userInfo:route:snooze:bound:)`` did.
public enum PushResponseDispatchOutcome: Sendable, Equatable {
    /// The route handler received this URL.
    case routed(URL)
    /// No route handler is installed (no active session); nothing was opened.
    case routeUnhandled(URL)
    /// The snooze work finished before the bound.
    case snoozed
    /// The snooze work had not finished when the bound expired.
    case snoozeTimedOut
    /// No account session is live on this device; nothing was scheduled.
    case snoozeUnhandled
    /// A dismiss: nothing to do.
    case dismissed
}

/// The platform-neutral half of `PushRoutingBridge.respond(to:)`: it runs
/// the response's action and returns only once that action has settled, so the
/// delegate's completion handler — called after this returns — never tells iOS
/// the work is done while a Snooze add is still in flight.
@MainActor
public enum PushResponseDispatch {

    /// How long a background Snooze may hold the delegate's completion handler.
    /// iOS gives a background notification action a few seconds of runtime; an
    /// add normally settles in milliseconds, so this bounds a stuck add rather
    /// than shaping the common case.
    public static let snoozeBound: Duration = .seconds(5)

    public static func dispatch(
        actionIdentifier: String,
        userInfo: [AnyHashable: Any],
        route: ((URL) -> Void)?,
        snooze: (@MainActor @Sendable () async -> Void)?,
        bound: Duration = snoozeBound
    ) async -> PushResponseDispatchOutcome {
        switch PushResponseRouting.action(actionIdentifier: actionIdentifier, userInfo: userInfo) {
        case .dismissed:
            return .dismissed
        case .route(let url):
            guard let route else { return .routeUnhandled(url) }
            route(url)
            return .routed(url)
        case .snooze:
            guard let snooze else { return .snoozeUnhandled }
            switch await BoundedSettlement.run(within: bound, { await snooze() }) {
            case .settled: return .snoozed
            case .timedOut: return .snoozeTimedOut
            }
        }
    }

    /// The whole of `PushRoutingBridge.respond(to:)` except reading the four
    /// fields off a `UNNotificationResponse`: a Snooze goes to `responder` (the
    /// active session's owner, or the no-session fallback), and with no account
    /// session on this device nothing is scheduled (``PushResponseDispatchOutcome/snoozeUnhandled``).
    public static func respond(
        actionIdentifier: String,
        content: UNNotificationContent,
        requestIdentifier: String,
        route: ((URL) -> Void)?,
        responder: NotificationSnoozeResponder,
        bound: Duration = snoozeBound
    ) async -> PushResponseDispatchOutcome {
        var snooze: (@MainActor @Sendable () async -> Void)?
        if responder.canRespond {
            snooze = { @MainActor @Sendable in _ = await responder.respond(to: content, identifier: requestIdentifier) }
        }
        return await dispatch(
            actionIdentifier: actionIdentifier, userInfo: content.userInfo, route: route, snooze: snooze, bound: bound
        )
    }
}

// MARK: - BoundedSettlement

/// Runs async work and returns when it settles or when `bound` expires,
/// whichever comes first — so a completion handler that waits on it can
/// neither fire early nor hang.
public enum BoundedSettlement {

    public enum Outcome: Sendable, Equatable {
        case settled
        case timedOut
    }

    public static func run(
        within bound: Duration,
        _ work: @escaping @Sendable () async -> Void
    ) async -> Outcome {
        let gate = SettlementGate()
        return await withCheckedContinuation { continuation in
            let timer = Task {
                do { try await Task.sleep(for: bound) } catch { return }
                if await gate.claim() { continuation.resume(returning: .timedOut) }
            }
            Task {
                await work()
                if await gate.claim() { continuation.resume(returning: .settled) }
                timer.cancel()
            }
        }
    }
}

/// Lets exactly one of the two racers resume the continuation.
private actor SettlementGate {
    private var claimed = false

    func claim() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
