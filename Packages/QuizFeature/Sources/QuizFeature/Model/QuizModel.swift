import Foundation
import Observation
import Models
import CoreKit

/// Observable model driving the server-authoritative quiz experience.
@Observable
@MainActor
public final class QuizModel {

    public enum Phase: Equatable {
        case idle
        case loading
        case active
        case submitting
        case result
        case error(String)
    }

    public enum DraftState: Equatable {
        case none
        case saving
        case saved
        case savedRequiresConnection
        case failed(String)
    }

    public private(set) var phase: Phase = .idle
    public private(set) var session: QuizClientSession?
    public private(set) var result: QuizAttemptResult?
    public private(set) var selectedAnswers: [String: String] = [:]
    public private(set) var retryEligibleAt: Date?
    public private(set) var isOnline: Bool = true
    public private(set) var draftState: DraftState = .none
    /// The notice at the top of the quiz. A refusal that is still in force comes
    /// before what became of the last try.
    public var submissionMessage: String? {
        attemptLimitNotice ?? freeBookRefusal?.message ?? outcomeMessage
    }
    /// Set only when a server-confirmed response proves this chapter's quiz
    /// already has a recorded outcome — whether that response arrived as a
    /// stale-submit refresh or as an ordinary load. `nil` means the server has
    /// told us nothing of the kind.
    public private(set) var serverRecordedAttempt: ServerRecordedAttempt?
    /// True while a sent submission's fate is unknown — it may or may not have
    /// been graded. Never a pass, never a fail.
    public private(set) var submissionIsUnverified: Bool = false
    /// True after the server refused a try because of its hourly limit, until a
    /// load reaches the server: another submit right now can only be refused again.
    public private(set) var attemptLimitReached: Bool = false
    /// The free-book check's refusal of the last load or submit, until a load
    /// reaches the server. The quiz GET runs the same check, so a loaded quiz
    /// proves the check passed.
    public private(set) var freeBookRefusal: UserFacingError?
    /// Server-reported unlock that came back with a recorded attempt. Derived
    /// from `BookProgress.unlockedThroughChapterNumber`, never from a local guess.
    public private(set) var serverConfirmedUnlockedNextChapter: Bool = false
    /// The score the server says it recorded for this chapter's latest attempt:
    /// the quiz GET's `quiz.result` block, exposed only for a server-confirmed
    /// load whose session is `cooldown` or `passed`. Never computed on the
    /// device; `nil` for a cache-served load, a `ready` session, or a body
    /// without `result`. See ``QuizModel/serverRecordedScore(in:)``.
    public private(set) var serverRecordedScore: RecordedQuizAttempt?

    /// What became of the last try, unless a refusal is still in force.
    private var outcomeMessage: String?
    /// When the server last refused a try for its hourly limit. Outlives
    /// ``attemptLimitReached``: the quiz GET does not report the limit, so a
    /// `ready` answer opens Submit but does not say that the hour is over.
    private var attemptLimitRefusedAt: Date?

    public let bookId: String
    public let chapterNumber: Int
    public let tone: ToneKey?

    private let repository: any QuizRepository
    private let analytics: any AnalyticsClient
    private let workPermit: SessionWorkPermit
    /// The NET-02 reachability probe: a point-in-time read of the ONE shared
    /// path monitor, never a monitor of this model's own.
    @ObservationIgnored private var isConnected: @Sendable () -> Bool
    /// The ONE time source for the retry gate and the displayed remaining
    /// cooldown: the device clock unless a test injects one.
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?
    @ObservationIgnored private var draftRevision = 0

    /// - Parameter isConnected: the reachability probe used until ``load()``
    ///   adopts the repository's own — see ``QuizRepository/connectivityProbe()``.
    ///   Tests inject a deterministic one. In the app the adopted probe is the
    ///   ONE shared `ReachabilityService` that `LiveQuizRepository` already reads
    ///   before putting a submit on the wire, so the banner and the primary
    ///   action cannot disagree with the transport, and the adoption runs on a
    ///   path that executes on every load rather than through an environment hop
    ///   that may not resolve. The `true` default therefore governs only the
    ///   window before the first load reaches the repository — previews and
    ///   render guards. `QuizConnectivityTests` pins each of those claims.
    /// - Parameter now: the clock the retry cooldown is anchored to (the device
    ///   clock plus the server's `cooldownSeconds`). Tests inject one to watch
    ///   ``canRetry(at:)`` flip at exactly the eligible instant.
    public init(
        bookId: String,
        chapterNumber: Int,
        tone: ToneKey? = nil,
        repository: any QuizRepository,
        workPermit: SessionWorkPermit = SessionWorkPermit(),
        analytics: any AnalyticsClient = NoopAnalyticsClient(),
        isConnected: @escaping @Sendable () -> Bool = { true },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.bookId = bookId
        self.chapterNumber = chapterNumber
        self.tone = tone
        self.repository = repository
        self.workPermit = workPermit
        self.analytics = analytics
        self.isConnected = isConnected
        self.now = now
    }

