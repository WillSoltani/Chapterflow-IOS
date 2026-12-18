#!/usr/bin/env bash
#
# perf-budget.sh — run the measured performance budgets and FAIL when one is
# crossed (WP-PERF-01).
#
# A budget nothing enforces is a comment. This lane is the enforcement, in the
# same shape as scripts/concurrency-ratchet.sh and scripts/design-lint.sh: it
# runs the `PerfBudget` suites in the packages whose hot paths were measured,
# and exits non-zero when any budget assertion fails.
#
# Why the budgets are RATIOS and COUNTS, not milliseconds
# -------------------------------------------------------
# This lane runs on developer machines and CI runners of unknown, varying and
# often contended speed. An absolute millisecond ceiling on such a lane is
# either loose enough to catch nothing or tight enough to fail honest work, and
# in both cases it stops being evidence. Every budget here is therefore either
#
#   * a ratio against a reference cost measured in the SAME process and run
#     (machine speed cancels; only the shape of the work is graded), or
#   * a count of units of work (identical on every machine).
#
# The absolute numbers each budget was derived from are recorded in
# docs/PerfBudget.md together with the change they motivated.
#
# Usage:
#   scripts/perf-budget.sh              # run every budget suite
#   scripts/perf-budget.sh --list       # print the suites this lane runs
#
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}" || exit 2

# package-path : swift-testing filter (a regex over test names)
#
# `DownloadStorageTotalTests` is in this lane even though it measures nothing:
# it pins the invariant that makes budget P-3 (one inventory pass per storage
# screen load) CORRECT rather than merely faster. A budget whose supporting
# invariant is unguarded is a budget that can be "held" while the screen lies.
BUDGET_SUITES=(
    "Packages/LibraryFeature:PerfBudgetTests|PerfBudgetMemoryTests|DownloadStorageTotalTests"
    "Packages/SettingsFeature:SettingsPerfBudgetTests"
    "Packages/ReaderFeature:ReaderPerfBudgetTests"
    "Packages/ReaderFeature:AnnotationLoadBudgetTests"
)

# Every gate needs a bound that FAILS rather than hangs. A budget suite that
# stops making progress must end this lane red, not leave it running forever.
DEADLINE_SECONDS="${PERF_BUDGET_DEADLINE_SECONDS:-1800}"

if [[ "${1:-}" == "--list" ]]; then
    for entry in "${BUDGET_SUITES[@]}"; do
        echo "${entry%%:*} -> ${entry##*:}"
    done
    exit 0
fi

# Runs "$@" and kills it (exit 124) if it outlives DEADLINE_SECONDS.
# `timeout(1)` is not present on a stock macOS, so the bound is enforced here.
run_with_deadline() {
    "$@" &
    local pid=$!
    local waited=0
    while kill -0 "${pid}" 2>/dev/null; do
        if (( waited >= DEADLINE_SECONDS )); then
            echo "" >&2
            echo "FAIL: budget suite exceeded the ${DEADLINE_SECONDS}s bound; killing it." >&2
            kill -9 "${pid}" 2>/dev/null
            wait "${pid}" 2>/dev/null
            return 124
        fi
        sleep 1
        waited=$(( waited + 1 ))
    done
    wait "${pid}"
}

FAILED=()

for entry in "${BUDGET_SUITES[@]}"; do
    package_path="${entry%%:*}"
    filter="${entry##*:}"
    echo "=== perf budget: ${package_path} (${filter})"
    if run_with_deadline swift test \
        --package-path "${package_path}" \
        --filter "${filter}"; then
        echo "--- ${package_path}: budgets held"
    else
        status=$?
        echo "--- ${package_path}: BUDGET FAILED (exit ${status})" >&2
        FAILED+=("${package_path}")
    fi
done

echo ""
if (( ${#FAILED[@]} > 0 )); then
    echo "FAIL: performance budgets crossed in: ${FAILED[*]}" >&2
    echo "" >&2
    echo "A crossed budget is a measured regression, not a flaky test. Find the" >&2
    echo "change that added the work, or — if the new cost is genuinely correct —" >&2
    echo "re-measure, move the budget deliberately, and record the new before/after" >&2
    echo "numbers in docs/PerfBudget.md in the SAME change." >&2
    exit 1
fi

echo "OK: every measured performance budget held."
