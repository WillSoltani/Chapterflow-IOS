#!/usr/bin/env python3
"""List macOS diagnostic reports and flag the O6.1 package-suite crash signature."""

import argparse
from datetime import datetime
import json
from pathlib import Path
import sys


USER_REPORTS = Path("Library/Logs/DiagnosticReports")
SYSTEM_REPORTS = Path("/Library/Logs/DiagnosticReports")
RULING = "OWNER_DECISIONS §O O6.1 addendum"


def faulting_frames(report):
    threads = report["threads"]
    index = report.get("faultingThread")
    if index is None:
        triggered = [thread for thread in threads if thread.get("triggered") is True]
        if len(triggered) != 1:
            raise ValueError("missing or ambiguous faulting thread")
        thread = triggered[0]
    else:
        if type(index) is not int or not 0 <= index < len(threads):
            raise ValueError("invalid faulting thread index")
        thread = threads[index]
    frames = thread["frames"]
    if not isinstance(frames, list):
        raise ValueError("faulting frames must be an array")
    return frames


def app_or_package_image(image):
    path = image.get("path", "")
    name = image.get("name", "")
    if path.startswith(("/System/", "/usr/lib/", "/Library/Developer/")):
        return False
    # Xcode's developer directory (Testing.framework, XCTest.framework) and any toolchain
    # (the swiftpm-testing-helper itself) are developer frameworks, like /Library/Developer/.
    if ".app/Contents/Developer/" in path or any(part.endswith(".xctoolchain") for part in Path(path).parts):
        return False
    return (
        any(part.endswith((".app", ".xctest")) for part in Path(path).parts)
        or "/.build/" in path
        or name.startswith("ChapterFlow")
        or name.endswith("PackageTests")
    )


def classify(path):
    with path.open(encoding="utf-8") as report:
        header = json.loads(report.readline())
        body = json.load(report)
    if not isinstance(header, dict):
        raise ValueError("invalid .ips header")
    if header.get("bug_type") not in (None, "309", 309) and (
        not isinstance(body, dict) or "exception" not in body
    ):
        return "other-diagnostic"
    process = body["procName"].lower()
    package_suite = (
        process == "swiftpm-testing-helper"
        or process.endswith(("packagetests", ".xctest"))
        or ".xctest/" in body.get("procPath", "")
    )
    test_runner = package_suite or process == "xctest" or process.endswith("-runner")
    if not test_runner:
        return "other-process"

    exception = body["exception"]
    kind, signal = exception.get("type"), exception.get("signal")
    frames = faulting_frames(body)
    symbols = [frame.get("symbol", "") for frame in frames]
    deliberate_trap = kind == "EXC_BREAKPOINT" and signal == "SIGTRAP"
    required_graph = any("SessionCoordinator" in symbol and "requiredGraph" in symbol for symbol in symbols)
    if process == "swiftpm-testing-helper" and deliberate_trap and required_graph:
        return "by-design-exit-test"
    if any("runJobInEstablishedExecutorContext" in symbol for symbol in symbols):
        return "o6.1-match"
    if package_suite and (signal == "SIGBUS" or kind == "EXC_BAD_ACCESS"):
        images = body["usedImages"]
        indices = [frame["imageIndex"] for frame in frames]
        if any(type(index) is not int or not 0 <= index < len(images) for index in indices):
            raise ValueError("invalid faulting frame image index")
        if not any(app_or_package_image(images[index]) for index in indices):
            return "o6.1-match"
    return "other-package-crash" if package_suite else "other-test-runner-crash"


def timestamp(value):
    try:
        iso_value = value[:-1] + "+00:00" if value.endswith("Z") else value
        result = datetime.fromisoformat(iso_value)
        if result.tzinfo is not None:
            return result.timestamp()
    except ValueError:
        pass
    raise argparse.ArgumentTypeError("expected an ISO 8601 timestamp with a time zone")


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    window = parser.add_mutually_exclusive_group()
    window.add_argument("--since", type=timestamp, help="include files modified at or after this timestamp")
    window.add_argument("--before", type=Path, help="exclude absolute report paths in this newline-separated listing")
    parser.add_argument("--dir", type=Path, action="append", help="root to scan with its Retired/ (repeatable)")
    args = parser.parse_args(argv)
    roots = args.dir or [Path.home() / USER_REPORTS, SYSTEM_REPORTS]
    seen = set()
    matched = unreadable = False
    if args.before is not None:
        try:
            seen.update(args.before.read_text(encoding="utf-8").splitlines())
        except (OSError, UnicodeError) as error:
            print(f"unreadable-listing {args.before}: {error}", file=sys.stderr)
            return 2
    for root in roots:
        for directory in (root, root / "Retired"):
            try:
                reports = sorted(path for path in directory.iterdir() if path.suffix == ".ips")
            except FileNotFoundError:
                continue
            except OSError as error:
                print(f"unreadable-directory {directory}: {error}", file=sys.stderr)
                unreadable = True
                continue
            for report in reports:
                absolute = str(report.absolute())
                if absolute in seen:
                    continue
                seen.add(absolute)
                try:
                    if args.since is not None and report.stat().st_mtime < args.since:
                        continue
                    result = classify(report)
                except (OSError, ValueError, AttributeError, KeyError, IndexError, TypeError) as error:
                    print(f"unparseable-report {report}: {error}", file=sys.stderr)
                    unreadable = True
                    continue
                print(f"{result} {report}")
                matched |= result == "o6.1-match"
    if matched:
        print(f"Blocking FAIL under {RULING}", file=sys.stderr)
    return 2 if unreadable else int(matched)


if __name__ == "__main__":
    sys.exit(main())
