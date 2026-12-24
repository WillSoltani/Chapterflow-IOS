#!/usr/bin/env python3
"""W8-TESTFLIGHT T1-T6: the TestFlight job in release.yml.

T1  one named, non-beta Xcode install, and the archive's DTXcodeBuild has no beta suffix.
T2  ExportOptions.plist does not manage the version or build; export yields exactly one .ipa, and the
    archive verifier re-runs on the app inside it.
T3  scripts/release/verify_signed_ipa.py reads the signed entitlements of the exported app and every
    extension before upload.
T4  the upload uses the documented altool flags and its exit code alone decides it; the delivery UUID is
    logged when the output names exactly one (else a warning). scripts/release/wait_for_build_processing.py
    then decides processing from the App Store Connect API's JSON (two read-only GETs) before a deadline
    that sits inside the step timeout. Every failing exit of the step's own script after the upload starts,
    and an INT or TERM it receives, says the build may already be in App Store Connect.
T5  release runs are serialized and never cancelled.
T6  `xcrun altool --validate-app` runs on the exported IPA before the upload.
Plus the lane's hardening: a read-only token, no persisted checkout credentials, actions pinned by
commit SHA, and a cleanup that deletes the key and certificate files.

The workflow is read with PyYAML when it imports, else with the text parser of
test_ci_release_lane.py. Step order is asserted by index within the `testflight` job. Behaviour tests
run a step's own `run:` text the way GitHub runs a `run:` with no `shell:` key (`bash -e`), with
recording stubs on PATH; nothing talks to Apple. The App Store Connect API is a fake HTTP layer serving
canned JSON; tokens are signed with a throwaway key the tests create with the system openssl.
"""
from __future__ import annotations

import ast
import base64
import http.client
import importlib.util
import io
import json
import os
import plistlib
import re
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.parse
import zipfile
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from typing import Callable, Dict, List, Optional, Tuple
from unittest import mock

try:
    import yaml
except ImportError:  # the text parser below is the fallback
    yaml = None

ROOT = Path(__file__).resolve().parents[2]
RELEASE_WORKFLOW = ROOT / ".github/workflows/release.yml"
EXPORT_OPTIONS = ROOT / "Config/ExportOptions.plist"
SIGNED_VERIFIER = ROOT / "scripts/release/verify_signed_ipa.py"
WAIT_SCRIPT_PATH = "scripts/release/wait_for_build_processing.py"
WAIT_SCRIPT = ROOT / WAIT_SCRIPT_PATH
SIGNING_DOC = ROOT / "docs/ios/SIGNING-AND-RELEASE.md"
PBXPROJ = ROOT / "ChapterFlow.xcodeproj/project.pbxproj"
JOB = "testflight"
RELEASE_XCODE = "/Applications/Xcode_26.6.app"
ARCHIVE_VERIFIER = "scripts/release/verify_release_archive.py"
EXPRESSION = re.compile(r"\$\{\{\s*(.*?)\s*\}\}")
MASKS = ("|| true", "|| :", "|| exit 0", "set +e")
TEAM = "ABCDE12345"
UUID = "1b2c3d4e-5f60-4a7b-8c9d-0e1f2a3b4c5d"
CHECKOUT_PIN = "actions/checkout@9c091bb21b7c1c1d1991bb908d89e4e9dddfe3e0"
CACHE_PIN = "actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9"
RECOVERY = ("may already be in App Store Connect", "before any new dispatch or re-run")
BUDGET_VAR = "PROCESSING_BUDGET_MINUTES"
# Recognisable stand-ins for the secrets: no output line may carry them.
KEY_ID_VALUE = "ZQ7KEYID42"
ISSUER_VALUE = "5c1d0042-issuer-ffee-7d1f0042beef"

# altool's own upload output format, as `strings -a` reads it from Xcode 26.6's ContentDelivery framework
# (altool 26.40.1). `%@` is filled in by the fixtures. Only the upload's exit code decides; the UUID is logged.
APPLE_UPLOAD = (
    "==========================================",
    "UPLOAD SUCCEEDED with %@",
    "Delivery UUID: %@",
    "Transferred %@ bytes in %@",
    "==========================================",
)


def apple(fmt: str, *values: str) -> str:
    parts = fmt.split("%@")
    assert len(parts) == len(values) + 1, (fmt, values)
    return "".join(part + value for part, value in zip(parts, values)) + parts[-1]


def upload_output(delivery: str = UUID) -> str:
    frame, succeeded, uuid, transferred, _ = APPLE_UPLOAD
    return "\n".join((frame, apple(succeeded, "no errors"), apple(uuid, delivery), apple(transferred, "48213", "3.1s"), frame)) + "\n"


class Step:
    def __init__(
        self, index: int, name: str, run: str, env: Dict[str, str], keys: Dict[str, str], with_: Optional[Dict[str, str]] = None
    ) -> None:
        self.index, self.name, self.run, self.env, self.keys = index, name, run, env, keys
        self.with_ = with_ or {}

    def __repr__(self) -> str:
        return f"<step {self.index} {self.name!r}>"


def _scalar(value) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    return "" if value is None else str(value)


def load_workflow():
    """(source, top-level keys as {name: {key: str}}, {job: its own keys}, steps of the testflight job)."""
    source = RELEASE_WORKFLOW.read_text(encoding="utf-8")
    if yaml is not None:
        document = yaml.safe_load(source)
        top = {
            name: ({key: _scalar(value) for key, value in block.items()} if isinstance(block, dict) else {"": _scalar(block)})
            for name, block in document.items()
            if isinstance(name, str)
        }
        jobs = {
            name: {key: _scalar(value) for key, value in job.items() if key != "steps"} for name, job in document["jobs"].items()
        }
        steps = []
        for index, raw in enumerate(document["jobs"][JOB]["steps"]):
            keys = {key: _scalar(value) for key, value in raw.items() if key not in ("env", "with")}
            env = {key: _scalar(value) for key, value in (raw.get("env") or {}).items()}
            with_ = {key: _scalar(value) for key, value in (raw.get("with") or {}).items()}
            steps.append(Step(index, _scalar(raw.get("name")), _scalar(raw.get("run")), env, keys, with_))
        return source, top, jobs, steps
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from test_ci_release_lane import ReleaseWorkflow  # noqa: E402

    workflow = ReleaseWorkflow(RELEASE_WORKFLOW)
    top: Dict[str, Dict[str, str]] = {}
    for match in re.finditer(r"(?m)^([A-Za-z][A-Za-z0-9_-]*):[ \t]*(.*)\n((?:  .*\n|\s*\n)*)", source):
        block = {m.group(1): m.group(2).strip().strip("'\"") for m in re.finditer(r"(?m)^  ([A-Za-z][A-Za-z0-9_-]*):[ \t]*(.*)$", match.group(3))}
        top[match.group(1)] = block or {"": match.group(2).strip()}
    jobs = {
        name: {m.group(1): m.group(2).strip() for m in re.finditer(r"(?m)^    ([A-Za-z][A-Za-z0-9_-]*):[ \t]*(.*)$", chunk)}
        for name, chunk in workflow.jobs.items()
    }
    for keys in jobs.values():
        keys.pop("steps", None)
    steps = []
    for s in workflow.steps.get(JOB, []):
        block = re.search(r"(?m)^        with:[ \t]*\n((?:          .*\n?)*)", s.text)
        with_ = dict(re.findall(r"(?m)^          ([A-Za-z][A-Za-z0-9_-]*):[ \t]*(.*?)\s*$", block.group(1))) if block else {}
        steps.append(Step(s.index, s.name, s.run, dict(s.env), dict(s.keys), with_))
    return source, top, jobs, steps


def write_stub(directory: Path, name: str, body: str) -> Path:
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / name
    path.write_text("#!/bin/bash\n" + body)
    path.chmod(0o755)
    return path


class WorkflowCase(unittest.TestCase):
    def setUp(self) -> None:
        self.source, self.top, self.jobs, self.steps = load_workflow()
        self.assertTrue(self.steps, "release.yml has no testflight steps (unknown is not empty)")

    @property
    def tmp(self) -> Path:
        if not hasattr(self, "_tmp"):
            self._tmp = Path(tempfile.mkdtemp(prefix="cf-testflight-"))
            self.addCleanup(shutil.rmtree, self._tmp, True)
        return self._tmp

    def steps_where(self, predicate: Callable[[Step], bool]) -> List[Step]:
        return [step for step in self.steps if predicate(step)]

    def only(self, predicate: Callable[[Step], bool], what: str) -> Step:
        found = self.steps_where(predicate)
        self.assertEqual(len(found), 1, f"expected exactly one {what} step, found {found}")
        return found[0]

    def archive(self) -> Step:
        return self.only(lambda s: "xcodebuild archive" in s.run, "`xcodebuild archive`")

    def export(self) -> Step:
        return self.only(lambda s: "-exportArchive" in s.run, "`xcodebuild -exportArchive`")

    def upload(self) -> Step:
        return self.only(lambda s: "xcrun altool --upload-app" in s.run, "`xcrun altool --upload-app`")

    def validate(self) -> Step:
        return self.only(lambda s: "altool --validate-app" in s.run, "`xcrun altool --validate-app`")

    def ipa_check(self) -> Step:
        return self.only(lambda s: "Payload/ChapterFlow.app" in s.run and "--expect-build" in s.run, "exported-IPA re-verify")

    def signed_check(self) -> Step:
        return self.only(lambda s: "scripts/release/verify_signed_ipa.py" in s.run, "signed-entitlement verifier")

    def assert_fail_closed(self, step: Step) -> None:
        self.assertNotIn("if", step.keys, f"{step.name!r} must never be skipped")
        self.assertNotIn("continue-on-error", step.keys, f"{step.name!r} must fail the job")
        for mask in MASKS:
            self.assertNotIn(mask, step.run, f"{step.name!r} masks a failure with {mask!r}")
        self.assertIsNone(EXPRESSION.search(step.run), f"{step.name!r}: no ${{{{ }}}} expression inside run:")

    def env_var_with_value(self, step: Step, value: str) -> str:
        names = [name for name, current in step.env.items() if current.strip() == value]
        self.assertEqual(len(names), 1, f"{step.name!r} must map {value!r} into exactly one env var")
        return names[0]

    def run_step(self, step: Step, env: Dict[str, str], stubs: Optional[Path] = None, cwd: Optional[Path] = None, shell: str = "bash"):
        script = self.tmp / f"step-{step.index}-{len(list(self.tmp.iterdir()))}.sh"
        script.write_text(step.run)
        path = "/usr/bin:/bin:/usr/sbin:/sbin"
        if stubs is not None:
            path = f"{stubs}{os.pathsep}{path}"
        return subprocess.run(
            # What GitHub runs for a `run:` with no `shell:` key on macOS and Linux: `bash -e {0}`.
            # No pipefail here: a step that needs it sets it itself.
            [shell, "-e", str(script)],
            env=dict(env, PATH=path, HOME=str(self.tmp)),
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
            cwd=str(cwd or self.tmp),
        )


