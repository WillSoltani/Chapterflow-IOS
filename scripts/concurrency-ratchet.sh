#!/usr/bin/env bash
#
# concurrency-ratchet.sh — fail CI when the number of concurrency escape
# hatches in product source grows.
#
# Counts non-comment occurrences of the two escape-hatch attributes across
# every package's product `Sources` (test targets under `Tests/` are excluded
# by construction). The count is compared against a committed baseline; the
# script exits non-zero if the count INCREASES, so new hatches must either be
# avoided or the baseline lowered deliberately in the same change.
#
# Inventory + disposition of every counted hatch lives in
# docs/concurrency-hatches.md. See WP-CONC-AUDIT-01.
#
# Usage:
#   scripts/concurrency-ratchet.sh            # check against baseline
#   scripts/concurrency-ratchet.sh --print    # print the current count only
#
set -euo pipefail

# Resolve repo root from this script's location so it runs from anywhere / CI.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

BASELINE_FILE="scripts/concurrency-hatches-baseline.txt"

# Patterns that constitute an escape hatch.
PATTERN='nonisolated\(unsafe\)|@unchecked Sendable'

# Comment-only lines (leading whitespace then //, ///, * or /*) are excluded so
# that documentation mentioning a hatch — including the mandatory
# "// concurrency-invariant:" annotations — is never miscounted as a hatch.
COMMENT_LINE=':[0-9]+:[[:space:]]*(//|///|\*|/\*)'

count_hatches() {
    # `grep -rIn` over product Sources only. `|| true` keeps `set -e` happy when
    # a match set is empty on some future clean tree.
    grep -rInE "${PATTERN}" Packages/*/Sources 2>/dev/null \
        | grep -vE "${COMMENT_LINE}" \
        | wc -l \
        | tr -d ' '
}

CURRENT="$(count_hatches)"

if [[ "${1:-}" == "--print" ]]; then
    echo "${CURRENT}"
    exit 0
fi

if [[ ! -f "${BASELINE_FILE}" ]]; then
    echo "ERROR: baseline file ${BASELINE_FILE} is missing." >&2
    exit 2
fi

BASELINE="$(tr -dc '0-9' < "${BASELINE_FILE}")"

echo "Concurrency escape hatches: current=${CURRENT} baseline=${BASELINE}"

if (( CURRENT > BASELINE )); then
    echo "" >&2
    echo "FAIL: escape-hatch count increased from ${BASELINE} to ${CURRENT}." >&2
    echo "Introduce the shared CoreKit TaskSlot (or an actor) instead of a new" >&2
    echo "nonisolated(unsafe) / @unchecked Sendable, or — if a new hatch is truly" >&2
    echo "justified — document its invariant in docs/concurrency-hatches.md and" >&2
    echo "lower the baseline in ${BASELINE_FILE} in the same change." >&2
    exit 1
fi

if (( CURRENT < BASELINE )); then
    echo "NOTE: count decreased below baseline (${CURRENT} < ${BASELINE})."
    echo "Ratchet the baseline down: echo ${CURRENT} > ${BASELINE_FILE}"
fi

echo "OK: no increase."
