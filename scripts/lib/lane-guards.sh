#!/usr/bin/env bash
#
# lane-guards.sh — the three guards that stop a lane from lying about itself.
#
# A lane is a claim. The failure modes that make the claim worthless are not
# "the lane went red"; they are:
#
#   (a) THE LANE HANGS. A hang is not a failure. It produces no verdict, no
#       certificate and no exit code, and on a shared machine it reads as
#       "still running" for as long as anyone is willing to wait. `bounded_run`
#       gives every long step a wall clock that KILLS it and returns 124.
#   (b) THE LANE EXITS 0 HAVING CERTIFIED NOTHING. Worse than red, because it
#       is indistinguishable from a real pass. `assert_lane_certified` makes an
#       empty certification an explicit failure.
#   (c) THE LANE IS ASKED FOR SOMETHING IT CANNOT DO AND SAYS NOTHING.
#       `require_whole_number` / `require_repeat_count` refuse a count that is
#       not a count, at parse time, before any expensive work — because
#       `scripts/accessibility-matrix.sh --repeat --reduced` used to consume
#       `--reduced` as the count, hand it to `seq`, run zero times and exit 0
#       after a full build.
#
# Sourced, never executed:
#
#   . "$(dirname "${BASH_SOURCE[0]}")/lib/lane-guards.sh"
#
# so that each guard is unit-testable on its own
# (scripts/tests/test_ci_accessibility_lane.py) as well as at its call site.
# Written for bash 3.2 — no `wait -n`, no associative arrays, no `local -n`.

# require_whole_number <label> <value> [minimum]
#
# 0 when <value> is a base-10 whole number of at least <minimum> (default 1),
# 2 otherwise, with the reason on stderr. Rejects the empty string, a negative,
# a decimal, an option that was mistaken for a value, and anything else that a
# later `seq`/`[ -lt ]` would have turned into silence.
require_whole_number() {
  local label="${1-}"
  local value="${2-}"
  local minimum="${3-1}"

  case "$value" in
    '' | *[!0-9]*)
      echo "FATAL: ${label} needs a whole number, got '${value}'." >&2
      return 2
      ;;
  esac
  if [ "$value" -lt "$minimum" ]; then
    echo "FATAL: ${label} must be at least ${minimum}, got ${value}." >&2
    return 2
  fi
  return 0
}

# require_repeat_count <value>
#
# The `--repeat` special case, because the consequence is specific: zero runs
# is not a small run, it is a lane that certifies nothing and exits 0.
require_repeat_count() {
  local value="${1-}"
  if require_whole_number "--repeat" "$value" 1; then
    return 0
  fi
  echo "       A lane asked for zero — or for an unparsable number of — runs" >&2
  echo "       certifies nothing. It must fail here rather than build, run no" >&2
  echo "       tests, emit no certificate and exit 0." >&2
  return 2
}

# assert_lane_certified <runs_completed> <runs_requested> <certificates_seen> <certificates_expected_per_run>
#
# The post-condition of a lane, asserted rather than assumed: every requested
# run happened, and every run certified what it is supposed to certify.
#
# 0 when the lane did what it claims, 1 when it did not, 2 when the counts it
# was handed are not counts. Deliberately independent of HOW the runs were
# driven, so a future edit that reintroduces a zero-iteration loop fails here
# instead of exiting 0.
assert_lane_certified() {
  local completed="${1-}"
  local requested="${2-}"
  local seen="${3-}"
  local expected_each="${4-}"
  local argument

  for argument in "$completed" "$requested" "$seen" "$expected_each"; do
    case "$argument" in
      '' | *[!0-9]*)
        echo "FATAL: assert_lane_certified needs four whole numbers, got '${argument}'." >&2
        return 2
        ;;
    esac
  done

  if [ "$expected_each" -lt 1 ]; then
    echo "FATAL: a lane that expects zero certificates per run certifies nothing" >&2
    echo "       by construction. Fix the expectation, not this guard." >&2
    return 2
  fi

  if [ "$completed" -ne "$requested" ]; then
    echo "FATAL: ${completed} of ${requested} runs completed — the lane did not run" >&2
    echo "       what it was asked to run, so its result covers less than it says." >&2
    return 1
  fi

  local expected_total=$((requested * expected_each))
  if [ "$seen" -lt "$expected_total" ]; then
    echo "FATAL: ${seen} certificates emitted, ${expected_total} expected" >&2
    echo "       (${requested} run(s) x ${expected_each} certifying class(es)) —" >&2
    echo "       the lane certified less than it claims." >&2
    return 1
  fi

  if [ "$seen" -eq 0 ]; then
    echo "FATAL: the lane emitted no certificate at all. Nothing was certified," >&2
    echo "       which is a failure and never a pass." >&2
    return 1
  fi

  return 0
}