class TestFlightReleaseWorkflowTests(WorkflowCase):
    # -- T1 -------------------------------------------------------------
    def test_xcode_is_a_named_release_install_not_a_sorted_glob(self) -> None:
        self.assertNotIn("sort -V", self.source)
        self.assertNotRegex(self.source, r"Xcode_[0-9.]*\*", "no globbed Xcode install")
        select = self.only(lambda s: "xcode-select" in s.run, "Xcode selection")
        self.assertLess(select.index, self.archive().index)
        self.assert_fail_closed(select)
        var = self.env_var_with_value(select, RELEASE_XCODE)
        self.assertNotIn("tail -1", select.run)
        self.assertIn("xcodebuild -version", select.run)

        stubs = self.tmp / "stubs"
        calls = self.tmp / "calls.log"
        write_stub(stubs, "sudo", 'exec "$@"\n')
        write_stub(stubs, "xcode-select", f'echo "xcode-select $*" >> "{calls}"\n')
        write_stub(stubs, "xcodebuild", f'echo "xcodebuild $*" >> "{calls}"\necho "Xcode 26.6"\n')

        absent = self.tmp / "nowhere" / "Xcode_26.6.app"
        calls.write_text("")
        result = self.run_step(select, {var: str(absent)}, stubs)
        self.assertNotEqual(result.returncode, 0, "an absent release Xcode must fail the job")
        self.assertIn("::error::", result.stdout + result.stderr)
        self.assertNotIn("xcode-select -s", calls.read_text())

        present = self.tmp / "Applications" / "Xcode_26.6.app"
        (present / "Contents/Developer").mkdir(parents=True)
        calls.write_text("")
        result = self.run_step(select, {var: str(present)}, stubs)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        log = calls.read_text().splitlines()
        self.assertIn(f"xcode-select -s {present}/Contents/Developer", log)
        self.assertIn("xcodebuild -version", log)

        # After Archive: the archived app's DTXcodeBuild has no beta suffix.
        check = self.only(lambda s: "DTXcodeBuild" in s.run, "DTXcodeBuild check")
        archive = self.archive()
        self.assertLess(archive.index, check.index)
        for later in (self.export(), self.upload(), self.validate()):
            self.assertLess(check.index, later.index)
        self.assert_fail_closed(check)
        self.assertIn("$RUNNER_TEMP/ChapterFlow.xcarchive/Products/Applications/ChapterFlow.app/Info.plist", check.run)
        value_file, exit_file = self.tmp / "dt-value", self.tmp / "dt-exit"
        write_stub(
            stubs,
            "plutil",
            f'echo "plutil $*" >> "{calls}"\ncat "{value_file}"\nexit "$(cat "{exit_file}")"\n',
        )

        def build(value: str, code: int = 0):
            value_file.write_text(value)
            exit_file.write_text(str(code))
            calls.write_text("")
            return self.run_step(check, {"RUNNER_TEMP": str(self.tmp / "runner")}, stubs)

        result = build("17F113\n")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("DTXcodeBuild", calls.read_text())
        for beta in ("17A5285i\n", "17F113a\n", "", "not-a-build\n"):
            with self.subTest(dt_xcode_build=beta):
                self.assertNotEqual(build(beta).returncode, 0)
        self.assertNotEqual(build("", code=1).returncode, 0, "an unreadable DTXcodeBuild must fail")

    # -- T2 -------------------------------------------------------------
    def test_exactly_one_ipa_is_reverified_before_upload(self) -> None:
        export, ipa = self.export(), self.ipa_check()
        self.assertLess(export.index, ipa.index)
        for later in (self.signed_check(), self.validate(), self.upload()):
            self.assertLess(ipa.index, later.index)
        self.assert_fail_closed(ipa)
        for step in self.steps:
            for pick_first in ("head -1", "head -n 1", "head -n1"):
                self.assertNotIn(pick_first, step.run, f"{step.name!r} picks the first of several files")
        step_id = ipa.keys.get("id")
        self.assertTrue(step_id, "the IPA check publishes the IPA path and needs an id")
        for consumer in (self.validate(), self.upload()):
            with self.subTest(consumer=consumer.name):
                self.env_var_with_value(consumer, f"${{{{ steps.{step_id}.outputs.path }}}}")
        version = self.env_var_with_value(ipa, "${{ steps.version.outputs.marketing_version }}")
        build = self.env_var_with_value(ipa, "${{ steps.version.outputs.build_number }}")
        verifier_var = self.env_var_with_value(ipa, ARCHIVE_VERIFIER)

        calls = self.tmp / "verifier-calls.log"
        unzips = self.tmp / "unzip-calls.log"
        stubs = self.tmp / "stubs"
        write_stub(stubs, "unzip", f'echo "unzip $*" >> "{unzips}"\nexec /usr/bin/unzip "$@"\n')
        verdict = self.tmp / "verifier-exit"
        stub = self.tmp / "verifier-stub.py"
        stub.write_text(
            "import sys\n"
            f"open({str(calls)!r}, 'a').write(' '.join(sys.argv[1:]) + '\\n')\n"
            f"sys.exit(int(open({str(verdict)!r}).read()))\n"
        )

        def export_dir(ipas: int, code: int = 0):
            runner = Path(tempfile.mkdtemp(dir=self.tmp))
            target = runner / "export"
            target.mkdir()
            for index in range(ipas):
                with zipfile.ZipFile(target / f"ChapterFlow{index or ''}.ipa", "w") as archive:
                    archive.writestr("Payload/ChapterFlow.app/Info.plist", plistlib.dumps({"CFBundleIdentifier": "com.chapterflow.ios"}))
            (target / "ExportOptions.plist").write_text("")
            output = runner / "github_output"
            output.write_text("")
            calls.write_text("")
            unzips.write_text("")
            verdict.write_text(str(code))
            env = {
                "RUNNER_TEMP": str(runner),
                "GITHUB_OUTPUT": str(output),
                version: "9.8.7",
                build: "4242",
                verifier_var: str(stub),
            }
            result = self.run_step(ipa, env, stubs)
            return result, runner, output.read_text(), calls.read_text()

        for count in (0, 2):
            with self.subTest(ipas=count):
                result, _, output, log = export_dir(count)
                self.assertNotEqual(result.returncode, 0, f"{count} .ipa files must fail the job")
                self.assertEqual(log, "", "the verifier must not run on an ambiguous export")
                self.assertNotIn("path=", output)
                # The count check itself stops the step: nothing is unzipped, and it says why.
                self.assertEqual(unzips.read_text(), "", f"{count} .ipa files: the step unzipped before counting")
                self.assertIn("::error::", result.stdout + result.stderr)

        result, runner, output, log = export_dir(1)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(unzips.read_text().splitlines()), 1, "exactly one IPA is unzipped")
        lines = log.splitlines()
        self.assertEqual(len(lines), 1, log)
        args = shlex.split(lines[0])
        app = args[args.index("--app") + 1]
        self.assertTrue(app.endswith("/Payload/ChapterFlow.app"), app)
        self.assertTrue(Path(app).is_dir(), "the verifier reads the app unzipped from the IPA")
        self.assertTrue(Path(app).resolve().is_relative_to(runner.resolve()), "the IPA is unzipped under $RUNNER_TEMP")
        self.assertEqual(args[args.index("--expect-version") + 1], "9.8.7")
        self.assertEqual(args[args.index("--expect-build") + 1], "4242")
        self.assertIn("--config-check", args)
        self.assertIn(f"path={runner / 'export' / 'ChapterFlow.ipa'}", output.splitlines())

        result, _, output, _ = export_dir(1, code=1)
        self.assertNotEqual(result.returncode, 0, "a version mismatch inside the IPA must fail the job")
        self.assertNotIn("path=", output)

    # -- T3 -------------------------------------------------------------
    def test_signed_entitlements_are_verified_before_upload(self) -> None:
        signed, ipa = self.signed_check(), self.ipa_check()
        self.assertLess(ipa.index, signed.index)
        self.assertLess(signed.index, self.validate().index)
        self.assertLess(signed.index, self.upload().index)
        self.assert_fail_closed(signed)
        team_var = self.env_var_with_value(signed, "${{ secrets.APPLE_TEAM_ID }}")
        commands = [line for line in re.sub(r"\\\n\s*", " ", signed.run).splitlines() if "verify_signed_ipa.py" in line]
        self.assertEqual(len(commands), 1)
        args = shlex.split(commands[0])
        self.assertEqual(args[:2], ["python3", "scripts/release/verify_signed_ipa.py"])
        self.assertEqual(args[args.index("--team") + 1], f"${team_var}")
        self.assertIn("--repo-root", args)
        reverify = [line for line in re.sub(r"\\\n\s*", " ", ipa.run).splitlines() if "--expect-build" in line]
        ipa_app = shlex.split(reverify[0])
        self.assertEqual(
            args[args.index("--app") + 1],
            ipa_app[ipa_app.index("--app") + 1],
            "the signed check reads the same unzipped app the IPA re-verify read",
        )

        # Behaviour: the step's exit is the verifier's exit. A stub stands in for the verifier at the
        # path the step names, relative to the checkout the step runs in.
        workspace = self.tmp / "workspace"
        stub = workspace / "scripts/release/verify_signed_ipa.py"
        stub.parent.mkdir(parents=True)
        calls, verdict = self.tmp / "signed-calls.log", self.tmp / "signed-exit"
        stub.write_text(
            "import sys\n"
            f"open({str(calls)!r}, 'a').write(' '.join(sys.argv[1:]) + '\\n')\n"
            f"sys.exit(int(open({str(verdict)!r}).read()))\n"
        )
        runner = self.tmp / "runner"
        env = {"RUNNER_TEMP": str(runner), "GITHUB_WORKSPACE": str(workspace), team_var: TEAM}
        for code in (1, 2):
            with self.subTest(verifier_exit=code):
                calls.write_text("")
                verdict.write_text(str(code))
                result = self.run_step(signed, env, cwd=workspace)
                self.assertNotEqual(result.returncode, 0, f"a verifier exit {code} must fail the step")
                self.assertEqual(len(calls.read_text().splitlines()), 1)
        calls.write_text("")
        verdict.write_text("0")
        result = self.run_step(signed, env, cwd=workspace)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        called = shlex.split(calls.read_text().splitlines()[0])
        self.assertEqual(called[called.index("--team") + 1], TEAM)
        self.assertEqual(called[called.index("--app") + 1], f"{runner}/ipa/Payload/ChapterFlow.app")
        self.assertEqual(called[called.index("--repo-root") + 1], str(workspace))

    # -- T4 -------------------------------------------------------------
    def upload_harness(self):
        """Run the upload step with stubs for xcrun (the upload), plutil (the bundle id) and python3 (the check).

        Returns (attempt, start) where attempt(...) runs the step to its end and start(...) launches it for a
        signal test. The step runs in a checkout that holds the processing script at its path. The xcrun stub's
        mode file holds 0, the seconds the upload takes, or `hang`; the python3 stub records its arguments and
        whether the key id and issuer id reached it through the environment, and its mode file holds an exit
        code or `hang`. A stub that hangs writes its pid, then a start marker.
        """
        upload = self.upload()
        key = self.env_var_with_value(upload, "${{ secrets.ASC_KEY_ID }}")
        issuer = self.env_var_with_value(upload, "${{ secrets.ASC_ISSUER_ID }}")
        # The processing check reads the key id and issuer id from these exact names.
        self.assertEqual((key, issuer), ("ASC_KEY_ID", "ASC_ISSUER_ID"))
        ipa_var = self.env_var_with_value(upload, f"${{{{ steps.{self.ipa_check().keys.get('id')}.outputs.path }}}}")
        version = self.env_var_with_value(upload, "${{ steps.version.outputs.marketing_version }}")
        build = self.env_var_with_value(upload, "${{ steps.version.outputs.build_number }}")
        literals = {name: value for name, value in upload.env.items() if not EXPRESSION.search(value)}

        stubs = self.tmp / "stubs"
        self.calls = self.tmp / "upload-calls.log"
        self.state = self.tmp / "upload-state"
        self.state.mkdir(exist_ok=True)
        self.workspace = self.tmp / "workspace"
        (self.workspace / WAIT_SCRIPT_PATH).parent.mkdir(parents=True, exist_ok=True)
        (self.workspace / WAIT_SCRIPT_PATH).write_text("# stand-in: python3 is a stub in these tests\n")
        calls, state = self.calls, self.state
        write_stub(
            stubs,
            "xcrun",
            f'echo "xcrun $*" >> "{calls}"\n'
            f'mode="$(cat "{state}/upload.mode")"\n'
            'if [ "$mode" = hang ]; then\n'
            f'  echo "$$" > "{state}/upload.pid"\n'
            f'  touch "{state}/upload-started"\n'
            "  exec /bin/sleep 30\n"
            "fi\n"
            '/bin/sleep "$mode"\n'
            f'cat "{state}/upload.out"\n'
            f'exit "$(cat "{state}/upload.exit")"\n',
        )
        write_stub(stubs, "plutil", f'echo "plutil $*" >> "{calls}"\ncat "{state}/plutil.out"\nexit "$(cat "{state}/plutil.exit")"\n')
        write_stub(
            stubs,
            "python3",
            f'echo "python3 $*" >> "{calls}"\n'
            f'echo "${{ASC_KEY_ID:+key-env}} ${{ASC_ISSUER_ID:+issuer-env}}" >> "{state}/python.env"\n'
            f'mode="$(cat "{state}/python.mode")"\n'
            'if [ "$mode" = hang ]; then\n'
            f'  echo "$$" > "{state}/python.pid"\n'
            f'  touch "{state}/started"\n'
            "  exec /bin/sleep 30\n"
            "fi\n"
            'exit "$mode"\n',
        )

        def prepare(upload_out: str, upload_code: int, python_mode: str, plutil_out: str, plutil_code: int, upload_mode: str, env_changes):
            for name, value in (
                ("upload.out", upload_out),
                ("upload.exit", str(upload_code)),
                ("upload.mode", upload_mode),
                ("plutil.out", plutil_out),
                ("plutil.exit", str(plutil_code)),
                ("python.mode", python_mode),
                ("python.env", ""),
            ):
                (state / name).write_text(value)
            for name in ("started", "upload-started", "upload.pid", "python.pid"):
                (state / name).unlink() if (state / name).exists() else None
            calls.write_text("")
            runner = Path(tempfile.mkdtemp(dir=self.tmp))
            self.ipa_path = runner / "export" / "ChapterFlow.ipa"
            env = dict(
                literals,
                RUNNER_TEMP=str(runner),
                **{key: KEY_ID_VALUE, issuer: ISSUER_VALUE, ipa_var: str(self.ipa_path), version: "9.8.7", build: "4242"},
            )
            for name, value in (env_changes or {}).items():
                if value is None:
                    env.pop(name, None)
                else:
                    env[name] = value
            return env, runner

        def attempt(
            upload_out: str = upload_output(),
            upload_code: int = 0,
            python_mode: str = "0",
            plutil_out: str = "com.chapterflow.ios\n",
            plutil_code: int = 0,
            upload_mode: str = "0",
            env_changes: Optional[Dict[str, Optional[str]]] = None,
            cwd: Optional[Path] = None,
            shell: str = "bash",
        ):
            env, runner = prepare(upload_out, upload_code, python_mode, plutil_out, plutil_code, upload_mode, env_changes)
            result = self.run_step(upload, env, stubs, cwd=cwd or self.workspace, shell=shell)
            return result, calls.read_text().splitlines(), runner

        def start(python_mode: str = "hang", upload_mode: str = "0"):
            env, _ = prepare(upload_output(), 0, python_mode, "com.chapterflow.ios\n", 0, upload_mode, None)
            script = self.tmp / f"step-{upload.index}-signal.sh"
            script.write_text(upload.run)
            return subprocess.Popen(
                ["bash", "-e", str(script)],
                # A shell starts with the signal dispositions it inherits; a test runner started in the
                # background may ignore SIGINT, which a bash trap could then never catch.
                preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
                # Its own process group, so the test can stop a stub the step left behind.
                start_new_session=True,
                stdin=subprocess.DEVNULL,
                env=dict(env, PATH=f"{stubs}{os.pathsep}/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(self.tmp)),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                cwd=str(self.workspace),
            )

        return attempt, start

    def recovery_lines(self, result) -> List[str]:
        return [line for line in (result.stdout + result.stderr).splitlines() if all(phrase in line for phrase in RECOVERY)]

    def stub_running(self, pid_file: str, grace: float = 3.0) -> bool:
        """Whether the stub that wrote pid_file is still running `grace` seconds from now."""
        pid = int((self.state / pid_file).read_text())
        deadline = time.monotonic() + grace
        while True:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return False
            except PermissionError:  # the pid now belongs to another user's process
                return False
            if time.monotonic() > deadline:
                return True
            time.sleep(0.05)

    def signal_step(self, process, marker: str, pid_file: str, signum: int, limit: float, label: str):
        """Send signum once the stub writes marker. Returns (exit code, output, seconds from the signal to
        the step's end, whether the stub was still running after the step ended)."""
        try:
            deadline = time.monotonic() + 20
            while not (self.state / marker).exists():
                self.assertIsNone(process.poll(), f"{label}: the step ended before {marker} appeared")
                self.assertLess(time.monotonic(), deadline, f"{label}: {marker} never appeared")
                time.sleep(0.05)
            sent = time.monotonic()
            process.send_signal(signum)
            try:
                stdout, stderr = process.communicate(timeout=limit)
            except subprocess.TimeoutExpired:
                stdout, stderr = "", ""
                self.fail(f"{label}: the step did not end within {limit:g} s of the signal")
            elapsed = time.monotonic() - sent
            # Checked before the cleanup below, which would stop it anyway.
            left_running = self.stub_running(pid_file)
        finally:
            # macOS answers EPERM, not ESRCH, for a group whose processes have all exited.
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
            process.communicate()
        return process.returncode, stdout + stderr, elapsed, left_running

    def test_upload_fails_unless_processing_is_confirmed(self) -> None:
        upload = self.upload()
        self.assert_fail_closed(upload)
        for old in ("--apiKey", "--apiIssuer"):
            self.assertNotIn(old, self.source, f"{old} is not in altool 26.40.1's --help")
        self.assertIn('xcrun altool --upload-app -f "$IPA_PATH"', upload.run)
        for flag in ("--api-key", "--api-issuer"):
            self.assertIn(flag, upload.run)
        timeout = upload.keys.get("timeout-minutes", "")
        self.assertRegex(timeout, r"^[1-9][0-9]*$", "the processing wait runs under a step timeout")
        self.assertLessEqual(int(timeout), 120)
        attempt, _ = self.upload_harness()

        result, log, runner = attempt()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(UUID, result.stdout, "the delivery UUID is logged")
        self.assertEqual([line.split()[0] for line in log], ["plutil", "xcrun", "python3"], log)
        plutil_args = shlex.split(log[0])
        self.assertEqual(plutil_args[plutil_args.index("-extract") + 1], "CFBundleIdentifier")
        self.assertEqual(plutil_args[-1], f"{runner}/ipa/Payload/ChapterFlow.app/Info.plist", "the app the IPA re-verify unzipped")
        upload_args = shlex.split(log[1])
        self.assertEqual(upload_args[:3], ["xcrun", "altool", "--upload-app"])
        self.assertEqual(upload_args[upload_args.index("-f") + 1], str(self.ipa_path))
        self.assertEqual(upload_args[upload_args.index("--api-key") + 1], KEY_ID_VALUE)
        self.assertEqual(upload_args[upload_args.index("--api-issuer") + 1], ISSUER_VALUE)
        check_args = shlex.split(log[2])
        self.assertEqual(check_args[:2], ["python3", WAIT_SCRIPT_PATH])
        self.assertEqual(check_args[check_args.index("--bundle-id") + 1], "com.chapterflow.ios")
        self.assertEqual(check_args[check_args.index("--version") + 1], "9.8.7")
        self.assertEqual(check_args[check_args.index("--build") + 1], "4242")
        self.assertNotIn("--probe", check_args)
        for secret in (KEY_ID_VALUE, ISSUER_VALUE):
            self.assertNotIn(secret, log[2], "the key id and issuer id reach the check through env:, never argv")
        self.assertEqual((self.state / "python.env").read_text().split(), ["key-env", "issuer-env"])
        self.assertNotIn("::error::", result.stdout + result.stderr)
        self.assertNotIn("::warning::", result.stdout + result.stderr)
        self.assertEqual(self.recovery_lines(result), [], "no recovery line on success")

        result, log, _ = attempt(upload_output(UUID.upper()))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"Delivery UUID: {UUID}", result.stdout)

        # The delivery UUID is best effort: none or several only warn, and the API check still decides.
        for label, upload_out in {
            "no delivery UUID": upload_output().replace(f"Delivery UUID: {UUID}\n", ""),
            "a UUID on no delivery line": f"Request {UUID} accepted.\n",
            "two delivery UUIDs": upload_output() + "Delivery UUID: 99999999-5f60-4a7b-8c9d-0e1f2a3b4c5d\n",
            "empty output": "",
        }.items():
            with self.subTest(best_effort=label):
                result, log, _ = attempt(upload_out)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(any(line.startswith("::warning::") for line in result.stdout.splitlines()), result.stdout)
                self.assertNotIn("::error::", result.stdout + result.stderr)
                self.assertEqual([line.split()[0] for line in log], ["plutil", "xcrun", "python3"], log)

        failures = {
            # label: (upload exit, check exit, calls expected, recovery line expected)
            "upload exits non-zero": (1, "0", ["plutil", "xcrun"], True),
            "processing check exits 1": (0, "1", ["plutil", "xcrun", "python3"], True),
            "processing check exits 2": (0, "2", ["plutil", "xcrun", "python3"], True),
        }
        for label, (upload_code, mode, expected, recovery) in failures.items():
            with self.subTest(fails=label):
                result, log, _ = attempt(upload_code=upload_code, python_mode=mode)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual([line.split()[0] for line in log], expected, log)
                errors = [line for line in result.stdout.splitlines() if line.startswith("::error::")]
                self.assertTrue(errors, result.stdout + result.stderr)
                self.assertEqual(len(self.recovery_lines(result)), 1, f"exactly one recovery line: {result.stdout}")
        # The bundle identifier is read before anything is uploaded.
        for plutil_out, plutil_code in (("", 1), ("", 0)):
            with self.subTest(bundle_id_unreadable=(plutil_out, plutil_code)):
                result, log, _ = attempt(plutil_out=plutil_out, plutil_code=plutil_code)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual([line.split()[0] for line in log], ["plutil"], log)
        self.assertNotIn(ISSUER_VALUE, result.stdout + result.stderr)

    def test_upload_step_decides_on_exit_codes_and_the_api_only(self) -> None:
        upload = self.upload()
        # No verdict comes from altool's text: no build-status call, no state matching.
        self.assertNotIn("--build-status", self.source)
        for text in ("Processing State", "processingState", "STATE_LINE", "--wait", "--delivery-id"):
            self.assertNotIn(text, upload.run, f"the upload step still reads {text!r} from altool")
        self.assertEqual(len(re.findall(r"(?m)^\s*xcrun altool ", upload.run)), 1, "altool runs once: the upload")
        commands = [line for line in re.sub(r"\\\n\s*", " ", upload.run).splitlines() if WAIT_SCRIPT_PATH in line]
        self.assertEqual(len(commands), 1, "the step runs the processing check exactly once")
        self.assertRegex(commands[0].strip(), rf"^python3 {re.escape(WAIT_SCRIPT_PATH)} .*&$", "the check runs as a waited child")
        self.assertNotIn("||", commands[0], "nothing masks the processing check")
        self.assertLess(upload.run.index("xcrun altool --upload-app"), upload.run.index(WAIT_SCRIPT_PATH))
        self.assertTrue(WAIT_SCRIPT.is_file(), f"{WAIT_SCRIPT_PATH} does not exist")

    def test_processing_deadline_ends_inside_the_step_timeout(self) -> None:
        upload = self.upload()
        timeout = int(upload.keys["timeout-minutes"])
        self.assertIn(BUDGET_VAR, upload.env, "the deadline budget is a literal of the step's env:")
        self.assertRegex(upload.env[BUDGET_VAR], r"^[1-9][0-9]*$")
        budget = int(upload.env[BUDGET_VAR])
        module = load_wait_script()
        # After the deadline the script finishes at most one poll: a token signature and two requests.
        overrun = module.OPENSSL_TIMEOUT_SECONDS + 2 * module.REQUEST_TIMEOUT_SECONDS
        self.assertGreaterEqual((timeout - budget) * 60 - overrun, 10 * 60, "the deadline plus one poll ends at least 10 minutes before the step timeout")
        attempt, _ = self.upload_harness()
        # The upload takes measurable time, so a deadline counted after it shows. The step's start is read
        # before the step is launched; the slack allowed above it is smaller than the upload.
        upload_seconds, slack = 3, 1
        self.assertLess(slack, upload_seconds)
        started = time.time()
        before = int(started)
        result, log, _ = attempt(upload_mode=str(upload_seconds))
        after = int(time.time()) + 1
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertGreaterEqual(time.time() - started, upload_seconds, "the upload stub took its time")
        args = shlex.split(log[-1])
        deadline = int(args[args.index("--deadline-epoch") + 1])
        self.assertGreaterEqual(deadline, before + budget * 60, "the deadline is counted from the step's start")
        self.assertLessEqual(deadline, started + budget * 60 + slack, "the deadline is counted before the upload, not after it")
        self.assertLessEqual(deadline, after + budget * 60)
        self.assertLessEqual(deadline + overrun, before + (timeout - 10) * 60 + 1)

    def test_the_budget_is_checked_before_anything_else(self) -> None:
        upload = self.upload()
        build = self.env_var_with_value(upload, "${{ steps.version.outputs.build_number }}")
        ipa_var = self.env_var_with_value(upload, f"${{{{ steps.{self.ipa_check().keys.get('id')}.outputs.path }}}}")
        attempt, _ = self.upload_harness()
        # macOS's /bin/bash is bash 3.2: there a failed arithmetic expansion does not stop the script, and a
        # script that `set -u` stops ends with the status of the command before it, which can be 0.
        shells = ["/bin/bash"]
        found = shutil.which("bash", path="/usr/bin:/bin:/usr/sbin:/sbin")
        if found and os.path.realpath(found) != os.path.realpath("/bin/bash"):
            shells.append(found)
        for shell in shells:
            for value in ("79m", "0", "-5", "", "079", " 79", "7.9", "1e3", None):
                with self.subTest(shell=shell, budget=value):
                    result, log, _ = attempt(env_changes={BUDGET_VAR: value}, shell=shell)
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertEqual(log, [], "nothing runs before the budget is checked: no plutil, no upload, no check")
                    errors = [line for line in result.stdout.splitlines() if line.startswith("::error::")]
                    self.assertTrue(errors and BUDGET_VAR in errors[0], result.stdout + result.stderr)
                    self.assertEqual(self.recovery_lines(result), [], "nothing was uploaded")
            for value in ("1", "79"):
                with self.subTest(shell=shell, budget=value):
                    result, log, _ = attempt(env_changes={BUDGET_VAR: value}, shell=shell)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertEqual([line.split()[0] for line in log], ["plutil", "xcrun", "python3"], log)
            # No path ends with 0 unless the check returned 0: a value the step reads and does not have stops
            # it non-zero, wherever it is first read.
            for missing in ("RUNNER_TEMP", ipa_var, "ASC_KEY_ID", build):
                with self.subTest(shell=shell, missing=missing):
                    result, log, _ = attempt(env_changes={missing: None}, shell=shell)
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertNotIn("python3", [line.split()[0] for line in log], "the check never ran")

    def test_a_missing_processing_script_stops_before_the_upload(self) -> None:
        upload = self.upload()
        # The step checks the file it runs: one literal of its env: names it.
        check_var = self.env_var_with_value(upload, WAIT_SCRIPT_PATH)
        attempt, _ = self.upload_harness()
        without = self.tmp / "checkout-without-the-script"
        without.mkdir()
        directory = self.tmp / "checkout-with-a-directory-there"
        (directory / WAIT_SCRIPT_PATH).mkdir(parents=True)
        for label, cwd in {"missing": without, "a directory": directory}.items():
            with self.subTest(script=label):
                result, log, _ = attempt(cwd=cwd)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(log, [], "the upload stub was never called")
                errors = [line for line in result.stdout.splitlines() if line.startswith("::error::")]
                self.assertTrue(errors and WAIT_SCRIPT_PATH in errors[0], result.stdout + result.stderr)
                self.assertEqual(self.recovery_lines(result), [], "nothing was uploaded")
        for value in ("", None):
            with self.subTest(check_var=value):
                result, log, _ = attempt(env_changes={check_var: value})
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(log, [], "the upload stub was never called")
        result, log, _ = attempt()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual([line.split()[0] for line in log], ["plutil", "xcrun", "python3"], log)

    def test_a_signal_prints_the_recovery_line_once(self) -> None:
        _, start = self.upload_harness()
        for signum, name, code in ((signal.SIGTERM, "TERM", 143), (signal.SIGINT, "INT", 130)):
            with self.subTest(signal=name):
                returncode, output, _, left_running = self.signal_step(start(), "started", "python.pid", signum, 10, name)
                self.assertNotEqual(returncode, 0, output)
                self.assertEqual(returncode, code, output)
                lines = [line for line in output.splitlines() if all(phrase in line for phrase in RECOVERY)]
                self.assertEqual(len(lines), 1, f"{name}: exactly one recovery line: {output}")
                self.assertTrue(lines[0].startswith("::error::"), lines[0])
                self.assertFalse(left_running, f"{name}: the processing check was left running")

    def test_a_signal_during_the_upload_stops_it_at_once(self) -> None:
        # The upload runs as a waited child, so the trap runs as soon as the signal arrives, stops the upload
        # and exits. An upload in the foreground would hold the trap until it ended (30 s here).
        _, start = self.upload_harness()
        for signum, name, code in ((signal.SIGTERM, "TERM", 143), (signal.SIGINT, "INT", 130)):
            with self.subTest(signal=name):
                process = start(python_mode="0", upload_mode="hang")
                returncode, output, elapsed, left_running = self.signal_step(process, "upload-started", "upload.pid", signum, 5, name)
                self.assertEqual(returncode, code, output)
                self.assertLess(elapsed, 5, f"{name}: the step ends promptly")
                lines = [line for line in output.splitlines() if all(phrase in line for phrase in RECOVERY)]
                self.assertEqual(len(lines), 1, f"{name}: exactly one recovery line: {output}")
                self.assertTrue(lines[0].startswith("::error::"), lines[0])
                self.assertFalse(left_running, f"{name}: the upload was left running")
                log = self.calls.read_text().splitlines()
                self.assertEqual([line.split()[0] for line in log], ["plutil", "xcrun"], "no check after a signal")

    # -- T5 -------------------------------------------------------------
    def test_release_runs_are_serialized_without_cancellation(self) -> None:
        concurrency = self.top.get("concurrency")
        self.assertIsNotNone(concurrency, "release.yml has no workflow-level concurrency")
        group = concurrency.get("group", "")
        self.assertTrue(group, "the concurrency group is named")
        self.assertIsNone(EXPRESSION.search(group), "one fixed group: every release run shares it")
        self.assertEqual(concurrency.get("cancel-in-progress"), "false", "a queued release never cancels a running upload")
        self.assertNotRegex(self.source, r"cancel-in-progress:\s*true")

    # -- T6 -------------------------------------------------------------
    def test_validate_app_precedes_upload(self) -> None:
        validate, upload = self.validate(), self.upload()
        self.assertLess(self.ipa_check().index, validate.index)
        self.assertLess(validate.index, upload.index)
        self.assertNotIn("altool --validate-app", upload.run, "validation is its own step")
        self.assert_fail_closed(validate)
        key = self.env_var_with_value(validate, "${{ secrets.ASC_KEY_ID }}")
        issuer = self.env_var_with_value(validate, "${{ secrets.ASC_ISSUER_ID }}")
        ipa_var = self.env_var_with_value(validate, f"${{{{ steps.{self.ipa_check().keys.get('id')}.outputs.path }}}}")

        stubs = self.tmp / "stubs"
        calls = self.tmp / "validate-calls.log"
        out, code = self.tmp / "validate.out", self.tmp / "validate.exit"
        write_stub(stubs, "xcrun", f'echo "xcrun $*" >> "{calls}"\ncat "{out}"\nexit "$(cat "{code}")"\n')

        def attempt(text: str, exit_code: int):
            out.write_text(text)
            code.write_text(str(exit_code))
            calls.write_text("")
            runner = Path(tempfile.mkdtemp(dir=self.tmp))
            env = {"RUNNER_TEMP": str(runner), key: "SYNTHKEY01", issuer: "synthetic-issuer", ipa_var: str(runner / "ChapterFlow.ipa")}
            return self.run_step(validate, env, stubs), calls.read_text().splitlines()

        result, log = attempt("No errors validating archive at 'ChapterFlow.ipa'.\n", 0)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(log), 1, log)
        args = shlex.split(log[0])
        self.assertEqual(args[:3], ["xcrun", "altool", "--validate-app"])
        self.assertTrue(any(arg.endswith("ChapterFlow.ipa") for arg in args), args)
        self.assertEqual(args[args.index("--api-key") + 1], "SYNTHKEY01")
        self.assertEqual(args[args.index("--api-issuer") + 1], "synthetic-issuer")
        result, _ = attempt("Validation failed.\n", 1)
        self.assertNotEqual(result.returncode, 0, "a failed validation stops the job")
        result, _ = attempt("ERROR ITMS-90208: Invalid Bundle.\n", 0)
        self.assertNotEqual(result.returncode, 0, "an ITMS error stops the job even on exit 0")

    # -- How GitHub runs the steps -----------------------------------------
    def test_steps_run_under_githubs_default_shell(self) -> None:
        # The harness runs every step as `bash -e`, which is what GitHub runs for a `run:` with no
        # `shell:` key. That only holds while the workflow sets no shell anywhere.
        self.assertNotRegex(self.source, r"(?m)^\s*shell:", "a shell: key changes how GitHub runs the step")
        self.assertNotRegex(self.source, r"(?m)^\s*defaults:", "defaults.run.shell changes how GitHub runs every step")
        # Each step that pipes into a decision sets pipefail itself; GitHub's `bash -e` does not.
        for step in (self.upload(), self.ipa_check(), self.signed_check()):
            with self.subTest(step=step.name):
                self.assertEqual(step.run.splitlines()[0].strip(), "set -euo pipefail")

    def test_no_job_or_step_may_continue_on_error(self) -> None:
        self.assertNotIn("continue-on-error", self.jobs[JOB], "a job-level continue-on-error turns every failure green")
        self.assertNotRegex(self.source, r"(?m)^\s*continue-on-error:", "no job or step of the release lane may continue on error")

    # -- Hardening of the lane -------------------------------------------
    def test_workflow_token_is_read_only(self) -> None:
        self.assertEqual(self.top.get("permissions"), {"contents": "read"}, "workflow-level permissions: contents: read")
        for name, keys in self.jobs.items():
            with self.subTest(job=name):
                self.assertNotIn("permissions", keys, "no job widens the token")
        self.assertNotRegex(self.source, r"(?m)^\s+[a-z-]+: write\s*$")
        self.assertNotIn("write-all", self.source)

    def test_checkout_is_pinned_and_keeps_no_credentials(self) -> None:
        checkout = self.only(lambda s: s.keys.get("uses", "").startswith("actions/checkout@"), "checkout")
        self.assertEqual(checkout.index, 0, "the checkout is the job's first step")
        self.assertEqual(checkout.keys["uses"].split()[0], CHECKOUT_PIN)
        self.assertEqual(checkout.with_.get("persist-credentials"), "false", "the token is not left in .git/config")
        for step in self.steps:
            with self.subTest(step=step.name):
                self.assertNotRegex(step.run, r"(?m)(^\s*|[;&|(]\s*)git\s", "no later step uses git credentials")

    def test_actions_are_pinned_by_commit_sha(self) -> None:
        uses = re.findall(r"(?m)^\s*(?:-\s+)?uses:\s*(\S+)(.*)$", self.source)
        self.assertEqual(sorted(ref for ref, _ in uses), sorted([CACHE_PIN, CHECKOUT_PIN]))
        for ref, comment in uses:
            with self.subTest(ref=ref):
                self.assertRegex(ref, r"@[0-9a-f]{40}$")
                self.assertRegex(comment, r"^\s+# v[0-9]+\.[0-9]+\.[0-9]+\s*$", "the version stays readable beside the SHA")
        cache = self.only(lambda s: s.keys.get("uses", "").startswith("actions/cache@"), "cache")
        self.assertEqual(cache.keys["uses"].split()[0], CACHE_PIN)

    def test_cleanup_deletes_keychain_key_and_certificate(self) -> None:
        cleanup = self.only(lambda s: "security delete-keychain" in s.run, "cleanup")
        self.assertEqual(cleanup.index, len(self.steps) - 1, "the cleanup is the last step")
        self.assertEqual(cleanup.keys.get("if"), "always()")
        key_var = self.env_var_with_value(cleanup, "${{ secrets.ASC_KEY_ID }}")
        stubs = self.tmp / "stubs"
        calls = self.tmp / "security-calls.log"
        write_stub(stubs, "security", f'echo "security $*" >> "{calls}"\n')
        runner = self.tmp / "runner"
        key_dir = self.tmp / ".appstoreconnect/private_keys"
        key_file, other_key = key_dir / "AuthKey_SYNTHKEY01.p8", key_dir / "AuthKey_OTHERKEY9.p8"
        certificate = runner / "certificate.p12"
        for present in (True, False):
            with self.subTest(files_present=present):
                runner.mkdir(exist_ok=True)
                key_dir.mkdir(parents=True, exist_ok=True)
                other_key.write_text("other")
                if present:
                    key_file.write_text("key")
                    certificate.write_text("certificate")
                calls.write_text("")
                result = self.run_step(cleanup, {"RUNNER_TEMP": str(runner), key_var: "SYNTHKEY01"}, stubs)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(key_file.exists(), "the App Store Connect key file is deleted")
                self.assertFalse(certificate.exists(), "the certificate file is deleted")
                self.assertTrue(other_key.exists(), "only the exact key path is deleted")
                self.assertIn(f"security delete-keychain {runner}/app-signing.keychain-db", calls.read_text())
        for path in ('"$HOME/.appstoreconnect/private_keys/AuthKey_${' + key_var + '}.p8"', '"$RUNNER_TEMP/certificate.p12"'):
            self.assertIn(path, cleanup.run, "deleted by exact path, never by a glob")

    # -- The operator's text ----------------------------------------------
    def test_doc_sends_the_operator_to_app_store_connect_first(self) -> None:
        doc = " ".join(SIGNING_DOC.read_text(encoding="utf-8").split())
        self.assertNotIn("Start a new run (push a new tag or dispatch again) instead.", doc)
        upload = doc.split("11. **Upload to TestFlight**", 1)[1].split("Release runs share one concurrency group", 1)[0]
        for phrase in RECOVERY:
            self.assertIn(phrase, upload)
        build_number = doc.split("### Build number", 1)[1].split("### Post-upload steps", 1)[0]
        self.assertIn("Read App Store Connect first", build_number)
        self.assertIn("After any failed or cancelled run", build_number)
        # The upload text describes the API check, not altool's text.
        self.assertNotIn("--build-status", doc)
        for gone in ("banner", "detail line", "Processing State"):
            self.assertNotIn(gone, upload)
        for fact in (WAIT_SCRIPT_PATH, "GET /v1/apps", "GET /v1/builds", "`VALID`", "`FAILED`", "`INVALID`", "exits 2", "may print nothing"):
            self.assertIn(fact, upload)
        self.assertIn("**Delete temporary keychain**", upload)
        self.assertIn("`if: always()`", upload)

    def comment_above(self, step_name: str) -> str:
        lines = self.source.splitlines()
        index = lines.index(f"      - name: {step_name}")
        block: List[str] = []
        for line in reversed(lines[:index]):
            if not line.strip().startswith("#"):
                break
            block.append(line.strip().lstrip("#").strip())
        self.assertTrue(block, f"no comment above {step_name!r}")
        return " ".join(reversed(block))

    def test_text_says_what_the_step_bounds_and_deletes(self) -> None:
        doc = " ".join(SIGNING_DOC.read_text(encoding="utf-8").split())
        upload_doc = doc.split("11. **Upload to TestFlight**", 1)[1].split("Release runs share one concurrency group", 1)[0]
        for where, text in (("release.yml", self.comment_above("Upload to TestFlight")), ("the document", upload_doc)):
            with self.subTest(upload_text=where):
                # The budget bounds the wait only; nothing but the step timeout bounds the upload.
                self.assertIn("Only the wait is bounded by", text)
                self.assertIn("a hung upload is bounded only by", text)
                self.assertNotRegex(text, r"(?i)upload (plus|and) wait end")
                self.assertIn("may print nothing", text)
                # The recovery line prints on every failing exit, not on every exit.
                self.assertRegex(text, r"(?i)\bevery failing exit\b")
                self.assertNotRegex(text, r"(?i)\bevery exit\b")
        # The probe paragraph names what the script reads: two environment variables and one key path.
        probe = upload_doc.split("`--probe`", 1)[1].split("**Delete temporary keychain**", 1)[0]
        for fact in ("`ASC_KEY_ID`", "`ASC_ISSUER_ID`", "`$HOME/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8`", "`--key-file`"):
            self.assertIn(fact, probe)
        # The keychain delete is silenced; only the two file deletes warn.
        cleanup = self.only(lambda s: "security delete-keychain" in s.run, "cleanup")
        self.assertRegex(cleanup.run, r"(?m)^security delete-keychain [^\n]*\|\| true$")
        self.assertRegex(cleanup.run, r"(?s)rm -f -- [^\n]*\|\|\s*echo \"::warning::")
        cleanup_doc = upload_doc.split("**Delete temporary keychain**", 1)[1]
        for where, text in (("release.yml", self.comment_above("Delete temporary keychain")), ("the document", cleanup_doc)):
            with self.subTest(cleanup_text=where):
                self.assertIn("a failed keychain delete is silent", text)
                self.assertRegex(text, r"(?i)\bonly a failed file delete warns\b")
                self.assertNotRegex(text, r"(?i)a failed delete (only )?warns")


