#!/usr/bin/env python3
"""Every guard script and every Python test module runs somewhere, or says why not.

Two exhaustiveness claims, each checked by enumerating the files rather than by
a hand-kept list:

* every `scripts/*.sh` is invoked by a step of a workflow that runs on pull
  requests or on a schedule, or is listed in `scripts/ci/guard-inventory.json`
  (manual-only, with a reason and an owner);
* every `test_*.py` under `scripts/` runs in a step of a pull-request-triggered
  workflow.

The workflows are read with the same plain-text approach as
`test_ci_workflow.py` (no YAML library): the files are hand-written with a fixed
two-space layout, and a step is the block from one `      - name:` to the next.
"""

from __future__ import annotations

import fnmatch
import json
import re
import shlex
import unittest
from dataclasses import dataclass, field
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github/workflows"
INVENTORY_PATH = ROOT / "scripts/ci/guard-inventory.json"
REQUIRED_WORKFLOW = ".github/workflows/pr-v2.yml"

# Source ratchets that must run on every plan, in a job the planner cannot skip.
CHEAP_RATCHETS = (
    "scripts/concurrency-ratchet.sh",
    "scripts/design-lint.sh",
    "scripts/accessibility-custom-actions.sh",
)
# Build-backed guards that run in the scheduled job (see pr-v2.yml).
SCHEDULED_GUARDS = (
    "scripts/perf-budget.sh",
    "scripts/l10n-verify.sh",
    "scripts/xcui-concurrency-ratchet.sh",
    "scripts/release-package-warnings.sh",
)
SCHEDULED_JOB_CONDITION = (
    "${{ github.event_name == 'schedule' || "
    "(github.event_name == 'workflow_dispatch' && inputs.mode == 'full') }}"
)
DISCOVERY_COMMAND = "python3 -m unittest discover -s scripts/tests -p 'test_*.py' -v"
# The names a module added tomorrow could take; discovery must reach them too.
PROBE_MODULE = "test_future_module.py"


@dataclass
class Step:
    name: str
    body: str
    condition: str | None
    run: str


@dataclass
class Job:
    job_id: str
    header: str
    steps: list[Step] = field(default_factory=list)


@dataclass
class Workflow:
    path: str
    triggers: str
    jobs: dict[str, Job]

    @property
    def on_pull_request(self) -> bool:
        return re.search(r"(?m)^  pull_request:", self.triggers) is not None

    @property
    def on_schedule(self) -> bool:
        return re.search(r"(?m)^  schedule:", self.triggers) is not None

    def pull_request_paths(self) -> list[str] | None:
        section = self.triggers.split("  pull_request:\n", 1)
        if len(section) != 2:
            return None
        block = []
        for line in section[1].splitlines():
            if line and not line.startswith("    "):
                break
            block.append(line)
        text = "\n".join(block)
        if "    paths:\n" not in text:
            return None
        paths = []
        for line in text.split("    paths:\n", 1)[1].splitlines():
            match = re.match(r'^      - "?([^"]+)"?$', line)
            if not match:
                break
            paths.append(match.group(1))
        return paths


def _run_text(body: str) -> str:
    """The shell text of a step's `run:` key, comment lines removed."""

    lines = body.splitlines()
    for index, line in enumerate(lines):
        match = re.match(r"^        run: ?(.*)$", line)
        if not match:
            continue
        value = match.group(1).strip()
        if value not in {"|", ">", "|-", ">-"}:
            return value
        block = []
        for follow in lines[index + 1 :]:
            if follow.strip() and not follow.startswith("          "):
                break
            block.append(follow)
        return "\n".join(
            line for line in block if not line.strip().startswith("#")
        )
    return ""


