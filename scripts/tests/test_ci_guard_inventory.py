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
two-space layout, a job's keys sit at four spaces (before or after `steps:`),
and a step is the block from one `      - ` item to the next. A line at those
depths that the parser cannot read as a plain key counts against the step
(unknown is not empty).

Threat model of the runnability pin (`test_every_python_test_module_runs_in_ci`
with `runnability_blockers`), stated here once:

* It catches accidental or careless workflow edits that stop a test module
  from running on pull requests. It is not a defence against a contributor
  who sets out to defeat it.
* It is a text-level check of this repository's workflow layout, not a YAML
  or shell interpreter. What it reads, and which forms it refuses, is
  exactly what the docstrings of `runnability_blockers` and the functions
  it calls say; the docstring of `RunnabilityPinProbeTests` lists which of
  those forms it probes.
* It assumes the step shell is bash or sh on a Linux or macOS runner.
* It does not see: `env:` values at any level; anything an earlier step
  writes to `$GITHUB_ENV`, `$GITHUB_PATH` or the checkout (including the
  module file); the runner OS, `strategy`/matrix, `runs-on` or
  `timeout-minutes` values; `pull_request` filters other than `paths`
  (`branches`, `types`, `paths-ignore`); what the module does once started
  (a skipped test class, an early `sys.exit(0)`); YAML the fixed layout
  does not use (aliases inside a value, flow-style jobs or steps, other
  indentation) beyond the probed forms; or deliberate obfuscation beyond
  the forms the docstrings name.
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


# One mapping entry as the parser read it: (key, value, stripped line). The key
# is None when the line at that mapping's indentation is not a plain
# `key: value` (a quoted or tagged key, `? key`, a merge key `<<`, a sequence
# item, ...), which the pin reports rather than guesses at.
KeyLine = tuple["str | None", str, str]


@dataclass
class Step:
    name: str
    body: str
    condition: str | None
    run: str
    keys: list[KeyLine] = field(default_factory=list)
    # The `run:` value on the key line: `|`, `>`, ... for a block scalar.
    run_style: str = ""


@dataclass
class Job:
    job_id: str
    header: str
    steps: list[Step] = field(default_factory=list)
    # Every job-level key, wherever it sits among the job's keys (before or
    # after `steps:`).
    keys: list[KeyLine] = field(default_factory=list)


@dataclass
class Workflow:
    path: str
    triggers: str
    jobs: dict[str, Job]
    keys: list[KeyLine] = field(default_factory=list)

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
    """The shell text of a step's `run:` key: an inline value as written, or
    a block scalar's lines with the block's indentation removed (YAML takes
    it from the first non-blank line). Comment lines are kept: whether a
    `#` starts a comment, and where a backslash continues a line, is decided
    on this text, as the shell would see it."""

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
        indent = next((_depth(line) for line in block if line.strip()), 0)
        return "\n".join(
            line[indent:] if line.startswith(" " * indent) else line.strip()
            for line in block
        )
    return ""


def parse_workflow(path: Path) -> Workflow:
    return parse_workflow_text(
        path.read_text(encoding="utf-8"), str(path.relative_to(ROOT))
    )


KEY_LINE = re.compile(r"([A-Za-z][A-Za-z0-9_-]*):(?:[ \t]+(.*))?")


