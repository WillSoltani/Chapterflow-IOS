#!/usr/bin/env python3
"""Verify the signed entitlements of an exported ChapterFlow.app and its extensions before upload.

Usage:
  python3 scripts/release/verify_signed_ipa.py --app <path/to/Payload/ChapterFlow.app> \
      --team <TEAM_ID> --repo-root <checkout>

For the app and every PlugIns/*.appex it reads the signature (`codesign -dv`) and the signed
entitlements (`codesign -d --entitlements - --xml`), and compares them with the target's
entitlements file. The file is found from the PRODUCT_BUNDLE_IDENTIFIER <-> CODE_SIGN_ENTITLEMENTS
pairs in ChapterFlow.xcodeproj/project.pbxproj, picked by the bundle's CFBundleIdentifier.

Rules (one violation per line on stdout as `<rule>: <bundle-relative path>: <key>`):
- `unsigned`: the bundle has no signature, or only an ad-hoc one (`CodeSignature`).
- `team-mismatch`: the signature's TeamIdentifier is not --team (`TeamIdentifier`).
- `get-task-allow`: the signed entitlements set get-task-allow to anything but false.
- `aps-environment`: the signed entitlements declare aps-environment with any value but
  `production`, or omit it while the entitlements file declares it.
- `entitlement-mismatch`: com.apple.security.application-groups,
  com.apple.developer.associated-domains or keychain-access-groups differ from the file's values,
  with $(AppIdentifierPrefix) expanded to `<TEAM>.`. One exception: when the file declares no
  keychain-access-groups, the signed value may be absent or exactly [`<TEAM>.<CFBundleIdentifier>`],
  the default group Xcode signs in, which grants nothing the bundle's application identifier does
  not already grant. Anything else is a violation.
- `unmapped-bundle`: no entitlements file is mapped to the bundle's CFBundleIdentifier.

Exit 0: clean. Exit 1: violations. Exit 2: usage error, or input that cannot be read (unknown is
never clean). Output carries key names and the team id only, never an entitlement value.
"""
from __future__ import annotations

import argparse
import plistlib
import re
import subprocess
import sys
from pathlib import Path
from typing import Dict, List, Optional, Tuple

Violation = Tuple[str, str, str]

PROJECT = "ChapterFlow.xcodeproj/project.pbxproj"
TEAM_PATTERN = re.compile(r"[A-Z0-9]{10}")
APP_IDENTIFIER_PREFIX = "$(AppIdentifierPrefix)"
KEYCHAIN_GROUPS = "keychain-access-groups"
COMPARED_KEYS = (
    "com.apple.security.application-groups",
    "com.apple.developer.associated-domains",
    KEYCHAIN_GROUPS,
)
BUILD_SETTINGS = re.compile(r"buildSettings = \{(.*?)\n\s*\};", re.DOTALL)
SETTING = r"(?m)^\s*{key} = (.+?);\s*$"


class Unreadable(Exception):
    """Input that cannot be read; the verifier exits 2."""


def _setting(block: str, key: str) -> Optional[str]:
    match = re.search(SETTING.format(key=key), block)
    return match.group(1).strip().strip('"') if match else None


def entitlement_map(pbxproj: str) -> Dict[str, str]:
    """PRODUCT_BUNDLE_IDENTIFIER -> CODE_SIGN_ENTITLEMENTS over every build configuration."""
    mapping: Dict[str, str] = {}
    for block in BUILD_SETTINGS.findall(pbxproj):
        identifier = _setting(block, "PRODUCT_BUNDLE_IDENTIFIER")
        entitlements = _setting(block, "CODE_SIGN_ENTITLEMENTS")
        if not identifier or not entitlements or identifier.endswith(".uitests"):
            continue
        if mapping.setdefault(identifier, entitlements) != entitlements:
            raise Unreadable(f"{identifier} maps to two entitlements files")
    if not mapping:
        raise Unreadable("the project file maps no bundle identifier to an entitlements file")
    return mapping


def _expand(value, team: str):
    if isinstance(value, str):
        return value.replace(APP_IDENTIFIER_PREFIX, f"{team}.")
    if isinstance(value, list):
        return [_expand(item, team) for item in value]
    return value


def _normalized(value):
    if isinstance(value, list) and all(isinstance(item, str) for item in value):
        return sorted(value)
    return value


def _default_keychain_groups(signed: dict, team: str, identifier: Optional[str]) -> bool:
    """For a bundle whose file declares no keychain group: absent, or exactly Xcode's default."""
    if KEYCHAIN_GROUPS not in signed:
        return True
    return bool(identifier) and signed[KEYCHAIN_GROUPS] == [f"{team}.{identifier}"]