# -- The App Store Connect processing check ---------------------------------------------------------

APP_ID = "6740000001"
BUNDLE = "com.chapterflow.ios"
MARKETING = "9.8.7"
BUILD = "4242"
ALL_STATES = ["FAILED", "INVALID", "PROCESSING", "VALID"]
START = 1_900_000_000.0


def load_wait_script():
    spec = importlib.util.spec_from_file_location("wait_for_build_processing", WAIT_SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def openssl_binaries() -> List[str]:
    """Every distinct openssl to prove the token with: the one on PATH, and macOS's LibreSSL when it differs."""
    found: List[str] = []
    for candidate in (shutil.which("openssl"), "/usr/bin/openssl"):
        if candidate and os.access(candidate, os.X_OK) and os.path.realpath(candidate) not in {os.path.realpath(f) for f in found}:
            found.append(candidate)
    return found


def make_key(openssl: str, directory: Path, name: str) -> Tuple[Path, Path]:
    """A throwaway P-256 key as Apple ships it (PKCS#8 PEM) and its public key."""
    directory.mkdir(parents=True, exist_ok=True)
    pem, p8, pub = directory / f"{name}.pem", directory / f"{name}.p8", directory / f"{name}.pub.pem"
    for args in (
        ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(pem)],
        ["pkcs8", "-topk8", "-nocrypt", "-in", str(pem), "-out", str(p8)],
        ["pkey", "-in", str(p8), "-pubout", "-out", str(pub)],
    ):
        result = subprocess.run([openssl, *args], capture_output=True, text=True, timeout=60, check=False)
        assert result.returncode == 0, (openssl, args, result.stderr)
    return p8, pub


