#!/usr/bin/env python3
"""Require an explicit disposition for each XCTSkip call and app-launch lane."""
import collections
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import textwrap
import unittest


ROOT = Path(__file__).resolve().parents[2]
INVENTORY = ROOT / "scripts/ci/env-gated-xcui.json"
NIGHTLY = ROOT / ".github/workflows/nightly-device-lanes.yml"
TOKENS = re.compile(
    r'//[^\n]*|/\*[\s\S]*?\*/|"""[\s\S]*?"""|"(?:\\.|[^"\\])*"|[A-Za-z_]\w*|[{}(]'
)
SKIPS = {"XCTSkip", "XCTSkipUnless", "XCTSkipIf"}
TYPES = {"class", "struct", "enum", "extension", "actor"}


def skip_sites(source):
    """Yield enclosing type and function for each actual skip call."""
    tokens = [
        token for token in TOKENS.findall(source) if not token.startswith(("/", '"'))
    ]
    scopes = []
    pending = None
    for token, following in zip(tokens, tokens[1:] + [""]):
        if token in TYPES | {"func"} and re.fullmatch(r"[A-Za-z_]\w*", following):
            pending = ("function" if token == "func" else "type", following)
        elif token == "{":
            scopes.append(pending)
            pending = None
        elif token == "}":
            if scopes:
                scopes.pop()
        elif token in SKIPS and following == "(":
            context = {kind: name for scope in scopes if scope for kind, name in [scope]}
            yield context.get("type", ""), context.get("function", "")


def job(workflow, name):
    match = re.search(rf"(?ms)^  {re.escape(name)}:\n(.+?)(?=^  [\w-]+:\n|\Z)", workflow)
    return match.group(1) if match else ""


def section(block, title):
    return block.split(f"      - name: {title}\n", 1)[1].split("\n      - name:", 1)[0]


