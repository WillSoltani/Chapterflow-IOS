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
# ## A lane is a claim, so this one is built so it cannot lie
#
# Three ways a lane lies, and what stops each here:
#
#  1. **It hangs instead of failing.** EVERY subprocess this script starts runs
#     under `run_bounded`, which reaps the phase's whole process group at a
#     wall-clock deadline and returns 124. That covers the simulator lookup, the
#     boot, the boot-status wait, the bundle-identifier read, the uninstalls,
#     the test run, the build-settings read and the plist read — not just
#     `xcodebuild test`, which was the only bounded phase before. The per-phase
#     bounds are additionally clamped by the remaining whole-lane budget, so the
#     phases cannot sum past `CF_IPAD_LANE_TIMEOUT`.
#  2. **It exits 0 having certified nothing.** Every journey in the file skips
#     when the destination is not an iPad, so an iPhone destination would run
#     nine tests, skip nine, and exit 0 — a green lane that measured no iPad.
#     The destination is therefore required to be an iPad *before* anything is
#     built, and the run is required to have EXECUTED tests afterwards.
#  3. **It certifies less than the document says it does.** A default run must
#     execute `REQUIRED_EXECUTED_TESTS` — exactly the iPad rows of the "What the
#     lane enforces today" table in docs/ios/IPAD-SUPPORT.md. Delete one, or let
#     one start skipping, and the lane fails instead of quietly narrowing. That
#     guard reads what the RUNNER executed, so it is only as fresh as the runner
#     installed on the simulator — which is why this script now uninstalls the
#     app and the XCTest runner itself (phase 3) instead of leaving the freshness
#     discipline to whoever remembers to type it.
#
# What bounds each guarantee is named next to it, because a bounded guarantee
# reported as a complete one is the defect this lane exists to remove. In
# particular: this lane covers ONE simulated device (`CF_IPAD_DEVICE`, default
# iPad Pro 11-inch (M5)), full-screen and starting portrait (its rotation
# journeys turn the device through XCUIDevice; it cannot drive Split View, Slide
# Over or Stage Manager), and the tests it requires are the ones named below and
# no others. A default run is several passes over one build: the key-pressing
# journeys each run in a fresh simulator boot (KEY_PRESSING_TESTS says why).
#
# Usage:
#   scripts/ipad-ui-lane.sh                       # default device, all iPad journeys
#   CF_IPAD_DEVICE='iPad mini (A17 Pro)' scripts/ipad-ui-lane.sh
#   scripts/ipad-ui-lane.sh -only-testing:ChapterFlowUITests/IPadContextJourneyTests/testCommandFOpensTheSearchItIsNamedFor
#
# Environment:
#   CF_IPAD_DEVICE           simulator name (default: iPad Pro 11-inch (M5))
#   CF_IPAD_LANE_TIMEOUT     whole-lane wall-clock bound, seconds (default 3600)
#   CF_IPAD_BOOT_TIMEOUT     bound for boot + bootstatus, seconds (default 300)
#   CF_IPAD_LOOKUP_TIMEOUT   bound for the simctl device lookup (default 120)
#   CF_IPAD_UNINSTALL_TIMEOUT bound for reading a bundle id, and for each
#                            uninstall-and-verify (default 120)
#   CF_IPAD_SETTINGS_TIMEOUT bound for -showBuildSettings + PlistBuddy (default 300)
#   CF_IPAD_LOG              where to write the xcodebuild log (default: a temp
#                            dir removed on exit)
#   CF_IPAD_RESULT_DIR       when set, each `xcodebuild test` pass writes its own
#                            result bundle in this directory (one name per
#                            pass); when unset or empty, no result bundle is
#                            requested
#
set -euo pipefail

# Job control, so every backgrounded phase gets its own process group and the
# reaper below can kill the phase's CHILDREN too. Without it, killing the
# subshell leaves the wedged `xcrun` or `xcodebuild` running and the lane's
# bound would only look like it worked.
set -m

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

DEVICE="${CF_IPAD_DEVICE:-iPad Pro 11-inch (M5)}"
# Wall-clock ceiling for the WHOLE lane, in seconds. Four journeys measured at
# roughly 60-90 s each on a warm simulator, plus an incremental build.
LANE_TIMEOUT="${CF_IPAD_LANE_TIMEOUT:-3600}"
BOOT_TIMEOUT="${CF_IPAD_BOOT_TIMEOUT:-300}"
LOOKUP_TIMEOUT="${CF_IPAD_LOOKUP_TIMEOUT:-120}"
UNINSTALL_TIMEOUT="${CF_IPAD_UNINSTALL_TIMEOUT:-120}"
SETTINGS_TIMEOUT="${CF_IPAD_SETTINGS_TIMEOUT:-300}"

