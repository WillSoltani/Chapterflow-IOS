#if DEBUG
import Foundation
import Models

// MARK: - OwnProfile preview fixtures

extension OwnProfile {
    public static let preview = OwnProfile(
        userId: "user-alice",
        displayName: "Alice Reader",
        avatarUrl: nil,
        avatarEmoji: nil,
        equippedFrame: CosmeticItem(
            itemId: "frame-gold-wave",
            name: "Gold Wave",
            itemType: .avatarFrame,
            rarity: "rare"
        ),
        equippedTheme: CosmeticItem(
            itemId: "theme-midnight",
            name: "Midnight",
            itemType: .profileTheme,
            rarity: "uncommon"
        ),
        joinedAt: "2024-01-01T00:00:00Z"
    )

    public static let previewNoCosmetics = OwnProfile(
        userId: "user-bob",
        displayName: "Bob",
        avatarUrl: nil,
        avatarEmoji: "📚",
        joinedAt: "2024-06-01T00:00:00Z"
    )

    public static let previewLuminary = OwnProfile(
        userId: "user-carol",
        displayName: "Carol Luminary",
        avatarUrl: nil,
        avatarEmoji: "✨",
        equippedFrame: CosmeticItem(
            itemId: "frame-stellar",
            name: "Stellar",
            itemType: .avatarFrame,
            rarity: "legendary"
        ),
        joinedAt: "2023-01-01T00:00:00Z"
    )
}

// MARK: - ProfileStats preview fixtures

extension ProfileStats {
    /// Every lane answered (the figures ``OwnProfile/preview`` used to carry).
    public static let preview = ProfileStats(
        currentStreak: 14,
        booksFinished: 7,
        flowPoints: 4_200,
        tier: .analyst,
        badgeCount: 8
    )
}

// MARK: - PublicProfile preview fixtures

extension PublicProfile {
    public static func preview(userId: String = "user-partner") -> PublicProfile {
        PublicProfile(
            userId: userId,
            displayName: "Reading Partner",
            avatarUrl: nil,
            avatarEmoji: "🎯",
            tier: .synthesizer,
            currentStreak: 9,
            booksFinished: 12,
            equippedFrame: CosmeticItem(
                itemId: "frame-silver",
                name: "Silver",
                itemType: .avatarFrame,
                rarity: "uncommon"
            ),
            equippedTheme: nil,
            badgeCount: 5,
            joinedAt: "2024-03-01T00:00:00Z"
        )
    }
}

// MARK: - BadgeItem preview fixtures

extension BadgeItem {
    public static let previewList: [BadgeItem] = [
        BadgeItem(
            badgeId: "badge-first-book",
            name: "First Chapter",
            description: "Completed your first chapter",
            category: "reading",
            isEarned: true,
            earnedAt: "2024-01-10T10:00:00Z",
            icon: "book.fill"
        ),
        BadgeItem(
            badgeId: "badge-streak-7",
            name: "Week Streak",
            description: "7-day reading streak",
            category: "streak",
            isEarned: true,
            earnedAt: "2024-01-17T09:00:00Z",
            icon: "flame.fill"
        ),
        BadgeItem(
            badgeId: "badge-quiz-ace",
            name: "Quiz Ace",
            description: "100% on a chapter quiz",
            category: "quiz",
            isEarned: true,
            earnedAt: "2024-01-12T14:00:00Z",
            icon: "star.fill"
        ),
        BadgeItem(
            badgeId: "badge-bookworm",
            name: "Bookworm",
            description: "Finished 5 books",
            category: "reading",
            isEarned: true,
            earnedAt: "2024-02-01T11:00:00Z",
            icon: "books.vertical.fill"
        ),
    ]
}

// MARK: - ReadingPair preview fixtures

extension ReadingPair {
    public static let previewActive = ReadingPair(
        partnerId: "user-bob",
        partnerDisplayName: "Bob Smith",
        partnerAvatarUrl: nil,
        partnerAvatarEmoji: "📚",
        partnerCurrentStreak: 7,
        partnerBooksInProgress: 2,
        partnerLastActiveDate: "2026-09-25",
        status: .active,
        pairedAt: "2024-03-01T00:00:00Z"
    )

    public static let previewPending = ReadingPair(
        partnerId: "user-carol-pending",
        partnerDisplayName: "Carol",
        partnerAvatarUrl: nil,
        partnerAvatarEmoji: "✨",
        partnerCurrentStreak: nil,
        status: .pending,
        pairedAt: nil
    )

    public static let previewExpired = ReadingPair(
        partnerId: "user-dave-expired",
        partnerDisplayName: "Dave",
        partnerAvatarUrl: nil,
        partnerAvatarEmoji: "📖",
        partnerCurrentStreak: nil,
        status: .expired,
        pairedAt: nil
    )

