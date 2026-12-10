#!/usr/bin/env python3
"""Generate the app's open-source licence acknowledgements (CR1-release-binary-hygiene-07).

Reads the workspace `Package.resolved` and one checkout per pin from the
directory passed as `--checkouts` (an Xcode build's `SourcePackages/checkouts`,
or the `checkouts` directory of `xcodebuild -resolvePackageDependencies
-clonedSourcePackagesDirPath <dir>`), and writes
`Packages/SettingsFeature/Sources/SettingsFeature/Resources/Acknowledgements.json`:

    {"schemaVersion": 1,
     "source": "ChapterFlow.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
     "packages": [{"identity", "location", "version" | "revision",
                   "licenseFile", "licenseText", "noticeText" | null}, ...]}

One entry per pin, sorted by identity. Identity, location and version (or the
revision, when the pin has no version) are copied verbatim from the pin; the
licence and NOTICE texts are copied verbatim from the checkout (Apache-2.0 §4
requires a shipped NOTICE to be reproduced). A pin's checkout is the directory
named after its location's last path component (without `.git`), or after its
identity, matched case-insensitively when no exact name exists. When the
checkout's `.git/HEAD` names a commit, it must be the pin's revision.

Nothing about where a checkout lives reaches the output: no checkout path, no
DerivedData path, no timestamp. It makes no network call.

Exit codes: 0 written (or, with `--check`, the committed resource matches);
1 a pin has no checkout, no licence file, a checkout at another revision, or
(`--check`) the committed resource differs from what would be written; 2 usage
or I/O error. On exit 1 nothing is written.

Usage:
    python3 scripts/release/generate_acknowledgements.py --checkouts <dir> [--check]
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Dict, List, Optional, Tuple

ROOT = Path(__file__).resolve().parents[2]
SOURCE = "ChapterFlow.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
OUTPUT = "Packages/SettingsFeature/Sources/SettingsFeature/Resources/Acknowledgements.json"

# The licence file a checkout ships, in order of preference.
LICENSE_NAMES = ("LICENSE", "LICENSE.txt", "LICENSE.md", "LICENCE", "LICENCE.txt", "LICENCE.md", "COPYING", "COPYING.txt")
NOTICE_NAMES = ("NOTICE", "NOTICE.txt", "NOTICE.md")
SHA = re.compile(r"^[0-9a-f]{40}$")


class GenerationError(Exception):
    """A pin the resource cannot honestly describe."""


def find_named(directory: Path, names: Tuple[str, ...]) -> Optional[Path]:
    """The first of `names` present in `directory`; exact case first, then case-insensitively."""
    entries = {entry.name: entry for entry in directory.iterdir() if entry.is_file()}
    for name in names:
        if name in entries:
            return entries[name]
    lowered = {name.lower(): entry for name, entry in entries.items()}
    for name in names:
        if name.lower() in lowered:
            return lowered[name.lower()]
    return None


def checkout_for(pin: dict, checkouts: Path) -> Path:
    location = pin["location"].rstrip("/")
    basename = location.rsplit("/", 1)[-1]
    if basename.endswith(".git"):
        basename = basename[: -len(".git")]
    candidates = [basename, pin["identity"]]
    for candidate in candidates:
        if (checkouts / candidate).is_dir():
            return checkouts / candidate
    directories = {entry.name.lower(): entry for entry in checkouts.iterdir() if entry.is_dir()}
    for candidate in candidates:
        if candidate.lower() in directories:
            return directories[candidate.lower()]
    raise GenerationError(f"{pin['identity']}: no checkout named {basename!r} in the checkouts directory")


def checkout_revision(checkout: Path) -> Optional[str]:
    head = checkout / ".git" / "HEAD"
    if not head.is_file():
        return None
    value = head.read_text(encoding="utf-8").strip()
    return value if SHA.match(value) else None


def read_verbatim(path: Path) -> str:
    with path.open(encoding="utf-8", newline="") as handle:
        return handle.read()


def entry_for(pin: dict, checkouts: Path) -> dict:
    identity = pin["identity"]
    state = pin.get("state", {})
    checkout = checkout_for(pin, checkouts)
    revision = checkout_revision(checkout)
    if revision is not None and state.get("revision") and revision != state["revision"]:
        raise GenerationError(f"{identity}: checkout is at {revision}, the pin is at {state['revision']}")
    license_path = find_named(checkout, LICENSE_NAMES)
    if license_path is None:
        raise GenerationError(f"{identity}: the checkout ships no licence file ({', '.join(LICENSE_NAMES)})")
    license_text = read_verbatim(license_path)
    if not license_text.strip():
        raise GenerationError(f"{identity}: {license_path.name} is empty")
    notice_path = find_named(checkout, NOTICE_NAMES)
    notice_text = read_verbatim(notice_path) if notice_path is not None else None
    if notice_text is not None and not notice_text.strip():
        notice_text = None
    entry: Dict[str, object] = {"identity": identity, "location": pin["location"]}
    if "version" in state:
        entry["version"] = state["version"]
    elif "revision" in state:
        entry["revision"] = state["revision"]
    else:
        raise GenerationError(f"{identity}: the pin has neither a version nor a revision")
    entry["licenseFile"] = license_path.name
    entry["licenseText"] = license_text
    entry["noticeText"] = notice_text
    return entry


def render(resolved: dict, checkouts: Path) -> str:
    pins = resolved.get("pins")
    if not isinstance(pins, list) or not pins:
        raise GenerationError("Package.resolved lists no pins")
    errors: List[str] = []
    entries = []
    for pin in sorted(pins, key=lambda item: item["identity"]):
        try:
            entries.append(entry_for(pin, checkouts))
        except GenerationError as error:
            errors.append(str(error))
    if errors:
        raise GenerationError("\n".join(errors))
    document = {"schemaVersion": 1, "source": SOURCE, "packages": entries}
    return json.dumps(document, indent=2, ensure_ascii=False) + "\n"


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--checkouts", required=True, type=Path, help="directory holding one checkout per pin")
    parser.add_argument("--check", action="store_true", help="exit 1 when the committed resource differs")
    parser.add_argument("--resolved", type=Path, default=ROOT / SOURCE, help=argparse.SUPPRESS)
    parser.add_argument("--output", type=Path, default=ROOT / OUTPUT, help=argparse.SUPPRESS)
    args = parser.parse_args(argv)

    if not args.checkouts.is_dir():
        print(f"error: --checkouts {args.checkouts.name!r} is not a directory", file=sys.stderr)
        return 2
    try:
        with args.resolved.open(encoding="utf-8") as handle:
            resolved = json.load(handle)
    except (OSError, ValueError) as error:
        print(f"error: cannot read Package.resolved: {error}", file=sys.stderr)
        return 2
    try:
        text = render(resolved, args.checkouts)
    except GenerationError as error:
        for line in str(error).splitlines():
            print(f"refused: {line}", file=sys.stderr)
        return 1

    count = len(resolved["pins"])
    if args.check:
        try:
            committed = args.output.read_text(encoding="utf-8")
        except OSError:
            print("drift: the acknowledgements resource is missing", file=sys.stderr)
            return 1
        if committed != text:
            print("drift: the committed acknowledgements resource differs from Package.resolved and the checkouts; "
                  "rerun scripts/release/generate_acknowledgements.py and commit the result", file=sys.stderr)
            return 1
        print(f"acknowledgements match: {count} pins")
        return 0
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(text, encoding="utf-8")
    print(f"wrote {count} acknowledgements")
    return 0


if __name__ == "__main__":
    sys.exit(main())
