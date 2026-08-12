import Foundation
import Persistence
import SwiftData

// MARK: - What outlives the work
//
// A block's evidence is destroyed by its own success. The journal row is deleted
// the moment the dispatcher applies it, and the acknowledgement that replaces it
// is consumed by the next authoritative list read. Whatever is left after that
// has to be durable, or the block is being held by an actor property and dies
// with the process — which is exactly the failure this package set out to close,
// one drain later.
//
// So two things are written down here: the authoritative block list itself, and
// a pointer to the most recent report, whose outcome must stay answerable after
// the screen that filed it is gone. Both are account-scoped
// (``AccountScopedCache``), and both use the same ``CachedKeyValue`` primitive
// the outcome ledger uses, so neither adds a schema version.

extension SafetyJournal {

    // MARK: - Durable keys

    /// Where this account's last authoritative block list is cached.
    var blockListKey: String? {
        accountKey(named: "social.safety.block-list")
    }

    /// Where the key of this account's most recent report is remembered — for
    /// the account as a whole, or for reports filed against one person.
    ///
    /// Both, because "your last report" and "your last report about *them*" are
    /// different facts, and a partner's screen that showed the first would be
    /// telling the user about somebody else's report.
    func latestReportPointerKey(targetUserID: String?) -> String? {
        guard let targetUserID, !targetUserID.isEmpty else {
            return accountKey(named: "social.safety.latest-report")
        }
        return accountKey(named: "social.safety.latest-report.\(targetUserID)")
    }

    /// Where every per-person report pointer for this account lives. The
    /// account-wide key is this without the trailing dot, so the prefix selects
    /// the per-person rows and only those.
    private var latestReportTargetPointerPrefix: String? {
        accountKey(named: "social.safety.latest-report.")
    }

    private func accountKey(named name: String) -> String? {
        guard let accountID, !accountID.isEmpty else { return nil }
        return AccountScopedCache.key(userId: accountID, name: name)
    }

    // MARK: - The authoritative block list

    /// The last authoritative block list this account read, or `nil` when it has
    /// never read one.
    ///
    /// `nil` is unread, never "nobody is blocked" — the same distinction the
    /// in-memory copy made, now kept across launches instead of lost at one.
    func cachedServerBlockedUserIDs() -> Set<String>? {
        guard let container, let key = blockListKey else { return nil }
        guard let row = Self.cachedRow(key: key, in: ModelContext(container)),
              let data = row.value.data(using: .utf8),
              let ids = try? JSONDecoder().decode([String].self, from: data) else {
            return nil
        }
        return Set(ids)
    }

    /// Caches an authoritative block list durably.
    ///
    /// Returns `false` when there is nowhere to put it. That answer matters:
    /// it is the caller's signal that nothing may be retired against this list,
    /// because a list that will not survive the process cannot supersede an
    /// acknowledgement that would have.
    @discardableResult
    func cacheServerBlockedUserIDs(_ userIDs: Set<String>) -> Bool {
        guard let key = blockListKey,
              let data = try? JSONEncoder().encode(userIDs.sorted()),
              let json = String(data: data, encoding: .utf8) else {
            return false
        }
        return write(json, forKey: key)
    }

    // MARK: - The most recent report

    /// Remembers which report the safety surfaces should ask about next time,
    /// both for the account and for the person it was filed against.
    ///
    /// Held on disk because the alternative — a property on the model that filed
    /// it — makes every outcome but `.queued` unreachable in production: leaving
    /// the screen forgets the key, and a report the server went on to refuse is
    /// then never surfaced to anybody.
    func rememberLatestReport(reportKey: String, targetUserID: String?) {
        guard !reportKey.isEmpty else { return }
        if let key = latestReportPointerKey(targetUserID: nil) {
            _ = write(reportKey, forKey: key)
        }
        if let targetUserID, !targetUserID.isEmpty,
           let key = latestReportPointerKey(targetUserID: targetUserID) {
            _ = write(reportKey, forKey: key)
        }
    }

    /// The most recent report this account filed — about one person when asked
    /// about one, otherwise about anybody.
    func latestReportKey(targetUserID: String?) -> String? {
        guard let container, let key = latestReportPointerKey(targetUserID: targetUserID) else {
            return nil
        }
        guard let value = Self.cachedRow(key: key, in: ModelContext(container))?.value,
              !value.isEmpty else {
            return nil
        }
        return value
    }

    /// Retires the account-wide "your last report" pointer, so the banner it
    /// drives stops being permanent.
    ///
    /// Blocks got a retirement discipline — an acknowledgement is consumed by the
    /// authoritative list read that supersedes it — and reports had none. Nothing
    /// ever consumed this pointer or the `.safetyReport` record behind it, so the
    /// top of Reading Partners carried a banner about the account's first ever
    /// report for the life of the account, on a surface the reported person need
    /// not even appear on.
    ///
    /// Retiring is deliberately narrow. Only the ACCOUNT-WIDE pointer goes, and
    /// only while it still names `reportKey` — a report filed since is a
    /// different fact and must not be swallowed by a stale dismissal.
    ///
    /// The `.safetyReport` record and the per-person pointers go too, but only
    /// for a report the server APPLIED: nothing about it is owed and nothing is
    /// refused, so nothing is lost, and without that one ledger row would
    /// accumulate per report forever. A queued or refused report keeps both — its
    /// work is still owed, and the reported person's own screen has to go on
    /// saying so, with its retry intact.
    ///
    /// - Returns: whether the pointer is gone afterwards. `false` means the
    ///   banner will be back, and the caller must not pretend otherwise.
    @discardableResult
    func retireLatestReport(reportKey: String) -> Bool {
        guard let container, let accountID, !accountID.isEmpty, !reportKey.isEmpty,
              let accountWideKey = latestReportPointerKey(targetUserID: nil) else { return false }
        let context = ModelContext(container)
        guard let row = Self.cachedRow(key: accountWideKey, in: context) else { return true }
        guard row.value == reportKey else { return false }
        context.delete(row)
        if reportState(reportKey: reportKey) == .confirmed {
            MutationOutcomeLedger.stageConsume(
                userId: accountID, kind: .safetyReport, subjectIds: [reportKey], in: context
            )
            if let prefix = latestReportTargetPointerPrefix {
                for pointer in Self.cachedRows(prefix: prefix, in: context)
                where pointer.value == reportKey {
                    context.delete(pointer)
                }
            }
        }
        return (try? context.save()) != nil
    }