def check_bundle(rel: str, signature: dict, signed: Optional[dict], expected: Optional[dict], team: str) -> List[Violation]:
    """Pure comparison for one bundle.

    signature: {"signed": bool, "team": TeamIdentifier or None, "identifier": CFBundleIdentifier or
    absent}; signed: the signed entitlements; expected: the entitlements file's contents, or None
    when no file is mapped.
    """
    if not signature.get("signed"):
        return [("unsigned", rel, "CodeSignature")]
    found: List[Violation] = []
    if signature.get("team") != team:
        found.append(("team-mismatch", rel, "TeamIdentifier"))
    if expected is None:
        found.append(("unmapped-bundle", rel, "CFBundleIdentifier"))
        return found
    signed = signed or {}
    if signed.get("get-task-allow", False) is not False:
        found.append(("get-task-allow", rel, "get-task-allow"))
    if "aps-environment" in signed or "aps-environment" in expected:
        if signed.get("aps-environment") != "production":
            found.append(("aps-environment", rel, "aps-environment"))
    for key in COMPARED_KEYS:
        if key == KEYCHAIN_GROUPS and key not in expected:
            if not _default_keychain_groups(signed, team, signature.get("identifier")):
                found.append(("entitlement-mismatch", rel, key))
            continue
        want = _normalized(_expand(expected.get(key), team))
        if _normalized(signed.get(key)) != want:
            found.append(("entitlement-mismatch", rel, key))
    return found


def _codesign(args: List[str]) -> subprocess.CompletedProcess:
    try:
        return subprocess.run(["codesign", *args], capture_output=True, timeout=120, check=False)
    except (OSError, subprocess.SubprocessError) as error:
        raise Unreadable(f"codesign could not run: {type(error).__name__}") from None


def read_signature(bundle: Path) -> dict:
    result = _codesign(["-dv", str(bundle)])
    details = (result.stdout + result.stderr).decode("utf-8", "replace")
    if result.returncode != 0:
        return {"signed": False, "team": None}
    fields = dict(re.findall(r"(?m)^([A-Za-z]+)=(.*)$", details))
    team = fields.get("TeamIdentifier", "").strip()
    return {
        "signed": fields.get("Signature", "").strip() != "adhoc",
        "team": team if team and team != "not set" else None,
    }


def read_signed_entitlements(bundle: Path, rel: str) -> dict:
    result = _codesign(["-d", "--entitlements", "-", "--xml", str(bundle)])
    if result.returncode != 0:
        raise Unreadable(f"cannot read the signed entitlements of {rel}")
    payload = result.stdout.strip()
    if not payload:
        return {}
    try:
        entitlements = plistlib.loads(payload)
    except Exception:  # noqa: BLE001 - any parse failure is unreadable input
        raise Unreadable(f"the signed entitlements of {rel} are not a plist") from None
    if not isinstance(entitlements, dict):
        raise Unreadable(f"the signed entitlements of {rel} are not a dictionary")
    return entitlements


def load_plist(path: Path, what: str) -> dict:
    try:
        with path.open("rb") as handle:
            payload = plistlib.load(handle)
    except Exception:  # noqa: BLE001 - any read or parse failure is unreadable input
        raise Unreadable(f"cannot read {what}") from None
    if not isinstance(payload, dict):
        raise Unreadable(f"{what} is not a dictionary")
    return payload


def run(args: argparse.Namespace) -> int:
    team = args.team.strip()
    if TEAM_PATTERN.fullmatch(team) is None:
        print("verify_signed_ipa: --team must be a 10-character Apple Team ID", file=sys.stderr)
        return 2
    app = Path(args.app)
    if not app.is_dir():
        raise Unreadable("--app is not a directory")
    root = Path(args.repo_root)
    try:
        mapping = entitlement_map((root / PROJECT).read_text(encoding="utf-8"))
    except OSError:
        raise Unreadable(f"cannot read {PROJECT} under --repo-root") from None

    bundles = [(app, app.name)] + [
        (appex, f"PlugIns/{appex.name}") for appex in sorted((app / "PlugIns").glob("*.appex")) if appex.is_dir()
    ]
    violations: List[Violation] = []
    for bundle, rel in bundles:
        identifier = load_plist(bundle / "Info.plist", f"{rel}/Info.plist").get("CFBundleIdentifier")
        if not isinstance(identifier, str) or not identifier:
            raise Unreadable(f"{rel}/Info.plist has no CFBundleIdentifier")
        file = mapping.get(identifier)
        expected = load_plist(root / file, file) if file else None
        signature = dict(read_signature(bundle), identifier=identifier)
        signed = read_signed_entitlements(bundle, rel) if signature["signed"] else None
        violations += check_bundle(rel, signature, signed, expected, team)

    for rule, rel, key in violations:
        print(f"{rule}: {rel}: {key}")
    print(
        f"verify_signed_ipa: checked app + {len(bundles) - 1} appex for team {team}; {len(violations)} violation(s)",
        file=sys.stderr,
    )
    return 1 if violations else 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Verify the signed entitlements of an exported ChapterFlow.app.")
    parser.add_argument("--app", required=True, help="path to Payload/ChapterFlow.app unzipped from the IPA")
    parser.add_argument("--team", required=True, help="the Apple Team ID the bundles must be signed by")
    parser.add_argument("--repo-root", required=True, help="checkout holding ChapterFlow.xcodeproj and the entitlements files")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    try:
        args = build_parser().parse_args(argv)
    except SystemExit as exit_:
        return 2 if exit_.code else 0
    try:
        return run(args)
    except Unreadable as error:
        print(f"verify_signed_ipa: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
