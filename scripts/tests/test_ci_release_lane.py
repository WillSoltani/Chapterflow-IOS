#!/usr/bin/env python3
"""Release lane tooling: the config writer and the archive verifier.

`scripts/release/write_release_xcconfig.py` writes `Secrets.xcconfig` from the
`CF_*` repository secrets and refuses any value the app's own configuration
validation would reject (CL-008, invariants 1-2). `scripts/release/
verify_release_archive.py` reads the built app bundle and the prepared
`ExportOptions.plist` and fails on placeholder configuration, a placeholder
Team ID, mismatched bundle versions, a missing export-compliance declaration,
or an embedded framework that is newer than the deployment target or loaded by
nothing (invariants 3, 6, 8, 11 and 14). `ReleaseWorkflowTests` reads
`.github/workflows/release.yml` and `docs/ios/SIGNING-AND-RELEASE.md`
(invariants 1-10, 13 and 16), `ReleaseHygienePlistTests` reads
`Config/Info.plist` (invariant 11), and `StoreKitConfigTests` pins
`Config/StoreKit/ChapterFlow.storekit` to App Store Connect and runs copies of
`scripts/storekit-config-guard.sh` against drifted catalogues (invariant 15).

Every test is hermetic: synthetic values, temporary directories, subprocess
runs of the scripts. No Xcode, no network, no real secrets. The verifier's
`otool -L` linkage probe is replaced by a JSON map through its test-only
`--test-linkage-map` seam, so these tests run on any runner.
"""

from __future__ import annotations

import json
import os
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Dict, List, Optional


ROOT = Path(__file__).resolve().parents[2]
RELEASE = ROOT / "scripts/release"
WRITER = RELEASE / "write_release_xcconfig.py"
VERIFIER = RELEASE / "verify_release_archive.py"
ALLOWLIST = RELEASE / "verifier-allowlist.json"
EXAMPLE = ROOT / "Secrets.example.xcconfig"
EXPORT_OPTIONS = ROOT / "Config/ExportOptions.plist"

# Every key Secrets.example.xcconfig declares, in its order.
EXAMPLE_KEYS = (
    "API_BASE_URL",
    "COGNITO_REGION",
    "COGNITO_USER_POOL_ID",
    "COGNITO_CLIENT_ID",
    "COGNITO_DOMAIN",
    "SENTRY_DSN",
    "SK_MONTHLY_PRODUCT_ID",
    "SK_ANNUAL_PRODUCT_ID",
    "SK_ANNUAL_UPFRONT_PRODUCT_ID",
)
# Keys the writer reads from a CF_<KEY> secret (the upfront id is written empty, OD-05).
SECRET_KEYS = EXAMPLE_KEYS[:-1]

# Synthetic, valid values (the brief's Lanes step 3d set). Never real secrets.
SYNTHETIC_ENV = {
    "CF_API_BASE_URL": "https://release-check.chapterflow.invalid",
    "CF_COGNITO_REGION": "us-east-1",
    "CF_COGNITO_USER_POOL_ID": "us-east-1_SynthPool01",
    "CF_COGNITO_CLIENT_ID": "synthclient0123456789",
    "CF_COGNITO_DOMAIN": "release-check.auth.us-east-1.amazoncognito.com",
    "CF_SENTRY_DSN": "https://0123456789abcdef0123456789abcdef@o0.ingest.sentry.io/0",
    "CF_SK_MONTHLY_PRODUCT_ID": "com.chapterflow.pro.monthly",
    "CF_SK_ANNUAL_PRODUCT_ID": "com.chapterflow.pro.annual",
}

# Built Info.plist key for each xcconfig key (Config/Info.plist expansions).
PLIST_KEY = {
    "API_BASE_URL": "APIBaseURL",
    "COGNITO_REGION": "CognitoRegion",
    "COGNITO_USER_POOL_ID": "CognitoUserPoolID",
    "COGNITO_CLIENT_ID": "CognitoClientID",
    "COGNITO_DOMAIN": "CognitoDomain",
    "SENTRY_DSN": "SentryDSN",
    "SK_MONTHLY_PRODUCT_ID": "SKMonthlyProductID",
    "SK_ANNUAL_PRODUCT_ID": "SKAnnualProductID",
    "SK_ANNUAL_UPFRONT_PRODUCT_ID": "SKAnnualUpfrontProductID",
}

APPEXES = (
    "ActionExtension",
    "ChapterflowWidgets",
    "NotificationContent",
    "NotificationService",
    "ShareExtension",
)

REFUSED_LINE = re.compile(r"^refused: ([A-Z][A-Z0-9_]*) \(from (CF_[A-Z0-9_]+)\): ([a-z0-9-]+)$", re.MULTILINE)
VIOLATION_LINE = re.compile(r"^([a-z0-9-]+): (\S+): (\S+)$", re.MULTILINE)
ALLOWLISTED_LINE = re.compile(r"^allowlisted ([a-z0-9-]+): (\S+): (\S+)$", re.MULTILINE)
XCCONFIG_LINE = re.compile(r"^([A-Z][A-Z0-9_]*)\s*=\s*(.*?)\s*$")


def clean_env(extra: Dict[str, str]) -> Dict[str, str]:
    """A minimal environment: no inherited CF_* or SENTRY_* value can leak in."""
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "PYTHONDONTWRITEBYTECODE": "1"}
    env.update(extra)
    return env


def parse_xcconfig(text: str) -> Dict[str, str]:
    values: Dict[str, str] = {}
    for line in text.splitlines():
        if line.lstrip().startswith("//"):
            continue
        match = XCCONFIG_LINE.match(line)
        if match:
            values[match.group(1)] = match.group(2)
    return values


def xcconfig_expand(value: str) -> str:
    """The value the build sees: the `$()` escape expands to nothing."""
    return value.replace("$()", "")


def example_values() -> Dict[str, str]:
    """The committed example values as the app would see them after expansion."""
    return {key: xcconfig_expand(value) for key, value in parse_xcconfig(EXAMPLE.read_text()).items()}


