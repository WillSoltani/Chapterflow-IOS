import Foundation
import CoreKit

// MARK: - Analytics consent loop (CR2-unaudited-surfaces-and-residual-contract-09, OD-15)

/// Why the last analytics-consent change did not reach the account.
public enum AnalyticsConsentIssue: Equatable, Sendable {
    /// Turning analytics ON was not confirmed by the server (it failed, or its
    /// answer did not echo `true`). Nothing is collected; the reader may retry.
    case optInNotConfirmed
    /// Turning analytics OFF stopped this device at once, but the account
    /// setting was not updated (the PATCH failed or did not echo `false`).
    case optOutNotSaved
}

/// The account's analytics opt-in is the server's `settings.privacy.analyticsParticipation`
/// (the web app and the beacon route read the same flag, `me/analytics/beacon/route.ts:38-91`).
/// This device mirrors it; it never invents one of its own.
///
/// - ON (invariant 3): `PATCH /book/me/settings` with
///   `{"settings":{"privacy":{"analyticsParticipation":true}}}`. Consent is granted
///   locally and in the live facade only when a 2xx echoes `true`. Anything else
///   leaves it denied and shows ``AnalyticsConsentIssue/optInNotConfirmed``.
/// - OFF (invariant 4): the facade is denied, and its queue discarded, BEFORE the
///   PATCH with `false` leaves. A failed PATCH shows
///   ``AnalyticsConsentIssue/optOutNotSaved``; it is never shown as success.
/// - Load (invariant 5): a server boolean replaces the recorded decision; an
///   absent value is "not opted in"; a failed or unreadable read changes nothing.
/// - Unknown (V4-08): until a read or an echo gives this model a server value,
///   ``analyticsParticipationKnown`` is `false` and Settings shows the opt-in as
///   unknown, never Off and never On.
/// - Pending opt-out (V4-08): an opt-out is recorded as pending for this account
///   (``PrivacySettingsService/analyticsOptOutPending``) before its PATCH leaves,
///   and cleared only when a server answer holds `false` (an echo, or a read
///   that says `false` or absent, which the beacon route reads as not opted
///   in) or the reader turns analytics back on. A relaunch with it still pending keeps
///   the device off, shows the issue, ignores a server `true`, and re-sends
///   `false` on every load until the server echoes it.
extension SettingsModel {

    /// Whether THIS device is collecting optional analytics now: the recorded
    /// decision the live facade was given. Default OFF.
    public var analyticsConsentEnabled: Bool { privacyService.isAnalyticsGranted }

    /// Whether the account has any recorded decision (it chose, it was asked,
    /// or the server said). The post-onboarding prompt asks only when it has none.
    public var analyticsConsentDecisionRecorded: Bool { privacyService.recordedConsent != nil }

    /// Turns the account's analytics opt-in on or off. See the extension docs for
    /// the order of operations. Ignored while another change is in flight.
    public func setAnalyticsConsent(_ enabled: Bool) async {
        guard analyticsConsentPendingTarget == nil else { return }
        guard let ticket = try? workPermit.begin() else { return }
        try? workPermit.commit(ticket) {
            analyticsConsentPendingTarget = enabled
            analyticsConsentIssue = nil
        }
        defer {
            try? workPermit.commit(ticket) { analyticsConsentPendingTarget = nil }
        }

        // An opt-out is pending until the account confirms it, so it survives a
        // relaunch; turning analytics back on withdraws it.
        privacyService.setAnalyticsOptOutPending(!enabled)
        if !enabled {
            // Privacy first: the device stops collecting and drops what it queued
            // before anything is sent. `DefaultAnalyticsClient.setConsent(.denied)`
            // clears memory and disk before it returns.
            await privacyService.setAnalyticsConsent(.denied)
        }

        let echoed: AnalyticsParticipationRecord?
        do {
            echoed = try await repository.patchAnalyticsParticipation(enabled)
        } catch {
            echoed = nil
        }
        guard (try? workPermit.validate(ticket)) != nil else { return }

        guard echoed == .recorded(enabled) else {
            // Not confirmed. ON: consent was never granted, so it stays denied.
            // OFF: the device already stopped; the account still says what it said.
            try? workPermit.commit(ticket) {
                analyticsConsentIssue = enabled ? .optInNotConfirmed : .optOutNotSaved
            }
            return
        }
        if enabled {
            await privacyService.setAnalyticsConsent(.granted)
        } else {
            privacyService.setAnalyticsOptOutPending(false)
        }
        try? workPermit.commit(ticket) {
            analyticsParticipationConfirmed = enabled
            analyticsParticipationKnown = true
            analyticsConsentIssue = nil
        }
    }