def parse_workflow(path: Path) -> Workflow:
    source = path.read_text(encoding="utf-8")
    triggers = source.split("\non:\n", 1)[1].split("\njobs:\n", 1)[0]
    jobs_text = source.split("\njobs:\n", 1)[1]
    jobs: dict[str, Job] = {}
    for chunk in re.split(r"(?m)^(?=  [A-Za-z0-9_-]+:\s*$)", jobs_text):
        match = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", chunk.splitlines()[0] if chunk else "")
        if not match:
            continue
        job_id = match.group(1)
        parts = re.split(r"(?m)^(?=      - name: )", chunk)
        job = Job(job_id=job_id, header=parts[0])
        for part in parts[1:]:
            name = part.splitlines()[0].removeprefix("      - name: ").strip()
            conditions = [
                line.removeprefix("        if:").strip()
                for line in part.splitlines()
                if line.startswith("        if:")
            ]
            job.steps.append(
                Step(
                    name=name,
                    body=part,
                    condition=conditions[0] if conditions else None,
                    run=_run_text(part),
                )
            )
        jobs[job_id] = job
    return Workflow(
        path=str(path.relative_to(ROOT)), triggers=triggers, jobs=jobs
    )


def workflows() -> list[Workflow]:
    return [parse_workflow(path) for path in sorted(WORKFLOWS.glob("*.yml"))]


# A shell control operator after an invocation can mask its exit status
# (`|| true`, `| tee`, `&`, `; true`) or add a later command whose status
# replaces it (`&& ...`). A line with one after the invocation does not count
# as running the script or module.
CONTROL_OPERATOR = re.compile(r"^(?:\|\|?|&&?|;;?)|[;&|]$")
# Tokens that may precede a script path when the line runs it.
INVOKING_PREFIXES = {"bash", "sh", "&&", ";", "then", "do"}
# `unittest discover` options that neither narrow nor mask the run.
DISCOVER_OPTIONS_WITH_VALUE = {"-s", "-p", "-t"}
DISCOVER_FLAGS = {"-v"}


def _logical_lines(run: str) -> list[str]:
    """Run-block lines, with backslash continuations joined."""

    lines: list[str] = []
    current = ""
    for line in run.splitlines():
        if line.rstrip().endswith("\\"):
            current += line.rstrip()[:-1] + " "
            continue
        lines.append(current + line)
        current = ""
    if current:
        lines.append(current)
    return lines


def _tokens(line: str) -> list[str]:
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        return []
    try:
        return shlex.split(stripped, comments=True)
    except ValueError:
        return stripped.split()


def _control_after(tokens: list[str], index: int) -> bool:
    return any(CONTROL_OPERATOR.search(token) for token in tokens[index + 1 :])


def invokes_script(run: str, script: str) -> bool:
    """Whether a run block executes `script` as a command (not only names it),
    with nothing after it on the line that could mask its exit status."""

    for line in _logical_lines(run):
        tokens = _tokens(line)
        for index, token in enumerate(tokens):
            if token not in {script, f"./{script}"}:
                continue
            previous = tokens[index - 1] if index else ""
            if (
                index == 0
                or previous in INVOKING_PREFIXES
                or re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=\S*", previous)
            ) and not _control_after(tokens, index):
                return True
    return False


def script_invocations(
    script: str, candidates: list[Workflow]
) -> list[tuple[Workflow, Job, Step]]:
    found = []
    for workflow in candidates:
        for job in workflow.jobs.values():
            for step in job.steps:
                if invokes_script(step.run, script):
                    found.append((workflow, job, step))
    return found


def guard_scripts() -> list[str]:
    return sorted(
        path.relative_to(ROOT).as_posix() for path in (ROOT / "scripts").glob("*.sh")
    )


def python_test_modules() -> list[str]:
    return sorted(
        path.relative_to(ROOT).as_posix()
        for path in (ROOT / "scripts").rglob("test_*.py")
        if "__pycache__" not in path.parts
    )


def _discover_options(options: list[str]) -> dict[str, str] | None:
    """The `-s`/`-p`/`-t` values of a `unittest discover` call, or None when
    it carries anything else (a `-k` filter, a positional pattern, ...)."""

    values: dict[str, str] = {}
    index = 0
    while index < len(options):
        option = options[index]
        if option in DISCOVER_FLAGS:
            index += 1
        elif option in DISCOVER_OPTIONS_WITH_VALUE and index + 1 < len(options):
            values[option] = options[index + 1]
            index += 2
        else:
            return None
    return values