class ReleaseConfigWriterTests(unittest.TestCase):
    """CL-008, invariants 1-2 (red-team target A)."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="cf-release-writer-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.out = self.tmp / "Secrets.xcconfig"

    def run_writer(self, env: Dict[str, str], *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, str(WRITER), "--out", str(self.out), *args],
            env=clean_env(env),
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )

    def refused(self, result: subprocess.CompletedProcess) -> Dict[str, str]:
        output = result.stdout + result.stderr
        return {match.group(1): match.group(3) for match in REFUSED_LINE.finditer(output)}

    def assert_no_value_printed(self, result: subprocess.CompletedProcess, values) -> None:
        output = result.stdout + result.stderr
        for value in values:
            if value and len(value) >= 4:
                self.assertNotIn(value, output, "the writer printed a configuration value")

    def assert_refused_exactly(self, env: Dict[str, str], expected: set) -> subprocess.CompletedProcess:
        result = self.run_writer(env)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(set(self.refused(result)), expected, result.stdout + result.stderr)
        self.assertFalse(self.out.exists(), "a refused run must not write Secrets.xcconfig")
        self.assert_no_value_printed(result, env.values())
        return result

    def test_example_declares_the_keys_the_writer_owns(self) -> None:
        self.assertEqual(tuple(parse_xcconfig(EXAMPLE.read_text())), EXAMPLE_KEYS)

    def test_refuses_every_committed_example_placeholder(self) -> None:
        values = example_values()
        env = {f"CF_{key}": values[key] for key in SECRET_KEYS}
        result = self.assert_refused_exactly(
            env,
            {"API_BASE_URL", "COGNITO_USER_POOL_ID", "COGNITO_CLIENT_ID", "COGNITO_DOMAIN", "SENTRY_DSN"},
        )
        categories = self.refused(result)
        self.assertEqual(categories["API_BASE_URL"], "template-value")
        self.assertEqual(categories["COGNITO_USER_POOL_ID"], "placeholder")
        self.assertEqual(categories["COGNITO_CLIENT_ID"], "placeholder")
        self.assertEqual(categories["COGNITO_DOMAIN"], "template-value")
        self.assertEqual(categories["SENTRY_DSN"], "empty")

    def test_refuses_missing_secret_without_printing_values(self) -> None:
        env = dict(SYNTHETIC_ENV)
        del env["CF_COGNITO_CLIENT_ID"]
        env["CF_SENTRY_DSN"] = ""
        env["CF_API_BASE_URL"] = "https://leak-sentinel-q7z.chapterflow.invalid/api?token=leak-sentinel-q7z"
        result = self.assert_refused_exactly(env, {"API_BASE_URL", "COGNITO_CLIENT_ID", "SENTRY_DSN"})
        self.assertEqual(self.refused(result)["COGNITO_CLIENT_ID"], "missing")
        self.assertNotIn("leak-sentinel-q7z", result.stdout + result.stderr)

    def test_refuses_origin_only_production_api_base_url(self) -> None:
        for url in (
            "https://app.chapterflow.ca",
            "https://app.chapterflow.ca/",
            "https://app.chapterflow.ca/app/api/",
            "https://app.chapterflow.ca/book",
            "https://APP.chapterflow.ca/api",
        ):
            with self.subTest(url=url):
                env = dict(SYNTHETIC_ENV, CF_API_BASE_URL=url)
                result = self.assert_refused_exactly(env, {"API_BASE_URL"})
                self.assertEqual(self.refused(result)["API_BASE_URL"], "production-path")

    def test_production_api_base_url_with_app_api_path_is_written(self) -> None:
        env = dict(SYNTHETIC_ENV, CF_API_BASE_URL="https://app.chapterflow.ca/app/api")
        result = self.run_writer(env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        written = parse_xcconfig(self.out.read_text())
        self.assertEqual(written["API_BASE_URL"], "https:/$()/app.chapterflow.ca/app/api")

    def test_writes_every_example_key_escaped_and_round_trips(self) -> None:
        result = self.run_writer(SYNTHETIC_ENV)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assert_no_value_printed(result, SYNTHETIC_ENV.values())
        text = self.out.read_text()
        written = parse_xcconfig(text)
        self.assertEqual(tuple(written), EXAMPLE_KEYS, "every example key, in the example's order")
        for key in SECRET_KEYS:
            with self.subTest(key=key):
                self.assertNotIn("//", written[key], "an unescaped // truncates the value to a comment")
                self.assertEqual(xcconfig_expand(written[key]), SYNTHETIC_ENV[f"CF_{key}"])
        self.assertEqual(written["API_BASE_URL"], "https:/$()/release-check.chapterflow.invalid")
        self.assertEqual(written["SK_ANNUAL_UPFRONT_PRODUCT_ID"], "", "OD-05: no upfront product")
        for line in text.splitlines():
            if line.startswith("//"):
                for value in SYNTHETIC_ENV.values():
                    self.assertNotIn(value, line, "no comment may carry a value")
        self.assertEqual(stat.S_IMODE(self.out.stat().st_mode), 0o600)

    def test_escapes_every_double_slash_in_a_path(self) -> None:
        env = dict(SYNTHETIC_ENV, CF_SENTRY_DSN="https://key0123456789@o0.ingest.sentry.invalid/a///b//0")
        result = self.run_writer(env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        written = parse_xcconfig(self.out.read_text())["SENTRY_DSN"]
        self.assertNotIn("//", written)
        self.assertEqual(xcconfig_expand(written), env["CF_SENTRY_DSN"])

    def test_ignores_an_upfront_product_secret(self) -> None:
        env = dict(SYNTHETIC_ENV, CF_SK_ANNUAL_UPFRONT_PRODUCT_ID="com.chapterflow.pro.annual.upfront")
        result = self.run_writer(env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(parse_xcconfig(self.out.read_text())["SK_ANNUAL_UPFRONT_PRODUCT_ID"], "")

    def test_refuses_values_the_app_would_reject(self) -> None:
        cases = (
            ("CF_API_BASE_URL", "http://release-check.chapterflow.invalid", "API_BASE_URL"),
            ("CF_API_BASE_URL", "https://user:pw@release-check.chapterflow.invalid", "API_BASE_URL"),
            ("CF_API_BASE_URL", "https://release-check.chapterflow.invalid/api#frag", "API_BASE_URL"),
            ("CF_API_BASE_URL", "https://release-check.chapterflow.invalid/api?", "API_BASE_URL"),
            ("CF_API_BASE_URL", "https://bad_host.invalid", "API_BASE_URL"),
            ("CF_API_BASE_URL", "release-check.chapterflow.invalid", "API_BASE_URL"),
            ("CF_API_BASE_URL", "https://$(API_HOST)/api", "API_BASE_URL"),
            ("CF_API_BASE_URL", "https://release-check.chapterflow.invalid/a\nCOGNITO_REGION = x", "API_BASE_URL"),
            ("CF_API_BASE_URL", "https://release-check.chapterflow.invalid/$HOME", "API_BASE_URL"),
            ("CF_COGNITO_REGION", "US-EAST-1", "COGNITO_REGION"),
            ("CF_COGNITO_USER_POOL_ID", "us-west-2_SynthPool01", "COGNITO_USER_POOL_ID"),
            ("CF_COGNITO_USER_POOL_ID", "SynthPool01", "COGNITO_USER_POOL_ID"),
            ("CF_COGNITO_CLIENT_ID", "short123", "COGNITO_CLIENT_ID"),
            ("CF_COGNITO_CLIENT_ID", "synth-client-0123456789", "COGNITO_CLIENT_ID"),
            ("CF_COGNITO_DOMAIN", "release-check.auth.us-west-2.amazoncognito.com", "COGNITO_DOMAIN"),
            ("CF_COGNITO_DOMAIN", "release-check.login.us-east-1.amazoncognito.com", "COGNITO_DOMAIN"),
            ("CF_COGNITO_DOMAIN", "https://release-check.auth.us-east-1.amazoncognito.com", "COGNITO_DOMAIN"),
            ("CF_COGNITO_DOMAIN", "localhost", "COGNITO_DOMAIN"),
            ("CF_SENTRY_DSN", "http://key0123456789@o0.ingest.sentry.invalid/0", "SENTRY_DSN"),
            ("CF_SENTRY_DSN", "not a url", "SENTRY_DSN"),
            ("CF_SK_MONTHLY_PRODUCT_ID", "com.chapterflow.pro.monthly2", "SK_MONTHLY_PRODUCT_ID"),
            ("CF_SK_ANNUAL_PRODUCT_ID", "com.chapterflow.pro.monthly", "SK_ANNUAL_PRODUCT_ID"),
            ("CF_SK_ANNUAL_PRODUCT_ID", "changeme", "SK_ANNUAL_PRODUCT_ID"),
            ("CF_COGNITO_CLIENT_ID", "xxxxxxx12345", "COGNITO_CLIENT_ID"),
        )
        for secret, value, field in cases:
            with self.subTest(secret=secret, value=value):
                env = dict(SYNTHETIC_ENV)
                env[secret] = value
                self.assert_refused_exactly(env, {field})

    def test_a_region_mismatch_names_only_the_dependent_fields(self) -> None:
        env = dict(SYNTHETIC_ENV, CF_COGNITO_REGION="eu-west-1")
        result = self.assert_refused_exactly(env, {"COGNITO_USER_POOL_ID", "COGNITO_DOMAIN"})
        self.assertEqual(set(self.refused(result).values()), {"region-mismatch"})

    def test_refuses_to_overwrite_an_existing_file(self) -> None:
        self.out.write_text("API_BASE_URL = local\n")
        result = self.run_writer(SYNTHETIC_ENV)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertEqual(self.out.read_text(), "API_BASE_URL = local\n")


def write_plist(path: Path, payload: dict, binary: bool = False) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as handle:
        plistlib.dump(payload, handle, fmt=plistlib.FMT_BINARY if binary else plistlib.FMT_XML)


def valid_config_plist_values() -> Dict[str, str]:
    values = {PLIST_KEY[key]: SYNTHETIC_ENV[f"CF_{key}"] for key in SECRET_KEYS}
    values["SKAnnualUpfrontProductID"] = ""
    return values


MACHO_MAGIC_64 = bytes.fromhex("cffaedfe")


class SyntheticApp:
    """A Mach-O-free (or magic-only) ChapterFlow.app tree in a temp dir."""

    def __init__(self, root: Path, version: str = "9.8.7", build: str = "4242") -> None:
        self.app = root / "ChapterFlow.app"
        self.app.mkdir(parents=True)
        self.app_plist: dict = {
            "CFBundleIdentifier": "com.chapterflow.ios",
            "CFBundleExecutable": "ChapterFlow",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": build,
            "MinimumOSVersion": "18.0",
            "ITSAppUsesNonExemptEncryption": False,
        }
        self.app_plist.update(valid_config_plist_values())
        self.appex_plists: Dict[str, dict] = {
            name: {
                "CFBundleIdentifier": f"com.chapterflow.ios.{name}",
                "CFBundleExecutable": name,
                "CFBundlePackageType": "XPC!",
                "CFBundleShortVersionString": version,
                "CFBundleVersion": build,
                "MinimumOSVersion": "18.0",
            }
            for name in APPEXES
        }
        # bundle-relative Mach-O path -> install names it links (the otool -L stand-in)
        self.linkage: Dict[str, List[str]] = {"ChapterFlow": ["/usr/lib/libSystem.B.dylib"]}
        for name in APPEXES:
            self.linkage[f"PlugIns/{name}.appex/{name}"] = ["/usr/lib/libSystem.B.dylib"]
        self.frameworks: List[tuple] = []

    def add_framework(self, container: str, name: str, min_os: Optional[str], linked_by: Optional[str]) -> str:
        """Embed `name`.framework under `container` ("" for the app, or an appex path)."""
        prefix = f"{container}/" if container else ""
        rel = f"{prefix}Frameworks/{name}.framework"
        plist = {"CFBundleExecutable": name, "CFBundlePackageType": "FMWK", "CFBundleIdentifier": f"io.synthetic.{name}"}
        if min_os is not None:
            plist["MinimumOSVersion"] = min_os
        self.frameworks.append((rel, plist))
        # The framework's own binary links only itself (an LC_ID_DYLIB-like self entry).
        self.linkage[f"{rel}/{name}"] = [f"@rpath/{name}.framework/{name}"]
        if linked_by is not None:
            self.linkage[linked_by].append(f"@rpath/{name}.framework/{name}")
        return rel

    def materialize(self, macho_magic: bool = False) -> Path:
        write_plist(self.app / "Info.plist", self.app_plist, binary=True)
        for name, plist in self.appex_plists.items():
            if plist is not None:
                write_plist(self.app / f"PlugIns/{name}.appex/Info.plist", plist, binary=(name == "ShareExtension"))
        for rel, plist in self.frameworks:
            write_plist(self.app / rel / "Info.plist", plist, binary=True)
        content = MACHO_MAGIC_64 + b"\0" * 28 if macho_magic else b"synthetic, not a Mach-O\n"
        for rel in self.linkage:
            path = self.app / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)
        return self.app


class ArchiveVerifierTests(unittest.TestCase):
    """CL-008 (C, D), CL-064 (E), CL-146 (H), CR1-release-binary-hygiene-06 (K): verifier halves."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="cf-release-verifier-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bundle = SyntheticApp(self.tmp / "Products")
        self.empty_allowlist = self.tmp / "empty-allowlist.json"
        self.empty_allowlist.write_text(json.dumps({"schemaVersion": 1, "entries": []}))

    def verify(
        self,
        *args: str,
        version: str = "9.8.7",
        build: str = "4242",
        allowlist: Optional[Path] = None,
        stub_linkage: bool = True,
        env: Optional[Dict[str, str]] = None,
        materialize: bool = True,
    ) -> subprocess.CompletedProcess:
        app = self.bundle.materialize() if materialize else self.bundle.app
        command = [
            sys.executable,
            str(VERIFIER),
            "--app",
            str(app),
            "--expect-version",
            version,
            "--expect-build",
            build,
            *args,
        ]
        if allowlist is not None:
            command += ["--allowlist", str(allowlist)]
        if stub_linkage:
            linkage = self.tmp / "linkage.json"
            linkage.write_text(json.dumps(self.bundle.linkage))
            command += ["--test-linkage-map", str(linkage)]
        return subprocess.run(
            command,
            env=clean_env(env or {}),
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )

    def violations(self, result: subprocess.CompletedProcess) -> set:
        return {match.groups() for match in VIOLATION_LINE.finditer(result.stdout)}

    def assert_clean(self, result: subprocess.CompletedProcess) -> None:
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.violations(result), set(), result.stdout)

    def assert_violations(self, result: subprocess.CompletedProcess, expected: set) -> None:
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(self.violations(result), expected, result.stdout + result.stderr)

    def assert_no_value_printed(self, result: subprocess.CompletedProcess, values) -> None:
        output = result.stdout + result.stderr
        for value in values:
            if isinstance(value, str) and len(value) >= 4:
                self.assertNotIn(value, output, "the verifier printed a value")

    def synthetic_export_options(self, team_id: Optional[str]) -> Path:
        with EXPORT_OPTIONS.open("rb") as handle:
            payload = plistlib.load(handle)
        if team_id is None:
            payload.pop("teamID", None)
        else:
            payload["teamID"] = team_id
        path = self.tmp / "prepared" / "ExportOptions.plist"
        write_plist(path, payload)
        return path

    def test_clean_synthetic_archive_passes_every_check(self) -> None:
        self.bundle.add_framework("", "Synthkit", "17.0", linked_by="ChapterFlow")
        result = self.verify(
            "--config-check",
            "--export-options",
            str(self.synthetic_export_options("SYNTH00001")),
            allowlist=self.empty_allowlist,
        )
        self.assert_clean(result)
        self.assert_no_value_printed(result, list(valid_config_plist_values().values()) + ["SYNTH00001"])
        self.assertIn("--test-linkage-map", result.stderr, "a stubbed probe must say so")

    def test_rejects_placeholder_config_in_built_info_plist(self) -> None:
        self.bundle.app_plist["APIBaseURL"] = "https://api.chapterflow.example.com"
        result = self.verify("--config-check")
        self.assert_violations(result, {("config-template-value", "Info.plist", "APIBaseURL")})
        self.assert_no_value_printed(result, ["https://api.chapterflow.example.com"])
        # The check is off for the example-config CI builds.
        self.assert_clean(self.verify())

    def test_rejects_the_example_config_as_built(self) -> None:
        for key, value in example_values().items():
            self.bundle.app_plist[PLIST_KEY[key]] = value
        result = self.verify("--config-check")
        self.assert_violations(
            result,
            {
                ("config-template-value", "Info.plist", "APIBaseURL"),
                ("config-placeholder", "Info.plist", "CognitoUserPoolID"),
                ("config-placeholder", "Info.plist", "CognitoClientID"),
                ("config-template-value", "Info.plist", "CognitoDomain"),
                ("config-empty", "Info.plist", "SentryDSN"),
            },
        )

    def test_rejects_each_unusable_built_config_value(self) -> None:
        cases = (
            ("SentryDSN", "$(SENTRY_DSN)", ("config-unexpanded", "Info.plist", "SentryDSN")),
            ("SentryDSN", "", ("config-empty", "Info.plist", "SentryDSN")),
            ("CognitoUserPoolID", "us-east-1_XXXXXXXXX", ("config-placeholder", "Info.plist", "CognitoUserPoolID")),
            ("APIBaseURL", "https://app.chapterflow.ca", ("config-production-path", "Info.plist", "APIBaseURL")),
            ("APIBaseURL", "https:", ("config-malformed", "Info.plist", "APIBaseURL")),
            ("CognitoRegion", 7, ("config-malformed", "Info.plist", "CognitoRegion")),
            ("SKMonthlyProductID", "com.chapterflow.pro.weekly", ("config-not-od05-product", "Info.plist", "SKMonthlyProductID")),
            ("SKAnnualUpfrontProductID", "com.chapterflow.pro.annual.upfront", ("config-not-empty", "Info.plist", "SKAnnualUpfrontProductID")),
            ("CognitoDomain", None, ("config-missing", "Info.plist", "CognitoDomain")),
            ("SKAnnualUpfrontProductID", None, ("config-missing", "Info.plist", "SKAnnualUpfrontProductID")),
        )
        for key, value, expected in cases:
            with self.subTest(key=key, value=value):
                self.bundle = SyntheticApp(Path(tempfile.mkdtemp(dir=self.tmp)))
                if value is None:
                    del self.bundle.app_plist[key]
                else:
                    self.bundle.app_plist[key] = value
                self.assert_violations(self.verify("--config-check"), {expected})

    def test_verifier_and_writer_share_one_rule_set(self) -> None:
        source = VERIFIER.read_text()
        self.assertRegex(source, r"(?m)^\s*(?:import write_release_xcconfig|from write_release_xcconfig import)")
        corpus = (
            ("COGNITO_CLIENT_ID", "XXXXXXXXXXXXXXXXXXXXXXXXXX"),
            ("COGNITO_CLIENT_ID", "xxxxxxx12345"),
            ("COGNITO_DOMAIN", "auth.your_domain.auth.us-east-1.amazoncognito.com"),
            ("COGNITO_DOMAIN", "release-check.auth.eu-west-1.amazoncognito.com"),
            ("API_BASE_URL", "https://release-check.chapterflow.invalid/<path>"),
            ("API_BASE_URL", "https://app.chapterflow.ca/app/api/"),
            ("SENTRY_DSN", "TODO"),
            ("COGNITO_USER_POOL_ID", "us-east-1_ok"),
        )
        writer_tmp = Path(tempfile.mkdtemp(dir=self.tmp))
        for index, (key, value) in enumerate(corpus):
            with self.subTest(key=key, value=value):
                out = writer_tmp / f"{index}.xcconfig"
                written = subprocess.run(
                    [sys.executable, str(WRITER), "--out", str(out)],
                    env=clean_env(dict(SYNTHETIC_ENV, **{f"CF_{key}": value})),
                    capture_output=True,
                    text=True,
                    timeout=60,
                    check=False,
                )
                writer_fields = {
                    PLIST_KEY[m.group(1)]: m.group(3) for m in REFUSED_LINE.finditer(written.stdout + written.stderr)
                }
                self.bundle = SyntheticApp(Path(tempfile.mkdtemp(dir=self.tmp)))
                self.bundle.app_plist[PLIST_KEY[key]] = value
                verified = self.verify("--config-check")
                verifier_fields = {
                    field: rule[len("config-"):]
                    for rule, path, field in self.violations(verified)
                    if rule.startswith("config-")
                }
                self.assertEqual(writer_fields, verifier_fields)
                self.assertEqual(written.returncode == 0, verified.returncode == 0)

    def test_rejects_placeholder_team_id_in_export_options(self) -> None:
        expected = {("export-team-id", "ExportOptions.plist", "teamID")}
        committed = self.tmp / "committed" / "ExportOptions.plist"
        committed.parent.mkdir()
        shutil.copyfile(EXPORT_OPTIONS, committed)
        result = self.verify("--export-options", str(committed))
        self.assert_violations(result, expected)
        self.assert_no_value_printed(result, ["TEAM_ID_PLACEHOLDER"])
        for team_id in ("", "   ", None, "XXXXXXXXXX", "team-id"):
            with self.subTest(team_id=team_id):
                self.assert_violations(self.verify("--export-options", str(self.synthetic_export_options(team_id))), expected)
        result = self.verify("--export-options", str(self.synthetic_export_options("SYNTH00001")))
        self.assert_clean(result)
        self.assert_no_value_printed(result, ["SYNTH00001"])

    def test_unreadable_export_options_is_a_usage_error(self) -> None:
        result = self.verify("--export-options", str(self.tmp / "absent" / "ExportOptions.plist"))
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def test_rejects_extension_version_mismatch(self) -> None:
        self.bundle.appex_plists["ShareExtension"]["CFBundleVersion"] = "1"
        self.assert_violations(
            self.verify(),
            {("version-mismatch", "PlugIns/ShareExtension.appex/Info.plist", "CFBundleVersion")},
        )
        self.bundle.appex_plists["ShareExtension"]["CFBundleVersion"] = "4242"
        self.bundle.appex_plists["ChapterflowWidgets"]["CFBundleShortVersionString"] = "1.0"
        del self.bundle.appex_plists["NotificationService"]["CFBundleVersion"]
        self.bundle.app_plist["CFBundleShortVersionString"] = "1.0"
        result = self.verify()
        self.assert_violations(
            result,
            {
                ("version-mismatch", "PlugIns/ChapterflowWidgets.appex/Info.plist", "CFBundleShortVersionString"),
                ("version-mismatch", "PlugIns/NotificationService.appex/Info.plist", "CFBundleVersion"),
                ("version-mismatch", "Info.plist", "CFBundleShortVersionString"),
            },
        )
        self.assert_no_value_printed(result, ["9.8.7", "4242"])

    def test_every_bundle_at_the_expected_versions_passes(self) -> None:
        self.bundle = SyntheticApp(self.tmp / "v1", version="1.0", build="1")
        self.assert_clean(self.verify(version="1.0", build="1"))
        self.assert_violations(
            self.verify(version="9.8.7", build="4242", materialize=False),
            {("version-mismatch", rel, field)
             for rel in ["Info.plist"] + [f"PlugIns/{n}.appex/Info.plist" for n in APPEXES]
             for field in ("CFBundleShortVersionString", "CFBundleVersion")},
        )

    def test_rejects_malformed_expected_versions(self) -> None:
        for version, build in (("v1.0.0", "1"), ("1", "1"), ("1.0.0.0", "1"), ("1.0.0", "0"), ("1.0.0", "-3"), ("1.0.0", "1a")):
            with self.subTest(version=version, build=build):
                self.assertEqual(self.verify(version=version, build=build).returncode, 2)

    def test_rejects_missing_or_true_encryption_key(self) -> None:
        expected = {("encryption-declaration", "Info.plist", "ITSAppUsesNonExemptEncryption")}
        for value in (None, True, "NO", 0, "false"):
            with self.subTest(value=value):
                self.bundle = SyntheticApp(Path(tempfile.mkdtemp(dir=self.tmp)))
                if value is None:
                    del self.bundle.app_plist["ITSAppUsesNonExemptEncryption"]
                else:
                    self.bundle.app_plist["ITSAppUsesNonExemptEncryption"] = value
                self.assert_violations(self.verify(), expected)
        self.bundle = SyntheticApp(Path(tempfile.mkdtemp(dir=self.tmp)))
        self.assert_clean(self.verify())

    def test_rejects_unloaded_or_future_min_os_framework(self) -> None:
        # The CR1-06 shape: a 100.0 stub nothing links.
        self.bundle.add_framework("", "Sentry", "100.0", linked_by=None)
        self.assert_violations(
            self.verify(allowlist=self.empty_allowlist),
            {
                ("framework-min-os", "Frameworks/Sentry.framework", "MinimumOSVersion"),
                ("framework-unloaded", "Frameworks/Sentry.framework", "Sentry"),
            },
        )
        cases = (
            ("", "Futurekit", "18.1", "ChapterFlow",
             {("framework-min-os", "Frameworks/Futurekit.framework", "MinimumOSVersion")}),
            ("", "Nominkit", None, "ChapterFlow",
             {("framework-min-os", "Frameworks/Nominkit.framework", "MinimumOSVersion")}),
            ("", "Badminkit", "eighteen", "ChapterFlow",
             {("framework-min-os", "Frameworks/Badminkit.framework", "MinimumOSVersion")}),
            ("PlugIns/ShareExtension.appex", "Orphankit", "16.0", None,
             {("framework-unloaded", "PlugIns/ShareExtension.appex/Frameworks/Orphankit.framework", "Orphankit")}),
            ("", "Okkit", "18.0", "PlugIns/ShareExtension.appex/ShareExtension", set()),
            ("PlugIns/ChapterflowWidgets.appex", "Widgetkit", "18", "PlugIns/ChapterflowWidgets.appex/ChapterflowWidgets", set()),
        )
        for container, name, min_os, linked_by, expected in cases:
            with self.subTest(name=name):
                self.bundle = SyntheticApp(Path(tempfile.mkdtemp(dir=self.tmp)))
                self.bundle.add_framework(container, name, min_os, linked_by=linked_by)
                result = self.verify(allowlist=self.empty_allowlist)
                if expected:
                    self.assert_violations(result, expected)
                else:
                    self.assert_clean(result)

    def test_a_framework_linked_only_by_another_unloaded_framework_still_counts_as_loaded(self) -> None:
        # Linkage is "some Mach-O in the bundle other than the framework itself".
        self.bundle.add_framework("", "Basekit", "17.0", linked_by=None)
        self.bundle.add_framework("", "Topkit", "17.0", linked_by="ChapterFlow")
        self.bundle.linkage["Frameworks/Topkit.framework/Topkit"].append("@rpath/Basekit.framework/Basekit")
        self.assert_clean(self.verify(allowlist=self.empty_allowlist))

    def test_committed_allowlist_reports_the_sentry_stub_without_failing(self) -> None:
        self.bundle.add_framework("", "Sentry", "100.0", linked_by=None)
        result = self.verify()
        self.assert_clean(result)
        allowlisted = {m.groups() for m in ALLOWLISTED_LINE.finditer(result.stdout)}
        self.assertEqual(
            allowlisted,
            {
                ("framework-min-os", "Frameworks/Sentry.framework", "MinimumOSVersion"),
                ("framework-unloaded", "Frameworks/Sentry.framework", "Sentry"),
            },
        )
        # The allowlist names one path; the same stub in an extension still fails.
        self.bundle = SyntheticApp(Path(tempfile.mkdtemp(dir=self.tmp)))
        self.bundle.add_framework("PlugIns/ShareExtension.appex", "Sentry", "100.0", linked_by=None)
        self.assertEqual(self.verify().returncode, 1)

    def test_committed_allowlist_has_exactly_the_sentry_entry(self) -> None:
        payload = json.loads(ALLOWLIST.read_text())
        entries = payload["entries"]
        self.assertEqual(len(entries), 1)
        entry = entries[0]
        self.assertEqual(entry["path"], "Frameworks/Sentry.framework")
        self.assertEqual(sorted(entry["rules"]), ["framework-min-os", "framework-unloaded"])
        self.assertIn("W8-TESTFLIGHT validates", entry["validation"])
        self.assertEqual(entry["issue"], "CR1-release-binary-hygiene-06")
        reason = entry["reason"].lower()
        for phrase in ("static", "100.0", "privacyinfo.xcprivacy"):
            self.assertIn(phrase, reason)

    def test_allowlist_cannot_cover_a_non_framework_rule(self) -> None:
        allowlist = self.tmp / "wide-allowlist.json"
        allowlist.write_text(json.dumps({"schemaVersion": 1, "entries": [{
            "path": "Info.plist", "rules": ["encryption-declaration"], "reason": "r",
            "validation": "W8-TESTFLIGHT validates", "issue": "x"}]}))
        del self.bundle.app_plist["ITSAppUsesNonExemptEncryption"]
        self.assertEqual(self.verify(allowlist=allowlist).returncode, 2)

    def test_real_probe_without_otool_is_unknown_not_clean(self) -> None:
        self.bundle.add_framework("", "Synthkit", "17.0", linked_by="ChapterFlow")
        app = self.bundle.materialize(macho_magic=True)
        no_tools = self.tmp / "no-tools"
        no_tools.mkdir()
        result = subprocess.run(
            [sys.executable, str(VERIFIER), "--app", str(app), "--expect-version", "9.8.7", "--expect-build", "4242"],
            env=clean_env({"PATH": str(no_tools)}),
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
        )
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("otool", result.stderr)

    def test_unreadable_bundle_is_a_usage_error(self) -> None:
        result = subprocess.run(
            [sys.executable, str(VERIFIER), "--app", str(self.tmp / "Absent.app"),
             "--expect-version", "1.0", "--expect-build", "1"],
            env=clean_env({}), capture_output=True, text=True, timeout=60, check=False,
        )
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.bundle.materialize()
        (self.bundle.app / "PlugIns/ShareExtension.appex/Info.plist").write_bytes(b"not a plist")
        result = self.verify(materialize=False)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)


