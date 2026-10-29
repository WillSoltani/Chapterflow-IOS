import Models

// MARK: - BadgeCatalog
//
// GENERATED — do not edit the entries by hand.
// Source:   backend `lib/badges/badge-ui-definitions.ts` (`BADGE_DEFINITIONS`)
//           at `ef6f6a7ee` (~/cf-wt/backend-ref), the catalog the badges route
//           validates every award against (`me/badges/route.ts:15,59-62`).
// sha256:   e5b0ec4ab4a9e5f350311bc83bd286e78cb1b1b1089a306ee9501eae3b3a85a8
// Entries:  56 (id, name, category, tier?, description, howToEarn, icon).
// Method:   a script parses each `BADGE_DEFINITIONS` object literal and prints
//           one `Entry` per definition; `icon` is the lucide name, mapped to an
//           SF Symbol by `systemImage(forLucide:)` below. Regenerate when the
//           backend file's sha256 changes (`BadgeCatalogTests` pins the count).

/// Names earned badges.
///
/// `GET /book/me/badges` sends only `{badgeId, earnedAt, tier?}` per award, so
/// a name has to come from somewhere else: this catalog, or the journey/event
/// definition that awarded the badge. A badge neither names gets a localized
/// class label (``unnamedLabel(for:)``), never its raw `badgeId`
/// (CR1-contract-decode-exhaustive-19, V2-09).
/// The catalog states no progress or target: the server sends none.
public enum BadgeCatalog {

    public struct Entry: Sendable, Equatable {
        public let id: String
        public let name: String
        public let category: String
        public let tier: String?
        public let description: String
        public let howToEarn: String
        public let lucideIcon: String
    }

    /// The catalog entry for `badgeId`, or `nil` for an id it does not know.
    public static func entry(for badgeId: String) -> Entry? { byId[badgeId] }

    /// `badge` named for display: catalog entries win; otherwise a name from
    /// `definitionNames` (journey/event definitions loaded elsewhere) or the name
    /// the body carried (for example a journey or event badge `{badgeId, name}`);
    /// otherwise its localized class label, ``unnamedLabel(for:)``. Never the raw id.
    public static func named(_ badge: BadgeItem, definitionNames: [String: String] = [:]) -> BadgeItem {
        if let entry = byId[badge.badgeId] {
            return BadgeItem(
                badgeId: badge.badgeId,
                name: entry.name,
                description: entry.description,
                category: entry.category,
                isEarned: badge.isEarned,
                earnedAt: badge.earnedAt,
                icon: nil
            )
        }
        let carried = badge.name == badge.badgeId ? nil : badge.name
        let name = definitionNames[badge.badgeId]
            ?? carried.flatMap { $0 == BadgeItem.genericName ? nil : $0 }
            ?? unnamedLabel(for: badge.badgeId)
        return BadgeItem(
            badgeId: badge.badgeId,
            name: name,
            description: badge.description,
            category: badge.category,
            isEarned: badge.isEarned,
            earnedAt: badge.earnedAt,
            icon: badge.icon
        )
    }

    /// The label for a badge nothing names (V2-09). `GET /me/badges` returns
    /// journey and event awards too (`me/badges/route.ts:29-35`), and their ids
    /// carry the backend content prefix (`content/journeys/journeys.json`
    /// `journey-…`, `content/events/events.json` `event-…`), so the class is
    /// known even when the name is not. Never a specific name the app was not
    /// given; any other id gets the generic label.
    static func unnamedLabel(for badgeId: String) -> String {
        if badgeId.hasPrefix("journey-") { return String(localized: "Journey badge") }
        if badgeId.hasPrefix("event-") { return String(localized: "Event badge") }
        return String(localized: "Achievement")
    }

    /// The SF Symbol for a catalog badge, or `nil` when the id is not in it.
    public static func systemImage(for badgeId: String) -> String? {
        byId[badgeId].map { systemImage(forLucide: $0.lucideIcon) }
    }

