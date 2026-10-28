#!/usr/bin/env bash
set -euo pipefail

# verify-app-intents-metadata.sh <build-products-dir>
#
# Reads the App Intents metadata Xcode extracted into the BUILT products and
# fails unless (W4-WIDGETS-INTENTS, Invariants 15, 16, 19 and CL-104):
#   - ChapterFlow.app/Metadata.appintents/extract.actionsdata exists and lists
#     exactly 3 App Shortcuts (`autoShortcuts`; CR1-release-binary-hygiene-02);
#   - ChapterFlow.app/PlugIns/ChapterflowWidgets.appex has its own
#     extract.actionsdata;
#   - no forbidden action is discoverable in either bundle: LogDailyReadingIntent
#     (CR2-...-14) and the three unregistered control intents (CL-104);
#   - the app offers no ChapterFlow Focus filter at all (CL-106 default: no
#     action carrying the FocusConfiguration system protocol, which is how a
#     SetFocusFilterIntent is extracted, and no ReadingFocusFilter by name);
#   - the app's App Shortcuts provider is the one IntentDonationManager.update()
#     looks up: its `autoShortcutProviderMangledName` equals the
#     `shippingProviderMangledName` literal in ChapterFlowShortcutsProvider.swift.
# A missing bundle or metadata file is a failure, never a pass. It prints every
# check it ran. Use it on Debug and Release products alike: extraction runs per
# configuration.

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <build-products-dir>   (e.g. DerivedData/Build/Products/Release-iphonesimulator)" >&2
  exit 64
fi

products="$1"
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
donation_source="$repo_root/Packages/AppFeature/Sources/AppFeature/Intents/ChapterFlowShortcutsProvider.swift"
app="$products/ChapterFlow.app"
widget="$app/PlugIns/ChapterflowWidgets.appex"

if [[ ! -d "$app" ]]; then
  echo "FAIL: no ChapterFlow.app under $products; nothing was checked" >&2
  exit 1
fi
if [[ ! -d "$widget" ]]; then
  echo "FAIL: no embedded ChapterflowWidgets.appex under $app; nothing was checked" >&2
  exit 1
fi

python3 -I - "$app/Metadata.appintents/extract.actionsdata" \
  "$widget/Metadata.appintents/extract.actionsdata" "$donation_source" <<'PY'
import json
import re
import sys

app_path, widget_path, donation_source = sys.argv[1], sys.argv[2], sys.argv[3]
FORBIDDEN = (
    "LogDailyReadingIntent",
    "StartReadingControlIntent",
    "StartReviewControlIntent",
    "ToggleAudioControlIntent",
)
EXPECTED_SHORTCUTS = 3
failures = []


def load(label, path):
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        failures.append(f"{label}: {path} is missing")
        print(f"FAIL: {label}: no extract.actionsdata at {path}")
        return None
    except (OSError, ValueError) as error:
        failures.append(f"{label}: {path} is unreadable ({error})")
        print(f"FAIL: {label}: unreadable extract.actionsdata ({error})")
        return None
    actions = data.get("actions")
    if not isinstance(actions, dict):
        failures.append(f"{label}: 'actions' is not an object")
        print(f"FAIL: {label}: 'actions' is missing or not an object")
        return None
    print(f"read: {label}: {path} ({len(actions)} actions)")
    return data


FOCUS_PROTOCOL = "com.apple.link.systemProtocol.FocusConfiguration"


def is_focus_filter(identifier, action):
    # A SetFocusFilterIntent is extracted with the FocusConfiguration system
    # protocol (seen in the base build's ReadingFocusFilter record); the deleted
    # filter is also refused by name, whatever the extractor records.
    protocols = json.dumps([action.get(key) for key in
                            ("systemProtocols", "systemProtocolMetadata", "systemProtocolMetadataV2")])
    return identifier == "ReadingFocusFilter" or FOCUS_PROTOCOL in protocols


def check_forbidden(label, actions):
    for name in FORBIDDEN:
        action = actions.get(name)
        if action is None:
            print(f"ok: {label}: {name} is not declared")
        elif action.get("isDiscoverable") is False:
            print(f"ok: {label}: {name} is declared with isDiscoverable=false")
        else:
            failures.append(f"{label}: {name} is discoverable ({action.get('isDiscoverable')!r})")
            print(f"FAIL: {label}: {name} isDiscoverable={action.get('isDiscoverable')!r}")


app = load("ChapterFlow.app", app_path)
widget = load("ChapterflowWidgets.appex", widget_path)

if app is not None:
    shortcuts = app.get("autoShortcuts")
    count = len(shortcuts) if isinstance(shortcuts, list) else None
    if count == EXPECTED_SHORTCUTS:
        print(f"ok: ChapterFlow.app: autoShortcuts={count}")
    else:
        failures.append(f"ChapterFlow.app: autoShortcuts={count!r}, expected {EXPECTED_SHORTCUTS}")
        print(f"FAIL: ChapterFlow.app: autoShortcuts={count!r}, expected {EXPECTED_SHORTCUTS}")
    provider = app.get("autoShortcutProviderMangledName")
    try:
        with open(donation_source, encoding="utf-8") as handle:
            found = re.findall(r'shippingProviderMangledName\s*=\s*"([^"]+)"', handle.read())
    except OSError as error:
        found = []
        print(f"FAIL: cannot read {donation_source} ({error})")
    if len(found) == 1 and provider == found[0]:
        print(f"ok: ChapterFlow.app: provider {provider} is the one IntentDonationManager looks up")
    else:
        failures.append(f"ChapterFlow.app: provider {provider!r} vs IntentDonationManager {found!r}")
        print(f"FAIL: ChapterFlow.app: autoShortcutProviderMangledName={provider!r}, "
              f"IntentDonationManager.shippingProviderMangledName={found!r}")
    actions = app["actions"]
    check_forbidden("ChapterFlow.app", actions)
    focus = sorted(name for name, action in actions.items() if is_focus_filter(name, action))
    if focus:
        failures.append(f"ChapterFlow.app: offers a Focus filter {focus}")
        print(f"FAIL: ChapterFlow.app: offers a Focus filter {focus}")
    else:
        print(f"ok: ChapterFlow.app: no Focus filter among {len(actions)} actions")
    print("info: ChapterFlow.app discoverable actions: "
          + ", ".join(sorted(n for n, a in actions.items() if a.get("isDiscoverable") is not False)))

if widget is not None:
    check_forbidden("ChapterflowWidgets.appex", widget["actions"])
    print("info: ChapterflowWidgets.appex discoverable actions: "
          + (", ".join(sorted(n for n, a in widget["actions"].items() if a.get("isDiscoverable") is not False)) or "none"))

if failures:
    print(f"FAILED: {len(failures)} check(s)")
    for failure in failures:
        print(f"  - {failure}")
    sys.exit(1)
print("PASSED: App Intents metadata")
PY