RELEASE_WORKFLOW = ROOT / ".github/workflows/release.yml"
INFO_PLIST = ROOT / "Config/Info.plist"
PBXPROJ = ROOT / "ChapterFlow.xcodeproj/project.pbxproj"

# The CF_* secrets the writer reads (Contracts table), mapped one to one.
WRITER_SECRETS = tuple(f"CF_{key}" for key in SECRET_KEYS)
SEMVER = r"^[0-9]+\.[0-9]+\.[0-9]+$"
EXPRESSION = re.compile(r"\$\{\{\s*(.*?)\s*\}\}")
OUTPUT_WRITE = re.compile(r"""(?m)^\s*(?:echo|printf)\s+['"]?(?:%s\\n['"]?\s+['"]?)?([A-Za-z_][A-Za-z0-9_-]*)=.*>>\s*"?\$\{?GITHUB_OUTPUT\}?"?""")
SENTRY_CLI_PIN = re.compile(r"@sentry/cli@([0-9]+\.[0-9]+\.[0-9]+)(?![0-9A-Za-z.^~*x+-])")


class WorkflowStep:
    """One `      - ` item of a job's `steps:` list in release.yml."""

    def __init__(self, index: int, text: str) -> None:
        self.index = index
        self.text = text
        lines = text.splitlines()
        # Normalize the `- ` opener so every step key sits at 8 spaces.
        lines[0] = "        " + lines[0][8:]
        self.keys: Dict[str, str] = {}
        self.env: Dict[str, str] = {}
        self.run = ""
        position = 0
        while position < len(lines):
            line = lines[position]
            match = re.match(r"^        ([A-Za-z][A-Za-z0-9_-]*):(?:[ \t]+(.*))?$", line)
            position += 1
            if not match:
                continue
            key, value = match.group(1), (match.group(2) or "").strip()
            block: List[str] = []
            while position < len(lines) and (not lines[position].strip() or lines[position].startswith("          ")):
                block.append(lines[position])
                position += 1
            self.keys[key] = value
            if key == "env":
                for env_line in block:
                    env_match = re.match(r"^          ([A-Za-z_][A-Za-z0-9_]*):[ \t]*(.*?)\s*$", env_line)
                    if env_match:
                        self.env[env_match.group(1)] = env_match.group(2)
            elif key == "run":
                if value in {"|", "|-", ">", ">-"}:
                    self.run = "\n".join(entry[10:] for entry in block).strip("\n") + "\n"
                else:
                    self.run = value + "\n"

    @property
    def name(self) -> str:
        return self.keys.get("name", "")

    def shell_commands(self) -> List[str]:
        """The run text as logical shell lines: continuations joined, comments dropped."""
        joined = re.sub(r"\\\n\s*", " ", self.run)
        return [line.strip() for line in joined.splitlines() if line.strip() and not line.strip().startswith("#")]