    // MARK: - Connectivity

    /// Adopts the composition root's shared reachability probe and publishes it.
    ///
    /// Replaces the probe rather than starting an observer, so calling it twice
    /// leaks nothing: there is no monitor, no queue and no handler to cancel.
    /// The previous implementation built a `Network` path monitor per call and
    /// dropped the earlier one without cancelling it — a duplicate of the single
    /// shared `ReachabilityService` monitor, and a leak on the second call.
    public func adoptConnectivityProbe(_ probe: @escaping @Sendable () -> Bool) {
        isConnected = probe
        refreshConnectivity()
    }

    /// Re-reads the probe and publishes it, under this scope's permit.
    public func refreshConnectivity() {
        guard let ticket = try? workPermit.begin() else { return }
        try? workPermit.commit(ticket) {
            publishMeasuredConnectivity()
        }
    }

    /// The ONE production assignment site of ``isOnline``: every write is a
    /// fresh read of the adopted probe, never a value inferred from an outcome.
    /// (The `#if DEBUG` preview injector at the bottom of this file is the other
    /// writer, and never compiles into a release build.)
    ///
    /// Must be called inside an existing `workPermit.commit`, or through
    /// ``refreshConnectivity()`` — never nested inside another commit.
    private func publishMeasuredConnectivity() {
        isOnline = isConnected()
    }

    // MARK: - Actions

    public func load() async {
        guard let ticket = try? workPermit.begin() else { return }
        draftRevision += 1
        draftSaveTask?.cancel()
        draftSaveTask = nil
        // Only a load that genuinely reaches the server may settle what the
        // server already knows about an attempt this device sent. A cache-served
        // or failed load confirms nothing, so its markers are put back.
        let pending = pendingServerConfirmation
        try? workPermit.commit(ticket) {
            phase = .loading
            selectedAnswers = [:]
            result = nil
            retryEligibleAt = nil
            draftState = .none
            clearServerConfirmationState()
        }
        // NET-02: take connectivity from the repository's own probe — the same
        // read it makes before a submit reaches the wire. This runs on every
        // load, so the screen never shows a connectivity value the app has not
        // measured, and it happens BEFORE the request so a load that fails or is
        // served from cache still leaves the banner and the primary action
        // measured.
        adoptConnectivityProbe(await repository.connectivityProbe())
        do {
            let loaded = try await repository.loadQuiz(
                bookId: bookId,
                n: chapterNumber,
                tone: tone
            )
            let confirmation = serverConfirmation(in: loaded, submittedAttempt: nil)
            try workPermit.commit(ticket) {
                session = loaded.response.quiz
                selectedAnswers = loaded.selectedAnswers
                draftState = loaded.selectedAnswers.isEmpty ? .none : .saved
                phase = .active
                // The one gate (server-confirmed, cooldown or passed) lives in
                // `serverRecordedScore(in:)`; a cache-served load yields nil.
                serverRecordedScore = Self.serverRecordedScore(in: loaded)
                if loaded.isServerConfirmed {
                    apply(confirmation, answeringPending: pending)
                } else {
                    restore(pending)
                }
            }
        } catch where error.isCancellation {
            try? workPermit.commit(ticket) {
                phase = .idle
                restore(pending)
            }
        } catch {
            try? workPermit.commit(ticket) {
                restore(pending)
                // Only this load's own failure decides what the error screen offers.
                freeBookRefusal = Self.freeBookRefusal(error)
                phase = .error(freeBookRefusal?.message ?? error.localizedDescription)
            }
        }
    }

