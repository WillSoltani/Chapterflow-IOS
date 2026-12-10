# App Review notes

DRAFT — PENDING OWNER APPROVAL

## App Review contact

- name — <OWNER: App Review contact name>
- email — <OWNER: App Review contact email>
- telephone — <OWNER: App Review contact phone>

## Review Notes paste block

```text
This build uses email sign-in only.

Sign-in
Welcome → Log In.
Use the Free or Pro reviewer credentials supplied in App Review Information.

Pro and in-app purchase
Free reviewer account → Settings → Upgrade to ChapterFlow Pro.
Open the paywall, choose Monthly or Annual and complete an Apple sandbox purchase. Restore Purchases is on the paywall. The paywall links Apple's standard EULA.

Profiles, reflections and moderation
Profile → Reading Partners → open the pair → View profile. For other readers’ scenarios: open a chapter → Reflect at the chapter end → Scenarios from other readers.
Reflections are private to each account, so no other reader sees them. On the pair or the public profile, open the More actions menu to Report or Block; a pair row also offers both by swipe or long press. Each scenario from another reader has a Report button; Scenarios from other readers appears only when the chapter has approved scenarios. New accounts see Terms and Code of Conduct at sign-up. Existing accounts may be prompted to agree before a social action. Confirm moderation delivery and the 24-hour response target at W9.

Reading pairs
Profile → Reading Partners → open the existing pair.
To test invitation, use Invite a Partner on one demo account and Enter Invite Code on the other after the owner resets the seeded pair. Confirm agreement if asked. Restore the seeded pair after testing.

Ask the Book
Pro reviewer account → open a book → Ask.
On first use, review the AI processing disclosure and grant consent to send a question. Anthropic processes the request. Choose Not Now to leave processing off.

Background audio
Pro reviewer account → open a chapter with narration → Listen.
Start playback and background the app or lock the device to check continued playback.

Notifications
Settings → Notifications.
Grant permission on the review device to test a local reading reminder. Quiet hours apply to server pushes when enabled. Promotional pushes require separate opt-in.

Account deletion and data export
Settings → Export My Data or Delete Account.
Re-enter your email-account password inside the app when prompted. Export first, and test deletion last on an expendable reviewer account or after the owner has arranged to recreate it.

Existing web entitlements
With an existing web-issued entitlement, open Settings → Manage Subscription.
The app honors the server-confirmed entitlement. Manage on the Web opens account billing for the existing subscription. The two supplied reviewer accounts cover Free and admin-granted Pro.
```

## Source references

- Sign-in — `Packages/AuthKit/Sources/AuthKit/AuthFlowView.swift`, `Packages/AuthKit/Sources/AuthKit/LogInView.swift`
- Pro and in-app purchase — `Packages/SettingsFeature/Sources/SettingsFeature/SettingsView+SubscriptionSection.swift`, `Packages/PaywallFeature/Sources/PaywallFeature/PaywallView.swift`, `Packages/PaywallFeature/Sources/PaywallFeature/PaywallView+Sections.swift`
- Profiles, reflections and moderation — `Packages/SocialFeature/Sources/SocialFeature/Views/ProfileView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairsView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairDetailView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/PublicProfileView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Safety/SafetyMenuButton.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Safety/ReportView.swift`, `Packages/ReaderFeature/Sources/ReaderFeature/Views/ChapterEndCTA.swift`, `Packages/EngagementFeature/Sources/EngagementFeature/ChapterApply/ChapterApplySheet.swift`, `Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenariosView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Reflections/ReflectionsView.swift`, `Packages/OnboardingFeature/Sources/OnboardingFeature/TermsAgreementView.swift`
- Reading pairs — `Packages/SocialFeature/Sources/SocialFeature/Views/Pairs/PairsView.swift`, `Packages/SocialFeature/Sources/SocialFeature/Views/Safety/PairingConsentView.swift`
- Ask the Book — `Packages/LibraryFeature/Sources/LibraryFeature/Views/BookDetailView.swift`, `Packages/AIFeature/Sources/AIFeature/Views/AskTheBookSheet.swift`, `Packages/DesignSystem/Sources/DesignSystem/Components/AIProcessingDisclosureView.swift`
- Background audio — `Packages/AppFeature/Sources/AppFeature/ReadingFlowView.swift`, `Config/Info.plist:77`, `Packages/AIFeature/Sources/AIFeature/Audio/AudioSessionController.swift`
- Notifications — `Packages/SettingsFeature/Sources/SettingsFeature/SettingsView.swift`, `Packages/NotificationsFeature/Sources/NotificationsFeature/NotificationSettingsView.swift`, `Packages/AppFeature/Sources/AppFeature/SessionNotifications.swift`
- Account deletion and data export — `Packages/SettingsFeature/Sources/SettingsFeature/SettingsView.swift`, `Packages/SettingsFeature/Sources/SettingsFeature/AccountDeletionFlow.swift`
- Existing web entitlements — `Packages/PaywallFeature/Sources/PaywallFeature/SubscriptionManagementView.swift`, `Packages/PaywallFeature/Sources/PaywallFeature/EntitlementService.swift`
