#!/usr/bin/env bash
#
# xcui-concurrency-ratchet.sh — fail when a new compiler warning lands in the
# XCUITest support layer.
#
# ## What this exists to stop
#
# `ChapterFlowUITests` builds with `SWIFT_STRICT_CONCURRENCY = complete` and
# `SWIFT_VERSION = 6.0`, and `XCUIApplication` / `XCUIElement` are main-actor
# isolated in the Xcode 26 SDK. Before WP-XCUI-CONC-01 the target's isolation
# was carried in comments rather than declared, so every `app.…` in the suite
# was a nonisolated read of main-actor state and the build emitted 811 warnings
# in this layer while CI stayed green (CF2-012). A defect cannot be seen in a
# stream of 811 warnings — the volume IS the failure mode — so the layer was
# declared main-actor isolated and this script keeps it at zero.
#
# It is a count-and-compare against a committed baseline, deliberately the same
# shape as `scripts/concurrency-ratchet.sh`. There is no allowlist and no
# per-file suppression: a new warning either gets fixed, or the baseline is
# raised in the same change with the reason in the commit message, where a
# reviewer sees it.
#
# ## Three ways a ratchet lies, and what stops each here
#
#  1. **It counts nothing and passes.** An incremental build over warm
#     DerivedData recompiles nothing, emits no warnings, and reports a proud
#     zero. So this script DELETES the two targets' intermediates before
#     building, and then verifies that every `.swift` file under the watched
#     roots appears in a `SwiftCompile` line of THIS run. A file that was not
#     compiled cannot have been measured, and the lane says so and fails
#     instead of certifying it.
#  2. **It hangs instead of failing.** Every subprocess runs under
#     `run_bounded`, which reaps the phase's whole process group at a
#     wall-clock deadline and returns 124.
#  3. **It measures a narrower thing than it claims.** It counts EVERY warning
#     the compiler emits in the watched roots, not only the actor-isolation
#     ones, so a new deprecation cannot ride in under a concurrency-shaped
#     filter. The actor-isolation subset is reported separately, for diagnosis
#     only — the pass/fail number is the total.
#
# What it does NOT cover, stated so the green is not read as more than it is:
# it compiles for the simulator in Debug for one destination, so a warning that
# only appears in Release, on device, or under another SDK is outside it. It
# does not run a single test — `ChapterFlowUITests` behaviour is the business of
# the UI lane in `.github/workflows/pr-v2.yml`.
#
# Usage:
#   scripts/xcui-concurrency-ratchet.sh            # check against baseline
#   scripts/xcui-concurrency-ratchet.sh --print    # print the current count only
#
# Environment:
#   CF_XCUI_CONC_TIMEOUT       whole-lane wall-clock bound, seconds (default 1800)
#   CF_XCUI_CONC_DERIVED_DATA  reuse a DerivedData dir instead of a temp one
#   CF_XCUI_CONC_LOG           where to write the xcodebuild log
#
set -euo pipefail
# Job control, so each backgrounded phase gets its own process group and the
# reaper can kill the phase's CHILDREN too — otherwise the bound would only
# look like it worked while a wedged xcodebuild kept running.
set -m

cd "$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$PWD"

BASELINE_FILE="scripts/xcui-concurrency-warnings-baseline.txt"

# The support layer this ratchet watches. `ChapterFlow/TestSupport` is in it
# because the stub server and launch seams the suite depends on are compiled
# into the app target, not the test bundle, and a warning there is as much this
# layer's as one in a robot.
WATCHED_ROOTS=(ChapterFlowUITests ChapterFlow/TestSupport)
# The Xcode targets those roots compile into. Their intermediates are removed
# before the build so the sources are really recompiled.
WATCHED_TARGETS=(ChapterFlowUITests ChapterFlow)

LANE_TIMEOUT="${CF_XCUI_CONC_TIMEOUT:-1800}"
LANE_DEADLINE=$(( $(date +%s) + LANE_TIMEOUT ))

WORK_DIR=""
DERIVED_DATA="${CF_XCUI_CONC_DERIVED_DATA:-}"
LOG="${CF_XCUI_CONC_LOG:-}"

cleanup() {
    [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]] && rm -rf "${WORK_DIR}"
    return 0
}
trap cleanup EXIT

if [[ -z "${DERIVED_DATA}" || -z "${LOG}" ]]; then
    WORK_DIR="$(mktemp -d)"
    [[ -z "${DERIVED_DATA}" ]] && DERIVED_DATA="${WORK_DIR}/DerivedData"
    [[ -z "${LOG}" ]] && LOG="${WORK_DIR}/xcodebuild.log"
fi

# Runs "$@" with its own process group, killed at whichever comes first: the
# phase bound or what is left of the whole-lane budget. Returns 124 on a reap,
# so a wedged phase FAILS the lane rather than parking it.
run_bounded() {
    local phase="$1" bound="$2"
    shift 2
    local remaining=$(( LANE_DEADLINE - $(date +%s) ))
    if (( remaining <= 0 )); then
        echo "FAIL: whole-lane budget (${LANE_TIMEOUT}s) spent before ${phase}." >&2
        return 124
    fi
    (( bound > remaining )) && bound="${remaining}"

    "$@" &
    local child=$!
    local waited=0
    while kill -0 "${child}" 2>/dev/null; do
        if (( waited >= bound )); then
            echo "FAIL: ${phase} exceeded its ${bound}s bound; reaping." >&2
            kill -TERM -"${child}" 2>/dev/null || kill -TERM "${child}" 2>/dev/null || true
            sleep 5
            kill -KILL -"${child}" 2>/dev/null || kill -KILL "${child}" 2>/dev/null || true
            wait "${child}" 2>/dev/null || true
            return 124
        fi
        sleep 2
        waited=$(( waited + 2 ))
    done
    wait "${child}"
}