    /// Upserts one durable account-scoped value. `false` when it did not land —
    /// never reported as stored.
    private func write(_ value: String, forKey key: String) -> Bool {
        guard let container else { return false }
        let context = ModelContext(container)
        if let existing = Self.cachedRow(key: key, in: context) {
            existing.value = value
            existing.updatedAt = Date()
        } else {
            context.insert(CachedKeyValue(key: key, value: value))
        }
        return (try? context.save()) != nil
    }

    // MARK: - Settled answers, by person

    /// The dispatcher's latest APPLIED answer per person — `true` blocked,
    /// `false` unblocked.
    ///
    /// A refused answer is deliberately absent. It settles nothing about what the
    /// server holds, and the row it describes is still on disk saying the work is
    /// owed, so letting it speak here would let a rejection un-hide somebody.
    func appliedBlockAnswers() -> [String: Bool] {
        guard let container, let accountID, !accountID.isEmpty else { return [:] }
        let records = MutationOutcomeLedger.records(
            userId: accountID, kind: .safetyBlock, in: ModelContext(container)
        )
        var latest: [String: LatestBlockAnswer] = [:]
        for (subject, record) in records {
            let parts = subject.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[1].isEmpty else { continue }
            let userID = String(parts[1])
            // Whichever direction it was about, the newest verdict is the one
            // that speaks — including a refusal, which is why the filter below
            // comes after the fold rather than inside it.
            if let existing = latest[userID], existing.recordedAt >= record.recordedAt { continue }
            latest[userID] = LatestBlockAnswer(
                blocked: parts[0] == "block",
                applied: record.wasApplied,
                recordedAt: record.recordedAt
            )
        }
        return latest.compactMapValues { $0.applied ? $0.blocked : nil }
    }

    // MARK: - Re-arming refused work

    /// Puts a refused report back in the drainable set, and drops the refusal
    /// that described it.
    ///
    /// A quarantined row is filtered out of the dispatcher's pending fetch and
    /// there is no other way back in, so without this the retry offered on a
    /// failed report is a control that provably does nothing (AGENTS §14). The
    /// attempt count is cleared with the status: this is the user asking again,
    /// not the tail of the run that gave up.
    ///
    /// Returns `false` when there was no held row — nothing was retried and the
    /// caller must not say otherwise.
    @discardableResult
    func rearmReport(reportKey: String) -> Bool {
        guard let accountID, !accountID.isEmpty, !reportKey.isEmpty else { return false }
        let mutationID = Self.reportMutationID(accountID: accountID, reportKey: reportKey)
        return rearm(mutationIDs: [mutationID], subjects: [reportKey], kind: .safetyReport)
    }

    /// The same for a refused block or unblock. Every held row about this person
    /// is re-armed, so a retry cannot leave half of a stalled stream behind.
    @discardableResult
    func rearmBlock(userID: String) -> Bool {
        guard !userID.isEmpty else { return false }
        let held = blockIntents().filter { $0.userID == userID && $0.isHeld }
        guard !held.isEmpty else { return false }
        return rearm(
            mutationIDs: held.map(\.mutationID),
            subjects: ["block:\(userID)", "unblock:\(userID)"],
            kind: .safetyBlock
        )
    }

    /// Re-arms rows and retires the settled verdicts about them in ONE save, so
    /// a row can never be owed again while a stale `.failed` still describes it.
    private func rearm(
        mutationIDs: [String],
        subjects: [String],
        kind: MutationKind
    ) -> Bool {
        guard let container, let accountID, !accountID.isEmpty else { return false }
        let context = ModelContext(container)
        var rearmed = false
        for mutationID in mutationIDs {
            var descriptor = FetchDescriptor<PendingMutation>(
                predicate: #Predicate { $0.mutationId == mutationID }
            )
            descriptor.fetchLimit = 1
            guard let row = (try? context.fetch(descriptor))?.first,
                  row.userId == accountID,
                  row.status != .pending else { continue }
            row.statusRaw = MutationStatus.pending.rawValue
            row.attemptCount = 0
            row.lastError = nil
            rearmed = true
        }
        guard rearmed else { return false }
        MutationOutcomeLedger.stageConsume(
            userId: accountID, kind: kind, subjectIds: subjects, in: context
        )
        return (try? context.save()) != nil
    }

    // MARK: - Private

    static func cachedRow(key: String, in context: ModelContext) -> CachedKeyValue? {
        var descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key == key }
        )
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    static func cachedRows(prefix: String, in context: ModelContext) -> [CachedKeyValue] {
        let descriptor = FetchDescriptor<CachedKeyValue>(
            predicate: #Predicate { $0.key.starts(with: prefix) }
        )
        return (try? context.fetch(descriptor)) ?? []
    }
}