def runs_python_module(run: str, module: str) -> bool:
    """A step runs `module` by path with no argument after it, or through
    `unittest discover` over its directory with a pattern that matches its
    file name and no option that narrows the run; in both cases with nothing
    after the command that could mask its exit status."""

    parent = str(Path(module).parent)
    name = Path(module).name
    for line in _logical_lines(run):
        tokens = _tokens(line)
        if "python3" not in tokens:
            continue
        at = tokens.index("python3")
        if _control_after(tokens, at):
            continue
        rest = tokens[at + 1 :]
        if rest == [module]:
            return True
        if rest[:3] == ["-m", "unittest", "discover"]:
            options = _discover_options(rest[3:])
            if options is None:
                continue
            start = options.get("-s", ".")
            pattern = options.get("-p", "test*.py")
            if start.rstrip("/") == parent and fnmatch.fnmatchcase(name, pattern):
                return True
    return False


def path_filter_matches(paths: list[str] | None, module: str) -> bool:
    if paths is None:
        return True
    return any(fnmatch.fnmatchcase(module, pattern) for pattern in paths)


def module_steps_on_pull_requests(
    module: str, candidates: list[Workflow]
) -> list[tuple[Workflow, Job, int]]:
    """Every (workflow, job, step index) of a pull-request workflow that runs
    `module`, whether or not that step can actually run."""

    found = []
    for workflow in candidates:
        if not workflow.on_pull_request:
            continue
        if not path_filter_matches(workflow.pull_request_paths(), module):
            continue
        for job in workflow.jobs.values():
            for index, step in enumerate(job.steps):
                if runs_python_module(step.run, module):
                    found.append((workflow, job, index))
    return found


def module_runs_on_pull_requests(module: str, candidates: list[Workflow]) -> bool:
    return bool(module_steps_on_pull_requests(module, candidates))


# The conditions under which a step runs whatever an earlier step did (short
# of a cancelled run).
RUNS_AFTER_A_FAILURE = ("${{ !cancelled() }}", "${{ always() }}")


def _job_condition(job: Job) -> str | None:
    match = re.search(r"(?m)^    if: (.+)$", job.header)
    return match.group(1).strip() if match else None


def never_runs(condition: str | None) -> bool:
    """A condition that is constant false, alone or as one `&&` conjunct."""

    if condition is None:
        return False
    body = condition.strip()
    expression = re.fullmatch(r"\$\{\{(.*)\}\}", body, re.DOTALL)
    if expression:
        body = expression.group(1)
    return any(part.strip() == "false" for part in body.split("&&"))


def step_blockers(job: Job, index: int) -> list[str]:
    """Why step `index` of `job` might not run its test module on a pull
    request: any condition on its job, any condition on the step other than an
    always-run one (a condition can restrict the step to a schedule, to a
    failure, or to nothing at all), or an earlier step in the job that runs a
    test module (and so can fail) while this step keeps the implicit
    `success()` condition."""

    step = job.steps[index]
    blockers = []
    job_condition = _job_condition(job)
    if job_condition is not None:
        blockers.append(f"job {job.job_id} has a condition: if: {job_condition}")
    if never_runs(step.condition):
        blockers.append(f"step {step.name!r} has a constant-false condition")
    elif step.condition is not None and step.condition not in RUNS_AFTER_A_FAILURE:
        blockers.append(
            f"step {step.name!r} has a condition other than an always-run one: "
            f"if: {step.condition}"
        )
    earlier = [
        other.name
        for other in job.steps[:index]
        if any(runs_python_module(other.run, module) for module in python_test_modules())
    ]
    if earlier and step.condition is None:
        blockers.append(
            f"step {step.name!r} (no if:) is skipped when an earlier "
            f"test step fails: {earlier}"
        )
    return blockers


class GuardInventoryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.workflows = workflows()
        cls.gating = [w for w in cls.workflows if w.on_pull_request or w.on_schedule]
        cls.inventory = json.loads(INVENTORY_PATH.read_text(encoding="utf-8"))
        cls.required = next(w for w in cls.workflows if w.path == REQUIRED_WORKFLOW)

    def test_parser_reads_the_required_workflow(self) -> None:
        # The parser is the instrument; show it sees what the file holds.
        self.assertTrue(self.required.on_pull_request)
        self.assertTrue(self.required.on_schedule)
        self.assertIn("plan", self.required.jobs)
        self.assertIn("required", self.required.jobs)
        self.assertGreater(len(self.required.jobs["plan"].steps), 5)
        self.assertTrue(
            invokes_script(
                "set -e\nscripts/concurrency-ratchet.sh\n", "scripts/concurrency-ratchet.sh"
            )
        )
        self.assertFalse(
            invokes_script(
                "echo see scripts/concurrency-ratchet.sh\n",
                "scripts/concurrency-ratchet.sh",
            )
        )
        self.assertFalse(
            invokes_script(
                "# scripts/concurrency-ratchet.sh\n", "scripts/concurrency-ratchet.sh"
            )
        )
        script = "scripts/perf-budget.sh"
        for masked in (
            f"{script} || true",
            f"{script} | tee log",
            f"{script} &",
            f"{script} && echo done",
            f"{script} ;true",
            f"true || {script}",
            f"{script} \\\n  || true",
        ):
            self.assertFalse(invokes_script(masked, script), masked)
        self.assertTrue(
            invokes_script(
                "bash scripts/refresh-fixtures.sh --check", "scripts/refresh-fixtures.sh"
            )
        )
        module = "scripts/tests/test_ci_plan.py"
        discover = "python3 -m unittest discover -s scripts/tests -p 'test_*.py' -v"
        self.assertTrue(runs_python_module(discover, module))
        self.assertTrue(runs_python_module(f"python3 {module}", module))
        for narrowed in (
            f"{discover} || true",
            f"{discover} -k nothing",
            f"{discover} | tail -3",
            f"python3 {module} NoSuchCase",
            f"python3 {module} || true",
        ):
            self.assertFalse(runs_python_module(narrowed, module), narrowed)
        for condition in ("false", "${{ false }}", "${{ !cancelled() && false }}"):
            self.assertTrue(never_runs(condition), condition)
        for condition in (None, "${{ !cancelled() }}", "${{ inputs.x == 'false' }}"):
            self.assertFalse(never_runs(condition), condition)
        first = "scripts/tests/test_ci_plan.py"
        second = "scripts/tests/test_ci_checks.py"
        job = Job(
            job_id="probe",
            header="  probe:\n",
            steps=[
                Step("first", "", None, f"python3 {first}"),
                Step("second", "", None, f"python3 {second}"),
                Step("third", "", "${{ !cancelled() }}", f"python3 {second}"),
            ],
        )
        self.assertEqual(step_blockers(job, 0), [])
        self.assertEqual(len(step_blockers(job, 1)), 1)
        self.assertEqual(step_blockers(job, 2), [])
        # A condition that is not an always-run one blocks even the first test
        # step of a job, and any condition on the job blocks every step in it.
        for condition in (
            "${{ github.event_name == 'schedule' }}",
            "${{ failure() }}",
            "${{ !cancelled() && github.event_name == 'schedule' }}",
            "false",
        ):
            gated = Job(
                job_id="probe",
                header="  probe:\n",
                steps=[Step("first", "", condition, f"python3 {first}")],
            )
            self.assertEqual(len(step_blockers(gated, 0)), 1, condition)
        for condition in RUNS_AFTER_A_FAILURE:
            always = Job(
                job_id="probe",
                header="  probe:\n",
                steps=[Step("first", "", condition, f"python3 {first}")],
            )
            self.assertEqual(step_blockers(always, 0), [], condition)
        for condition in ("${{ github.event_name == 'schedule' }}", "${{ always() }}"):
            conditional_job = Job(
                job_id="probe",
                header=f"  probe:\n    runs-on: macos-15\n    if: {condition}\n",
                steps=[Step("first", "", None, f"python3 {first}")],
            )
            self.assertEqual(len(step_blockers(conditional_job, 0)), 1, condition)

    def test_every_guard_script_is_wired_or_declared_manual(self) -> None:
        manual = self.inventory["manual_only"]
        indirect = self.inventory["invoked_by_wired_script"]
        scripts = guard_scripts()
        self.assertGreater(len(scripts), 10, "scripts/*.sh enumeration looks empty")

        unaccounted = []
        for script in scripts:
            wired = bool(script_invocations(script, self.gating))
            with self.subTest(script=script):
                if script in manual:
                    self.assertFalse(
                        wired, f"{script} is wired in CI but still listed as manual-only"
                    )
                    self.assertTrue(manual[script].get("reason", "").strip())
                    self.assertTrue(manual[script].get("owner", "").strip())
                elif script in indirect:
                    via = indirect[script]
                    self.assertTrue(
                        script_invocations(via, self.gating),
                        f"{script} claims to run through {via}, which no workflow runs",
                    )
                    self.assertIn(
                        Path(script).name,
                        (ROOT / via).read_text(encoding="utf-8"),
                        f"{via} does not invoke {script}",
                    )
                elif not wired:
                    unaccounted.append(script)
        self.assertEqual(
            unaccounted,
            [],
            "scripts neither invoked by a pull-request or scheduled workflow step "
            "nor listed in scripts/ci/guard-inventory.json",
        )
        for listed in [*manual, *indirect]:
            self.assertIn(listed, scripts, f"inventory lists a missing script: {listed}")

        for lane in ("scripts/ipad-ui-lane.sh", "scripts/accessibility-matrix.sh"):
            self.assertIn(lane, manual)
            self.assertIn("CL-071", manual[lane]["owner"])
            self.assertIn("W7-CI-QUALITY", manual[lane]["owner"])

    def test_cheap_ratchets_are_required_steps(self) -> None:
        plan_job = self.required.jobs["plan"]
        # The plan job runs on every event and every plan (docs-only included);
        # an `if:` on it or on the step would let the planner skip the ratchet.
        self.assertNotRegex(plan_job.header, r"(?m)^    if:")
        needs = re.search(r"(?m)^    needs: \[(.*)\]$", self.required.jobs["required"].header)
        self.assertIsNotNone(needs)
        aggregated = [item.strip() for item in needs.group(1).split(",")]
        self.assertIn("plan", aggregated)
        for script in CHEAP_RATCHETS:
            with self.subTest(script=script):
                steps = [
                    step for step in plan_job.steps if invokes_script(step.run, script)
                ]
                self.assertEqual(len(steps), 1, f"{script} is not one plan-job step")
                self.assertIsNone(steps[0].condition)
                self.assertNotIn("continue-on-error", steps[0].body)
                self.assertEqual(steps[0].run.strip(), script)

        scheduled = self.required.jobs["scheduled-guards"]
        self.assertIn(f"    if: {SCHEDULED_JOB_CONDITION}", scheduled.header)
        self.assertNotIn("continue-on-error", scheduled.header)
        self.assertIn("scheduled-guards", aggregated)
        for script in SCHEDULED_GUARDS:
            with self.subTest(script=script):
                steps = [
                    step for step in scheduled.steps if invokes_script(step.run, script)
                ]
                self.assertEqual(len(steps), 1, f"{script} is not one scheduled step")
                self.assertEqual(
                    steps[0].condition,
                    "${{ !cancelled() && steps.setup.outcome == 'success' }}",
                )
                self.assertNotIn("continue-on-error", steps[0].body)
                # Exactly the script: no argument (`--print`, `--update`) and
                # nothing that masks its exit status.
                self.assertEqual(steps[0].run.strip(), script)

    def test_required_aggregate_job_runs_whatever_the_jobs_it_needs_did(self) -> None:
        # Without `if: always()` on the job header, GitHub skips `required`
        # whenever a job in its `needs:` fails or is skipped, and a skipped
        # required check does not block a merge: CI / Required fails open.
        required = self.required.jobs["required"]
        conditions = re.findall(r"(?m)^    if: (.+)$", required.header)
        self.assertEqual(conditions, ["${{ always() }}"])
        self.assertNotIn("continue-on-error", required.header)
        verify = [step for step in required.steps if step.name == "Verify every planned result"]
        self.assertEqual(len(verify), 1)
        self.assertIsNone(verify[0].condition)
        self.assertEqual(verify[0].run.strip(), "python3 scripts/ci/required_gate.py")
        self.assertNotIn("continue-on-error", verify[0].body)

    def test_release_package_warning_lane_is_wired(self) -> None:
        script = "scripts/release-package-warnings.sh"
        baseline = ROOT / "scripts/release-package-warnings-baseline.txt"
        self.assertTrue((ROOT / script).is_file())
        self.assertTrue(baseline.is_file())
        invocations = script_invocations(script, self.gating)
        self.assertEqual(
            [(w.path, j.job_id) for w, j, _ in invocations],
            [(REQUIRED_WORKFLOW, "scheduled-guards")],
        )
        step = invocations[0][2]
        self.assertEqual(step.run.strip(), script)
        self.assertNotIn("continue-on-error", step.body)
        self.assertIsNotNone(step.condition)
        self.assertFalse(never_runs(step.condition))
        # The baseline names every local package the lane measures, no more.
        listed = {
            line.split()[0]
            for line in baseline.read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.startswith("#")
        }
        packages = {
            path.parent.name for path in (ROOT / "Packages").glob("*/Package.swift")
        } | {"SharedExtensionKit"}
        self.assertEqual(listed, packages)

    def test_every_python_test_module_runs_in_ci(self) -> None:
        modules = python_test_modules()
        self.assertIn("scripts/contracts/test_compare_native_contract_surface.py", modules)
        self.assertGreater(len(modules), 5)
        missing = [
            module
            for module in modules
            if not module_runs_on_pull_requests(module, self.workflows)
        ]
        self.assertEqual(missing, [], "test modules no pull-request workflow runs")

        # A step that is wired but can never run, or that GitHub skips because
        # an earlier test step in its job failed (two contract modules fail at
        # this revision), runs nothing. Each module needs one step that runs
        # whatever the other test steps did.
        for module in modules:
            with self.subTest(runnable=module):
                steps = module_steps_on_pull_requests(module, self.workflows)
                reasons = [step_blockers(job, index) for _, job, index in steps]
                self.assertTrue(
                    any(not blockers for blockers in reasons),
                    f"{module}: no step that runs it can run: {reasons}",
                )

        # The required discovery step runs exactly this command: no filter,
        # nothing that masks its exit status, and no condition.
        discovery = [
            step
            for step in self.required.jobs["plan"].steps
            if "unittest" in step.run
        ]
        self.assertEqual(len(discovery), 1)
        self.assertEqual(discovery[0].run.strip(), DISCOVERY_COMMAND)
        self.assertIsNone(discovery[0].condition)
        self.assertNotIn("continue-on-error", discovery[0].body)

        # Discovery must also reach a module added tomorrow, so a narrowed
        # pattern cannot pass merely because today's files happen to match it.
        for directory in sorted({str(Path(module).parent) for module in modules}):
            if directory != "scripts/tests":
                continue
            probe = f"{directory}/{PROBE_MODULE}"
            with self.subTest(probe=probe):
                self.assertTrue(
                    module_runs_on_pull_requests(probe, [self.required]),
                    f"{REQUIRED_WORKFLOW} discovery would not run {probe}",
                )


if __name__ == "__main__":
    unittest.main()
