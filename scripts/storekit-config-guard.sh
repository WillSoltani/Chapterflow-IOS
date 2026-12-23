#!/usr/bin/env bash
#
# scripts/storekit-config-guard.sh — StoreKit product ids and configuration placement.
#
# WHERE THE STOREKIT CONFIGURATION IS USED
#   Config/StoreKit/ChapterFlow.storekit is for LOCAL use only: for manual StoreKit testing,
#   and as the prices that `scripts/appstore/capture-screenshots.sh --set
#   subscription-review` requires on the App Review image, which is taken by hand.
#   It is wired to no scheme, no test plan and no CI job, and nothing runs a purchase
#   against it, so nothing here is purchase-flow coverage. To test with it by hand,
#   pick it locally in Xcode (Edit Scheme > Run > Options > StoreKit Configuration)
#   and do not commit that scheme change. It lives outside the synchronized
#   ChapterFlow/ folder and has no target membership, so no built product copies it.
#   Never run scripts/add_testsupport_files.rb: it re-adds the file to the app target.
#
# WHAT THIS SCRIPT CHECKS (exactly this, nothing more)
#   No arguments (static check, run from any directory):
#     1. Secrets.example.xcconfig sets SK_MONTHLY_PRODUCT_ID = com.chapterflow.pro.monthly,
#        SK_ANNUAL_PRODUCT_ID = com.chapterflow.pro.annual and an empty
#        SK_ANNUAL_UPFRONT_PRODUCT_ID (OD-05), each exactly once, and no other
#        SK_*_PRODUCT_ID key.
#     2. Config/StoreKit/ChapterFlow.storekit declares exactly those two product ids,
#        as auto-renewable subscriptions with "familyShareable": false, and no other
#        product of any kind. It also mirrors the App Store Connect record (OD-04,
#        OD-36): exactly one subscription group, whose "id" is the string "22211821";
#        com.chapterflow.pro.monthly has "displayPrice" "7.99" and
#        "recurringSubscriptionPeriod" "P1M"; com.chapterflow.pro.annual has
#        "displayPrice" "44.99" and "recurringSubscriptionPeriod" "P1Y". No
#        localization text (every string field except "locale" in the group's and
#        each subscription's "localizations") states a price or a saving: a "%",
#        the word "percent", a currency sign ($ € £ ¥), an amount with two decimals
#        (such as 44.99), or the words save, saves, saving, savings, discount* or
#        cheaper, in any case. The app shows prices only through
#        Product.displayPrice, so a written figure could only drift.
#     3. No *.storekit file exists under the synchronized app folder ChapterFlow/.
#     4. No shared scheme (*.xcscheme) and no *.xctestplan mentions a .storekit file,
#        which is what keeps the "wired to no scheme" sentence above true.
#   One or more paths to built bundles (*.app):
#     each path must be a built bundle: a directory with an Info.plist and the
#     non-empty executable its CFBundleExecutable names. The whole tree under it (its
#     PlugIns, Extensions, Watch and any nested bundle included) must contain no
#     *.storekit file. A missing path, an empty directory or a bundle without its
#     executable fails, naming what is missing: an unbuilt bundle is unknown, not clean.
#
#   Wired into CI: the Release Build job of .github/workflows/pr-v2.yml runs the
#   no-argument check and then bundle mode on Release-iphoneos/ChapterFlow.app.
#
# Exit status: 0 = every check passed; 1 = a check failed; 2 = usage or a missing input.
#
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

MONTHLY="com.chapterflow.pro.monthly"
ANNUAL="com.chapterflow.pro.annual"
# App Store Connect record (OD-04, OD-36): subscription group and US prices.
ASC_GROUP_ID="22211821"
MONTHLY_PRICE="7.99"
ANNUAL_PRICE="44.99"

