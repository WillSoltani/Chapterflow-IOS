#!/usr/bin/env bash
#
# release-package-warnings.sh — make local-package Release warnings visible and
# ratchet them (CR1-release-binary-hygiene-09).
#
# ## Why this lane exists
#
# When Xcode builds the app, every local package is a DEPENDENCY of the app
# target, and Xcode compiles dependencies with `-suppress-warnings`. So the
# Release app build (the "Release Build" job in `.github/workflows/pr-v2.yml`)
# proves the packages compile, but it cannot show a single warning they emit.
# A package is only compiled with its warnings visible when it is the ROOT of
# the build. This lane therefore builds each local package as the root — every
# `Packages/*` package and `SharedExtensionKit` — in the Release configuration,
# for `generic/platform=iOS` (the device slice that ships), and counts the
# warnings the compiler reports for that package's own sources.
#
# Building for iOS rather than the macOS host is deliberate: `swift build` on a
# Mac skips every `#if canImport(UIKit)` / `#if os(iOS)` region, which is where
# much of the feature UI lives. `xcodebuild -destination 'generic/platform=iOS'`
# compiles exactly the code that ships on a device.
#
# ## What it counts, and what it does not
#
# Per package: the number of UNIQUE warning lines (identical
# `file:line:col: warning: message` lines are counted once) whose location is
# one of that package's source files, or a macro-expansion buffer
# (`@__swiftmacro_…`, e.g. a `#Preview` body) emitted in that package's root
# build. Dependencies of the root are compiled with `-suppress-warnings`, so
# they contribute nothing to another package's count; each package's own
# warnings are counted once, in its own root build.
#
# Outside the count, by construction: warnings with no source location (tool
# chatter such as `ld: warning:` or destination notices), warnings in
# third-party packages (always suppressed), test targets (a `build` compiles no
# test target), and every configuration other than Release on
# `generic/platform=iOS`.
#
# ## Three ways a count lies, and what stops each here
#
#  1. It measures nothing. A module that was never compiled, or was compiled
#     only with `-suppress-warnings`, emits no warnings and reads as a clean 0.
#     So every Swift module under the package's `Sources/` (for
#     SharedExtensionKit: the `SharedExtensionKit` module) must appear in a
#     compile command of THIS package's root build without `-suppress-warnings`,
#     or the lane fails. DerivedData is always a fresh directory: nothing is
#     reused from an earlier run.
#  2. It attributes a warning to nobody. A located warning in the root build
#     whose file is outside the root package is not silently dropped: the lane
#     fails and prints it.
#  3. It hangs. Each package build runs in its own process group under a
#     per-package bound, inside a whole-lane budget; a reap is a failure (124).
#
# A build that fails is a failure of the lane, never a count of 0.
#
# ## Ratchet
#
# Counts are compared with `scripts/release-package-warnings-baseline.txt`
# (`<Package> <count>` per line). The lane exits non-zero when any count exceeds
# its baseline, when a measured package is missing from the baseline, or when
# the baseline names a package that no longer exists. `--update` rewrites the
# baseline only if every count is at or below it (it lowers, it never raises);
# a package new to the baseline is added by hand, with its measured count, in a
# reviewed change.
#
# Usage:
#   scripts/release-package-warnings.sh            # measure and compare
#   scripts/release-package-warnings.sh --update   # measure; lower the baseline
#   scripts/release-package-warnings.sh --print    # measure; print baseline-format counts
#   scripts/release-package-warnings.sh --list     # print package / scheme / modules
#
# Environment:
#   CF_RELEASE_WARNINGS_TIMEOUT          whole-lane bound, seconds (default 5400)
#   CF_RELEASE_WARNINGS_PACKAGE_TIMEOUT  per-package bound, seconds (default 1800)
#   CF_RELEASE_WARNINGS_LOG_DIR          keep per-package xcodebuild logs here
#                                        (default: inside the temporary work dir,
#                                        deleted on exit)
#
# Scratch (DerivedData, cloned package sources, logs) lives under
# `mktemp -d` in "${TMPDIR}".
#
set -euo pipefail
# Job control, so each backgrounded build gets its own process group and the
# reaper kills xcodebuild's children too, not only the direct child.
set -m

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "${REPO_ROOT}"

