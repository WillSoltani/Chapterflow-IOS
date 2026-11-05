#!/usr/bin/env python3
"""Verify a built ChapterFlow.app (and the prepared ExportOptions.plist) before export.

Usage:
  python3 scripts/release/verify_release_archive.py --app <path/to/ChapterFlow.app> \
      --expect-version X.Y.Z --expect-build N [--config-check] \
      [--export-options <path/to/ExportOptions.plist>] [--allowlist <path>]

Exit 0: clean. Exit 1: violations, one per line on stdout as
`<rule>: <bundle-relative path>: <field or name>`. Exit 2: usage error, or a
bundle, plist or linkage probe that cannot be read (unknown is never clean).
No line ever carries a value.

Always on:
- `encryption-declaration`: the app Info.plist has ITSAppUsesNonExemptEncryption
  as boolean false (CL-146, OD-23).
- `version-mismatch`: the app and every PlugIns/*.appex carry exactly the
  expected CFBundleShortVersionString and CFBundleVersion (CL-064).
- `framework-min-os` / `framework-unloaded`: every Frameworks/*.framework in the
  app and in each appex has MinimumOSVersion <= the deployment target (18.0) and
  is linked (`otool -L`) by some Mach-O in the bundle other than itself
  (CR1-release-binary-hygiene-06). Matches in the allowlist are printed as
  `allowlisted <rule>: <path>: <field>` and do not fail.
`--config-check` (CL-008 invariant 3): the eight built configuration keys pass
the release config writer's rules (imported from write_release_xcconfig, so the
two rule sets are one; `config-<category>`), and SKAnnualUpfrontProductID is
empty (OD-05).
`--export-options` (CL-008 invariant 6): `teamID` is present, not a template or
placeholder, not TEAM_ID_PLACEHOLDER, and a 10-character Apple Team ID
(`export-team-id`).

`--test-linkage-map` is a test-only seam: it replaces the otool probe with a JSON
map of bundle-relative Mach-O path -> linked install names, and says so on
stderr. The release workflow never passes it.
"""

from __future__ import annotations

import argparse
import json
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Set, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
import write_release_xcconfig as config_rules  # noqa: E402  (one rule set with the writer)

DEPLOYMENT_TARGET: Tuple[int, ...] = (18, 0)
DEFAULT_ALLOWLIST = Path(__file__).resolve().parent / "verifier-allowlist.json"
ALLOWLISTABLE_RULES = frozenset({"framework-min-os", "framework-unloaded"})

