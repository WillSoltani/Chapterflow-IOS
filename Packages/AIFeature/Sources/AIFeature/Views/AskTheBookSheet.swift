import SwiftUI
import CoreKit
import DesignSystem
import Persistence

/// A chat-style sheet for asking questions about a specific book.
///
/// Present this sheet from ``BookDetailView`` or the reader screen.
/// The conversation thread is loaded from the SwiftData store on init so
/// past Q&As are immediately visible offline. An answer streams in as the
/// server writes it and is persisted only once the server finishes it.
///
/// Before the account's first question the sheet shows the AI-processing
/// disclosure; nothing is sent until the reader agrees. Long-press an answer
/// card to copy it or share it with attribution. Follow-up questions include
/// recent completed exchanges so the server can answer coherently.
/// **History** (top leading) lists every thread the account has kept.
public struct AskTheBookSheet: View {

    @State private var model: AskTheBookModel
    @Environment(\.dismiss) private var dismiss

    public init(model: AskTheBookModel) {
        _model = State(initialValue: model)
    }

    public var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                scrollArea
                inputArea
            }
            .navigationTitle("Ask the Book")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { toolbarContent }
            .background(Color.cfGroupedBackground)
        }
        .sheet(isPresented: disclosureBinding) {
            AIProcessingDisclosureView(
                onAgree: { model.agreeTapped() },
                onNotNow: { model.declineAIProcessing() }
            )
        }
        // Leaving the sheet cancels the question in flight: nothing is persisted.
        .onDisappear { model.cancelInFlight() }
    }

    /// Swiping the disclosure away is **Not now**.
    private var disclosureBinding: Binding<Bool> {
        Binding(
            get: { model.isDisclosurePresented },
            set: { presented in
                if !presented { model.declineAIProcessing() }
            }
        )
    }

    /// The production message row: Copy and Share, and **Save to Notebook** only
    /// when the model holds the account's store (CL-055, W3-NOTEBOOK Invariant 22);
    /// a save that did not commit is shown on its answer. `internal` so a test can
    /// pin it.
    static func messageView(for message: AskMessage, model: AskTheBookModel) -> AskMessageView {
        AskMessageView(
            message: message,
            isPinned: model.pinnedMessageIds.contains(message.id.uuidString),
            onJumpToChapter: { model.jumpToChapter($0) },
            onSaveToNotebook: model.canSaveToNotebook ? { model.saveToNotebook($0) } : nil,
            shareText: model.shareText(for: message),
            saveFailed: model.notebookSaveFailedMessageId == message.id.uuidString
        )
    }

    // MARK: - Scroll area

    private var scrollArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: .cfSpacing16) {
                    if let context = model.selectionContext {
                        selectionContextBanner(context)
                            .padding(.top, .cfSpacing16)
                    }

                    ForEach(model.messages) { message in
                        Self.messageView(for: message, model: model)
                            .id(message.id)
                    }

                    phaseView
                        .id("phaseAnchor")

                    Color.clear.frame(height: 80)
                }
                .padding(.top, .cfSpacing8)
            }
            .onChange(of: model.messages.count) { _, _ in
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo("phaseAnchor", anchor: .bottom)
                }
            }
            .onChange(of: model.phase) { _, _ in
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo("phaseAnchor", anchor: .bottom)
                }
            }
        }
    }

    // MARK: - Phase overlays

    @ViewBuilder
    private var phaseView: some View {
        switch model.phase {
        case .idle:
            if model.messages.isEmpty {
                emptyPromptView
            }
        case .asking:
            streamingView
        case .rateLimited:
            failureView(
                symbol: "hourglass",
                title: Text("You're going a little fast"),
                detail: Text("Wait a moment, then try again."),
                retryable: true
            )
        case .dailyLimit(let message, _):
            dailyLimitView(message: message)
        case .error(let message):
            failureView(
                symbol: "exclamationmark.triangle",
                title: Text(verbatim: message),
                detail: nil,
                retryable: true
            )
        case .refused(let message):
            failureView(
                symbol: "exclamationmark.circle",
                title: Text(verbatim: message),
                detail: nil,
                retryable: false
            )
        case .offline:
            failureView(
                symbol: "wifi.slash",
                title: Text("You're offline"),
                detail: Text("Asking the book needs a connection. Check your network and try again."),
                retryable: true
            )
        case .notAccessible(let route):
            notAccessibleView(route: route)
        }
    }

    // MARK: - Empty state prompt

    private var emptyPromptView: some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "sparkles")
                .font(.system(size: 40))
                .foregroundStyle(Color.cfAccent)

            VStack(spacing: .cfSpacing4) {
                Text("Ask anything about this book")
                    .font(.cfHeadline)
                    .foregroundStyle(Color.cfLabel)
                Text("Answers are AI-generated from the book and can be wrong.")
                    .font(.cfCallout)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Streaming answer

    /// The question in flight and the answer so far. The partial text is marked
    /// as still being written; it never looks like a finished answer.
    private var streamingView: some View {
        VStack(alignment: .leading, spacing: .cfSpacing12) {
            if let question = model.askingQuestion {
                HStack {
                    Spacer(minLength: 48)
                    Text(question)
                        .font(.cfBody)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.trailing)
                        .padding(.horizontal, .cfSpacing12)
                        .padding(.vertical, .cfSpacing8)
                        .background(Color.cfAccent, in: RoundedRectangle(cornerRadius: .cfRadius12, style: .continuous))
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text("Your question: \(question)"))
            }

            VStack(alignment: .leading, spacing: .cfSpacing8) {
                if let partial = model.streamingAnswer, !partial.isEmpty {
                    AskAnswerText(text: partial)
                }
                HStack(spacing: .cfSpacing8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(Color.cfAccent)
                    Text("Writing the answer…")
                        .font(.cfCaption)
                        .foregroundStyle(Color.cfSecondaryLabel)
                }
            }
            .padding(.cfSpacing16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.cfSecondaryBackground, in: RoundedRectangle(cornerRadius: .cfRadius16, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text("Answer in progress"))
            .accessibilityIdentifier("ask-streaming")
        }
        .padding(.horizontal, .cfSpacing16)
    }

    // MARK: - Daily limit

    /// The server's own message, and the next 00:00 UTC as a local time. No retry
    /// and no remaining count: the server sends no count, and nothing clears the
    /// cap before it resets.
    private func dailyLimitView(message: String) -> some View {
        VStack(spacing: .cfSpacing12) {
            Image(systemName: "clock.badge.exclamationmark")
                .font(.system(size: 32))
                .foregroundStyle(Color.cfAccent)

            Text(verbatim: message)
                .font(.cfHeadline)
                .foregroundStyle(Color.cfLabel)
                .multilineTextAlignment(.center)

            if let time = model.dailyLimitResetTime {
                Text("Questions reset at \(time).")
                    .font(.cfCallout)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }

            if !model.messages.isEmpty {
                Text("Your past answers are still readable above.")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.cfSpacing24)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ask-daily-limit")
    }

    // MARK: - Not accessible (V8-01)

    /// 403 `book_not_accessible`: fixed copy, never the server's text, that says what
    /// to do next. The button appears only where the host offered a way forward (Book
    /// Detail): it records the hand-off and closes the sheet, and the host starts or
    /// unlocks the book once the sheet is gone. The reader's host offers none, so the
    /// copy shows with no button. No Try again: the server answers the same until the
    /// book is started or unlocked.
    private func notAccessibleView(route: AskAccessRoute.Kind?) -> some View {
        VStack(spacing: .cfSpacing16) {
            VStack(spacing: .cfSpacing12) {
                Image(systemName: "lock")
                    .font(.cf(.titleXL))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .accessibilityHidden(true)

                Text("Ask isn't available for this book yet")
                    .font(.cf(.headline))
                    .foregroundStyle(Color.cfLabel)
                    .multilineTextAlignment(.center)

                Self.notAccessibleDetail(route: route)
                    .font(.cf(.callout))
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }
            // One element whose label is the title and the detail together.
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("ask-not-accessible")

            if let route {
                Button {
                    model.followAccessRoute()
                    dismiss()
                } label: {
                    Self.notAccessibleAction(route: route)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.cfAccent)
                .controlSize(.regular)
                .accessibilityIdentifier("ask-access-route")
            }
        }
        .padding(.cfSpacing24)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }

    /// What to do next, by the route the host offered when the 403 arrived.
    static func notAccessibleDetail(route: AskAccessRoute.Kind?) -> Text {
        switch route {
        case .start?: return Text("Start this book to ask questions about it.")
        case .unlock?: return Text("Unlock this book to ask questions about it.")
        case nil: return Text("Start this book from your library to ask questions about it.")
        }
    }

    /// The way forward's button title.
    static func notAccessibleAction(route: AskAccessRoute.Kind) -> Text {
        switch route {
        case .start: return Text("Start Reading")
        case .unlock: return Text("Unlock Book")
        }
    }

    // MARK: - Failures

    /// A failed attempt. The question is back in the input bar; it is echoed here
    /// when the user has typed something else since. **Try again** appears only
    /// when a new attempt could succeed, and resends that exact question once.
    private func failureView(symbol: String, title: Text, detail: Text?, retryable: Bool) -> some View {
        VStack(spacing: .cfSpacing12) {
            Image(systemName: symbol)
                .font(.system(size: 28))
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)

            title
                .font(.cfCallout)
                .foregroundStyle(Color.cfLabel)
                .multilineTextAlignment(.center)

            if let detail {
                detail
                    .font(.cfCallout)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }

            if let failed = model.failedQuestion,
               model.inputText.trimmingCharacters(in: .whitespacesAndNewlines) != failed {
                Text("Your question: \(failed)")
                    .font(.cfFootnote)
                    .foregroundStyle(Color.cfSecondaryLabel)
                    .multilineTextAlignment(.center)
            }

            if !model.messages.isEmpty {
                Text("Your past answers are still readable above.")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
                    .multilineTextAlignment(.center)
            }

            if retryable {
                Button("Try Again") { model.retryTapped() }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.cfAccent)
                    .controlSize(.regular)
                    .accessibilityIdentifier("ask-try-again")
            }
        }
        .padding(.cfSpacing24)
        .frame(maxWidth: .infinity)
        // Its own container, so "ask-try-again" is not overwritten by this id.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("ask-failure")
    }

    // MARK: - Selection context banner

    private func selectionContextBanner(_ context: String) -> some View {
        HStack(alignment: .top, spacing: .cfSpacing8) {
            Image(systemName: "quote.opening")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.cfAccent)

            Text(context)
                .font(.cfFootnote)
                .foregroundStyle(Color.cfSecondaryLabel)
                .lineLimit(3)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.cfSpacing12)
        .background(
            RoundedRectangle(cornerRadius: .cfRadius12, style: .continuous)
                .fill(Color.cfAccent.opacity(0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: .cfRadius12, style: .continuous)
                        .strokeBorder(Color.cfAccent.opacity(0.2), lineWidth: 1)
                )
        )
        .padding(.horizontal, .cfSpacing16)
        .accessibilityLabel("Your selection: \(context)")
    }

    // MARK: - Input area

    private var inputArea: some View {
        VStack(spacing: 0) {
            Divider()
            AskInputBar(
                text: $model.inputText,
                isSending: model.phase == .asking,
                canSend: model.canSend,
                length: model.questionLength,
                maxLength: AskTheBookModel.maxQuestionLength
            ) {
                model.submit()
            }
        }
        .background(Color.cfGroupedBackground)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // Ask history, one tap away (CL-124). Offered only when the thread is kept
        // in an account store the history can read; with none it would list nothing.
        if let container = model.historyContainer {
            ToolbarItem(placement: .navigation) {
                NavigationLink {
                    AskHistoryBrowser(
                        userId: model.accountID,
                        container: container,
                        chapterJump: { [model] bookId in
                            guard bookId == model.bookId, model.onJumpToChapter != nil else { return nil }
                            return { model.jumpToChapter($0) }
                        }
                    )
                } label: {
                    Label("History", systemImage: "clock.arrow.circlepath")
                }
                .accessibilityIdentifier("ask-history")
            }
        }
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
                .fontWeight(.semibold)
        }
    }
}

