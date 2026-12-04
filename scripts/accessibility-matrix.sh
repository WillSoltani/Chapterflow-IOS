#!/usr/bin/env bash
#
# accessibility-matrix.sh — the WP-AX-02 accessibility matrix lane.
#
# Runs the revision-bound accessibility certification over Discover, Book Detail,
# Reader, Ask, Quiz, Review and (where reachable) the audio controls, and writes
# a certificate that names the exact commit it certifies.
#
# Why a script and not a bare `xcodebuild test`:
#
#   1. REVISION BINDING. The matrix refuses to certify unless it is handed the
#      exact revision (`CF_AX_MATRIX_REVISION`). A dirty tree is stamped as
#      `<sha>-dirty`, because a certificate for a commit that is not what ran is
#      worse than no certificate.
#   2. ENVIRONMENT BINDING. Reduce Motion, Reduce Transparency, Increase Contrast
#      and Dark appearance are simulator-wide settings, not launch arguments.
#      This script sets them, declares what it set, and the matrix MEASURES the
#      device and fails if the two disagree.
#   3. RE-RUNNABILITY. One entry point, one destination, one set of settings —
#      so "re-run the matrix" is a command rather than a reconstruction.
#   4. IT CANNOT CERTIFY NOTHING, AND NO STEP THAT CAN BLOCK IS UNBOUNDED.
#      Every argument is validated before any expensive work; the lane asserts
#      afterwards that it ran every run it was asked for and that each one
#      certified; and every subprocess that can block on something outside this
#      shell runs under a wall clock that kills it. That set is named exactly
#      under "Wall clocks" below — it is a list, not the word "everything".
#      See scripts/lib/lane-guards.sh.
#
# Usage:
#   scripts/accessibility-matrix.sh                     # default settings pass
#   scripts/accessibility-matrix.sh --reduced           # reduce motion/transparency,
#                                                       # increase contrast, dark
#   scripts/accessibility-matrix.sh --repeat 3          # stability: 3 consecutive runs
#   scripts/accessibility-matrix.sh --repeat=3          # same, one token
#   CF_AX_SIMULATOR=<udid> scripts/accessibility-matrix.sh
#   CF_AX_OUTPUT_DIR=<dir> scripts/accessibility-matrix.sh
#
# `--repeat` requires a whole number of at least 1. A missing, negative, zero or
# unparsable count exits 2 immediately: it used to consume the following option
# as its value, hand that to `seq`, run zero times and exit 0 after a full build.
#
# Wall clocks (seconds, all overridable, all fail rather than hang). This is the
# WHOLE set of bounded steps, and therefore the exact extent of the liveness
# guarantee:
#   CF_AX_WORKLIST_TIMEOUT  the custom-action worklist gate   default 300
#   CF_AX_SIMCTL_TIMEOUT    EVERY `xcrun simctl` call —       default 120
#                           enumerate, boot, bootstatus,
#                           spawn defaults write, ui
#                           (bootstatus uses CF_AX_BOOT_TIMEOUT instead)
#   CF_AX_BOOT_TIMEOUT      simulator bootstatus              default 300
#   CF_AX_BUILD_TIMEOUT     build-for-testing                 default 2400
#   CF_AX_RUN_TIMEOUT       one test run                      default 3600
#
# What is deliberately NOT bounded, and why that is not a hang: `git rev-parse`
# / `git diff` / `git status` (they fail on a held index.lock, they do not wait
# for it), `date`, `mkdir`, the `python3` that picks a device from a string this
# script already captured, and the `grep`/`awk` over a log file that is already
# on disk. None of them talks to CoreSimulator, Xcode or a network, which is
# what "can block" means here.
#
# Output (certificates, logs, xcresults) is written OUTSIDE the checkout —
# default `../<checkout>-lane/accessibility-matrix` — because lane output inside
# the worktree breaks the clean-tree requirement.

set -o pipefail
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 2

# fd 9 is the lane's own stderr, held open separately so that a bound which
# fires inside a step whose output is discarded is still reported. Without it
# `bounded_run … >/dev/null 2>&1` would swallow the very message that turns a
# hang into a failure.
exec 9>&2

LANE_GUARDS="${REPO_ROOT}/scripts/lib/lane-guards.sh"
if [ ! -f "$LANE_GUARDS" ]; then
  echo "FATAL: ${LANE_GUARDS} is missing — the lane will not run unguarded." >&2
  exit 2
fi
# shellcheck source=scripts/lib/lane-guards.sh
. "$LANE_GUARDS"

REPEAT=1
MODE="defaults"