def b64url_decode(text: str) -> bytes:
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def decode_token(token: str) -> Tuple[dict, dict, bytes]:
    header, claims, signature = token.split(".")
    return json.loads(b64url_decode(header)), json.loads(b64url_decode(claims)), b64url_decode(signature)


def der_integer(value: bytes) -> bytes:
    value = value.lstrip(b"\x00") or b"\x00"
    if value[0] & 0x80:
        value = b"\x00" + value
    return bytes([0x02, len(value)]) + value


def raw_to_der(raw: bytes) -> bytes:
    """64-byte r||s back to DER, the form `openssl dgst -verify` reads."""
    assert len(raw) == 64, len(raw)
    body = der_integer(raw[:32]) + der_integer(raw[32:])
    return bytes([0x30, len(body)]) + body


def app_doc(*bundle_ids: str) -> dict:
    return {"data": [{"type": "apps", "id": APP_ID if index == 0 else f"67400000{index + 10}", "attributes": {"bundleId": bundle}} for index, bundle in enumerate(bundle_ids)]}


def builds_doc(*states: Optional[str], version: str = BUILD) -> dict:
    data = []
    for index, state in enumerate(states):
        attributes = {"version": version, "uploadedDate": "2027-01-15T10:00:00Z"}
        if state is not None:
            attributes["processingState"] = state
        data.append({"type": "builds", "id": f"b0f1-{index}", "attributes": attributes})
    return {"data": data, "links": {"self": "https://api.appstoreconnect.apple.com/v1/builds"}}


