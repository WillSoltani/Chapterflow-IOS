import SwiftUI
import SwiftData
import DesignSystem
import Persistence

/// Every Ask thread the signed-in account has kept, newest first (CL-124,
/// Invariant 31). Opened in one tap from ``AskTheBookSheet``'s **History** button.
///
/// It reads the account's own store, which it is handed explicitly
/// (`container`): nothing in the app installs a SwiftUI `.modelContainer`, so an
/// `@Environment(\.modelContext)` here would read a throwaway context and list
/// nothing. Only completed answers are ever in that store; a failed or partial
/// answer is never persisted (``AskTheBookModel``).
///
/// Each row shows the book, how many questions it holds and when it was last
/// updated; opening a row shows that thread's exchanges, read-only, with Copy and
/// Share. Citation chips open a chapter only for the book the sheet was opened
/// from (`chapterJump`); for any other book they are listed as plain text.
public struct AskHistoryBrowser: View {
    private let userId: String
    private let container: ModelContainer
    private let chapterJump: (String) -> ((Int) -> Void)?

    @State private var threads: [CachedAskThread] = []
    @State private var searchText = ""

    /// - Parameters:
    ///   - userId: The signed-in account (``AskTheBookModel/accountID``).
    ///   - container: That account's store (``AskTheBookModel/historyContainer``).
    ///   - chapterJump: For a thread's book id, the action that opens one of its
    ///     chapters, or `nil` when none can be opened from here.
    public init(
        userId: String,
        container: ModelContainer,
        chapterJump: @escaping (String) -> ((Int) -> Void)? = { _ in nil }
    ) {
        self.userId = userId
        self.container = container
        self.chapterJump = chapterJump
    }

    /// The threads the browser lists: every persisted thread of `userId` in
    /// `container`, most recently updated first. `internal` so a test can pin it.
    @MainActor
    static func threads(userId: String, container: ModelContainer) -> [CachedAskThread] {
        AskThreadStore.allThreads(userId: userId, context: ModelContext(container))
    }

    private var filteredThreads: [CachedAskThread] {
        guard !searchText.isEmpty else { return threads }
        return threads.filter {
            ($0.bookTitle ?? $0.bookId).localizedCaseInsensitiveContains(searchText)
        }
    }

    public var body: some View {
        Group {
            if threads.isEmpty {
                emptyState
            } else {
                threadList
            }
        }
        .navigationTitle("Ask History")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .searchable(text: $searchText, prompt: "Search books")
        .onAppear { reload() }
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: .cfSpacing16) {
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 40))
                .foregroundStyle(Color.cfSecondaryLabel)
                .accessibilityHidden(true)
            Text("No past questions")
                .font(.cfHeadline)
                .foregroundStyle(Color.cfLabel)
            Text("Your Q&A history will appear here\nafter you ask a question about a book.")
                .font(.cfCallout)
                .foregroundStyle(Color.cfSecondaryLabel)
                .multilineTextAlignment(.center)
        }
        .padding(.cfSpacing32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("ask-history-empty")
    }

    // MARK: - Thread list

    private var threadList: some View {
        List(filteredThreads, id: \.threadId) { thread in
            NavigationLink {
                AskThreadDetailView(
                    title: thread.bookTitle ?? thread.bookId,
                    bookTitle: thread.bookTitle,
                    messages: AskThreadStore.loadMessages(
                        bookId: thread.bookId,
                        userId: userId,
                        context: ModelContext(container)
                    ),
                    onJumpToChapter: chapterJump(thread.bookId)
                )
            } label: {
                threadRow(thread)
            }
            .accessibilityIdentifier("ask-history-thread")
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
    }

    private func threadRow(_ thread: CachedAskThread) -> some View {
        VStack(alignment: .leading, spacing: .cfSpacing4) {
            Text(thread.bookTitle ?? thread.bookId)
                .font(.cfBody)
                .foregroundStyle(Color.cfLabel)
                .lineLimit(1)

            HStack(spacing: .cfSpacing8) {
                Label("\(thread.messageCount) Q&As", systemImage: "bubble.left")
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfSecondaryLabel)

                Text("·")
                    .foregroundStyle(Color.cfTertiaryLabel)
                    .accessibilityHidden(true)

                Text(thread.lastUpdatedAt, style: .relative)
                    .font(.cfCaption)
                    .foregroundStyle(Color.cfTertiaryLabel)
                    .fixedSize()
            }
        }
        .padding(.vertical, .cfSpacing4)
    }

    // MARK: - Helpers

    private func reload() {
        threads = Self.threads(userId: userId, container: container)
    }
}

// MARK: - Thread detail view

/// One past thread's completed exchanges, oldest first, read-only. Copy and Share
/// work as on the Ask sheet; there is no Save to Notebook (Invariant 32).
struct AskThreadDetailView: View {
    let title: String
    let bookTitle: String?
    let messages: [StoredAskMessage]
    let onJumpToChapter: ((Int) -> Void)?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: .cfSpacing16) {
                ForEach(messages) { stored in
                    let message = stored.asAskMessage()
                    AskMessageView(
                        message: message,
                        isPinned: stored.isPinned,
                        onJumpToChapter: onJumpToChapter,
                        onSaveToNotebook: nil,
                        shareText: AskTheBookModel.shareText(for: message, bookTitle: bookTitle)
                    )
                }
            }
            .padding(.vertical, .cfSpacing16)
        }
        .background(Color.cfGroupedBackground)
        .navigationTitle(Text(verbatim: title))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}
