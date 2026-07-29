#if DEBUG
import SwiftUI
import Models
import CoreKit
import Persistence

// Preview fixtures and state previews for ``GlobalSearchView``. Kept beside the
// screen but in their own file so the view stays within the file-length budget.

enum SearchPreviewData {

    static let searchIndex = SearchIndexResponse(books: [
        SearchIndexBook(
            bookId: "b-atomic-habits",
            title: "Atomic Habits",
            author: "James Clear",
            categories: ["Productivity", "Psychology"],
            tags: ["habits", "behavior-change"],
            cover: Cover(emoji: "⚛️", color: "#2D6A4F"),
            chapters: [
                SearchIndexChapter(chapterId: "ch-ah-1", number: 1,
                                   title: "The Surprising Power of Atomic Habits"),
                SearchIndexChapter(chapterId: "ch-ah-2", number: 2,
                                   title: "How Your Habits Shape Your Identity"),
                SearchIndexChapter(chapterId: "ch-ah-3", number: 3,
                                   title: "How to Build Better Habits in 4 Simple Steps"),
            ]
        ),
        SearchIndexBook(
            bookId: "b-deep-work",
            title: "Deep Work",
            author: "Cal Newport",
            categories: ["Productivity", "Focus"],
            tags: ["focus", "deep-work"],
            cover: Cover(emoji: "🎯", color: "#1B4332"),
            chapters: [
                SearchIndexChapter(chapterId: "ch-dw-1", number: 1,
                                   title: "Deep Work Is Valuable"),
                SearchIndexChapter(chapterId: "ch-dw-2", number: 2,
                                   title: "Deep Work Is Rare"),
            ]
        ),
        SearchIndexBook(
            bookId: "b-thinking",
            title: "Thinking, Fast and Slow",
            author: "Daniel Kahneman",
            categories: ["Psychology", "Cognitive Science"],
            tags: ["cognitive-bias", "decision-making"],
            cover: Cover(emoji: "🧠", color: "#1A237E"),
            chapters: [
                SearchIndexChapter(chapterId: "ch-tfs-1", number: 1,
                                   title: "The Characters of the Story"),
                SearchIndexChapter(chapterId: "ch-tfs-2", number: 2,
                                   title: "Attention and Effort"),
            ]
        ),
    ])

    static var loadedRepo: FakeLibraryRepository {
        FakeLibraryRepository(catalog: [], searchIndex: searchIndex)
    }

    static var errorRepo: FakeLibraryRepository {
        FakeLibraryRepository(error: .offline)
    }

    static func previewStore() -> KeyValueStore {
        KeyValueStore(defaults: UserDefaults(suiteName: "preview.search") ?? .standard)
    }

    /// A model driven to a designed state without any live dependency.
    @MainActor
    static func model(
        repository: any LibraryRepository,
        query: String = ""
    ) -> SearchModel {
        let model = SearchModel(
            repository: repository,
            kvStore: previewStore(),
            debounceInterval: .zero
        )
        if !query.isEmpty { model.rawQuery = query }
        return model
    }
}

#Preview("Search — loaded, no query") {
    NavigationStack {
        GlobalSearchView(
            repository: SearchPreviewData.loadedRepo,
            kvStore: SearchPreviewData.previewStore(),
            onOpenBook: { _ in },
            onOpenChapter: { _, _ in }
        )
    }
}

#Preview("Search — dark mode") {
    NavigationStack {
        GlobalSearchView(
            repository: SearchPreviewData.loadedRepo,
            kvStore: SearchPreviewData.previewStore(),
            onOpenBook: { _ in },
            onOpenChapter: { _, _ in }
        )
    }
    .preferredColorScheme(.dark)
}

#Preview("Search — XXL text") {
    NavigationStack {
        GlobalSearchView(
            repository: SearchPreviewData.loadedRepo,
            kvStore: SearchPreviewData.previewStore(),
            onOpenBook: { _ in },
            onOpenChapter: { _, _ in }
        )
    }
    .dynamicTypeSize(.accessibility3)
}

#Preview("Search — loading skeleton") {
    NavigationStack {
        GlobalSearchView(model: SearchPreviewData.model(repository: SearchPreviewData.loadedRepo))
    }
}

#Preview("Search — error and retry") {
    NavigationStack {
        GlobalSearchView(
            repository: SearchPreviewData.errorRepo,
            kvStore: SearchPreviewData.previewStore(),
            onOpenBook: { _ in },
            onOpenChapter: { _, _ in }
        )
    }
}
#endif