    /// How to earn a catalog badge, or `nil` when the id is not in it.
    public static func howToEarn(for badgeId: String) -> String? { byId[badgeId]?.howToEarn }

    static func systemImage(forLucide name: String) -> String {
        lucideToSymbol[name] ?? "medal.fill"
    }

    /// Every lucide icon name the catalog uses → the closest SF Symbol.
    private static let lucideToSymbol: [String: String] = [
        "BookCheck":     "book.closed.fill",
        "BookMarked":    "bookmark.fill",
        "BookOpen":      "book.fill",
        "BookOpenCheck": "book.circle.fill",
        "BookText":      "text.book.closed.fill",
        "Brain":         "brain.head.profile",
        "Briefcase":     "briefcase.fill",
        "CalendarCheck": "calendar.badge.checkmark",
        "CalendarRange": "calendar",
        "CircleCheck":   "checkmark.circle.fill",
        "Compass":       "safari.fill",
        "Crosshair":     "scope",
        "Crown":         "crown.fill",
        "Diamond":       "diamond.fill",
        "Feather":       "pencil.tip",
        "Flag":          "flag.fill",
        "Flame":         "flame.fill",
        "FolderOpen":    "folder.fill",
        "Gem":           "seal.fill",
        "Globe":         "globe",
        "GraduationCap": "graduationcap.fill",
        "Headphones":    "headphones",
        "Landmark":      "building.columns.fill",
        "Library":       "books.vertical.fill",
        "Lightbulb":     "lightbulb.fill",
        "ListChecks":    "checklist",
        "Medal":         "medal.fill",
        "Mountain":      "mountain.2.fill",
        "Notebook":      "book.closed",
        "NotebookPen":   "square.and.pencil",
        "NotebookText":  "doc.text.fill",
        "PenLine":       "pencil.line",
        "Puzzle":        "puzzlepiece.fill",
        "Repeat":        "repeat",
        "RotateCcw":     "arrow.counterclockwise",
        "Ruler":         "ruler.fill",
        "Scale":         "scalemass.fill",
        "Search":        "magnifyingglass",
        "Shuffle":       "shuffle",
        "Sparkles":      "sparkles",
        "Star":          "star.fill",
        "Swords":        "bolt.shield.fill",
        "Target":        "target",
        "TrendingUp":    "chart.line.uptrend.xyaxis",
        "Trophy":        "trophy.fill",
        "Undo2":         "arrow.uturn.backward",
        "UserRound":     "person.crop.circle.fill",
        "Wrench":        "wrench.fill",
        "Zap":           "bolt.fill",
    ]

    private static let byId: [String: Entry] = Dictionary(
        entries.map { ($0.id, $0) },
        uniquingKeysWith: { first, _ in first }
    )