    public func selectAnswer(_ choiceId: String, for questionId: String) {
        guard phase == .active,
              let session,
              let question = session.questions.first(where: { $0.questionId == questionId }),
              question.choices.contains(where: { $0.choiceId == choiceId }),
              let ticket = try? workPermit.begin() else {
            return
        }
        try? workPermit.commit(ticket) {
            selectedAnswers[questionId] = choiceId
            outcomeMessage = nil
        }
        scheduleDraftSave(session: session, ticket: ticket)
    }

    private func scheduleDraftSave(session: QuizClientSession, ticket: UInt64) {
        draftRevision += 1
        let revision = draftRevision
        let answers = selectedAnswers
        let repository = repository
        let bookId = bookId
        let chapterNumber = chapterNumber

        draftSaveTask?.cancel()
        draftState = .saving
        draftSaveTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await repository.saveDraft(
                    bookId: bookId,
                    n: chapterNumber,
                    session: session,
                    selectedAnswers: answers
                )
                try Task.checkCancellation()
                guard let self, self.draftRevision == revision else { return }
                try self.workPermit.commit(ticket) {
                    self.draftState = .saved
                }
            } catch where error.isCancellation {
                return
            } catch {
                guard let self, self.draftRevision == revision else { return }
                try? self.workPermit.commit(ticket) {
                    self.draftState = .failed(error.localizedDescription)
                }
            }
        }
    }

    public func submit() async {
        guard phase == .active, canSubmit, let session else { return }
        guard let ticket = try? workPermit.begin() else { return }

        draftRevision += 1
        let pendingDraftSave = draftSaveTask
        pendingDraftSave?.cancel()
        draftSaveTask = nil

        let responses = orderedResponses(for: session)

        try? workPermit.commit(ticket) {
            phase = .submitting
            draftState = .saving
            clearServerConfirmationState()
        }
        await pendingDraftSave?.value
        if Task.isCancelled {
            try? workPermit.commit(ticket) { phase = .active }
            return
        }
        do {
            let outcome = try await repository.submitAttempt(
                bookId: bookId,
                n: chapterNumber,
                session: session,
                responses: responses
            )
            switch outcome {
            case .graded(let graded, let draftCleared):
                try workPermit.commit(ticket) {
                    if !graded.passed, graded.cooldownSeconds > 0 {
                        retryEligibleAt = now().addingTimeInterval(
                            TimeInterval(graded.cooldownSeconds)
                        )
                    } else {
                        retryEligibleAt = nil
                    }
                    result = graded
                    draftState = draftCleared
                        ? .none
                        : .failed("The server graded this quiz, but the local draft still needs cleanup.")
                    phase = .result
                }
                recordServerResult(graded)

            case .draftSavedRequiresConnection:
                try workPermit.commit(ticket) {
                    draftState = .savedRequiresConnection
                    phase = .active
                    // The repository declined to transmit. Re-READ the probe
                    // rather than inferring "offline" from that outcome: the
                    // banner then reports a measurement taken at the moment of
                    // refusal even if no path-change signal ever reached this
                    // screen.
                    publishMeasuredConnectivity()
                }

            case .refreshedAfterStale(let loaded):
                try workPermit.commit(ticket) {
                    applyRefreshedSession(loaded, submittedAttempt: session.attemptNumber)
                }
            }
        } catch where error.isCancellation {
            try? workPermit.commit(ticket) { phase = .active }
        } catch let error as QuizDraftError {
            try? workPermit.commit(ticket) {
                draftState = .failed(error.errorDescription ?? "The draft could not be saved.")
                outcomeMessage = error.errorDescription
                phase = .active
            }
        } catch let error as AppError {
            try? workPermit.commit(ticket) { applySubmitFailure(error) }
        } catch {
            try? workPermit.commit(ticket) {
                draftState = .saved
                outcomeMessage = error.localizedDescription
                phase = .active
            }
        }
    }

    private func applySubmitFailure(_ error: AppError) {
        draftState = .saved
        if Self.leavesSubmissionUnverified(error) {
            submissionIsUnverified = true
            outcomeMessage = Self.unverifiedSubmissionMessage
        } else if error.rateLimitScope == .quizAttempts {
            attemptLimitReached = true
            attemptLimitRefusedAt = now()
        } else if let refusal = Self.freeBookRefusal(error) {
            freeBookRefusal = refusal
        } else {
            outcomeMessage = error.errorDescription ?? error.code
        }
        phase = .active
    }

    private func orderedResponses(for session: QuizClientSession) -> [QuizAnswerSubmission] {
        session.questions.compactMap { question in
            selectedAnswers[question.questionId].map {
                QuizAnswerSubmission(questionId: question.questionId, selectedChoiceId: $0)
            }
        }
    }

    private func clearServerConfirmationState() {
        serverRecordedAttempt = nil
        submissionIsUnverified = false
        attemptLimitReached = false
        attemptLimitRefusedAt = nil
        freeBookRefusal = nil
        serverConfirmedUnlockedNextChapter = false
        serverRecordedScore = nil
        outcomeMessage = nil
    }

    /// The hourly-limit notice, for as long as the refused try can keep the limit
    /// in force. It claims saved answers only while the draft really is stored.
    private var attemptLimitNotice: String? {
        guard let refusedAt = attemptLimitRefusedAt,
              now() < refusedAt.addingTimeInterval(Self.attemptLimitWindow) else { return nil }
        switch draftState {
        case .saving, .saved, .savedRequiresConnection: return Self.attemptLimitMessage
        case .none, .failed: return Self.attemptLimitMessageWithoutDraft
        }
    }

    private var pendingServerConfirmation: PendingServerConfirmation {
        PendingServerConfirmation(
            recorded: serverRecordedAttempt,
            unverified: submissionIsUnverified,
            attemptLimitReached: attemptLimitReached,
            attemptLimitRefusedAt: attemptLimitRefusedAt,
            freeBookRefusal: freeBookRefusal,
            unlockedNextChapter: serverConfirmedUnlockedNextChapter,
            message: outcomeMessage
        )
    }

    private func restore(_ pending: PendingServerConfirmation) {
        attemptLimitReached = pending.attemptLimitReached
        attemptLimitRefusedAt = pending.attemptLimitRefusedAt
        freeBookRefusal = pending.freeBookRefusal
        guard pending.concernsSentAttempt else { return }
        serverRecordedAttempt = pending.recorded
        submissionIsUnverified = pending.unverified
        serverConfirmedUnlockedNextChapter = pending.unlockedNextChapter
        outcomeMessage = pending.message
    }

    /// Reads what the server confirmed about this chapter, from the one
    /// derivation in ``QuizServerConfirmation``.
    private func serverConfirmation(
        in loaded: LoadedQuiz,
        submittedAttempt: Int?
    ) -> ServerConfirmation {
        Self.serverConfirmation(
            in: loaded,
            chapterNumber: chapterNumber,
            submittedAttempt: submittedAttempt
        )
    }

    /// Writes what a server-confirmed load settled.
    ///
    /// The notice at the top of the quiz reports on an attempt *this device
    /// sent*, so it is written only when there was one waiting on an answer.
    /// Simply opening an already-passed chapter has no attempt to report; the
    /// sticky area's own copy and its Continue action carry that state.
    private func apply(
        _ confirmation: ServerConfirmation,
        answeringPending pending: PendingServerConfirmation
    ) {
        serverRecordedAttempt = confirmation.recorded
        submissionIsUnverified = false
        serverConfirmedUnlockedNextChapter = confirmation.unlockedNextChapter
        outcomeMessage = pending.concernsSentAttempt ? confirmation.recorded?.message : nil
        // A `ready` answer does not say that the hour is over; a pass or a
        // cooldown has its own copy.
        attemptLimitRefusedAt = confirmation.recorded == nil ? pending.attemptLimitRefusedAt : nil
    }

    /// Applies a server session fetched because the submitted attempt was stale.
    ///
    /// When the refreshed session proves the server already consumed the attempt,
    /// the user is told exactly that. Only a session the server has genuinely
    /// re-opened is described as "changed — review it".
    private func applyRefreshedSession(_ loaded: LoadedQuiz, submittedAttempt: Int?) {
        session = loaded.response.quiz
        selectedAnswers = loaded.selectedAnswers
        draftState = loaded.selectedAnswers.isEmpty ? .none : .saved
        result = nil
        retryEligibleAt = nil
        phase = .active

        let confirmation = serverConfirmation(in: loaded, submittedAttempt: submittedAttempt)
        serverRecordedScore = Self.serverRecordedScore(in: loaded)
        serverRecordedAttempt = confirmation.recorded
        submissionIsUnverified = false
        serverConfirmedUnlockedNextChapter = confirmation.unlockedNextChapter
        outcomeMessage = confirmation.recorded?.message
            ?? String(localized: "The quiz changed on the server. Review it before submitting again.")
    }

    /// Client analytics only (consent-gated, W4-SETTINGS-ANALYTICS). Nothing is
    /// posted to the quiz events route: the server records `quiz_passed` /
    /// `quiz_failed` itself on submit (`_lib/quiz-submit-service.ts:821`), and the
    /// route rejects both types with 400 `invalid_event` (`events/route.ts:30-38`).
    private func recordServerResult(_ graded: QuizAttemptResult) {
        let score = graded.scorePercent
        analytics.track(.quizSubmitted(bookId: bookId, chapter: chapterNumber, score: score))
        if graded.passed {
            analytics.track(.custom(name: "quiz_passed", properties: [
                "bookId": bookId,
                "chapter": String(chapterNumber),
                "score": String(score),
            ]))
        }
    }

    public func retry() async {
        guard canRetry(at: now()) else { return }
        await load()
    }

    /// Test synchronization point for the retained draft task.
    func waitForDraftSave() async {
        await draftSaveTask?.value
    }

    // MARK: - Computed state

    public var canSubmit: Bool {
        phase == .active && sessionCanSubmit && allAnswered
    }

    public var requiresSessionRefresh: Bool {
        session != nil && !sessionCanSubmit
    }

    /// True when only fresh server truth can make the next action meaningful.
    ///
    /// Wider than ``requiresSessionRefresh``: a session can still be perfectly
    /// submittable while the server's view of the attempt this device already
    /// sent is unknown (``submissionIsUnverified``), already recorded
    /// (``serverRecordedAttempt``) or refused (``submitRefused``). Screens
    /// use this to keep the copy and the offered control in agreement.
    public var requiresServerRefresh: Bool {
        requiresSessionRefresh || submissionIsUnverified || submitRefused || serverRecordedAttempt != nil
    }

    private var sessionCanSubmit: Bool {
        guard let session,
              let attemptNumber = session.attemptNumber,
              attemptNumber > 0,
              session.status == .ready else {
            return false
        }
        return session.nextAttemptNumber == attemptNumber
    }

    public var allAnswered: Bool {
        guard let session else { return false }
        return session.questions.allSatisfy { selectedAnswers[$0.questionId] != nil }
    }

    /// Whether a failed attempt may be retried at `date`. A view passes its
    /// `TimelineView` date, so the gate opens on screen at the eligible instant
    /// with no model mutation.
    public func canRetry(at date: Date) -> Bool {
        guard let result, !result.passed else { return false }
        guard let eligibleAt = retryEligibleAt else { return true }
        return date >= eligibleAt
    }

    /// Seconds left before a retry is allowed, measured at `date`.
    public func cooldownRemaining(at date: Date) -> TimeInterval {
        guard let eligibleAt = retryEligibleAt else { return 0 }
        return max(0, eligibleAt.timeIntervalSince(date))
    }

    /// ``canRetry(at:)`` on this model's clock, read when called. Not a live
    /// signal: a screen that must change at expiry reads ``canRetry(at:)``.
    public var canRetry: Bool { canRetry(at: now()) }

    /// ``cooldownRemaining(at:)`` on this model's clock, read when called.
    public var cooldownRemaining: TimeInterval { cooldownRemaining(at: now()) }

    public var passingScorePercent: Int {
        session?.passingScorePercent ?? 70
    }

    public var unlockedNextChapter: Bool {
        result?.unlockedNextChapter ?? false
    }
}

#if DEBUG
extension QuizModel {
    func injectResultForPreview(
        session: QuizClientSession,
        result: QuizAttemptResult,
        cooldownSeconds: Int = 0
    ) {
        self.session = session
        self.result = result
        self.phase = .result
        if !result.passed, cooldownSeconds > 0 {
            self.retryEligibleAt = now().addingTimeInterval(TimeInterval(cooldownSeconds))
        }
        self.selectedAnswers = Dictionary(
            uniqueKeysWithValues: result.questionResults.compactMap { questionResult in
                guard let choiceId = questionResult.selectedChoiceId else { return nil }
                return (questionResult.questionId, choiceId)
            }
        )
    }

    func injectActiveForPreview(
        session: QuizClientSession,
        selectedAnswers: [String: String] = [:],
        isOnline: Bool = true
    ) {
        self.session = session
        self.phase = .active
        self.selectedAnswers = selectedAnswers
        self.isOnline = isOnline
        self.draftState = selectedAnswers.isEmpty ? .none : .saved
    }
}
#endif
