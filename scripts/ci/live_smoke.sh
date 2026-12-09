#!/usr/bin/env bash
# scripts/ci/live_smoke.sh <production.xcconfig>
#
# The only way to run the real-API smoke lane (NL-runtime-probe-05, OD-03):
# `ChapterFlowUITests/SmokeLaneTests` against the deployed API, as a signed-out
# guest. It sends what the guest shell sends (unauthenticated GETs of the
# public config and catalog routes) and nothing else: no sign-in, no purchase,
# no Ask, no audio.
#
# Before any build it refuses a configuration that
#   * still carries a template value or placeholder in any key it reads
#     (the rules of CoreKit's ConfigurationValueInspection.swift: missing,
#     empty, an unexpanded `$(`/`${`, a template marker such as example.com or
#     your-domain, an X-filled placeholder such as XXXX), or
#   * has an API_BASE_URL that is not exactly https://app.chapterflow.ca/app/api
#     once the xcconfig `$()` escape is resolved (`https:/$()/...`). The
#     origin alone, a trailing slash, another host or another path is refused.
# It names the failing keys and never prints a value; it never prints the file.
#
# Then it builds and tests in a throwaway detached worktree with its own
# DerivedData, copies the configuration in as Secrets.xcconfig (with
# SENTRY_DSN blanked, so the run never contacts Sentry), passes
# TEST_RUNNER_CF_REAL_API=1 so the flag reaches the UI-test runner (a bare
# CF_REAL_API=1 on the xcodebuild line does not, and both tests then skip),
# and reads the counts from the result bundle. It fails unless every
# SmokeLaneTests test executed and passed with 0 skipped. A trap deletes the
# configuration copy, the worktree and the DerivedData on every exit path.
#
# The whole run is bounded by CF_LIVE_SMOKE_BOUND_SECONDS (default 3000); when
# the bound fires the xcodebuild process group is killed and the script exits 3.
#
# Exit codes: 0 smoke passed; 1 the signed build failed, or the smoke ran and
# did not pass (a failure, a skip, a missing test, or no readable result
# bundle); 2 refused (usage or configuration); 3 the internal bound fired;
# 4 the environment could not run it (git, scratch, simulator);
# 5 APP_GROUP_ENTITLEMENT_MISSING in the signed build.
#
# Environment (all optional):
#   CF_LIVE_SMOKE_SCRATCH        scratch root (default ~/cf-wt/_scratch/W4-CI-LANES/live-smoke)
#   CF_LIVE_SMOKE_REPO           repository to cut the worktree from (default: this script's repo)
#   CF_LIVE_SMOKE_REVISION       revision to test (default HEAD)
#   CF_LIVE_SMOKE_SIMULATOR_UDID simulator to use (default: newest "iPhone 17 Pro", else newest iPhone)
#   CF_LIVE_SMOKE_BOUND_SECONDS  whole-run bound in seconds (default 3000)

set -uo pipefail

readonly REQUIRED_API_BASE_URL="https://app.chapterflow.ca/app/api"
readonly SMOKE_SUITE="SmokeLaneTests"
# Every test of the suite, by name. A test added to SmokeLaneTests must be
# added here, or the run fails as "unexpected test".
readonly EXPECTED_SMOKE_TESTS=(testRealAPIGuestShell testRealCatalogLoads)
readonly SIMULATOR_NAME="iPhone 17 Pro"

# Messages go to the script's original stdout (fd 9), so a step whose own
# output is redirected cannot swallow them, including the cleanup report.
exec 9>&1
log() { printf 'live-smoke: %s\n' "$*" >&9; }
refuse() { printf 'live-smoke: REFUSED: %s\n' "$*" >&2; exit 2; }