class ReleaseWorkflow:
    def __init__(self, path: Path = RELEASE_WORKFLOW) -> None:
        self.source = path.read_text(encoding="utf-8")
        self.triggers = self.source.split("\non:\n", 1)[1].split("\njobs:\n", 1)[0]
        self.jobs_text = self.source.split("\njobs:\n", 1)[1]
        self.jobs: Dict[str, str] = {}
        for chunk in re.split(r"(?m)^(?=  [A-Za-z0-9_-]+:\s*$)", self.jobs_text):
            match = re.match(r"^  ([A-Za-z0-9_-]+):[ \t]*$", chunk.split("\n", 1)[0])
            if match:
                self.jobs[match.group(1)] = chunk
        self.steps: Dict[str, List[WorkflowStep]] = {}
        for job_id, chunk in self.jobs.items():
            steps_text = chunk.split("\n    steps:\n", 1)[1] if "\n    steps:\n" in chunk else ""
            parts = re.split(r"(?m)^(?=      - )", steps_text)[1:]
            self.steps[job_id] = [WorkflowStep(index, part) for index, part in enumerate(parts)]

    def dispatch_inputs(self) -> Dict[str, Dict[str, str]]:
        inputs: Dict[str, Dict[str, str]] = {}
        if "\n  workflow_dispatch:\n    inputs:\n" not in "\n" + self.triggers:
            return inputs
        block = ("\n" + self.triggers).split("\n  workflow_dispatch:\n    inputs:\n", 1)[1]
        current = None
        for line in block.splitlines():
            if line.strip() and not line.startswith("      "):
                break
            name = re.match(r"^      ([A-Za-z_][A-Za-z0-9_-]*):\s*$", line)
            field = re.match(r"^        ([A-Za-z_-]+):\s*(.*?)\s*$", line)
            if name:
                current = name.group(1)
                inputs[current] = {}
            elif field and current:
                inputs[current][field.group(1)] = field.group(2).strip("'\"")
        return inputs


