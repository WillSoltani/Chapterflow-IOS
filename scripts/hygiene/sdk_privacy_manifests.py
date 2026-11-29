#!/usr/bin/env python3
"""Inventory every privacy manifest a built ChapterFlow.app ships (CR2-third-party-extensions-policy-07).

App Store Connect builds the app's privacy report from every
`PrivacyInfo.xcprivacy` inside the submitted bundle: the app's own, the ones the
app extensions carry under `PlugIns/*.appex`, and the ones each SDK ships in a
resource bundle (`*.bundle`) or framework (`Frameworks/*.framework`). This
script walks a built `.app`, reads each manifest with `plistlib`, and records
its collected data types (linked, tracking, purposes) and its accessed API
categories (reasons) in the schema of `docs/ios/SDK-PRIVACY-MANIFESTS.json`.

    sdk_privacy_manifests.py --app <ChapterFlow.app>                     # print the inventory
    sdk_privacy_manifests.py --app <ChapterFlow.app> --write <json>      # regenerate the committed file
    sdk_privacy_manifests.py --app <ChapterFlow.app> --check <json>      # exit 1 on any drift

What it refuses rather than certifies (exit 2): a path that is not a
directory, a product in which it finds zero manifests, a manifest that is not a
readable property-list dictionary, and a malformed entry inside one. An unknown
manifest is never reported as an empty one.

It reads only the built product it is given. It does not build anything, and
no pull-request lane runs it: the release-product check is a lane of the
W5-BINARY-HYGIENE brief (Lanes step 4), run against a Release-iphoneos build.
"""

import argparse
import json
import os
import plistlib
import sys

MANIFEST_NAME = "PrivacyInfo.xcprivacy"
SCHEMA_VERSION = 1


class ManifestError(Exception):
    """A manifest the script cannot read honestly."""


def _require(condition, message):
    if not condition:
        raise ManifestError(message)


def read_manifest(path, relative):
    """One manifest's inventory record. Raises ManifestError on anything malformed."""
    try:
        with open(path, "rb") as handle:
            plist = plistlib.load(handle)
    except (OSError, plistlib.InvalidFileException, ValueError) as error:
        raise ManifestError(f"{relative}: not a readable property list ({error})") from error
    _require(isinstance(plist, dict), f"{relative}: the root is not a dictionary")

    collected = []
    for index, entry in enumerate(plist.get("NSPrivacyCollectedDataTypes", []) or []):
        where = f"{relative}: NSPrivacyCollectedDataTypes[{index}]"
        _require(isinstance(entry, dict), f"{where} is not a dictionary")
        kind = entry.get("NSPrivacyCollectedDataType")
        linked = entry.get("NSPrivacyCollectedDataTypeLinked")
        tracking = entry.get("NSPrivacyCollectedDataTypeTracking")
        purposes = entry.get("NSPrivacyCollectedDataTypePurposes")
        _require(isinstance(kind, str) and kind, f"{where} has no data type")
        _require(isinstance(linked, bool), f"{where} ({kind}) has no boolean Linked value")
        _require(isinstance(tracking, bool), f"{where} ({kind}) has no boolean Tracking value")
        _require(isinstance(purposes, list) and all(isinstance(p, str) for p in purposes),
                 f"{where} ({kind}) has no purposes list")
        collected.append({"type": kind, "linked": linked, "tracking": tracking,
                          "purposes": sorted(purposes)})

    accessed = []
    for index, entry in enumerate(plist.get("NSPrivacyAccessedAPITypes", []) or []):
        where = f"{relative}: NSPrivacyAccessedAPITypes[{index}]"
        _require(isinstance(entry, dict), f"{where} is not a dictionary")
        category = entry.get("NSPrivacyAccessedAPIType")
        reasons = entry.get("NSPrivacyAccessedAPITypeReasons")
        _require(isinstance(category, str) and category, f"{where} has no category")
        _require(isinstance(reasons, list) and all(isinstance(r, str) for r in reasons),
                 f"{where} ({category}) has no reasons list")
        accessed.append({"category": category, "reasons": sorted(reasons)})

    return {
        "path": relative,
        "collected": sorted(collected, key=lambda c: (c["type"], c["linked"], c["purposes"])),
        "accessedAPIs": sorted(accessed, key=lambda a: (a["category"], a["reasons"])),
    }


def inventory(app):
    """The inventory of every manifest under `app` (paths relative to it)."""
    if not os.path.isdir(app):
        raise ManifestError(f"{app}: not a directory (pass the built ChapterFlow.app)")
    records = []
    for directory, subdirectories, files in os.walk(app, followlinks=False):
        subdirectories.sort()
        for name in sorted(files):
            if name != MANIFEST_NAME:
                continue
            full = os.path.join(directory, name)
            relative = os.path.relpath(full, app).replace(os.sep, "/")
            records.append(read_manifest(full, relative))
    if not records:
        raise ManifestError(f"{app}: found zero {MANIFEST_NAME} files; refusing to certify an empty inventory")
    return {"schemaVersion": SCHEMA_VERSION, "manifests": sorted(records, key=lambda r: r["path"])}


def render(document):
    return json.dumps(document, indent=2, sort_keys=False) + "\n"


def drift(expected, actual):
    """Human-readable differences between two inventories (empty when equal)."""
    lines = []
    if expected.get("schemaVersion") != actual.get("schemaVersion"):
        lines.append(f"schemaVersion: committed {expected.get('schemaVersion')!r}, built {actual.get('schemaVersion')!r}")
    committed = {m.get("path"): m for m in expected.get("manifests", [])}
    built = {m["path"]: m for m in actual["manifests"]}
    for path in sorted(set(built) - set(committed)):
        lines.append(f"built product ships a manifest the inventory does not record: {path}")
    for path in sorted(set(committed) - set(built)):
        lines.append(f"inventory records a manifest the built product does not ship: {path}")
    for path in sorted(set(committed) & set(built)):
        if committed[path] != built[path]:
            lines.append(f"{path}: committed {json.dumps(committed[path], sort_keys=True)}")
            lines.append(f"{' ' * len(path)}  built     {json.dumps(built[path], sort_keys=True)}")
    return lines


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--app", required=True, help="path to the built ChapterFlow.app")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--write", metavar="JSON", help="write the inventory to this file")
    mode.add_argument("--check", metavar="JSON", help="compare the built product with this committed inventory")
    args = parser.parse_args(argv)

    try:
        actual = inventory(args.app)
    except ManifestError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2

    if args.write:
        with open(args.write, "w", encoding="utf-8") as handle:
            handle.write(render(actual))
        print(f"wrote {len(actual['manifests'])} manifests to {args.write}")
        return 0
    if args.check:
        try:
            with open(args.check, encoding="utf-8") as handle:
                expected = json.load(handle)
        except (OSError, ValueError) as error:
            print(f"error: {args.check}: not a readable inventory ({error})", file=sys.stderr)
            return 2
        differences = drift(expected, actual)
        if differences:
            print(f"DRIFT: {args.check} does not match {args.app}:")
            for line in differences:
                print(f"  {line}")
            return 1
        print(f"OK: {len(actual['manifests'])} manifests match {args.check}")
        return 0
    sys.stdout.write(render(actual))
    return 0


if __name__ == "__main__":
    sys.exit(main())
