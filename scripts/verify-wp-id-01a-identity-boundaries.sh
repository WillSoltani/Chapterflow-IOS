#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
failures=0

# Every clause below searches with ripgrep. Without it a clause would report on
# a search that never ran, so stop before the first clause prints anything.
if ! command -v rg >/dev/null 2>&1; then
  echo "error: required command not found: rg (ripgrep); no identity-boundary clause was checked" >&2
  exit 69
fi

# rg exits 0 when it matches, 1 when it finds nothing, and 2 or more when the
# search itself failed (unreadable or missing path, bad pattern). A failed
# search is reported as a failure of its clause, never as "no match".
reject_pattern() {
  local label="$1"
  local pattern="$2"
  shift 2

  local matches status=0
  matches="$(rg -n --glob '*.swift' "$pattern" "$@")" || status=$?
  if (( status > 1 )); then
    echo "ERROR: $label (rg exited $status; the search failed)"
    failures=$((failures + 1))
  elif (( status == 0 )); then
    echo "ERROR: $label"
    echo "$matches"
    failures=$((failures + 1))
  else
    echo "PASS: $label"
  fi
}

require_pattern() {
  local label="$1"
  local pattern="$2"
  shift 2

  # Not `rg -q`: with -q, rg exits 0 on the first match even when another
  # scanned path is missing. `-l` with its output discarded exits 2 on any
  # search error, so a deleted file fails the clause.
  local status=0
  rg -l --glob '*.swift' "$pattern" "$@" > /dev/null || status=$?
  if (( status == 0 )); then
    echo "PASS: $label"
  elif (( status == 1 )); then
    echo "ERROR: $label"
    failures=$((failures + 1))
  else
    echo "ERROR: $label (rg exited $status; the search failed)"
    failures=$((failures + 1))
  fi
}

if [[ -e "$repo_root/Packages/AppFeature/Sources/AppFeature/UserIdBox.swift" ]]; then
  echo "ERROR: mutable UserIdBox identity bridge still exists"
  failures=$((failures + 1))
else
  echo "PASS: mutable UserIdBox identity bridge is absent"
fi

reject_pattern \
  "production code has no UserIdBox references" \
  'UserIdBox' \
  "$repo_root/Packages"

reject_pattern \
  "production repositories have no mutable identity-provider closures" \
  '@Sendable[[:space:]]*\(\)[[:space:]]*->[[:space:]]*String\?' \
  "$repo_root/Packages"

reject_pattern \
  "reader, quiz, and AI code has no anonymous or local identity fallback" \
  '(userId\(\)[[:space:]]*\?\?[[:space:]]*"anon"|userId:[[:space:]]*String[[:space:]]*=[[:space:]]*"local")' \
  "$repo_root/Packages/ReaderFeature" \
  "$repo_root/Packages/QuizFeature" \
  "$repo_root/Packages/AIFeature"

require_pattern \
  "private API clients acquire tokens through immutable account authority" \
  'AccountBoundSessionTokenProvider' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/SessionScope.swift"

require_pattern \
  "root private UI requires the active scope to match current identity" \
  'hasActiveMatchingSessionScope' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/AppRootView.swift"

# Re-anchored by W4-WIDGETS-INTENTS (disclosed): the paywall factories moved
# from AppModel.swift into SessionCoordinator.swift, so this clause had been
# failing on a stale anchor since before wave 4. This require searches
# SessionCoordinator.swift only; the reject below searches both AppModel.swift
# and SessionCoordinator.swift.
require_pattern \
  "paywall factories use the session graph API client" \
  'apiClient:[[:space:]]*graph[.]apiClient' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/SessionCoordinator.swift"

reject_pattern \
  "paywall factories never use a process-mutable API client" \
  'apiClient:[[:space:]]*apiClient' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/AppModel.swift" \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/SessionCoordinator.swift"

reject_pattern \
  "ownerless App Group commands and minutes are never deleted" \
  'removeObject' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/AppModel+AudioControl.swift" \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/AppModel+P89.swift"

reject_pattern \
  "ownerless App Group artifacts are not applied to the active account" \
  '(activeAudioPlayerModel|handle\(deepLink:|SharedStateReader\(\)\.load\(\)|SharedStateWriter\.shared\.publish)' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/AppModel+AudioControl.swift" \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/AppModel+P89.swift"

reject_pattern \
  "account-private audio state is not written to an ownerless App Group key" \
  '[.]set\(' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/AppModel+P89.swift"

reject_pattern \
  "ownerless continue-reading snapshots are not replayed by app intents or quick actions" \
  'SharedStateReader\(\)[.]load\(\)' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/Intents/StartDailyReadingIntent.swift" \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/Intents/StartAudioNarrationIntent.swift" \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/AppModel+P86.swift"

# WP-ID-01B (W4-WIDGETS-INTENTS): the snapshot carries an owner stamp, and a
# widget draws it only when the stamp names the account signed in now. The
# quarantine stays the only fallback.
require_pattern \
  "runtime widget snapshots are read only through the owner rule" \
  'WidgetSnapshotOwnership[.]verdict\(in: defaults\)' \
  "$repo_root/ChapterflowWidgets/WidgetDataReader.swift"