class ReleaseWorkflowTests(unittest.TestCase):
    """CL-008 (B, C, D), CL-064 (E, F), CL-145 (G), NL-release-pipeline-08 (I): release.yml."""

    JOB = "testflight"

    def setUp(self) -> None:
        self.workflow = ReleaseWorkflow()
        self.steps = self.workflow.steps.get(self.JOB, [])
        self.assertTrue(self.steps, "release.yml has no testflight steps (unknown is not empty)")

    # -- helpers --------------------------------------------------------
    def only_step(self, predicate, what: str) -> WorkflowStep:
        found = [step for step in self.steps if predicate(step)]
        self.assertEqual(len(found), 1, f"expected exactly one {what} step, found {[s.name for s in found]}")
        return found[0]

    def archive_step(self) -> WorkflowStep:
        return self.only_step(lambda s: "xcodebuild archive" in s.run, "`xcodebuild archive`")

    def export_step(self) -> WorkflowStep:
        return self.only_step(lambda s: "-exportArchive" in s.run, "`xcodebuild -exportArchive`")

    def upload_step(self) -> WorkflowStep:
        return self.only_step(lambda s: "altool --upload-app" in s.run, "TestFlight upload")

    def verifier_step(self) -> WorkflowStep:
        return self.only_step(lambda s: "scripts/release/verify_release_archive.py" in s.run, "archive verifier")

    def version_step(self) -> WorkflowStep:
        return self.only_step(lambda s: s.keys.get("id") == "version", "`id: version`")

    def assert_fail_closed(self, step: WorkflowStep) -> None:
        self.assertNotIn("if", step.keys, f"{step.name!r} must never be skipped")
        self.assertNotIn("continue-on-error", step.keys, f"{step.name!r} must fail the job")
        for masked in ("|| true", "|| :", "|| exit 0", "set +e"):
            self.assertNotIn(masked, step.run, f"{step.name!r} masks a failure with {masked!r}")

    def env_var_for(self, step: WorkflowStep, expression: str) -> str:
        names = [name for name, value in step.env.items() if EXPRESSION.fullmatch(value) and EXPRESSION.fullmatch(value).group(1) == expression]
        self.assertEqual(len(names), 1, f"{step.name!r} must map ${{{{ {expression} }}}} into exactly one env var")
        return names[0]

    def command_args(self, step: WorkflowStep, program: str) -> List[str]:
        import shlex

        lines = [line for line in step.shell_commands() if program in line]
        self.assertEqual(len(lines), 1, f"{step.name!r} must run {program} exactly once")
        return shlex.split(lines[0], posix=True)

    def run_step(self, step: WorkflowStep, env: Dict[str, str], path_prefix: Optional[Path] = None) -> subprocess.CompletedProcess:
        script = self.tmp / f"step-{step.index}.sh"
        script.write_text(step.run)
        path = os.environ.get("PATH", "/usr/bin:/bin")
        if path_prefix is not None:
            path = f"{path_prefix}{os.pathsep}{path}"
        return subprocess.run(
            ["bash", "-e", str(script)],
            env=dict(env, PATH=path, HOME=str(self.tmp)),
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
            cwd=str(self.tmp),
        )

    @property
    def tmp(self) -> Path:
        if not hasattr(self, "_tmp"):
            self._tmp = Path(tempfile.mkdtemp(prefix="cf-release-workflow-"))
            self.addCleanup(shutil.rmtree, self._tmp, True)
        return self._tmp

    # -- B --------------------------------------------------------------
    def test_secrets_xcconfig_is_written_from_repository_secrets(self) -> None:
        self.assertNotRegex(self.workflow.source, r"cp\s+Secrets\.example\.xcconfig")
        writer = self.only_step(lambda s: "scripts/release/write_release_xcconfig.py" in s.run, "config writer")
        args = self.command_args(writer, "write_release_xcconfig.py")
        self.assertEqual(args, ["python3", "scripts/release/write_release_xcconfig.py", "--out", "Secrets.xcconfig"])
        self.assertLess(writer.index, self.archive_step().index, "the config must exist before Archive")
        self.assert_fail_closed(writer)
        # Exactly the writer's secrets, each from the repository secret of the same name.
        self.assertEqual(set(writer.env), set(WRITER_SECRETS))
        for name in WRITER_SECRETS:
            self.assertEqual(writer.env[name], f"${{{{ secrets.{name} }}}}")
        # Secrets (and every other expression) reach shell text only through env:.
        for job_id, steps in self.workflow.steps.items():
            for step in steps:
                with self.subTest(job=job_id, step=step.name):
                    self.assertIsNone(EXPRESSION.search(step.run), "no ${{ }} expression inside run: text")
        # The written file never leaves the runner and is never echoed.
        self.assertNotIn("upload-artifact", self.workflow.source)
        for step in self.steps:
            if step is not writer:
                self.assertNotIn("Secrets.xcconfig", step.run, f"{step.name!r} touches Secrets.xcconfig")

    # -- C (workflow half) ----------------------------------------------
    def test_archive_is_verified_before_export_and_upload(self) -> None:
        verifier = self.verifier_step()
        archive, export, upload = self.archive_step(), self.export_step(), self.upload_step()
        self.assertLess(archive.index, verifier.index)
        self.assertLess(verifier.index, export.index)
        self.assertLess(verifier.index, upload.index)
        self.assert_fail_closed(verifier)
        args = self.command_args(verifier, "verify_release_archive.py")
        self.assertEqual(args[:2], ["python3", "scripts/release/verify_release_archive.py"])
        flags = args[2:]
        self.assertIn("--config-check", flags)
        self.assertEqual(flags[flags.index("--app") + 1], "$RUNNER_TEMP/ChapterFlow.xcarchive/Products/Applications/ChapterFlow.app")
        self.assertIn('-archivePath "$RUNNER_TEMP/ChapterFlow.xcarchive"', re.sub(r"\\\n\s*", " ", archive.run))
        # The production lane uses the real otool probe and the committed allowlist.
        self.assertNotIn("--test-linkage-map", self.workflow.source)
        self.assertNotIn("--allowlist", flags)

    # -- D (workflow half) ----------------------------------------------
    def test_export_options_are_verified_before_export(self) -> None:
        prepared = "$RUNNER_TEMP/ExportOptions.plist"
        prepare = self.only_step(lambda s: "Config/ExportOptions.plist" in s.run, "Prepare ExportOptions.plist")
        self.assertIn(f'> "{prepared}"', prepare.run)
        self.assertEqual(prepare.env.get("APPLE_TEAM_ID"), "${{ secrets.APPLE_TEAM_ID }}")
        verifier, export = self.verifier_step(), self.export_step()
        self.assertLess(prepare.index, verifier.index)
        self.assertLess(verifier.index, export.index)
        flags = self.command_args(verifier, "verify_release_archive.py")[2:]
        self.assertIn("--export-options", flags)
        self.assertEqual(flags[flags.index("--export-options") + 1], prepared)
        self.assertIn(f'-exportOptionsPlist "{prepared}"', re.sub(r"\\\n\s*", " ", export.run))
        # OD-04's Team ID lives only in the APPLE_TEAM_ID secret.
        self.assertNotIn("ZG3C9QBA8Z", self.workflow.source)

    # -- E (workflow half) ----------------------------------------------
    def test_archive_receives_tag_version_and_monotonic_build_number(self) -> None:
        inputs = self.workflow.dispatch_inputs()
        self.assertIn("version", inputs)
        self.assertEqual(inputs["version"].get("required"), "true")
        version = self.version_step()
        archive, verifier = self.archive_step(), self.verifier_step()
        self.assertLess(version.index, archive.index, "a bad version must fail before Archive")
        self.assert_fail_closed(version)
        self.assertIn(SEMVER, version.run)
        known = {"inputs.version", "github.event_name", "github.ref_type", "github.ref_name", "github.run_number"}
        expressions = {EXPRESSION.fullmatch(value).group(1) for value in version.env.values() if EXPRESSION.fullmatch(value)}
        self.assertEqual(expressions, known, "the version step reads exactly the event, tag, input and run number")
        var = {expression: self.env_var_for(version, expression) for expression in known}

        def outcome(event: str, ref_type: str, ref_name: str, input_version: str, run_number: str):
            output = self.tmp / "github_output"
            output.write_text("")
            env = {
                "GITHUB_OUTPUT": str(output),
                var["github.event_name"]: event,
                var["github.ref_type"]: ref_type,
                var["github.ref_name"]: ref_name,
                var["inputs.version"]: input_version,
                var["github.run_number"]: run_number,
            }
            result = self.run_step(version, env)
            values = dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)
            return result.returncode, values

        good = (
            (("push", "tag", "v1.2.3", "", "57"), {"marketing_version": "1.2.3", "build_number": "57"}),
            (("push", "tag", "v10.0.12", "", "1"), {"marketing_version": "10.0.12", "build_number": "1"}),
            (("workflow_dispatch", "branch", "main", "2.0.0", "58"), {"marketing_version": "2.0.0", "build_number": "58"}),
            (("workflow_dispatch", "tag", "v2.0.0", "2.0.0", "59"), {"marketing_version": "2.0.0", "build_number": "59"}),
        )
        for scenario, expected in good:
            with self.subTest(scenario=scenario):
                code, values = outcome(*scenario)
                self.assertEqual(code, 0)
                self.assertEqual(values, expected)
        bad = (
            ("push", "tag", "v1.2", "", "60"),
            ("push", "tag", "v1.2.3-beta", "", "60"),
            ("push", "tag", "vnext", "", "60"),
            ("push", "tag", "1.2.3", "", "60"),
            ("push", "branch", "main", "", "60"),
            ("workflow_dispatch", "branch", "main", "", "60"),
            ("workflow_dispatch", "branch", "main", "2.0", "60"),
            ("workflow_dispatch", "branch", "main", "v2.0.0", "60"),
            ("workflow_dispatch", "branch", "main", "2.0.0; true", "60"),
            ("workflow_dispatch", "tag", "v2.0.0", "2.0.1", "60"),
            ("workflow_dispatch", "tag", "vnext", "2.0.0", "60"),
            ("push", "tag", "v1.2.3", "", "0"),
            ("push", "tag", "v1.2.3", "", ""),
            ("push", "tag", "v1.2.3", "", "12a"),
            ("schedule", "branch", "main", "1.0.0", "60"),
        )
        for scenario in bad:
            with self.subTest(scenario=scenario):
                code, values = outcome(*scenario)
                self.assertNotEqual(code, 0)
                self.assertNotIn("marketing_version", values)
        # Archive and the verifier read the outputs through env:, and archive overrides the project's 1.0 / 1.
        for step in (archive, verifier):
            with self.subTest(step=step.name):
                self.env_var_for(step, "steps.version.outputs.marketing_version")
                self.env_var_for(step, "steps.version.outputs.build_number")
        marketing = self.env_var_for(archive, "steps.version.outputs.marketing_version")
        build = self.env_var_for(archive, "steps.version.outputs.build_number")
        archive_args = self.command_args(archive, "xcodebuild archive")
        self.assertIn(f"MARKETING_VERSION=${marketing}", archive_args)
        self.assertIn(f"CURRENT_PROJECT_VERSION=${build}", archive_args)
        flags = self.command_args(verifier, "verify_release_archive.py")[2:]
        self.assertEqual(flags[flags.index("--expect-version") + 1], f"${self.env_var_for(verifier, 'steps.version.outputs.marketing_version')}")
        self.assertEqual(flags[flags.index("--expect-build") + 1], f"${self.env_var_for(verifier, 'steps.version.outputs.build_number')}")
        # Versions come from the tag, never from an edit of the project (invariant 8).
        runs = "".join(step.run for step in self.steps)
        for forbidden in ("project.pbxproj", "agvtool", "PlistBuddy"):
            self.assertNotIn(forbidden, runs)
        self.assertEqual(PBXPROJ.read_text().count("MARKETING_VERSION = 1.0;"), 14)

    # -- F --------------------------------------------------------------
    def test_every_step_output_and_input_is_consumed(self) -> None:
        source = self.workflow.jobs_text
        written = set()
        for job_id, steps in self.workflow.steps.items():
            for step in steps:
                for name in OUTPUT_WRITE.findall(step.run):
                    with self.subTest(job=job_id, step=step.name, output=name):
                        step_id = step.keys.get("id")
                        self.assertTrue(step_id, "a step that writes an output needs an id")
                        written.add((step_id, name))
                        self.assertIn(f"steps.{step_id}.outputs.{name}", source, "unread step output")
        read = set(re.findall(r"steps\.([A-Za-z0-9_-]+)\.outputs\.([A-Za-z0-9_-]+)", source))
        self.assertEqual(read - written, set(), "a step output is read but never written")
        for job_id, chunk in self.workflow.jobs.items():
            outputs_block = re.search(r"(?m)^    outputs:\n((?:      .*\n)+)", chunk)
            for name in re.findall(r"(?m)^      ([A-Za-z0-9_-]+):", outputs_block.group(1) if outputs_block else ""):
                with self.subTest(job=job_id, job_output=name):
                    self.assertIn(f"needs.{job_id}.outputs.{name}", source, "unread job output")
        inputs = self.workflow.dispatch_inputs()
        self.assertTrue(inputs, "workflow_dispatch declares no inputs (unknown is not empty)")
        for name in inputs:
            with self.subTest(input=name):
                self.assertRegex(source, rf"\b(?:github\.event\.)?inputs\.{re.escape(name)}\b", "unread workflow_dispatch input")
        self.assertNotIn("notes", inputs)

    # -- G --------------------------------------------------------------
    def test_partition_list_follows_certificate_import(self) -> None:
        step = self.only_step(lambda s: "security import" in s.run, "certificate import")
        commands = step.shell_commands()
        imported = next(i for i, line in enumerate(commands) if line.startswith("security import "))
        self.assertEqual(
            commands[imported + 1],
            'security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN_PATH"',
        )
        search = [line for line in commands if re.match(r"security list-keychains? ", line)]
        self.assertEqual(len(search), 1)
        self.assertIn("-d user -s", search[0])
        self.assertIn('"$KEYCHAIN_PATH"', search[0])
        self.assertRegex(search[0], r"login\.keychain(?:-db)?\b", "the login keychain must stay in the user search list")
        self.assert_fail_closed(step)

    # -- I --------------------------------------------------------------
    def test_dsym_upload_runs_after_archive_pinned_and_fail_closed(self) -> None:
        step = self.only_step(lambda s: "debug-files upload" in s.run, "Sentry dSYM upload")
        self.assertLess(self.archive_step().index, step.index)
        self.assertLess(step.index, self.upload_step().index)
        self.assert_fail_closed(step)
        self.assertNotIn("continue-on-error", self.workflow.source)
        masked = [line for line in self.workflow.source.splitlines() if "|| true" in line]
        self.assertEqual(masked, ['          security delete-keychain "$RUNNER_TEMP/app-signing.keychain-db" || true'])
        for name in ("SENTRY_AUTH_TOKEN", "SENTRY_ORG", "SENTRY_PROJECT"):
            self.assertEqual(step.env.get(name), f"${{{{ secrets.{name} }}}}")
        pins = SENTRY_CLI_PIN.findall(step.run)
        self.assertEqual(len(pins), 1, "sentry-cli is installed at one exact npm version")
        self.assertEqual(len(re.findall(r"@sentry/cli\b", step.run)), 1, "no unpinned @sentry/cli reference")
        for forbidden in ("curl", "wget", "| bash", "| sh", "npx", "sentry.io/get-cli"):
            self.assertNotIn(forbidden, step.run)

        # Behaviour: run the step with npm and sentry-cli replaced by recording stubs.
        stubs = self.tmp / "stubs"
        stubs.mkdir()
        calls = self.tmp / "calls.log"
        sentry_exit = self.tmp / "sentry-exit"
        (stubs / "npm").write_text(
            "#!/bin/bash\n"
            f'echo "npm $*" >> "{calls}"\n'
            'prefix=""; while [ $# -gt 0 ]; do [ "$1" = "--prefix" ] && prefix="$2"; shift; done\n'
            '[ -n "$prefix" ] || exit 9\n'
            'mkdir -p "$prefix/node_modules/.bin"\n'
            "cat > \"$prefix/node_modules/.bin/sentry-cli\" <<'STUB'\n"
            "#!/bin/bash\n"
            f'echo "sentry-cli $*" >> "{calls}"\n'
            f'[ "$1" = "debug-files" ] && exit "$(cat "{sentry_exit}")"\n'
            "exit 0\n"
            "STUB\n"
            'chmod +x "$prefix/node_modules/.bin/sentry-cli"\n'
        )
        (stubs / "npm").chmod(0o755)

        def attempt(dsyms: int, sentry_code: int = 0, drop: str = "") -> tuple:
            runner = Path(tempfile.mkdtemp(dir=self.tmp))
            archive_dsyms = runner / "ChapterFlow.xcarchive" / "dSYMs"
            archive_dsyms.mkdir(parents=True)
            for index in range(dsyms):
                (archive_dsyms / f"Module{index}.dSYM").mkdir()
            calls.write_text("")
            sentry_exit.write_text(str(sentry_code))
            env = {
                "RUNNER_TEMP": str(runner),
                "SENTRY_AUTH_TOKEN": "synthetic-token-q7z",
                "SENTRY_ORG": "synthetic-org",
                "SENTRY_PROJECT": "synthetic-project",
            }
            env.pop(drop, None)
            result = self.run_step(step, env, path_prefix=stubs)
            return result, calls.read_text(), archive_dsyms

        result, log, dsyms = attempt(2)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"@sentry/cli@{pins[0]}", log)
        uploads = [line for line in log.splitlines() if line.startswith("sentry-cli debug-files upload")]
        self.assertEqual(len(uploads), 1, log)
        self.assertTrue(uploads[0].endswith(str(dsyms)), uploads[0])
        self.assertNotIn("synthetic-token-q7z", result.stdout + result.stderr + log)

        result, log, _ = attempt(0)
        self.assertNotEqual(result.returncode, 0, "zero dSYMs must fail the job")
        self.assertNotIn("debug-files upload", log)

        result, log, _ = attempt(1, sentry_code=1)
        self.assertNotEqual(result.returncode, 0, "a failed upload must fail the job")

        for name in ("SENTRY_AUTH_TOKEN", "SENTRY_ORG", "SENTRY_PROJECT"):
            with self.subTest(missing=name):
                result, log, _ = attempt(1, drop=name)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("debug-files upload", log)

    # -- J --------------------------------------------------------------
    def test_every_secret_the_workflow_reads_is_documented(self) -> None:
        read = secrets_read_by(RELEASE_WORKFLOW)
        self.assertTrue(read, "release.yml reads no `secrets.<NAME>` (unknown is not empty)")
        doc = SIGNING_DOC.read_text(encoding="utf-8")
        rows = secret_table_rows(release_secrets_section(doc))
        names = [name for name, _ in rows]
        self.assertTrue(names, "the release-workflow section has no secrets table")
        self.assertEqual(len(names), len(set(names)), f"duplicate secret rows {sorted(names)}")
        self.assertEqual(sorted(read - set(names)), [], "secrets release.yml reads that the release table omits")
        self.assertEqual(sorted(set(names) - read), [], "release-table rows for secrets release.yml never reads")
        for name, cells in rows:
            self.assertTrue(cells and all(cell for cell in cells), f"{name}: every column of its row is filled in")

        # CF_API_BASE_URL: the exact production value with its reason, and no other value anywhere in the doc.
        api_row = " | ".join(dict(rows)["CF_API_BASE_URL"])
        self.assertIn(f"`{PRODUCTION_API_BASE_URL}`", api_row)
        self.assertIn("/app/api", api_row.replace(PRODUCTION_API_BASE_URL, ""), "the row states why the path is /app/api")
        for number, line in enumerate(doc.splitlines(), 1):
            if "CF_API_BASE_URL" in line:
                urls = {url.rstrip(".,;:)") for url in re.findall(r"https?://[^\s`'\"|<>]+", line)}
                self.assertLessEqual(urls, {PRODUCTION_API_BASE_URL}, f"SIGNING-AND-RELEASE.md:{number} gives CF_API_BASE_URL another value")

        # No secrets table in the doc names a secret that no workflow reads.
        every_workflow = set().union(*(secrets_read_by(path) for path in sorted(WORKFLOWS.glob("*.yml"))))
        claimed = {name for name, _ in secret_table_rows(markdown_section(doc, r"Required GitHub secrets"))}
        self.assertEqual(sorted(claimed - every_workflow), [], "documented secrets that no workflow reads")

        # The dispatch inputs the doc names are exactly the ones release.yml declares.
        declared = set(self.workflow.dispatch_inputs())
        self.assertTrue(declared, "release.yml declares no workflow_dispatch input (unknown is not empty)")
        named = set(re.findall(r"`([A-Za-z_][A-Za-z0-9_-]*)` input", doc))
        self.assertEqual(sorted(declared - named), [], "dispatch inputs the doc does not name")
        self.assertEqual(sorted(named - declared), [], "inputs the doc names that release.yml does not declare")


