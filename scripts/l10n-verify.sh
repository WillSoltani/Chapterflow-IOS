#!/usr/bin/env bash
#
# scripts/l10n-verify.sh — P10.11 Localization
#
# Static "no missing keys" proof for CI / pre-PR. Re-runs the extraction and
# asserts the committed catalogs are already in sync with the source — i.e. every
# extractable user-facing literal is present (nothing missing) and the generator
# is idempotent (no churn). Also fails if any catalog contains a `stale` string
# (a key no longer produced by source), which would mean drift.
#
# Usage:
#   scripts/l10n-verify.sh          # full: build + extract + assert clean
#   SKIP_BUILD=1 scripts/l10n-verify.sh   # reuse an existing .l10n-derived build
#
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"

CATALOGS=(
  "ChapterFlow/Localizable.xcstrings"
  "ChapterflowWidgets/Localizable.xcstrings"
  "NotificationContent/Localizable.xcstrings"
  "ShareExtension/Localizable.xcstrings"
  "ActionExtension/Localizable.xcstrings"
)

echo "▸ Re-running extraction to verify catalogs are in sync…"
SKIP_BUILD="${SKIP_BUILD:-0}" bash "$REPO/scripts/l10n-extract.sh" >/dev/null

status=0

# 1. Idempotency / completeness: no uncommitted change after a fresh extract.
if git diff --quiet -- "${CATALOGS[@]}"; then
  echo "✓ catalogs in sync — no missing keys, generator is idempotent"
else
  echo "✗ catalogs changed after extraction — run scripts/l10n-extract.sh and commit:"
  git --no-pager diff --stat -- "${CATALOGS[@]}"
  status=1
fi

# 2. No stale entries left behind.
for c in "${CATALOGS[@]}"; do
  stale=$(python3 -c "
import json,sys
d=json.load(open('$c'))
n=0
for k,v in d.get('strings',{}).items():
    for loc in v.get('localizations',{}).values():
        if loc.get('stringUnit',{}).get('state')=='stale': n+=1
print(n)
")
  if [[ "$stale" != "0" ]]; then
    echo "✗ $c has $stale stale entr(y/ies)"
    status=1
  fi
done
[[ "$status" == "0" ]] && echo "✓ no stale entries"

# 3. Every catalog must actually COMPILE to a strings table.
# A catalog can be complete, in sync and stale-free and still emit nothing:
# `xcstringstool compile` writes a .strings only for `state: "translated"`, and
# it reports success either way. That is not a hypothetical — it is how every
# catalog in this repository shipped for two rounds. Cheap (~0.2s each) and
# bounded (the tool exits; nothing here waits).
compiled="$(mktemp -d)"
for c in "${CATALOGS[@]}"; do
  out="$compiled/$(dirname "$c")"
  mkdir -p "$out"
  if ! xcrun xcstringstool compile -o "$out" "$c"; then
    echo "✗ $c failed to compile"
    status=1
    continue
  fi
  if ! find "$out" -name '*.strings' -type f | grep -q .; then
    echo "✗ $c compiled to NOTHING — run scripts/l10n-seal-source-language.py"
    status=1
  fi
done
rm -rf "$compiled"
[[ "$status" == "0" ]] && echo "✓ every catalog compiles to a strings table"

exit $status
