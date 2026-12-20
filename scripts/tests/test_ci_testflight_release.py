#!/usr/bin/env python3
"""W8-TESTFLIGHT T1-T6: the TestFlight job in release.yml.

T1  one named, non-beta Xcode install, and the archive's DTXcodeBuild has no beta suffix.
T2  ExportOptions.plist does not manage the version or build; export yields exactly one .ipa, and the
    archive verifier re-runs on the app inside it.
T3  scripts/release/verify_signed_ipa.py reads the signed entitlements of the exported app and every
    extension before upload.
T4  the upload uses the documented altool flags, logs the delivery UUID, and the job fails unless
    the last processing state App Store Connect reports for the delivery is a completed one. Every
    exit after the upload says the build may already be in App Store Connect.
T5  release runs are serialized and never cancelled.
T6  `xcrun altool --validate-app` runs on the exported IPA before the upload.
Plus the lane's hardening: a read-only token, no persisted checkout credentials, actions pinned by
commit SHA, and a cleanup that deletes the key and certificate files.

The workflow is read with PyYAML when it imports, else with the text parser of
test_ci_release_lane.py. Step order is asserted by index within the `testflight` job. Behaviour tests
run a step's own `run:` text the way GitHub runs a `run:` with no `shell:` key (`bash -e`), with
recording stubs on PATH; nothing talks to Apple. The altool fixtures are built from altool's own
format strings.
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

# altool's own output formats, as `strings -a` reads them from Xcode 26.6's ContentDelivery framework
# (altool 26.40.1). `%@` is filled in by the fixtures; the frames and the right-aligned keys are Apple's.
APPLE_UPLOAD = (
    "==========================================",
    "UPLOAD SUCCEEDED with %@",
    "Delivery UUID: %@",
    "Transferred %@ bytes in %@",
    "==========================================",
)
APPLE_BANNER = (
    "==================================",
    "DeliveryID '%@' Processing State: %@",
    "==================================",
)
APPLE_DETAIL = (
    "    isOnAppStoreConnect: %@",
    "                version: %@",
    "           uploadedDate: %@",
    "         expirationDate: %@",
    "                expired: %@",
    "        processingState: %@",
    "      buildAudienceType: %@",
    "usesNonExemptEncryption: %@",
    "         appStoreStatus: %@",
    "         deviceFamilies: [%@]",
    "        betaReviewState: %@",
    "          submittedDate: %@",
    "     internalBuildState: %@",
    "     externalBuildState: %@",
    "          appStoreState: %@",
    "            releaseType: %@",
    "            createdDate: %@",
)
APPLE_WAITING = "Waiting for package to begin processing\u2026"
APPLE_PROCESSING = "Uploaded package is processing."


def apple(fmt: str, *values: str) -> str:
    parts = fmt.split("%@")
    assert len(parts) == len(values) + 1, (fmt, values)
    return "".join(part + value for part, value in zip(parts, values)) + parts[-1]


def upload_output(delivery: str = UUID) -> str:
    frame, succeeded, uuid, transferred, _ = APPLE_UPLOAD
    return "\n".join((frame, apple(succeeded, "no errors"), apple(uuid, delivery), apple(transferred, "48213", "3.1s"), frame)) + "\n"


def banner(state: str, delivery: str = UUID) -> str:
    return "\n".join((APPLE_BANNER[0], apple(APPLE_BANNER[1], delivery, state), APPLE_BANNER[2])) + "\n"


def detail(**states: str) -> str:
    values = {
        "isOnAppStoreConnect": "true",
        "version": "4242",
        "uploadedDate": "2027-01-15T10:00:00Z",
        "expirationDate": "2027-04-15T10:00:00Z",
        "expired": "false",
        "buildAudienceType": "APP_STORE_ELIGIBLE",
        "usesNonExemptEncryption": "false",
        "appStoreStatus": "NOT_SUBMITTED",
        "deviceFamilies": "IPHONE, IPAD",
        "submittedDate": "",
        "processingState": "VALID",
        "betaReviewState": "APPROVED",
        "internalBuildState": "IN_BETA_TESTING",
        "externalBuildState": "READY_FOR_BETA_SUBMISSION",
        "appStoreState": "PREPARE_FOR_SUBMISSION",
        "releaseType": "",
        "createdDate": "2027-01-15T10:00:00Z",
    }
    values.update(states)
    return "\n".join(apple(fmt, values[fmt.split(":", 1)[0].strip()]) for fmt in APPLE_DETAIL) + "\n"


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

    def run_step(self, step: Step, env: Dict[str, str], stubs: Optional[Path] = None, cwd: Optional[Path] = None):
        script = self.tmp / f"step-{step.index}-{len(list(self.tmp.iterdir()))}.sh"
        script.write_text(step.run)
        path = "/usr/bin:/bin:/usr/sbin:/sbin"
        if stubs is not None:
            path = f"{stubs}{os.pathsep}{path}"
        return subprocess.run(
            # What GitHub runs for a `run:` with no `shell:` key on macOS and Linux: `bash -e {0}`.
            # No pipefail here: a step that needs it sets it itself.
            ["bash", "-e", str(script)],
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

        good_upload = upload_output()
        processed = banner("VALID")
        result, log = attempt(good_upload, processed)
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
        self.assertNotIn("::error::", result.stdout + result.stderr)

        result, log = attempt(upload_output(UUID.upper()), processed)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(shlex.split(log[1])[shlex.split(log[1]).index("--delivery-id") + 1], UUID)

        # Only the delivery's processing state decides, and only its last report: the banner
        # "DeliveryID '<id>' Processing State: <STATE>" or the detail line "processingState: <STATE>".
        passes = {
            "completed alone": banner("VALID"),
            "processing, then completed": banner("PROCESSING") + banner("PROCESSING") + banner("VALID"),
            "poll messages, then completed": f"{APPLE_WAITING}\n{APPLE_PROCESSING}\n{APPLE_PROCESSING}\n" + banner("VALID"),
            "detail block: other states never decide": banner("PROCESSING")
            + detail(processingState="VALID", internalBuildState="PROCESSING", betaReviewState="WAITING_FOR_REVIEW"),
        }
        for label, status_out in passes.items():
            with self.subTest(passes=label):
                result, log = attempt(good_upload, status_out)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(len(log), 2, log)
                self.assertNotIn("::error::", result.stdout + result.stderr)

        failures = {
            "upload exits non-zero": (good_upload, processed, 1, 0, 1),
            "no delivery UUID": (upload_output().replace(f"Delivery UUID: {UUID}\n", ""), processed, 0, 0, 1),
            "a UUID on no delivery line": (f"Request {UUID} accepted.\n", processed, 0, 0, 1),
            "two delivery UUIDs": (good_upload + "Delivery UUID: 99999999-5f60-4a7b-8c9d-0e1f2a3b4c5d\n", processed, 0, 0, 1),
            "build-status exits non-zero": (good_upload, processed, 0, 1, 2),
            "last state processing": (good_upload, banner("VALID") + banner("PROCESSING"), 0, 0, 2),
            "still processing after polls": (good_upload, f"{APPLE_WAITING}\n" + banner("PROCESSING"), 0, 0, 2),
            "failed": (good_upload, banner("PROCESSING") + banner("FAILED"), 0, 0, 2),
            "invalid": (good_upload, detail(processingState="INVALID", internalBuildState="VALID"), 0, 0, 2),
            "completed early, failed last": (good_upload, banner("VALID") + banner("FAILED"), 0, 0, 2),
            "completed banner, detail still processing": (
                good_upload,
                banner("VALID") + detail(processingState="PROCESSING", internalBuildState="VALID", betaReviewState="APPROVED"),
                0,
                0,
                2,
            ),
            "not on the allowlist": (good_upload, banner("VALID_BINARY"), 0, 0, 2),
            "last state empty": (good_upload, banner("VALID") + detail(processingState=""), 0, 0, 2),
            "no state line": (good_upload, f"{APPLE_WAITING}\n{APPLE_PROCESSING}\n", 0, 0, 2),
            "other fields only": (good_upload, "     internalBuildState: VALID\n          appStoreState: READY_FOR_SALE\n", 0, 0, 2),
            "empty status": (good_upload, "", 0, 0, 2),
        }
        for label, (upload_out, status_out, upload_code, status_code, expected_calls) in failures.items():
            with self.subTest(fails=label):
                result, log = attempt(upload_out, status_out, upload_code, status_code)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(len(log), expected_calls, log)
                errors = [line for line in result.stdout.splitlines() if line.startswith("::error::")]
                self.assertTrue(errors, result.stdout + result.stderr)
                if upload_code == 0:
                    # The upload was accepted: the build may be in App Store Connect already.
                    self.assertTrue(
                        any(all(phrase in line for phrase in RECOVERY) for line in errors),
                        f"no recovery line after an accepted upload: {errors}",
                    )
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
        self.assertIn("Read App Store Connect first", doc.split("### Build number", 1)[1].split("### Post-upload steps", 1)[0])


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