SIGNING_DOC = ROOT / "docs/ios/SIGNING-AND-RELEASE.md"
WORKFLOWS = ROOT / ".github/workflows"
PRODUCTION_API_BASE_URL = "https://app.chapterflow.ca/app/api"
SECRET_REFERENCE = re.compile(r"\bsecrets\.([A-Za-z_][A-Za-z0-9_]*)")
SECRET_CELL = re.compile(r"^`([A-Z][A-Z0-9_]*)`$")


def secrets_read_by(path: Path) -> set:
    return set(SECRET_REFERENCE.findall(path.read_text(encoding="utf-8")))


def markdown_section(doc: str, title_pattern: str) -> str:
    """The body under the one heading whose title matches, up to the next heading of the same or a higher level."""
    lines = doc.splitlines()
    starts = []
    for index, line in enumerate(lines):
        match = re.match(rf"^(#{{1,6}}) {title_pattern}", line)
        if match:
            starts.append((index, len(match.group(1))))
    if len(starts) != 1:
        raise AssertionError(f"expected exactly one heading matching {title_pattern!r}, found {len(starts)}")
    start, level = starts[0]
    end = next((index for index in range(start + 1, len(lines)) if re.match(rf"^#{{1,{level}}} ", lines[index])), len(lines))
    return "\n".join(lines[start + 1:end])


