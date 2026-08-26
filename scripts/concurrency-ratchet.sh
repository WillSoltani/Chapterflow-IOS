#!/usr/bin/env bash
#
# concurrency-ratchet.sh — fail CI when the number of concurrency escape
# hatches in product source grows.
#
# Counts non-comment occurrences of the two escape-hatch attributes across ALL
# product source: every package's `Sources` PLUS the app host, widget and
# extension targets, which are product code the Xcode project compiles into the
# shipped binary and which no `Packages/*` glob reaches. The count is compared
# against a committed baseline; the script exits non-zero if the count
# INCREASES, so new hatches must either be avoided or the baseline lowered
# deliberately in the same change.
#
# Test targets are excluded EXPLICITLY, via `--exclude-dir=Tests`, and not "by
# construction": one named root, `SharedExtensionKit`, is a package DIRECTORY
# that holds `Tests/` next to its two source files, so without the flag its
# whole test target would sit inside the counted scope. A `@unchecked Sendable`
# test double — the sanctioned pattern for the `Spy*`/`Fake*` doubles — would
# then have to be absorbed by the PRODUCT baseline, and docs/concurrency-
# hatches.md would stop claiming exactly what product source holds.
#
# It also enforces one NON-ratcheted invariant that no baseline can absorb:
# zero `nonisolated(unsafe)` task storage (WP-CONC-AUDIT-01 acceptance 2). The
# ratchet alone cannot pin that — retiring some other hatch makes room for a new
# task hatch under the same total — so the pattern is forbidden outright.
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

# The task-storage hatch this WP retired, in the two forms it takes: a variable
# whose NAME ends in `task`/`tasks`, and a variable whose TYPE is `Task<...>`.
# Deliberately narrow: `nonisolated(unsafe) var timeObserverToken: Any?` in
# AIFeature is a token, not a task, and must not trip this.
TASK_HATCH_PATTERN='nonisolated\(unsafe\)[^=]*\bvar\b[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[Tt]asks?[[:space:]]*[:=]|nonisolated\(unsafe\)[^=]*\bvar\b[^=]*:[[:space:]]*Task<'

# Product source roots. `Packages/*/Sources` is every local Swift package's
# product target; the named ones are the Xcode targets — app host, widgets/Live
# Activities, and the extensions — which no package glob reaches.
# `SharedExtensionKit` is a package directory rather than a `Sources` dir, which
# is why the greps below carry `--exclude-dir=Tests`.
#
# Every named root MUST exist. Renaming a target without updating this list
# would otherwise shrink the scope silently, and a smaller scope reads as a
# smaller count, i.e. as progress. Fail loudly instead.
NAMED_ROOTS=(
    ChapterFlow
    ChapterflowWidgets
    SharedExtensionKit
    NotificationService
    NotificationContent
    ShareExtension
    ActionExtension
)

for root in "${NAMED_ROOTS[@]}"; do
    if [[ ! -d "${root}" ]]; then
        echo "ERROR: product source root '${root}' is missing." >&2
        echo "If the target was renamed or removed, update NAMED_ROOTS in this" >&2
        echo "script and the roots table in docs/concurrency-hatches.md in the" >&2
        echo "same change — do not let the scope shrink quietly." >&2
        exit 2
    fi
done