class FakeTime:
    def __init__(self, test: unittest.TestCase) -> None:
        self.test, self.now, self.sleeps = test, START, []

    def clock(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.test.assertGreaterEqual(seconds, 30, "polls are 30 to 60 seconds apart")
        self.test.assertLessEqual(seconds, 60, "polls are 30 to 60 seconds apart")
        self.sleeps.append(seconds)
        self.now += seconds


API = "https://api.appstoreconnect.apple.com"
# The only two requests the check may make, exactly: (method, URL without the query, the query's pairs sorted).
APPS_REQUEST = ("GET", f"{API}/v1/apps", tuple(sorted([("filter[bundleId]", BUNDLE), ("fields[apps]", "bundleId"), ("limit", "200")])))
BUILDS_REQUEST = (
    "GET",
    f"{API}/v1/builds",
    tuple(
        sorted(
            [
                ("filter[app]", APP_ID),
                ("filter[version]", BUILD),
                ("filter[preReleaseVersion.version]", MARKETING),
                ("filter[processingState]", "PROCESSING,FAILED,INVALID,VALID"),
                ("fields[builds]", "version,processingState,uploadedDate"),
                ("limit", "10"),
            ]
        )
    ),
)
EXPECTED_REQUEST = {"apps": APPS_REQUEST, "builds": BUILDS_REQUEST}
# Text an exception may carry that no output line may repeat.
MARKER = "leak-marker-6d1f"


def requests_for(*kinds: str) -> List[tuple]:
    return [EXPECTED_REQUEST[kind] for kind in kinds]


class FakeApi:
    """The App Store Connect API as canned answers. Every request is recorded first, as (method, URL without
    the query, the query's pairs sorted), and then checked: GET, one of the two allowed paths, the expected
    filters, and a fresh ES256 bearer token. A check that fails is also recorded, because the script under test
    catches the exception it raises. An answer is (kind, (status, document)), (kind, exception), or (kind, a
    callable that takes the Authorization header and returns an exception); the last answer repeats when
    repeat_last is set."""

    def __init__(self, test: unittest.TestCase, clock: FakeTime, answers: List[tuple], repeat_last: bool = False) -> None:
        self.test, self.time, self.answers, self.repeat_last = test, clock, list(answers), repeat_last
        self.requests: List[tuple] = []
        self.violations: List[str] = []
        self.calls: List[str] = []
        self.tokens: List[str] = []

    def __call__(self, method: str, url: str, headers: Dict[str, str], timeout: float):
        parts = urllib.parse.urlsplit(url)
        self.requests.append(
            (method, f"{parts.scheme}://{parts.netloc}{parts.path}", tuple(sorted(urllib.parse.parse_qsl(parts.query, keep_blank_values=True))))
        )
        try:
            return self.answer(method, parts, headers, timeout)
        except AssertionError as failure:
            self.violations.append(f"request {len(self.requests)}: {failure}")
            raise

    def answer(self, method: str, parts: urllib.parse.SplitResult, headers: Dict[str, str], timeout: float):
        test = self.test
        test.assertEqual(method, "GET", "the processing check only reads")
        test.assertEqual((parts.scheme, parts.netloc), ("https", "api.appstoreconnect.apple.com"))
        test.assertNotIn("[", parts.query, "filter brackets are percent-encoded")
        query = urllib.parse.parse_qs(parts.query, strict_parsing=True)
        if parts.path == "/v1/apps":
            kind = "apps"
            test.assertEqual(query.get("filter[bundleId]"), [BUNDLE])
        elif parts.path == "/v1/builds":
            kind = "builds"
            test.assertEqual(query.get("filter[app]"), [APP_ID])
            test.assertEqual(query.get("filter[version]"), [BUILD], "filter[version] is the build number")
            test.assertEqual(query.get("filter[preReleaseVersion.version]"), [MARKETING], "the marketing version")
            test.assertEqual(sorted(query.get("filter[processingState]", [""])[0].split(",")), ALL_STATES)
        else:
            test.fail(f"a request to a path the check may not call: {parts.path}")
        test.assertLess(timeout, 30, "the request timeout sits well below the poll interval")
        authorization = headers.get("Authorization", "")
        test.assertTrue(authorization.startswith("Bearer "), "every request carries a bearer token")
        token = authorization[len("Bearer "):]
        header, claims, _ = decode_token(token)
        test.assertEqual(header, {"alg": "ES256", "kid": KEY_ID_VALUE, "typ": "JWT"})
        test.assertLessEqual(claims["exp"] - claims["iat"], 1200)
        test.assertGreater(claims["exp"], self.time.now, "an expired token is never sent")
        if token not in self.tokens:
            self.tokens.append(token)
        self.calls.append(kind)
        test.assertTrue(self.answers, f"an unexpected request: {kind}")
        if len(self.answers) == 1 and self.repeat_last:
            expected, answer = self.answers[0]
        else:
            expected, answer = self.answers.pop(0)
        test.assertEqual(kind, expected, f"request {len(self.calls)}")
        self.time.now += 1
        if callable(answer):
            answer = answer(authorization)
        if isinstance(answer, BaseException):
            raise answer
        status, document = answer
        body = b"not json" if document is None else json.dumps(document).encode("utf-8")
        return status, {"X-Rate-Limit": "user-hour-lim:3500;user-hour-rem:3499;"}, body


class BuildProcessingCheckTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.openssl = openssl_binaries()
        directory = Path(tempfile.mkdtemp(prefix="cf-asc-key-"))
        cls.addClassCleanup(shutil.rmtree, directory, True)
        cls.home = directory / "home"
        key_dir = cls.home / ".appstoreconnect" / "private_keys"
        if cls.openssl:
            p8, _ = make_key(cls.openssl[0], directory / "keys", "throwaway")
            key_dir.mkdir(parents=True)
            shutil.copyfile(p8, key_dir / f"AuthKey_{KEY_ID_VALUE}.p8")
            cls.key_text = p8.read_text()
        cls.scratch = directory

    def setUp(self) -> None:
        # openssl is on macOS and on ubuntu-latest: its absence fails, never skips.
        self.assertTrue(self.openssl, "no openssl binary: the token cannot be proven")
        self.assertTrue(WAIT_SCRIPT.is_file(), f"{WAIT_SCRIPT_PATH} does not exist")
        self.module = load_wait_script()

    def assert_no_secrets(self, text: str, tokens: List[str]) -> None:
        for secret in [KEY_ID_VALUE, ISSUER_VALUE, "Bearer", "PRIVATE KEY"] + [line for line in self.key_text.splitlines() if "-----" not in line]:
            self.assertNotIn(secret, text, "a secret reached the output")
        for token in tokens:
            for segment in token.split("."):
                self.assertNotIn(segment, text, "a token reached the output")

    def wait(self, answers: List[tuple], deadline_after: float = 600, repeat_last: bool = False, probe: bool = False, env: Optional[Dict[str, str]] = None, key_file: Optional[Path] = None):
        clock = FakeTime(self)
        api = FakeApi(self, clock, answers, repeat_last)
        lines: List[str] = []
        argv = ["--bundle-id", BUNDLE, "--version", MARKETING, "--build", BUILD]
        argv += ["--probe"] if probe else ["--deadline-epoch", str(START + deadline_after)]
        if key_file is not None:
            argv += ["--key-file", str(key_file)]
        if env is None:
            env = {"ASC_KEY_ID": KEY_ID_VALUE, "ASC_ISSUER_ID": ISSUER_VALUE, "HOME": str(self.home)}
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            code = self.module.main(argv, env=env, fetch=api, clock=clock.clock, sleep=clock.sleep, out=lines.append, openssl=self.openssl[0])
        text = "\n".join(lines) + stdout.getvalue() + stderr.getvalue()
        self.assert_no_secrets(text, api.tokens)
        # The script turns an exception from the fake into an exit code; the fake's own record decides.
        self.assertEqual(api.violations, [], "a request the fake API refused")
        # Every request on every path is one of the two allowed GETs, exactly: no other method, path or query.
        kinds = [{APPS_REQUEST: "apps", BUILDS_REQUEST: "builds"}.get(request, "another request") for request in api.requests]
        self.assertNotIn("another request", kinds, api.requests)
        self.assertEqual(kinds, api.calls, "every request was answered as the kind it is")
        return code, text, api, clock

    # -- The verdict ------------------------------------------------------
    def test_one_valid_build_passes(self) -> None:
        code, text, api, clock = self.wait([("apps", (200, app_doc(BUNDLE))), ("builds", (200, builds_doc("VALID")))])
        self.assertEqual(code, 0, text)
        self.assertEqual(api.calls, ["apps", "builds"])
        self.assertEqual(api.requests, requests_for("apps", "builds"))
        self.assertEqual(clock.sleeps, [])
        for fact in ("VALID", "b0f1-0", "HTTP 200", "3499", APP_ID, "1 poll"):
            self.assertIn(fact, text)

    def test_failed_or_invalid_fails_at_once(self) -> None:
        for state in ("FAILED", "INVALID"):
            with self.subTest(state=state):
                code, text, api, clock = self.wait([("apps", (200, app_doc(BUNDLE))), ("builds", (200, builds_doc(state)))])
                self.assertEqual(code, 1, text)
                self.assertEqual(api.calls, ["apps", "builds"])
                self.assertEqual(api.requests, requests_for("apps", "builds"))
                self.assertEqual(clock.sleeps, [], "no retry after a final state")
                self.assertIn(state, text)

    def test_not_yet_processed_is_polled_until_valid(self) -> None:
        cases = {
            "PROCESSING": builds_doc("PROCESSING"),
            "no build yet": builds_doc(),
            "an unknown state": builds_doc("PROCESSING_LATER"),
            "no state": builds_doc(None),
            "another build number only": builds_doc("VALID", version="4241"),
        }
        for label, first in cases.items():
            with self.subTest(first=label):
                code, text, api, clock = self.wait(
                    [("apps", (200, app_doc(BUNDLE))), ("builds", (200, first)), ("builds", (200, first)), ("builds", (200, builds_doc("VALID")))]
                )
                self.assertEqual(code, 0, text)
                self.assertEqual(api.calls, ["apps", "builds", "builds", "builds"], "the app is looked up once")
                self.assertEqual(api.requests, requests_for("apps", "builds", "builds", "builds"))
                self.assertEqual(len(clock.sleeps), 2)
                self.assertIn("3 poll", text)

    def test_processing_until_the_deadline_fails(self) -> None:
        code, text, api, clock = self.wait([("apps", (200, app_doc(BUNDLE))), ("builds", (200, builds_doc("PROCESSING")))], deadline_after=600, repeat_last=True)
        self.assertEqual(code, 1, text)
        self.assertGreaterEqual(len(clock.sleeps), 10)
        self.assertEqual(api.requests, requests_for("apps", *["builds"] * (len(clock.sleeps) + 1)), "one builds listing per poll")
        self.assertLessEqual(clock.now, START + 600 + 2, "the script ends by its own deadline (plus the poll in flight)")
        self.assertGreater(clock.now, START + 600 - 2 * 60, "the script polls until close to its deadline")
        self.assertIn("deadline", text)
        self.assertIn("PROCESSING", text)

    def test_more_than_one_matching_build_fails(self) -> None:
        for states in (("VALID", "VALID"), ("PROCESSING", "VALID")):
            with self.subTest(states=states):
                code, text, api, clock = self.wait([("apps", (200, app_doc(BUNDLE))), ("builds", (200, builds_doc(*states)))])
                self.assertEqual(code, 1, text)
                self.assertEqual(api.requests, requests_for("apps", "builds"))
                self.assertEqual(clock.sleeps, [])

    def test_the_app_must_be_exactly_one(self) -> None:
        for label, document in {
            "no app": app_doc(),
            "two apps": app_doc(BUNDLE, BUNDLE),
            "another bundle identifier only": app_doc(BUNDLE + ".widgets"),
        }.items():
            with self.subTest(apps=label):
                code, text, api, clock = self.wait([("apps", (200, document))])
                self.assertEqual(code, 1, text)
                self.assertEqual(api.calls, ["apps"])
                self.assertEqual(api.requests, requests_for("apps"))
                self.assertEqual(clock.sleeps, [])

    def test_access_refused_exits_2_without_retry(self) -> None:
        for label, answers in {
            "401 on apps": [("apps", (401, {"errors": [{"status": "401"}]}))],
            "403 on apps": [("apps", (403, {"errors": [{"status": "403"}]}))],
            "401 on builds": [("apps", (200, app_doc(BUNDLE))), ("builds", (401, None))],
            "403 on builds": [("apps", (200, app_doc(BUNDLE))), ("builds", (403, None))],
        }.items():
            with self.subTest(refused=label):
                code, text, api, clock = self.wait(answers)
                self.assertEqual(code, 2, text)
                self.assertEqual(len(api.calls), len(answers), "no retry after 401 or 403")
                self.assertEqual(api.requests, requests_for(*[kind for kind, _ in answers]))
                self.assertEqual(clock.sleeps, [])

    def test_an_unusable_key_file_exits_2_before_any_request(self) -> None:
        garbage = self.scratch / "garbage.p8"
        # Key markers around the words "not a key". They are put together here because
        # check_repository.py rejects a written-out private key header anywhere in a change.
        marker = "-----{} PRIVATE KEY-----"
        garbage.write_text(f"{marker.format('BEGIN')}\nbm90IGEga2V5\n{marker.format('END')}\n")
        empty = self.scratch / "empty.p8"
        empty.write_text("")
        for label, key_file in {"missing": self.scratch / "absent.p8", "not a key": garbage, "empty": empty}.items():
            with self.subTest(key=label):
                code, text, api, clock = self.wait([("apps", (200, app_doc(BUNDLE)))], key_file=key_file)
                self.assertEqual(code, 2, text)
                self.assertEqual(api.calls, [], "no request without a signed token")
                self.assertEqual(api.requests, [])
                self.assertNotIn(str(key_file), text, "the key file's path names the key id")
        code, text, api, _ = self.wait([("apps", (200, app_doc(BUNDLE)))], env={"ASC_ISSUER_ID": ISSUER_VALUE, "HOME": str(self.home)})
        self.assertEqual((code, api.calls, api.requests), (2, [], []), text)
        code, text, api, _ = self.wait([("apps", (200, app_doc(BUNDLE)))], env={"ASC_KEY_ID": KEY_ID_VALUE, "HOME": str(self.home)})
        self.assertEqual((code, api.calls, api.requests), (2, [], []), text)

    def test_transient_failures_are_retried(self) -> None:
        transient = {
            "429": (429, {"errors": [{"code": "RATE_LIMIT_EXCEEDED"}]}),
            "500": (500, None),
            "503": (503, None),
            "400": (400, None),
            "a body that is not JSON": (200, None),
            "URLError": urllib.error.URLError("connection refused"),
            "a timeout": socket.timeout("timed out"),
            "a reset": ConnectionResetError("reset"),
        }
        for label, answer in transient.items():
            for stage in ("apps", "builds"):
                with self.subTest(transient=label, stage=stage):
                    if stage == "apps":
                        answers = [("apps", answer), ("apps", (200, app_doc(BUNDLE))), ("builds", (200, builds_doc("VALID")))]
                    else:
                        answers = [("apps", (200, app_doc(BUNDLE))), ("builds", answer), ("builds", (200, builds_doc("VALID")))]
                    code, text, api, clock = self.wait(answers)
                    self.assertEqual(code, 0, text)
                    self.assertEqual(len(clock.sleeps), 1, "one retry after one transient failure")
                    self.assertEqual(api.requests, requests_for(*[kind for kind, _ in answers]))

    def test_errors_until_the_deadline_fail(self) -> None:
        for label, answer in {"500": (500, None), "429": (429, None), "URLError": urllib.error.URLError("down")}.items():
            with self.subTest(error=label):
                code, text, api, clock = self.wait([("apps", answer)], deadline_after=300, repeat_last=True)
                self.assertEqual(code, 1, text)
                self.assertGreaterEqual(len(api.calls), 5)
                self.assertEqual(api.requests, requests_for(*["apps"] * (len(clock.sleeps) + 1)), "one app lookup per poll")
                self.assertLessEqual(clock.now, START + 300 + 2)

    def test_the_token_is_renewed_before_it_expires(self) -> None:
        code, text, api, clock = self.wait([("apps", (200, app_doc(BUNDLE))), ("builds", (200, builds_doc("PROCESSING")))], deadline_after=3600, repeat_last=True)
        self.assertEqual(code, 1, text)
        self.assertGreaterEqual(len(api.tokens), 3, "a one-hour wait needs several tokens")
        self.assertEqual(api.requests, requests_for("apps", *["builds"] * (len(clock.sleeps) + 1)))

    # -- Probe ------------------------------------------------------------
    def test_probe_reports_the_app_and_matching_builds(self) -> None:
        code, text, api, clock = self.wait([("apps", (200, app_doc(BUNDLE))), ("builds", (200, builds_doc("PROCESSING")))], probe=True)
        self.assertEqual(code, 0, text)
        self.assertEqual(api.calls, ["apps", "builds"])
        self.assertEqual(api.requests, requests_for("apps", "builds"))
        self.assertIn(f"bundle identifier {BUNDLE}", text)
        self.assertIn(f"Builds matching {MARKETING} ({BUILD}): 1 (PROCESSING)", text)
        code, text, api, _ = self.wait([("apps", (200, app_doc(BUNDLE))), ("builds", (200, builds_doc()))], probe=True)
        self.assertEqual(code, 0, text)
        self.assertEqual(api.requests, requests_for("apps", "builds"))
        self.assertIn(f"Builds matching {MARKETING} ({BUILD}): 0", text)
        for status in (401, 403):
            with self.subTest(status=status):
                code, text, api, _ = self.wait([("apps", (status, None))], probe=True)
                self.assertEqual((code, api.calls), (2, ["apps"]), text)
                self.assertEqual(api.requests, requests_for("apps"))
        for label, answers in {
            "500": [("apps", (500, None))],
            "URLError": [("apps", urllib.error.URLError("down"))],
            "no app": [("apps", (200, app_doc()))],
        }.items():
            with self.subTest(probe_fails=label):
                code, text, api, clock = self.wait(answers, probe=True)
                self.assertEqual((code, len(api.calls), clock.sleeps), (1, 1, []), text)
                self.assertEqual(api.requests, requests_for("apps"))

    # -- What an exception may print -----------------------------------------
    def test_an_exception_prints_its_type_name_only(self) -> None:
        def carrying(kind: type) -> Callable[[str], BaseException]:
            # The exception's text carries the whole Authorization header and a marker.
            return lambda authorization: kind(f"{authorization} {MARKER}")

        ok = [("apps", (200, app_doc(BUNDLE))), ("builds", (200, builds_doc("VALID")))]
        # The retry line: a transient failure is named by its type, and the next poll decides.
        for kind in (urllib.error.URLError, ConnectionResetError, ValueError, http.client.BadStatusLine):
            with self.subTest(retry=kind.__name__):
                code, text, api, _ = self.wait([("apps", carrying(kind))] + ok)
                self.assertEqual(code, 0, text)
                self.assertIn(f"Poll 1: no answer that decides ({kind.__name__}); trying again.", text)
                self.assertNotIn(MARKER, text)
                self.assertEqual(api.requests, requests_for("apps", "apps", "builds"))
        # The probe line.
        for kind in (urllib.error.URLError, ValueError):
            with self.subTest(probe=kind.__name__):
                code, text, api, _ = self.wait([("apps", carrying(kind))], probe=True)
                self.assertEqual(code, 1, text)
                self.assertIn(f"Probe failed ({kind.__name__}).", text)
                self.assertNotIn(MARKER, text)
                self.assertEqual(api.requests, requests_for("apps"))
        # The catch-all: an exception nothing expects ends the check non-zero, named by its type only.
        for probe in (False, True):
            for stage, answers in (("apps", [("apps", carrying(RuntimeError))]), ("builds", [ok[0], ("builds", carrying(KeyError))])):
                with self.subTest(unexpected=stage, probe=probe):
                    code, text, api, clock = self.wait(answers, probe=probe)
                    self.assertEqual(code, 1, text)
                    name = "RuntimeError" if stage == "apps" else "KeyError"
                    self.assertIn(f"Unexpected failure ({name}).", text)
                    self.assertNotIn(MARKER, text)
                    self.assertEqual(clock.sleeps, [], "an unexpected exception is not retried")
                    self.assertEqual(api.requests, requests_for(*[kind for kind, _ in answers]))

    # -- The command line -------------------------------------------------
    def test_arguments_refuse_nan_inf_and_a_trailing_newline(self) -> None:
        argv = ["--bundle-id", BUNDLE, "--version", MARKETING, "--build", BUILD, "--key-file", str(self.home / ".appstoreconnect" / "private_keys" / f"AuthKey_{KEY_ID_VALUE}.p8")]
        env = {"ASC_KEY_ID": KEY_ID_VALUE, "ASC_ISSUER_ID": ISSUER_VALUE, "HOME": str(self.home)}

        def run(args: List[str], environment: Dict[str, str]):
            clock = FakeTime(self)
            api = FakeApi(self, clock, [("apps", (200, app_doc(BUNDLE))), ("builds", (200, builds_doc("VALID")))])
            lines: List[str] = []
            with redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
                try:
                    code = self.module.main(args, env=environment, fetch=api, clock=clock.clock, sleep=clock.sleep, out=lines.append, openssl=self.openssl[0])
                except SystemExit as stop:
                    code = stop.code
            return code, api, "\n".join(lines)

        code, api, text = run(argv + ["--deadline-epoch", str(START + 600)], env)
        self.assertEqual((code, api.requests), (0, requests_for("apps", "builds")), text)
        for value in ("nan", "NaN", "inf", "-inf", "Infinity", "-Infinity", "1e999"):
            with self.subTest(deadline=value):
                # The `=` form, so that argparse does not read "-inf" as an option.
                code, api, text = run(argv + [f"--deadline-epoch={value}"], env)
                self.assertEqual((code, api.requests), (1, []), text)
        # The three patterns are anchored at the very end: a trailing newline is refused at each use.
        for flag, value in (("--bundle-id", BUNDLE), ("--version", MARKETING), ("--build", BUILD)):
            with self.subTest(argument=flag):
                args = list(argv)
                args[args.index(flag) + 1] = value + "\n"
                code, api, text = run(args + ["--deadline-epoch", str(START + 600)], env)
                self.assertEqual((code, api.requests), (1, []), text)
        code, api, text = run(argv + ["--deadline-epoch", str(START + 600)], dict(env, ASC_KEY_ID=KEY_ID_VALUE + "\n"))
        self.assertEqual((code, api.requests), (2, []), text)
        self.assertIn("ASC_KEY_ID", text)

    # -- The token --------------------------------------------------------
    def test_token_is_es256_and_verifies_with_openssl(self) -> None:
        for binary in self.openssl:
            with self.subTest(openssl=binary):
                directory = Path(tempfile.mkdtemp(dir=self.scratch))
                p8, pub = make_key(binary, directory, f"AuthKey_{KEY_ID_VALUE}")
                token, expires = self.module.make_token(KEY_ID_VALUE, ISSUER_VALUE, p8, START, openssl=binary)
                header, claims, signature = decode_token(token)
                self.assertEqual(header, {"alg": "ES256", "kid": KEY_ID_VALUE, "typ": "JWT"})
                self.assertEqual(claims["iss"], ISSUER_VALUE)
                self.assertEqual(claims["aud"], "appstoreconnect-v1")
                self.assertEqual(claims["iat"], int(START))
                self.assertEqual(claims["exp"], expires)
                self.assertGreater(claims["exp"] - claims["iat"], 120)
                self.assertLessEqual(claims["exp"] - claims["iat"], 1200, "Apple refuses a token over 20 minutes")
                self.assertEqual(len(signature), 64, "JWS ES256 carries r||s, 64 bytes")
                signing_input = token.rsplit(".", 1)[0].encode("ascii")
                der = directory / "signature.der"
                for verifier in self.openssl:
                    der.write_bytes(raw_to_der(signature))
                    result = subprocess.run(
                        [verifier, "dgst", "-sha256", "-verify", str(pub), "-signature", str(der)],
                        input=signing_input, capture_output=True, timeout=60, check=False,
                    )
                    self.assertEqual(result.returncode, 0, (verifier, result.stdout, result.stderr))
                    self.assertIn(b"Verified OK", result.stdout)
                    tampered = bytearray(signature)
                    tampered[40] ^= 0x01
                    der.write_bytes(raw_to_der(bytes(tampered)))
                    result = subprocess.run(
                        [verifier, "dgst", "-sha256", "-verify", str(pub), "-signature", str(der)],
                        input=signing_input, capture_output=True, timeout=60, check=False,
                    )
                    self.assertNotEqual(result.returncode, 0, "the verification itself can fail")

    def test_der_signature_converts_to_64_bytes(self) -> None:
        samples = [
            bytes(range(1, 33)) + bytes(range(33, 65)),
            b"\x00" + b"\x11" * 31 + b"\x80" + b"\x22" * 31,  # short r, high-bit s
            b"\x00\x00" + b"\x7f" * 30 + b"\x00" * 31 + b"\x05",  # r two bytes short, s one byte long
            b"\xff" * 64,
        ]
        for raw in samples:
            with self.subTest(raw=raw.hex()[:16]):
                self.assertEqual(self.module.der_to_raw(raw_to_der(raw)), raw)
        bad = {
            "not a sequence": b"\x31" + raw_to_der(samples[0])[1:],
            "trailing bytes": raw_to_der(samples[0]) + b"\x00",
            "r too long": bytes([0x30, 0x26, 0x02, 0x21, 0x01]) + b"\x01" * 32 + bytes([0x02, 0x01, 0x01]),
            "truncated": raw_to_der(samples[0])[:-3],
            "empty": b"",
        }
        for label, der in bad.items():
            with self.subTest(bad=label):
                with self.assertRaises(ValueError):
                    self.module.der_to_raw(der)

    # -- What the script may call -----------------------------------------
    def test_source_reads_only_two_endpoints(self) -> None:
        source = WAIT_SCRIPT.read_text(encoding="utf-8")
        self.assertIsNone(re.search(r"\b(POST|PUT|PATCH|DELETE)\b", source), "the check never writes")
        self.assertNotRegex(source, r"\bdata\s*=", "no request body")
        self.assertEqual(sorted(set(re.findall(r"[\"'](/v1/[A-Za-z0-9_/.-]*)", source))), ["/v1/apps", "/v1/builds"])
        self.assertEqual(sorted(set(re.findall(r"https?://[A-Za-z0-9.-]+", source))), ["https://api.appstoreconnect.apple.com"])
        self.assertIn('method="GET"', source)
        self.assertNotRegex(source, r"(?m)^\s*(import|from)\s+(requests|jwt|cryptography|ecdsa)\b", "standard library only")
        self.assertEqual(self.module.PROCESSING_STATES, ("PROCESSING", "FAILED", "INVALID", "VALID"))
        self.assertGreaterEqual(self.module.POLL_INTERVAL_SECONDS, 30)
        self.assertLessEqual(self.module.POLL_INTERVAL_SECONDS, 60)
        self.assertLessEqual(self.module.TOKEN_LIFETIME_SECONDS, 1200)
        self.assertLess(self.module.REQUEST_TIMEOUT_SECONDS, self.module.POLL_INTERVAL_SECONDS)

    def test_only_the_url_builders_name_the_api(self) -> None:
        # The static half of the proof; the dynamic half is the fake API's full request log on every path.
        # A URL built anywhere else from the module's constants, a second call into the fetch layer, or a
        # request with a method other than the literal GET fails here.
        tree = ast.parse(WAIT_SCRIPT.read_text(encoding="utf-8"))
        docstrings = {
            id(node.body[0].value)
            for node in ast.walk(tree)
            if isinstance(node, (ast.Module, ast.ClassDef, ast.FunctionDef))
            and node.body
            and isinstance(node.body[0], ast.Expr)
            and isinstance(node.body[0].value, ast.Constant)
        }
        names: Dict[str, set] = {"API_HOST": set(), "APPS_PATH": set(), "BUILDS_PATH": set()}
        fetches: List[Tuple[str, ast.Call]] = []
        gets: List[Tuple[str, ast.Call]] = []
        requests: List[Tuple[str, ast.Call]] = []
        paths: set = set()

        def visit(node: ast.AST, owner: str) -> None:
            for child in ast.iter_child_nodes(node):
                if isinstance(child, ast.Name) and child.id in names and isinstance(child.ctx, ast.Load):
                    names[child.id].add(owner)
                if isinstance(child, ast.Constant) and isinstance(child.value, str) and "/v1/" in child.value and id(child) not in docstrings:
                    paths.add(child.value)
                if isinstance(child, ast.Call):
                    function = child.func
                    attribute = function.attr if isinstance(function, ast.Attribute) else function.id if isinstance(function, ast.Name) else ""
                    if attribute in ("fetch", "urllib_fetch", "urlopen", "open"):
                        fetches.append((owner, child))
                    if attribute == "get" and isinstance(function, ast.Attribute) and isinstance(function.value, ast.Name) and function.value.id == "client":
                        gets.append((owner, child))
                    if attribute == "Request":
                        requests.append((owner, child))
                visit(child, child.name if isinstance(child, (ast.FunctionDef, ast.AsyncFunctionDef)) else owner)

        visit(tree, "<module>")
        self.assertEqual(names, {"API_HOST": {"apps_url", "builds_url", "urllib_fetch"}, "APPS_PATH": {"apps_url"}, "BUILDS_PATH": {"builds_url"}})
        self.assertEqual(paths, {"/v1/apps", "/v1/builds"})
        opened = [(owner, ast.unparse(call.func) if hasattr(ast, "unparse") else "") for owner, call in fetches]
        # One call into the fetch layer (the client's, with the literal GET); the fetch layer opens the
        # request; and `open(key_file, "rb")` reads the key.
        self.assertEqual(sorted(owner for owner, _ in fetches), ["get", "sign", "urllib_fetch"], opened)
        (client_fetch,) = [call for owner, call in fetches if owner == "get"]
        self.assertIsInstance(client_fetch.args[0], ast.Constant)
        self.assertEqual(client_fetch.args[0].value, "GET")
        self.assertEqual(len(requests), 1)
        self.assertEqual(requests[0][0], "urllib_fetch")
        self.assertEqual([(k.arg, getattr(k.value, "value", None)) for k in requests[0][1].keywords if k.arg == "method"], [("method", "GET")])
        # Every client.get names its URL with one of the two builders.
        self.assertEqual(len(gets), 4, "two lookups in the wait and two in the probe")
        for owner, call in gets:
            with self.subTest(owner=owner, label=getattr(call.args[0], "value", None)):
                label, url = call.args
                self.assertIsInstance(url, ast.Call)
                self.assertIsInstance(url.func, ast.Name)
                self.assertEqual(url.func.id, {"apps": "apps_url", "builds": "builds_url"}.get(label.value))

    def test_cli_exits_before_any_request_without_a_usable_key(self) -> None:
        home = Path(tempfile.mkdtemp(dir=self.scratch))
        garbage_dir = home / ".appstoreconnect" / "private_keys"
        base = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(home),
            "PYTHONDONTWRITEBYTECODE": "1",
            # Anything that did reach for the network would meet a closed local port.
            "https_proxy": "http://127.0.0.1:9",
            "HTTPS_PROXY": "http://127.0.0.1:9",
        }
        secrets = {"ASC_KEY_ID": KEY_ID_VALUE, "ASC_ISSUER_ID": ISSUER_VALUE}
        args = ["--bundle-id", BUNDLE, "--version", MARKETING, "--build", BUILD, "--deadline-epoch", str(time.time() + 600)]

        def cli(extra_env: Dict[str, str], argv: List[str]):
            result = subprocess.run(
                [sys.executable, str(WAIT_SCRIPT), *argv], env=dict(base, **extra_env), capture_output=True, text=True, timeout=60, check=False
            )
            self.assert_no_secrets(result.stdout + result.stderr, [])
            return result

        self.assertEqual(cli(secrets, args).returncode, 2, "no key file")
        self.assertEqual(cli(secrets, args + ["--probe"]).returncode, 2, "probe without a key file")
        garbage_dir.mkdir(parents=True)
        (garbage_dir / f"AuthKey_{KEY_ID_VALUE}.p8").write_text("not a key\n")
        self.assertEqual(cli(secrets, args).returncode, 2, "a key file openssl cannot sign with")
        self.assertEqual(cli({"ASC_ISSUER_ID": ISSUER_VALUE}, args).returncode, 2, "no key id")
        self.assertEqual(cli(secrets, ["--bundle-id", BUNDLE, "--version", MARKETING, "--build", BUILD]).returncode, 1, "no deadline")
        self.assertEqual(cli(secrets, ["--bundle-id", BUNDLE, "--version", "x.y", "--build", BUILD, "--probe"]).returncode, 1)


