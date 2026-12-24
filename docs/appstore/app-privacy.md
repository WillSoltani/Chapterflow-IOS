# App Privacy answers

DRAFT — PENDING OWNER APPROVAL

## First questions

- Do you or your third-party partners collect data from this app? — Yes
- Is any of it used to track people? — No
- Privacy policy URL — https://app.chapterflow.ca/privacy

## Data types

| Data type | Category | Collected | Linked to the user | Purposes | Used for tracking |
|---|---|---|---|---|---|
| Email Address | Contact Info | Yes | Yes | App Functionality, Developer’s Advertising or Marketing | No |
| Name | Contact Info | Yes | Yes | App Functionality | No |
| User ID | Identifiers | Yes | Yes | App Functionality | No |
| Device ID | Identifiers | Yes | Yes | App Functionality, Developer’s Advertising or Marketing | No |
| Purchase History | Purchases | Yes | Yes | App Functionality, Developer’s Advertising or Marketing | No |
| Other User Content | User Content | Yes | Yes | App Functionality | No |
| Product Interaction | Usage Data | Yes | Yes | Analytics, App Functionality, Developer’s Advertising or Marketing, Product Personalization | No |
| Coarse Location | Location | Yes | Yes | Analytics, Developer’s Advertising or Marketing | No |
| Crash Data | Diagnostics | Yes | No | App Functionality | No |
| Performance Data | Diagnostics | Yes | No | App Functionality | No |
| Other Diagnostic Data | Diagnostics | Yes | No | App Functionality | No |
| Other Data Types | Other Data | Yes | No | Analytics | No |

## What each data type covers

- Email Address — The address used to sign in and to reach the account holder about the account. It also receives reminder, digest and announcement emails while email notifications are on. Source: `Packages/AuthKit/Sources/AuthKit/LogInView.swift`
- Name — The display name on the reader’s profile, which reading partners see. Source: `Packages/SocialFeature/Sources/SocialFeature/Views/EditProfileView.swift`
- User ID — The account identifier that ties requests to the account. Crash reports do not carry it. Source: `Packages/AuthKit/Sources/AuthKit/SessionIdentity.swift`
- Device ID — An identifier the server gives the device to prevent abuse, and the push token when notifications are allowed. The token also carries announcements while Announcement Pushes is on. Source: `Packages/Networking/Sources/Networking/APIURLSessionConfiguration.swift`
- Purchase History — App Store transactions and subscription status, used to unlock Pro. The plan and how it was obtained can also decide who receives an announcement. Source: `Packages/PaywallFeature/Sources/PaywallFeature/AppleVerifyReply.swift`
- Other User Content — Notes, highlights, reflections, scenarios, reports and Ask the Book questions. Source: `Packages/EngagementFeature/Sources/EngagementFeature/Notebook/NotebookView.swift`
- Product Interaction — Reading progress and quiz results that keep the account in sync. The server also records events such as quiz attempts to understand how the app is used. App usage events and reading-session analytics are added only while Share Usage Analytics is on. Quiz results and reading time also decide which reading depth the app recommends. Books completed, points, badges, onboarding, and the sign-up and last-active dates can also decide who receives an announcement. Source: `Packages/SettingsFeature/Sources/SettingsFeature/SettingsView+PrivacySafetySection.swift`
- Coarse Location — An approximate place the server derives from the IP address and stores only while Share Usage Analytics is on. The country can also decide who receives an announcement. Source: `docs/ios/SECURITY-PRIVACY-AUDIT.md`
- Crash Data — Crash reports sent to Sentry without an account identifier. Source: `Packages/CoreKit/Sources/CoreKit/Crash/SentryCrashReporter.swift`
- Performance Data — Performance measurements declared by the Sentry library. Source: `Packages/CoreKit/Sources/CoreKit/Crash/SentryCrashReporter.swift`
- Other Diagnostic Data — Diagnostic details declared by the Sentry and AWS libraries. Source: `Packages/CoreKit/Sources/CoreKit/Crash/SentryCrashReporter.swift`
- Other Data Types — Declared by the Amplify sign-in library in its own privacy manifest. Source: `docs/ios/SDK-PRIVACY-MANIFESTS.json`

## Purposes for the app’s privacy manifest

`ChapterFlow/PrivacyInfo.xcprivacy` must list these purposes, so that it and this label agree.

- Email Address — App Functionality, Developer’s Advertising or Marketing
- Name — App Functionality
- User ID — App Functionality
- Device ID — App Functionality, Developer’s Advertising or Marketing
- Purchase History — App Functionality, Developer’s Advertising or Marketing
- Other User Content — App Functionality
- Product Interaction — Analytics, App Functionality, Developer’s Advertising or Marketing, Product Personalization
- Coarse Location — Analytics, Developer’s Advertising or Marketing
- Crash Data — App Functionality
- Performance Data — App Functionality
- Other Diagnostic Data — App Functionality
