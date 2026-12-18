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
# A literal xcodebuild whose arguments on the same logical command include the
# test or test-without-building action, or an xcrun simctl launch.
APP_LAUNCH = re.compile(
    r"\bxcodebuild\b[^\n;|&]*?(?<![\w$./-])(?:test|test-without-building)(?![\w-])"
    r"|\bsimctl\s+launch\b"
)
AD_HOC = "CODE_SIGN_IDENTITY=- CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES"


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


def commands(script):
    """Drop comment lines and join backslash continuations into logical lines."""
    kept = [line for line in script.splitlines() if not line.lstrip().startswith("#")]
    return re.sub(r"\\\n", " ", "\n".join(kept))


def app_launching_lanes(root):
    """Every file under scripts/, scripts/tests/ excepted, whose commands launch the app."""
    lanes = set()
    for path in (root / "scripts").rglob("*"):
        relative = path.relative_to(root)
        if not path.is_file() or relative.parts[1] == "tests":
            continue
        try:
            script = path.read_text()
        except UnicodeDecodeError:
            continue
        if APP_LAUNCH.search(commands(script)):
            lanes.add(relative.as_posix())
    return lanes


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

    def test_ax_matrix_doc_states_exactly_what_the_nightly_job_runs(self):
        # docs/ACCESSIBILITY-MATRIX.md "How to run it" says what CI runs. A
        # document may claim exactly what a lane enforces and no more, so every
        # fact in that paragraph is read back from the workflow here.
        doc = (ROOT / "docs/ACCESSIBILITY-MATRIX.md").read_text()
        how = doc.split("\n## How to run it\n", 1)
        self.assertEqual(len(how), 2, "docs/ACCESSIBILITY-MATRIX.md lost 'How to run it'")
        claim = re.search(
            r"<!-- BEGIN CI LANE: nightly-device-lanes\.yml accessibility-matrix -->\n"
            r"(?P<body>.+?)<!-- END CI LANE -->",
            how[1].split("\n## ", 1)[0],
            re.DOTALL,
        )
        self.assertIsNotNone(claim, "'How to run it' no longer states what CI runs")
        claim = re.sub(r"\s+", " ", claim.group("body"))

        source = NIGHTLY.read_text()
        triggers = re.search(r"(?ms)^on:\n(.+?)^\S", source).group(1)
        events = set(re.findall(r"(?m)^  ([a-z_]+):", triggers))
        self.assertEqual(
            set(re.findall(r"`(schedule|workflow_dispatch|workflow_run|workflow_call|push|pull_request\w*|merge_group)`", claim)),
            events,
        )
        self.assertIn("only", claim)
        self.assertTrue(events.isdisjoint({"pull_request", "pull_request_target", "merge_group", "push"}), events)
        for cron in re.findall(r'(?m)^\s*- cron: "([^"]+)"$', triggers):
            self.assertIn(f"cron `{cron}`", claim)

        matrix = job(source.split("\njobs:\n")[1], "accessibility-matrix")
        timeout = re.search(r"(?m)^    timeout-minutes: (\d+)$", matrix).group(1)
        self.assertIn(f"{timeout}-minute job timeout", claim)

        steps = {
            block.split("\n", 1)[0]: block
            for block in matrix.split("\n      - name: ")[1:]
        }
        invoked = [
            command
            for block in steps.values()
            for command in re.findall(r"scripts/[\w./-]+(?: --[\w-]+)*", block)
        ]
        stated = [
            command
            for command in re.findall(r"`(scripts/[\w./-]+(?: --[\w-]+)*)`", claim)
            if not command.startswith("scripts/tests/")
        ]
        self.assertEqual(
            [command.split()[0] for command in stated],
            [command.split()[0] for command in invoked],
            "the paragraph and the job name different scripts",
        )
        self.assertEqual(
            [command for command in stated if "accessibility-matrix" in command],
            [command for command in invoked if "accessibility-matrix" in command],
            "the paragraph and the job run the matrix with different flags",
        )
        self.assertNotIn("--repeat", matrix)
        self.assertIn("does **not** run `--repeat`", claim)

        standard = steps["Run standard accessibility matrix"]
        reduced = steps["Run reduced accessibility matrix"]
        self.assertNotRegex(standard, r"(?m)^        if:")
        uploads = steps["Upload accessibility certificates and result bundles"]
        for step in (reduced, uploads):
            condition = re.search(r"(?m)^        if: (.+)$", step)
            self.assertIsNotNone(condition, "the paragraph states a step condition the job lost")
            self.assertIn(f"`if: {condition.group(1)}`", claim)
        self.assertIn("\x24{{ always() }}", uploads)
        self.assertIn("certificates and `.xcresult` bundles", claim)
        self.assertIn("\x24{{ failure() || cancelled() }}", steps["Upload accessibility diagnostics"])
        self.assertIn("logs on failure or cancellation", claim)

        workflows = ROOT / ".github/workflows"
        self.assertEqual(
            sorted(
                path.name
                for path in workflows.glob("*.y*ml")
                if "accessibility-matrix.sh" in path.read_text()
            ),
            [NIGHTLY.name],
            "a second workflow runs the matrix; the paragraph says only the nightly one does",
        )
        required = (workflows / "pr-v2.yml").read_text()
        self.assertRegex(required, r"\Aname: CI — Required\n")
        self.assertNotIn("ipad-ui-lane.sh", required)
        self.assertIn("not** part of the pull-request required check", claim)
        self.assertIn("`CI — Required` (`.github/workflows/pr-v2.yml`)", claim)
        # AGENTS.md summarises the same job; it may not drift from the paragraph.
        agents = re.sub(r"\s+", " ", (ROOT / "AGENTS.md").read_text())
        self.assertIn(
            "`accessibility-matrix.sh` (default, then `--reduced`; no `--repeat`) on schedule "
            "and manual dispatch only; neither job is part of `CI — Required`",
            agents,
        )

    def test_every_app_launching_lane_signs_or_is_declared_hermetic(self):
        inventory = json.loads(INVENTORY.read_text())["appLaunchingLanes"]
        files = [row["file"] for row in inventory]
        self.assertEqual(len(files), len(set(files)), files)
        # Every detected lane needs a row, with no allowlist in between.
        self.assertEqual(set(files), app_launching_lanes(ROOT))
        for row in inventory:
            script = commands((ROOT / row["file"]).read_text())
            if row["signing"] == "ad-hoc":
                self.assertIn(AD_HOC, script, row["file"])
                self.assertNotIn("CODE_SIGNING_ALLOWED=NO", script, row["file"])
            else:
                self.assertEqual(row["signing"], "hermetic")
                self.assertTrue(row["reason"].strip())
                self.assertIn("ChapterFlowUITests/", script)
        smoke = (ROOT / "ChapterFlowUITests/Flows/SmokeLaneTests.swift").read_text()
        catalog = smoke.split("func testRealCatalogLoads()", 1)[1].split("private func", 1)[0]
        self.assertNotIn("cells.firstMatch", catalog)
        self.assertIn("label MATCHES", catalog)
        self.assertIn("catalogRow.waitForExistence", catalog)

    def test_the_lane_scan_has_no_allowlist(self):
        # An unsigned lane outside the four known scripts (the shape of the
        # wave-7 screenshot lane) is found; comments, build-only commands and
        # the test modules themselves are not.
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            files = {
                "scripts/appstore/capture-screenshots.sh": """\
                    #!/bin/bash
                    TEST_RUNNER_CF_APPSTORE_SCREENSHOTS=1 xcodebuild \\
                        -project ChapterFlow.xcodeproj -scheme ChapterFlow test \\
                        CODE_SIGN_IDENTITY='' CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO
                    """,
                "scripts/other/launch.sh": "xcrun simctl launch booted com.chapterflow.ios\n",
                "scripts/build-only.sh": """\
                    # xcodebuild test is not run here
                    xcodebuild build-for-testing -scheme ChapterFlow || test -f x
                    """,
                "scripts/tests/test_fixture.py": 'SOURCE = "xcodebuild test"\n',
            }
            for name, text in files.items():
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text(textwrap.dedent(text))
            self.assertEqual(
                app_launching_lanes(root),
                {"scripts/appstore/capture-screenshots.sh", "scripts/other/launch.sh"},
            )


if __name__ == "__main__":
    unittest.main()
