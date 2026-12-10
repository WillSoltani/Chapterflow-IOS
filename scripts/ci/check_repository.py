#!/usr/bin/env python3
"""Fast, hermetic repository checks that remain active for docs-only CI."""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
from pathlib import Path, PurePosixPath
from typing import Iterable, Sequence
from urllib.parse import unquote

import plan as ci_plan


CONFLICT_MARKER = re.compile(r"^(?:<<<<<<<.*|=======|>>>>>>>.*)$")
FENCE = re.compile(r"^[ \t]*(`{3,}|~{3,})(.*)$")
MARKDOWN_LINK = re.compile(r"!?\[[^\]]*\]\(([^)]+)\)")
MARKDOWN_REFERENCE_DEFINITION = re.compile(
    r"^[ \t]{0,3}\[(?!\^)[^\]\r\n]+\]:[ \t]*"
    r"(?:\r?\n[ \t]*)?"
    r"(<[^>\r\n]+>|[^ \t\r\n]+)",
    re.MULTILINE,
)
SECRET_PATTERNS = {
    "private key": re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----"),
    "AWS access key": re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"),
    "GitHub token": re.compile(r"\bgh[pousr]_[A-Za-z0-9]{36,}\b"),
    "GitHub fine-grained token": re.compile(r"\bgithub_pat_[A-Za-z0-9_]{20,}\b"),
    "Google API key": re.compile(r"\bAIza[0-9A-Za-z_-]{35}\b"),
    "Slack token": re.compile(r"\bxox[baprs]-[0-9A-Za-z-]{20,}\b"),
    "Stripe live key": re.compile(r"\b(?:sk|rk)_live_[0-9A-Za-z]{16,}\b"),
}
GENERATED_NAMES = {
    ".DS_Store",
    ".build",
    ".spm-build",
    ".swiftpm",
    "DerivedData",
    "__pycache__",
    "build",
}
GENERATED_SUFFIXES = (
    ".app",
    ".dsym",
    ".dsym.zip",
    ".ipa",
    ".pyc",
    ".pyo",
    ".xcarchive",
    ".xcresult",
)


# Ratchet files whose counts may go down deliberately but never up (V0-07): every
# top-level scripts/*baseline*.txt. scripts/accessibility-custom-actions-inventory.txt
# is deliberately outside this rule (owner ruling M19): it is a two-way sync list,
# checked against the source sites by scripts/accessibility-custom-actions.sh.
# test_ci_accessibility_lane checks the generated yield block.
RATCHET_BASELINE_PATTERN = "scripts/*baseline*.txt"
RATCHET_RAISES = "scripts/ci/ratchet-raises.txt"
RATCHET_COUNT = re.compile(r"^(?:0|[1-9][0-9]*)$")


class CheckFailure(RuntimeError):
    """One or more repository safety checks failed."""