# bounded_run <seconds> <label> <command> [args...]
#
# Runs <command> with a wall clock. Returns the command's own status when it
# finishes inside the bound, and 124 when it does not — after killing it, first
# with TERM and then, five seconds later, with KILL.
#
# Redirections belong on the bounded_run call; the child inherits them:
#
#   bounded_run 2400 "build-for-testing" xcodebuild build-for-testing … >"$log" 2>&1
#
# REDIRECT TO A FILE; NEVER `$(bounded_run …)`. The kill reaches the process
# this function started, not that process's own descendants. A surviving
# grandchild keeps every inherited file descriptor open, so a command
# substitution around bounded_run blocks until the grandchild exits — which can
# be long after the bound fired, and is the exact hang the bound exists to
# remove. bounded_run itself still returns 124 on time; it is the substitution
# that waits. Write to a file (or /dev/null) and read the file afterwards. This
# is pinned by test_ci_accessibility_lane.py.
#
# The bound itself must be a whole number of seconds of at least 1: a bound of
# "" or 0 would be a bound that never fires, which is the hang this exists to
# remove. The kill is recorded through a sentinel file (in
# BOUNDED_RUN_STATE_DIR, default $TMPDIR) rather than inferred from the exit
# status, because a command that exits 143 on its own must not be reported as a
# timeout.
bounded_run() {
  local seconds="${1-}"
  local label="${2-}"

  if [ $# -lt 3 ]; then
    echo "FATAL: bounded_run needs <seconds> <label> <command> [args...]." >&2
    return 2
  fi
  shift 2

  require_whole_number "bounded_run bound (seconds)" "$seconds" 1 || return 2

  local state_dir="${BOUNDED_RUN_STATE_DIR:-${TMPDIR:-/tmp}}"
  mkdir -p "$state_dir" 2>/dev/null || {
    echo "FATAL: bounded_run cannot write to ${state_dir}." >&2
    return 2
  }
  local sentinel="${state_dir}/.bounded-run-killed.$$.${RANDOM}"
  rm -f "$sentinel"

  "$@" &
  local child=$!

  (
    local waited=0
    while [ "$waited" -lt "$seconds" ]; do
      kill -0 "$child" 2>/dev/null || exit 0
      sleep 1
      waited=$((waited + 1))
    done
    kill -0 "$child" 2>/dev/null || exit 0
    : >"$sentinel"
    kill -TERM "$child" 2>/dev/null
    sleep 5
    kill -KILL "$child" 2>/dev/null
  ) &
  local watchdog=$!

  wait "$child"
  local status=$?

  kill -TERM "$watchdog" 2>/dev/null
  wait "$watchdog" 2>/dev/null

  if [ -f "$sentinel" ]; then
    rm -f "$sentinel"
    echo "FATAL: ${label} exceeded its ${seconds}s bound and was killed." >&2
    echo "       A step that hangs reports nothing; this reports a failure." >&2
    return 124
  fi
  rm -f "$sentinel"
  return "$status"
}
