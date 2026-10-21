import Foundation
import Testing
import SwiftData
import os
import CoreKit
import Models
@testable import Networking
@testable import AIFeature

/// Red-team X (askBook follow-up, Invariant 25): a chapter number given to
/// `AskTheBookModel` rides every ask the model sends (the first question, a
/// follow-up and a resend), through `AIRepository.askBook` and
/// `LiveAIRepository` to the `chapterNumber` key the deployed route reads
/// (`ask/route.ts:113`). A model built without one sends none.
@MainActor
@Suite("AskChapterNumberThreadingTests")
struct AskChapterNumberThreadingTests {

    // MARK: Recording repository

    @Test("a model built with chapterNumber 3 passes 3 on the first question, a follow-up and a resend")
    func recordingRepositoryReceivesTheChapter() async throws {
        let repository = ChapterRecordingRepository(endings: [.answer, .closeWithoutDone, .answer])
        let model = AskTheBookModel(
            bookId: "b-chapter",
            repository: repository,
            chapterNumber: 3,
            consent: TestConsent.granted(for: repository)
        )

        model.inputText = "What is a habit loop?"
        await model.sendQuestion()
        model.inputText = "And the cue?"
        await model.sendQuestion()
        try #require(model.phase.isRetryable, "the follow-up closed without done, so it can be resent")
        await model.retry()

        #expect(repository.chapters == [3, 3, 3])
        #expect(repository.questions == ["What is a habit loop?", "And the cue?", "And the cue?"])
        #expect(model.messages.count == 2)
    }

    @Test("a model built without a chapter passes none")
    func recordingRepositoryWithoutChapter() async throws {
        let repository = ChapterRecordingRepository(endings: [.answer])
        let model = AskTheBookModel(bookId: "b-no-chapter", repository: repository, consent: TestConsent.granted(for: repository))

        model.inputText = "First?"
        await model.sendQuestion()
        model.inputText = "Second?"
        await model.sendQuestion()

        #expect(repository.chapters == [nil, nil])
    }

    // MARK: LiveAIRepository over a capturing client

    private static func liveModel(bookId: String, chapterNumber: Int?) -> AskTheBookModel {
        let repository = LiveAIRepository(
            client: AskStub.client(), accountID: "acct-a", consentNamespace: "account-v1-a", historyContainer: nil
        )
        return AskTheBookModel(
            bookId: bookId,
            repository: repository,
            chapterNumber: chapterNumber,
            consent: TestConsent.granted("account-v1-a")
        )
    }

    private static func bodies(_ path: String) throws -> [[String: Any]] {
        try AskStubURLProtocol.bodies(path: path).map { data in
            try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    @Test("LiveAIRepository sends chapterNumber 3 on the first question and on a follow-up")
    func liveRepositorySendsTheChapter() async throws {
        let (bookId, path) = AskStub.freshBook()
        AskStubURLProtocol.stub(path: path, .init(
            status: 200, headers: DeployedAsk.sseHeaders, chunks: AskStub.chunks(DeployedAsk.answerBody(["A1."]))
        ))
        let model = Self.liveModel(bookId: bookId, chapterNumber: 3)

        model.inputText = "First question"
        await model.sendQuestion()
        model.inputText = "Second question"
        await model.sendQuestion()

        let bodies = try Self.bodies(path)
        try #require(bodies.count == 2)
        #expect(Set(bodies[0].keys) == ["question", "chapterNumber"])
        #expect(Set(bodies[1].keys) == ["question", "history", "chapterNumber"])
        for body in bodies {
            let number = try #require(body["chapterNumber"] as? NSNumber)
            #expect(number.intValue == 3)
            #expect(!CFNumberIsFloatType(number))
        }
    }

    @Test("LiveAIRepository sends no chapterNumber key for a model built without one")
    func liveRepositoryWithoutChapter() async throws {
        let (bookId, path) = AskStub.freshBook()
        AskStubURLProtocol.stub(path: path, .init(
            status: 200, headers: DeployedAsk.sseHeaders, chunks: AskStub.chunks(DeployedAsk.answerBody(["A1."]))
        ))
        let model = Self.liveModel(bookId: bookId, chapterNumber: nil)

        model.inputText = "First question"
        await model.sendQuestion()
        model.inputText = "Second question"
        await model.sendQuestion()

        let bodies = try Self.bodies(path)
        try #require(bodies.count == 2)
        for body in bodies {
            #expect(body["chapterNumber"] == nil)
        }
    }
}

// MARK: - Test double

/// Records the chapter number and question of every `askBook` call, synchronously
/// at the call, and plays one scripted ending per call (the last one repeats).
private final class ChapterRecordingRepository: AIRepository, @unchecked Sendable {
    enum Ending: Sendable {
        case answer
        case closeWithoutDone
    }

    private struct State {
        var endings: [Ending]
        var chapters: [Int?] = []
        var questions: [String] = []
    }

    nonisolated let accountID = "chapter-recording-account"
    nonisolated let consentNamespace = "account-v1-chapter-recording"
    nonisolated let historyContainer: ModelContainer? = nil

    private let state: OSAllocatedUnfairLock<State>

    init(endings: [Ending]) {
        self.state = OSAllocatedUnfairLock(initialState: State(endings: endings))
    }

    var chapters: [Int?] { state.withLock { $0.chapters } }
    var questions: [String] { state.withLock { $0.questions } }

    func askBook( // swiftlint:disable:this function_parameter_count
        bookId: String,
        question: String,
        selectionContext: String?,
        tone: String?,
        chapterNumber: Int?,
        history: [AskConversationTurn]?
    ) -> AsyncThrowingStream<AskStreamUpdate, any Error> {
        let ending = state.withLock { state -> Ending in
            state.chapters.append(chapterNumber)
            state.questions.append(question)
            return state.endings.count > 1 ? state.endings.removeFirst() : state.endings[0]
        }
        return AsyncThrowingStream { continuation in
            continuation.yield(.token("An answer."))
            if ending == .answer { continuation.yield(.done) }
            continuation.finish()
        }
    }

    func depthRecommendation(bookId: String) async throws -> DepthRecommendation {
        FakeAIRepository.sampleDepthRecommendation
    }
}