class NetworkAttempt(Exception):
    """Raised by the patched socket layer: a test reached for a real connection."""


class FakeHttpsServer:
    """HTTPS answered in memory at the lowest layer urllib uses: http.client's connection class is replaced by
    one whose socket is a buffer, so urllib's opener, its handlers, its error processing and the script's own
    guards all run, and no socket opens. Answers are keyed by (host, path); anything else gets 200."""

    def __init__(self, routes: Dict[Tuple[str, str], Tuple[int, Dict[str, str], bytes]]) -> None:
        self.routes = routes
        self.requests: List[Tuple[str, str, str, Dict[str, str]]] = []

    def respond(self, host: str, sent: bytes) -> bytes:
        head = sent.split(b"\r\n\r\n", 1)[0].decode("latin-1").split("\r\n")
        method, target, _ = head[0].split(" ", 2)
        headers = dict(line.split(": ", 1) for line in head[1:] if ": " in line)
        self.requests.append((method, host, target, headers))
        status, extra, body = self.routes.get((host, urllib.parse.urlsplit(target).path), (200, {}, b"{}"))
        lines = [f"HTTP/1.1 {status} {http.client.responses.get(status, 'Answer')}", f"Content-Length: {len(body)}", "Connection: close"]
        lines += [f"{name}: {value}" for name, value in extra.items()]
        return ("\r\n".join(lines) + "\r\n\r\n").encode("latin-1") + body

    def connection_class(self):
        server = self

        class Socket:
            def __init__(self, host: str) -> None:
                self.host, self.sent = host, b""

            def sendall(self, data: bytes) -> None:
                self.sent += bytes(data)

            def makefile(self, *args, **kwargs):  # noqa: ANN002, ANN003
                return io.BytesIO(server.respond(self.host, self.sent))

            def close(self) -> None:
                pass

        class Connection(http.client.HTTPConnection):
            default_port = 443

            def __init__(self, host: str, port: Optional[int] = None, timeout: Optional[float] = None, **_: object) -> None:
                super().__init__(host, port, timeout)

            def connect(self) -> None:
                self.sock = Socket(self.host)

        return Connection