def release_secrets_section(doc: str) -> str:
    """Target J's scope: the release-workflow section under "Required GitHub secrets"."""
    return markdown_section(markdown_section(doc, r"Required GitHub secrets"), r"Release workflow\b")


def secret_table_rows(text: str) -> List[tuple]:
    """(name, other cells) for every table row whose first cell is exactly one backticked secret name."""
    rows = []
    for line in text.splitlines():
        if not line.lstrip().startswith("|"):
            continue
        cells = [cell.strip() for cell in line.strip().strip("|").split("|")]
        match = SECRET_CELL.match(cells[0]) if cells else None
        if match:
            rows.append((match.group(1), cells[1:]))
    return rows


class ReleaseHygienePlistTests(unittest.TestCase):
    """CL-146 / OD-23 (red-team target H, plist half)."""

    def test_app_declares_exempt_encryption(self) -> None:
        with INFO_PLIST.open("rb") as handle:
            payload = plistlib.load(handle)
        self.assertIn("ITSAppUsesNonExemptEncryption", payload)
        self.assertIs(payload["ITSAppUsesNonExemptEncryption"], False)
        source = INFO_PLIST.read_text(encoding="utf-8")
        key_at = source.index("<key>ITSAppUsesNonExemptEncryption</key>")
        comment_at = source.rfind("<!--", 0, key_at)
        self.assertGreaterEqual(comment_at, 0)
        self.assertIn("OD-23", source[comment_at:key_at], "the declaration cites its owner decision")
        # One source of truth: a literal key, no build-setting twin (this package never edits the project).
        self.assertNotIn("INFOPLIST_KEY_ITSAppUsesNonExemptEncryption", PBXPROJ.read_text())