LANE_DEADLINE=$(( $(date +%s) + LANE_TIMEOUT ))

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cf-ipad-lane.XXXXXX")"
LOG="${CF_IPAD_LOG:-${WORK_DIR}/xcodebuild.log}"
RESULT_DIR="${CF_IPAD_RESULT_DIR:-}"
cleanup() { rm -rf "${WORK_DIR}"; }
trap cleanup EXIT

# --- The bound every phase runs under ----------------------------------------
#
# Implemented here rather than with timeout(1), which macOS does not ship: a
# lane whose bound depends on an absent binary is an unbounded lane.
#
# The phase is backgrounded (so it is its own process group, see `set -m`) and
# reaped at the deadline with TERM then KILL delivered to the GROUP, so a wedged
# `xcrun` ends the phase with a nonzero status instead of parking it. Returns
# 124 on expiry — never 0, and never "still running".
#
# Bound by wall clock only. It cannot tell a slow phase from a wedged one; a
# phase that would have finished at deadline + 1 s is killed and reported as a
# failure, which is the safe direction for a gate.
run_bounded() {
  local seconds="$1" phase="$2"
  shift 2

  local remaining=$(( LANE_DEADLINE - $(date +%s) ))
  if [ "${remaining}" -le 0 ]; then
    echo "FAIL: the lane's ${LANE_TIMEOUT}s budget was spent before '${phase}' started." >&2
    return 124
  fi
  # Never let a phase outlive the whole lane's budget.
  if [ "${seconds}" -gt "${remaining}" ]; then seconds="${remaining}"; fi

  "$@" &
  local pid=$!
  local deadline=$(( $(date +%s) + seconds ))

  while kill -0 "${pid}" 2>/dev/null; do
    if [ "$(date +%s)" -ge "${deadline}" ]; then
      echo "FAIL: '${phase}' exceeded its ${seconds}s bound — killing its process group." >&2
      kill -TERM -"${pid}" 2>/dev/null || kill -TERM "${pid}" 2>/dev/null || true
      local grace=$(( $(date +%s) + 10 ))
      while kill -0 "${pid}" 2>/dev/null && [ "$(date +%s)" -lt "${grace}" ]; do sleep 1; done
      kill -KILL -"${pid}" 2>/dev/null || kill -KILL "${pid}" 2>/dev/null || true
      wait "${pid}" 2>/dev/null || true
      return 124
    fi
    sleep 1
  done

  local status=0
  wait "${pid}" || status=$?
  return "${status}"
}

# --- Phase 0: which revision is this run about -------------------------------
#
# A lane result is a statement about a REVISION, and this package has already
# published one that was not: measurements taken hours before the commit that
# changed the sources they were cited for. A log that does not name the revision
# it ran on cannot be checked against a commit time by the next reader, so it
# can be re-cited forever.
#
# So the log says it, at the start and again at the end, and the two have to
# match: a lane whose sources moved under it (a checkout, an edit, another
# session's commit) measured neither revision cleanly and says so instead of
# reporting the later one. A dirty tree is reported too — that run certifies no
# commit at all, because what it measured is not in one.
#
# What this does NOT do: it cannot tell whether the BUILD it ran came from those
# sources. That is the freshness problem, and phase 3 is what addresses it.
revision_fingerprint() {
  printf '%s %s\n' \
    "$(git rev-parse HEAD 2>/dev/null || echo unknown)" \
    "$(git status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
}

REVISION_STATUS=0
run_bounded 60 "revision fingerprint" revision_fingerprint \
  > "${WORK_DIR}/revision-start.txt" || REVISION_STATUS=$?
REVISION_START="$(sed -n 1p "${WORK_DIR}/revision-start.txt" 2>/dev/null || true)"
if [ "${REVISION_STATUS}" -ne 0 ] || [ -z "${REVISION_START}" ]; then
  echo "FAIL: could not read the revision this run is about (exit ${REVISION_STATUS})." >&2
  echo "      A result that cannot name its revision cannot certify one." >&2
  exit 1
fi
REVISION_HEAD="${REVISION_START% *}"
REVISION_DIRTY="${REVISION_START##* }"

echo "Revision under test: ${REVISION_HEAD}"
echo "  committed:         $(git show -s --format=%cI "${REVISION_HEAD}" 2>/dev/null || echo unknown)"
echo "  lane started:      $(date -u +%Y-%m-%dT%H:%M:%SZ)"
if [ "${REVISION_DIRTY}" != "0" ]; then
  echo "  WARNING: ${REVISION_DIRTY} modified path(s) in the working tree. This run"
  echo "           measures those modifications, so it certifies NO commit."
