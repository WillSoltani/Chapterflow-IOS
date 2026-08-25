import Foundation

// MARK: - StagedCapturePurge

/// The rule for WHICH staged rows survive an account erasure, in one piece of
/// code with two callers.
///
/// The app reaches the outbox through ``ExtensionOutboxStorage``; the account
/// erasure reaches it through the App Group `UserDefaults` suite it already
/// holds, and confirms every removal by re-reading that suite rather than by
/// asking `synchronize()`. Those are different seams, but the decision about
/// whose capture is destroyed must not be written twice.
enum StagedCapturePurge {

    /// The payload to store next, and what a confirming re-read must find.
    struct Rewrite {
        /// The bytes to write, or `nil` when nothing is left and the key should
        /// be removed outright.
        let payload: Data?
        /// Whether any row stamped for the account was actually dropped. `false`
        /// means the account had nothing staged, which is already the wanted
        /// end state.
        let removedAny: Bool
        /// The ids of the rows that were kept and that this build can read. A
        /// re-read must still find every one of them: a purge that took a
        /// sibling with it is not a completed purge.
        let keptIDs: [String]
    }

    /// Drops the rows stamped for `fingerprint` and keeps every other element
    /// verbatim, including the ones this build cannot decode.
    ///
    /// Returns `nil` when the bytes are not a JSON array this build can walk —
    /// which is a refusal, never an empty rewrite: overwriting them would
    /// destroy every capture in them.
    static func removingRows(attributedTo fingerprint: String, from data: Data?) -> Rewrite? {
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
            if let row, row.attribution == .account(fingerprint: fingerprint) {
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

    /// Whether a re-read shows the account's rows gone and every kept row still
    /// there. Measured, never inferred from the write having returned.
    static func confirm(
        _ rewrite: Rewrite,
        attributedTo fingerprint: String,
        in after: ExtensionOutbox.StagedCaptures
    ) -> Bool {
        guard !after.payloadIsUnreadable, !after.storageIsUnavailable else { return false }
        guard !after.rows.contains(where: { $0.attribution == .account(fingerprint: fingerprint) })
        else { return false }
        return rewrite.keptIDs.allSatisfy { keptID in after.rows.contains { $0.id == keptID } }
    }
}