# Built Info.plist key for each xcconfig key (Config/Info.plist expansions).
PLIST_KEYS: Dict[str, str] = {
    "API_BASE_URL": "APIBaseURL",
    "COGNITO_REGION": "CognitoRegion",
    "COGNITO_USER_POOL_ID": "CognitoUserPoolID",
    "COGNITO_CLIENT_ID": "CognitoClientID",
    "COGNITO_DOMAIN": "CognitoDomain",
    "SENTRY_DSN": "SentryDSN",
    "SK_MONTHLY_PRODUCT_ID": "SKMonthlyProductID",
    "SK_ANNUAL_PRODUCT_ID": "SKAnnualProductID",
}
UPFRONT_PLIST_KEY = "SKAnnualUpfrontProductID"
ENCRYPTION_KEY = "ITSAppUsesNonExemptEncryption"
VERSION_KEYS = ("CFBundleShortVersionString", "CFBundleVersion")
TEAM_ID_PLACEHOLDER = "TEAM_ID_PLACEHOLDER"
TEAM_ID_PATTERN = re.compile(r"[A-Z0-9]{10}")
VERSION_PATTERN = re.compile(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?")
BUILD_PATTERN = re.compile(r"[1-9][0-9]*")
MACHO_MAGICS = frozenset({
    bytes.fromhex("feedface"), bytes.fromhex("cefaedfe"),
    bytes.fromhex("feedfacf"), bytes.fromhex("cffaedfe"),
    bytes.fromhex("cafebabe"), bytes.fromhex("bebafeca"),
    bytes.fromhex("cafebabf"), bytes.fromhex("bfbafeca"),
})

Violation = Tuple[str, str, str]


class Unreadable(Exception):
    """The bundle, a plist or the linkage probe could not be read: exit 2."""


def load_plist(path: Path, label: str) -> dict:
    try:
        with path.open("rb") as handle:
            payload = plistlib.load(handle)
    except (OSError, plistlib.InvalidFileException, ValueError) as error:
        raise Unreadable(f"cannot read {label}: {type(error).__name__}") from None
    if not isinstance(payload, dict):
        raise Unreadable(f"{label} is not a dictionary plist")
    return payload


def parse_version(value: object) -> Optional[Tuple[int, ...]]:
    if not isinstance(value, str) or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", value.strip()):
        return None
    parts = tuple(int(part) for part in value.strip().split("."))
    return parts + (0,) * (3 - len(parts))


def check_encryption(app_plist: dict) -> List[Violation]:
    value = app_plist.get(ENCRYPTION_KEY)
    if value is False:  # boolean false only; never 0, "NO" or a missing key
        return []
    return [("encryption-declaration", "Info.plist", ENCRYPTION_KEY)]


def check_versions(rel: str, plist: dict, version: str, build: str) -> List[Violation]:
    found = []
    for key, expected in zip(VERSION_KEYS, (version, build)):
        if plist.get(key) != expected:
            found.append(("version-mismatch", rel, key))
    return found


def check_config(app_plist: dict) -> List[Violation]:
    values = {key: app_plist.get(plist_key) for key, plist_key in PLIST_KEYS.items()}
    found = [
        (f"config-{category}", "Info.plist", PLIST_KEYS[key])
        for key, category in config_rules.config_issues(values)
    ]
    upfront = app_plist.get(UPFRONT_PLIST_KEY)
    if upfront is None:
        found.append(("config-missing", "Info.plist", UPFRONT_PLIST_KEY))
    elif not isinstance(upfront, str) or upfront.strip():
        found.append(("config-not-empty", "Info.plist", UPFRONT_PLIST_KEY))
    return found


def check_export_options(path: Path) -> List[Violation]:
    payload = load_plist(path, "--export-options")
    team_id = payload.get("teamID")
    ok = (
        isinstance(team_id, str)
        and config_rules.preliminary_issue(team_id) is None
        and team_id.strip() != TEAM_ID_PLACEHOLDER
        and TEAM_ID_PATTERN.fullmatch(team_id.strip()) is not None
    )
    return [] if ok else [("export-team-id", path.name, "teamID")]


def bundle_rel(app: Path, path: Path) -> str:
    return path.relative_to(app).as_posix()


def is_macho(path: Path) -> bool:
    try:
        with path.open("rb") as handle:
            return handle.read(4) in MACHO_MAGICS
    except OSError as error:
        raise Unreadable(f"cannot read {path.name}: {type(error).__name__}") from None


def otool_linkage(app: Path) -> Dict[str, List[str]]:
    """bundle-relative Mach-O path -> install names from `otool -L` (real probe)."""
    machos = [p for p in sorted(app.rglob("*")) if p.is_file() and not p.is_symlink() and is_macho(p)]
    if not machos:
        raise Unreadable("no Mach-O found in the bundle; linkage is unknown")
    otool = shutil.which("otool")
    if otool is None:
        raise Unreadable("otool not found on PATH; framework linkage is unknown")
    linkage: Dict[str, List[str]] = {}
    for path in machos:
        try:
            result = subprocess.run(
                [otool, "-L", str(path)], capture_output=True, text=True, timeout=120, check=False
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise Unreadable(f"otool failed on {bundle_rel(app, path)}: {type(error).__name__}") from None
        if result.returncode != 0:
            raise Unreadable(f"otool -L exited {result.returncode} on {bundle_rel(app, path)}")
        names = []
        for line in result.stdout.splitlines():
            if line.startswith(("\t", " ")):
                names.append(line.strip().split(" (compatibility version", 1)[0].strip())
        linkage[bundle_rel(app, path)] = names
    return linkage


def stub_linkage(app: Path, map_path: Path) -> Dict[str, List[str]]:
    try:
        payload = json.loads(map_path.read_text())
    except (OSError, ValueError) as error:
        raise Unreadable(f"cannot read --test-linkage-map: {type(error).__name__}") from None
    if not isinstance(payload, dict) or not all(
        isinstance(k, str) and isinstance(v, list) and all(isinstance(n, str) for n in v)
        for k, v in payload.items()
    ):
        raise Unreadable("--test-linkage-map must map paths to lists of install names")
    for rel in payload:
        if not (app / rel).is_file():
            raise Unreadable("--test-linkage-map names a file that is not in the bundle")
    return payload


def embedded_frameworks(app: Path) -> List[Path]:
    containers = [app] + sorted(p for p in (app / "PlugIns").glob("*.appex") if p.is_dir())
    found: List[Path] = []
    for container in containers:
        found.extend(sorted(p for p in (container / "Frameworks").glob("*.framework") if p.is_dir()))
    return found


def check_frameworks(app: Path, frameworks: List[Path], linkage: Dict[str, List[str]]) -> List[Violation]:
    found: List[Violation] = []
    for framework in frameworks:
        rel = bundle_rel(app, framework)
        plist = load_plist(framework / "Info.plist", f"{rel}/Info.plist")
        name = framework.name[: -len(".framework")]
        executable = plist.get("CFBundleExecutable") if isinstance(plist.get("CFBundleExecutable"), str) else name
        min_os = parse_version(plist.get("MinimumOSVersion"))
        target = DEPLOYMENT_TARGET + (0,) * (3 - len(DEPLOYMENT_TARGET))
        if min_os is None or min_os > target:
            found.append(("framework-min-os", rel, "MinimumOSVersion"))
        own_binary = f"{rel}/{executable}"
        suffix = f"{name}.framework/{executable}"
        linked = any(
            install_name == suffix or install_name.endswith("/" + suffix)
            for macho, names in linkage.items()
            if macho != own_binary
            for install_name in names
        )
        if not linked:
            found.append(("framework-unloaded", rel, name))
    return found


def load_allowlist(path: Path) -> List[dict]:
    try:
        payload = json.loads(path.read_text())
    except (OSError, ValueError) as error:
        raise Unreadable(f"cannot read the allowlist: {type(error).__name__}") from None
    entries = payload.get("entries") if isinstance(payload, dict) else None
    if not isinstance(entries, list):
        raise Unreadable("the allowlist has no `entries` list")
    for entry in entries:
        if not isinstance(entry, dict):
            raise Unreadable("an allowlist entry is not an object")
        rules = entry.get("rules")
        if not isinstance(rules, list) or not rules or not set(rules) <= ALLOWLISTABLE_RULES:
            raise Unreadable(f"an allowlist entry names a rule outside {sorted(ALLOWLISTABLE_RULES)}")
        for field in ("path", "reason", "validation", "issue"):
            if not isinstance(entry.get(field), str) or not entry[field].strip():
                raise Unreadable(f"an allowlist entry has no `{field}`")
    return entries


def split_allowlisted(violations: Iterable[Violation], entries: List[dict]) -> Tuple[List[Violation], List[Violation], Set[int]]:
    failing: List[Violation] = []
    allowed: List[Violation] = []
    used: Set[int] = set()
    for violation in violations:
        rule, rel, _ = violation
        match = next(
            (index for index, entry in enumerate(entries) if entry["path"] == rel and rule in entry["rules"]),
            None,
        )
        if match is None:
            failing.append(violation)
        else:
            allowed.append(violation)
            used.add(match)
    return failing, allowed, used


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Verify a built ChapterFlow.app before export.")
    parser.add_argument("--app", required=True, help="path to the built ChapterFlow.app")
    parser.add_argument("--expect-version", required=True, help="expected CFBundleShortVersionString (X.Y or X.Y.Z)")
    parser.add_argument("--expect-build", required=True, help="expected CFBundleVersion (positive integer)")
    parser.add_argument("--config-check", action="store_true", help="check the built configuration keys (invariant 3)")
    parser.add_argument("--export-options", help="prepared ExportOptions.plist to check for a real teamID (invariant 6)")
    parser.add_argument("--allowlist", default=str(DEFAULT_ALLOWLIST), help="framework allowlist JSON")
    parser.add_argument("--test-linkage-map", help=argparse.SUPPRESS)
    return parser


def run(args: argparse.Namespace) -> int:
    if VERSION_PATTERN.fullmatch(args.expect_version) is None:
        print("verify_release_archive: --expect-version must be X.Y or X.Y.Z", file=sys.stderr)
        return 2
    if BUILD_PATTERN.fullmatch(args.expect_build) is None:
        print("verify_release_archive: --expect-build must be a positive integer", file=sys.stderr)
        return 2
    app = Path(args.app)
    if not app.is_dir():
        raise Unreadable("--app is not a directory")

    entries = load_allowlist(Path(args.allowlist))
    app_plist = load_plist(app / "Info.plist", "Info.plist")
    violations: List[Violation] = []
    violations += check_encryption(app_plist)
    violations += check_versions("Info.plist", app_plist, args.expect_version, args.expect_build)
    appexes = sorted(p for p in (app / "PlugIns").glob("*.appex") if p.is_dir())
    for appex in appexes:
        rel = f"{bundle_rel(app, appex)}/Info.plist"
        violations += check_versions(rel, load_plist(appex / "Info.plist", rel), args.expect_version, args.expect_build)

    frameworks = embedded_frameworks(app)
    if frameworks:
        if args.test_linkage_map:
            print(
                "verify_release_archive: linkage probe replaced by --test-linkage-map (test seam; not a release check)",
                file=sys.stderr,
            )
            linkage = stub_linkage(app, Path(args.test_linkage_map))
        else:
            linkage = otool_linkage(app)
        violations += check_frameworks(app, frameworks, linkage)

    if args.config_check:
        violations += check_config(app_plist)
    if args.export_options:
        violations += check_export_options(Path(args.export_options))

    failing, allowed, used = split_allowlisted(violations, entries)
    for rule, rel, field in allowed:
        print(f"allowlisted {rule}: {rel}: {field}")
    for rule, rel, field in failing:
        print(f"{rule}: {rel}: {field}")
    for index, entry in enumerate(entries):
        if index not in used:
            print(f"verify_release_archive: note: allowlist entry {entry['path']} matched nothing", file=sys.stderr)
    print(
        f"verify_release_archive: checked app + {len(appexes)} appex, {len(frameworks)} framework(s); "
        f"config-check {'on' if args.config_check else 'off'}, export-options {'on' if args.export_options else 'off'}; "
        f"{len(failing)} violation(s), {len(allowed)} allowlisted",
        file=sys.stderr,
    )
    return 1 if failing else 0


def main(argv: Optional[List[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return run(args)
    except Unreadable as error:
        print(f"verify_release_archive: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