    /// Every definition, in the backend file's order.
    static let entries: [Entry] = [
        Entry(id: "first-chapter", name: "First Chapter", category: "Getting Started", tier: nil,
              description: "Complete your first chapter and turn intention into momentum.",
              howToEarn: "Complete one chapter.", lucideIcon: "BookOpen"),
        Entry(id: "first-quiz-pass", name: "First Pass", category: "Getting Started", tier: nil,
              description: "Pass your first chapter quiz.",
              howToEarn: "Pass one chapter quiz.", lucideIcon: "CircleCheck"),
        Entry(id: "first-note", name: "First Note", category: "Getting Started", tier: nil,
              description: "Save your first note while reading.",
              howToEarn: "Save one note in any chapter.", lucideIcon: "NotebookPen"),
        Entry(id: "first-book-started", name: "Book in Motion", category: "Getting Started", tier: nil,
              description: "Start your first book inside the app.",
              howToEarn: "Start one book.", lucideIcon: "BookMarked"),
        Entry(id: "first-goal-hit", name: "Goal Hit", category: "Getting Started", tier: nil,
              description: "Complete your daily reading goal for the first time.",
              howToEarn: "Finish your daily reading goal on one day.", lucideIcon: "Target"),
        Entry(id: "first-examples-viewed", name: "Applied Reading", category: "Getting Started", tier: nil,
              description: "Open examples and use the app beyond summary alone.",
              howToEarn: "View chapter examples in any context.", lucideIcon: "Lightbulb"),
        Entry(id: "first-standard-depth", name: "Deeper Start", category: "Getting Started", tier: nil,
              description: "Complete a chapter in Standard or Deeper mode.",
              howToEarn: "Complete one chapter in Standard or Deeper mode.", lucideIcon: "BookOpenCheck"),
        Entry(id: "streak-3", name: "Rhythm Bronze", category: "Consistency", tier: "Bronze",
              description: "Build a three day streak.",
              howToEarn: "Reach a three day streak.", lucideIcon: "Flame"),
        Entry(id: "streak-7", name: "Rhythm Silver", category: "Consistency", tier: "Silver",
              description: "Hold a seven day streak.",
              howToEarn: "Reach a seven day streak.", lucideIcon: "Flame"),
        Entry(id: "streak-14", name: "Rhythm Gold", category: "Consistency", tier: "Gold",
              description: "Hold a fourteen day streak.",
              howToEarn: "Reach a fourteen day streak.", lucideIcon: "Flame"),
        Entry(id: "streak-30", name: "Rhythm Platinum", category: "Consistency", tier: "Platinum",
              description: "Hold a thirty day streak.",
              howToEarn: "Reach a thirty day streak.", lucideIcon: "Flame"),
        Entry(id: "goal-5", name: "Goal Keeper", category: "Consistency", tier: "Bronze",
              description: "Complete your daily goal five times.",
              howToEarn: "Finish your daily goal on five days.", lucideIcon: "TrendingUp"),
        Entry(id: "goal-10", name: "Goal Keeper Plus", category: "Consistency", tier: "Silver",
              description: "Complete your daily goal ten times.",
              howToEarn: "Finish your daily goal on ten days.", lucideIcon: "TrendingUp"),
        Entry(id: "week-reader", name: "Week by Week", category: "Consistency", tier: nil,
              description: "Read across four separate weeks.",
              howToEarn: "Read in four distinct weeks.", lucideIcon: "CalendarRange"),
        Entry(id: "active-days-ten", name: "Active Reader", category: "Consistency", tier: nil,
              description: "Read on ten different days.",
              howToEarn: "Read on any ten days.", lucideIcon: "CalendarCheck"),
        Entry(id: "weekend-weekday", name: "Balanced Rhythm", category: "Consistency", tier: nil,
              description: "Read consistently on both weekdays and weekends.",
              howToEarn: "Build meaningful activity on weekdays and weekends.", lucideIcon: "Scale"),
        Entry(id: "comeback-reader", name: "Comeback Reader", category: "Consistency", tier: nil,
              description: "Miss a day and return quickly instead of drifting away.",
              howToEarn: "Come back after a missed day and restart momentum.", lucideIcon: "RotateCcw"),
        Entry(id: "standard-five", name: "Standard Form", category: "Reading Depth", tier: nil,
              description: "Complete five chapters in Standard mode.",
              howToEarn: "Complete five chapters in Standard mode.", lucideIcon: "BookText"),
        Entry(id: "deeper-five", name: "Deep Reader", category: "Reading Depth", tier: nil,
              description: "Complete five chapters in Deeper mode.",
              howToEarn: "Complete five chapters in Deeper mode.", lucideIcon: "Brain"),
        Entry(id: "mode-explorer", name: "Mode Explorer", category: "Reading Depth", tier: nil,
              description: "Use all three reading modes.",
              howToEarn: "Use Simple, Standard, and Deeper mode across your reading.", lucideIcon: "Compass"),
        Entry(id: "focus-finish", name: "Focused Finish", category: "Reading Depth", tier: nil,
              description: "Complete a chapter with focus mode turned on.",
              howToEarn: "Finish one chapter while using focus mode.", lucideIcon: "Headphones"),
        Entry(id: "deep-focus-five", name: "Deep Focus", category: "Reading Depth", tier: nil,
              description: "Complete five chapters with focus mode on.",
              howToEarn: "Finish five chapters while using focus mode.", lucideIcon: "Crosshair"),
        Entry(id: "annotated-run", name: "Annotated Run", category: "Reading Depth", tier: nil,
              description: "Complete ten chapters with notes saved.",
              howToEarn: "Finish ten chapters that include saved notes.", lucideIcon: "PenLine"),
        Entry(id: "deeper-book", name: "Deep Finish", category: "Reading Depth", tier: nil,
              description: "Complete one full book in Deeper mode.",
              howToEarn: "Finish one book with every chapter completed in Deeper mode.", lucideIcon: "BookCheck"),
        Entry(id: "perfect-one", name: "Perfect Pass", category: "Mastery", tier: nil,
              description: "Score one perfect quiz.",
              howToEarn: "Earn one one hundred percent quiz score.", lucideIcon: "Sparkles"),
        Entry(id: "perfect-three", name: "Perfect Series", category: "Mastery", tier: nil,
              description: "Score three perfect quizzes.",
              howToEarn: "Earn three one hundred percent quiz scores.", lucideIcon: "Star"),
        Entry(id: "quiz-pass-10", name: "Quiz Runner", category: "Mastery", tier: "Bronze",
              description: "Pass ten quizzes.",
              howToEarn: "Pass ten chapter quizzes.", lucideIcon: "Medal"),
        Entry(id: "quiz-pass-25", name: "Quiz Runner Plus", category: "Mastery", tier: "Gold",
              description: "Pass twenty five quizzes.",
              howToEarn: "Pass twenty five chapter quizzes.", lucideIcon: "Trophy"),
        Entry(id: "deeper-pass", name: "Depth Check", category: "Mastery", tier: nil,
              description: "Pass a quiz after reading in Deeper mode.",
              howToEarn: "Pass one quiz tied to a Deeper mode chapter session.", lucideIcon: "Search"),
        Entry(id: "score-80-ten", name: "Mastery Baseline", category: "Mastery", tier: nil,
              description: "Hold an average quiz score above eighty across ten quizzes.",
              howToEarn: "Average at least eighty percent across ten quizzes.", lucideIcon: "Ruler"),
        Entry(id: "hundred-answers", name: "Answer Bank", category: "Mastery", tier: nil,
              description: "Answer one hundred quiz questions.",
              howToEarn: "Answer one hundred quiz questions in total.", lucideIcon: "Puzzle"),
        Entry(id: "mastery-three-books", name: "Cross Book Mastery", category: "Mastery", tier: nil,
              description: "Pass quizzes in three different books.",
              howToEarn: "Pass quizzes in three separate books.", lucideIcon: "FolderOpen"),
        Entry(id: "recap-finish", name: "Review Closer", category: "Mastery", tier: nil,
              description: "Complete a chapter review with recap opened.",
              howToEarn: "Pass a quiz in a chapter where recap was used.", lucideIcon: "Repeat"),
        Entry(id: "ten-chapters", name: "Ten Chapters", category: "Books", tier: nil,
              description: "Complete ten chapters across any books.",
              howToEarn: "Complete ten chapters in total.", lucideIcon: "BookOpen"),
        Entry(id: "first-book", name: "First Book", category: "Books", tier: "Bronze",
              description: "Finish your first book.",
              howToEarn: "Complete one book.", lucideIcon: "Flag"),
        Entry(id: "three-books", name: "Shelf Builder", category: "Books", tier: "Silver",
              description: "Finish three books.",
              howToEarn: "Complete three books.", lucideIcon: "Library"),
        Entry(id: "five-books", name: "Library Finisher", category: "Books", tier: "Gold",
              description: "Finish five books.",
              howToEarn: "Complete five books.", lucideIcon: "Landmark"),
        Entry(id: "challenging-finish", name: "Hard Finish", category: "Books", tier: nil,
              description: "Finish a challenging book.",
              howToEarn: "Complete one book labeled Hard.", lucideIcon: "Mountain"),
        Entry(id: "strategy-finish", name: "Strategy Closer", category: "Books", tier: nil,
              description: "Finish a strategy category book.",
              howToEarn: "Complete one strategy book.", lucideIcon: "Swords"),
        Entry(id: "psychology-finish", name: "Mind Reader", category: "Books", tier: nil,
              description: "Finish a psychology category book.",
              howToEarn: "Complete one psychology book.", lucideIcon: "Brain"),
        Entry(id: "category-triad", name: "Range Builder", category: "Books", tier: nil,
              description: "Complete books across three categories.",
              howToEarn: "Finish books from three categories.", lucideIcon: "Globe"),
        Entry(id: "mastered-book", name: "Full Mastery", category: "Books", tier: nil,
              description: "Complete a book with quizzes passed across every chapter.",
              howToEarn: "Finish one book with quizzes passed in every chapter.", lucideIcon: "Crown"),
        Entry(id: "context-triad", name: "Context Switcher", category: "Examples", tier: nil,
              description: "Use personal, school, and work examples.",
              howToEarn: "View examples in all three contexts.", lucideIcon: "Shuffle"),
        Entry(id: "personal-five", name: "Personal Lens", category: "Examples", tier: nil,
              description: "Use personal examples across five chapters.",
              howToEarn: "Use personal examples in five chapters.", lucideIcon: "UserRound"),
        Entry(id: "school-five", name: "Study Lens", category: "Examples", tier: nil,
              description: "Use school examples across five chapters.",
              howToEarn: "Use school examples in five chapters.", lucideIcon: "GraduationCap"),
        Entry(id: "work-five", name: "Work Lens", category: "Examples", tier: nil,
              description: "Use work examples across five chapters.",
              howToEarn: "Use work examples in five chapters.", lucideIcon: "Briefcase"),
        Entry(id: "examples-ten", name: "Applied Reader", category: "Examples", tier: nil,
              description: "Complete ten chapters where examples were actively used.",
              howToEarn: "Use examples across ten completed chapters.", lucideIcon: "Wrench"),
        Entry(id: "notes-ten", name: "Notebook Builder", category: "Notes", tier: "Silver",
              description: "Save notes across ten chapters.",
              howToEarn: "Save notes in ten chapters.", lucideIcon: "Notebook"),
        Entry(id: "notes-three-books", name: "Cross Book Notes", category: "Notes", tier: nil,
              description: "Save notes in three different books.",
              howToEarn: "Save notes in three books.", lucideIcon: "NotebookText"),
        Entry(id: "reflection-finish", name: "Reflection Closer", category: "Notes", tier: nil,
              description: "Finish chapters that also contain written reflection.",
              howToEarn: "Complete five chapters that include notes.", lucideIcon: "Feather"),
        Entry(id: "category-explorer", name: "Explorer", category: "Exploration", tier: nil,
              description: "Start books across three categories.",
              howToEarn: "Start books from three categories.", lucideIcon: "Compass"),
        Entry(id: "challenging-trial", name: "Challenge Accepted", category: "Exploration", tier: nil,
              description: "Start a hard book.",
              howToEarn: "Start one book labeled Hard.", lucideIcon: "Zap"),
        Entry(id: "long-gap-return", name: "Return Loop", category: "Exploration", tier: nil,
              description: "Come back after a long gap and restart progress.",
              howToEarn: "Return after a longer gap in activity.", lucideIcon: "Undo2"),
        Entry(id: "reading-list-five", name: "Path Builder", category: "Exploration", tier: nil,
              description: "Build a five book reading list.",
              howToEarn: "Select five books for your reading list.", lucideIcon: "ListChecks"),
        Entry(id: "pro-activated", name: "Pro Activated", category: "Elite", tier: nil,
              description: "Upgrade to Pro.",
              howToEarn: "Activate Pro access.", lucideIcon: "Gem"),
        Entry(id: "pro-multi-track", name: "Pro Multi Track", category: "Elite", tier: nil,
              description: "Maintain active progress across multiple books with Pro.",
              howToEarn: "Use Pro while actively progressing in three books.", lucideIcon: "Diamond"),
    ]
}