def _depth(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def _is_content(line: str) -> bool:
    stripped = line.strip()
    return bool(stripped) and not stripped.startswith("#")


# A block scalar indicator (`|`, `>-`, `|2+`, ...), optionally followed by a
# comment: the deeper lines after it are the value.
BLOCK_SCALAR = re.compile(r"[|>](?:[+-]?[1-9]?|[1-9][+-])(?:[ \t]+#.*)?")


def _opens_nested_value(value: str) -> bool:
    """Whether deeper lines after a key with this inline value belong to it
    as a nested block: an empty value (or only a comment) opens a nested
    mapping or sequence, a block scalar indicator opens a block scalar."""

    return not value or value.startswith("#") or BLOCK_SCALAR.fullmatch(value) is not None


def mapping_keys(lines: list[str], indent: int) -> list[KeyLine]:
    """The entries of a block mapping whose keys sit at `indent` spaces.

    Lines indented deeper belong to a value and are skipped; a line at the
    mapping's own indentation that is not a plain `key: value`, or a content
    line indented less than it, is returned with a None key so the caller can
    report it (unknown is not empty). So is the first deeper line after a key
    whose inline value is neither empty nor a block scalar indicator: a plain
    or quoted scalar (or a flow collection) that continues onto the next line,
    such as `run: python3 m` followed by `|| true`, has a value longer than
    the key line the parser reads."""

    found: list[KeyLine] = []
    # Whether the last key read at this depth has a one-line inline value, so
    # a deeper content line after it continues that value.
    inline_scalar = False
    for line in lines:
        if not _is_content(line):
            continue
        if _depth(line) > indent:
            if inline_scalar:
                found.append((None, "", line.strip()))
                inline_scalar = False
            continue
        match = KEY_LINE.fullmatch(line[indent:].rstrip()) if _depth(line) == indent else None
        if match:
            value = (match.group(2) or "").strip()
            found.append((match.group(1), value, line.strip()))
            inline_scalar = not _opens_nested_value(value)
        else:
            found.append((None, "", line.strip()))
            inline_scalar = False
    return found


def _values(keys: list[KeyLine], name: str) -> list[str]:
    return [value for key, value, _ in keys if key == name]


def _parse_step(part: str) -> Step:
    lines = part.splitlines()
    # A step ends at the first content line shallower than its keys: a
    # job-level key written after `steps:` is not part of the last step.
    kept = [lines[0]]
    stray: list[str] = []
    for line in lines[1:]:
        if stray or (_is_content(line) and _depth(line) < 8):
            stray.append(line)
        else:
            kept.append(line)
    # `      - key: value` opens the step with any key, not only `name:`; read
    # it as the step's first key at the same indentation as the rest.
    normalized = ["        " + kept[0][8:], *kept[1:]]
    # Content between this step's keys and the next `      - ` item that is
    # not indented as a step key is unreadable, not absent.
    keys = mapping_keys(normalized, 8) + [
        (None, "", line.strip()) for line in stray if _is_content(line)
    ]
    names = _values(keys, "name")
    conditions = _values(keys, "if")
    runs = _values(keys, "run")
    return Step(
        name=names[0] if names else kept[0].strip(),
        body="\n".join(kept) + "\n",
        condition=conditions[0] if conditions else None,
        run=_run_text("\n".join(normalized)),
        keys=keys,
        run_style=runs[0] if runs else "",
    )


def parse_workflow_text(source: str, path: str) -> Workflow:
    triggers = source.split("\non:\n", 1)[1].split("\njobs:\n", 1)[0]
    jobs_text = source.split("\njobs:\n", 1)[1]
    jobs: dict[str, Job] = {}
    for chunk in re.split(r"(?m)^(?=  [A-Za-z0-9_-]+:\s*$)", jobs_text):
        match = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", chunk.splitlines()[0] if chunk else "")
        if not match:
            continue
        job_id = match.group(1)
        lines = chunk.splitlines()
        keys = mapping_keys(lines[1:], 4)
        # The steps list runs from the (first) `    steps:` line to the next
        # content line at job-key depth or shallower.
        start = next(
            (i for i, line in enumerate(lines) if line.rstrip() == "    steps:"), None
        )
        steps_text = ""
        header_end = len(lines)
        if start is not None:
            header_end = start + 1
            end = next(
                (
                    i
                    for i in range(start + 1, len(lines))
                    if _is_content(lines[i]) and _depth(lines[i]) <= 4
                ),
                len(lines),
            )
            steps_text = "\n".join(lines[start + 1 : end]) + "\n"
        job = Job(
            job_id=job_id, header="\n".join(lines[:header_end]) + "\n", keys=keys
        )
        for part in re.split(r"(?m)^(?=      - )", steps_text)[1:]:
            job.steps.append(_parse_step(part))
        jobs[job_id] = job
    return Workflow(
        path=path,
        triggers=triggers,
        jobs=jobs,
        keys=mapping_keys(source.splitlines(), 0),
    )


def workflows() -> list[Workflow]:
    return [parse_workflow(path) for path in sorted(WORKFLOWS.glob("*.yml"))]


# A shell control operator after an invocation can mask its exit status
# (`|| true`, `| tee`, `&`, `; true`) or add a later command whose status
# replaces it (`&& ...`). A line with one after the invocation does not count
# as running the script or module.
CONTROL_OPERATOR = re.compile(r"^(?:\|\|?|&&?|;;?)|[;&|]$")
# A `#` that does not start a word. bash reads it as part of the word; shlex
# (with comments on) reads it as the start of a comment, which would hide
# the rest of the line (`X=a#; exit 0`, `python3 m#|| true`) from the pin.
MID_WORD_HASH = re.compile(r"\S#")
# Variables that change which program, shell startup file or Python code
# runs. An assignment to one (or to any `BASH_FUNC_*` name) as a setup line
# or a command prefix could run something other than the module.
LOOKUP_VARIABLES = frozenset(
    {
        "PATH",
        "BASH_ENV",
        "ENV",
        "PYTHONPATH",
        "PYTHONHOME",
        "PYTHONSTARTUP",
        "PYTHONSAFEPATH",
    }
)
# Tokens that may precede a script path when the line runs it.
INVOKING_PREFIXES = {"bash", "sh", "&&", ";", "then", "do"}
# `unittest discover` options that neither narrow nor mask the run.
DISCOVER_OPTIONS_WITH_VALUE = {"-s", "-p", "-t"}
DISCOVER_FLAGS = {"-v"}


def _joined_lines(run: str) -> list[tuple[str, int]]:
    """Run-block lines with backslash continuations joined, each paired with
    the number of physical lines it was joined from.

    A line that ends in a backslash is joined to the next with the
    backslash and newline removed and nothing inserted, as bash does. The
    join is textual: it also joins where the shell would not continue the
    line (a backslash inside a `#` comment, or an escaped `\\\\`), so
    `run_block_problems` refuses any joined line before the module line."""

    lines: list[tuple[str, int]] = []
    current = ""
    count = 0
    for line in run.splitlines():
        count += 1
        if line.endswith("\\"):
            current += line[:-1]
            continue
        lines.append((current + line, count))
        current = ""
        count = 0
    if current:
        lines.append((current, count))
    return lines


def _logical_lines(run: str) -> list[str]:
    """Run-block lines, with backslash continuations joined (see
    `_joined_lines`)."""

    return [line for line, _ in _joined_lines(run)]


def _tokens(line: str) -> list[str]:
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        return []
    try:
        return shlex.split(stripped, comments=True)
    except ValueError:
        return stripped.split()


def _assigns_lookup_variable(word: str) -> bool:
    name = word.split("=", 1)[0] if "=" in word else ""
    return name in LOOKUP_VARIABLES or name.startswith("BASH_FUNC_")


def _plain_assignment(word: str) -> bool:
    """A `NAME=value` word (see `ASSIGNMENT`) to a name outside the lookup
    variables."""

    return ASSIGNMENT.fullmatch(word) is not None and not _assigns_lookup_variable(word)


def _control_after(tokens: list[str], index: int) -> bool:
    return any(CONTROL_OPERATOR.search(token) for token in tokens[index + 1 :])


def invokes_script(run: str, script: str) -> bool:
    """Whether a logical line of the run block (see `_joined_lines`) names
    `script` as a command word: the first token, or after `bash`, `sh`,
    `&&`, `;`, `then`, `do` or a `NAME=value` prefix, with no later token on
    the line that begins or ends with `|`, `&` or `;`. A line with a `#`
    that does not start a word, or with an assignment to a lookup variable
    (`LOOKUP_VARIABLES`, `BASH_FUNC_*`) before the script, never counts.
    Lines before it are not read."""

    for line in _logical_lines(run):
        if MID_WORD_HASH.search(line):
            continue
        tokens = _tokens(line)
        for index, token in enumerate(tokens):
            if token not in {script, f"./{script}"}:
                continue
            previous = tokens[index - 1] if index else ""
            if (
                (
                    index == 0
                    or previous in INVOKING_PREFIXES
                    or re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=\S*", previous)
                )
                and not _control_after(tokens, index)
                and not any(_assigns_lookup_variable(word) for word in tokens[:index])
            ):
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


# A plain `NAME=value` word: no expansion, substitution, quoting residue or
# control character that could run or end anything.
ASSIGNMENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*=[^$`;&|<>()\\'\"]*")
# `set` options that can only make a run stricter.
SET_OPTIONS = re.compile(r"-[eux]+")
# `-o NAME`, alone or after short options (`set -euo pipefail`).
SET_OPTIONS_THEN_LONG = re.compile(r"-[eux]*o")
SET_LONG_OPTIONS = {"errexit", "nounset", "pipefail", "xtrace"}


def line_runs_module(line: str, module: str) -> bool:
    """Whether one logical line (see `_joined_lines`) is a module line for
    `module`. It is one when all of these hold:

    * the line has no `#` that does not start a word (`MID_WORD_HASH`);
    * split with `shlex` (a word-starting `#` ends the line, as in bash),
      its words are zero or more plain assignments (`_plain_assignment`:
      no expansion, quoting residue or control character in the value, and
      not to a lookup variable), then `python3`;
    * the words after `python3` are exactly the module path, or exactly
      `-m unittest discover` with only `-s`, `-p`, `-t` and `-v`, a start
      directory equal to the module's directory and a pattern that matches
      its file name (so `echo`, `:`, `true ||`, a `-k` filter, a redirect
      or an operator glued to a word all make it not a module line);
    * no word after `python3` begins or ends with `|`, `&` or `;`.

    A run value that continues past the key line as a plain or quoted
    scalar is not read here; `mapping_keys` reports it as unreadable, so the
    step is blocked."""

    if MID_WORD_HASH.search(line):
        return False
    parent = str(Path(module).parent)
    name = Path(module).name
    tokens = _tokens(line)
    at = 0
    while at < len(tokens) and _plain_assignment(tokens[at]):
        at += 1
    if at >= len(tokens) or tokens[at] != "python3" or _control_after(tokens, at):
        return False
    rest = tokens[at + 1 :]
    if rest == [module]:
        return True
    if rest[:3] == ["-m", "unittest", "discover"]:
        options = _discover_options(rest[3:])
        if options is None:
            return False
        start = options.get("-s", ".")
        pattern = options.get("-p", "test*.py")
        return start.rstrip("/") == parent and fnmatch.fnmatchcase(name, pattern)
    return False


def runs_python_module(run: str, module: str) -> bool:
    """A step's run block has a line that runs `module` (see
    `line_runs_module`). Whether the lines before it let it run is
    `run_block_problems`."""

    return any(line_runs_module(line, module) for line in _logical_lines(run))


def is_setup_line(line: str) -> bool:
    """Whether one logical line may precede the module line. It may when it
    is blank; or a comment (its first non-blank character is `#`); or, with
    no `#` that does not start a word (`MID_WORD_HASH`) and with balanced
    quotes, `shlex` splits it into either
    `set` followed only by `-e`, `-u`, `-x` (combined in any way) and
    `-o errexit|nounset|pipefail|xtrace`, or an optional `export` followed
    by one or more plain assignments (`_plain_assignment`: the value has no
    `$`, backtick, `;`, `&`, `|`, `<`, `>`, parenthesis, backslash or quote
    left after splitting, and the name is not a lookup variable). Every
    other line is refused, whatever it does. This judges the text of one
    logical line; `run_block_problems` also refuses a line before the
    module line that was joined from several physical lines."""

    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        return True
    if MID_WORD_HASH.search(stripped):
        return False
    try:
        tokens = shlex.split(stripped, comments=True)
    except ValueError:
        # An unbalanced quote may open a string that swallows the next lines.
        return False
    if not tokens:
        return True
    if tokens[0] == "set" and len(tokens) > 1:
        rest = tokens[1:]
        index = 0
        while index < len(rest):
            if SET_OPTIONS.fullmatch(rest[index]):
                index += 1
            elif (
                SET_OPTIONS_THEN_LONG.fullmatch(rest[index])
                and index + 1 < len(rest)
                and rest[index + 1] in SET_LONG_OPTIONS
            ):
                index += 2
            else:
                return False
        return True
    if tokens[0] == "export":
        tokens = tokens[1:]
    return bool(tokens) and all(_plain_assignment(token) for token in tokens)


def run_block_problems(step: Step, module: str) -> list[str]:
    """Why the text of a step's run block (`_run_text`) may keep `module`
    from running, read one logical line at a time (`_joined_lines`):

    * a folded block scalar (`>`) with more than one line, which the runner
      receives joined into one command;
    * no logical line that `line_runs_module` accepts;
    * before the first line it accepts, a line that `is_setup_line` refuses,
      or any line joined from more than one physical line (the textual join
      can read a backslash inside a comment as a continuation, which the
      shell does not).

    Lines after the module line are not read. That relies on the step shell
    being `bash -e` or `sh -e` (`step_blockers` refuses any other `shell:`,
    and the workflow and job keys refuse `defaults:`), so a failing module
    line ends the step."""

    # A joined line stays even when it tokenizes to nothing: `# note \`
    # then `exit 0` reads as one comment, but the shell runs `exit 0`.
    joined = [
        (line, count)
        for line, count in _joined_lines(step.run)
        if count > 1 or _tokens(line)
    ]
    lines = [line for line, _ in joined]
    problems = []
    if step.run_style.startswith(">") and len(lines) > 1:
        problems.append(
            f"step {step.name!r} folds a multi-line run block into one command"
        )
    for position, line in enumerate(lines):
        if line_runs_module(line, module):
            before = [
                other.strip()
                for other, count in joined[:position]
                if count > 1 or not is_setup_line(other)
            ]
            if before:
                problems.append(
                    f"step {step.name!r} runs {before} before the module line, "
                    "which can end or skip the step first"
                )
            return problems
    return [*problems, f"step {step.name!r} has no line that runs {module}"]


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


# Job-level keys that cannot stop a job's steps from running on a pull
# request. Absent on purpose: `if` (a condition), `continue-on-error` (a red
# job reads green), `defaults` (a default shell can run nothing), `uses` /
# `with` / `secrets` (a reusable-workflow call has no steps here) and
# `environment` (protection rules can hold the job), plus anything unknown.
JOB_KEYS = frozenset(
    {
        "name",
        "runs-on",
        "needs",
        "timeout-minutes",
        "steps",
        "permissions",
        "env",
        "concurrency",
        "strategy",
        "outputs",
    }
)
# Step-level keys the pin reads. Absent on purpose: `continue-on-error`.
STEP_KEYS = frozenset(
    {
        "name",
        "id",
        "if",
        "uses",
        "with",
        "run",
        "working-directory",
        "shell",
        "env",
        "timeout-minutes",
    }
)
# GitHub runs these as `bash -e` / `sh -e` (`bash --noprofile --norc -eo
# pipefail` for an explicit `bash`), so a failing command ends the step. A
# step without `shell:` uses `bash -e` on macOS and Linux runners.
SHELLS = frozenset({"bash", "sh"})
# Top-level keys that cannot stop a job from running. Absent: `defaults`.
WORKFLOW_KEYS = frozenset(
    {"name", "run-name", "on", "permissions", "concurrency", "env", "jobs"}
)


def job_conditions(job: Job) -> list[str]:
    """Every job-level `if:` value, wherever it sits among the job's keys."""

    return _values(job.keys, "if")


def _key_problems(where: str, keys: list[KeyLine], allowed: frozenset[str]) -> list[str]:
    problems = []
    seen: set[str] = set()
    for key, value, raw in keys:
        if key is None:
            problems.append(f"{where} has a line the pin cannot read as a key: {raw!r}")
            continue
        if key in seen:
            problems.append(f"{where} repeats the key {key!r}")
        seen.add(key)
        if key == "if" and "if" not in allowed:
            problems.append(f"{where} has a condition: if: {value}")
        elif key not in allowed:
            problems.append(f"{where} has the key {key!r}, which the pin does not accept")
    return problems


def _needs(job: Job) -> list[str | None]:
    """The jobs `job` needs; None for a `needs:` value the parser cannot read."""

    needed: list[str | None] = []
    for value in _values(job.keys, "needs"):
        listed = re.fullmatch(
            r"\[\s*([A-Za-z0-9_-]+(?:\s*,\s*[A-Za-z0-9_-]+)*)?\s*\]", value
        )
        if listed:
            items = (listed.group(1) or "").split(",")
            needed.extend(item.strip() for item in items if item.strip())
        elif re.fullmatch(r"[A-Za-z0-9_-]+", value):
            needed.append(value)
        else:
            needed.append(None)
    return needed


def workflow_blockers(workflow: Workflow) -> list[str]:
    return _key_problems(f"workflow {workflow.path}", workflow.keys, WORKFLOW_KEYS)


def job_blockers(workflow: Workflow, job: Job, seen: frozenset[str] = frozenset()) -> list[str]:
    """Why `job` might not run on a pull request: a condition anywhere among
    its keys, a key outside JOB_KEYS, a repeated key, a line the parser
    cannot read as a key, a `needs:` value it cannot read, names a job the
    workflow does not define or forms a cycle, or a job it needs that has
    any of these (a skipped job skips every job that needs it). A needed job that fails turns the run red, so it is not a
    silent skip."""

    problems = _key_problems(f"job {job.job_id}", job.keys, JOB_KEYS)
    for upstream in _needs(job):
        if upstream is None:
            problems.append(f"job {job.job_id} has a needs: value the pin cannot read")
        elif upstream not in workflow.jobs:
            problems.append(
                f"job {job.job_id} needs {upstream!r}, which the workflow does not define"
            )
        elif upstream in seen or upstream == job.job_id:
            problems.append(f"job {job.job_id} needs {upstream!r} in a cycle")
        else:
            problems.extend(
                f"needed job {upstream}: {problem}"
                for problem in job_blockers(
                    workflow, workflow.jobs[upstream], seen | {job.job_id}
                )
            )
    return problems


def never_runs(condition: str | None) -> bool:
    """A condition that is constant false, alone or as one `&&` conjunct."""

    if condition is None:
        return False
    body = condition.strip()
    expression = re.fullmatch(r"\$\{\{(.*)\}\}", body, re.DOTALL)
    if expression:
        body = expression.group(1)
    return any(part.strip() == "false" for part in body.split("&&"))


def step_blockers(job: Job, index: int, module: str) -> list[str]:
    """Why step `index` of `job` might not run `module` on a pull request: any
    condition on the step other than an always-run one (a condition can
    restrict the step to a schedule, to a failure, or to nothing at all), a
    step key outside STEP_KEYS, a repeated key or a line the parser cannot
    read as a key, a
    shell other than bash or sh, a problem `run_block_problems` finds in the
    run block, or an earlier step in the job that runs a test module (and so
    can fail) while this step keeps the implicit `success()` condition. The
    job's own conditions are `job_blockers`."""

    step = job.steps[index]
    blockers = _key_problems(f"step {step.name!r}", step.keys, STEP_KEYS)
    for shell in _values(step.keys, "shell"):
        if shell not in SHELLS:
            blockers.append(f"step {step.name!r} runs under shell: {shell}")
    blockers.extend(run_block_problems(step, module))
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
        if any(runs_python_module(other.run, test) for test in python_test_modules())
    ]
    if earlier and step.condition is None:
        blockers.append(
            f"step {step.name!r} (no if:) is skipped when an earlier "
            f"test step fails: {earlier}"
        )
    return blockers


