# Age-rating questionnaire

DRAFT — PENDING OWNER APPROVAL

With these answers, Apple’s global age-rating table gives 13+.

The content answers were checked against two lists: a July 2026 snapshot of 110 titles, cited below, and the library’s 140 prepared guides, whose text was searched for each subject. Dopamine Nation, The Year of Less, The Molecule of More, The Willpower Instinct and Think and Grow Rich are only in the second list. Dopamine Nation weighs most on two answers: alcohol, tobacco or drugs, and sexual content. Both stay Infrequent without it. Frequent for either one would give 18+.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

## In-App Controls

### Parental controls

No

Settings provides no parent-managed controls.

### Age assurance

No

Account registration uses email authentication without an age verification step.

## Capabilities

### Unrestricted web access

No

The app links to selected destinations such as its support and legal pages.

Source: `Packages/CoreKit/Sources/CoreKit/Routing/ChapterFlowWebLinks.swift:21`

### User-generated content

Yes

Other readers’ approved scenarios appear with a Report button and, when set, the author’s name; reading partners see each other’s display names. Reflections stay private.

Source: `Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenariosView.swift`

### Social media

No

Approved scenarios are a plain list inside one chapter. The app has no feed, follows, likes, comments or resharing.

Source: `Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenariosView.swift`

### Social media disabled for users under 13

No

The app has no social media feature to turn off and does not read an age range.

### Messaging and chat

Yes

Apple’s definition includes public posting, and an approved scenario is posted to other readers. Reading partners can also send a nudge, which carries no text. There is no chat.

Source: `Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairsView.swift`

### Shared location

No

The app has no feature that shows one reader’s location to another.

Source: `Packages/SocialFeature/Sources/SocialFeature/Views/PublicProfileView.swift`

### Advertising

No

The app’s subscription paywall describes ChapterFlow Pro and carries no advertising placement.

Source: `Packages/PaywallFeature/Sources/PaywallFeature/PaywallView.swift`

## Mature Themes

### Profanity or crude humor

Infrequent

Two titles by Mark Manson contain a masked swear word, one of their guides spells it out in a chapter title, and Games People Play covers a game with an insult in its name. Strong language is rare in the guides.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

### Horror or fear themes

Infrequent

The Denial of Death and The Gift of Fear discuss fear and mortality as subjects. No guide is written to frighten.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

### Alcohol, tobacco, or drug use or references

Infrequent

Dopamine Nation is about addiction and refers to opioids, heroin, cannabis and alcohol throughout. The Year of Less, a memoir, returns to drinking, blackouts and sobriety in many of its chapters. The Molecule of More has a chapter on drugs, and guides such as Atomic Habits, The Tipping Point and The Willpower Instinct use smoking, drinking or addiction as examples. They treat it as behavior to understand or change. Infrequent is proposed because only a few guides in the whole catalog return to the subject.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

### Dating and relationships

No

Reading partners join by invite code to follow each other’s reading. The app has no dating profiles, matching or companion character.

Source: `Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/InvitePairView.swift`

## Medical or Wellness

### Medical or treatment information

Infrequent

Dopamine Nation discusses addiction treatment and medication through patient stories, and some other psychology and habit guides mention therapy or medication. Ask the Book can answer questions about them. They explain ideas from the books and are not written as care instructions.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

### Health or wellness topics

Yes

Guides such as The 5 AM Club, Limitless and The Power of Habit discuss sleep, exercise, stress and routines.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

## Sexuality or Nudity

### Mature or suggestive themes

Infrequent

A small part of the catalog deals with abuse, war or politics, for example Can’t Hurt Me, Man’s Search for Meaning, The 33 Strategies of War and The Righteous Mind.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

### Sexual content or nudity

Infrequent

Dopamine Nation discusses pornography and compulsive sexual behavior as a clinical subject, and its first chapter is titled Our Masturbation Machines. Think and Grow Rich has a chapter called The Mystery of Sex Transmutation, and Predictably Irrational describes a study of sexual choices. Infrequent is proposed because these are short passages in a few guides of the whole catalog. None describes a sexual act in detail or shows nudity.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

### Graphic sexual content and nudity

None

The guides are text. None has an explicit, detailed description of sexual activity, including Dopamine Nation, and none shows nudity.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

## Violence

### Cartoon or fantasy violence

None

The catalog is non-fiction and has no cartoon or fantasy story.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

### Realistic violence

Infrequent

Extreme Ownership recounts combat, and The Gift of Fear discusses violent threats. The accounts are short and written as lessons.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

### Prolonged graphic or sadistic realistic violence

None

The guides are short text summaries without detailed injury or gore.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

### Guns or other weapons

Infrequent

Guides on war and combat, such as Extreme Ownership and The Art of War, mention weapons in text.

Source: `Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json`

## Chance-Based Activities

### Gambling

No

The app has no real-money betting flow.

### Simulated gambling

None

Thinking in Bets uses betting as a metaphor for decisions. The app has no betting or wagering, and quizzes use chapter questions.

Source: `Packages/QuizFeature/Sources/QuizFeature/Views/QuizView.swift`

### Contests

Infrequent

A seasonal event lets a reader join a chapter goal and earn a badge and points. It has no ranking against other readers.

Source: `Packages/EngagementFeature/Sources/EngagementFeature/SeasonalEvent/SeasonalEventView.swift`

### Loot boxes

No

The in-app shop offers known rewards rather than randomized purchases.

Source: `Packages/EngagementFeature/Sources/EngagementFeature/FlowPoints/ShopItemCardView.swift`
