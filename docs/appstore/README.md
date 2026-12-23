# App Store submission drafts

DRAFT — PENDING OWNER APPROVAL

Use these English (U.S.) drafts for the owner’s W9 submission. The app project targets iPhone and iPad.

| Draft | App Store Connect destination and owner action |
|---|---|
| [Listing and subscription copy](listing.md) | Enter the name, subtitle, categories and license agreement in App Information. Enter the description, promotional text, keywords, support URL, copyright and, if there is one, marketing URL on the iOS version page; the marketing URL may stay empty. App Store Connect adds the copyright symbol by itself. Use the privacy policy URL in App Privacy. Enter each display name, description and review note under Subscriptions, and upload the paywall image as the App Review screenshot of both. |
| [App Review notes](review-notes.md) | In the version’s App Review Information, confirm the sign-in statement against the submission build, paste the review block, and supply the contact details. Replace the two login placeholders in App Store Connect only; they stay in this repository. |
| [Demo accounts](demo-accounts.md) | After the W8 backend deploy, seed the Free, Pro and Deletion accounts and one approved scenario, then switch on sandbox purchases for them. Verify the accounts on the W9 TestFlight build and supply access details through the owner-managed App Review fields. |
| [Age rating](age-rating.md) | Open App Information → Age Ratings. The sections follow Apple’s questionnaire, and each question has a proposed answer. Compare them with the launch catalog and enabled features before submitting. Dopamine Nation weighs most on the answers about drugs and sexual content, so check whether that catalog includes it. |
| [App Privacy](app-privacy.md) | Open App Privacy. Enter each data type with the answers in the table, then publish the label. |
| [Setup checklist](asc-setup-checklist.md) | Complete the owner actions for W8 TestFlight and W9 submission. W7-SCREENSHOTS-EULA supplies listing screenshots separately. |
| [App Store package](appstore-package.json) | Use this as the editable source for all values mirrored in the drafts. |

## Offline verification

Run `python3 scripts/appstore/verify_appstore_docs.py --repo .` from the iOS worktree. It validates the draft fields and their Markdown mirrors, checks the listing’s local legal-link sources, the release workflow, the project’s shipping bundles and entitlements, StoreKit, reviewer citations, and the marked localization keys. The App Privacy table must list what `ChapterFlow/PrivacyInfo.xcprivacy` and the library manifests recorded in `docs/ios/SDK-PRIVACY-MANIFESTS.json` declare. Device ID is always in the table; the app manifest may leave it out, and must match the table when it declares it. The same holds for two purposes: Developer’s Advertising or Marketing for Email Address and Device ID (announcement emails and pushes), and Product Personalization for Product Interaction (the recommended reading depth).

Add `--backend-dir PATH` with the wave-pinned backend sources extracted locally. Use file names with each slash replaced by `--`. The verifier reads `lib/legal-urls.ts`, `lib/legal-entity.ts`, `app/app/api/_lib/boot-env-core.ts`, `app/app/api/book/_lib/push-service.ts`, `app/.well-known/apple-app-site-association/route.ts`, `app/app/api/book/me/billing/apple/notifications/route.ts`, `docs/ENVIRONMENT.md`, and `next.config.ts`. This adds four backend checks: legal URL paths (`lib/legal-urls.ts`), copyright entity (`lib/legal-entity.ts`), OD-04 environment names (the boot-env, push-service and apple-app-site-association sources) and ASSN V2 route (the notifications route, `docs/ENVIRONMENT.md` and `next.config.ts`). A check runs only when every file it reads is in the directory; otherwise the verifier prints `NOT EVALUATED: <check>` with the missing files, and a directory holding none of them fails. The wave brief's lane extracts the first five files, so it reports ASSN V2 route as not evaluated.

Use `--for-upload` with all eight backend files in W9. This mode fails unless every backend check is evaluated, rejects conflicting StoreKit prices, requires the paywall image `docs/appstore/subscription-review/paywall.png` as a 1320 × 2868 PNG, and requires a single sign-in statement derived from the release inputs. App Store Connect entry, contact details, launch storefronts, hosted-UI behavior and device flows require owner verification.