    /// V4-08: re-sends an opt-out a relaunch found unsaved. A no-op once the
    /// server has echoed `false` (the pending record is gone), while another
    /// change is in flight, or for an opt-out that failed in this model's
    /// lifetime (its Try Again is on screen).
    func retryPendingAnalyticsOptOut() async {
        guard retriesPendingOptOutOnLoad,
              privacyService.analyticsOptOutPending,
              analyticsConsentPendingTarget == nil else { return }
        await setAnalyticsConsent(false)
    }

    /// The "Try Again" of an unconfirmed change: re-sends the value it aimed at.
    public func retryAnalyticsConsent() async {
        switch analyticsConsentIssue {
        case .optInNotConfirmed: await setAnalyticsConsent(true)
        case .optOutNotSaved: await setAnalyticsConsent(false)
        case nil: return
        }
    }

    /// "Not now" on the post-onboarding prompt (OD-15): records that the account
    /// was asked and sends nothing.
    ///
    /// The record is a `.denied` decision under the account's existing consent key
    /// (`UserDefaultsAnalyticsConsentStore`, `com.chapterflow.privacy.analyticsConsent.<namespace>`),
    /// the key the account-erasure sweep already removes. It is written only when
    /// no decision exists, so it never overwrites a choice or a server value.
    public func recordAnalyticsConsentAsked() async {
        guard privacyService.recordedConsent == nil else { return }
        await privacyService.setAnalyticsConsent(.denied)
    }

    /// A fresh read of the account's opt-in for the post-onboarding prompt.
    /// Reconciles it like a load (invariant 5) and returns it, or `nil` when the
    /// read failed — unknown, which the prompt treats as "do not ask".
    public func readServerAnalyticsParticipation() async -> AnalyticsParticipationRecord? {
        guard let ticket = try? workPermit.begin() else { return nil }
        let snapshot: AccountSettingsSnapshot
        do {
            snapshot = try await repository.getAccountSettings()
        } catch {
            return nil
        }
        guard (try? workPermit.validate(ticket)) != nil else { return nil }
        await reconcileAnalyticsParticipation(snapshot.analyticsParticipation, ticket: ticket)
        return snapshot.analyticsParticipation
    }

    /// Invariant 5: the server's boolean replaces the recorded decision.
    ///
    /// - `.absent` is "not opted in", but it never invents a decision for an
    ///   account that has none, so the one prompt can still ask it.
    /// - `.unreadable` changes nothing (unknown is not "no").
    /// - A change in flight owns the state; a load does not race it.
    /// - An opt-out this device could not save is not undone by a read that still
    ///   says `true`: the device stays off and the issue stays on screen.
    func reconcileAnalyticsParticipation(_ record: AnalyticsParticipationRecord, ticket: UInt64) async {
        guard analyticsConsentPendingTarget == nil else { return }
        let serverValue: Bool
        switch record {
        case .recorded(let value):
            serverValue = value
        case .absent:
            guard privacyService.recordedConsent != nil else {
                try? workPermit.commit(ticket) {
                    analyticsParticipationConfirmed = false
                    analyticsParticipationKnown = true
                }
                return
            }
            serverValue = false
        case .unreadable:
            return
        }
        let optOutPending = privacyService.analyticsOptOutPending
        if serverValue, optOutPending || analyticsConsentIssue == .optOutNotSaved {
            // The account still says on; this device stays off and says so.
            try? workPermit.commit(ticket) {
                analyticsParticipationConfirmed = true
                analyticsParticipationKnown = true
                analyticsConsentIssue = .optOutNotSaved
            }
            return
        }
        guard (try? workPermit.validate(ticket)) != nil else { return }
        if !serverValue, optOutPending {
            // The account already holds the opt-out.
            privacyService.setAnalyticsOptOutPending(false)
        }
        let target: AnalyticsConsent = serverValue ? .granted : .denied
        if privacyService.recordedConsent != target {
            await privacyService.setAnalyticsConsent(target)
        }
        try? workPermit.commit(ticket) {
            analyticsParticipationConfirmed = serverValue
            analyticsParticipationKnown = true
            // An issue clears only when the account now holds what it aimed at;
            // an opt-in that still reads `false` keeps its Try Again.
            if analyticsConsentIssue == .optInNotConfirmed && serverValue
                || analyticsConsentIssue == .optOutNotSaved && !serverValue {
                analyticsConsentIssue = nil
            }
        }
    }

    // MARK: - AI processing consent (V2-13)

    /// Withdraws this account's OD-09 AI-processing consent. Ask the Book then
    /// shows its disclosure again before the next question, exactly as it did
    /// before the first agreement. The state shown afterwards is read back from
    /// the store, not assumed.
    public func withdrawAIProcessingConsent() {
        let namespace = accountContext.storageNamespace
        aiProcessingConsent.withdraw(forAccount: namespace)
        aiProcessingConsentGranted = aiProcessingConsent.isGranted(forAccount: namespace)
        aiProcessingConsentWithdrawn = !aiProcessingConsentGranted
    }
}
