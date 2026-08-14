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
#
# Usage:
#   scripts/accessibility-matrix.sh                     # default settings pass
#   scripts/accessibility-matrix.sh --reduced           # reduce motion/transparency,
#                                                       # increase contrast, dark
#   scripts/accessibility-matrix.sh --repeat 3          # stability: 3 consecutive runs
#   CF_AX_SIMULATOR=<udid> scripts/accessibility-matrix.sh
#   CF_AX_OUTPUT_DIR=<dir> scripts/accessibility-matrix.sh
#
# Output (certificates, logs, xcresults) is written OUTSIDE the checkout —
# default `../<checkout>-lane/accessibility-matrix` — because lane output inside
# the worktree breaks the clean-tree requirement.

set -o pipefail
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 2

REPEAT=1
MODE="defaults"

while [ $# -gt 0 ]; do
  case "$1" in
    --reduced) MODE="reduced"; shift ;;
    --repeat)  REPEAT="${2:-1}"; shift 2 ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

OUTPUT_DIR="${CF_AX_OUTPUT_DIR:-${REPO_ROOT}-lane/accessibility-matrix}"
mkdir -p "$OUTPUT_DIR" || exit 2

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
if ! WORKLIST="$("${REPO_ROOT}/scripts/accessibility-custom-actions.sh")"; then
  echo "FATAL: the custom-action worklist does not describe the source." >&2
  echo "       The matrix will not certify against a stale hand-verification list." >&2
  exit 1
fi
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
SIMULATOR="${CF_AX_SIMULATOR:-}"
if [ -z "$SIMULATOR" ]; then
  SIMULATOR="$(xcrun simctl list devices available -j |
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
')"
fi
if [ -z "$SIMULATOR" ]; then
  echo "FATAL: no available iPhone simulator." >&2
  exit 2
fi

xcrun simctl boot "$SIMULATOR" >/dev/null 2>&1
if ! xcrun simctl bootstatus "$SIMULATOR" -b >/dev/null 2>&1; then
  echo "FATAL: simulator $SIMULATOR did not finish booting." >&2
  exit 2
fi

# ── 3. Environment binding ────────────────────────────────────────────────────
# Every setting is applied AND declared. The matrix reads the device itself and
# fails when the declaration and the device disagree, so a `simctl` command that
# silently did nothing cannot become a line in a certificate.
apply_accessibility_setting() {
  # $1 = defaults key, $2 = 1|0
  xcrun simctl spawn "$SIMULATOR" defaults write com.apple.Accessibility "$1" -int "$2" \
    >/dev/null 2>&1
}

if [ "$MODE" = "reduced" ]; then
  DECLARED="reduce_motion,reduce_transparency,increase_contrast,dark"
  apply_accessibility_setting ReduceMotionEnabled 1
  apply_accessibility_setting EnhancedBackgroundContrastEnabled 1
  apply_accessibility_setting DarkenSystemColors 1
  xcrun simctl ui "$SIMULATOR" increase_contrast enabled >/dev/null 2>&1
  xcrun simctl ui "$SIMULATOR" appearance dark >/dev/null 2>&1
else
  DECLARED=""
  apply_accessibility_setting ReduceMotionEnabled 0
  apply_accessibility_setting EnhancedBackgroundContrastEnabled 0
  apply_accessibility_setting DarkenSystemColors 0
  xcrun simctl ui "$SIMULATOR" increase_contrast disabled >/dev/null 2>&1
  xcrun simctl ui "$SIMULATOR" appearance light >/dev/null 2>&1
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
)
ONLY_TESTING=()
for test in "${MATRIX_TESTS[@]}"; do
  ONLY_TESTING+=("-only-testing:$test")
done

# One certificate per certifying test class: catalog, reading, review. The audio
# class certifies nothing (its surfaces have no in-app entry point — AX-02-F2)
# and the rule self-tests certify the rules rather than a surface.
EXPECTED_CERTIFICATES=3

# Build once, then run the lane from the built products. Repeats are then
# measuring the app's accessibility rather than re-measuring the compiler, and a
# stability check of N runs costs one build instead of N.
BUILD_LOG="${OUTPUT_DIR}/build-for-testing.log"
echo "── building for testing (log ${BUILD_LOG})"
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

overall=0
for run in $(seq 1 "$REPEAT"); do
  stamp="$(date -u +%Y%m%dT%H%M%SZ)"
  log="${OUTPUT_DIR}/matrix-${MODE}-run${run}-${stamp}.log"
  certificate="${OUTPUT_DIR}/certificate-${MODE}-run${run}-${stamp}.txt"

  echo "── accessibility matrix: ${MODE} run ${run}/${REPEAT} @ ${REVISION}"
  echo "   simulator ${SIMULATOR}"
  echo "   log ${log}"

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
    echo "lane status: $([ $status -eq 0 ] && echo PASSED || echo FAILED)"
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
  emitted="$(grep -c '^CF-AX-CERTIFICATE$' "$log")"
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
done

exit $overall