def _text(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return None


def check_conflict_markers(root: Path, paths: Iterable[str]) -> list[str]:
    failures: list[str] = []
    for relative in sorted(set(paths)):
        content = _text(root / relative)
        if content is None:
            continue
        for line_number, line in enumerate(content.splitlines(), start=1):
            if CONFLICT_MARKER.fullmatch(line):
                failures.append(f"{relative}:{line_number}: conflict marker")
    return failures


def check_markdown_fences(path: Path, content: str) -> list[str]:
    failures: list[str] = []
    active_character: str | None = None
    active_length = 0
    active_line = 0
    for line_number, line in enumerate(content.splitlines(), start=1):
        match = FENCE.match(line)
        if not match:
            continue
        token = match.group(1)
        trailing = match.group(2)
        if active_character is None:
            active_character = token[0]
            active_length = len(token)
            active_line = line_number
        elif (
            token[0] == active_character
            and len(token) >= active_length
            and not trailing.strip()
        ):
            active_character = None
            active_length = 0
            active_line = 0
    if active_character is not None:
        failures.append(f"{path}: unclosed Markdown fence opened at line {active_line}")
    return failures


def _link_target(raw_target: str) -> str:
    target = raw_target.strip()
    if target.startswith("<") and ">" in target:
        target = target[1 : target.index(">")]
    elif " " in target:
        target = target.split(" ", 1)[0]
    return unquote(target).split("#", 1)[0]


def strip_code(content: str) -> str:
    """Blank out fenced blocks and inline code spans, preserving line structure.

    Markdown does not render a link inside code, so scanning code for links
    reports targets that do not exist as links. Documenting a syntax that
    contains `](…)` — Foundation's `^[…](inflect: true)` inflection markup, for
    one — otherwise fails this check for text that is not a link at all.
    """
    lines: list[str] = []
    fence: str | None = None
    for line in content.split("\n"):
        match = FENCE.match(line)
        if fence is None and match is not None:
            fence = match.group(1)[0] * 3
            lines.append("")
            continue
        if fence is not None:
            if match is not None and match.group(1).startswith(fence):
                fence = None
            lines.append("")
            continue
        lines.append(re.sub(r"`+[^`]*`+", "", line))
    return "\n".join(lines)


def markdown_link_targets(content: str) -> Iterable[str]:
    scannable = strip_code(content)
    for match in MARKDOWN_LINK.finditer(scannable):
        yield match.group(1)
    for match in MARKDOWN_REFERENCE_DEFINITION.finditer(scannable):
        yield match.group(1)


def check_markdown_links(root: Path, relative: str, content: str) -> list[str]:
    failures: list[str] = []
    source = root / relative
    for raw_target in markdown_link_targets(content):
        target = _link_target(raw_target)
        if not target or target.startswith(
            ("#", "http://", "https://", "mailto:", "tel:", "data:")
        ):
            continue
        candidate = root / target.lstrip("/") if target.startswith("/") else source.parent / target
        try:
            candidate.resolve().relative_to(root.resolve())
        except ValueError:
            failures.append(f"{relative}: link escapes repository: {target}")
            continue
        if not candidate.exists():
            failures.append(f"{relative}: missing local link target: {target}")
    return failures


def check_markdown(root: Path, paths: Iterable[str]) -> list[str]:
    failures: list[str] = []
    for relative in sorted(set(paths)):
        if PurePosixPath(relative).suffix.lower() != ".md":
            continue
        content = _text(root / relative)
        if content is None:
            continue
        failures.extend(check_markdown_fences(Path(relative), content))
        failures.extend(check_markdown_links(root, relative, content))
    return failures


def tracked_markdown_paths(root: Path) -> list[str]:
    result = subprocess.run(
        ["git", "ls-files", "-z", "--", ":(glob)**/*.md", ":(glob)*.md"],
        cwd=root,
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        raise CheckFailure(
            result.stderr.decode("utf-8", errors="replace").strip()
            or "cannot list tracked Markdown"
        )
    return [
        item
        for item in result.stdout.decode("utf-8", errors="surrogateescape").split("\0")
        if item
    ]


def check_incoming_links_to_deleted(
    root: Path, deleted_paths: Iterable[str], markdown_paths: Iterable[str]
) -> list[str]:
    deleted = {(root / relative).resolve() for relative in deleted_paths}
    if not deleted:
        return []
    failures: list[str] = []
    for relative in sorted(set(markdown_paths)):
        source = root / relative
        content = _text(source)
        if content is None:
            continue
        for raw_target in markdown_link_targets(content):
            target = _link_target(raw_target)
            if not target or target.startswith(
                ("#", "http://", "https://", "mailto:", "tel:", "data:")
            ):
                continue
            candidate = (
                root / target.lstrip("/")
                if target.startswith("/")
                else source.parent / target
            )
            if candidate.resolve() in deleted:
                failures.append(
                    f"{relative}: local link targets deleted path: {target}"
                )
    return failures


def added_lines(diff_text: str) -> Iterable[tuple[int, str]]:
    for line_number, line in enumerate(diff_text.splitlines(), start=1):
        if line.startswith("+") and not line.startswith("+++"):
            yield line_number, line[1:]


def check_added_secrets(diff_text: str) -> list[str]:
    failures: list[str] = []
    for line_number, line in added_lines(diff_text):
        for name, pattern in SECRET_PATTERNS.items():
            if pattern.search(line):
                failures.append(f"diff line {line_number}: probable {name}")
    return failures


def check_generated_artifacts(paths: Iterable[str]) -> list[str]:
    failures: list[str] = []
    generated_names = {name.casefold() for name in GENERATED_NAMES}
    for relative in sorted(set(paths)):
        parts = PurePosixPath(relative).parts
        if any(
            part.casefold() in generated_names
            or part.casefold().endswith(GENERATED_SUFFIXES)
            for part in parts
        ):
            failures.append(f"{relative}: generated artifact must not be committed")
    return failures


def check_present_generated_artifacts(root: Path, paths: Iterable[str]) -> list[str]:
    """Reject generated artifacts that would exist at the candidate revision."""
    return check_generated_artifacts(
        relative for relative in paths if os.path.lexists(root / relative)
    )


def run_git_diff_check(root: Path, merge_base: str, head: str) -> list[str]:
    result = subprocess.run(
        ["git", "diff", "--check", merge_base, head],
        cwd=root,
        check=False,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if result.returncode == 0:
        return []
    output = result.stdout.strip() or "git diff --check failed"
    return output.splitlines()


def read_diff(root: Path, merge_base: str, head: str) -> str:
    result = subprocess.run(
        ["git", "diff", "--no-ext-diff", "--no-color", "--unified=0", merge_base, head],
        cwd=root,
        check=False,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        raise CheckFailure(result.stderr.strip() or "cannot read merge-base diff")
    return result.stdout


def _git_show(root: Path, revision: str, path: str) -> str | None:
    """The file's content at a revision, or None when the revision lacks it."""
    exists = subprocess.run(
        ["git", "cat-file", "-e", f"{revision}:{path}"],
        cwd=root,
        check=False,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if exists.returncode != 0:
        return None
    result = subprocess.run(
        ["git", "show", f"{revision}:{path}"],
        cwd=root,
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        raise CheckFailure(
            result.stderr.decode("utf-8", errors="replace").strip()
            or f"cannot read {path} at {revision}"
        )
    return result.stdout.decode("utf-8", errors="replace")


def ratchet_paths(root: Path, revision: str) -> list[str]:
    """The tracked top-level scripts/*baseline*.txt files at a revision."""
    result = subprocess.run(
        ["git", "ls-tree", "--name-only", "-z", revision, "scripts/"],
        cwd=root,
        check=False,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        raise CheckFailure(
            result.stderr.decode("utf-8", errors="replace").strip()
            or f"cannot list scripts/ at {revision}"
        )
    names = [
        name
        for name in result.stdout.decode("utf-8", errors="surrogateescape").split("\0")
        if name
    ]
    return sorted(
        name
        for name in names
        if PurePosixPath(name).match(RATCHET_BASELINE_PATTERN)
    )


def parse_ratchet_counts(path: str, content: str) -> dict[str, int]:
    """Map each ratchet key to its count.

    A line is `<count>` (a single-integer baseline, key "") or `<key...> <count>`
    (`<name> <count>` baselines). Blank lines and `#` comments are ignored. A line in neither shape, or a key
    that appears twice, is a failure: an unreadable ratchet is never "no rise".
    """
    counts: dict[str, int] = {}
    failures: list[str] = []
    for line_number, raw in enumerate(content.splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        tokens = line.split()
        if not RATCHET_COUNT.fullmatch(tokens[-1]):
            failures.append(f"{path}:{line_number}: not a ratchet count line: {line!r}")
            continue
        key = " ".join(tokens[:-1])
        if key in counts:
            failures.append(f"{path}:{line_number}: duplicate ratchet key {key or '(count)'!r}")
            continue
        counts[key] = int(tokens[-1])
    if failures:
        raise CheckFailure("\n".join(failures))
    return counts


def parse_ratchet_raises(content: str) -> dict[tuple[str, str, int], int]:
    """Read reviewed overrides as path, key, count and reason, separated by tabs."""
    rows: dict[tuple[str, str, int], int] = {}
    for number, line in enumerate(content.splitlines(), start=1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        fields = line.split("\t", 3)
        if len(fields) != 4 or not PurePosixPath(fields[0]).match(RATCHET_BASELINE_PATTERN):
            raise CheckFailure(f"{RATCHET_RAISES}:{number}: malformed raise row")
        path, key, count, reason = fields
        if not RATCHET_COUNT.fullmatch(count):
            raise CheckFailure(f"{RATCHET_RAISES}:{number}: malformed raise count")
        if not reason.strip():
            raise CheckFailure(f"{RATCHET_RAISES}:{number}: override needs a reason")
        row = (path, key, int(count))
        if row in rows:
            raise CheckFailure(f"{RATCHET_RAISES}:{number}: duplicate raise row")
        rows[row] = number
    return rows


def check_ratchet_baselines(root: Path, merge_base: str, head: str) -> list[str]:
    """Fail on a rise without a matching one-PR override.

    A key absent at the merge base counts as a rise from 0. A ratchet file
    removed at head fails (it would stop the ratchet). A ratchet file absent at
    the merge base is a new ratchet: its counts become the ceiling once merged
    and are not compared here. Nothing is edited.
    """
    failures: list[str] = []
    try:
        overrides = parse_ratchet_raises(_git_show(root, head, RATCHET_RAISES) or "")
        prior = parse_ratchet_raises(_git_show(root, merge_base, RATCHET_RAISES) or "")
    except CheckFailure as error:
        return str(error).splitlines()
    for row in prior.keys() & overrides.keys():
        failures.append(f"{RATCHET_RAISES}:{overrides[row]}: override was already present at the merge base")
    matched = set()
    paths = sorted(set(ratchet_paths(root, merge_base)) | set(ratchet_paths(root, head)))
    for path in paths:
        base_content = _git_show(root, merge_base, path)
        head_content = _git_show(root, head, path)
        if base_content is None:
            continue
        if head_content is None:
            failures.append(f"{path}: ratchet file removed (it existed at the merge base)")
            continue
        try:
            base_counts = parse_ratchet_counts(f"{path}@merge-base", base_content)
            head_counts = parse_ratchet_counts(path, head_content)
        except CheckFailure as error:
            failures.extend(str(error).splitlines())
            continue
        for key, count in sorted(head_counts.items()):
            before = base_counts.get(key, 0)
            if count > before:
                row = (path, key, count)
                if row in overrides:
                    matched.add(row)
                    continue
                label = key or "count"
                origin = "" if key in base_counts else " (new key, a rise from 0)"
                failures.append(
                    f"{path}: ratchet rose: {label} {before} -> {count}{origin}"
                )
    for row in overrides.keys() - matched:
        failures.append(f"{RATCHET_RAISES}:{overrides[row]}: override matches no rise")
    return sorted(failures)


def run_checks(root: Path, paths: Sequence[str], merge_base: str, head: str) -> None:
    if not re.fullmatch(r"[0-9a-fA-F]{40}", merge_base):
        raise CheckFailure("valid merge-base unavailable for repository checks")
    failures = run_git_diff_check(root, merge_base, head)
    failures.extend(check_present_generated_artifacts(root, paths))
    failures.extend(check_conflict_markers(root, paths))
    failures.extend(check_markdown(root, paths))
    deleted = [relative for relative in paths if not os.path.lexists(root / relative)]
    if deleted:
        failures.extend(
            check_incoming_links_to_deleted(
                root,
                deleted,
                tracked_markdown_paths(root),
            )
        )
    failures.extend(check_added_secrets(read_diff(root, merge_base, head)))
    failures.extend(check_ratchet_baselines(root, merge_base, head))
    if failures:
        raise CheckFailure("\n".join(failures))


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", required=True)
    parser.add_argument("--head", required=True)
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    arguments = build_parser().parse_args(argv)
    root = ci_plan.repository_root()
    diff = ci_plan.resolve_git_diff(root, arguments.base, arguments.head)
    if diff.failed:
        print("repository checks: merge-base diff unavailable", file=sys.stderr)
        return 2
    try:
        run_checks(root, diff.paths, diff.merge_base, arguments.head)
    except CheckFailure as error:
        print(f"repository checks failed:\n{error}", file=sys.stderr)
        return 1
    print(
        "repository checks passed: git diff, conflict markers, added-secret patterns, "
        "generated artifacts, Markdown fences, local links, and ratchet baselines "
        "(no count rose against the merge base)"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
