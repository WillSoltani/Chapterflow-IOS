# App Store Connect setup checklist

DRAFT — PENDING OWNER APPROVAL

## Existing app record

- status — TODO (owner)
- team — <OWNER: Apple Team ID>
- bundle_id — com.chapterflow.ios
- apple_id — 6787864558
- subscription_group_id — 22211821
- subscription_group_name — ChapterFlow Pro

## App IDs and capabilities

### com.chapterflow.ios

TODO (owner) · `Config/ChapterFlow.entitlements`

- `com.apple.security.application-groups` — `group.com.chapterflow`
- `keychain-access-groups` — `$(AppIdentifierPrefix)com.chapterflow.ios`
- `aps-environment` — `development`
- `com.apple.developer.associated-domains` — `applinks:chapterflow.ca`, `applinks:app.chapterflow.ca`, `webcredentials:app.chapterflow.ca`

The app-private keychain group is the signed application identifier. Push uses the distribution profile’s production APNs entitlement.

### com.chapterflow.ios.NotificationContent

TODO (owner) · `NotificationContent/NotificationContent.entitlements`

- `com.apple.security.application-groups` — `group.com.chapterflow`

### com.chapterflow.ios.NotificationService

TODO (owner) · `NotificationService/NotificationService.entitlements`

- `com.apple.security.application-groups` — `group.com.chapterflow`

### com.chapterflow.ios.actionextension

TODO (owner) · `ActionExtension/ActionExtension.entitlements`

- `com.apple.security.application-groups` — `group.com.chapterflow`

### com.chapterflow.ios.shareextension

TODO (owner) · `ShareExtension/ShareExtension.entitlements`

- `com.apple.security.application-groups` — `group.com.chapterflow`

### com.chapterflow.ios.widgets

TODO (owner) · `ChapterflowWidgets/ChapterflowWidgets.entitlements`

- `com.apple.security.application-groups` — `group.com.chapterflow`

## Subscription records

- `com.chapterflow.pro.monthly` — TODO (owner) · ASC product 6789951571 · Missing Metadata · US $7.99 · P1M
- `com.chapterflow.pro.annual` — TODO (owner) · ASC product 6787866553 · Missing Metadata · US $44.99 · P1Y

## App Store Server Notifications V2

- status — TODO (owner)
- production — https://app.chapterflow.ca/app/api/book/me/billing/apple/notifications
- sandbox — https://<OWNER: staging host>/app/api/book/me/billing/apple/notifications

## Release workflow secret names

- APPLE_TEAM_ID — TODO (owner)
- ASC_API_KEY_P8 — TODO (owner)
- ASC_ISSUER_ID — TODO (owner)
- ASC_KEY_ID — TODO (owner)
- CF_API_BASE_URL — TODO (owner)
- CF_COGNITO_CLIENT_ID — TODO (owner)
- CF_COGNITO_DOMAIN — TODO (owner)
- CF_COGNITO_REGION — TODO (owner)
- CF_COGNITO_USER_POOL_ID — TODO (owner)
- CF_SENTRY_DSN — TODO (owner)
- CF_SK_ANNUAL_PRODUCT_ID — TODO (owner)
- CF_SK_MONTHLY_PRODUCT_ID — TODO (owner)
- DISTRIBUTION_CERT_P12_BASE64 — TODO (owner)
- DISTRIBUTION_CERT_PASSWORD — TODO (owner)
- SENTRY_AUTH_TOKEN — TODO (owner)
- SENTRY_ORG — TODO (owner)
- SENTRY_PROJECT — TODO (owner)

## Backend production environment names

- APNS_AUTH_KEY — TODO (owner)
- APNS_BUNDLE_ID — TODO (owner)
- APNS_HOST — TODO (owner) · Leave unset in production.
- APNS_KEY_ID — TODO (owner)
- APNS_TEAM_ID — TODO (owner)
- APPLE_IAP_APP_APPLE_ID — TODO (owner)
- APPLE_IAP_BUNDLE_ID — TODO (owner)
- APPLE_IAP_SUBSCRIPTION_GROUP_ID — TODO (owner)
- IOS_APP_STORE_URL — TODO (owner)
- IOS_APP_TEAM_ID — TODO (owner)
- IOS_STOREKIT_PRODUCT_IDS — TODO (owner)

## Owner actions

### Availability

TODO (owner)

In W9, enter the English (U.S.) subscription copy for both existing products, choose their launch storefronts and add subscription review notes.

### Provisioning

TODO (owner)

Before W8 TestFlight, reconcile the six shipping identifiers and capabilities, then create the App Store distribution provisioning profile.

### Review Screenshots

TODO (owner)

Add the subscription review screenshot and both listing screenshot sets in W9. Coordinate the listing images with W7-SCREENSHOTS-EULA.

### Review Contact

TODO (owner)

After the W8 deployment, create both reviewer accounts and enter the App Review contact in App Store Connect. Confirm <OWNER: support address> for the support page.

### Asc Api Key

TODO (owner)

Before W8 TestFlight, provision the App Manager API key. Store the key ID, issuer ID and private key through the approved secrets channel.

### Apns Key

TODO (owner)

Before the W8 backend deployment, supply the APNs key ID and private key through the approved secrets channel.

### Od20 Catalog

TODO (owner)

Before submission, review each catalog key marked pending owner approval (OD-20).

- `Agreeing also records that you accept the [Code of Conduct](conduct).`
- `Agrees to the Terms of Service and the Code of Conduct`
- `Before You Begin`
- `Before your first scenario, read and agree to the [Code of Conduct](conduct).`
- `By continuing, you agree to the [Terms of Service](terms) and the [Code of Conduct](conduct).`
- `ChapterFlow has zero tolerance for objectionable content and abusive users; you can report content and block other readers at any time.`
- `I Agree`
- `Records that you accept the Code of Conduct, then submits`
- `To use ChapterFlow, read and agree to the [Terms of Service](terms) and the [Code of Conduct](conduct).`

### Cognito Hosted Ui

TODO (owner)

Confirm whether release builds should pass CF_COGNITO_FEDERATED_PROVIDERS. The Wave 7 base ships the email-only case. Supply the four hosted-UI values and register the sign-in and sign-out redirect URIs for federation.

- `CF_COGNITO_FEDERATED_PROVIDERS`
- `CF_COGNITO_OAUTH_SCOPES`
- `CF_COGNITO_SIGN_IN_REDIRECT_URI`
- `CF_COGNITO_SIGN_OUT_REDIRECT_URI`

### Terms Deploy

TODO (owner)

Confirm W8-BE-SHIP deployed this route before TestFlight.

`POST /book/me/terms`
