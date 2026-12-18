#!/usr/bin/env bash
#
# design-lint.sh — token-hygiene burn-down ratchet (WP-DS-00 deliverable 8).
#
# Greps the FEATURE packages, the app sources and the widget target (NOT
# DesignSystem itself, NOT the widget's one token-definition file, NOT test
# code) for raw design literals that should instead flow through DesignSystem
# tokens, and compares the counts to a committed baseline. The baseline is the
# current count; the ratchet fails (exit 1) only when a count INCREASES, so
# existing debt is grandfathered while new raw literals are blocked.
#
# Usage:
#   scripts/design-lint.sh            # compare against baseline, ratchet
#   scripts/design-lint.sh --update   # rewrite the baseline to current counts
#
# Patterns (raw literals that bypass tokens):
#   Color(red:                  raw RGB color literals            -> Color.cf*
#   #colorLiteral               Xcode color literals              -> Color.cf*
#   .font(.system(...           hardcoded system fonts, any form  -> Font.cf / CFTextStyle
#     (covers .font(.system(size:/.system(.style), and the bare
#     Font.system(...) form used inside a .font(Font.system(...)) call)
#   RoundedRectangle(cornerRadius: <number>)   hardcoded radii     -> CFCornerRadius
#   .cornerRadius(<number>)     hardcoded radii, view-modifier form -> CFCornerRadius
#   UIImpactFeedbackGenerator   direct haptics                    -> Haptics
#
set -o pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT" || exit 2

BASELINE_FILE="scripts/design-lint-baseline.txt"
MODE="${1:-check}"

# Pattern id -> extended-regex. Keep ids stable; they key the baseline file.
PATTERN_IDS=(color_red color_literal font_system_size corner_radius_literal corner_radius_modifier ui_impact_feedback)
pattern_regex() {
  case "$1" in
    color_red)             printf '%s' 'Color\(red:' ;;
    color_literal)         printf '%s' '#colorLiteral' ;;
    # Broadened (WP-DS-00 round 3): catches every hardcoded-system-font shape,
    # not just the `.font(.system(size:` subset — `.font(.system(.title, ...))`,
    # `.font(.system(size: n, weight:))`, and the bare `Font.system(...)` form
    # (as in `.font(Font.system(size: 8))`) all bypass Font.cf / CFTextStyle.
    font_system_size)      printf '%s' '\.font\(\.system\(|Font\.system\(' ;;
    corner_radius_literal) printf '%s' 'cornerRadius: *[0-9]' ;;
    # Broadened (WP-DS-00 round 3): the `.cornerRadius(N)` view-modifier form
    # is a separate raw-literal shape from `RoundedRectangle(cornerRadius:)`
    # and was previously invisible to this ratchet.
    corner_radius_modifier) printf '%s' '\.cornerRadius\(' ;;
    ui_impact_feedback)    printf '%s' 'UIImpactFeedbackGenerator' ;;
  esac
}

# Search roots: every feature package except DesignSystem, plus the app host
# and the widget/Live Activity target (W4-WIDGETS-INTENTS, CL-102).
scan_roots() {
  local d name
  for d in Packages/*/; do
    name="$(basename "$d")"
    [ "$name" = "DesignSystem" ] && continue
    printf '%s\n' "$d"
  done
  printf '%s\n' "ChapterFlow"
  printf '%s\n' "ChapterflowWidgets"
}

# The widget target cannot link DesignSystem (RF4), so it mirrors the tokens it
# needs in ONE file. That file is exempt the way DesignSystem is, and it is the
# only exemption: exactly one path, matched at the start of grep's output line.
WIDGET_TOKEN_FILE="ChapterflowWidgets/WidgetDesignTokens.swift"
if [ ! -f "$WIDGET_TOKEN_FILE" ]; then
  # A renamed token file would otherwise put its literals into the counts, or a
  # renamed target would drop the widget root silently. Fail loudly instead.
  echo "design-lint: exempt token file $WIDGET_TOKEN_FILE is missing" >&2
  exit 2
fi

count_pattern() {
  local regex="$1"
  # shellcheck disable=SC2046
  grep -rnE "$regex" $(scan_roots) --include='*.swift' 2>/dev/null \
    | grep -v '/\.build/' \
    | grep -v '/Tests/' \
    | grep -v '/Test/' \
    | grep -v "^${WIDGET_TOKEN_FILE//./\\.}:" \
    | wc -l | tr -d ' '
}

# Compute current counts.
declare -a CURRENT
for id in "${PATTERN_IDS[@]}"; do
  CURRENT+=("$id $(count_pattern "$(pattern_regex "$id")")")
done

write_baseline() {
  {
    echo "# design-lint baseline — raw-literal counts per pattern (burn-down ratchet)."
    echo "# Regenerate with: scripts/design-lint.sh --update"
    for line in "${CURRENT[@]}"; do
      echo "$line"
    done
  } > "$BASELINE_FILE"
  echo "Baseline written to $BASELINE_FILE:"
  printf '  %s\n' "${CURRENT[@]}"
}

if [ "$MODE" = "--update" ]; then
  write_baseline
  exit 0
fi

if [ ! -f "$BASELINE_FILE" ]; then
  echo "No baseline found; creating one (current counts = baseline)."
  write_baseline
  exit 0
fi

# Compare.
status=0
echo "design-lint: comparing feature-package literal counts to baseline"
for line in "${CURRENT[@]}"; do
  id="${line%% *}"
  cur="${line##* }"
  base="$(awk -v k="$id" '$1==k {print $2}' "$BASELINE_FILE")"
  base="${base:-0}"
  if [ "$cur" -gt "$base" ]; then
    echo "  FAIL  $id: $cur (baseline $base) — new raw literals introduced"
    status=1
  elif [ "$cur" -lt "$base" ]; then
    echo "  IMPROVED  $id: $cur (baseline $base) — run --update to ratchet down"
  else
    echo "  ok    $id: $cur"
  fi
done

if [ "$status" -ne 0 ]; then
  echo "design-lint: FAILED — replace raw literals with DesignSystem tokens."
fi
exit "$status"