def runnability_blockers(workflow: Workflow, job: Job, index: int, module: str) -> list[str]:
    """What the pin finds that might keep step `index` of `job` from running
    `module` on a pull request: `workflow_blockers` (a top-level key outside
    WORKFLOW_KEYS, such as `defaults`, or one it cannot read),
    `job_blockers` and `step_blockers`. It finds only what those docstrings
    list; what it does not see is the threat model in the module docstring."""

    return [
        *workflow_blockers(workflow),
        *job_blockers(workflow, job),
        *step_blockers(job, index, module),
    ]


def runnable_steps(
    module: str, candidates: list[Workflow]
) -> list[tuple[Workflow, Job, int]]:
    """The pull-request steps that run `module` with nothing that might stop
    them."""

    return [
        (workflow, job, index)
        for workflow, job, index in module_steps_on_pull_requests(module, candidates)
        if not runnability_blockers(workflow, job, index, module)
    ]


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
        self.assertEqual(step_blockers(job, 0, first), [])
        self.assertEqual(len(step_blockers(job, 1, second)), 1)
        self.assertEqual(step_blockers(job, 2, second), [])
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
            self.assertEqual(len(step_blockers(gated, 0, first)), 1, condition)
        for condition in RUNS_AFTER_A_FAILURE:
            always = Job(
                job_id="probe",
                header="  probe:\n",
                steps=[Step("first", "", condition, f"python3 {first}")],
            )
            self.assertEqual(step_blockers(always, 0, first), [], condition)
        for condition in ("${{ github.event_name == 'schedule' }}", "${{ always() }}"):
            workflow = _probe_workflow(
                f"    runs-on: macos-15\n    if: {condition}\n"
                + PROBE_STEPS
                + f"      - name: first\n        run: python3 {first}\n"
            )
            conditional_job = workflow.jobs["probe"]
            self.assertEqual(len(job_blockers(workflow, conditional_job)), 1, condition)
            self.assertEqual(step_blockers(conditional_job, 1, first), [], condition)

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

        nightly = [
            workflow for workflow in self.gating
            if workflow.path == ".github/workflows/nightly-device-lanes.yml"
            and workflow.on_schedule
        ]
        for lane in ("scripts/ipad-ui-lane.sh", "scripts/accessibility-matrix.sh"):
            with self.subTest(lane=lane):
                self.assertNotIn(lane, manual)
                self.assertTrue(
                    script_invocations(lane, nightly),
                    f"{lane} must run in the scheduled nightly device workflow",
                )

    def test_cheap_ratchets_are_required_steps(self) -> None:
        plan_job = self.required.jobs["plan"]
        # The plan job runs on every event and every plan (docs-only included);
        # an `if:` on it (among any of its keys) or on the step would let the
        # planner skip the ratchet.
        self.assertEqual(job_blockers(self.required, plan_job), [])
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
        self.assertEqual(job_conditions(scheduled), [SCHEDULED_JOB_CONDITION])
        self.assertNotIn("continue-on-error", [key for key, _, _ in scheduled.keys])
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
        self.assertEqual(job_conditions(required), ["${{ always() }}"])
        self.assertNotIn("continue-on-error", [key for key, _, _ in required.keys])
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
        """Every `test_*.py` under `scripts/` has a pull-request step that
        runs it (`line_runs_module`) and that `runnability_blockers` finds
        nothing against, and the required discovery step runs exactly
        DISCOVERY_COMMAND. The limits of that check are the threat model in
        the module docstring."""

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
                reasons = [
                    runnability_blockers(workflow, job, index, module)
                    for workflow, job, index in steps
                ]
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