# `--repeat` takes its value from the NEXT argument only when there is one, and
# only when that argument is a count. `shift 2` on a one-element list fails and
# does not shift, so the old parser spun on `--repeat` as the final argument
# forever — silently, at 100 % of a core, with no output and no exit.
while [ $# -gt 0 ]; do
  case "$1" in
    --reduced)
      MODE="reduced"
      shift
      ;;
    --repeat)
      if [ $# -lt 2 ]; then
        echo "FATAL: --repeat needs a count, e.g. --repeat 3." >&2
        exit 2
      fi
      require_repeat_count "$2" || exit 2
      REPEAT="$2"
      shift 2
      ;;
    --repeat=*)
      require_repeat_count "${1#*=}" || exit 2
      REPEAT="${1#*=}"
      shift
      ;;
    -h|--help)
      awk 'NR > 1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "$0"
      exit 0
      ;;
    *)
      echo "unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

# Re-asserted after parsing, so the invariant holds however REPEAT was reached.
require_repeat_count "$REPEAT" || exit 2

WORKLIST_TIMEOUT="${CF_AX_WORKLIST_TIMEOUT:-300}"
SIMCTL_TIMEOUT="${CF_AX_SIMCTL_TIMEOUT:-120}"
BOOT_TIMEOUT="${CF_AX_BOOT_TIMEOUT:-300}"
BUILD_TIMEOUT="${CF_AX_BUILD_TIMEOUT:-2400}"
RUN_TIMEOUT="${CF_AX_RUN_TIMEOUT:-3600}"
require_whole_number "CF_AX_WORKLIST_TIMEOUT" "$WORKLIST_TIMEOUT" 1 || exit 2
require_whole_number "CF_AX_SIMCTL_TIMEOUT" "$SIMCTL_TIMEOUT" 1 || exit 2
require_whole_number "CF_AX_BOOT_TIMEOUT" "$BOOT_TIMEOUT" 1 || exit 2
require_whole_number "CF_AX_BUILD_TIMEOUT" "$BUILD_TIMEOUT" 1 || exit 2
require_whole_number "CF_AX_RUN_TIMEOUT" "$RUN_TIMEOUT" 1 || exit 2

OUTPUT_DIR="${CF_AX_OUTPUT_DIR:-${REPO_ROOT}-lane/accessibility-matrix}"
mkdir -p "$OUTPUT_DIR" || exit 2

# Keep bounded_run's kill sentinel with the rest of the lane output rather than
# in a system temp directory a reaper may empty mid-run.
BOUNDED_RUN_STATE_DIR="$OUTPUT_DIR"
export BOUNDED_RUN_STATE_DIR

# ── 0. The worklist for what the matrix cannot measure ───────────────────────
# Actions offered only through a context menu, a swipe action, an
# `.accessibilityActions` block or a raw gesture contribute no node to any
# capture, so no rule below can fail on one. The doc says so plainly and lists
# them for hand-verification; this gate is what stops that list from drifting
# away from the source. Run first because it costs a second and a stale worklist
# invalidates a claim the certificate makes.
# Its result goes INTO every certificate, for the reason the selectionGroups
# line exists: a certificate that does not mention the worklist reads identically
# whether the gate ran and passed or was never run at all.
#
# Captured through a FILE, never through `$(bounded_run …)`. bounded_run kills
# the child it started, not that child's descendants, and a surviving
# grandchild keeps a command-substitution pipe open — so capturing this way
# would make the substitution outlive the bound and reintroduce the hang. A
# file redirection has no such reader.
WORKLIST_FILE="${OUTPUT_DIR}/worklist.txt"
if ! bounded_run "$WORKLIST_TIMEOUT" "custom-action worklist gate" \
  "${REPO_ROOT}/scripts/accessibility-custom-actions.sh" >"$WORKLIST_FILE"; then
  echo "FATAL: the custom-action worklist does not describe the source, or its" >&2
  echo "       scan exceeded its ${WORKLIST_TIMEOUT}s bound and was killed." >&2
  echo "       The matrix will not certify against a stale hand-verification list." >&2
  echo "       See ${WORKLIST_FILE}." >&2
  exit 1
fi
WORKLIST="$(cat "$WORKLIST_FILE")"
echo "── ${WORKLIST}"

# ── 1. Revision binding ───────────────────────────────────────────────────────
REVISION="$(git rev-parse HEAD 2>/dev/null)" || {
  echo "FATAL: not a git checkout — the matrix cannot name what it certifies." >&2
  exit 2
}
if ! git diff --quiet HEAD 2>/dev/null || [ -n "$(git status --porcelain)" ]; then
  REVISION="${REVISION}-dirty"
fi