fi

# --- Phase 1: which simulator, and is it even an iPad ------------------------

lookup_device() {
  xcrun simctl list devices available -j | CF_IPAD_DEVICE_NAME="${DEVICE}" python3 -c '
import os, sys, json
name = os.environ["CF_IPAD_DEVICE_NAME"]
data = json.load(sys.stdin)
for runtime, devices in sorted(data["devices"].items(), reverse=True):
    for device in devices:
        if device.get("isAvailable") and device["name"] == name:
            print(device["udid"])
            print(device.get("deviceTypeIdentifier", ""))
            raise SystemExit(0)
raise SystemExit(1)
'
}

LOOKUP_OUT="${WORK_DIR}/device.txt"
LOOKUP_STATUS=0
run_bounded "${LOOKUP_TIMEOUT}" "simulator lookup" lookup_device > "${LOOKUP_OUT}" || LOOKUP_STATUS=$?
if [ "${LOOKUP_STATUS}" -eq 124 ]; then
  echo "FAIL: the simulator lookup did not answer within its ${LOOKUP_TIMEOUT}s bound." >&2
  echo "      Whether '${DEVICE}' exists is UNKNOWN, not absent — CoreSimulator" >&2
  echo "      did not reply. This is a wedged host, not a missing device." >&2
  exit 124
elif [ "${LOOKUP_STATUS}" -ne 0 ]; then
  echo "No available simulator named '${DEVICE}' (lookup exited ${LOOKUP_STATUS})." >&2
  exit 1
fi
UDID="$(sed -n 1p "${LOOKUP_OUT}")"
DEVICE_TYPE="$(sed -n 2p "${LOOKUP_OUT}")"

if [ -z "${UDID}" ]; then
  echo "No available simulator named '${DEVICE}'." >&2
  exit 1
fi

# Every journey in IPadContextJourneyTests calls `requireIPad()` and SKIPS when
# the destination is not an iPad. A non-iPad destination would therefore build
# the app, run nine tests, skip all nine and exit 0 — the lane's own name would
# be the only iPad in it. Refused here, before anything is built.
case "${DEVICE_TYPE}" in
  *iPad*) ;;
  *)
    echo "FAIL: '${DEVICE}' is not an iPad (device type: ${DEVICE_TYPE:-unknown})." >&2
    echo "      Every journey in IPadContextJourneyTests skips on a non-iPad" >&2
    echo "      destination, so this lane would exit 0 having measured nothing." >&2
    exit 1
    ;;
esac

echo "Booting ${DEVICE} (${UDID}) [${DEVICE_TYPE}]"

# --- Phase 2: boot, bounded --------------------------------------------------
#
# Both of these were unbounded before, and both can wedge: `simctl boot` blocks
# on a CoreSimulator service that has stopped answering, and `bootstatus -b`
# waits for a boot that may never complete. A lane that parks here reports
# nothing at all, which is worse than reporting a failure.

boot_device() { xcrun simctl boot "${UDID}" 2>/dev/null || true; }
BOOT_STATUS=0
run_bounded "${BOOT_TIMEOUT}" "simctl boot" boot_device || BOOT_STATUS=$?
if [ "${BOOT_STATUS}" -ne 0 ]; then
  echo "FAIL: booting ${DEVICE} did not finish within its bound (exit ${BOOT_STATUS})." >&2
  exit "${BOOT_STATUS}"
fi

bootstatus_device() { xcrun simctl bootstatus "${UDID}" -b; }
BOOTSTATUS_STATUS=0
run_bounded "${BOOT_TIMEOUT}" "simctl bootstatus" bootstatus_device || BOOTSTATUS_STATUS=$?
if [ "${BOOTSTATUS_STATUS}" -ne 0 ]; then
  echo "FAIL: ${DEVICE} did not reach a booted state within its bound (exit ${BOOTSTATUS_STATUS})." >&2
  exit "${BOOTSTATUS_STATUS}"
fi