BASELINE_FILE="scripts/release-package-warnings-baseline.txt"

if (( $# > 1 )); then
    echo "FATAL: one argument at most; got $#." >&2
    exit 2
fi
MODE="${1:-check}"
case "${MODE}" in
    check | --check | --update | --print | --list) ;;
    *)
        echo "FATAL: unknown argument '${MODE}' — expected --update, --print, --list or nothing." >&2
        exit 2
        ;;
esac

LANE_TIMEOUT="${CF_RELEASE_WARNINGS_TIMEOUT:-5400}"
PACKAGE_TIMEOUT="${CF_RELEASE_WARNINGS_PACKAGE_TIMEOUT:-1800}"
LANE_DEADLINE=$(( $(date +%s) + LANE_TIMEOUT ))

# ── Packages, schemes, modules ───────────────────────────────────────────────
# Every directory under Packages/ that holds a Package.swift, plus
# SharedExtensionKit. A package that stops matching would shrink the scope
# silently, so an empty or partial discovery is refused below.
PACKAGE_DIRS=()
for manifest in Packages/*/Package.swift; do
    [[ -f "${manifest}" ]] || continue
    PACKAGE_DIRS+=("$(dirname "${manifest}")")
done
if [[ -f SharedExtensionKit/Package.swift ]]; then
    PACKAGE_DIRS+=("SharedExtensionKit")
fi
if (( ${#PACKAGE_DIRS[@]} == 0 )); then
    echo "FATAL: no local package found under Packages/ or SharedExtensionKit/." >&2
    exit 2
fi
for dir in Packages/*/; do
    if [[ -d "${dir}Sources" && ! -f "${dir}Package.swift" ]]; then
        echo "FATAL: ${dir} has Sources but no Package.swift; the lane cannot build it." >&2
        exit 2
    fi
done