# ── 2. Simulator ──────────────────────────────────────────────────────────────
# EVERY `xcrun simctl` call in this script goes through simctl_bounded. The
# ordinary way CoreSimulator fails on a contended multi-simulator machine is a
# wedged CoreSimulatorService, in which simctl blocks rather than returning —
# so an unbounded simctl call is exactly the hang this lane claims it cannot
# have, and there used to be seven of them.
#
# A call that FAILS is still tolerated wherever it was tolerated before: the
# matrix reads the device itself and fails on any disagreement, so a setting
# that silently did not apply is caught downstream by measurement rather than
# by this exit status. A call that is KILLED AT ITS BOUND is different — it
# means CoreSimulator is not answering, and nothing downstream can measure
# that — so it ends the lane here, with a verdict and an exit code.
simctl_bounded() {
  local label="${1-}"
  shift
  bounded_run "$SIMCTL_TIMEOUT" "simctl ${label}" xcrun simctl "$@" >/dev/null 2>&1
  local status=$?
  if [ "$status" -eq 124 ]; then
    echo "FATAL: simctl ${label} exceeded its ${SIMCTL_TIMEOUT}s bound and was killed." >&9
    echo "       CoreSimulator is not answering. The lane fails here rather than" >&9
    echo "       waiting forever with no verdict, no certificate and no exit code." >&9
    echo "       Raise CF_AX_SIMCTL_TIMEOUT only if the bound is genuinely too" >&9
    echo "       tight; a wedged CoreSimulatorService is not fixed by waiting." >&9
    exit 2
  fi
  return "$status"
}

SIMULATOR="${CF_AX_SIMULATOR:-}"
if [ -z "$SIMULATOR" ]; then
  # Enumeration is the FIRST simctl call the lane makes, so until it was bounded
  # the lane could hang before any bound existed at all. It needs its output, so
  # it uses bounded_run directly rather than simctl_bounded (which discards it)
  # — into a FILE, for the reason given at the worklist gate above: a
  # command-substitution pipe can be held open by a grandchild the kill did not
  # reach, which would make the capture outlive the bound.
  DEVICES_FILE="${OUTPUT_DIR}/simctl-devices.json"
  if ! bounded_run "$SIMCTL_TIMEOUT" "simctl list devices" \
    xcrun simctl list devices available -j >"$DEVICES_FILE"; then
    echo "FATAL: enumerating simulators failed, or exceeded its ${SIMCTL_TIMEOUT}s bound." >&2
    exit 2
  fi
  SIMULATOR="$(
    python3 -c '
import json, sys
payload = json.load(sys.stdin)
best = None
for runtime, devices in payload["devices"].items():
    if "iOS" not in runtime:
        continue
    for device in devices:
        if not device.get("isAvailable"):
            continue
        if not device["name"].startswith("iPhone"):
            continue
        if device["state"] == "Booted":
            best = device["udid"]
            break
        best = best or device["udid"]
print(best or "")
' <"$DEVICES_FILE"
  )"
fi
if [ -z "$SIMULATOR" ]; then
  echo "FATAL: no available iPhone simulator." >&2
  exit 2
fi

# The boot REQUEST returns non-zero when the device is already booted, which is
# not an error here — but it blocks like any other simctl call, so its status is
# ignored while its wall clock is not.
simctl_bounded "boot" boot "$SIMULATOR"
# `bootstatus -b` waits until booted, with no bound of its own: a wedged
# simulator is otherwise an unbounded wait inside a gate that must fail instead.
# It gets CF_AX_BOOT_TIMEOUT rather than CF_AX_SIMCTL_TIMEOUT because waiting is
# what it is for.
if ! bounded_run "$BOOT_TIMEOUT" "simulator boot" \
  xcrun simctl bootstatus "$SIMULATOR" -b >/dev/null 2>&1; then
  echo "FATAL: simulator $SIMULATOR did not finish booting within ${BOOT_TIMEOUT}s." >&2
  exit 2
fi

# ── 3. Environment binding ────────────────────────────────────────────────────
# Every setting is applied AND declared. The matrix reads the device itself and
# fails when the declaration and the device disagree, so a `simctl` command that
# silently did nothing cannot become a line in a certificate.
apply_accessibility_setting() {
  # $1 = defaults key, $2 = 1|0. `simctl spawn` runs a process ON the device and
  # is the single most likely call here to block on a wedged CoreSimulator.
  simctl_bounded "spawn defaults write $1" \
    spawn "$SIMULATOR" defaults write com.apple.Accessibility "$1" -int "$2"
}

