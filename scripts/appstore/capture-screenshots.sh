#!/bin/bash
# Run under the exclusive simulator lock. The scratch directory keeps evidence for every attempt.
#
# --set iphone-6.9 and --set ipad-13 write the listing sets under docs/appstore/screenshots.
# --set subscription-review writes docs/appstore/subscription-review/paywall.png, the purchase
# screen that App Review gets with each subscription. It is never part of a listing set. Its plans
# come from Apple's sandbox, and their names and prices must be those of the local StoreKit configuration.
set -euo pipefail
set -m

fail() { echo "ERROR: $*" >&2; exit 1; }

device= set_name= scratch= derived=
while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] && [ -n "$2" ] || fail "missing value for $1"
    case "$1" in
        --device) device="$2" ;;
        --set) set_name="$2" ;;
        --scratch) scratch="$2" ;;
        -derivedDataPath) derived="$2" ;;
        *) fail "unknown argument $1" ;;
    esac
    shift 2
done
case "$set_name:$device" in
    'iphone-6.9:iPhone 17 Pro Max'|'ipad-13:iPad Pro 13-inch (M5)') suite=AppStoreScreenshotTests ;;
    'subscription-review:iPhone 17 Pro Max') suite=AppReviewScreenshotTests ;;
    *) fail "choose --device and its corresponding --set (iphone-6.9, ipad-13 or subscription-review)" ;;
esac
[ -d "$scratch" ] && [ -n "$derived" ] || fail "provide an existing --scratch and -derivedDataPath"

repo="$(cd "$(dirname "$0")/../.." && pwd -P)"
cd "$repo"
scratch="$(cd "$scratch" && pwd -P)"
derived="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$derived")"
case "$derived" in "$scratch/"*) ;; *) fail "DerivedData must be under scratch" ;; esac
run="$(mktemp -d "$scratch/capture-$set_name.XXXXXX")"
mkdir -p "$run/tmp" "$scratch/package-cache"
export TMPDIR="$run/tmp" PYTHONDONTWRITEBYTECODE=1
echo "Capture evidence: $run"

# Isolate each external phase in a process group, including the xcodebuild children.
# Use a file redirection for captured output so no descendant can keep a pipe open.
bounded() {
    local seconds="$1" phase="$2" pid deadline status=0
    shift 2
    "$@" &
    pid=$!
    deadline=$((SECONDS + seconds))
    while kill -0 "$pid" 2>/dev/null; do
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "ERROR: $phase exceeded its ${seconds}s bound" >&2
            kill -TERM -- "-$pid" 2>/dev/null || true
            sleep 5
            kill -KILL -- "-$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
            return 124
        fi
        sleep 1
    done
    wait "$pid" || status=$?
    return "$status"
}

clean_inputs() {
    git status --porcelain --untracked-files=all -- . \
        ':(exclude)docs/appstore/screenshots/iphone-6.9/**' \
        ':(exclude)docs/appstore/screenshots/ipad-13/**' \
        ':(exclude)docs/appstore/subscription-review/paywall.png' > "$run/git-status"
    [ ! -s "$run/git-status" ] || fail "capture inputs have uncommitted changes (see $run/git-status)"
}
bounded 30 "capture input cleanliness" clean_inputs
bounded 30 "source revision" git rev-parse --verify HEAD > "$run/revision"
read -r revision < "$run/revision"

bounded 30 "capture plan" python3 - "$repo" "$set_name" "$run/slugs.json" > "$run/plan-count" <<'PY'
import json
from pathlib import Path
import sys

repo = Path(sys.argv[1])
sys.path.insert(0, str(repo / "scripts/appstore"))
from verify_screenshots import SCREENSHOT_ROOT, load_plan, required_sets

set_name = sys.argv[2]
if set_name == "subscription-review":
    slugs = ["paywall"]
else:
    if set_name not in required_sets(repo):
        sys.exit(f"{set_name} is outside the app's targeted device family")
    slugs = load_plan(repo / SCREENSHOT_ROOT)
    if not 3 <= len(slugs) <= 10:
        sys.exit("Capture requires a plan with 3–10 slugs")
Path(sys.argv[3]).write_text(json.dumps(slugs))
print(len(slugs))
PY
read -r expected < "$run/plan-count"

bounded 120 "simulator lookup" xcrun simctl list devices available -j > "$run/devices.json"
bounded 30 "simulator selection" python3 - "$run/devices.json" "$device" > "$run/device-id" <<'PY'
import json
import sys

with open(sys.argv[1]) as source:
    inventory = json.load(source)["devices"]
