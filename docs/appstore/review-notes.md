# App Review notes

DRAFT — PENDING OWNER APPROVAL

## App Review contact

- name — <OWNER: App Review contact name>
- email — <OWNER: App Review contact email>
- telephone — <OWNER: App Review contact phone>

## Review Notes paste block

```text
This build uses email sign-in only.

ChapterFlow’s summaries, examples and quizzes are original works built around the ideas in non-fiction books; they are not the original books, and ChapterFlow is not affiliated with their authors or publishers.

Reviewer accounts
Free account: in the sign-in fields of App Review Information.
Pro account: <OWNER: Pro reviewer login>
Account for testing deletion: <OWNER: expendable reviewer login>

Sign-in
Welcome → Log In.
Use one of the reviewer accounts above. Each one has finished onboarding.

Pro and in-app purchase
Free account → Settings → Upgrade to ChapterFlow Pro.
Open the paywall, choose Monthly or Annual and complete an Apple sandbox purchase. Restore Purchases is on the paywall. The paywall links Apple's standard EULA.

Profiles, reflections and moderation
Profile → Reading Partners → open the pair → View profile. For other readers’ scenarios: Free account → Atomic Habits, chapter 1 → Reflect at the chapter end → Scenarios from other readers.
Reflections are private to each account, so no other reader sees them. On the pair or the public profile, open the More actions menu to Report or Block; a pair row also offers both by swipe or long press. Each scenario from another reader has a Report button; Scenarios from other readers appears only when the chapter has approved scenarios. Every report is reviewed by the ChapterFlow team. New accounts see Terms and Code of Conduct at sign-up. Existing accounts may be prompted to agree before a social action.

Reading pairs
Profile → Reading Partners → open the existing pair.
The Free and Pro accounts are paired with each other, and an account has one partner at a time. To test an invitation, finish the profile and Report steps first. Then choose End Partnership on the Free account, choose Invite a Partner, and use the code with Enter Invite Code on the account for testing deletion. Agree to the Code of Conduct if asked.

Ask the Book
Pro account → open a book → tap the sparkle button at the top of the book page. The Free account can ask about the book it has started.
On first use, the app names Anthropic, which processes the request, and lists what is sent. Choose Agree to send the question or Not now to send nothing. The same consent is required before feedback on a reflection or a submitted scenario. Answers are AI-generated.

Background audio
Pro account → open <OWNER: book and chapter with narration> → Listen.
Start playback and background the app or lock the device to check continued playback.

Notifications
Settings → Notifications → Notification Preferences.
Grant permission on the review device to test a local reading reminder. Quiet hours apply to server pushes when enabled. Announcement pushes require separate opt-in.

Account deletion and data export
Settings → Export My Data or Delete Account.
Export first, and test deletion last. Please delete only the account for testing deletion, because a deleted account cannot sign in again. Type delete my account to confirm. If the last sign-in is more than 10 minutes old, the app asks for the account password again.

Existing web entitlements
With an existing web-issued entitlement, open Settings → Manage Subscription.
The app honors the server-confirmed entitlement. Manage on the Web opens account billing for the existing subscription. The Pro account has a complimentary Pro grant from ChapterFlow, so it has no Apple purchase to manage.
```

## Source references

- Original content — `Packages/Models/Sources/Models/Content/ChapterVariantContent.swift`
- Sign-in — `Packages/AuthKit/Sources/AuthKit/AuthFlowView.swift`, `Packages/AuthKit/Sources/AuthKit/LogInView.swift`
- Pro and in-app purchase — `Packages/SettingsFeature/Sources/SettingsFeature/SettingsView+SubscriptionSection.swift`, `Packages/PaywallFeature/Sources/PaywallFeature/PaywallView.swift`, `Packages/PaywallFeature/Sources/PaywallFeature/PaywallView+Sections.swift`
- Profiles, reflections and moderation — `Packages/SocialFeature/Sources/SocialFeature/Views/ProfileView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairsView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairDetailView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/PublicProfileView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Safety/SafetyMenuButton.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Safety/ReportView.swift`, `Packages/ReaderFeature/Sources/ReaderFeature/Views/ChapterEndCTA.swift`, `Packages/EngagementFeature/Sources/EngagementFeature/ChapterApply/ChapterApplySheet.swift`, `Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenariosView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Reflections/ReflectionsView.swift`, `Packages/OnboardingFeature/Sources/OnboardingFeature/TermsAgreementView.swift`
- Reading pairs — `Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairsView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairDetailView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairsEmptyStateView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Safety/PairingConsentView.swift`
- Ask the Book — `Packages/LibraryFeature/Sources/LibraryFeature/Views/BookDetailView.swift`, `Packages/AIFeature/Sources/AIFeature/Views/AskTheBookSheet.swift`, `Packages/DesignSystem/Sources/DesignSystem/Components/AIProcessingDisclosureView.swift`, `Packages/LibraryFeature/Sources/LibraryFeature/Model/BookDetailModel+Ask.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Reflections/ReflectionFeedbackModel.swift`, `Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ComposeScenarioView.swift`
- Background audio — `Packages/AppFeature/Sources/AppFeature/ReadingFlowView.swift`, `Config/Info.plist:77`, `Packages/AIFeature/Sources/AIFeature/Audio/AudioSessionController.swift`
- Notifications — `Packages/SettingsFeature/Sources/SettingsFeature/SettingsView.swift`, `Packages/SettingsFeature/Sources/SettingsFeature/SettingsView+PushSection.swift`, `Packages/NotificationsFeature/Sources/NotificationsFeature/NotificationSettingsView.swift`, `Packages/AppFeature/Sources/AppFeature/SessionNotifications.swift`
- Account deletion and data export — `Packages/SettingsFeature/Sources/SettingsFeature/SettingsView.swift`, `Packages/SettingsFeature/Sources/SettingsFeature/AccountDeletionFlow.swift`, `Packages/SettingsFeature/Sources/SettingsFeature/DeleteAccountSheet.swift`
- Existing web entitlements — `Packages/PaywallFeature/Sources/PaywallFeature/SubscriptionManagementView.swift`, `Packages/PaywallFeature/Sources/PaywallFeature/EntitlementService.swift`
