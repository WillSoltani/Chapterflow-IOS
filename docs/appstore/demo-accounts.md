# App Review demo accounts

DRAFT — PENDING OWNER APPROVAL

## Owner setup

Owner · After the W8 backend deploy (OD-26)

1. Create the Free, Pro and Deletion accounts. On each, finish onboarding and start Atomic Habits.
2. Grant Pro to the Pro account in admin. Pair the Free and Pro accounts. Leave the Deletion account unpaired.
3. Write one reflection on the Free account and one on the Pro account.
4. From the Pro account, submit one scenario on Atomic Habits, chapter 1. Approve it in admin if it is waiting for review.
5. In the server’s prod environment, set the secret APPLE_IAP_TESTFLIGHT_QA_USER_IDS to the Cognito user IDs of the three accounts and of any account used to test purchases, separated by commas.
6. Then set the variable APPLE_IAP_TESTFLIGHT_SANDBOX_ENABLED to 1. The server deploy stops if the switch is on and the list is missing or invalid.
7. Run one app-only server deploy. From then on a sandbox purchase on a listed account unlocks Pro.
8. Type the Free login into the sign-in fields of App Review Information, and the Pro and Deletion logins into the Notes, in App Store Connect only.
9. After a review, pair the Free and Pro accounts again if the pair was ended. If the Deletion account was used, create a new one and add its ID to the list.

## W9 verification

In W9, sign in to each account on the TestFlight build and confirm onboarding is complete and Atomic Habits is in progress. On Free and Pro, confirm a reflection is visible and the other account appears in Reading Partners. On Free, confirm Atomic Habits, chapter 1, shows the approved scenario with its Report button and that a sandbox purchase from the paywall unlocks Pro. On Pro, confirm the server-confirmed admin grant, then open the book and chapter the review notes name for background audio, tap Listen and confirm the narration plays. Use the owner-managed App Review fields for access details.

Source: `Packages/PaywallFeature/Sources/PaywallFeature/ProSourceKind.swift`

## Free

- onboarding — Complete
- book_in_progress — Atomic Habits
- reflections — 1
- paired_with — Pro
- grant — Free plan
- proSource — none

## Pro

- onboarding — Complete
- book_in_progress — Atomic Habits
- reflections — 1
- paired_with — Free
- grant — Admin Pro grant
- proSource — admin

## Deletion

- onboarding — Complete
- book_in_progress — Atomic Habits
- reflections — 0
- paired_with — none
- grant — Free plan
- proSource — none

## Approved scenario

- book — Atomic Habits
- chapter — 1
- author — Pro
- reader — Free
- state — Approved
- source — `Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenariosView.swift`

## Sandbox purchases

- allowlist_secret — `APPLE_IAP_TESTFLIGHT_QA_USER_IDS`
- switch_variable — `APPLE_IAP_TESTFLIGHT_SANDBOX_ENABLED`
- switch_value — `1`
