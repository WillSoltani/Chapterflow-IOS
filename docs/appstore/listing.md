# App Store listing and subscriptions

DRAFT — PENDING OWNER APPROVAL

## Locale

```text
en-US
```

## Name

```text
ChapterFlow
```

## Subtitle

```text
Read, Listen, and Review
```

## Promotional text

```text
Read a chapter, pick up where you left off, and revisit your notes in your notebook.
```

## Description

```text
Explore the ChapterFlow library and read one chapter at a time.

ChapterFlow’s summaries, examples and quizzes are original works built around the ideas in non-fiction books; they are not the original books, and ChapterFlow is not affiliated with their authors or publishers.

Highlight a passage or add a note as you read. Return to your notes and highlights in your notebook.

Try a chapter quiz or work through your review cards.

Ask the Book answers questions about a book you have started. Answers are AI-generated and can be wrong, and there is a daily limit.

Free accounts can start a limited number of books. ChapterFlow Pro removes that limit.

With ChapterFlow Pro, you can also listen to available narrated chapters.

ChapterFlow Pro is an auto-renewable subscription, offered monthly or annually.
Terms of Use: https://www.apple.com/legal/internet-services/itunes/dev/stdeula/
Privacy Policy: https://app.chapterflow.ca/privacy
```

## Keywords

```text
books,chapters,quiz,notebook,highlights,bookmark,narration
```

## Support URL

```text
https://app.chapterflow.ca/support
```

## Marketing URL

```text
<OWNER: marketing URL>
```

## Privacy policy URL

```text
https://app.chapterflow.ca/privacy
```

## Copyright

```text
2026 SiliconX Software Solutions
```

## Primary category

```text
Education
```

## Secondary category

```text
Books
```

## License agreement

```text
Apple’s Standard Licensed Application End User License Agreement
```

## com.chapterflow.pro.monthly

Display name

```text
ChapterFlow Pro Monthly
```

Description

```text
Pro access with a monthly subscription.
```

Review note

```text
Renews every month. Pro removes the limit on how many books an account can start and adds narration for chapters that have it. To see the offer, sign in with the Free account, open Settings → Upgrade to ChapterFlow Pro and choose ChapterFlow Pro Monthly.
```

Review screenshot: `docs/appstore/subscription-review/paywall.png`

Price as configured in App Store Connect.

## com.chapterflow.pro.annual

Display name

```text
ChapterFlow Pro Annual
```

Description

```text
Pro access with an annual subscription.
```

Review note

```text
Renews every year. Pro removes the limit on how many books an account can start and adds narration for chapters that have it. To see the offer, sign in with the Free account, open Settings → Upgrade to ChapterFlow Pro and choose ChapterFlow Pro Annual.
```

Review screenshot: `docs/appstore/subscription-review/paywall.png`

Price as configured in App Store Connect.

## Copy sources

- ChapterFlow — `ChapterFlow.xcodeproj/project.pbxproj`
- Read, Listen, and Review — `Packages/AppFeature/Sources/AppFeature/ReadingFlowView.swift`
- Read a chapter, pick up where you left off, and revisit your notes in your notebook. — `Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookView.swift`
- Explore the ChapterFlow library and read one chapter at a time. — `Packages/LibraryFeature/Sources/LibraryFeature/Views/LibraryView.swift`
- ChapterFlow’s summaries, examples and quizzes are original works built around the ideas in non-fiction books; they are not the original books, and ChapterFlow is not affiliated with their authors or publishers. — `Packages/Models/Sources/Models/Content/ChapterVariantContent.swift`
- Highlight a passage or add a note as you read. Return to your notes and highlights in your notebook. — `Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookView.swift`
- Try a chapter quiz or work through your review cards. — `Packages/EngagementFeature/Sources/EngagementFeature/Reviews/ReviewsView.swift`
- Ask the Book answers questions about a book you have started. Answers are AI-generated and can be wrong, and there is a daily limit. — `Packages/AIFeature/Sources/AIFeature/Views/AskTheBookSheet.swift`
- Free accounts can start a limited number of books. ChapterFlow Pro removes that limit. — `Packages/Models/Sources/Models/Evaluator/EntitlementEvaluator.swift`
- With ChapterFlow Pro, you can also listen to available narrated chapters. — `Packages/AppFeature/Sources/AppFeature/ReadingFlowView.swift`
- ChapterFlow Pro is an auto-renewable subscription, offered monthly or annually. Terms of Use: https://www.apple.com/legal/internet-services/itunes/dev/stdeula/ Privacy Policy: https://app.chapterflow.ca/privacy — `Packages/PaywallFeature/Sources/PaywallFeature/PaywallView+Sections.swift`
- ChapterFlow Pro Monthly — `Packages/PaywallFeature/Sources/PaywallFeature/PaywallView.swift`
- Pro access with a monthly subscription. — `Packages/PaywallFeature/Sources/PaywallFeature/PaywallView.swift`
- ChapterFlow Pro Annual — `Packages/PaywallFeature/Sources/PaywallFeature/PaywallView.swift`
- Pro access with an annual subscription. — `Packages/PaywallFeature/Sources/PaywallFeature/PaywallView.swift`

## Keyword sources

- books — `Packages/LibraryFeature/Sources/LibraryFeature/Views/LibraryView.swift`
- chapters — `Packages/LibraryFeature/Sources/LibraryFeature/Views/BookDetailView.swift`
- quiz — `Packages/QuizFeature/Sources/QuizFeature/Views/QuizView.swift`
- notebook — `Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookView.swift`
- highlights — `Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookView.swift`
- bookmark — `Packages/ReaderFeature/Sources/ReaderFeature/Views/ReaderView.swift`
- narration — `Packages/AppFeature/Sources/AppFeature/ReadingFlowView.swift`
