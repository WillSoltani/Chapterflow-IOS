#!/usr/bin/env bash
#
# WP-IPAD-02 — the iPad UI lane.
#
# ChapterFlow ships TARGETED_DEVICE_FAMILY = "1,2", so the iPad layout is a
# claim the product makes. The committed XCUITest lanes in
# .github/workflows/pr.yml and pr-v2.yml both run on an *iPhone* simulator, so
# nothing in CI exercises that claim. This script is the reproducible iPad
# destination for `ChapterFlowUITests/Journeys/IPadContextJourneyTests.swift`.
#
# It is bounded and fails rather than hangs:
#   * -test-timeouts-enabled YES arms JourneyTestCase.executionTimeAllowance,
#     which is otherwise decoration (see JourneyTestCase's own documentation);
#   * the whole lane is wrapped in a hard wall-clock timeout so a wedged
#     simulator ends the run instead of parking it.
#
# Usage:
#   scripts/ipad-ui-lane.sh                       # default device, all iPad journeys
#   CF_IPAD_DEVICE='iPad mini (A17 Pro)' scripts/ipad-ui-lane.sh
#   scripts/ipad-ui-lane.sh -only-testing:ChapterFlowUITests/IPadContextJourneyTests/testCommandFOpensTheSearchItIsNamedFor
#
set -euo pipefail

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

DEVICE="${CF_IPAD_DEVICE:-iPad Pro 11-inch (M5)}"
# Wall-clock ceiling for the whole lane, in seconds. Four journeys measured at
# roughly 60-90 s each on a warm simulator, plus an incremental build.
LANE_TIMEOUT="${CF_IPAD_LANE_TIMEOUT:-3600}"

UDID="$(xcrun simctl list devices available -j | CF_IPAD_DEVICE_NAME="${DEVICE}" python3 -c '
import os, sys, json
name = os.environ["CF_IPAD_DEVICE_NAME"]
data = json.load(sys.stdin)
for runtime, devices in sorted(data["devices"].items(), reverse=True):
    for device in devices:
        if device.get("isAvailable") and device["name"] == name:
            print(device["udid"])
            raise SystemExit(0)
raise SystemExit(1)
' || true)"

if [ -z "${UDID}" ]; then
  echo "No available simulator named '${DEVICE}'." >&2
  xcrun simctl list devices available >&2
  exit 1
fi

echo "Booting ${DEVICE} (${UDID})"
xcrun simctl boot "${UDID}" 2>/dev/null || true
xcrun simctl bootstatus "${UDID}" -b

TESTS=("$@")
if [ ${#TESTS[@]} -eq 0 ]; then
  TESTS=(-only-testing:ChapterFlowUITests/IPadContextJourneyTests)
fi

# --- Multiwindow: one claim, checked against the built artifact ---------------
#
# The app has exactly one process-wide navigation owner (`AppRouter`, reached
# through the single `AppBootstrapCoordinator` that `ChapterFlowApp` holds in
# `@State`), so every scene of a `WindowGroup` would render the SAME selected
# tab and the SAME per-tab NavigationPaths: two windows would be one window,
# twice. The app therefore does not support multiple scenes, and — since
# `UIApplicationSupportsMultipleScenes` is what tells iPadOS whether to offer
# "New Window" and a second Stage Manager tile — it must not say that it does.
#
# Asserted on the product rather than on the project file, because the value
# that ships is the merged one.
#
# It requires the value to be exactly `false`, and it requires the plist to be
# there to read. A check that returns success because it could not find the
# artifact is a check that reports "not measured" as "passed" — the one failure
# mode this lane exists to remove — and `absent` is not the claim the docs make
# either: docs/ios/IPAD-SUPPORT.md says the app declares NO explicitly, so
# anything other than an explicit `false` fails here.
assert_single_scene_declaration() {
  local app_plist="$1"
  if [ ! -f "${app_plist}" ]; then
    echo "FAIL: cannot check the multiwindow declaration — no built Info.plist at" >&2
    echo "      ${app_plist}" >&2
    echo "      An unread plist is an unrun check, not a passing one." >&2
    exit 1
  fi
  local declared
  declared="$(/usr/libexec/PlistBuddy \
    -c 'Print :UIApplicationSceneManifest:UIApplicationSupportsMultipleScenes' \
    "${app_plist}" 2>/dev/null || echo 'absent')"
  if [ "${declared}" != "false" ]; then
    echo "FAIL: the built app declares UIApplicationSupportsMultipleScenes = ${declared}," >&2
    echo "      and it must declare false: the app has one process-wide navigation" >&2
    echo "      owner, so a second window would mirror and overwrite the first" >&2
    echo "      one's context. See docs/ios/IPAD-SUPPORT.md." >&2
    echo "      Plist: ${app_plist}" >&2
    exit 1
  fi
  echo "Multiwindow declaration: UIApplicationSupportsMultipleScenes = ${declared}"
}

set -o pipefail

# The outer wall-clock bound, implemented here rather than with timeout(1),
# which macOS does not ship: a lane whose bound depends on an absent binary is
# an unbounded lane. The run is backgrounded and reaped at the deadline, so a
# wedged simulator ends the lane with a nonzero status instead of parking it.
xcodebuild test \
  -project ChapterFlow.xcodeproj \
  -scheme ChapterFlow \
  -destination "platform=iOS Simulator,id=${UDID}" \
  "${TESTS[@]}" \
  -parallel-testing-enabled NO \
  -test-timeouts-enabled YES \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  -skipPackagePluginValidation \
  -skipMacroValidation &
LANE_PID=$!

DEADLINE=$(( $(date +%s) + LANE_TIMEOUT ))
while kill -0 "${LANE_PID}" 2>/dev/null; do
  if [ "$(date +%s)" -ge "${DEADLINE}" ]; then
    echo "iPad UI lane exceeded its ${LANE_TIMEOUT}s bound — killing it." >&2
    kill -TERM "${LANE_PID}" 2>/dev/null || true
    sleep 5
    kill -KILL "${LANE_PID}" 2>/dev/null || true
    wait "${LANE_PID}" 2>/dev/null || true
    exit 124
  fi
  sleep 5
done

LANE_STATUS=0
wait "${LANE_PID}" || LANE_STATUS=$?

# Checked after the build so the plist being read is the one this run produced.
BUILT_APP="$(xcodebuild -project ChapterFlow.xcodeproj -scheme ChapterFlow \
  -destination "platform=iOS Simulator,id=${UDID}" -showBuildSettings 2>/dev/null \
  | awk -F' = ' '/ BUILT_PRODUCTS_DIR = /{print $2; exit}')"
assert_single_scene_declaration "${BUILT_APP}/ChapterFlow.app/Info.plist"

exit "${LANE_STATUS}"