if [ "$MODE" = "reduced" ]; then
  DECLARED="reduce_motion,reduce_transparency,increase_contrast,dark"
  apply_accessibility_setting ReduceMotionEnabled 1
  apply_accessibility_setting EnhancedBackgroundContrastEnabled 1
  apply_accessibility_setting DarkenSystemColors 1
  simctl_bounded "ui increase_contrast enabled" ui "$SIMULATOR" increase_contrast enabled
  simctl_bounded "ui appearance dark" ui "$SIMULATOR" appearance dark
else
  DECLARED=""
  apply_accessibility_setting ReduceMotionEnabled 0
  apply_accessibility_setting EnhancedBackgroundContrastEnabled 0
  apply_accessibility_setting DarkenSystemColors 0
  simctl_bounded "ui increase_contrast disabled" ui "$SIMULATOR" increase_contrast disabled
  simctl_bounded "ui appearance light" ui "$SIMULATOR" appearance light
fi

# ── 4. The lane ───────────────────────────────────────────────────────────────
DERIVED_DATA="${CF_AX_DERIVED_DATA:-${OUTPUT_DIR}/dd}"
MATRIX_TESTS=(
  ChapterFlowUITests/AccessibilityRuleSelfTests
  ChapterFlowUITests/AccessibilityExactnessSelfTests
  ChapterFlowUITests/AccessibilityCatalogMatrixTests
  ChapterFlowUITests/AccessibilityReadingMatrixTests
  ChapterFlowUITests/AccessibilityReviewMatrixTests
  ChapterFlowUITests/AccessibilityAudioMatrixTests
  ChapterFlowUITests/AccessibilityAccountMatrixTests
  ChapterFlowUITests/AccessibilitySignedOutMatrixTests
  ChapterFlowUITests/AccessibilityFirstRunMatrixTests
  ChapterFlowUITests/AccessibilityVerifyMatrixTests
  ChapterFlowUITests/AccessibilityNotificationsMatrixTests
)
ONLY_TESTING=()
for test in "${MATRIX_TESTS[@]}"; do
  ONLY_TESTING+=("-only-testing:$test")
done

# One certificate per certifying test class: catalog, reading, review and audio
# (the audio surfaces gained their in-app entry point with the wave-1 CL-021
# wiring, closing AX-02-F2's cause), then account (Settings, Paywall, Profile,
# pairing consent), signed-out (Welcome, Log In), first run (Onboarding's first
# screen, the agreement, the interests step), verify and notifications
# (W7-A11Y-REACH, CL-060 and V5-30); the rule self-tests certify the rules rather
# than a surface.
EXPECTED_CERTIFICATES=9

# Build once, then run the lane from the built products. Repeats are then
# measuring the app's accessibility rather than re-measuring the compiler, and a
# stability check of N runs costs one build instead of N.
BUILD_LOG="${OUTPUT_DIR}/build-for-testing.log"
echo "── building for testing (bound ${BUILD_TIMEOUT}s, log ${BUILD_LOG})"
bounded_run "$BUILD_TIMEOUT" "build-for-testing" \
  xcodebuild build-for-testing \
    -project ChapterFlow.xcodeproj \
    -scheme ChapterFlow \
    -destination "platform=iOS Simulator,id=${SIMULATOR}" \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGN_IDENTITY='' \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    -skipPackagePluginValidation \
    -skipMacroValidation \
    >"$BUILD_LOG" 2>&1 || {
      echo "FATAL: build-for-testing failed — see ${BUILD_LOG}" >&2
      exit 1
    }

