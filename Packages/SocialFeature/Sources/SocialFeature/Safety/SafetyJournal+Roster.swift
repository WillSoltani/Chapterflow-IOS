import Foundation
import Persistence
import SwiftData

// MARK: - Who the user has blocked
//
// A block is enforced by user id, and a user id is not a person. Every surface
// that offered blocking knew the name of the person being blocked and then threw
// it away, so the only way to describe the blocked set afterwards was "3 people"
// — which is no use at all to someone trying to work out whether the person they
// mis-tapped last week is still hidden.
//
// So the name is written down at the moment the user blocks, next to the block
// list itself and under the same account-scoped key rule (``AccountScopedCache``,
// erased with the account, retained across sign-out like the list it describes).
// It is a label, never evidence: nothing about whether somebody is blocked is
// decided here, and a person with no label is still listed, still blocked, and
// still unblockable.

/// How this device knows one blocked person.
struct BlockedPersonLabel: Codable, Sendable, Equatable {
    /// Their display name when the user blocked them, if the surface had one.
    let name: String?
    /// When this device asked for the block.
    let blockedAt: Date
}

extension SafetyJournal {

    /// Where this account's blocked-person labels live.
    var blockedPeopleKey: String? {
        accountKey(named: "social.safety.blocked-people")
    }

    // MARK: - Labels

    /// Remembers how to describe somebody the user is blocking.
    ///
    /// Written BEFORE the block itself, deliberately: a label with no block is
    /// inert (nothing reads it unless the person is on the list), while a block
    /// with no label is a row the user cannot recognise. Returns whether it
    /// landed — the caller must never treat a lost label as a reason not to
    /// block.
    @discardableResult
    func rememberBlockedPerson(
        userID: String,
        displayName: String?,
        at date: Date = Date()
    ) -> Bool {
        guard let container, let key = blockedPeopleKey, !userID.isEmpty else { return false }
        let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        var labels = blockedPersonLabels()
        labels[userID] = BlockedPersonLabel(
            name: (trimmed?.isEmpty == false) ? trimmed : nil,
            blockedAt: date
        )
        guard let data = try? JSONEncoder().encode(labels),
              let json = String(data: data, encoding: .utf8) else { return false }
        let context = ModelContext(container)
        if let existing = Self.cachedRow(key: key, in: context) {
            existing.value = json
            existing.updatedAt = Date()
        } else {
            context.insert(CachedKeyValue(key: key, value: json))
        }
        return (try? context.save()) != nil
    }

    /// Every label this account has, keyed by user id. Empty when there is
    /// nowhere durable to keep them.
    func blockedPersonLabels() -> [String: BlockedPersonLabel] {
        guard let container, let key = blockedPeopleKey else { return [:] }
        guard let row = Self.cachedRow(key: key, in: ModelContext(container)),
              let data = row.value.data(using: .utf8),
              let labels = try? JSONDecoder().decode(
                  [String: BlockedPersonLabel].self, from: data
              ) else {
            return [:]
        }
        return labels
    }

    // MARK: - Settled answers, newest first

    /// The newest settled answer per person, refusals included.
    ///
    /// ``appliedBlockAnswers()`` is this with the refusals dropped, because what
    /// is BLOCKED may only follow from what the server accepted. What the app
    /// SAYS about a person needs the refusals too — that is the whole of the
    /// difference between "blocked" and "blocked here only".
    func latestBlockAnswers() -> [String: LatestBlockAnswer] {
        guard let container, let accountID, !accountID.isEmpty else { return [:] }
        let records = MutationOutcomeLedger.records(
            userId: accountID, kind: .safetyBlock, in: ModelContext(container)
        )
        var latest: [String: LatestBlockAnswer] = [:]
        for (subject, record) in records {
            let parts = subject.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[1].isEmpty else { continue }
            let userID = String(parts[1])
            if let existing = latest[userID], existing.recordedAt >= record.recordedAt { continue }
            latest[userID] = LatestBlockAnswer(
                blocked: parts[0] == "block",
                applied: record.wasApplied,
                recordedAt: record.recordedAt
            )
        }
        return latest
    }

    // MARK: - The roster

    /// Everybody the blocked-people surface must show, and what may honestly be
    /// said about each of them.
    ///
    /// - Parameter inForce: the set the rest of the app filters on, from
    ///   ``SocialRepository/blockedUserIds()``. Passed in rather than recomputed
    ///   so this screen cannot disagree with the screens that hide people.
    ///
    /// People with an unsettled UNBLOCK are listed too even though they are no
    /// longer in force: the retry for a refused unblock has to live somewhere,
    /// and dropping them at the moment they became visible again would leave the
    /// user believing the server had been told when it had not.
    func blockRoster(inForce: Set<String>) -> [BlockedPerson] {
        // Oldest first, so the last word about a person is the one that stands.
        var owed: [String: SafetyBlockIntent] = [:]
        for intent in blockIntents() { owed[intent.userID] = intent }
        let answers = latestBlockAnswers()
        let labels = blockedPersonLabels()
        let cachedList = cachedServerBlockedUserIDs()

        var userIDs = inForce
        for (userID, intent) in owed where !intent.blocked { userIDs.insert(userID) }

        return userIDs.map { userID in
            BlockedPerson(
                userId: userID,
                displayName: labels[userID]?.name,
                blockedAt: labels[userID]?.blockedAt,
                isBlocked: inForce.contains(userID),
                delivery: delivery(
                    for: userID, owed: owed[userID], answer: answers[userID], cached: cachedList
                )
            )
        }
        .sorted(by: Self.rosterOrder)
    }

    /// What the server has said about the latest ask about one person.
    ///
    /// Owed work speaks first and a settled answer second, because a person can
    /// have both: an applied block from last week and a queued unblock from this
    /// morning, in which case "confirmed" would describe an answer to a question
    /// the user has already moved on from.
    ///
    /// The ONE rule for this, deliberately not private: ``blockState(userID:)``
    /// answers the partner-detail and public-profile banners from it too, and two
    /// orderings would have those surfaces contradict this list about the same
    /// person at the same moment.
    func delivery(
        for userID: String,
        owed: SafetyBlockIntent?,
        answer: LatestBlockAnswer?,
        cached: Set<String>?
    ) -> SafetyDeliveryState {
        if let owed { return owed.isHeld ? .failed : .queued }
        if let answer { return answer.applied ? .confirmed : .failed }
        // No row and no record: the authoritative list is the server's own
        // statement, and it is what the acknowledgement was retired in favour of.
        return cached?.contains(userID) == true ? .confirmed : .unknown
    }

    /// Newest block first, then by name, then by id — total and stable, so the
    /// list does not reshuffle itself between two reads of the same state.
    private static func rosterOrder(_ lhs: BlockedPerson, _ rhs: BlockedPerson) -> Bool {
        switch (lhs.blockedAt, rhs.blockedAt) {
        case let (left?, right?) where left != right:
            return left > right
        case (nil, .some):
            return false
        case (.some, nil):
            return true
        default:
            break
        }
        if lhs.title != rhs.title { return lhs.title < rhs.title }
        return lhs.userId < rhs.userId
    }
}