# --- Phase 3: remove the previous install, bounded ---------------------------
#
# Why the lane does this rather than the operator. `xcodebuild` recompiles the
# test sources every run, but it does not always reinstall the XCTest RUNNER on
# the simulator, and the runner is what carries the test bundle. When it goes
# stale the lane runs LAST run's tests and reports them under this revision's
# name — measured: with a required journey renamed and no uninstall, this lane
# reported all three required journeys as executed under a symbol that no longer
# existed in the source, and exited 0. That is failure mode 3 (a lane reporting a
# scope it no longer has) arriving through the back door, so the remedy belongs
# in the lane and under a bound like everything else, not in a doc note.
#
# The identifiers are READ FROM THE PROJECT, not typed here. The note this
# replaces named `com.chapterflow.ios.ChapterFlowUITests.xctrunner`, which is not
# a bundle this project has ever produced (the UI-test target's
# PRODUCT_BUNDLE_IDENTIFIER is `com.chapterflow.ios.uitests`, so the runner is
# `com.chapterflow.ios.uitests.xctrunner`); the command therefore matched zero
# installed apps, exited 0, and was recorded as a completed hygiene step. Reading
# the ids back from `project.pbxproj` means a rename cannot quietly turn this
# into the same no-op — an unreadable or ambiguous id fails the lane here.
#
# What this phase guarantees, exactly: on the device this lane resolved, neither
# bundle is installed when `xcodebuild test` starts. It says which of them it
# actually removed and which were already absent, because "uninstalled nothing"
# and "uninstalled a stale runner" are different facts and only one of them is
# hygiene. It does NOT protect an `xcodebuild test` invoked outside this script,
# and it cannot make a runner fresh mid-run.

read_bundle_identifier() {
  CF_TARGET="$1" python3 - ChapterFlow.xcodeproj/project.pbxproj <<'PY'
import os, re, sys

target = os.environ["CF_TARGET"]
source = open(sys.argv[1], "r", errors="replace").read()

blocks = {
    match.group("uid"): match.group("body")
    for match in re.finditer(
        r"^\t\t(?P<uid>[0-9A-F]{24}) /\*.*?\*/ = \{\n(?P<body>.*?)^\t\t\};$",
        source, re.S | re.M,
    )
}

native = [
    body for body in blocks.values()
    if "isa = PBXNativeTarget;" in body
    and re.search(r"^\t\t\tname = %s;$" % re.escape(target), body, re.M)
]
if len(native) != 1:
    print("FAIL: found %d targets named '%s' in the project." % (len(native), target),
          file=sys.stderr)
    raise SystemExit(1)

listed = re.search(r"buildConfigurationList = ([0-9A-F]{24})", native[0])
if not listed or listed.group(1) not in blocks:
    print("FAIL: no build-configuration list for target '%s'." % target, file=sys.stderr)
    raise SystemExit(1)

configs = re.findall(r"^\t\t\t\t([0-9A-F]{24}) /\*", blocks[listed.group(1)], re.M)
identifiers = set()
for uid in configs:
    found = re.search(r"PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);", blocks.get(uid, ""))
    if found:
        identifiers.add(found.group(1).strip().strip('"'))

if len(identifiers) != 1:
    print("FAIL: target '%s' resolves to %d bundle identifiers (%s) — this lane"
          " cannot say which install to remove."
          % (target, len(identifiers), ", ".join(sorted(identifiers)) or "none"),
          file=sys.stderr)
    raise SystemExit(1)
print(identifiers.pop())
PY
}

# Sets BUNDLE_ID. Deliberately not a command substitution: `exit` inside `$( )`
# leaves only the subshell, and a lane whose failure path returns to the caller
# is a lane that carries on with an empty identifier.
BUNDLE_ID=""
resolve_bundle_identifier() {
  local target="$1" out="${WORK_DIR}/bundle-${1}.txt" status=0
  BUNDLE_ID=""
  run_bounded "${UNINSTALL_TIMEOUT}" "bundle id for ${target}" \
    read_bundle_identifier "${target}" > "${out}" || status=$?
  BUNDLE_ID="$(sed -n 1p "${out}" 2>/dev/null || true)"
  if [ "${status}" -ne 0 ] || [ -z "${BUNDLE_ID}" ]; then
    echo "FAIL: could not read the bundle identifier for target '${target}'" >&2
    echo "      from ChapterFlow.xcodeproj/project.pbxproj (exit ${status})." >&2
    echo "      Without it this lane cannot remove the previous install, and a" >&2
    echo "      run against a possibly-stale runner is not a measurement." >&2
    exit 1
  fi
}

resolve_bundle_identifier ChapterFlow
APP_BUNDLE_ID="${BUNDLE_ID}"
resolve_bundle_identifier ChapterFlowUITests
RUNNER_BUNDLE_ID="${BUNDLE_ID}.xctrunner"

