# Remote kill switches (iOS)

The iOS app can switch off four surfaces without a release (OD-19). It reads the switches from
`featureFlags` in `GET /book/config/ios`. The deployed route builds that object from the Lambda env
`IOS_FEATURE_FLAGS` (`app/app/api/book/config/ios/config-core.ts:81-104`). No backend code change is needed to use a
switch, but a frontend deploy is: see "When a change reaches a device".

## Keys

| Key | Surface | What disappears when the key is `false` |
|---|---|---|
| `ai_tutor` | Ask the Book, Ask history included | Book Detail's Ask toolbar button; the reader's chapter-end Ask and the passage "Ask about this". Ask history opens only from the Ask sheet, so it goes with them. |
| `social` | Reading partners | Profile's Reading Partners row. A `partner` link opens a "not available right now" screen, and a pair-accept link shows a "not available right now" alert instead of the accept sheet. |
| `audio_narration` | Audio narration | Every Listen control: the reader toolbar's Listen and the chapter-end Listen. |
| `shop` | Insight Points and its cosmetics shop | Explicit `false`: Profile's Insight Points row, and with it the balance, the ledger and the shop. Only an explicit `true` draws the cosmetics section, which sells items nothing on iOS applies (OD-35). Key absent or no config held: the row shows the balance and ledger only. |

The key strings are declared once in code, in `Packages/CoreKit/Sources/CoreKit/Config/FeatureFlags.swift`
(`FeatureFlags.Flag`). `FeatureFlagsTests.killSwitchDocumentListsExactlyTheKeys` fails if this table and that
declaration disagree.

## How to set them

```sh
# Kill Ask; every other surface stays on.
IOS_FEATURE_FLAGS='{"ai_tutor":false}'
# Kill the shop and narration.
IOS_FEATURE_FLAGS='{"shop":false,"audio_narration":false}'
```

- **Key absent or `true`:** the surface behaves as it does with no switch. `shop` is the one exception, with three
  states: key absent shows the Insight Points row with balance and ledger only; only an explicit `true` also draws
  the cosmetics section, which sells items nothing on iOS applies (OD-35); explicit `false` removes the row.
- **Key explicitly `false`:** no entry point to the surface is drawn.
- **Bad values are ignored.** The route turns malformed JSON or a non-object into `{}`. It drops entries whose
  value is not a boolean (`config-core.ts:100-102`), so a typo can never kill a surface.
- **No config ever fetched:** all four surfaces are on, and `shop` behaves as if absent: the Insight Points row
  shows the balance and ledger only, with no cosmetics section. That covers a first launch that is offline, or a 503
  `ios_config_unavailable` with no cached config.

## When a change reaches a device

- The value reaches the server only with a deploy. Set the variable in the backend repository's GitHub Environment,
  then run an app-only deploy of the release that is already live. The exact steps and checks are in that
  repository's `docs/ENVIRONMENT.md`, "Using the iOS remote switches". Only then do the points below apply.
- The route answers with `Cache-Control: public, max-age=300` (`route.ts:40-45`).
- The app fetches the config at launch and on every return to the foreground (`AppConfigService.refresh()`).
- The app keeps the last good config for offline launches.
- Book Detail, Profile and every Listen control follow a new value as soon as the app holds it.
- A reader chapter that is already open keeps its Ask entries until the next chapter opens. The reader decides
  Ask when it builds a chapter.

## What a switch never does

- It deletes no data. Downloads, notes, Ask history, partners and points stay where they are, and come back when
  the key is removed.
- It does not stop audio that is already playing. The mini player stays until playback ends.
- It does not gate the App Shortcut or widget "play narration" request. That request goes through the intents
  and audio-control path, which this switch does not touch (known gap).
- It does not stop a book download from also downloading that book's narration.
- It does not change the server. Ask, pairs, narration and the shop routes still answer the web app and older
  builds.