require_pattern \
  "runtime widget snapshots fail closed to the ownerless quarantine" \
  'return [.]ownerlessQuarantined' \
  "$repo_root/ChapterflowWidgets/WidgetDataReader.swift"

# Every production source outside Persistence reads the snapshot through the
# owned load; Persistence's own unchecked load() stays inside the package.
production_roots=("$repo_root/ChapterFlow" "$repo_root/ChapterflowWidgets")
for sources in "$repo_root"/Packages/*/Sources; do
  [[ "$sources" == "$repo_root/Packages/Persistence/Sources" ]] || production_roots+=("$sources")
done
reject_pattern \
  "no production reader outside Persistence loads the snapshot without the owner rule" \
  'SharedStateReader\([^)]*\)[.]load\(\)' \
  "${production_roots[@]}"

require_pattern \
  "the in-app Live Activity reads only the owned snapshot" \
  'SharedStateReader\(\)[.]loadOwned\(\)' \
  "$repo_root/ChapterFlow/LiveActivities/LiveActivityInstaller.swift"

reject_pattern \
  "ownerless Control Widgets are not registered before account binding" \
  '(StartReadingControl\(\)|StartReviewControl\(\)|AudioPlaybackControl\(\))' \
  "$repo_root/ChapterflowWidgets/ChapterflowWidgetsBundle.swift"

reject_pattern \
  "cached external audio and control intents emit no ownerless commands" \
  '[.]set\(' \
  "$repo_root/ChapterflowWidgets/ControlWidgetIntents.swift" \
  "$repo_root/ChapterFlow/LiveActivities/AudioPlaybackIntents.swift"

# W4-WIDGETS-INTENTS (CR2-...-14): the ownerless reading-minute intent was
# deleted (it was discoverable and did nothing), so it is neither declared nor
# used in any production root, and the shortcut provider persists nothing.
reject_pattern \
  "ownerless reading-minute intent is not declared or donated anywhere" \
  '((struct|class|enum)[[:space:]]+LogDailyReadingIntent\b|LogDailyReadingIntent\()' \
  "${production_roots[@]}"

reject_pattern \
  "the App Shortcuts provider and its donation manager persist nothing" \
  '[.]set\(' \
  "$repo_root/ChapterFlow/AppShortcuts/ChapterFlowAppShortcuts.swift" \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/Intents/ChapterFlowShortcutsProvider.swift"

# W4-WIDGETS-INTENTS (CL-106): the app performs no Focus behaviour, so it ships
# no Focus filter whose entry in Settings would claim one.
reject_pattern \
  "no production source declares a Focus filter" \
  '[:,][[:space:]]*SetFocusFilterIntent\b' \
  "${production_roots[@]}"

require_pattern \
  "quarantined widgets show an explicit unavailable state" \
  'WidgetAccountDataUnavailableView\(\)' \
  "$repo_root/ChapterflowWidgets/ContinueReadingWidget.swift" \
  "$repo_root/ChapterflowWidgets/StreakWidget.swift" \
  "$repo_root/ChapterflowWidgets/ProgressRingWidget.swift" \
  "$repo_root/ChapterflowWidgets/NextReviewWidget.swift"

require_pattern \
  "session lifecycle owns reversible audio quiesce" \
  'audioPlayerModel[.]pauseForSessionBoundary\(\)' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/SessionScope.swift"

# Re-anchored by W4-WIDGETS-INTENTS: the account-boundary reloads live in
# SessionCoordinator.clearAccountPresentationState() (they left AppModel.swift
# before wave 4, so these two clauses had been failing on a stale anchor).
require_pattern \
  "account boundaries invalidate cached WidgetKit timelines" \
  'reloadAllTimelines\(\)' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/SessionCoordinator.swift"

require_pattern \
  "account boundaries invalidate cached Control Widget values" \
  'reloadAllControls\(\)' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/SessionCoordinator.swift"

# ENGAGE-02 handoff: a snapshot flush reloads only through the rationed seam,
# never WidgetKit directly (a reload holds XCUI app-idle for about 60 s).
reject_pattern \
  "the snapshot writer never reloads WidgetKit directly" \
  'reloadAllTimelines' \
  "$repo_root/Packages/Persistence/Sources/Persistence/SharedStateWriter.swift"

require_pattern \
  "irreversible scope teardown cancels account-owned review notifications" \
  'ReviewNotificationScheduler[.]shared[.]cancelAll\(\)' \
  "$repo_root/Packages/AppFeature/Sources/AppFeature/SessionScope.swift"

require_pattern \
  "active A must sign out before a B sign-in can begin" \
  'currentIdentity[[:space:]]*==[[:space:]]*nil' \
  "$repo_root/Packages/AuthKit/Sources/AuthKit/SessionManager.swift"

if (( failures > 0 )); then
  exit 1
fi

echo "PASS: WP-ID-01A identity compile boundaries are enforced"
