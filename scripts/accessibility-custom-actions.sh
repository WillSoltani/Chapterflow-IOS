#!/usr/bin/env bash
#
# accessibility-custom-actions.sh — the WP-AX-02 custom-action inventory gate.
#
# WHAT THIS IS FOR, STATED FIRST BECAUSE IT IS EASY TO OVERREAD.
#
# The accessibility matrix reads each surface through `XCUIElementSnapshot`.
# An action offered only through `.contextMenu`, `.swipeActions`,
# `.accessibilityActions` or a raw gesture contributes NO NODE to that capture:
# it is not an element until a long press, a swipe or the VoiceOver rotor brings
# it up. So no rule the matrix evaluates over a capture can fail on one, and
# `docs/ACCESSIBILITY-MATRIX.md` says plainly that the blind spot is
# UNCOMPENSATED — the actions themselves are verified by hand.
#
# This gate does not verify them. It enforces exactly one thing, which is the
# thing that otherwise rots: the hand-verification WORKLIST is complete and
# current. The set of source sites that create an action a plain tap cannot
# reach must equal the committed inventory, and the gate fails in BOTH
# directions — a site added, removed, moved or multiplied all fail — so the list
# in the doc cannot quietly stop describing the app.
#
# "Multiplied" means multiplied, not "on a new line". The recorded count is of
# matched OCCURRENCES, not of matched lines: a second `.contextMenu` chained
# onto the line that already carries one is a site nobody has hand-verified, and
# a line count called that pair one site and stayed green.
#
# Scope: the packages that own a certified surface, plus the app host that
# composes them. Other packages are out of scope and named as such in the doc,
# rather than being silently unscanned.
#
# Usage:
#   scripts/accessibility-custom-actions.sh            # check (exit 1 on drift)
#   scripts/accessibility-custom-actions.sh --update   # rewrite the inventory
#
# Exit codes: 0 in sync · 1 drift · 2 the gate could not measure.
#
set -o pipefail
set -u

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 2

INVENTORY_FILE="scripts/accessibility-custom-actions-inventory.txt"
MODE="${1:-check}"

# Roots that back a certified surface (docs/ACCESSIBILITY-MATRIX.md → "Certified
# surfaces"), plus the app host that composes them.
SCAN_ROOTS=(
  Packages/LibraryFeature/Sources      # Discover — Home, Library catalog, Book Detail
  Packages/ReaderFeature/Sources       # Reader — scroll, paginated, chapter end
  Packages/QuizFeature/Sources         # Quiz
  Packages/AIFeature/Sources           # Ask
  Packages/EngagementFeature/Sources   # Review — hub, question face, revealed face
  Packages/AppFeature/Sources          # composition of all of the above
  Packages/DesignSystem/Sources        # the components those surfaces are built from
  ChapterFlow                          # the app host
)

# Mechanism id -> extended regex. Ids key the inventory file, so keep them
# stable. Every one of these creates a user action that a plain tap on the
# element does not perform.
MECHANISM_IDS=(context_menu swipe_actions accessibility_action long_press drag_and_drop raw_gesture)
mechanism_regex() {
  case "$1" in
    context_menu)         printf '%s' '\.contextMenu[ ({]' ;;
    swipe_actions)        printf '%s' '\.swipeActions[ ({]' ;;
    accessibility_action) printf '%s' '\.accessibilityActions?\(|\.accessibilityActions? *\{|accessibilityAdjustableAction' ;;
    long_press)           printf '%s' 'onLongPressGesture|LongPressGesture\(' ;;
    drag_and_drop)        printf '%s' '\.draggable\(|\.dropDestination\(|\.onDrag[ ({]' ;;
    raw_gesture)          printf '%s' '\.gesture\(|\.simultaneousGesture\(|\.highPriorityGesture\(' ;;
  esac
}

# ── Refuse to measure nothing ────────────────────────────────────────────────
# A scan whose roots have moved would match zero sites and read as "in sync"
# against an inventory that is also empty of them — a vacuous pass. Every root
# must exist and hold Swift source before anything is compared.
for root in "${SCAN_ROOTS[@]}"; do
  if [ ! -d "$root" ]; then
    echo "FATAL: scan root $root does not exist — the gate cannot measure." >&2
    exit 2
  fi
  if [ -z "$(find "$root" -name '*.swift' -not -path '*/.build/*' -print -quit)" ]; then
    echo "FATAL: scan root $root holds no Swift source — the gate cannot measure." >&2
    exit 2
  fi