STOREKIT = ROOT / "Config/StoreKit/ChapterFlow.storekit"
STOREKIT_GUARD = ROOT / "scripts/storekit-config-guard.sh"
MONTHLY_ID = "com.chapterflow.pro.monthly"
ANNUAL_ID = "com.chapterflow.pro.annual"
# App Store Connect record (OD-04, OD-36): group 22211821; monthly Apple ID 6789951571
# at US $7.99/month, annual Apple ID 6787866553 at US $44.99/year.
ASC_GROUP_ID = "22211821"
ASC_CATALOGUE = {MONTHLY_ID: ("7.99", "P1M"), ANNUAL_ID: ("44.99", "P1Y")}
# A localization states neither a saving nor a price: the app shows prices only
# through Product.displayPrice, and a written figure drifts from App Store Connect.
PRICE_OR_SAVING = re.compile(
    r"%|percent|[$€£¥]|\b\d+[.,]\d{2}\b|\b(?:save|saves|saving|savings|discount\w*|cheaper)\b",
    re.IGNORECASE,
)


def localization_texts(config: dict) -> List[tuple]:
    texts = []
    for group in config.get("subscriptionGroups") or []:
        owners = [(f"group {group.get('id')}", group)]
        owners += [(str(sub.get("productID")), sub) for sub in group.get("subscriptions") or []]
        for owner, item in owners:
            for entry in item.get("localizations") or []:
                for field, value in entry.items():
                    if field != "locale" and isinstance(value, str):
                        texts.append((owner, field, value))
    return texts


class StoreKitConfigTests(unittest.TestCase):
    """NL-rebaseline-06 / OD-36 (red-team target L): the local StoreKit catalogue
    is App Store Connect's, and scripts/storekit-config-guard.sh pins it."""

    def test_storekit_config_matches_app_store_connect(self) -> None:
        config = json.loads(STOREKIT.read_text(encoding="utf-8"))
        for kind in ("products", "nonConsumableProducts", "nonRenewingSubscriptionProducts"):
            self.assertEqual(config.get(kind), [], f"{kind}: no product outside the group (OD-05: no upfront product)")
        groups = config.get("subscriptionGroups")
        self.assertIsInstance(groups, list)
        self.assertEqual(len(groups), 1, "exactly one subscription group")
        group = groups[0]
        self.assertEqual(group.get("id"), ASC_GROUP_ID)
        self.assertEqual(group.get("name"), "ChapterFlow Pro")
        listed = group.get("subscriptions") or []
        subscriptions = {sub.get("productID"): sub for sub in listed}
        self.assertEqual(len(subscriptions), len(listed), "duplicate product ids")
        self.assertEqual(sorted(subscriptions), sorted(ASC_CATALOGUE))
        for product_id, (price, period) in ASC_CATALOGUE.items():
            with self.subTest(product=product_id):
                self.assertEqual(subscriptions[product_id].get("displayPrice"), price)
                self.assertEqual(subscriptions[product_id].get("recurringSubscriptionPeriod"), period)
                self.assertEqual(subscriptions[product_id].get("type"), "RecurringSubscription")
        texts = localization_texts(config)
        self.assertTrue(texts, "the catalogue has localization text to check (unknown is not empty)")
        for owner, field, value in texts:
            self.assertIsNone(PRICE_OR_SAVING.search(value), f"{owner} {field} states a price or a saving")

    def test_guard_refuses_every_catalogue_drift(self) -> None:
        tmp = Path(tempfile.mkdtemp(prefix="cf-storekit-guard-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        (tmp / "scripts").mkdir()
        shutil.copy2(STOREKIT_GUARD, tmp / "scripts/storekit-config-guard.sh")
        shutil.copy2(EXAMPLE, tmp / "Secrets.example.xcconfig")
        (tmp / "Config/StoreKit").mkdir(parents=True)
        schemes = tmp / "ChapterFlow.xcodeproj/xcshareddata/xcschemes"
        schemes.mkdir(parents=True)
        (schemes / "ChapterFlow.xcscheme").write_text("<Scheme/>\n")
        committed = json.loads(STOREKIT.read_text(encoding="utf-8"))

        def guard(config: dict) -> subprocess.CompletedProcess:
            (tmp / "Config/StoreKit/ChapterFlow.storekit").write_text(json.dumps(config, indent=2))
            return subprocess.run(
                ["bash", str(tmp / "scripts/storekit-config-guard.sh")],
                cwd=str(tmp), capture_output=True, text=True, timeout=60, check=False,
            )

        def sub(config: dict, product_id: str) -> dict:
            return next(s for g in config["subscriptionGroups"] for s in g["subscriptions"] if s["productID"] == product_id)

        def first_group(config: dict) -> dict:
            return config["subscriptionGroups"][0]

        extra_group = {"id": "1", "localizations": [], "name": "Extra", "subscriptions": []}
        # A second group that carries the App Store Connect id passes every per-group
        # check, so only the "exactly one subscription group" clause can refuse it.
        asc_twin_group = {"id": ASC_GROUP_ID, "localizations": [], "name": "Twin", "subscriptions": []}
        group_text = [{"description": "From 44.99 a year", "displayName": "Pro", "locale": "en_US"}]
        two_groups = "has 2 subscription groups (expected exactly one)"
        price_text = "states a price or a saving"
        # label -> (mutation, the guard message that must name it)
        mutations = {
            "monthly 9.99": (lambda c: sub(c, MONTHLY_ID).update(displayPrice="9.99"), f"{MONTHLY_ID} displayPrice = '9.99'"),
            "annual 79.99": (lambda c: sub(c, ANNUAL_ID).update(displayPrice="79.99"), f"{ANNUAL_ID} displayPrice = '79.99'"),
            "monthly price missing": (lambda c: sub(c, MONTHLY_ID).pop("displayPrice"), f"{MONTHLY_ID} displayPrice = None"),
            "old group id": (
                lambda c: first_group(c).update(id="group.chapterflow.pro"),
                "subscription group id = 'group.chapterflow.pro'",
            ),
            "numeric group id": (lambda c: first_group(c).update(id=22211821), "subscription group id = 22211821"),
            "second group": (lambda c: c["subscriptionGroups"].append(extra_group), two_groups),
            "second group with the App Store Connect id": (
                lambda c: c["subscriptionGroups"].append(asc_twin_group),
                two_groups,
            ),
            "no subscription groups": (lambda c: c.update(subscriptionGroups=[]), "has 0 subscription groups"),
            "annual period P1M": (
                lambda c: sub(c, ANNUAL_ID).update(recurringSubscriptionPeriod="P1M"),
                f"{ANNUAL_ID} recurringSubscriptionPeriod = 'P1M'",
            ),
            "monthly period P1Y": (
                lambda c: sub(c, MONTHLY_ID).update(recurringSubscriptionPeriod="P1Y"),
                f"{MONTHLY_ID} recurringSubscriptionPeriod = 'P1Y'",
            ),
            "percentage saving": (
                lambda c: sub(c, ANNUAL_ID)["localizations"][0].update(description="Save 53% vs monthly."),
                price_text,
            ),
            "price in a display name": (
                lambda c: sub(c, MONTHLY_ID)["localizations"][0].update(displayName="Pro — $7.99"),
                price_text,
            ),
            "price in a group localization": (lambda c: first_group(c).update(localizations=group_text), price_text),
        }

        clean = guard(committed)
        self.assertEqual(clean.returncode, 0, clean.stdout + clean.stderr)
        for label, (apply, message) in mutations.items():
            with self.subTest(mutation=label):
                config = json.loads(json.dumps(committed))
                apply(config)
                result = guard(config)
                self.assertEqual(result.returncode, 1, f"the guard accepted {label}: {result.stdout}{result.stderr}")
                self.assertIn("✗", result.stderr)
                self.assertIn(message, result.stderr, f"{label} was refused for the wrong reason")


if __name__ == "__main__":
    unittest.main()