// MARK: - Previews

#if DEBUG
#Preview("Ask — idle (light)") {
    let model = AskTheBookModel(
        bookId: "b-atomic-habits",
        bookTitle: "Atomic Habits",
        repository: FakeAIRepository(delay: 0)
    )
    return AskTheBookSheet(model: model)
}

#Preview("Ask — with context (light)") {
    let model = AskTheBookModel(
        bookId: "b-atomic-habits",
        bookTitle: "Atomic Habits",
        repository: FakeAIRepository(delay: 0),
        selectionContext: "Habits are the compound interest of self-improvement."
    )
    return AskTheBookSheet(model: model)
}

#Preview("Ask — not accessible, Book Detail (Start Reading)") {
    let repository = FakeAIRepository(error: FakeAIRepository.bookNotAccessibleError)
    let consent = AIProcessingConsent(suiteName: "ask-preview-not-accessible")
    consent.grant(forAccount: repository.consentNamespace)
    let model = AskTheBookModel(bookId: "b-atomic-habits", bookTitle: "Atomic Habits", repository: repository, consent: consent)
    model.accessRoute = { AskAccessRoute(kind: .start) {} }
    model.inputText = "What is a habit loop?"
    return AskTheBookSheet(model: model)
        .task { await model.sendQuestion() }
}

#Preview("Ask — not accessible, reader (no button)") {
    let repository = FakeAIRepository(error: FakeAIRepository.bookNotAccessibleError)
    let consent = AIProcessingConsent(suiteName: "ask-preview-not-accessible")
    consent.grant(forAccount: repository.consentNamespace)
    let model = AskTheBookModel(bookId: "b-atomic-habits", repository: repository, consent: consent)
    model.inputText = "What is a habit loop?"
    return AskTheBookSheet(model: model)
        .task { await model.sendQuestion() }
}

#Preview("Ask — XXL text") {
    let model = AskTheBookModel(
        bookId: "b-atomic-habits",
        repository: FakeAIRepository(delay: 0)
    )
    return AskTheBookSheet(model: model)
        .dynamicTypeSize(.accessibility3)
}
#endif