# Uninstalls one bundle and then PROVES it is gone. `simctl uninstall` exits 0
# for a bundle that was never there, so its status alone cannot tell "removed"
# from "matched nothing" — which is exactly how the wrong identifier survived.
purge_bundle() {
  local bundle="$1"
  if xcrun simctl get_app_container "${UDID}" "${bundle}" >/dev/null 2>&1; then
    xcrun simctl uninstall "${UDID}" "${bundle}"
    if xcrun simctl get_app_container "${UDID}" "${bundle}" >/dev/null 2>&1; then
      echo "FAIL: ${bundle} is still installed after uninstalling it." >&2
      return 1
    fi
    echo "  ${bundle}: was installed, removed"
  else
    echo "  ${bundle}: was not installed"
  fi
}

echo "Removing any previous install before the run:"
for BUNDLE in "${APP_BUNDLE_ID}" "${RUNNER_BUNDLE_ID}"; do
  PURGE_STATUS=0
  run_bounded "${UNINSTALL_TIMEOUT}" "uninstall ${BUNDLE}" purge_bundle "${BUNDLE}" \
    || PURGE_STATUS=$?
  if [ "${PURGE_STATUS}" -ne 0 ]; then
    echo "FAIL: could not clear ${BUNDLE} from ${DEVICE} (exit ${PURGE_STATUS})." >&2
    echo "      The runner on the simulator is what carries the test bundle, so a" >&2
    echo "      run started over an install this lane could not remove may report" >&2
    echo "      the PREVIOUS revision's tests under this one's name." >&2
    exit "${PURGE_STATUS}"
  fi
done