matches = [
    item for runtime, devices in inventory.items() if ".iOS-" in runtime
    for item in devices if item["name"] == sys.argv[2] and item["isAvailable"]
]
if len(matches) != 1 or matches[0]["state"] != "Shutdown":
    sys.exit("Expected one available, shut-down simulator with this exact name")
print(matches[0]["udid"])
PY
read -r udid < "$run/device-id"

boot_started=0
cleanup() {
    local status=$?
    if [ "$boot_started" -eq 1 ]; then
        bounded 120 "clear status bar" xcrun simctl status_bar "$udid" clear || status=1
        bounded 120 "shut down capture simulator" xcrun simctl shutdown "$udid" || status=1
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
boot_started=1
bounded 120 "simulator boot" xcrun simctl boot "$udid"
bounded 300 "simulator ready" xcrun simctl bootstatus "$udid" -b

for bundle in com.chapterflow.ios com.chapterflow.ios.uitests.xctrunner; do
    found=0
    bounded 120 "find $bundle" xcrun simctl get_app_container "$udid" "$bundle" app \
        > "$run/$bundle.before" 2>&1 || found=$?
    case "$found" in
        0) bounded 120 "uninstall $bundle" xcrun simctl uninstall "$udid" "$bundle" ;;
        2) ;; # simctl ENOENT when the bundle has no application container
        *) fail "could not check $bundle (exit $found, see $run/$bundle.before)" ;;
    esac
done

bounded 120 "override status bar" xcrun simctl status_bar "$udid" override \
    --time '9:41' --dataNetwork wifi --wifiMode active --wifiBars 3 \
    --cellularMode active --cellularBars 4 --batteryState discharging --batteryLevel 100

result="$run/capture.xcresult"
test_exit=0
bounded 3600 "App Store capture tests" env -u CF_REAL_API -u TEST_RUNNER_CF_REAL_API \
    TEST_RUNNER_CF_APPSTORE_SCREENSHOTS=1 \
    TEST_RUNNER_CF_STOREKIT_CONFIGURATION="$repo/Config/StoreKit/ChapterFlow.storekit" xcodebuild test \
    -project ChapterFlow.xcodeproj -scheme ChapterFlow -configuration Debug \
    -destination "platform=iOS Simulator,id=$udid" -derivedDataPath "$derived" \
    -resultBundlePath "$result" -parallel-testing-enabled NO -test-timeouts-enabled YES \
    -only-testing:"ChapterFlowUITests/$suite" \
    -packageCachePath "$scratch/package-cache" -skipPackageUpdates -onlyUsePackageVersionsFromResolvedFile \
    -skipPackagePluginValidation -skipMacroValidation \
    CODE_SIGN_IDENTITY='' CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
    > "$run/xcodebuild.log" 2>&1 || test_exit=$?
[ -d "$result" ] || fail "xcodebuild exit $test_exit produced no result bundle (see $run/xcodebuild.log)"
bounded 120 "read result summary" xcrun xcresulttool get test-results summary --path "$result" > "$run/summary.json"
bounded 30 "certify capture counts" python3 - "$run/summary.json" "$expected" <<'PY'
import json
import sys

with open(sys.argv[1]) as source:
    summary = json.load(source)
want = int(sys.argv[2])
total = summary["totalTestCount"]
print(f"executed {total} of {want}; passed {summary['passedTests']}, "
      f"failed {summary['failedTests']}, skipped {summary['skippedTests']}")
if (total, summary["passedTests"], summary["failedTests"], summary["skippedTests"]) != (want, want, 0, 0):
    sys.exit(1)
PY
[ "$test_exit" -eq 0 ] || fail "xcodebuild exited $test_exit (see $run/xcodebuild.log)"

bounded 120 "export attachments" xcrun xcresulttool export attachments --path "$result" --output-path "$run/export"
mkdir "$run/set"
bounded 30 "match exported attachments to the plan" python3 - "$repo" "$run" > "$run/flatten.tsv" <<'PY'
import json
from pathlib import Path
import sys

repo, run = map(Path, sys.argv[1:])
sys.path.insert(0, str(repo / "scripts/appstore"))
from verify_screenshots import check_labels

export = run / "export"
slugs = json.loads((run / "slugs.json").read_text())
needed = set(slugs) | {f"{slug}-labels" for slug in slugs}
matches = {}
for test in json.loads((export / "manifest.json").read_text()):
    for entry in test["attachments"]:
        # xcresulttool appends the attachment index and an activity UUID.
        # Plan slugs contain hyphens, so the first underscore starts that suffix.
        name = Path(entry["suggestedHumanReadableName"]).stem.partition("_")[0]
        if name not in needed:
            continue
        path = export / entry["exportedFileName"]
        suffix = ".png" if name in slugs else ".json"
        if (
            name in matches or entry["isAssociatedWithFailure"]
            or path.parent != export or path.suffix != suffix
        ):
            sys.exit(f"Ambiguous or failed attachment for {name}")
        matches[name] = path
