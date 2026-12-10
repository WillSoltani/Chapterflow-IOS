#!/usr/bin/env python3
"""Verify the App Store captures offline. Upload mode also requires current, cleared sets."""

import argparse
import hashlib
import json
from pathlib import Path
import re
import struct
import subprocess
import sys


SCREENSHOT_ROOT = Path("docs/appstore/screenshots")
PROJECT = "ChapterFlow.xcodeproj/project.pbxproj"
SIZES = {"iphone-6.9": (1320, 2868), "ipad-13": (2064, 2752)}
SOURCE_PATHS = ("ChapterFlow/", "Config/", "ChapterflowWidgets/", ":(glob)Packages/*/Sources/**")
RIGHTS_PENDING = "NOT FOR SUBMISSION — OD-22 pending"
FORBIDDEN_LABEL = re.compile(
    r"\b(?:test|stub|fake|uitest|journey note|example\.com|loading|placeholder|error|offline)\b",
    re.IGNORECASE,
)


def git(repo, *args):
    return subprocess.run(
        ["git", "-C", str(repo), *args], capture_output=True, text=True, check=False,
    )


def load_plan(root):
    slugs = json.loads((root / "plan.json").read_text())["slugs"]
    if not isinstance(slugs, list) or any(
        not isinstance(slug, str) or not re.fullmatch(r"[0-9]{2}-[a-z]+(?:-[a-z]+)*", slug)
        for slug in slugs
    ) or len(slugs) != len(set(slugs)):
        raise ValueError("plan slugs must be unique numbered screen names")
    return slugs


def required_sets(repo):
    project = git(repo, "show", f"HEAD:{PROJECT}")
    if project.returncode:
        raise ValueError(f"cannot read {PROJECT} at HEAD")
    settings = re.findall(r"\bbuildSettings\s*=\s*\{([^{}]*)\};", project.stdout)
    app = [
        block for block in settings
        if re.search(r'\bPRODUCT_BUNDLE_IDENTIFIER\s*=\s*"?com\.chapterflow\.ios"?\s*;', block)
    ]
    families = []
    for block in app:
        family = re.search(r'\bTARGETED_DEVICE_FAMILY\s*=\s*"?([0-9, ]+)"?\s*;', block)
        if not family:
            raise ValueError("app TARGETED_DEVICE_FAMILY is missing")
        families.extend(family.group(1).replace(" ", "").split(","))
    if not families or "1" not in families:
        raise ValueError("cannot determine the app's iPhone device family")
    return ("iphone-6.9", "ipad-13") if "2" in families else ("iphone-6.9",)


def check_png(path, dimensions, sha256):
    content = path.read_bytes()
    if (
        len(content) < 33
        or content[:8] != b"\x89PNG\r\n\x1a\n"
        or content[8:16] != b"\x00\x00\x00\x0dIHDR"
    ):
        raise ValueError(f"{path.name} has no PNG IHDR")
    if struct.unpack_from(">II", content, 16) != dimensions:
        raise ValueError(f"{path.name} has wrong dimensions, expected {dimensions[0]}×{dimensions[1]}")
    if content[25] != 2:
        raise ValueError(f"{path.name} must be RGB (PNG colour type 2)")
    if hashlib.sha256(content).hexdigest() != sha256:
        raise ValueError(f"{path.name} sha256 differs from the manifest")


def check_labels(labels):
    if not isinstance(labels, list) or not labels:
        raise ValueError("screen labels are missing")
    for label in labels:
        if label in ("Download for offline use", "Download book for offline reading"):
            continue
        if not isinstance(label, str) or not label.strip() or FORBIDDEN_LABEL.search(label):
            raise ValueError(f"forbidden or invalid screen label: {label!r}")


def verify_set(folder, name, slugs):
    manifest = json.loads((folder / "manifest.json").read_text())
    screens = manifest["screens"]
    png_files = {path.name for path in folder.glob("*.png") if path.is_file()}
    if not 3 <= len(screens) <= 10 or not 3 <= len(png_files) <= 10:
        raise ValueError("expected 3–10 screenshots")
    filenames = {f"{slug}.png" for slug in slugs}
    if png_files != filenames or sorted(row["slug"] for row in screens) != sorted(slugs):
        raise ValueError("PNG files and manifest screens must each match the plan exactly")
    for row in screens:
        if row["filename"] != f'{row["slug"]}.png':
            raise ValueError("manifest filename must match its slug")
        check_png(folder / row["filename"], SIZES[name], row["sha256"])
        check_labels(row["labels"])
    return manifest


def freshness_warning(repo, source):
    if not isinstance(source, str) or not re.fullmatch(r"[0-9a-f]{40}", source):
        raise ValueError("sourceCommit must be a full Git commit SHA")
    if git(repo, "cat-file", "-e", f"{source}^{{commit}}").returncode:
        return f"STALE-UNKNOWN: source commit {source} is unavailable"
    result = git(repo, "diff", "--quiet", source, "HEAD", "--", *SOURCE_PATHS)
    if result.returncode == 1:
        return f"STALE: app sources changed since {source}"
    if result.returncode:
        return f"STALE-UNKNOWN: cannot compare app sources with {source}"
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--for-upload", action="store_true")
    args = parser.parse_args()
    root = args.repo / SCREENSHOT_ROOT
    try:
        sets = required_sets(args.repo)
        slugs = load_plan(root)
    except (OSError, ValueError, KeyError, TypeError) as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1

    failed = False
    for name in sets:
        try:
            manifest = verify_set(root / name, name, slugs)
            warning = freshness_warning(args.repo, manifest["sourceCommit"])
            if warning:
                print(f"{warning} ({name})")
                failed |= args.for_upload
            status = manifest["submissionStatus"]
            if status not in (RIGHTS_PENDING, "CLEARED"):
                raise ValueError("invalid submission status")
            if status == RIGHTS_PENDING:
                print(f"{name}: {status}")
                failed |= args.for_upload
            print(f"{name}: verified {len(slugs)} screenshots")
        except (OSError, ValueError, KeyError, TypeError) as error:
            print(f"ERROR: {name}: {error}", file=sys.stderr)
            failed = True
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