TESTS=("$@")
DEFAULT_RUN=0
if [ ${#TESTS[@]} -eq 0 ]; then
  TESTS=(-only-testing:ChapterFlowUITests/IPadContextJourneyTests)
  DEFAULT_RUN=1
fi

# --- What a default run has to have EXECUTED ---------------------------------
#
# Every journey in IPadContextJourneyTests, by name: on an iPad destination none
# of them is gated (W6-IPAD-LIBRARY closed IPAD-KEYCOMMAND-UNPROVEN,
# IPAD-ROTATION-UNDRIVEABLE and IPAD-READER-REFLOW-UNANCHORED), so a default run
# that skips or loses any one of them fails here. These are the iPad rows of the
# "What the lane enforces today" table in docs/ios/IPAD-SUPPORT.md.
#
# This list is the lane's scope, stated. It is NOT "the iPad works": it is these
# journeys plus the multiwindow assertion below, on one simulated device,
# full-screen, starting portrait.
REQUIRED_EXECUTED_TESTS=(
  testTappingACatalogCardOpensBookDetail
  testEveryPrimaryTabIsReachableAtRegularWidth
  testTheKeyboardShortcutHostIsNotInTheAccessibilityTree
  testTheIPadShellComesBackAtRegularWidthAfterRelaunch
  testEveryPrimaryTabIsStillReachableAfterRotation
  testCommandNumberShortcutsReachThePrimaryTabs
  testCommandFOpensTheSearchItIsNamedFor
  testDiscoverOpensFromHomeWithOneTap
  testBookDetailSharesWithOneTap
  testTheReadersMeasuredPositionSurvivesRotation
  testTheReadersMeasuredPositionSurvivesOpeningTheContentsSidebar
  testTheContentsSidebarCanBeClosedAgain
)

# --- The journeys that press a hardware key: one simulator boot each ----------
#
# Measured on iPad Pro 13-inch (M5), iOS 26.5 simulator (W6-IPAD-LIBRARY, probes
# P1-P10 and C1-C3): in one simulator BOOT, only the first app launch that
# presses a key receives key events. After that launch is terminated, backboardd
# resolves `keyboardFocus` to SpringBoard for every later launch, so a later ⌘
# press never reaches the app. A second `xcodebuild test` in the same boot does
# not reset it (C3); a tap, a focused search field with the software keyboard up,
# a rotation, Home and re-activate, and a relaunch from the Home Screen icon do
# not either (C1, C2). A fresh boot does, every time.
#
# So a default run executes these journeys each as the FIRST key-pressing launch
# of its own boot: the main pass skips them, then the simulator is shut down and
# booted again (bounded) before each one runs alone. Nothing about the journey is
# weakened — it still has to see the app act on the press — and every one is
# still in REQUIRED_EXECUTED_TESTS, checked over all passes together.
#
# Bound, stated: this list names the journeys that press keys; it does not read
# their bodies. A new journey that calls `pressCommand` belongs here, or it runs
# in the main pass and fails the way the second one did before this split.
KEY_PRESSING_TESTS=(
  testCommandFOpensTheSearchItIsNamedFor
  testCommandNumberShortcutsReachThePrimaryTabs
)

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
    return 1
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
    return 1
  fi
  echo "Multiwindow declaration: UIApplicationSupportsMultipleScenes = ${declared}"
}

# --- Was the runner even ours ------------------------------------------------
#
# Phase 3 removes the previous install, and that is not enough. Measured
# 2026-08-14: a full iPhone journey run this session started on iPhone 17 Pro
# reported 97 tests including SIX suites that do not exist in this checkout
# (`AccessibilityAudioMatrixTests`, `BootstrapPrecedenceUITests`, …). Another
# session was driving the same simulator and its runner — same bundle id —
# replaced this one's after the purge. Twelve of that run's tests died with
# "Test crashed with signal kill", and every number in it belonged to another
# revision. An uninstall before the run cannot prevent a collision that happens
# after it.
#
# So every test name the log reports has to be declared in THIS checkout's UI
# test sources. One that is not is proof the runner is not ours, and it fails
# the lane rather than being averaged into a result.
#
# Bounds, both real: a foreign runner built from a revision whose test names are
# a subset of ours is invisible here (identical names, different bodies), and
# this checks names, not bodies. It catches the case that was measured, not
# every case.
assert_the_runner_is_this_checkouts() {
  local log="$1"
  python3 - "${log}" <<'PY'
import re, subprocess, sys

log = sys.argv[1]
pattern = re.compile(r"Test [Cc]ase\s+'-\[[\w.]+\s+(?P<test>\w+)\]'")
seen = set()
with open(log, "r", errors="replace") as handle:
    for line in handle:
        match = pattern.search(line)
        if match:
            seen.add(match.group("test"))

if not seen:
    print("FAIL: no test names in the run log — the runner's provenance is UNKNOWN,"
          " which is not the same as verified.", file=sys.stderr)
    raise SystemExit(1)

found = subprocess.run(
    ["grep", "-rhoE", r"func test[A-Za-z0-9_]*", "ChapterFlowUITests"],
    capture_output=True, text=True, check=False,
)
declared = {token for token in found.stdout.split() if token.startswith("test")}
if not declared:
    print("FAIL: found no test declarations under ChapterFlowUITests (grep exited"
          f" {found.returncode}). Without them this check would call every test"
          " foreign, so it refuses to judge instead.", file=sys.stderr)
    raise SystemExit(1)

foreign = sorted(name for name in seen if name not in declared)
if foreign:
    print("FAIL: the run executed tests this checkout does not declare: "
          + ", ".join(foreign) + ".", file=sys.stderr)
    print("      The runner installed on the simulator was not built from these"
          " sources — another session's install, or a stale one. Nothing in this"
          " run is evidence about this revision.", file=sys.stderr)
    raise SystemExit(1)

print(f"Runner provenance: all {len(seen)} test name(s) in this run are declared"
      " in ChapterFlowUITests.")
PY
}

# --- What the run actually executed ------------------------------------------
#
# Reads the outcomes out of the run log rather than trusting the exit status.
# `xcodebuild` exits 0 for a run in which every test skipped, which is exactly
# the shape of "certified nothing", so the exit status alone cannot be the gate.
#
# Bound by what the log can say: it reports the tests xcodebuild announced. If
# the run produced no `Test Case` lines at all — a build failure, a reaped
# hang — that is zero executed tests and it fails here too.
assert_the_run_certified_something() {
  local log="$1" required=""
  if [ "${DEFAULT_RUN}" -eq 1 ]; then
    required="$(printf '%s\n' "${REQUIRED_EXECUTED_TESTS[@]}")"
  fi
  CF_REQUIRED_TESTS="${required}" python3 - "${log}" <<'PY'
import os, re, sys

log = sys.argv[1]
pattern = re.compile(
    r"Test [Cc]ase\s+'-\[[\w.]+\s+(?P<test>\w+)\]'\s+(?P<outcome>passed|failed|skipped)"
)
executed, skipped, failed = set(), set(), set()
try:
    with open(log, "r", errors="replace") as handle:
        for line in handle:
            match = pattern.search(line)
            if not match:
                continue
            name, outcome = match.group("test"), match.group("outcome")
            if outcome == "skipped":
                skipped.add(name)
            else:
                executed.add(name)
                if outcome == "failed":
                    failed.add(name)
except OSError as error:
    print(f"FAIL: cannot read the run log ({error}) — an unread log is an unrun check.",
          file=sys.stderr)
    raise SystemExit(1)

print(f"Executed {len(executed)} test(s), skipped {len(skipped)}, failed {len(failed)}.")
if executed:
    print("  executed: " + ", ".join(sorted(executed)))
if skipped:
    print("  skipped:  " + ", ".join(sorted(skipped)))

if not executed:
    print(
        "FAIL: this run executed ZERO tests"
        f" ({len(skipped)} skipped). A run that certified nothing is not a pass.",
        file=sys.stderr,
    )
    raise SystemExit(1)

required = [name for name in os.environ.get("CF_REQUIRED_TESTS", "").split("\n") if name]
missing = [name for name in required if name not in executed]
if missing:
    print(
        "FAIL: a default run must EXECUTE every journey this lane is documented to"
        " enforce, and these did not run: " + ", ".join(missing) + ".",
        file=sys.stderr,
    )
    print(
        "      They are the iPad rows of the 'What the lane enforces today' table"
        " in docs/ios/IPAD-SUPPORT.md. A lane that quietly stops running one of"
        " them reports a scope it no longer has.",
        file=sys.stderr,
    )
    raise SystemExit(1)
PY
}

# --- Phase 4: the test run, bounded ------------------------------------------
#
# `-test-timeouts-enabled YES` arms each test's `executionTimeAllowance`, which
# is otherwise decoration (see JourneyTestCase's own documentation). That is the
# per-test bound; `run_bounded` is the per-phase one, and they are not
# substitutes — a simulator that never launches the runner starves the first.

# Appends to ${LOG}: a default run has several passes and every check below
# reads all of them.
#
# The first argument names the pass. With CF_IPAD_RESULT_DIR set, the pass
# writes its result bundle as `<pass>.xcresult` in that directory: one path per
# pass, because `xcodebuild` refuses a result bundle path that already exists,
# so a path shared by two passes would fail the second one. Unset, no result
# bundle is requested.
run_ipad_tests() {
  set -o pipefail
  local pass="$1"
  shift
  local bundle=()
  if [ -n "${RESULT_DIR}" ]; then
    bundle=(-resultBundlePath "${RESULT_DIR}/ipad-${pass}.xcresult")
  fi
  xcodebuild test \
    -project ChapterFlow.xcodeproj \
    -scheme ChapterFlow \
    -destination "platform=iOS Simulator,id=${UDID}" \
    "$@" \
    ${bundle[@]+"${bundle[@]}"} \
    -parallel-testing-enabled NO \
    -test-timeouts-enabled YES \
    CODE_SIGN_IDENTITY="" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    -skipPackagePluginValidation \
    -skipMacroValidation 2>&1 | tee -a "${LOG}"
}

# A fresh boot for the next key-pressing journey (see KEY_PRESSING_TESTS).
shutdown_device() { xcrun simctl shutdown "${UDID}" 2>/dev/null || true; }
reboot_for_key_journey() {
  local name="$1" status=0
  echo "Rebooting ${DEVICE} so ${name} is the first key-pressing launch of its boot"
  run_bounded "${BOOT_TIMEOUT}" "simctl shutdown (${name})" shutdown_device || status=$?
  [ "${status}" -eq 0 ] || return "${status}"
  run_bounded "${BOOT_TIMEOUT}" "simctl boot (${name})" boot_device || status=$?
  [ "${status}" -eq 0 ] || return "${status}"
  run_bounded "${BOOT_TIMEOUT}" "simctl bootstatus (${name})" bootstatus_device || status=$?
  return "${status}"
}

: > "${LOG}"
if [ -n "${RESULT_DIR}" ]; then mkdir -p "${RESULT_DIR}"; fi
LANE_STATUS=0
if [ "${DEFAULT_RUN}" -eq 1 ]; then
  CLASS="ChapterFlowUITests/IPadContextJourneyTests"
  MAIN_PASS=("${TESTS[@]}")
  for NAME in "${KEY_PRESSING_TESTS[@]}"; do MAIN_PASS+=("-skip-testing:${CLASS}/${NAME}"); done
  echo "Main pass: every journey except the ${#KEY_PRESSING_TESTS[@]} key-pressing ones"
  run_bounded "${LANE_TIMEOUT}" "xcodebuild test (main pass)" run_ipad_tests main-pass "${MAIN_PASS[@]}" \
    || LANE_STATUS=$?
  for NAME in "${KEY_PRESSING_TESTS[@]}"; do
    [ "${LANE_STATUS}" -eq 124 ] && break
    PASS_STATUS=0
    reboot_for_key_journey "${NAME}" || PASS_STATUS=$?
    if [ "${PASS_STATUS}" -ne 0 ]; then
      echo "FAIL: rebooting ${DEVICE} for ${NAME} did not finish (exit ${PASS_STATUS})." >&2
      LANE_STATUS="${PASS_STATUS}"
      break
    fi
    run_bounded "${LANE_TIMEOUT}" "xcodebuild test (${NAME})" \
      run_ipad_tests "${NAME}" "-only-testing:${CLASS}/${NAME}" || PASS_STATUS=$?
    if [ "${PASS_STATUS}" -ne 0 ] && [ "${LANE_STATUS}" -ne 124 ]; then LANE_STATUS="${PASS_STATUS}"; fi
  done
else
  run_bounded "${LANE_TIMEOUT}" "xcodebuild test" run_ipad_tests tests "${TESTS[@]}" || LANE_STATUS=$?
fi
if [ "${LANE_STATUS}" -eq 124 ]; then
  echo "iPad UI lane exceeded its ${LANE_TIMEOUT}s bound." >&2
fi

# --- Phase 5: the checks that read the built artifact ------------------------
#
# Both were unbounded before. `-showBuildSettings` talks to the same build
# system that may just have wedged, so it is the second most likely place for
# this lane to park.

FAILURES=0

read_built_products_dir() {
  xcodebuild -project ChapterFlow.xcodeproj -scheme ChapterFlow \
    -destination "platform=iOS Simulator,id=${UDID}" -showBuildSettings 2>/dev/null \
    | awk -F' = ' '/ BUILT_PRODUCTS_DIR = /{print $2; exit}'
}

SETTINGS_OUT="${WORK_DIR}/settings.txt"
SETTINGS_STATUS=0
run_bounded "${SETTINGS_TIMEOUT}" "xcodebuild -showBuildSettings" \
  read_built_products_dir > "${SETTINGS_OUT}" || SETTINGS_STATUS=$?
BUILT_APP="$(sed -n 1p "${SETTINGS_OUT}" 2>/dev/null || true)"

if [ "${SETTINGS_STATUS}" -ne 0 ] || [ -z "${BUILT_APP}" ]; then
  echo "FAIL: could not read BUILT_PRODUCTS_DIR (exit ${SETTINGS_STATUS}) — the" >&2
  echo "      multiwindow declaration is therefore UNCHECKED, not passing." >&2
  FAILURES=1
else
  # Checked after the build so the plist being read is the one this run produced.
  run_bounded "${SETTINGS_TIMEOUT}" "multiwindow declaration" \
    assert_single_scene_declaration "${BUILT_APP}/ChapterFlow.app/Info.plist" || FAILURES=1
fi

# Runs even when the test phase failed: "which tests actually ran" is part of
# reading the failure, not a reward for passing.
run_bounded "${SETTINGS_TIMEOUT}" "runner provenance" \
  assert_the_runner_is_this_checkouts "${LOG}" || FAILURES=1
run_bounded "${SETTINGS_TIMEOUT}" "certification check" \
  assert_the_run_certified_something "${LOG}" || FAILURES=1

# --- Phase 6: the revision this run is allowed to be cited for ---------------
#
# Read again, and required to be what it was at the start. A checkout, an edit
# or another session committing mid-run means the build, the test phase and the
# plist read did not all come from one revision, and a number that cannot be
# attributed to a revision is not evidence about one.
REVISION_END_STATUS=0
run_bounded 60 "revision fingerprint (end)" revision_fingerprint \
  > "${WORK_DIR}/revision-end.txt" || REVISION_END_STATUS=$?
REVISION_END="$(sed -n 1p "${WORK_DIR}/revision-end.txt" 2>/dev/null || true)"

echo "  lane finished:     $(date -u +%Y-%m-%dT%H:%M:%SZ)"
if [ "${REVISION_END_STATUS}" -ne 0 ] || [ -z "${REVISION_END}" ]; then
  echo "FAIL: could not re-read the revision at the end of the run (exit" >&2
  echo "      ${REVISION_END_STATUS}) — this result cannot be attributed." >&2
  FAILURES=1
elif [ "${REVISION_END}" != "${REVISION_START}" ]; then
  echo "FAIL: the working tree moved during this run." >&2
  echo "      start: ${REVISION_START}" >&2
  echo "      end:   ${REVISION_END}" >&2
  echo "      (each line is 'HEAD modified-path-count'.) The phases of this run" >&2
  echo "      did not all measure one revision, so it certifies none of them." >&2
  FAILURES=1
elif [ "${REVISION_DIRTY}" != "0" ]; then
  echo "This run measured ${REVISION_HEAD} PLUS ${REVISION_DIRTY} uncommitted path(s):"
  echo "  it certifies no commit. Commit, then re-run, before citing it."
else
  echo "This run certifies ${REVISION_HEAD} (clean tree, unchanged for the whole run)."
fi

if [ "${LANE_STATUS}" -ne 0 ]; then exit "${LANE_STATUS}"; fi
exit "${FAILURES}"