# Counted, not assumed. The old loop header expanded the repeat count through
# `seq`, and BSD seq counts DOWN when the last value is below the first (asking
# it for 1 to 0 prints "1 0") and errors to an EMPTY list on anything it cannot
# parse — so the number of runs was whatever seq made of the argument rather
# than the number asked for, and an empty list is a lane that exits 0 having
# certified nothing.
overall=0
runs_completed=0
certificates_seen=0
run=1
while [ "$run" -le "$REPEAT" ]; do
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  log="${OUTPUT_DIR}/matrix-${MODE}-run${run}-${stamp}.log"
  certificate="${OUTPUT_DIR}/certificate-${MODE}-run${run}-${stamp}.txt"

  echo "── accessibility matrix: ${MODE} run ${run}/${REPEAT} @ ${REVISION}"
  echo "   simulator ${SIMULATOR}"
  echo "   log ${log}"

  # `-test-timeouts-enabled YES` bounds an individual test; nothing bounds the
  # invocation around them, so the run gets a wall clock of its own.
  bounded_run "$RUN_TIMEOUT" "matrix ${MODE} run ${run}/${REPEAT}" \
    env \
      TEST_RUNNER_CF_AX_MATRIX_REVISION="$REVISION" \
      TEST_RUNNER_CF_AX_MATRIX_ENVIRONMENT="$DECLARED" \
      xcodebuild test-without-building \
        -project ChapterFlow.xcodeproj \
        -scheme ChapterFlow \
        -destination "platform=iOS Simulator,id=${SIMULATOR}" \
        -derivedDataPath "$DERIVED_DATA" \
        "${ONLY_TESTING[@]}" \
        -parallel-testing-enabled NO \
        -test-timeouts-enabled YES \
        CODE_SIGN_IDENTITY='' \
        CODE_SIGNING_REQUIRED=NO \
        CODE_SIGNING_ALLOWED=NO \
        -skipPackagePluginValidation \
        -skipMacroValidation \
        >"$log" 2>&1
  status=$?

  {
    echo "ChapterFlow accessibility matrix (WP-AX-02)"
    echo "revision:    ${REVISION}"
    echo "mode:        ${MODE}"
    echo "declared:    ${DECLARED:-device-defaults}"
    echo "simulator:   ${SIMULATOR}"
    echo "worklist:    ${WORKLIST} — the actions no rule below can see are"
    echo "             hand-verified; this line says only that the list of them"
    echo "             still describes the source (docs/ACCESSIBILITY-MATRIX.md)"
    echo "run:         ${run}/${REPEAT} at ${stamp}"
    echo "bounds:      worklist ${WORKLIST_TIMEOUT}s, simctl ${SIMCTL_TIMEOUT}s (every call),"
    echo "             boot ${BOOT_TIMEOUT}s, build ${BUILD_TIMEOUT}s, run ${RUN_TIMEOUT}s —"
    echo "             that list is the WHOLE set of bounded steps, and a step that"
    echo "             exceeds its bound is killed and fails the lane, so this"
    echo "             certificate cannot be the one a hang never wrote. Local git,"
    echo "             date, mkdir, python3 and log grep/awk are not bounded: none"
    echo "             of them talks to CoreSimulator, Xcode or a network"
    echo "lane status: $([ $status -eq 0 ] && echo PASSED || echo FAILED)$([ $status -eq 124 ] && echo ' (killed at its bound)')"
    echo
    awk '/^CF-AX-CERTIFICATE$/,/^$/' "$log"
    echo
    echo "-- test results --"
    grep -E "^Test (Case|Suite) .*(passed|failed|skipped)" "$log" | tail -40
  } >"$certificate"

  # A green lane that certified nothing is the failure mode this whole package
  # exists to prevent. The matrix skips itself when it is not told which revision
  # it is certifying (so the generic UI-test lane stays green), which means a
  # binding that failed to propagate HERE would otherwise look like success.
  emitted="$(grep -c '^CF-AX-CERTIFICATE$' "$log" | tr -d ' ')"
  case "$emitted" in '' | *[!0-9]*) emitted=0 ;; esac
  certificates_seen=$((certificates_seen + emitted))
  runs_completed=$((runs_completed + 1))
  if [ "$emitted" -lt "$EXPECTED_CERTIFICATES" ]; then
    echo "   FATAL: expected ${EXPECTED_CERTIFICATES} certificates, got ${emitted}." >&2
    echo "   The matrix did not certify. Check that TEST_RUNNER_CF_AX_MATRIX_REVISION" >&2
    echo "   reached the test runner; see ${log}." >&2
    printf '\nLANE ERROR: %s of %s certificates emitted — nothing was certified.\n' \
      "$emitted" "$EXPECTED_CERTIFICATES" >>"$certificate"
    overall=1
  fi

  echo "   certificate ${certificate} (${emitted}/${EXPECTED_CERTIFICATES} certificates)"
  [ $status -eq 0 ] || overall=$status
  run=$((run + 1))
done

# The post-condition, asserted rather than assumed: every requested run happened
# and every one of them certified. Without this the only thing standing between
# a zero-run lane and `exit 0` is the loop header, and the loop header was
# exactly what failed — `--repeat --reduced` built the whole app, ran nothing and
# exited 0 with the tree green.
if ! assert_lane_certified \
  "$runs_completed" "$REPEAT" "$certificates_seen" "$EXPECTED_CERTIFICATES"; then
  echo "   The lane is NOT a pass: ${certificates_seen} certificate(s) over" >&2
  echo "   ${runs_completed} of ${REPEAT} run(s). See ${OUTPUT_DIR}." >&2
  [ "$overall" -ne 0 ] || overall=1
fi

echo "── ${runs_completed}/${REPEAT} run(s), ${certificates_seen} certificate(s), exit ${overall}"
exit $overall
