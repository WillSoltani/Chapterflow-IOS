#!/usr/bin/env python3
"""W8-TESTFLIGHT T1-T6: the TestFlight job in release.yml.

T1  one named, non-beta Xcode install, and the archive's DTXcodeBuild has no beta suffix.
T2  ExportOptions.plist does not manage the version or build; export yields exactly one .ipa, and the
    archive verifier re-runs on the app inside it.
T3  scripts/release/verify_signed_ipa.py reads the signed entitlements of the exported app and every
    extension before upload.
T4  the upload uses the documented altool flags, logs the delivery UUID, and the job fails unless
    App Store Connect reports the build processed.
T5  release runs are serialized and never cancelled.
T6  `xcrun altool --validate-app` runs on the exported IPA before the upload.

The workflow is read with PyYAML when it imports, else with the text parser of
test_ci_release_lane.py. Step order is asserted by index within the `testflight` job. Behaviour tests
run a step's own `run:` text under bash with recording stubs on PATH; nothing talks to Apple.
"""
from __future__ import annotations

import importlib.util
import os
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from typing import Callable, Dict, List, Optional

try:
    import yaml
except ImportError:  # the text parser below is the fallback
    yaml = None

ROOT = Path(__file__).resolve().parents[2]
RELEASE_WORKFLOW = ROOT / ".github/workflows/release.yml"
EXPORT_OPTIONS = ROOT / "Config/ExportOptions.plist"
SIGNED_VERIFIER = ROOT / "scripts/release/verify_signed_ipa.py"
PBXPROJ = ROOT / "ChapterFlow.xcodeproj/project.pbxproj"
JOB = "testflight"
RELEASE_XCODE = "/Applications/Xcode_26.6.app"
ARCHIVE_VERIFIER = "scripts/release/verify_release_archive.py"
EXPRESSION = re.compile(r"\$\{\{\s*(.*?)\s*\}\}")
MASKS = ("|| true", "|| :", "|| exit 0", "set +e")
TEAM = "ABCDE12345"
UUID = "1b2c3d4e-5f60-4a7b-8c9d-0e1f2a3b4c5d"


class Step:
    def __init__(self, index: int, name: str, run: str, env: Dict[str, str], keys: Dict[str, str]) -> None:
        self.index, self.name, self.run, self.env, self.keys = index, name, run, env, keys

    def __repr__(self) -> str:
        return f"<step {self.index} {self.name!r}>"


def _scalar(value) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    return "" if value is None else str(value)


def load_workflow():
    """(source, top-level keys as {name: {key: str}}, steps of the testflight job)."""
    source = RELEASE_WORKFLOW.read_text(encoding="utf-8")
    if yaml is not None:
        document = yaml.safe_load(source)
        top = {
            name: ({key: _scalar(value) for key, value in block.items()} if isinstance(block, dict) else {"": _scalar(block)})
            for name, block in document.items()
            if isinstance(name, str)
        }
        steps = []
        for index, raw in enumerate(document["jobs"][JOB]["steps"]):
            keys = {key: _scalar(value) for key, value in raw.items() if key not in ("env", "with")}
            env = {key: _scalar(value) for key, value in (raw.get("env") or {}).items()}
            steps.append(Step(index, _scalar(raw.get("name")), _scalar(raw.get("run")), env, keys))
        return source, top, steps
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from test_ci_release_lane import ReleaseWorkflow  # noqa: E402

    workflow = ReleaseWorkflow(RELEASE_WORKFLOW)
    top: Dict[str, Dict[str, str]] = {}
    for match in re.finditer(r"(?m)^([A-Za-z][A-Za-z0-9_-]*):[ \t]*(.*)\n((?:  .*\n|\s*\n)*)", source):
        block = {m.group(1): m.group(2).strip().strip("'\"") for m in re.finditer(r"(?m)^  ([A-Za-z][A-Za-z0-9_-]*):[ \t]*(.*)$", match.group(3))}
        top[match.group(1)] = block or {"": match.group(2).strip()}
    steps = [Step(s.index, s.name, s.run, dict(s.env), dict(s.keys)) for s in workflow.steps.get(JOB, [])]
    return source, top, steps


