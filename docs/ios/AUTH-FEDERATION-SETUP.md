# Sign in with Apple and Google: owner setup

This is the owner checklist for OD-12 and OD-38. The app code is complete and tested
against a scripted Cognito client. No build shows Apple or Google until the owner sets the
values below.

## Status

**The four hosted-UI keys are wired; their values are not set.** `Config/Info.plist` carries
`CognitoFederatedProviders`, `CognitoSignInRedirectURI`, `CognitoSignOutRedirectURI` and
`CognitoOAuthScopes` beside `CognitoDomain`, as `$(COGNITO_FEDERATED_PROVIDERS)`,
`$(COGNITO_SIGN_IN_REDIRECT_URI)`, `$(COGNITO_SIGN_OUT_REDIRECT_URI)` and `$(COGNITO_OAUTH_SCOPES)`.
`Secrets.example.xcconfig` declares the four variables empty. The release config writer
(`scripts/release/write_release_xcconfig.py`) writes each one from its `CF_<KEY>` value when that
value is set, writes it empty otherwise, and never requires one. `HostedUIKeyTests` in
`scripts/tests/test_ci_release_lane.py` pins those three facts and that the release verifier stays
clean with the values empty. `AppConfig` reads a missing key as an empty string, and
`HostedUIConfigurationSourceTests.absentKeysStayEmailOnly` pins that a configuration without these
values is email-only, so every build is email-only until the owner sets them.

Owner-only (OD-12): the Cognito setup below, including registering both redirect URIs on the iOS
app client, and setting the four values in your own `Secrets.xcconfig` (see "Build configuration").
The release workflow (`.github/workflows/release.yml`) passes no `CF_COGNITO_*` value yet, so a
release build stays email-only until the four secrets are added there too.

No live federated sign-in has run. It needs the Cognito setup below plus the W9 device pass.

## What the gate checks

The Apple and Google buttons appear on Welcome, Log In and the guest sign-up sheet (which
shows Welcome) only when all of these hold. Otherwise those screens are the email-only
screens, Amplify is configured without an OAuth block, and no code path reaches the hosted UI.
The gate is `AppConfig.cognitoHostedUI` (CoreKit) plus `FederatedSignInAvailability`
(AuthKit), pinned by `CognitoHostedUISettingsTests`, `FederatedProviderAvailabilityTests`,
`AmplifyConfigurationBuilderTests` and the XCUI journey
`SignInFlowTests.testWelcomeOffersNoFederatedProviderUnderHermeticConfig`.

- The five required API and Cognito values pass `AppConfig.validate()`: none is empty,
  unexpanded or a template value, and that includes the Cognito domain.
- Both redirect URIs are `chapterflow://` URLs with a host. `chapterflow` is the URL scheme
  the app already owns (`CFBundleURLSchemes` in `Config/Info.plist`).
- The scopes include `openid`.
- The provider list names `SignInWithApple`. **Google is never offered without Apple**
  (App Store Guideline 4.8). A list naming only `Google` shows neither button. Names the app
  does not know are ignored.
- No value is empty, unexpanded (`$(…)`), a template value or an X-filled placeholder.

`AppConfig.validate()` normalizes only the five required values, so the validated value the
composition root builds `AuthService` from carries none of these keys. The production
`AuthService(config:)` therefore reads them again from the main bundle's Info.plist
(`AppConfig.fromInfoPlist(.main)`, the bundle the app reads at launch) and puts them back with
`AppConfig.carryingHostedUIKeys(from:)`, only onto a value whose five required values are that
Info.plist's own. Pinned by `HostedUIConfigurationSourceTests` and `CognitoHostedUISettingsTests`.

The hermetic UI-test configuration overlay copies only five synthetic required values, which are
not the Info.plist's, so a hermetic launch is always email-only, whatever the build carries
(`HostedUIConfigurationSourceTests.otherServicesStayEmailOnly`).

## Cognito: iOS app client

These are owner-only steps in the Cognito console, on the iOS app client (`COGNITO_CLIENT_ID`).

1. Set up the Apple identity provider: Services ID, Team ID, Key ID and private key. This is
   the same `SignInWithApple` provider the web app uses.