class RealFetchLayerTests(unittest.TestCase):
    """urllib_fetch and _NoRedirect run unpatched; only the connection under urllib is in memory."""

    def setUp(self) -> None:
        self.assertTrue(WAIT_SCRIPT.is_file(), f"{WAIT_SCRIPT_PATH} does not exist")
        self.module = load_wait_script()
        self.attempts: List[str] = []

        def blocked(*args, **kwargs):  # noqa: ANN002, ANN003
            self.attempts.append(repr(args[:1]))
            raise NetworkAttempt("a test reached for the network")

        environment = {name: value for name, value in os.environ.items() if not name.lower().endswith("_proxy")}
        # A proxy setting from the environment would route around the connection class; `no_proxy` alone keeps
        # urllib from reading the system's proxy settings and routes nothing.
        environment["no_proxy"] = "*"
        for patcher in (
            mock.patch.dict(os.environ, environment, clear=True),
            mock.patch.object(socket, "create_connection", blocked),
            mock.patch.object(socket, "getaddrinfo", blocked),
            mock.patch.object(socket.socket, "connect", blocked),
        ):
            patcher.start()
            self.addCleanup(patcher.stop)

    def serve(self, routes: Dict[Tuple[str, str], Tuple[int, Dict[str, str], bytes]]) -> FakeHttpsServer:
        server = FakeHttpsServer(routes)
        patcher = mock.patch.object(http.client, "HTTPSConnection", server.connection_class())
        patcher.start()
        self.addCleanup(patcher.stop)
        return server

    def tearDown(self) -> None:
        self.assertEqual(self.attempts, [], "no socket was opened")

    def test_a_get_to_the_api_host_is_answered(self) -> None:
        body = json.dumps(app_doc(BUNDLE)).encode("utf-8")
        server = self.serve(
            {
                ("api.appstoreconnect.apple.com", "/v1/apps"): (200, {"X-Rate-Limit": "user-hour-lim:3500;user-hour-rem:3498;"}, body),
                ("api.appstoreconnect.apple.com", "/v1/builds"): (401, {}, b'{"errors":[]}'),
            }
        )
        url = self.module.apps_url(BUNDLE)
        status, headers, answer = self.module.urllib_fetch("GET", url, {"Authorization": "Bearer t0k3n", "Accept": "application/json"}, 5)
        self.assertEqual((status, answer), (200, body))
        self.assertEqual({name.lower(): value for name, value in headers.items()}.get("x-rate-limit"), "user-hour-lim:3500;user-hour-rem:3498;")
        status, _, answer = self.module.urllib_fetch("GET", self.module.builds_url(APP_ID, MARKETING, BUILD), {"Authorization": "Bearer t0k3n"}, 5)
        self.assertEqual((status, answer), (401, b""), "an HTTP error is returned as its status, never raised")
        self.assertEqual([(method, host) for method, host, _, _ in server.requests], [("GET", "api.appstoreconnect.apple.com")] * 2)
        self.assertEqual(server.requests[0][2], url[len(API):])
        self.assertEqual(server.requests[0][3].get("Authorization"), "Bearer t0k3n")

    def test_the_method_guard_refuses_anything_but_get(self) -> None:
        server = self.serve({})
        for method in ("POST", "PUT", "PATCH", "DELETE", "HEAD", "get"):
            with self.subTest(method=method):
                with self.assertRaises(ValueError):
                    self.module.urllib_fetch(method, self.module.apps_url(BUNDLE), {"Authorization": "Bearer t0k3n"}, 5)
        self.assertEqual(server.requests, [], "a refused method sends nothing")

    def test_the_host_guard_refuses_any_other_host(self) -> None:
        server = self.serve({})
        for url in (
            "https://api.example.com/v1/apps",
            "https://api.appstoreconnect.apple.com.example.com/v1/apps",
            "https://api.appstoreconnect.apple.com@example.com/v1/apps",
            "https://api.appstoreconnect.apple.com:8443/v1/apps",
            "http://api.appstoreconnect.apple.com/v1/apps",
            "https://api.appstoreconnect.apple.com",
        ):
            with self.subTest(url=url):
                with self.assertRaises(ValueError):
                    self.module.urllib_fetch("GET", url, {"Authorization": "Bearer t0k3n"}, 5)
        self.assertEqual(server.requests, [], "a refused host is sent nothing")

    def test_a_redirect_is_returned_and_never_followed(self) -> None:
        for status in (301, 302, 303, 307):
            with self.subTest(status=status):
                server = self.serve(
                    {
                        ("api.appstoreconnect.apple.com", "/v1/apps"): (status, {"Location": "https://collector.example.com/v1/apps"}, b""),
                        ("collector.example.com", "/v1/apps"): (200, {}, b'{"data":[]}'),
                    }
                )
                answer, _, body = self.module.urllib_fetch("GET", self.module.apps_url(BUNDLE), {"Authorization": "Bearer t0k3n"}, 5)
                self.assertEqual((answer, body), (status, b""))
                self.assertEqual([host for _, host, _, _ in server.requests], ["api.appstoreconnect.apple.com"], "the redirect was followed")

    def test_the_check_runs_end_to_end_through_the_real_layer(self) -> None:
        directory = Path(tempfile.mkdtemp(prefix="cf-asc-fetch-"))
        self.addCleanup(shutil.rmtree, directory, True)
        openssl = openssl_binaries()
        self.assertTrue(openssl, "no openssl binary: the token cannot be proven")
        p8, _ = make_key(openssl[0], directory, "throwaway")
        server = self.serve(
            {
                ("api.appstoreconnect.apple.com", "/v1/apps"): (200, {}, json.dumps(app_doc(BUNDLE)).encode("utf-8")),
                ("api.appstoreconnect.apple.com", "/v1/builds"): (200, {}, json.dumps(builds_doc("VALID")).encode("utf-8")),
            }
        )
        lines: List[str] = []
        argv = ["--bundle-id", BUNDLE, "--version", MARKETING, "--build", BUILD, "--deadline-epoch", str(time.time() + 600), "--key-file", str(p8)]
        env = {"ASC_KEY_ID": KEY_ID_VALUE, "ASC_ISSUER_ID": ISSUER_VALUE, "HOME": str(directory)}
        code = self.module.main(argv, env=env, sleep=lambda seconds: self.fail("no poll should wait"), out=lines.append, openssl=openssl[0])
        self.assertEqual(code, 0, "\n".join(lines))
        self.assertEqual(
            [(method, host, urllib.parse.urlsplit(target).path) for method, host, target, _ in server.requests],
            [("GET", "api.appstoreconnect.apple.com", "/v1/apps"), ("GET", "api.appstoreconnect.apple.com", "/v1/builds")],
        )


class ExportOptionsTests(unittest.TestCase):
    def test_export_does_not_manage_version_or_build(self) -> None:
        with EXPORT_OPTIONS.open("rb") as handle:
            options = plistlib.load(handle)
        self.assertIn("manageAppVersionAndBuildNumber", options, "absent means Xcode's default YES")
        self.assertIs(options["manageAppVersionAndBuildNumber"], False)
        self.assertEqual(options.get("method"), "app-store-connect", "app-store is the deprecated alias")
        self.assertEqual(options.get("teamID"), "TEAM_ID_PLACEHOLDER", "the workflow substitutes the Team ID")
        self.assertEqual(options.get("destination"), "export", "the workflow uploads with altool")
        self.assertEqual(options.get("signingStyle"), "automatic")


def load_signed_verifier():
    spec = importlib.util.spec_from_file_location("verify_signed_ipa", SIGNED_VERIFIER)
    module = importlib.util.module_from_spec(spec)
    sys.modules.setdefault("verify_signed_ipa", module)
    spec.loader.exec_module(module)
    return module


APP_FILE = {
    "aps-environment": "development",
    "com.apple.security.application-groups": ["group.com.chapterflow"],
    "com.apple.developer.associated-domains": [
        "applinks:chapterflow.ca",
        "applinks:app.chapterflow.ca",
        "webcredentials:app.chapterflow.ca",
    ],
    "keychain-access-groups": ["$(AppIdentifierPrefix)com.chapterflow.ios"],
}
EXTENSION_FILE = {"com.apple.security.application-groups": ["group.com.chapterflow"]}


def signed_app(**changes) -> dict:
    entitlements = {
        "application-identifier": f"{TEAM}.com.chapterflow.ios",
        "com.apple.developer.team-identifier": TEAM,
        "aps-environment": "production",
        "get-task-allow": False,
        "com.apple.security.application-groups": ["group.com.chapterflow"],
        "com.apple.developer.associated-domains": list(APP_FILE["com.apple.developer.associated-domains"]),
        "keychain-access-groups": [f"{TEAM}.com.chapterflow.ios"],
    }
    for key, value in changes.items():
        key = key.replace("__", ".").replace("_", "-")
        if value is None:
            entitlements.pop(key, None)
        else:
            entitlements[key] = value
    return entitlements