# The Swift modules a package's root build must compile with warnings visible.
modules_for() {
    local dir="$1" module
    if [[ "${dir}" == "SharedExtensionKit" ]]; then
        echo "SharedExtensionKit"
        return 0
    fi
    for module in "${dir}"/Sources/*/; do
        [[ -d "${module}" ]] || continue
        if [[ -n "$(find "${module}" -name '*.swift' -type f -print -quit)" ]]; then
            basename "${module}"
        fi
    done
}

# A package with more than one module builds all of them through its
# `<Name>-Package` scheme; a single-module package's scheme is its name. A
# wrong choice is caught by the module check, never counted as 0.
scheme_for() {
    local dir="$1" name count
    name="$(basename "${dir}")"
    count="$(modules_for "${dir}" | grep -c . || true)"
    if (( count > 1 )); then
        echo "${name}-Package"
    else
        echo "${name}"
    fi
}

if [[ "${MODE}" == "--list" ]]; then
    for dir in "${PACKAGE_DIRS[@]}"; do
        printf '%s scheme=%s modules=%s\n' "$(basename "${dir}")" "$(scheme_for "${dir}")" \
            "$(modules_for "${dir}" | paste -sd, -)"
    done
    exit 0
fi

# ── Scratch ──────────────────────────────────────────────────────────────────
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/release-package-warnings.XXXXXX")"
# shellcheck disable=SC2329  # invoked by the EXIT trap
cleanup() {
    [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]] && rm -rf "${WORK_DIR}"
    return 0
}
trap cleanup EXIT
DERIVED_DATA="${WORK_DIR}/DerivedData"
SOURCE_PACKAGES="${WORK_DIR}/SourcePackages"
LOG_DIR="${CF_RELEASE_WARNINGS_LOG_DIR:-${WORK_DIR}/logs}"
mkdir -p "${LOG_DIR}"

# Runs "$@" in its own process group, killed at whichever comes first: the
# per-package bound or what is left of the whole-lane budget. 124 on a reap.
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

# shellcheck disable=SC2329  # invoked through run_bounded
build_package() {
    local dir="$1" scheme="$2" log="$3"
    (
        cd "${REPO_ROOT}/${dir}"
        xcodebuild build \
            -scheme "${scheme}" \
            -destination 'generic/platform=iOS' \
            -configuration Release \
            -derivedDataPath "${DERIVED_DATA}" \
            -clonedSourcePackagesDirPath "${SOURCE_PACKAGES}" \
            -onlyUsePackageVersionsFromResolvedFile \
            CODE_SIGN_IDENTITY="" \
            CODE_SIGNING_REQUIRED=NO \
            CODE_SIGNING_ALLOWED=NO \
            -skipPackagePluginValidation \
            -skipMacroValidation
    ) > "${log}" 2>&1
}

# Unique warning lines that belong to the root package of this log: located in
# one of its files, or in a macro-expansion buffer (dependencies are compiled
# with -suppress-warnings, so every macro buffer that warns here is the root's).
package_warnings() {
    local dir="$1" log="$2"
    awk -v prefix="${REPO_ROOT}/${dir}/" '
        /:[0-9]+:[0-9]+: warning: / {
            if (index($0, prefix) == 1 || index($0, "@__swiftmacro_") == 1) print
        }
    ' "${log}" | LC_ALL=C sort -u
}

# Located warnings in this log that are neither the root package's nor a macro
# buffer's: nothing may be silently dropped.
foreign_warnings() {
    local dir="$1" log="$2"
    awk -v prefix="${REPO_ROOT}/${dir}/" '
        /^\/[^:]*:[0-9]+:[0-9]+: warning: / {
            if (index($0, prefix) != 1) print
        }
    ' "${log}" | LC_ALL=C sort -u
}

# Every module of the package must have been compiled in this root build by a
# compile command that does NOT carry -suppress-warnings.
unmeasured_modules() {
    local dir="$1" log="$2" module visible
    while IFS= read -r module; do
        [[ -z "${module}" ]] && continue
        # No `grep -q` here: under pipefail its early exit can SIGPIPE the
        # upstream grep and turn a match into a reported miss.
        visible="$(grep -E "builtin-Swift-Compilation -- .* -module-name ${module}( |$)" "${log}" \
            | grep -v -- '-suppress-warnings' || true)"
        if [[ -z "${visible}" ]]; then
            echo "${module}"
        fi
    done < <(modules_for "${dir}")
}

# ── Measure ──────────────────────────────────────────────────────────────────
declare -a NAMES=()
declare -a COUNTS=()
FAILED=0

for dir in "${PACKAGE_DIRS[@]}"; do
    name="$(basename "${dir}")"
    scheme="$(scheme_for "${dir}")"
    log="${LOG_DIR}/${name}.log"
    if [[ -z "$(modules_for "${dir}")" ]]; then
        echo "FAIL: ${name}: no Swift module found to measure." >&2
        FAILED=1
        continue
    fi

    started="$(date +%s)"
    status=0
    run_bounded "${name} Release build" "${PACKAGE_TIMEOUT}" build_package "${dir}" "${scheme}" "${log}" \
        || status=$?
    elapsed=$(( $(date +%s) - started ))
    if (( status != 0 )); then
        echo "FAIL: ${name}: Release build (scheme ${scheme}) exited ${status} after ${elapsed}s. Last 30 log lines:" >&2
        tail -30 "${log}" >&2 || true
        FAILED=1
        continue
    fi

    missing="$(unmeasured_modules "${dir}" "${log}")"
    if [[ -n "${missing}" ]]; then
        echo "FAIL: ${name}: module(s) not compiled with warnings visible in this build: $(printf '%s' "${missing}" | paste -sd, -)." >&2
        echo "      A module that was not compiled was not measured; refusing to count it as 0." >&2
        FAILED=1
        continue
    fi

    foreign="$(foreign_warnings "${dir}" "${log}")"
    if [[ -n "${foreign}" ]]; then
        echo "FAIL: ${name}: located warnings outside the package in its root build (cannot attribute):" >&2
        printf '%s\n' "${foreign}" | sed "s|${REPO_ROOT}/||" >&2
        FAILED=1
        continue
    fi

    count="$(package_warnings "${dir}" "${log}" | grep -c . || true)"
    NAMES+=("${name}")
    COUNTS+=("${count}")
    echo "measured ${name}: ${count} warning(s) (scheme ${scheme}, ${elapsed}s)"
done

if (( FAILED != 0 )); then
    echo "" >&2
    echo "release-package-warnings: FAILED — at least one package could not be measured." >&2
    exit 1
fi

if [[ "${MODE}" == "--print" ]]; then
    for i in "${!NAMES[@]}"; do
        printf '%s %s\n' "${NAMES[$i]}" "${COUNTS[$i]}"
    done
    exit 0
fi

# ── Compare ──────────────────────────────────────────────────────────────────
if [[ ! -f "${BASELINE_FILE}" ]]; then
    echo "FAIL: baseline ${BASELINE_FILE} is missing." >&2
    exit 2
fi

baseline_for() {
    awk -v k="$1" '$1 == k { print $2; found = 1 } END { if (!found) print "" }' "${BASELINE_FILE}"
}

STATUS=0
TOTAL=0
echo ""
echo "Release warnings per local package (generic/platform=iOS, Release):"
for i in "${!NAMES[@]}"; do
    name="${NAMES[$i]}"
    cur="${COUNTS[$i]}"
    TOTAL=$(( TOTAL + cur ))
    base="$(baseline_for "${name}")"
    if [[ -z "${base}" ]]; then
        echo "  FAIL      ${name}: ${cur} — not in ${BASELINE_FILE}; add it by hand with this count"
        STATUS=1
    elif (( cur > base )); then
        echo "  FAIL      ${name}: ${cur} (baseline ${base}) — new Release warnings"
        STATUS=1
    elif (( cur < base )); then
        echo "  IMPROVED  ${name}: ${cur} (baseline ${base}) — run --update to ratchet down"
    else
        echo "  ok        ${name}: ${cur}"
    fi
done

while read -r listed _; do
    [[ -z "${listed}" || "${listed}" == \#* ]] && continue
    found=0
    for name in "${NAMES[@]}"; do
        [[ "${name}" == "${listed}" ]] && found=1
    done
    if (( found == 0 )); then
        echo "  FAIL      ${listed}: in the baseline but not a local package any more"
        STATUS=1
    fi
done < "${BASELINE_FILE}"

echo "release-package-warnings: ${#NAMES[@]} packages, ${TOTAL} warning(s) in total"

if [[ "${MODE}" == "--update" ]]; then
    if (( STATUS != 0 )); then
        echo "REFUSED: --update lowers counts only; fix the FAIL lines above first." >&2
        exit 1
    fi
    {
        echo "# release-package-warnings baseline — unique Release warnings per local package,"
        echo "# built as the root for generic/platform=iOS (scripts/release-package-warnings.sh)."
        echo "# Lower with --update (it refuses to raise); add a new package by hand."
        for i in "${!NAMES[@]}"; do
            printf '%s %s\n' "${NAMES[$i]}" "${COUNTS[$i]}"
        done
    } > "${BASELINE_FILE}"
    echo "Baseline lowered/rewritten: ${BASELINE_FILE}"
    exit 0
fi

if (( STATUS != 0 )); then
    echo "release-package-warnings: FAILED — fix the new warnings, or see the FAIL lines above." >&2
fi
exit "${STATUS}"