2. Set up the Google identity provider with its OAuth client. This is the same `Google`
   provider the web app uses.
3. On the iOS app client, enable these **identity providers**: `SignInWithApple`, `Google`,
   and keep Cognito user pool.
4. Add this **allowed callback URL**, exactly: `chapterflow://auth/callback`
5. Add this **allowed sign-out URL**, exactly: `chapterflow://auth/signout`
6. Enable the **authorization code grant**.
7. Enable these **OpenID Connect scopes**: `openid`, `email`, `profile`. They match the web
   sign-in (`app/auth/login/route.ts`).

The app uses the pool's hosted-UI domain, `COGNITO_DOMAIN`, which already flows through
`AppConfig.cognitoDomain`. Both redirect URIs are captured by `ASWebAuthenticationSession`, so
no new URL type is needed. They must match Cognito's allowed lists character for character.

## Build configuration

Set the values in your own `Secrets.xcconfig` (gitignored). Never put them in
`Secrets.example.xcconfig`, which keeps all four empty. For example, the owner's `Secrets.xcconfig`:

```
// Cognito hosted UI. Leave a key empty to keep the app email-only.
COGNITO_FEDERATED_PROVIDERS = SignInWithApple Google
COGNITO_SIGN_IN_REDIRECT_URI = chapterflow:/$()/auth/callback
COGNITO_SIGN_OUT_REDIRECT_URI = chapterflow:/$()/auth/signout
COGNITO_OAUTH_SCOPES = openid email profile
```

`Config/Info.plist` already carries, beside `CognitoDomain`:

```xml
<key>CognitoFederatedProviders</key>
<string>$(COGNITO_FEDERATED_PROVIDERS)</string>
<key>CognitoSignInRedirectURI</key>
<string>$(COGNITO_SIGN_IN_REDIRECT_URI)</string>
<key>CognitoSignOutRedirectURI</key>
<string>$(COGNITO_SIGN_OUT_REDIRECT_URI)</string>
<key>CognitoOAuthScopes</key>
<string>$(COGNITO_OAUTH_SCOPES)</string>
```

Nothing else needs wiring for the keys to reach `AuthService`: it reads them from the same
Info.plist (see "What the gate checks"). If a later wave makes `AppConfig.validate()` carry the four
keys itself, the restore becomes a no-op (a value that carries its own keys keeps them) and can be
removed with its tests.

Providers and scopes are separated by spaces or commas. An empty or absent key means "not
configured", never an error: these keys are not required values, so they do not reach the
configuration-failure screen.

## Sign in with Apple entitlement

Do not add `com.apple.developer.applesignin` (OD-38). Apple sign-in runs on the web inside
`ASWebAuthenticationSession`, through Cognito, and that flow does not use the entitlement. The
app draws its own button rather than `SignInWithAppleButton`, which starts the native request.
`FederatedProviderAvailabilityTests.appleSignInEntitlementStaysAbsent` fails if the entitlement
appears in `Config/ChapterFlow.entitlements`.

## Web sessions

The hosted UI runs in a private web session (`preferPrivateSession: true`). Amplify then skips
its Cognito logout sheet at sign-out, so a sign-out never waits on a web page the reader could
dismiss. The cost is that the reader enters their Apple or Google credentials on each sign-in,
because the session does not share Safari's cookies.

## After setup

1. The owner sets the four values (see "Build configuration") and registers both redirect URIs
   (steps 4 and 5 of "Cognito: iOS app client").
2. The W9 device pass signs in with Apple and with Google, relaunches, signs out, and confirms
   each provider lands in the same account as the web (the same Cognito `sub`).
3. W7-APPSTORE-PACKAGE records in the review notes which case shipped.

## Email-only fallback

If the provider setup is not done by W8, the app ships email-only, with Google hidden as well
(OD-12, OD-38). Guideline 4.8 does not apply to that build. Text W7-APPSTORE-PACKAGE can reuse
in the review notes:

> ChapterFlow offers email and password sign-in only in this version. It does not offer any
> third-party or social sign-in, so Guideline 4.8 does not apply to this build.
