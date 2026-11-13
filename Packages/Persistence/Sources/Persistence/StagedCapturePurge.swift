import Foundation

// MARK: - StagedCapturePurge

/// The rule for WHICH staged rows survive an account erasure, in one piece of
/// code with two callers (``ErasedAccount/claims(_:)``).
///
/// The app reaches the outbox through ``ExtensionOutboxStorage``; the account
/// erasure reaches it through the App Group `UserDefaults` suite it already
/// holds, and confirms every removal by re-reading that suite rather than by
/// asking `synchronize()`. Those are different seams, but the decision about
/// whose capture is destroyed must not be written twice.
enum StagedCapturePurge {

    /// The erased account, as the purge rule needs it: the fingerprint its
    /// rows are stamped with, its capture session windows, and the instant the
    /// purge runs at, which is where a still-open window ends.
    struct ErasedAccount {
        let fingerprint: String
        /// Every recorded window. Those of another fingerprint never claim a
        /// row; they keep a row that also lies inside one of them.
        let windows: [CaptureSessionWindow]
        let purgeTime: Date

        /// The one rule (CL-029, OWNER_DECISIONS §O O10 addendum): a row
        /// stamped for this account, or an UNATTRIBUTED row whose `createdAt`
        /// lies inside one of this account's windows and inside no window of
        /// any other account. A row stamped for another account is never this
        /// account's, whatever window it falls in, and an unattributed row
        /// outside every one of this account's windows stays.
        ///
        /// Windows of different accounts can overlap: a publish closes the
        /// previous account's window at the very instant it opens the next one
        /// (both ends are inside), and the wall clock the windows are stamped
        /// with can move backwards. A row inside two accounts' windows cannot be
        /// told apart, so it is never claimed: it stays, and the purge counts it
        /// as residue (over-purging another account's work is the worse error).
        func claims(_ row: PendingExtensionItem) -> Bool {
            switch row.attribution {
            case .account(let stamped):
                return stamped == fingerprint
            case .unattributed:
                return insideOwnWindow(row.createdAt) && !insideAnotherAccountsWindow(row.createdAt)
            }
        }

        private func insideOwnWindow(_ instant: Date) -> Bool {
            windows.contains { $0.fingerprint == fingerprint && $0.contains(instant, openWindowEnd: purgeTime) }
        }

        private func insideAnotherAccountsWindow(_ instant: Date) -> Bool {
            windows.contains { $0.fingerprint != fingerprint && $0.contains(instant, openWindowEnd: purgeTime) }
        }
    }

    /// The payload to store next, and what a confirming re-read must find.
    struct Rewrite {
        /// The bytes to write, or `nil` when nothing is left and the key should
        /// be removed outright.
        let payload: Data?
        /// Whether any row the account claims was actually dropped. `false`
        /// means the account had nothing staged, which is already the wanted
        /// end state.
        let removedAny: Bool
        /// The ids of the rows that were kept and that this build can read. A
        /// re-read must still find every one of them: a purge that took a
        /// sibling with it is not a completed purge.
        let keptIDs: [String]
    }

    /// Drops the rows `account` claims and keeps every other element
    /// verbatim, including the ones this build cannot decode.
    ///
    /// Returns `nil` when the bytes are not a JSON array this build can walk —
    /// which is a refusal, never an empty rewrite: overwriting them would
    /// destroy every capture in them.
    static func removingRows(claimedBy account: ErasedAccount, from data: Data?) -> Rewrite? {
        let elements: [Any]
        if let data {
            guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
                return nil
            }
            elements = array
        } else {
            elements = []
        }

        var kept: [Any] = []
        var keptIDs: [String] = []
        var removedAny = false
        for element in elements {
            let row = ExtensionOutbox.decodeRow(element)
            if let row, account.claims(row) {
                removedAny = true
                continue
            }
            if let row { keptIDs.append(row.id) }
            kept.append(element)
        }
        guard removedAny else {
            return Rewrite(payload: data, removedAny: false, keptIDs: keptIDs)
        }
        guard !kept.isEmpty else {
            return Rewrite(payload: nil, removedAny: true, keptIDs: [])
        }
        guard let payload = try? JSONSerialization.data(withJSONObject: kept) else { return nil }
        return Rewrite(payload: payload, removedAny: true, keptIDs: keptIDs)
    }

    /// Whether a re-read shows every row the account claims gone and every
    /// kept row still there. Measured on `after`, a fresh read of the store,
    /// never inferred from the write having returned.
    static func confirm(
        _ rewrite: Rewrite,
        claimedBy account: ErasedAccount,
        in after: ExtensionOutbox.StagedCaptures
    ) -> Bool {
        guard !after.payloadIsUnreadable, !after.storageIsUnavailable else { return false }
        guard !after.rows.contains(where: account.claims) else { return false }
        return rewrite.keptIDs.allSatisfy { keptID in after.rows.contains { $0.id == keptID } }
    }
}
