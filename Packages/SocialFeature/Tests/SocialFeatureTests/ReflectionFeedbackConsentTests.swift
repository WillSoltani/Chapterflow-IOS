import Foundation
import Testing
import CoreKit
import Networking
@testable import SocialFeature

/// The source of a SocialFeature file, for structural pins.
private func socialSource(_ relativePath: String, file: StaticString = #filePath) throws -> String {
    let url = URL(fileURLWithPath: "\(file)")
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/SocialFeature").appendingPathComponent(relativePath)
    return try String(contentsOf: url, encoding: .utf8)
}

/// A scripted complete answer, so a request that is sent would succeed.
private let completeAnswer = FakeReflectionFeedbackRepository.Answer([.complete(FeedbackFixture.fullText)])

@MainActor
private func feedbackModel(
    repositoryNamespace: String,
    consent: AIProcessingConsent
) -> (model: ReflectionFeedbackModel, fake: FakeReflectionFeedbackRepository) {
    let fake = FakeReflectionFeedbackRepository(consentNamespace: repositoryNamespace, answers: [completeAnswer])
    let model = ReflectionFeedbackModel(
        repository: fake,
        bookId: FeedbackFixture.bookId,
        chapterN: FeedbackFixture.chapterN,
        consent: consent
    )
    return (model, fake)
}

// MARK: - OD-09 consent gates the feedback control (V2-14, invariant 1)

@MainActor
@Suite("V2-14 reflection AI feedback consent gate")
struct ReflectionFeedbackConsentTests {

    // A: without consent no control is drawn and nothing is sent.
    @Test("without consent the control is absent and no request is sent")
    func absentWithoutConsentAndNothingSent() async {
        let (model, fake) = feedbackModel(repositoryNamespace: "ns-a", consent: FeedbackFixture.consent(granting: nil))
        let row = FeedbackFixture.savedRow()
        #expect(ReflectionFeedbackModel.eligibleTarget(row) != nil, "the row itself is eligible")
        #expect(!model.isConsented)
        #expect(model.target(for: row) == nil, "a control would be drawn without consent")
        #expect(!model.canRequest(FeedbackFixture.target))
        #expect(model.request(FeedbackFixture.target) == nil)
        #expect(fake.requests.isEmpty, "a feedback request was sent without consent")
        #expect(model.phase(for: FeedbackFixture.target) == .idle)
    }

    @Test("with consent the control is present and one request carries the example and trimmed text")
    func presentWithConsent() async throws {
        let (model, fake) = feedbackModel(repositoryNamespace: "ns-a", consent: FeedbackFixture.consent(granting: "ns-a"))
        let row = FeedbackFixture.savedRow(text: "  \(FeedbackFixture.reflection)  ")
        let target = try #require(model.target(for: row), "no control with consent")
        #expect(target == FeedbackFixture.target)
        await model.request(target)?.value
        #expect(fake.requests == [FakeReflectionFeedbackRepository.Request(
            bookId: FeedbackFixture.bookId,
            chapterN: FeedbackFixture.chapterN,
            exampleId: FeedbackFixture.exampleId,
            reflectionText: FeedbackFixture.reflection
        )])
        #expect(model.phase(for: target) == .complete(text: FeedbackFixture.fullText))
    }

    @Test("another account's consent does not draw the control")
    func anotherAccountsConsentDoesNotCount() {
        let (model, fake) = feedbackModel(repositoryNamespace: "ns-a", consent: FeedbackFixture.consent(granting: "ns-b"))
        #expect(model.target(for: FeedbackFixture.savedRow()) == nil)
        #expect(model.request(FeedbackFixture.target) == nil)
        #expect(fake.requests.isEmpty)
    }

    @Test("an empty account namespace is never consented")
    func emptyNamespaceIsNeverConsented() {
        let consent = FeedbackFixture.consent(granting: "")
        let (model, fake) = feedbackModel(repositoryNamespace: "", consent: consent)
        #expect(model.target(for: FeedbackFixture.savedRow()) == nil)
        #expect(model.request(FeedbackFixture.target) == nil)
        #expect(fake.requests.isEmpty)
    }

    @Test("consent withdrawn after the control was drawn sends nothing")
    func withdrawnConsentSendsNothing() throws {
        let consent = FeedbackFixture.consent(granting: "ns-a")
        let (model, fake) = feedbackModel(repositoryNamespace: "ns-a", consent: consent)
        let target = try #require(model.target(for: FeedbackFixture.savedRow()))
        consent.withdraw(forAccount: "ns-a")
        #expect(model.request(target) == nil)
        #expect(fake.requests.isEmpty)
        #expect(model.target(for: FeedbackFixture.savedRow()) == nil)
    }

    // The production default: the session repository vends the live client,
    // keyed for consent by the account's storage namespace.
    @Test("the live social repository vends the feedback client under its storage namespace; consent still gates it")
    func liveRepositoryVendsTheFeedbackClient() throws {
        let namespace = freshStorageNamespace()
        let (repository, host) = try SocialHTTPStub.liveRepository([:], storageNamespace: namespace)
        #expect(repository.reflectionFeedback is LiveReflectionFeedbackRepository)
        #expect(repository.reflectionFeedback?.consentNamespace == namespace)

        let denied = try #require(ReflectionsView.feedbackModel(
            repository: repository, feedbackRepository: nil,
            bookId: FeedbackFixture.bookId, chapterN: FeedbackFixture.chapterN,
            consent: FeedbackFixture.consent(granting: nil)
        ))
        #expect(denied.target(for: FeedbackFixture.savedRow()) == nil)
        #expect(denied.request(FeedbackFixture.target) == nil)
        #expect(SocialHTTPStub.requestedPaths(host: host).isEmpty, "a request reached the network without consent")

        let granted = try #require(ReflectionsView.feedbackModel(
            repository: repository, feedbackRepository: nil,
            bookId: FeedbackFixture.bookId, chapterN: FeedbackFixture.chapterN,
            consent: FeedbackFixture.consent(granting: namespace)
        ))
        #expect(granted.target(for: FeedbackFixture.savedRow()) == FeedbackFixture.target)
    }

    @Test("a repository that vends no feedback client draws no control")
    func noClientNoControl() {
        #expect(FakeSocialRepository().reflectionFeedback == nil)
        #expect(ReflectionsView.feedbackModel(
            repository: FakeSocialRepository(), feedbackRepository: nil,
            bookId: FeedbackFixture.bookId, chapterN: FeedbackFixture.chapterN
        ) == nil)
    }

    // The view draws the feedback section only for a target the gate named,
    // outside the row's combined accessibility element.
    @Test("ReflectionsView builds the feedback section only behind the consent-gated target")
    func viewDrawsTheSectionOnlyBehindTheGate() throws {
        let source = try socialSource("Views/Reflections/ReflectionsView.swift")
        let lines = source.components(separatedBy: "\n")
        let builds = lines.indices.filter { lines[$0].contains("ReflectionFeedbackSection(model:") }
        #expect(builds.count == 1)
        for index in builds {
            #expect(lines[index - 1].contains("if let feedback, let target = feedback.target(for: row)"))
            #expect(lines[index - 2].contains("//") || lines[index - 2].contains("ReflectionRowView(row: row)"))
        }
        let section = try #require(source.range(of: "struct ReflectionFeedbackSection"))
        let sectionSource = source[section.lowerBound...]
        #expect(sectionSource.components(separatedBy: ".buttonStyle(.borderless)").count - 1 == 2,
                "both feedback buttons are borderless")
    }
}