if set(matches) != needed:
    sys.exit(f"Missing capture attachments: {sorted(needed - matches.keys())}")
labels = {}
for slug in slugs:
    labels[slug] = json.loads(matches[f"{slug}-labels"].read_text())
    check_labels(labels[slug])
    print(f"{matches[slug]}\t{run / 'set' / (slug + '.png')}")
(run / "screen-labels.json").write_text(json.dumps(labels, ensure_ascii=False))
PY

# Draw the full-resolution screenshot over an opaque backdrop. ImageIO encodes an RGB
# PNG without resampling or routing it through a lossy intermediate.
cat > "$run/flatten.swift" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func flatten(source: URL, destination: URL) -> Bool {
    guard let input = CGImageSourceCreateWithURL(source as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(input, 0, nil),
          let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: 0, space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
          ),
          let output = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil)
    else { return false }

    let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(bounds)
    context.draw(image, in: bounds)
    guard let flattened = context.makeImage() else { return false }
    CGImageDestinationAddImage(output, flattened, nil)
    return CGImageDestinationFinalize(output)
}

let files = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8)
for row in files.split(separator: "\n") {
    let paths = row.split(separator: "\t").map { URL(fileURLWithPath: String($0)) }
    guard paths.count == 2, flatten(source: paths[0], destination: paths[1]) else {
        FileHandle.standardError.write(Data("Could not flatten \(row)\n".utf8))
        exit(1)
    }
}
SWIFT
bounded 240 "flatten PNGs" swift -module-cache-path "$run/module-cache" "$run/flatten.swift" "$run/flatten.tsv"

bounded 30 "verify capture input cleanliness" clean_inputs
bounded 30 "verify capture HEAD" git rev-parse --verify HEAD > "$run/end-revision"
cmp -s "$run/revision" "$run/end-revision" || fail "HEAD moved during capture"

if [ "$set_name" = subscription-review ]; then
    bounded 30 "check and publish the App Review image" python3 - "$repo" "$run" "$revision" <<'PY'
import hashlib
from pathlib import Path
import shutil
import sys

repo, run = map(Path, sys.argv[1:3])
sys.path.insert(0, str(repo / "scripts/appstore"))
from verify_appstore_docs import PAYWALL_IMAGE, PAYWALL_IMAGE_SIZE
from verify_screenshots import check_png

image = run / "set/paywall.png"
sha256 = hashlib.sha256(image.read_bytes()).hexdigest()
check_png(image, PAYWALL_IMAGE_SIZE, sha256)
destination = repo / PAYWALL_IMAGE
destination.parent.mkdir(exist_ok=True)
shutil.copyfile(image, destination)
print(f"Captured {PAYWALL_IMAGE} at {sys.argv[3]} (sha256 {sha256})")
PY
    exit 0
fi

bounded 60 "write, verify and publish capture manifest" python3 - "$repo" "$run" "$revision" "$device" "$udid" "$set_name" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

repo, run = map(Path, sys.argv[1:3])
revision, device, udid, set_name = sys.argv[3:]
sys.path.insert(0, str(repo / "scripts/appstore"))
from verify_screenshots import RIGHTS_PENDING, SCREENSHOT_ROOT, SIZES, load_plan, verify_set

root = repo / SCREENSHOT_ROOT
stage = run / "set"
labels = json.loads((run / "screen-labels.json").read_text())
slugs = load_plan(root)
screens = []
for slug in slugs:
    name = f"{slug}.png"
    screens.append({
        "slug": slug,
        "filename": name,
        "sha256": hashlib.sha256((stage / name).read_bytes()).hexdigest(),
        "labels": labels[slug],
    })
width, height = SIZES[set_name]
manifest = {
    "sourceCommit": revision,
    "device": device,
    "deviceId": udid,
    "width": width,
    "height": height,
    "submissionStatus": RIGHTS_PENDING,
    "screens": screens,
}
(stage / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + "\n")
verify_set(stage, set_name, slugs)

destination = root / set_name
backup = run / "previous-set"
if destination.exists():
    destination.rename(backup)
try:
    stage.rename(destination)
except OSError:
    if backup.exists():
        backup.rename(destination)
    raise
print(f"Captured {len(screens)} screenshots for {set_name} at {revision}")
PY