class EnvGatedLanesTests(unittest.TestCase):
    def test_every_xctskip_gate_has_a_lane_or_a_manual_reason(self):
        rows = json.loads(INVENTORY.read_text())["gates"]
        found = collections.Counter()
        for path in sorted((ROOT / "ChapterFlowUITests").rglob("*.swift")):
            for owner, function in skip_sites(path.read_text()):
                found[(path.relative_to(ROOT).as_posix(), owner, function)] += 1

        declared = collections.Counter((r["file"], r["type"], r["function"]) for r in rows)
        self.assertTrue(found, "XCUI skip scanner found no sites")
        self.assertEqual(found, declared)
        self.assertEqual(len(rows), len({(*key, r["key"]) for r, key in zip(
            rows, [(r["file"], r["type"], r["function"]) for r in rows]
        )}))
        workflow_sources = [
            path.read_text() for path in sorted((ROOT / ".github/workflows").glob("*.yml"))
        ]
        for row in rows:
            with self.subTest(gate=row["key"]):
                source = (ROOT / row["file"]).read_text()
                self.assertIn(row["kind"], {"env", "idiom", "constant", "runtime"})
                self.assertTrue(row["key"].strip())
                if row.get("job"):
                    self.assertIn(row["kind"], {"env", "idiom"})
                    candidates = [
                        source for source in workflow_sources
                        if "  workflow_dispatch:" in source or "  schedule:" in source
                        if job(source.split("\njobs:\n", 1)[-1], row["job"])
                    ]
                    self.assertEqual(len(candidates), 1, row)
                    target = job(candidates[0].split("\njobs:\n", 1)[-1], row["job"])
                    if row["kind"] == "env":
                        self.assertIn(row["key"], source)
                        scripts = re.findall(r"(?m)^\s*run: (scripts/[\w/.-]+\.sh)", target)
                        self.assertTrue(
                            any(row["key"] in (ROOT / script).read_text() for script in scripts), row
                        )
                    else:
                        self.assertIn(f".{row['key']}", source)
                        self.assertIn("run: scripts/ipad-ui-lane.sh", target)
                else:
                    self.assertTrue(row["manualReason"].strip())
                    self.assertTrue(row["owner"].strip())
                    if row["kind"] == "constant":
                        self.assertRegex(source, rf"\bstatic let {re.escape(row['key'])} = (?:true|false)\b")

    def test_ipad_job_selects_an_ipad_by_name_and_fails_without_one(self):
        source = NIGHTLY.read_text()
        self.assertIn("  schedule:", source)
        self.assertIn("  workflow_dispatch:", source)
        ipad = job(source.split("\njobs:\n")[1], "ipad")
        self.assertRegex(ipad, r"(?m)^        run: scripts/ipad-ui-lane.sh$")
        self.assertIn("failure() || cancelled()", ipad)
        select = textwrap.dedent(section(ipad, "Select available iPad").split("        run: |\n")[1])
        phone = {"name": "iPhone 17 Pro", "isAvailable": True}
        tablet = {"name": "iPad Pro 13-inch (M5)", "isAvailable": True}
        with tempfile.TemporaryDirectory() as directory:
            scratch = Path(directory)
            xcrun = scratch / "xcrun"
            xcrun.write_text('#!/bin/bash\ncat "$SIMCTL_FIXTURE"\n')
            xcrun.chmod(0o755)
            fixture, envfile = scratch / "devices.json", scratch / "env"
            env = {
                **os.environ,
                "PATH": f"{scratch}{os.pathsep}{os.environ['PATH']}",
                "GITHUB_ENV": str(envfile),
                "SIMCTL_FIXTURE": str(fixture),
            }
            for devices in ([phone], [phone, tablet]):
                fixture.write_text(json.dumps({"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-26-5": devices}}))
                result = subprocess.run(["bash", "-c", select], env=env, capture_output=True, text=True, timeout=15)
                if tablet in devices:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn(tablet["name"], result.stdout)
                    self.assertEqual(envfile.read_text().strip(), f"CF_IPAD_DEVICE={tablet['name']}")
                else:
                    self.assertNotEqual(result.returncode, 0, result.stdout)
                    self.assertFalse(envfile.exists())

    def test_ax_matrix_job_runs_both_passes_under_runner_temp(self):
        source = NIGHTLY.read_text()
        matrix = job(source.split("\njobs:\n")[1], "accessibility-matrix")
        for name, mode, flag in (
            ("Run standard accessibility matrix", "standard", ""),
            ("Run reduced accessibility matrix", "reduced", " --reduced"),
        ):
            step = section(matrix, name)
            self.assertIn("CF_AX_OUTPUT_DIR: \x24{{ runner.temp }}/ax-" + mode, step)
            self.assertIn("run: scripts/accessibility-matrix.sh" + flag, step)
        uploads = section(matrix, "Upload accessibility certificates and result bundles")
        self.assertIn("*.xcresult", uploads)
        self.assertIn("certificate*.txt", uploads)
        self.assertIn("failure() || cancelled()", matrix)
        self.assertIn("permissions:\n  contents: read", source)
        for reference in re.findall(r"(?m)^\s*uses: ([^\s]+)", source):
            self.assertTrue(reference.startswith("./") or re.search(r"@[0-9a-f]{40}$", reference), reference)

    def test_every_app_launching_lane_signs_or_is_declared_hermetic(self):
        inventory = json.loads(INVENTORY.read_text())["appLaunchingLanes"]
        expected = set()
        for path in (ROOT / "scripts").rglob("*.sh"):
            script = path.read_text()
            if re.search(r"(?m)^\s*(?:.*xcodebuild (?:test|test-without-building)\b|xcrun simctl launch\b)", script):
                name = path.relative_to(ROOT).as_posix()
                # H3 covers the standalone device and smoke lanes.
                if name in {"scripts/ci/live_smoke.sh", "scripts/ipad-ui-lane.sh",
                            "scripts/l10n-pseudo-run.sh", "scripts/accessibility-matrix.sh"}:
                    expected.add(name)
        self.assertEqual({row["file"] for row in inventory}, expected)
        for row in inventory:
            script = (ROOT / row["file"]).read_text()
            if row["signing"] == "ad-hoc":
                self.assertIn("CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES", script)
            else:
                self.assertEqual(row["signing"], "hermetic")
                self.assertTrue(row["reason"].strip())
                self.assertIn("ChapterFlowUITests/", script)
        smoke = (ROOT / "ChapterFlowUITests/Flows/SmokeLaneTests.swift").read_text()
        catalog = smoke.split("func testRealCatalogLoads()", 1)[1].split("private func", 1)[0]
        self.assertNotIn("cells.firstMatch", catalog)
        self.assertIn("label MATCHES", catalog)
        self.assertIn("catalogRow.waitForExistence", catalog)


if __name__ == "__main__":
    unittest.main()