done

# ── Current sites ────────────────────────────────────────────────────────────
# One line per (file, mechanism): `<path> <mechanism> <count>`. Line numbers are
# deliberately NOT part of the record — they churn on every unrelated edit above
# a site, and what the worklist is about is which file offers how many of which
# mechanism.
#
# `<count>` is the number of OCCURRENCES of the mechanism in the file, which is
# why it is `grep -oE … | grep -c .` and not `grep -cE …`: `grep -c` counts
# matching LINES, so two `.contextMenu`s chained on one line recorded as `1`,
# and the gate then stayed green over a destructive action nobody had verified.
# One site per occurrence is the only count under which "multiplied inside one
# file fails" is true of every way a site can be multiplied.
current_sites() {
  local id regex
  for id in "${MECHANISM_IDS[@]}"; do
    regex="$(mechanism_regex "$id")"
    grep -rlE "$regex" "${SCAN_ROOTS[@]}" --include='*.swift' 2>/dev/null \
      | grep -v '/\.build/' \
      | grep -v '/Tests/' \
      | while IFS= read -r file; do
          printf '%s %s %s\n' \
            "$file" "$id" "$(grep -oE "$regex" "$file" | grep -c . | tr -d ' ')"
        done
  done | LC_ALL=C sort
}

CURRENT="$(current_sites)"

# Two numbers, because they are two different things and one word for both is
# how "12 sites" came to be printed over a source holding 17 of them: ROWS is
# (file, mechanism) pairs — the length of the record — and SITES is the sum of
# the counts, which is how many places a hand-verifier has to visit.
ROW_COUNT="$(printf '%s\n' "$CURRENT" | grep -c . | tr -d ' ')"
SITE_COUNT="$(printf '%s\n' "$CURRENT" | awk '{ total += $3 } END { print total + 0 }')"

write_inventory() {
  {
    echo "# WP-AX-02 — custom-action inventory: the sites the accessibility"
    echo "# matrix CANNOT see, and a reader therefore verifies by hand."
    echo "#"
    echo "# One line per (file, mechanism): <path> <mechanism> <count>, where"
    echo "# <count> is OCCURRENCES of the mechanism in the file, not lines that"
    echo "# hold one — two chained on a single line are two sites."
    echo "# scripts/accessibility-custom-actions.sh fails when this drifts in"
    echo "# EITHER direction. Regenerate with --update, and when you do, update"
    echo "# the worklist in docs/ACCESSIBILITY-MATRIX.md in the same commit:"
    echo "# a site added here is a site nobody has hand-verified yet."
    printf '%s\n' "$CURRENT"
  } >"$INVENTORY_FILE"
}

if [ "$MODE" = "--update" ]; then
  write_inventory
  echo "wrote $INVENTORY_FILE (${ROW_COUNT} rows, ${SITE_COUNT} sites)"
  exit 0
fi

if [ ! -f "$INVENTORY_FILE" ]; then
  echo "FATAL: $INVENTORY_FILE is missing — there is no worklist to check." >&2
  exit 2
fi

COMMITTED="$(grep -v '^#' "$INVENTORY_FILE" | grep -v '^[[:space:]]*$' | LC_ALL=C sort)"

if [ "$CURRENT" = "$COMMITTED" ]; then
  echo "accessibility custom-action inventory: in sync (${ROW_COUNT} rows, ${SITE_COUNT} sites)"
  exit 0
fi

echo "FAILED: the custom-action inventory no longer describes the source." >&2
echo >&2
echo "  Sites the matrix cannot see are verified BY HAND (docs/ACCESSIBILITY-MATRIX.md" >&2
echo "  → \"Actions the matrix cannot see\"). A drift here means the worklist and the" >&2
echo "  app disagree, so either an action nobody has verified is shipping or the list" >&2
echo "  names one that is gone." >&2
echo >&2
diff <(printf '%s\n' "$COMMITTED") <(printf '%s\n' "$CURRENT") \
  | sed -e 's/^</  committed, not in source: /' -e 's/^>/  in source, not committed: /' \
  | grep -E '^  (committed|in source)' >&2
echo >&2
echo "  Hand-verify each new site, add it to the worklist in the doc, then run" >&2
echo "  scripts/accessibility-custom-actions.sh --update in the same commit." >&2
exit 1