    public static func preview(partnerId: String, displayName: String? = nil) -> ReadingPair {
        ReadingPair(
            partnerId: partnerId,
            partnerDisplayName: displayName ?? "Partner \(partnerId.prefix(4).uppercased())",
            partnerAvatarUrl: nil,
            partnerAvatarEmoji: "🤝",
            partnerCurrentStreak: 5,
            partnerBooksInProgress: 1,
            partnerLastActiveDate: "2026-09-24",
            status: .active,
            pairedAt: "2024-04-01T00:00:00Z"
        )
    }
}

// MARK: - FakeSocialRepository preview helpers

extension FakeSocialRepository {
    /// Loaded repository seeded with preview data.
    public static var loaded: FakeSocialRepository {
        FakeSocialRepository(
            profile: .preview,
            badges: BadgeItem.previewList,
            publicProfiles: ["user-partner": .preview()]
        )
    }

    /// Repository in error state (every call throws `.offline`).
    public static var errored: FakeSocialRepository {
        FakeSocialRepository(error: .offline)
    }

    /// Repository where `userId` is already blocked (for safety-UI previews).
    public static func withBlocked(userId: String) -> FakeSocialRepository {
        FakeSocialRepository(
            profile: .preview,
            badges: BadgeItem.previewList,
            publicProfiles: ["user-partner": .preview()],
            blockedUserIds: [userId]
        )
    }

    /// Repository seeded with multiple reading pairs for pairs-screen previews.
    public static var withPairs: FakeSocialRepository {
        FakeSocialRepository(
            profile: .preview,
            badges: BadgeItem.previewList,
            publicProfiles: ["user-partner": .preview()],
            pairs: [.previewActive, .previewPending, .previewExpired]
        )
    }

    /// Repository seeded with the W1-BE-NOTEBOOK history of one chapter, one
    /// reflection per example (`exampleId`), for the reflections part previews.
    public static var reflectionsPreview: FakeSocialRepository {
        let reflections = [
            ChapterReflection(
                reflectionId: "atomic-habits:3:ex-cue-1",
                bookId: "atomic-habits",
                chapterN: 3,
                text: "The habit loop diagram clicked for me. I've been running on autopilot and never realised how many cues are controlling my day.",
                createdAt: Date(timeIntervalSinceNow: -86400 * 3),
                feedbackText: "You've noticed something fundamental: awareness is the first step to change.",
                exampleId: "ex-cue-1",
                updatedAt: Date(timeIntervalSinceNow: -86400 * 2)
            ),
            ChapterReflection(
                reflectionId: "atomic-habits:3:ex-cue-2",
                bookId: "atomic-habits",
                chapterN: 3,
                text: "I want to try habit stacking: link my new reading habit to my morning coffee.",
                createdAt: Date(timeIntervalSinceNow: -86400),
                feedbackText: nil,
                exampleId: "ex-cue-2",
                updatedAt: nil
            ),
        ]
        return FakeSocialRepository(
            profile: .preview,
            badges: BadgeItem.previewList,
            serverReflections: ["atomic-habits": ["3": reflections]]
        )
    }
}

// MARK: - Chapter example preview fixtures

extension ResolvedExample {
    /// Three examples of one chapter: two with an `exampleId` (a composer is
    /// offered) and one without (none is).
    public static let reflectionPreviews: [ResolvedExample] = [
        ResolvedExample(
            exampleId: "ex-cue-1",
            title: "Notice the cue",
            scenario: "You reach for your phone the moment you sit down at your desk.",
            whatToDo: ["Name the cue out loud."],
            whyItMatters: "A cue you can name is a cue you can change.",
            contexts: ["work"],
            category: nil
        ),
        ResolvedExample(
            exampleId: "ex-cue-2",
            title: "Stack the habit",
            scenario: "You want to read every day but never find the moment.",
            whatToDo: ["Read one page right after your morning coffee."],
            whyItMatters: "An existing habit is a reliable trigger.",
            contexts: ["home"],
            category: nil
        ),
        ResolvedExample(
            exampleId: nil,
            title: "An example without an id",
            scenario: "Shown in the chapter, but no reflection can be saved for it.",
            whatToDo: [],
            whyItMatters: "",
            contexts: [],
            category: nil
        ),
    ]
}

// MARK: - ChapterReflection preview fixtures

extension ChapterReflection {
    public static func preview(
        id: String = "r-preview",
        bookId: String = "atomic-habits",
        chapterN: Int = 3,
        text: String = "A short preview reflection for tests and snapshots.",
        feedbackText: String? = nil,
        exampleId: String? = "ex-cue-2"
    ) -> ChapterReflection {
        ChapterReflection(
            reflectionId: id,
            bookId: bookId,
            chapterN: chapterN,
            text: text,
            createdAt: Date(timeIntervalSinceNow: -3600),
            feedbackText: feedbackText,
            exampleId: exampleId
        )
    }
}
#endif