if [[ $# -gt 0 ]]; then
  status=0
  for bundle in "$@"; do
    if [[ ! -d "$bundle" ]]; then
      echo "✗ bundle not found (unknown, not clean): $bundle" >&2
      status=2
      continue
    fi
    # A built bundle has an Info.plist and the executable it names; an empty or
    # half-built directory is unknown, not clean (V2-20).
    if [[ ! -f "$bundle/Info.plist" ]]; then
      echo "✗ not a built bundle (unknown, not clean): missing Info.plist $bundle/Info.plist" >&2
      status=2
      continue
    fi
    executable="$(python3 -c 'import plistlib, sys
try:
    with open(sys.argv[1], "rb") as stream:
        value = plistlib.load(stream).get("CFBundleExecutable")
except Exception:
    value = None
print(value if isinstance(value, str) else "")' "$bundle/Info.plist")"
    if [[ -z "$executable" || "$executable" == */* ]]; then
      echo "✗ not a built bundle (unknown, not clean): Info.plist names no CFBundleExecutable in $bundle/Info.plist" >&2
      status=2
      continue
    fi
    if [[ ! -f "$bundle/$executable" || ! -s "$bundle/$executable" ]]; then
      echo "✗ not a built bundle (unknown, not clean): missing executable $bundle/$executable (CFBundleExecutable in $bundle/Info.plist)" >&2
      status=2
      continue
    fi
    hits="$(find "$bundle" -iname '*.storekit' -print)"
    nested="$(find "$bundle" -mindepth 1 \( -name '*.appex' -o -name '*.app' -o -name '*.framework' \) -type d | wc -l | tr -d ' ')"
    if [[ -n "$hits" ]]; then
      echo "✗ StoreKit configuration shipped inside $bundle:" >&2
      printf '%s\n' "$hits" >&2
      [[ $status -eq 0 ]] && status=1
    else
      echo "✓ no *.storekit in $bundle ($nested nested bundles scanned)"
    fi
  done
  exit "$status"
fi

python3 - "$REPO" "$MONTHLY" "$ANNUAL" "$ASC_GROUP_ID" "$MONTHLY_PRICE" "$ANNUAL_PRICE" <<'PY'
import json, os, re, sys

repo, monthly, annual, group_id, monthly_price, annual_price = sys.argv[1:7]
problems = []

# 1. Secrets.example.xcconfig
xcconfig = os.path.join(repo, "Secrets.example.xcconfig")
expected = {
    "SK_MONTHLY_PRODUCT_ID": monthly,
    "SK_ANNUAL_PRODUCT_ID": annual,
    "SK_ANNUAL_UPFRONT_PRODUCT_ID": "",
}
seen = {}
try:
    lines = open(xcconfig, encoding="utf-8").read().splitlines()
except OSError as exc:
    print(f"✗ cannot read {xcconfig}: {exc}", file=sys.stderr)
    sys.exit(2)
for number, line in enumerate(lines, 1):
    if line.lstrip().startswith("//"):
        continue
    match = re.match(r"^\s*(SK_[A-Z_]*PRODUCT_ID)\s*=(.*)$", line)
    if not match:
        continue
    value = match.group(2).split("//", 1)[0].strip()
    seen.setdefault(match.group(1), []).append((number, value))
for key, values in sorted(seen.items()):
    if key not in expected:
        problems.append(f"Secrets.example.xcconfig:{values[0][0]} unexpected key {key}")
for key, want in expected.items():
    values = seen.get(key, [])
    if len(values) != 1:
        problems.append(f"Secrets.example.xcconfig sets {key} {len(values)} times (expected once)")
    elif values[0][1] != want:
        problems.append(
            f"Secrets.example.xcconfig:{values[0][0]} {key} = '{values[0][1]}' (expected '{want}')"
        )

# 2. Config/StoreKit/ChapterFlow.storekit
storekit = os.path.join(repo, "Config", "StoreKit", "ChapterFlow.storekit")
try:
    config = json.load(open(storekit, encoding="utf-8"))
except (OSError, ValueError) as exc:
    print(f"✗ cannot read {storekit}: {exc}", file=sys.stderr)
    sys.exit(2)
for kind in ("products", "nonConsumableProducts", "nonRenewingSubscriptionProducts"):
    extra = config.get(kind) or []
    if extra:
        ids = [p.get("productID") for p in extra if isinstance(p, dict)]
        problems.append(f"ChapterFlow.storekit {kind} must be empty, has {ids}")
subscriptions = [
    sub
    for group in config.get("subscriptionGroups") or []
    for sub in group.get("subscriptions") or []
]
ids = [sub.get("productID") for sub in subscriptions]
if sorted(ids) != sorted([monthly, annual]):
    problems.append(f"ChapterFlow.storekit subscription ids {ids} (expected exactly {[monthly, annual]})")
for sub in subscriptions:
    if sub.get("familyShareable") is not False:
        problems.append(
            f"ChapterFlow.storekit {sub.get('productID')} familyShareable = "
            f"{sub.get('familyShareable')!r} (expected false; Family Sharing is off, OD-05)"
        )
    if sub.get("type") != "RecurringSubscription":
        problems.append(f"ChapterFlow.storekit {sub.get('productID')} type = {sub.get('type')!r}")

# 2b. The App Store Connect record: one group 22211821, each id at its price and period.
groups = config.get("subscriptionGroups")
if not isinstance(groups, list) or len(groups) != 1:
    count = len(groups) if isinstance(groups, list) else groups
    problems.append(f"ChapterFlow.storekit has {count!r} subscription groups (expected exactly one)")
for group in groups if isinstance(groups, list) else []:
    if group.get("id") != group_id:
        problems.append(
            f"ChapterFlow.storekit subscription group id = {group.get('id')!r} "
            f"(expected {group_id!r}, the App Store Connect group)"
        )
catalogue = {monthly: (monthly_price, "P1M"), annual: (annual_price, "P1Y")}
for sub in subscriptions:
    want = catalogue.get(sub.get("productID"))
    if want is None:
        continue
    for field, expected_value in zip(("displayPrice", "recurringSubscriptionPeriod"), want):
        if sub.get(field) != expected_value:
            problems.append(
                f"ChapterFlow.storekit {sub.get('productID')} {field} = {sub.get(field)!r} "
                f"(expected {expected_value!r}, App Store Connect)"
            )

# 2c. No localization text states a price or a saving.
price_or_saving = re.compile(
    r"%|percent|[$€£¥]|\b\d+[.,]\d{2}\b|\b(?:save|saves|saving|savings|discount\w*|cheaper)\b",
    re.IGNORECASE,
)
for group in groups if isinstance(groups, list) else []:
    owners = [(f"group {group.get('id')}", group)]
    owners += [(str(sub.get("productID")), sub) for sub in group.get("subscriptions") or []]
    for owner, item in owners:
        for entry in item.get("localizations") or []:
            for field, value in entry.items():
                if field != "locale" and isinstance(value, str) and price_or_saving.search(value):
                    problems.append(
                        f"ChapterFlow.storekit {owner} localization {field} states a price or a saving: {value!r}"
                    )

# 3. No StoreKit configuration inside the synchronized app folder.
for root, _dirs, files in os.walk(os.path.join(repo, "ChapterFlow")):
    for name in files:
        if name.lower().endswith(".storekit"):
            problems.append(f"{os.path.relpath(os.path.join(root, name), repo)} is inside the synchronized app folder")

# 4. No scheme or test plan wires a StoreKit configuration.
scanned = 0
for root, dirs, files in os.walk(repo):
    dirs[:] = [d for d in dirs if not d.startswith(".") and d not in ("DerivedData", "node_modules")]
    for name in files:
        if name.endswith((".xcscheme", ".xctestplan")):
            path = os.path.join(root, name)
            scanned += 1
            if ".storekit" in open(path, encoding="utf-8", errors="replace").read().lower():
                problems.append(f"{os.path.relpath(path, repo)} references a .storekit file")
if scanned == 0:
    problems.append("no *.xcscheme or *.xctestplan found to check (unknown, not clean)")

if problems:
    for problem in problems:
        print(f"✗ {problem}", file=sys.stderr)
    sys.exit(1)
print(f"✓ product ids are the OD-05 set in Secrets.example.xcconfig and ChapterFlow.storekit "
      f"({monthly}, {annual}; upfront empty; familyShareable false)")
print(f"✓ ChapterFlow.storekit mirrors App Store Connect: group {group_id}, "
      f"{monthly} {monthly_price} P1M, {annual} {annual_price} P1Y; no price or saving in localizations")
print(f"✓ no *.storekit under ChapterFlow/; {scanned} schemes/test plans reference none")
PY