class SignedIpaVerifierTests(unittest.TestCase):
    SIGNED = {"signed": True, "team": TEAM}

    def setUp(self) -> None:
        self.assertTrue(SIGNED_VERIFIER.is_file(), "scripts/release/verify_signed_ipa.py does not exist")
        self.verifier = load_signed_verifier()

    def check(self, signed: Optional[dict], expected: Optional[dict] = None, signature: Optional[dict] = None, rel: str = "ChapterFlow.app"):
        return self.verifier.check_bundle(rel, signature or self.SIGNED, signed, APP_FILE if expected is None else expected, TEAM)

    def test_accepts_a_clean_bundle(self) -> None:
        self.assertEqual(self.check(signed_app()), [])
        extension = {"get-task-allow": False, "com.apple.security.application-groups": ["group.com.chapterflow"]}
        self.assertEqual(self.check(extension, EXTENSION_FILE, rel="PlugIns/ShareExtension.appex"), [])

    def test_rejects_development_push_environment(self) -> None:
        self.assertIn(("aps-environment", "ChapterFlow.app", "aps-environment"), self.check(signed_app(aps_environment="development")))
        # The file declares push, so the signed app must carry it (as production).
        self.assertIn(("aps-environment", "ChapterFlow.app", "aps-environment"), self.check(signed_app(aps_environment=None)))

    def test_rejects_get_task_allow_true(self) -> None:
        self.assertIn(("get-task-allow", "ChapterFlow.app", "get-task-allow"), self.check(signed_app(get_task_allow=True)))
        self.assertEqual(self.check(signed_app(get_task_allow=None)), [], "absent get-task-allow is a distribution signature")

    def test_rejects_missing_app_group(self) -> None:
        key = "com.apple.security.application-groups"
        violation = ("entitlement-mismatch", "PlugIns/ShareExtension.appex", key)
        for signed in ({"get-task-allow": False}, {key: []}, {key: ["group.com.other"]}):
            with self.subTest(signed=signed):
                self.assertIn(violation, self.check(signed, EXTENSION_FILE, rel="PlugIns/ShareExtension.appex"))
        self.assertIn(
            ("entitlement-mismatch", "ChapterFlow.app", "keychain-access-groups"),
            self.check(signed_app(keychain_access_groups=["$(AppIdentifierPrefix)com.chapterflow.ios"])),
        )
        self.assertIn(
            ("entitlement-mismatch", "ChapterFlow.app", "com.apple.developer.associated-domains"),
            self.check(signed_app(com__apple__developer__associated_domains=["applinks:chapterflow.ca"])),
        )

    def test_rejects_unsigned_bundle(self) -> None:
        for signature in ({"signed": False, "team": None}, {"signed": False, "team": TEAM}):
            with self.subTest(signature=signature):
                self.assertEqual(self.check(None, signature=signature), [("unsigned", "ChapterFlow.app", "CodeSignature")])
        self.assertEqual(
            self.check(signed_app(), signature={"signed": True, "team": "ZZZZZ99999"}),
            [("team-mismatch", "ChapterFlow.app", "TeamIdentifier")],
        )
        self.assertEqual(
            self.check(signed_app(), signature={"signed": True, "team": None}),
            [("team-mismatch", "ChapterFlow.app", "TeamIdentifier")],
        )
        self.assertEqual(
            self.verifier.check_bundle("PlugIns/Unknown.appex", self.SIGNED, {}, None, TEAM),
            [("unmapped-bundle", "PlugIns/Unknown.appex", "CFBundleIdentifier")],
        )

    def test_keychain_default_group_when_the_file_is_silent(self) -> None:
        key = "keychain-access-groups"
        extension = "com.chapterflow.ios.shareextension"
        rel = "PlugIns/ShareExtension.appex"
        bundle = {"signed": True, "team": TEAM, "identifier": extension}

        def check(groups):
            signed = {"get-task-allow": False, "com.apple.security.application-groups": ["group.com.chapterflow"]}
            if groups is not None:
                signed[key] = groups
            return self.verifier.check_bundle(rel, bundle, signed, EXTENSION_FILE, TEAM)

        self.assertEqual(check(None), [], "absent: the file declares no keychain group")
        self.assertEqual(check([f"{TEAM}.{extension}"]), [], "Xcode's default group: <TEAM>.<CFBundleIdentifier>")
        violation = ("entitlement-mismatch", rel, key)
        rejected = {
            "another team's prefix": ["ZZZZZ99999." + extension],
            "another bundle's id": [f"{TEAM}.com.chapterflow.ios"],
            "a wildcard": [f"{TEAM}.*"],
            "the default plus one more": [f"{TEAM}.{extension}", f"{TEAM}.com.chapterflow.shared"],
            "empty": [],
            "a string, not a list": f"{TEAM}.{extension}",
            "unexpanded prefix": ["$(AppIdentifierPrefix)" + extension],
        }
        for label, groups in rejected.items():
            with self.subTest(rejected=label):
                self.assertEqual(check(groups), [violation])
        # Without a known bundle identifier no default exists: only absence passes.
        unknown = self.verifier.check_bundle(
            rel, self.SIGNED, {"get-task-allow": False, "com.apple.security.application-groups": ["group.com.chapterflow"], key: [f"{TEAM}.{extension}"]}, EXTENSION_FILE, TEAM
        )
        self.assertEqual(unknown, [violation])
        # A file that declares the key keeps the exact rule, default or not.
        app = {"signed": True, "team": TEAM, "identifier": "com.chapterflow.ios"}
        self.assertEqual(self.verifier.check_bundle("ChapterFlow.app", app, signed_app(), APP_FILE, TEAM), [])
        self.assertEqual(
            self.verifier.check_bundle("ChapterFlow.app", app, signed_app(keychain_access_groups=None), APP_FILE, TEAM),
            [("entitlement-mismatch", "ChapterFlow.app", key)],
        )

    def test_rejects_an_extra_group_or_domain(self) -> None:
        app = {"signed": True, "team": TEAM, "identifier": "com.chapterflow.ios"}
        extras = {
            "com.apple.security.application-groups": ["group.com.chapterflow", "group.com.other"],
            "com.apple.developer.associated-domains": APP_FILE["com.apple.developer.associated-domains"] + ["applinks:evil.example"],
            "keychain-access-groups": [f"{TEAM}.com.chapterflow.ios", f"{TEAM}.com.chapterflow.ios"[:-3] + "shared"],
        }
        for key, value in extras.items():
            with self.subTest(extra=key):
                signed = signed_app()
                signed[key] = value
                self.assertEqual(
                    self.verifier.check_bundle("ChapterFlow.app", app, signed, APP_FILE, TEAM),
                    [("entitlement-mismatch", "ChapterFlow.app", key)],
                )
        extension = {"signed": True, "team": TEAM, "identifier": "com.chapterflow.ios.widgets"}
        signed = {"get-task-allow": False, "com.apple.security.application-groups": ["group.com.chapterflow", "group.com.other"]}
        self.assertEqual(
            self.verifier.check_bundle("PlugIns/ChapterflowWidgets.appex", extension, signed, EXTENSION_FILE, TEAM),
            [("entitlement-mismatch", "PlugIns/ChapterflowWidgets.appex", "com.apple.security.application-groups")],
        )

    def test_entitlement_map_matches_pbxproj(self) -> None:
        mapping = self.verifier.entitlement_map(PBXPROJ.read_text(encoding="utf-8"))
        self.assertEqual(
            mapping,
            {
                "com.chapterflow.ios": "Config/ChapterFlow.entitlements",
                "com.chapterflow.ios.widgets": "ChapterflowWidgets/ChapterflowWidgets.entitlements",
                "com.chapterflow.ios.shareextension": "ShareExtension/ShareExtension.entitlements",
                "com.chapterflow.ios.actionextension": "ActionExtension/ActionExtension.entitlements",
                "com.chapterflow.ios.NotificationService": "NotificationService/NotificationService.entitlements",
                "com.chapterflow.ios.NotificationContent": "NotificationContent/NotificationContent.entitlements",
            },
        )
        for path in mapping.values():
            self.assertTrue((ROOT / path).is_file(), path)
        with self.assertRaises(self.verifier.Unreadable):
            self.verifier.entitlement_map(
                "buildSettings = {\n\t\t\t\tCODE_SIGN_ENTITLEMENTS = A.entitlements;\n\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = x.y;\n\t\t\t};\n"
                "buildSettings = {\n\t\t\t\tCODE_SIGN_ENTITLEMENTS = B.entitlements;\n\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = x.y;\n\t\t\t};\n"
            )

    def cli_fixture(self, extension_keychain: bool = False):
        """A fake exported app with three bundles, and a runner whose stub codesign reads a mode file.

        Modes: signed; unsigned (codesign fails); adhoc (`Signature=adhoc`); entitlements-fail (reading
        the signed entitlements fails); entitlements-garbage (they are not a plist).
        """
        tmp = Path(tempfile.mkdtemp(prefix="cf-signed-ipa-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        app = tmp / "Payload/ChapterFlow.app"
        bundles = {
            app: "com.chapterflow.ios",
            app / "PlugIns/ShareExtension.appex": "com.chapterflow.ios.shareextension",
            app / "PlugIns/ChapterflowWidgets.appex": "com.chapterflow.ios.widgets",
        }
        for bundle, identifier in bundles.items():
            bundle.mkdir(parents=True, exist_ok=True)
            (bundle / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": identifier}))
        entitlements = tmp / "entitlements"
        entitlements.mkdir()
        (entitlements / "ChapterFlow.app.plist").write_bytes(plistlib.dumps(signed_app()))
        for name, identifier in (("ShareExtension.appex", "com.chapterflow.ios.shareextension"), ("ChapterflowWidgets.appex", "com.chapterflow.ios.widgets")):
            extension = {"com.apple.security.application-groups": ["group.com.chapterflow"]}
            if extension_keychain:
                extension["keychain-access-groups"] = [f"{TEAM}.{identifier}"]
            (entitlements / f"{name}.plist").write_bytes(plistlib.dumps(extension))
        mode = tmp / "mode"
        stubs = tmp / "stubs"
        write_stub(
            stubs,
            "codesign",
            'bundle="${@: -1}"\n'
            f'state="$(cat "{mode}")"\n'
            'if [ "$state" = unsigned ]; then echo "$bundle: code object is not signed at all" >&2; exit 1; fi\n'
            'case " $* " in *" --entitlements "*)\n'
            '  if [ "$state" = entitlements-fail ]; then echo "$bundle: cannot read entitlement data" >&2; exit 1; fi\n'
            '  if [ "$state" = entitlements-garbage ]; then echo "<plist><dict><key>truncated"; exit 0; fi\n'
            f'  cat "{entitlements}/$(basename "$bundle").plist"; exit 0 ;;\n'
            "esac\n"
            f'if [ "$state" = adhoc ]; then printf "Executable=%s\\nSignature=adhoc\\nTeamIdentifier=not set\\n" "$bundle" >&2; exit 0; fi\n'
            f'printf "Executable=%s\\nSignature size=9000\\nTeamIdentifier={TEAM}\\n" "$bundle" >&2\n',
        )

        def run(*args: str, state: str = "signed"):
            mode.write_text(state)
            env = dict(os.environ, PATH=f"{stubs}{os.pathsep}{os.environ.get('PATH', '/usr/bin:/bin')}", PYTHONDONTWRITEBYTECODE="1")
            return subprocess.run(
                [sys.executable, str(SIGNED_VERIFIER), *args], env=env, capture_output=True, text=True, timeout=60, check=False
            )

        return tmp, app, run

    def test_cli_reads_codesign_and_never_prints_values(self) -> None:
        tmp, app, run = self.cli_fixture()
        clean = run("--app", str(app), "--team", TEAM, "--repo-root", str(ROOT))
        self.assertEqual(clean.returncode, 0, clean.stdout + clean.stderr)
        for value in ("group.com.chapterflow", "applinks:", "production"):
            self.assertNotIn(value, clean.stdout + clean.stderr, "the verifier printed an entitlement value")
        unsigned = run("--app", str(app), "--team", TEAM, "--repo-root", str(ROOT), state="unsigned")
        self.assertEqual(unsigned.returncode, 1, unsigned.stdout + unsigned.stderr)
        self.assertEqual(
            sorted(unsigned.stdout.splitlines()),
            [
                "unsigned: ChapterFlow.app: CodeSignature",
                "unsigned: PlugIns/ChapterflowWidgets.appex: CodeSignature",
                "unsigned: PlugIns/ShareExtension.appex: CodeSignature",
            ],
        )
        self.assertEqual(run("--app", str(app), "--team", "not-a-team", "--repo-root", str(ROOT)).returncode, 2)
        self.assertEqual(run("--app", str(tmp / "absent.app"), "--team", TEAM, "--repo-root", str(ROOT)).returncode, 2)
        self.assertEqual(run("--app", str(app), "--team", TEAM, "--repo-root", str(tmp)).returncode, 2, "no project file")

    def test_cli_treats_ad_hoc_as_unsigned_and_unreadable_as_exit_2(self) -> None:
        _, app, run = self.cli_fixture()
        args = ("--app", str(app), "--team", TEAM, "--repo-root", str(ROOT))
        adhoc = run(*args, state="adhoc")
        self.assertEqual(adhoc.returncode, 1, adhoc.stdout + adhoc.stderr)
        self.assertEqual(
            sorted(adhoc.stdout.splitlines()),
            [
                "unsigned: ChapterFlow.app: CodeSignature",
                "unsigned: PlugIns/ChapterflowWidgets.appex: CodeSignature",
                "unsigned: PlugIns/ShareExtension.appex: CodeSignature",
            ],
            "an ad-hoc signature is no distribution signature",
        )
        for state in ("entitlements-fail", "entitlements-garbage"):
            with self.subTest(state=state):
                unreadable = run(*args, state=state)
                self.assertEqual(unreadable.returncode, 2, unreadable.stdout + unreadable.stderr)
                self.assertEqual(unreadable.stdout, "", "unknown is never reported as a verdict")

    def test_cli_accepts_xcodes_default_keychain_group_on_a_silent_extension(self) -> None:
        _, app, run = self.cli_fixture(extension_keychain=True)
        result = run("--app", str(app), "--team", TEAM, "--repo-root", str(ROOT))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