# `Packages/*/Sources` is a glob, and bash leaves an UNMATCHED glob as its own
# literal text unless `nullglob` is set. Expanding it into the combined array
# and then length-checking that array can therefore never detect a miss — the
# array always holds exactly one element more than NAMED_ROOTS, and the literal
# `Packages/*/Sources` would be handed to grep as a nonexistent path. Expand it
# ALONE, under nullglob, so an empty result is actually empty and detectable.
shopt -s nullglob
PACKAGE_ROOTS=(Packages/*/Sources)
shopt -u nullglob

if (( ${#PACKAGE_ROOTS[@]} == 0 )); then
    echo "ERROR: no Packages/*/Sources root matched; refusing a vacuous count." >&2
    echo "Run this script from a full checkout. If the package layout moved," >&2
    echo "update the roots in this script and the roots table in" >&2
    echo "docs/concurrency-hatches.md in the same change — a scope that shrank" >&2
    echo "reads as a smaller count, i.e. as progress." >&2
    exit 2
fi

SOURCE_ROOTS=("${PACKAGE_ROOTS[@]}" "${NAMED_ROOTS[@]}")

# The emptiness check above catches only the all-or-nothing case. A single
# package whose `Sources` moved would still shrink the scope quietly, and one
# package's worth of hatches disappearing looks exactly like progress — so
# assert the stronger invariant: every Swift package under `Packages/`
# contributes a root.
for pkg in Packages/*/; do
    if [[ -f "${pkg}Package.swift" && ! -d "${pkg}Sources" ]]; then
        echo "ERROR: '${pkg}' is a Swift package with no 'Sources' directory," >&2
        echo "so the Packages/*/Sources glob does not reach it and its hatches" >&2
        echo "would go uncounted. Give it a Sources dir or add its real source" >&2
        echo "path to the roots in this script and in the roots table in" >&2
        echo "docs/concurrency-hatches.md, in the same change." >&2
        exit 2
    fi
done


# Comment-only lines (leading whitespace then //, ///, * or /*) are excluded so
# that documentation mentioning a hatch — including the mandatory
# "// concurrency-invariant:" annotations — is never miscounted as a hatch.
COMMENT_LINE=':[0-9]+:[[:space:]]*(//|///|\*|/\*)'

# `grep -rIn` over product source only, test targets excluded. grep's own exit
# status is INSPECTED rather than discarded: 1 means "no matches" and is fine,
# but >= 2 means the scan did not complete (an unreadable or absent root), and
# a scan that did not complete counts as zero — which reads as progress. Fail
# loudly instead. Errors are no longer sent to /dev/null for the same reason.
scan_roots() {
    local pattern="$1" raw status
    set +e
    raw="$(grep -rInE --exclude-dir=Tests "${pattern}" "${SOURCE_ROOTS[@]}")"
    status=$?
    set -e
    if (( status >= 2 )); then
        echo "ERROR: grep exited ${status} scanning the product source roots;" >&2
        echo "the scan did not complete, so no count from it can be trusted." >&2
        echo "Roots: ${SOURCE_ROOTS[*]}" >&2
        return 2
    fi
    if [[ -n "${raw}" ]]; then
        printf '%s\n' "${raw}"
    fi
}

count_hatches() {
    local matches
    matches="$(scan_roots "${PATTERN}")" || return 2
    # `grep -c` prints 0 and exits 1 on an empty match set; `|| true` keeps
    # `set -e` happy for that case on some future clean tree.
    printf '%s' "${matches}" | grep -cvE "${COMMENT_LINE}" || true
}

# Lines matching the forbidden task-storage hatch; empty when there are none.
find_task_hatches() {
    local matches
    matches="$(scan_roots "${TASK_HATCH_PATTERN}")" || return 2
    if [[ -n "${matches}" ]]; then
        printf '%s' "${matches}" | grep -vE "${COMMENT_LINE}" || true
    fi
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

# Both checks always run, and the script exits on their combined verdict. A
# reviewer who is told only the first failure has to re-run to learn the rest,
# and the count check firing would otherwise hide the task-storage verdict
# entirely.
FAILED=0

if (( CURRENT > BASELINE )); then
    echo "" >&2
    echo "FAIL: escape-hatch count increased from ${BASELINE} to ${CURRENT}." >&2
    echo "Introduce the shared CoreKit TaskSlot (or an actor) instead of a new" >&2
    echo "nonisolated(unsafe) / @unchecked Sendable, or — if a new hatch is truly" >&2
    echo "justified — document its invariant in docs/concurrency-hatches.md and" >&2
    echo "lower the baseline in ${BASELINE_FILE} in the same change." >&2
    FAILED=1
else
    if (( CURRENT < BASELINE )); then
        echo "NOTE: count decreased below baseline (${CURRENT} < ${BASELINE})."
        echo "Ratchet the baseline down: echo ${CURRENT} > ${BASELINE_FILE}"
    fi
    echo "OK: no increase."
fi

# --- Non-ratcheted invariant: zero nonisolated(unsafe) task storage ----------
TASK_HATCHES="$(find_task_hatches)"
if [[ -n "${TASK_HATCHES}" ]]; then
    echo "" >&2
    echo "FAIL: nonisolated(unsafe) task storage is forbidden outright." >&2
    echo "${TASK_HATCHES}" >&2
    echo "" >&2
    echo "Hold the task in CoreKit's @MainActor TaskSlot — its isolated deinit" >&2
    echo "cancels on the main actor, which is the only reason the unsafe opt-out" >&2
    echo "was ever needed — or in an actor / Mutex. See" >&2
    echo "docs/concurrency-hatches.md and WP-CONC-AUDIT-01 acceptance 2." >&2
    FAILED=1
else
    echo "OK: zero nonisolated(unsafe) task storage."
fi

exit "${FAILED}"