build_for_testing() {
    xcodebuild build-for-testing \
        -project ChapterFlow.xcodeproj \
        -scheme ChapterFlow \
        -destination 'generic/platform=iOS Simulator' \
        -configuration Debug \
        -derivedDataPath "${DERIVED_DATA}" \
        CODE_SIGN_IDENTITY="" \
        CODE_SIGNING_REQUIRED=NO \
        CODE_SIGNING_ALLOWED=NO \
        -skipPackagePluginValidation \
        -skipMacroValidation \
        > "${LOG}" 2>&1
}

# --- Phase 1: force the watched sources to be recompiled ---------------------
#
# Only the watched targets' intermediates go: the packages and the rest of the
# graph stay warm, so a warm rerun is a recompile of ~7k lines rather than of
# the whole world.
for target in "${WATCHED_TARGETS[@]}"; do
    rm -rf "${DERIVED_DATA}"/Build/Intermediates.noindex/ChapterFlow.build/*/"${target}.build" 2>/dev/null || true
done

# --- Phase 2: build ----------------------------------------------------------
BUILD_STATUS=0
run_bounded "build-for-testing" "$(( LANE_TIMEOUT ))" build_for_testing || BUILD_STATUS=$?

if (( BUILD_STATUS != 0 )); then
    echo "FAIL: build-for-testing exited ${BUILD_STATUS}. Last 40 log lines:" >&2
    tail -40 "${LOG}" >&2 || true
    exit 1
fi

# --- Phase 3: refuse a vacuous measurement ------------------------------------
#
# Every path xcodebuild reported compiling in this run.
COMPILED_PATHS="$(
    grep -E '^SwiftCompile [^ ]+ [^ ]+ Compiling' "${LOG}" 2>/dev/null \
        | tr ' ' '\n' \
        | grep -E "^${REPO_ROOT}/.*\.swift$" \
        | sort -u || true
)"

MISSING=0
for root in "${WATCHED_ROOTS[@]}"; do
    while IFS= read -r source; do
        [[ -z "${source}" ]] && continue
        if ! grep -qxF "${REPO_ROOT}/${source}" <<< "${COMPILED_PATHS}"; then
            echo "NOT MEASURED: ${source} was not compiled by this run." >&2
            MISSING=$(( MISSING + 1 ))
        fi
    done < <(cd "${REPO_ROOT}" && find "${root}" -name '*.swift' -type f | sort)
done

if (( MISSING > 0 )); then
    echo "" >&2
    echo "FAIL: ${MISSING} watched source file(s) were not compiled, so this run" >&2
    echo "measured nothing about them. A ratchet that certifies files it did not" >&2
    echo "compile is worse than no ratchet. Either the file is not a member of a" >&2
    echo "target this scheme builds — add it to ChapterFlowUITests, which is the" >&2
    echo "same defect as a test file nothing runs — or the build reused stale" >&2
    echo "intermediates, in which case rerun with a clean DerivedData:" >&2
    echo "  CF_XCUI_CONC_DERIVED_DATA= scripts/xcui-concurrency-ratchet.sh" >&2
    exit 1
fi

# --- Phase 4: count -----------------------------------------------------------
warnings_in_roots() {
    local pattern=""
    for root in "${WATCHED_ROOTS[@]}"; do
        pattern="${pattern}${pattern:+|}${REPO_ROOT}/${root}/"
    done
    grep -E "^(${pattern}).*warning:" "${LOG}" 2>/dev/null | sort -u || true
}

ALL_WARNINGS="$(warnings_in_roots)"
CURRENT="$(printf '%s' "${ALL_WARNINGS}" | grep -c . || true)"
# Diagnosis only. The pass/fail number above is the total, so a warning that is
# not actor-shaped still fails the lane.
ISOLATION="$(printf '%s' "${ALL_WARNINGS}" \
    | grep -cE 'actor-isolated|nonisolated|Sendable|isolation|data race' || true)"

if [[ "${1:-}" == "--print" ]]; then
    echo "${CURRENT}"
    exit 0
fi

if [[ ! -f "${BASELINE_FILE}" ]]; then
    echo "ERROR: baseline file ${BASELINE_FILE} is missing." >&2
    exit 2
fi
BASELINE="$(tr -dc '0-9' < "${BASELINE_FILE}")"

echo "XCUITest support-layer warnings: current=${CURRENT} baseline=${BASELINE}"
echo "  of which actor-isolation shaped: ${ISOLATION}"
echo "  measured over $(printf '%s\n' "${COMPILED_PATHS}" | grep -c . ) compiled file(s) in: ${WATCHED_ROOTS[*]}"

if (( CURRENT > BASELINE )); then
    echo "" >&2
    echo "FAIL: warning count increased from ${BASELINE} to ${CURRENT}." >&2
    printf '%s\n' "${ALL_WARNINGS}" | sed "s|${REPO_ROOT}/||" >&2
    echo "" >&2
    echo "Declare the isolation the SDK already requires — the test cases are" >&2
    echo "@MainActor (see ChapterFlowUITests/ChapterFlowUITests.swift) and the" >&2
    echo "fixture hooks are the async pair — instead of leaving the warning. If a" >&2
    echo "new warning is genuinely justified, raise ${BASELINE_FILE} in the SAME" >&2
    echo "change and say why in the commit message." >&2
    exit 1
fi

if (( CURRENT < BASELINE )); then
    echo "NOTE: count decreased below baseline (${CURRENT} < ${BASELINE})."
    echo "Ratchet the baseline down: echo ${CURRENT} > ${BASELINE_FILE}"
fi

echo "OK: no increase."
