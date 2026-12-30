/// Pure, stateless business logic for evaluating a user's subscription entitlement.
///
/// All methods are side-effect-free `Sendable` value semantics — safe to call from
/// any concurrency context.
public struct EntitlementEvaluator: Sendable {
    public init() {}

    // MARK: - Pro status

    /// `true` if the server opens Pro for this account.
    ///
    /// The plan decides, whatever `proStatus` says, because that is the rule of
    /// every server gate. The server moves the plan to FREE when access ends; until
    /// then a failed payment is `PRO` with `past_due` while it is retried.
    public func isPro(_ entitlement: Entitlement) -> Bool {
        entitlement.plan == .pro
    }

    /// `true` only for a Pro in good standing (`proStatus == "active"`).
    ///
    /// Never a gate. It confirms a new purchase and tells a screen whether the
    /// plan needs attention; access is ``isPro(_:)``.
    public func isProInGoodStanding(_ entitlement: Entitlement) -> Bool {
        isPro(entitlement) && entitlement.proStatus == "active"
    }

    // MARK: - Book access

    /// `true` if the user can start (or continue) the given book.
    ///
    /// Access is granted when ANY of the following is true:
    /// - The user is Pro.
    /// - The book is in the user's unlocked-book list.
    /// - The user has remaining free-start slots.
    public func canStart(bookId: String, entitlement: Entitlement) -> Bool {
        if isPro(entitlement) { return true }
        if entitlement.unlockedBookIds.contains(bookId) { return true }
        return entitlement.remainingFreeStarts > 0
    }

    // MARK: - Chapter access

    /// `true` if the chapter at `number` is within the unlocked range for this book.
    ///
    /// The server is the authority on unlock state; this mirrors the server's
    /// `unlockedThroughChapterNumber` boundary.
    public func isChapterUnlocked(number: Int, progress: BookProgress) -> Bool {
        number <= progress.unlockedThroughChapterNumber
    }

    /// `true` if the chapter ID appears in the state's unlocked-chapter list.
    public func isChapterUnlocked(chapterId: String, state: BookUserBookState) -> Bool {
        state.unlockedChapterIds.contains(chapterId)
    }
}