if [[ $# -ne 1 ]]; then
  refuse "usage: scripts/ci/live_smoke.sh <path to the production xcconfig>"
fi
CONFIG_PATH="$1"
if [[ ! -f "$CONFIG_PATH" || ! -r "$CONFIG_PATH" ]]; then
  refuse "the configuration path is not a readable file"
fi
if ! command -v python3 > /dev/null 2>&1; then
  refuse "python3 is required for the configuration check"
fi

# ---------------------------------------------------------------------------
# 1. Configuration check (before anything is created or built).
#    Prints one line per failing key: "<KEY>: <category>". Never a value.
# ---------------------------------------------------------------------------
check_configuration() {
  python3 - "$1" "$REQUIRED_API_BASE_URL" <<'PY'
import re
import sys

path, required_base = sys.argv[1], sys.argv[2]
REQUIRED = ("API_BASE_URL", "COGNITO_REGION", "COGNITO_USER_POOL_ID",
            "COGNITO_CLIENT_ID", "COGNITO_DOMAIN")
# Read by the app when present; checked only when non-empty.
OPTIONAL = ("SK_MONTHLY_PRODUCT_ID", "SK_ANNUAL_PRODUCT_ID",
            "SK_ANNUAL_UPFRONT_PRODUCT_ID", "SENTRY_DSN")
# Mirrors Packages/CoreKit/Sources/CoreKit/Config/ConfigurationValueInspection.swift.
EXACT_TEMPLATES = {"changeme", "change-me", "change_me", "example", "placeholder",
                   "replace-me", "replace_me", "sample", "todo", "tbd", "your-value"}
TEMPLATE_FRAGMENTS = ("example.com", ".example.", "your-domain", "your_domain",
                      "change-me", "change_me", "replace-me", "replace_me", "<", ">")
SETTING = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s*=(.*)$")

failures = []
values = {}
try:
    with open(path, encoding="utf-8") as stream:
        lines = stream.read().splitlines()
except (OSError, UnicodeDecodeError):
    print("<file>: unreadable")
    sys.exit(1)

for number, raw in enumerate(lines, start=1):
    line = raw.split("//", 1)[0].strip()
    if not line:
        continue
    if line.startswith("#include"):
        failures.append(f"line {number}: #include is not supported (the copy would lose it)")
        continue
    match = SETTING.match(line)
    if match is None:
        failures.append(f"line {number}: not a plain KEY = VALUE setting")
        continue
    values[match.group(1)] = match.group(2).strip()


def resolved(value):
    # xcconfig: `$()` expands to nothing; it is how `//` is written in a URL.
    return value.replace("$()", "").strip()


def issue(value):
    if value == "":
        return "empty"
    if "$(" in value or "${" in value:
        return "unexpanded build-setting reference"
    lowered = value.lower()
    if lowered in EXACT_TEMPLATES or any(f in lowered for f in TEMPLATE_FRAGMENTS):
        return "template value"
    if "XXXX" in value:
        return "placeholder value"
    significant = [c for c in value if c.isalnum()]
    x_count = sum(1 for c in significant if c in "xX")
    if x_count >= 6 and x_count * 2 >= len(significant):
        return "placeholder value"
    return None


for key in REQUIRED:
    if key not in values:
        failures.append(f"{key}: missing")
        continue
    problem = issue(resolved(values[key]))
    if problem:
        failures.append(f"{key}: {problem}")

for key in OPTIONAL:
    value = resolved(values.get(key, ""))
    if value:
        problem = issue(value)
        if problem:
            failures.append(f"{key}: {problem}")

if "API_BASE_URL" in values and not any(f.startswith("API_BASE_URL:") for f in failures):
    if resolved(values["API_BASE_URL"]) != required_base:
        failures.append(
            f"API_BASE_URL: not the production API base (OD-03 requires exactly {required_base})"
        )

for failure in failures:
    print(failure)
sys.exit(1 if failures else 0)
PY
}

if ! findings="$(check_configuration "$CONFIG_PATH")"; then
  printf 'live-smoke: REFUSED before any build; failing keys:\n' >&2
  printf '%s\n' "$findings" | sed 's/^/  /' >&2
  exit 2
fi
log "configuration check passed (API host app.chapterflow.ca, path /app/api)"

# ---------------------------------------------------------------------------
# 2. Workspace: throwaway detached worktree, its own DerivedData, and a trap
#    that removes the configuration copy, the worktree and the DerivedData.
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="${CF_LIVE_SMOKE_REPO:-$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2> /dev/null)}"
[[ -n "$REPO" ]] || { log "cannot find the repository"; exit 4; }
REVISION="$(git -C "$REPO" rev-parse --verify "${CF_LIVE_SMOKE_REVISION:-HEAD}^{commit}" 2> /dev/null)" \
  || { log "cannot resolve the revision to test"; exit 4; }
SCRATCH_ROOT="${CF_LIVE_SMOKE_SCRATCH:-$HOME/cf-wt/_scratch/W4-CI-LANES/live-smoke}"
BOUND_SECONDS="${CF_LIVE_SMOKE_BOUND_SECONDS:-3000}"
[[ "$BOUND_SECONDS" =~ ^[1-9][0-9]*$ ]] || refuse "CF_LIVE_SMOKE_BOUND_SECONDS must be a positive integer"

RUN_DIR="$SCRATCH_ROOT/run-$(date +%Y%m%d-%H%M%S)-$$"
WORKTREE="$RUN_DIR/worktree"
DERIVED_DATA="$RUN_DIR/DerivedData"
RESULT_BUNDLE="$RUN_DIR/SmokeLane.xcresult"
XCODEBUILD_LOG="$RUN_DIR/xcodebuild.log"
SUMMARY_JSON="$RUN_DIR/summary.json"
CONFIG_COPY="$WORKTREE/Secrets.xcconfig"
DEADLINE=$(( $(date +%s) + BOUND_SECONDS ))
BOUNDED_PID=""
WORKTREE_ADDED=0

cleanup() {
  local status=$?
  trap - EXIT INT TERM HUP
  cd / || true
  if [[ -n "$BOUNDED_PID" ]] && kill -0 "$BOUNDED_PID" 2> /dev/null; then
    kill -TERM "$BOUNDED_PID" 2> /dev/null
    wait "$BOUNDED_PID" 2> /dev/null
  fi
  rm -f "$CONFIG_COPY"
  if [[ "$WORKTREE_ADDED" == 1 ]]; then
    git -C "$REPO" worktree remove --force "$WORKTREE" > /dev/null 2>&1
  fi
  rm -rf "$WORKTREE" "$DERIVED_DATA"
  if [[ -e "$CONFIG_COPY" ]]; then
    log "ERROR: the configuration copy survived cleanup"
    status=1
  fi
  log "cleanup done: configuration copy, worktree and DerivedData removed; evidence in $RUN_DIR"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# run_bounded <seconds> <command...>: runs the command in its own process group
# and kills the whole group (TERM, then KILL after 10 s) when the bound fires
# or when this script is stopped. Returns 124 on the bound.
run_bounded() {
  local seconds="$1"; shift
  perl -e '
    use POSIX ();
    my $seconds = shift @ARGV;
    my $pid = fork();
    die "fork failed\n" unless defined $pid;
    if ($pid == 0) { POSIX::setpgid(0, 0); exec @ARGV; exit 127; }
    POSIX::setpgid($pid, $pid);
    my $stop = sub {
      my ($code) = @_;
      kill "TERM", -$pid;
      for (1 .. 10) { last if waitpid($pid, POSIX::WNOHANG()) > 0; sleep 1; }
      kill "KILL", -$pid;
      waitpid($pid, 0);
      exit $code;
    };
    $SIG{ALRM} = sub { print STDERR "live-smoke: bound of ${seconds}s exceeded\n"; $stop->(124) };
    $SIG{TERM} = sub { $stop->(143) };
    $SIG{INT}  = sub { $stop->(130) };
    alarm $seconds;
    waitpid($pid, 0);
    my $status = $?;
    alarm 0;
    exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
  ' "$seconds" "$@" &
  BOUNDED_PID=$!
  wait "$BOUNDED_PID"
  local rc=$?
  BOUNDED_PID=""
  return "$rc"
}

remaining() {
  local left=$(( DEADLINE - $(date +%s) ))
  (( left > 0 )) || { log "the ${BOUND_SECONDS}s bound was exhausted"; exit 3; }
  echo "$left"
}

bounded() { # bounded <cap seconds> <command...>
  local cap="$1"; shift
  local left; left="$(remaining)" || exit 3
  (( left < cap )) && cap="$left"
  run_bounded "$cap" "$@"
  local rc=$?
  if [[ $rc -eq 124 ]]; then
    exit 3
  fi
  return "$rc"
}

mkdir -p "$RUN_DIR" || { log "cannot create the scratch directory"; exit 4; }
if ! bounded 300 git -C "$REPO" worktree add --detach "$WORKTREE" "$REVISION" > "$RUN_DIR/worktree.log" 2>&1; then
  log "git worktree add failed (see $RUN_DIR/worktree.log)"
  exit 4
fi
WORKTREE_ADDED=1
( umask 077 && cp "$CONFIG_PATH" "$CONFIG_COPY" ) || { log "cannot copy the configuration"; exit 4; }
# Last assignment wins in an xcconfig: the smoke never starts Sentry.
printf '\n// live_smoke.sh: the smoke never contacts Sentry.\nSENTRY_DSN =\n' >> "$CONFIG_COPY"
log "testing $REVISION in a throwaway worktree"

# ---------------------------------------------------------------------------
# 3. Simulator.
# ---------------------------------------------------------------------------
UDID="${CF_LIVE_SMOKE_SIMULATOR_UDID:-}"
if [[ -z "$UDID" ]]; then
  UDID="$(bounded 120 xcrun simctl list devices available -j | python3 -c '
import json, re, sys
name = sys.argv[1]
payload = json.load(sys.stdin)
def key(item):
    return tuple(int(v) for v in re.findall(r"[0-9]+", item[0]))
runtimes = sorted(payload.get("devices", {}).items(), key=key, reverse=True)
for wanted in (lambda d: d["name"] == name, lambda d: d["name"].startswith("iPhone")):
    for runtime, devices in runtimes:
        if "iOS" not in runtime:
            continue
        for device in devices:
            if device.get("isAvailable", True) and wanted(device):
                print(device["udid"]); raise SystemExit(0)
raise SystemExit(1)
' "$SIMULATOR_NAME")" || { log "no available iPhone simulator"; exit 4; }
fi
bounded 120 xcrun simctl boot "$UDID" > /dev/null 2>&1 || true
bounded 600 xcrun simctl bootstatus "$UDID" -b > "$RUN_DIR/simulator.log" 2>&1 \
  || { log "the simulator did not boot"; exit 4; }
# A fresh install: the smoke must begin from the signed-out first launch.
bounded 120 xcrun simctl uninstall "$UDID" com.chapterflow.ios > /dev/null 2>&1 || true
bounded 120 xcrun simctl uninstall "$UDID" com.chapterflow.ios.uitests.xctrunner > /dev/null 2>&1 || true

# ---------------------------------------------------------------------------
# 4. Build and test, bounded. TEST_RUNNER_-prefixed variables are the ones
#    xcodebuild forwards to the UI-test runner (without the prefix).
# ---------------------------------------------------------------------------
require_app_group_entitlement() {
  local arch
  arch="$(uname -m)" || return 1
  xcrun otool -s __TEXT __entitlements -arch "$arch" "$1" | python3 -c '
import plistlib
import re
import sys

words = []
for line in sys.stdin:
    columns = line.split()
    if len(columns) > 1 and re.fullmatch(r"[0-9a-fA-F]{8,16}", columns[0]):
        words.extend(columns[1:])
try:
    decoded = [bytes.fromhex(word) for word in words]
    # otool displays arm64 data as little-endian words. Its x86_64 display
    # already uses individual bytes in file order.
    if sys.argv[1] == "arm64":
        decoded = [word[::-1] for word in decoded]
    plist = plistlib.loads(b"".join(decoded).rstrip(b"\x00"))
    groups = plist.get("com.apple.security.application-groups", [])
except (ValueError, AttributeError, plistlib.InvalidFileException):
    sys.exit(1)
if not isinstance(groups, list) or "group.com.chapterflow" not in groups:
    sys.exit(1)
print("com.apple.security.application-groups: group.com.chapterflow")
' "$arch"
}

left="$(remaining)" || exit 3
cd "$WORKTREE" || exit 4
build_arguments=(
  -project ChapterFlow.xcodeproj
  -scheme ChapterFlow
  -configuration Debug
  -destination "platform=iOS Simulator,id=$UDID"
  -derivedDataPath "$DERIVED_DATA"
  -skipPackagePluginValidation -skipMacroValidation
)
log "building $SMOKE_SUITE (xcodebuild output in $XCODEBUILD_LOG)"
run_bounded "$left" xcodebuild build-for-testing "${build_arguments[@]}" \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES > "$XCODEBUILD_LOG" 2>&1
build_rc=$?
if [[ $build_rc -eq 124 ]]; then
  log "the ${BOUND_SECONDS}s bound fired during xcodebuild; its process group was killed"
  exit 3
fi
if [[ $build_rc -ne 0 ]]; then
  log "FAILED: signed build-for-testing exited $build_rc"
  exit 1
fi

left="$(remaining)" || exit 3
bounded "$left" bash -o pipefail -c "$(declare -f require_app_group_entitlement)
require_app_group_entitlement \"\$1\"" _ \
  "$DERIVED_DATA/Build/Products/Debug-iphonesimulator/ChapterFlow.app/ChapterFlow"
entitlement_rc=$?
if [[ $entitlement_rc -eq 124 ]]; then
  log "the ${BOUND_SECONDS}s bound fired during the App Group entitlement check"
  exit 3
fi
if [[ $entitlement_rc -ne 0 ]]; then
  log "APP_GROUP_ENTITLEMENT_MISSING: signed build lacks group.com.chapterflow in __TEXT,__entitlements"
  exit 5
fi

log "running $SMOKE_SUITE"
left="$(remaining)" || exit 3
run_bounded "$left" env TEST_RUNNER_CF_REAL_API=1 xcodebuild test-without-building \
  "${build_arguments[@]}" \
  -resultBundlePath "$RESULT_BUNDLE" \
  -only-testing:"ChapterFlowUITests/$SMOKE_SUITE" \
  -parallel-testing-enabled NO >> "$XCODEBUILD_LOG" 2>&1
xcodebuild_rc=$?
cd "$RUN_DIR" || exit 4
if [[ $xcodebuild_rc -eq 124 ]]; then
  log "the ${BOUND_SECONDS}s bound fired during xcodebuild; its process group was killed"
  exit 3
fi
log "xcodebuild exited $xcodebuild_rc"

# ---------------------------------------------------------------------------
# 5. Counts from the result bundle, never from stdout.
# ---------------------------------------------------------------------------
if [[ ! -d "$RESULT_BUNDLE" ]]; then
  log "FAILED: no result bundle was written"
  exit 1
fi
if ! bounded 120 xcrun xcresulttool get test-results summary --path "$RESULT_BUNDLE" > "$RUN_DIR/summary-raw.json" 2> "$RUN_DIR/xcresulttool.log"; then
  log "FAILED: xcresulttool could not read the summary"
  exit 1
fi
if ! bounded 120 xcrun xcresulttool get test-results tests --path "$RESULT_BUNDLE" > "$RUN_DIR/tests-raw.json" 2>> "$RUN_DIR/xcresulttool.log"; then
  log "FAILED: xcresulttool could not read the test list"
  exit 1
fi

python3 - "$RUN_DIR/summary-raw.json" "$RUN_DIR/tests-raw.json" "$SUMMARY_JSON" \
  "$SMOKE_SUITE" "$xcodebuild_rc" "${EXPECTED_SMOKE_TESTS[@]}" <<'PY'
import json
import sys

summary_path, tests_path, output_path, suite, xcodebuild_rc = sys.argv[1:6]
expected = sorted(sys.argv[6:])
try:
    summary = json.load(open(summary_path, encoding="utf-8"))
    tests = json.load(open(tests_path, encoding="utf-8"))
except (OSError, ValueError) as error:
    print(f"live-smoke: FAILED: the result bundle could not be parsed ({type(error).__name__})")
    sys.exit(1)

counts = {key: summary.get(key) for key in (
    "result", "totalTestCount", "passedTests", "failedTests", "skippedTests", "expectedFailures")}
cases = {}
def walk(node):
    if node.get("nodeType") == "Test Case":
        identifier = node.get("nodeIdentifier") or node.get("name") or ""
        cases.setdefault(identifier, []).append(node.get("result"))
        return
    for child in node.get("children", []) or []:
        walk(child)
for node in tests.get("testNodes", []) or []:
    walk(node)

problems = []
want = len(expected)
if counts["totalTestCount"] != want:
    problems.append(f"executed {counts['totalTestCount']} tests, expected {want}")
if counts["passedTests"] != want:
    problems.append(f"passed {counts['passedTests']}, expected {want}")
for key in ("failedTests", "skippedTests", "expectedFailures"):
    if counts[key] != 0:
        problems.append(f"{key} is {counts[key]}, expected 0")
if counts["result"] != "Passed":
    problems.append(f"bundle result is {counts['result']!r}, expected 'Passed'")
wanted_ids = {f"{suite}/{name}()": name for name in expected}
for identifier, results in sorted(cases.items()):
    if identifier not in wanted_ids:
        problems.append(f"unexpected test {identifier}")
    elif results != ["Passed"]:
        problems.append(f"{identifier} results {results}, expected ['Passed']")
for identifier in sorted(set(wanted_ids) - set(cases)):
    problems.append(f"{identifier} did not run")
if xcodebuild_rc != "0":
    problems.append(f"xcodebuild exited {xcodebuild_rc}")

record = {"counts": counts, "tests": {k: v for k, v in sorted(cases.items())},
          "xcodebuild_exit": int(xcodebuild_rc), "api_host": "app.chapterflow.ca",
          "passed": not problems, "problems": problems}
with open(output_path, "w", encoding="utf-8") as stream:
    json.dump(record, stream, indent=2, sort_keys=True)
print("live-smoke: counts " + ", ".join(f"{k}={v}" for k, v in counts.items()))
if problems:
    for problem in problems:
        print(f"live-smoke: FAILED: {problem}")
    sys.exit(1)
print(f"live-smoke: PASSED: {want} of {want} {suite} tests executed and passed, 0 skipped")
PY