def write_stub(directory: Path, name: str, body: str) -> Path:
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / name
    path.write_text("#!/bin/bash\n" + body)
    path.chmod(0o755)
    return path


class WorkflowCase(unittest.TestCase):
    def setUp(self) -> None:
        self.source, self.top, self.steps = load_workflow()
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

    def run_step(self, step: Step, env: Dict[str, str], stubs: Optional[Path] = None, cwd: Optional[Path] = None):
        script = self.tmp / f"step-{step.index}-{len(list(self.tmp.iterdir()))}.sh"
        script.write_text(step.run)
        path = "/usr/bin:/bin:/usr/sbin:/sbin"
        if stubs is not None:
            path = f"{stubs}{os.pathsep}{path}"
        return subprocess.run(
            # GitHub's default shell for run: on macOS and Linux.
            ["bash", "--noprofile", "--norc", "-eo", "pipefail", str(script)],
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
            verdict.write_text(str(code))
            env = {
                "RUNNER_TEMP": str(runner),
                "GITHUB_OUTPUT": str(output),
                version: "9.8.7",
                build: "4242",
                verifier_var: str(stub),
            }
            result = self.run_step(ipa, env)
            return result, runner, output.read_text(), calls.read_text()

        for count in (0, 2):
            with self.subTest(ipas=count):
                result, _, output, log = export_dir(count)
                self.assertNotEqual(result.returncode, 0, f"{count} .ipa files must fail the job")
                self.assertEqual(log, "", "the verifier must not run on an ambiguous export")
                self.assertNotIn("path=", output)

        result, runner, output, log = export_dir(1)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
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

    # -- T4 -------------------------------------------------------------
    def test_upload_fails_unless_processing_is_confirmed(self) -> None:
        upload = self.upload()
        self.assert_fail_closed(upload)
        for old in ("--apiKey", "--apiIssuer"):
            self.assertNotIn(old, self.source, f"{old} is not in altool 26.40.1's --help")
        for flag in ("--api-key", "--api-issuer", "--build-status", "--delivery-id", "--wait"):
            self.assertIn(flag, upload.run)
        timeout = upload.keys.get("timeout-minutes", "")
        self.assertRegex(timeout, r"^[1-9][0-9]*$", "the processing wait runs under a step timeout")
        self.assertLessEqual(int(timeout), 120)
        key = self.env_var_with_value(upload, "${{ secrets.ASC_KEY_ID }}")
        issuer = self.env_var_with_value(upload, "${{ secrets.ASC_ISSUER_ID }}")
        ipa_var = self.env_var_with_value(upload, f"${{{{ steps.{self.ipa_check().keys.get('id')}.outputs.path }}}}")

        stubs = self.tmp / "stubs"
        calls = self.tmp / "xcrun-calls.log"
        state = self.tmp / "xcrun-state"
        state.mkdir()
        write_stub(
            stubs,
            "xcrun",
            f'echo "xcrun $*" >> "{calls}"\n'
            'case " $* " in\n'
            f'  *" --upload-app "*) cat "{state}/upload.out"; exit "$(cat "{state}/upload.exit")" ;;\n'
            f'  *" --build-status "*) cat "{state}/status.out"; exit "$(cat "{state}/status.exit")" ;;\n'
            "esac\n"
            "exit 64\n",
        )

        def attempt(upload_out: str, status_out: str, upload_code: int = 0, status_code: int = 0):
            for name, value in (
                ("upload.out", upload_out),
                ("upload.exit", str(upload_code)),
                ("status.out", status_out),
                ("status.exit", str(status_code)),
            ):
                (state / name).write_text(value)
            calls.write_text("")
            runner = Path(tempfile.mkdtemp(dir=self.tmp))
            self.ipa_path = runner / "ChapterFlow.ipa"
            env = {"RUNNER_TEMP": str(runner), key: "SYNTHKEY01", issuer: "synthetic-issuer-q7z", ipa_var: str(self.ipa_path)}
            result = self.run_step(upload, env, stubs)
            return result, calls.read_text().splitlines()

        good_upload = f"No errors uploading 'ChapterFlow.ipa'.\nDelivery UUID: {UUID}\n"
        good_status = "Build status: PROCESSED\nProcessing completed.\n"
        result, log = attempt(good_upload, good_status)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(UUID, result.stdout, "the delivery UUID is logged")
        self.assertEqual(len(log), 2, log)
        upload_args = shlex.split(log[0])
        self.assertEqual(upload_args[:3], ["xcrun", "altool", "--upload-app"])
        self.assertEqual(upload_args[upload_args.index("-f") + 1], str(self.ipa_path))
        self.assertEqual(upload_args[upload_args.index("--api-key") + 1], "SYNTHKEY01")
        self.assertEqual(upload_args[upload_args.index("--api-issuer") + 1], "synthetic-issuer-q7z")
        status_args = shlex.split(log[1])
        self.assertEqual(status_args[:3], ["xcrun", "altool", "--build-status"])
        self.assertEqual(status_args[status_args.index("--delivery-id") + 1], UUID)
        self.assertIn("--wait", status_args)
        self.assertEqual(status_args[status_args.index("--api-key") + 1], "SYNTHKEY01")

        json_upload = '{\n  "delivery-uuid" : "%s",\n  "success" : true\n}\n' % UUID.upper()
        json_status = '{\n  "processingState" : "VALID"\n}\n'
        result, log = attempt(json_upload, json_status)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(shlex.split(log[1])[shlex.split(log[1]).index("--delivery-id") + 1].lower(), UUID)

        failures = {
            "upload exits non-zero": (good_upload, good_status, 1, 0, 1),
            "no delivery UUID": ("No errors uploading 'ChapterFlow.ipa'.\n", good_status, 0, 0, 1),
            "a UUID on no delivery line": (f"Request {UUID} accepted.\n", good_status, 0, 0, 1),
            "two delivery UUIDs": (good_upload + "Delivery UUID: 99999999-5f60-4a7b-8c9d-0e1f2a3b4c5d\n", good_status, 0, 0, 1),
            "build-status exits non-zero": (good_upload, good_status, 0, 1, 2),
            "still processing": (good_upload, "Build status: PROCESSING\n", 0, 0, 2),
            "processing failed": (good_upload, "Processing failed.\nBuild status: FAILED\n", 0, 0, 2),
            "invalid build": (good_upload, '{"processingState" : "INVALID"}\n', 0, 0, 2),
            "completed and invalid": (good_upload, "Processing completed.\nprocessingState: INVALID_BINARY\n", 0, 0, 2),
            "unparseable status": (good_upload, "OK\n", 0, 0, 2),
            "empty status": (good_upload, "", 0, 0, 2),
        }
        for label, (upload_out, status_out, upload_code, status_code, expected_calls) in failures.items():
            with self.subTest(case=label):
                result, log = attempt(upload_out, status_out, upload_code, status_code)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(len(log), expected_calls, log)
                self.assertIn("::error::", result.stdout + result.stderr)
        self.assertNotIn("synthetic-issuer-q7z", result.stdout + result.stderr)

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

    def test_cli_reads_codesign_and_never_prints_values(self) -> None:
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
        for name in ("ShareExtension.appex", "ChapterflowWidgets.appex"):
            (entitlements / f"{name}.plist").write_bytes(plistlib.dumps({"com.apple.security.application-groups": ["group.com.chapterflow"]}))
        mode = tmp / "mode"
        stubs = tmp / "stubs"
        write_stub(
            stubs,
            "codesign",
            'bundle="${@: -1}"\n'
            f'if [ "$(cat "{mode}")" = unsigned ]; then echo "$bundle: code object is not signed at all" >&2; exit 1; fi\n'
            f'case " $* " in *" --entitlements "*) cat "{entitlements}/$(basename "$bundle").plist"; exit 0 ;; esac\n'
            f'printf "Executable=%s\\nSignature size=9000\\nTeamIdentifier={TEAM}\\n" "$bundle" >&2\n',
        )

        def run(*args: str, state: str = "signed"):
            mode.write_text(state)
            env = dict(os.environ, PATH=f"{stubs}{os.pathsep}{os.environ.get('PATH', '/usr/bin:/bin')}", PYTHONDONTWRITEBYTECODE="1")
            return subprocess.run(
                [sys.executable, str(SIGNED_VERIFIER), *args], env=env, capture_output=True, text=True, timeout=60, check=False
            )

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


if __name__ == "__main__":
    unittest.main()