CONTRACT_WORKFLOW = ".github/workflows/contract-drift.yml"
CONTRACT_MODULE = "scripts/contracts/test_compare_native_contract_surface.py"
CONTRACT_RUN_LINE = f"        run: python3 {CONTRACT_MODULE}\n"


def _probe_workflow(job_body: str, preamble: str = "") -> Workflow:
    """A minimal pull-request workflow with one job, `probe`."""

    return parse_workflow_text(
        "name: probe\n"
        + preamble
        + "on:\n  pull_request:\n\njobs:\n  probe:\n"
        + job_body,
        ".github/workflows/probe.yml",
    )


PROBE_STEPS = (
    "    steps:\n"
    "      - name: Check out\n"
    "        uses: actions/checkout@v4\n"
)
PROBE_JOB = (
    "    runs-on: ubuntu-latest\n"
    + PROBE_STEPS
    + "      - name: Run module\n"
    + CONTRACT_RUN_LINE
)


class RunnabilityPinProbeTests(unittest.TestCase):
    """Probes for the invariant-9 runnability pin (threat model in the module
    docstring). Each probe is workflow text that differs from a runnable one
    by one edit, and asserts the pin blocks it; the negative controls assert
    the pin still passes a nearby runnable form.

    The edits probed: a job condition in any key position and in a job it
    needs; a job or step key outside the allowlists, a quoted, merge or
    misplaced key, and a key whose inline value continues onto deeper lines;
    a step condition; a shell other than bash or sh, including a workflow or
    job default shell; a folded multi-line run block; before the module
    line, a command that can end or skip the step, a line joined by a
    trailing backslash, a `#` inside a word, and an assignment to a lookup
    variable; and on the module line, a command in front of `python3`, an
    operator after it, a `#` inside a word and a lookup-variable prefix.
    `test_guard_invocation_reads_hash_and_lookup_variables_like_bash` probes
    the guard-script wiring check for the last two rules. Nothing else is
    claimed."""

    def assert_runnable(self, workflow: Workflow, label: str) -> None:
        self.assertTrue(runnable_steps(CONTRACT_MODULE, [workflow]), label)

    def assert_blocked(self, workflow: Workflow, label: str) -> None:
        # Either no step runs the module (the pin then reports it missing) or
        # every step that does has a blocker.
        self.assertEqual(runnable_steps(CONTRACT_MODULE, [workflow]), [], label)

    def test_committed_contract_workflow_is_runnable(self) -> None:
        # Control: the committed text passes, so a blocked probe below is the
        # edit's doing and not the parser's.
        source = (ROOT / CONTRACT_WORKFLOW).read_text(encoding="utf-8")
        workflow = parse_workflow_text(source, CONTRACT_WORKFLOW)
        for module in (
            "scripts/contracts/test_generate_ios_native_inventory.py",
            "scripts/contracts/test_verify_ios_incremental_contract_drift.py",
            CONTRACT_MODULE,
        ):
            with self.subTest(module=module):
                self.assertTrue(runnable_steps(module, [workflow]), module)
        self.assert_runnable(_probe_workflow(PROBE_JOB), "minimal probe job")

    def test_job_condition_after_steps_blocks(self) -> None:
        # The reproduction from the round-2 review: a job-level `if:` appended
        # after the job's steps list. actionlint accepts it and a YAML loader
        # reads it as the job condition.
        source = (ROOT / CONTRACT_WORKFLOW).read_text(encoding="utf-8")
        mutated = source.rstrip("\n") + "\n    if: ${{ github.event_name == 'schedule' }}\n"
        workflow = parse_workflow_text(mutated, CONTRACT_WORKFLOW)
        self.assert_blocked(workflow, "job if after steps")

    def test_exit_before_the_module_line_in_the_committed_workflow_blocks(self) -> None:
        source = (ROOT / CONTRACT_WORKFLOW).read_text(encoding="utf-8")
        self.assertEqual(source.count(CONTRACT_RUN_LINE), 1)
        mutated = source.replace(
            CONTRACT_RUN_LINE,
            f"        run: |\n          exit 0\n          python3 {CONTRACT_MODULE}\n",
        )
        workflow = parse_workflow_text(mutated, CONTRACT_WORKFLOW)
        self.assert_blocked(workflow, "exit before the module line")

    def test_run_value_continued_on_the_next_line_blocks(self) -> None:
        # A plain scalar continues onto deeper lines: YAML reads
        # `python3 <module> || true` as the run value while the key line
        # alone looks like it runs the module. Round-3 reviewer reproduction
        # against the committed workflow, plus the same shapes in a probe job.
        source = (ROOT / CONTRACT_WORKFLOW).read_text(encoding="utf-8")
        self.assertEqual(source.count(CONTRACT_RUN_LINE), 1)
        continuations = {
            "or-true": "|| true",
            "pipe to tee": "| tee out.log",
            "background and wait": "& wait",
            "semicolon true": "; true",
        }
        for label, tail in continuations.items():
            mutated = source.replace(
                CONTRACT_RUN_LINE, CONTRACT_RUN_LINE + f"          {tail}\n"
            )
            with self.subTest(committed=label):
                self.assert_blocked(
                    parse_workflow_text(mutated, CONTRACT_WORKFLOW), label
                )
            body = PROBE_JOB.replace(
                CONTRACT_RUN_LINE, CONTRACT_RUN_LINE + f"          {tail}\n"
            )
            with self.subTest(probe=label):
                self.assert_blocked(_probe_workflow(body), label)
        quoted = PROBE_JOB.replace(
            CONTRACT_RUN_LINE,
            f'        run: "python3 {CONTRACT_MODULE}\n          || true"\n',
        )
        self.assert_blocked(_probe_workflow(quoted), "double-quoted scalar continued")
        # The same shape one level up: a job key whose value continues.
        self.assert_blocked(
            _probe_workflow(
                PROBE_JOB.replace(
                    "    runs-on: ubuntu-latest\n",
                    "    runs-on: ubuntu-latest\n    name: probe\n      continued\n",
                )
            ),
            "job key value continued",
        )
        # Keys whose value is a nested block stay readable.
        for label, run in {
            "literal block": f"        run: |\n          python3 {CONTRACT_MODULE}\n",
            "strip-chomped literal block": (
                f"        run: |-\n          python3 {CONTRACT_MODULE}\n"
            ),
            "env mapping": (
                "        env:\n          FOO: bar\n" + CONTRACT_RUN_LINE
            ),
        }.items():
            with self.subTest(allowed=label):
                self.assert_runnable(
                    _probe_workflow(PROBE_JOB.replace(CONTRACT_RUN_LINE, run)), label
                )

    def test_job_condition_in_any_key_position_blocks(self) -> None:
        condition = "${{ github.event_name == 'schedule' }}"
        variants = {
            "first key": f"    if: {condition}\n" + PROBE_JOB,
            "between steps and runs-on": (
                "    runs-on: ubuntu-latest\n"
                f"    if: {condition}\n"
                + PROBE_STEPS
                + "      - name: Run module\n"
                + CONTRACT_RUN_LINE
            ),
            "after steps": PROBE_JOB + f"    if: {condition}\n",
            "after steps, then more keys": (
                PROBE_JOB + f"    if: {condition}\n    timeout-minutes: 5\n"
            ),
            "quoted key": PROBE_JOB + f'    "if": {condition}\n',
            "block scalar": PROBE_JOB + f"    if: >-\n      {condition}\n",
            "value on next line": PROBE_JOB + f"    if:\n      {condition}\n",
            "merge key": PROBE_JOB + "    <<: *gated\n",
            "job continue-on-error": PROBE_JOB + "    continue-on-error: true\n",
            "job default shell": PROBE_JOB + "    defaults:\n      run:\n        shell: true {0}\n",
        }
        for label, body in variants.items():
            with self.subTest(label=label):
                self.assert_blocked(_probe_workflow(body), label)

    def test_upstream_job_condition_blocks(self) -> None:
        # A job skipped by its condition skips every job that needs it.
        body = (
            PROBE_JOB.replace(
                "    runs-on: ubuntu-latest\n",
                "    runs-on: ubuntu-latest\n    needs: [gate]\n",
            )
            + "  gate:\n"
            "    runs-on: ubuntu-latest\n"
            + PROBE_STEPS
            + "    if: ${{ github.event_name == 'schedule' }}\n"
        )
        self.assert_blocked(_probe_workflow(body), "needs a conditional job")
        self.assert_blocked(
            _probe_workflow(
                PROBE_JOB.replace(
                    "    runs-on: ubuntu-latest\n",
                    "    runs-on: ubuntu-latest\n    needs: [missing]\n",
                )
            ),
            "needs a job the workflow does not define",
        )

    def test_step_shape_that_skips_the_module_blocks(self) -> None:
        run_step = "      - name: Run module\n" + CONTRACT_RUN_LINE
        variants = {
            "condition as the step's first key": (
                "      - if: ${{ false }}\n"
                "        name: Run module\n"
                + CONTRACT_RUN_LINE
            ),
            "condition after run": (
                run_step + "        if: ${{ github.event_name == 'schedule' }}\n"
            ),
            "quoted condition key": run_step + "        'if': ${{ false }}\n",
            "step continue-on-error": run_step + "        continue-on-error: true\n",
            "shell that runs nothing": run_step + "        shell: true {0}\n",
            "step merge key": run_step + "        <<: *skip\n",
            "step key at sequence-item depth": run_step + "      if: ${{ false }}\n",
        }
        for label, step in variants.items():
            with self.subTest(label=label):
                body = "    runs-on: ubuntu-latest\n" + PROBE_STEPS + step
                self.assert_blocked(_probe_workflow(body), label)

    def test_workflow_default_shell_blocks(self) -> None:
        self.assert_blocked(
            _probe_workflow(
                PROBE_JOB, preamble="defaults:\n  run:\n    shell: true {0}\n"
            ),
            "workflow default shell",
        )

    def test_run_block_that_can_skip_the_module_blocks(self) -> None:
        module_line = f"python3 {CONTRACT_MODULE}"
        literal = {
            "exit before": ["exit 0", module_line],
            "exit after set -e": ["set -e", "exit 0", module_line],
            "return before": ["return 0", module_line],
            "true-or-exit before": ["true || exit 0", module_line],
            "conditional exit before": ["[ -n \"$SKIP\" ] && exit 0", module_line],
            "if false wrapper": ["if false; then", f"  {module_line}", "fi"],
            "set +e before": ["set +e", module_line],
            "exit trap before": ["trap 'exit 0' EXIT", module_line],
            "heredoc swallows it": ["cat <<'EOF'", module_line, "EOF"],
            "function never called": ["run() {", f"  {module_line}", "}"],
            "assignment with command": ["X=$(exit 0)", module_line],
            "assignment then exit": ["X=1; exit 0", module_line],
        }
        same_line = {
            "true-or on the line": f"true || {module_line}",
            "false-and on the line": f"false && {module_line}",
            "echoed": f"echo {module_line}",
            "colon builtin": f": {module_line}",
            "exit then module on one line": f"exit 0; {module_line}",
        }
        for label, lines in literal.items():
            block = "".join(f"          {line}\n" for line in lines)
            body = PROBE_JOB.replace(CONTRACT_RUN_LINE, "        run: |\n" + block)
            with self.subTest(label=label):
                self.assert_blocked(_probe_workflow(body), label)
        for label, line in same_line.items():
            body = PROBE_JOB.replace(CONTRACT_RUN_LINE, f"        run: {line}\n")
            with self.subTest(label=label):
                self.assert_blocked(_probe_workflow(body), label)
        # A folded scalar joins its lines into one command: `set -e python3 m`
        # sets positional parameters and runs nothing.
        folded = PROBE_JOB.replace(
            CONTRACT_RUN_LINE,
            "        run: >\n          set -e\n          " + module_line + "\n",
        )
        self.assert_blocked(_probe_workflow(folded), "folded run block")

        # A backslash inside a comment does not continue the shell line, so
        # `exit 0` on the next line runs; a textual join would hide it inside
        # the comment and read the pair as one setup line (round-3 reviewer
        # reproduction, the first three). The last two are neighbours that
        # other rules already block, kept so a change to the join stays
        # covered.
        hidden_exit = {
            "assignment, comment ending in backslash": ["X=a # \\", "exit 0"],
            "set -e, comment ending in backslash": ["set -e # \\", "exit 0"],
            "export, comment ending in backslash": [
                "export CF_MODE=ci # \\",
                "exit 0",
            ],
            "comment line ending in backslash": ["# note \\", "exit 0"],
            "escaped backslash at line end": ["X=a\\\\", "exit 0"],
        }
        for label, lines in hidden_exit.items():
            block = "".join(f"          {line}\n" for line in [*lines, module_line])
            body = PROBE_JOB.replace(CONTRACT_RUN_LINE, "        run: |\n" + block)
            with self.subTest(probe=label):
                self.assert_blocked(_probe_workflow(body), label)
        # The same edits on a committed step other than the probe module's,
        # so a count assertion on CONTRACT_RUN_LINE cannot stand in for the
        # pin: the control shows the step runnable before the edit.
        committed_module = "scripts/contracts/test_generate_ios_native_inventory.py"
        committed_line = f"        run: python3 {committed_module}\n"
        source = (ROOT / CONTRACT_WORKFLOW).read_text(encoding="utf-8")
        self.assertEqual(source.count(committed_line), 1)
        self.assertTrue(
            runnable_steps(
                committed_module, [parse_workflow_text(source, CONTRACT_WORKFLOW)]
            ),
            "committed inventory step is runnable before the edit",
        )
        for label, lines in hidden_exit.items():
            block = "".join(
                f"          {line}\n"
                for line in [*lines, f"python3 {committed_module}"]
            )
            mutated = source.replace(committed_line, "        run: |\n" + block)
            with self.subTest(committed=label):
                self.assertEqual(
                    runnable_steps(
                        committed_module,
                        [parse_workflow_text(mutated, CONTRACT_WORKFLOW)],
                    ),
                    [],
                    label,
                )

        # Setup lines that cannot skip the module still pass.
        for label, lines in {
            "set -euo pipefail": ["set -euo pipefail", module_line],
            "plain assignments": ["export FOO=bar", "BAZ=qux", module_line],
            "comment and blank": ["# why", "", module_line],
            "module line continued": ["python3 \\", f"  {CONTRACT_MODULE}"],
        }.items():
            block = "".join(f"          {line}\n" if line else "\n" for line in lines)
            body = PROBE_JOB.replace(CONTRACT_RUN_LINE, "        run: |\n" + block)
            with self.subTest(allowed=label):
                self.assert_runnable(_probe_workflow(body), label)

    @staticmethod
    def _run_value(lines: list[str], module: str) -> str:
        """A `run:` value made of `lines` (`<module>` replaced by `module`):
        inline when it is one line, a literal block otherwise."""

        text = [line.replace("<module>", module) for line in lines]
        if len(text) == 1:
            return f"        run: {text[0]}\n"
        return "        run: |\n" + "".join(
            f"          {line}\n" if line else "\n" for line in text
        )

    def _assert_run_blocks(self, label: str, lines: list[str]) -> None:
        """The run value blocks the probe step, and the same edit blocks a
        committed Contract Drift step other than the probe module's (the
        control in `test_committed_contract_workflow_is_runnable` shows that
        step runnable before the edit)."""

        with self.subTest(probe=label):
            body = PROBE_JOB.replace(
                CONTRACT_RUN_LINE, self._run_value(lines, CONTRACT_MODULE)
            )
            self.assert_blocked(_probe_workflow(body), label)
        committed_module = "scripts/contracts/test_generate_ios_native_inventory.py"
        committed_line = f"        run: python3 {committed_module}\n"
        source = (ROOT / CONTRACT_WORKFLOW).read_text(encoding="utf-8")
        self.assertEqual(source.count(committed_line), 1)
        mutated = source.replace(committed_line, self._run_value(lines, committed_module))
        with self.subTest(committed=label):
            self.assertEqual(
                runnable_steps(
                    committed_module, [parse_workflow_text(mutated, CONTRACT_WORKFLOW)]
                ),
                [],
                label,
            )

    def _assert_run_passes(self, label: str, lines: list[str]) -> None:
        with self.subTest(allowed=label):
            body = PROBE_JOB.replace(
                CONTRACT_RUN_LINE, self._run_value(lines, CONTRACT_MODULE)
            )
            self.assert_runnable(_probe_workflow(body), label)

    def test_hash_inside_a_word_blocks(self) -> None:
        # shlex reads a `#` inside a word as the start of a comment; bash reads
        # it as part of the word, so what follows still runs. The first five
        # are the round-3 reviewer's reproductions: each hid `exit 0` or
        # `|| true` from the pin.
        for label, lines in {
            "assignment then exit": ["X=a#; exit 0", "python3 <module>"],
            "export then exit": ["export X=a#;exit 0", "python3 <module>"],
            "set -e then exit": ["set -e#;exit 0", "python3 <module>"],
            "single-line module or-true": ["python3 <module>#|| true"],
            "backslash, then a comment-looking line": [
                "X=a\\",
                "#; exit 0",
                "python3 <module>",
            ],
            "module line continued into a hash word": [
                "python3 <module>\\",
                "#|| true",
            ],
        }.items():
            self._assert_run_blocks(label, lines)
        # Negative controls: a `#` that starts a word is a comment to bash too.
        for label, lines in {
            "comment after a setup line": ["X=a # note; exit 0", "python3 <module>"],
            "comment after set -e": ["set -e # note", "python3 <module>"],
            "comment line with a hash inside": ["# see a#b", "python3 <module>"],
            "comment after the module": ["python3 <module> # note || true"],
        }.items():
            self._assert_run_passes(label, lines)

    def test_operator_after_the_module_on_its_line_blocks(self) -> None:
        for label, line in {
            "or-true": "python3 <module> || true",
            "pipe to tee": "python3 <module> | tee out.log",
            "background": "python3 <module> &",
            "semicolon true": "python3 <module>; true",
            "glued or-true": "python3 <module>||true",
        }.items():
            self._assert_run_blocks(label, [line])

    def test_assignment_to_a_lookup_variable_blocks(self) -> None:
        # These change which program, startup file or Python module runs, so a
        # setup line or command prefix that sets one can run something other
        # than the module.
        for name in (
            "PATH",
            "BASH_ENV",
            "ENV",
            "PYTHONPATH",
            "PYTHONHOME",
            "PYTHONSTARTUP",
            "PYTHONSAFEPATH",
            "BASH_FUNC_python3",
        ):
            self._assert_run_blocks(
                f"{name} setup line", [f"{name}=/tmp/shadow", "python3 <module>"]
            )
            self._assert_run_blocks(
                f"export {name}", [f"export {name}=/tmp/shadow", "python3 <module>"]
            )
            self._assert_run_blocks(
                f"{name} command prefix", [f"{name}=/tmp/shadow python3 <module>"]
            )
        # Negative controls: other names, including one that contains PATH.
        self._assert_run_passes("other setup line", ["CF_MODE=ci", "python3 <module>"])
        self._assert_run_passes("other command prefix", ["CF_MODE=ci python3 <module>"])
        self._assert_run_passes(
            "name containing PATH", ["export MY_PATH=/tmp", "python3 <module>"]
        )

    def test_guard_invocation_reads_hash_and_lookup_variables_like_bash(self) -> None:
        # The guard-script wiring check (`invokes_script`) applies the same two
        # rules to the line that runs the script.
        script = "scripts/design-lint.sh"
        for label, run in {
            "plain": f"bash {script}",
            "comment after the script": f"bash {script} # note || true",
            "other prefix": f"CF_MODE=ci {script}",
        }.items():
            with self.subTest(allowed=label):
                self.assertTrue(invokes_script(run, script), label)
        for label, run in {
            "hash word after the script": f"bash {script}#|| true",
            "hash word after a bare script": f"{script}#;true",
            "continued into a hash word": f"bash {script}\\\n#|| true",
            "PATH prefix": f"PATH=/tmp/shadow bash {script}",
            "BASH_ENV prefix": f"BASH_ENV=/tmp/x {script}",
        }.items():
            with self.subTest(blocked=label):
                self.assertFalse(invokes_script(run, script), label)


if __name__ == "__main__":
    unittest.main()
