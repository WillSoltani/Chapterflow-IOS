"""Pins the one-field normalization of `scripts/refresh-fixtures.sh --check`.

The committed iOS contract overlay records the backend trusted-main revision at
generation time (.provenance.committedInputTree.trustedMainRevision). The check
must tolerate that field moving, check its format, and still require every other
byte of the overlay to match a fresh generation.

Every perturbation is derived from the value the overlay holds, and every case runs
on the committed overlay and on a copy with sourceRevisionPhase flipped to the other
allowed phase, so the suite means the same thing whichever of the two phases the
committed overlay records (the branch overlay of W8-CONTRACT-REPIN or the merged
one of W8-TESTFLIGHT Phase C). The phase names appear only in PHASES.

The provenance leaves are enumerated from the overlay itself, so a field the
generator adds later is compared by this suite without editing it. Content cases
perturb the first leaf of every top-level member other than provenance, again
derived from the committed value.
"""

import copy
import importlib.util
import json
import re
import unittest
from json.decoder import scanstring
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUNDLE = ROOT / "contracts/native-ios/v1/contract-bundle.json"
SCRIPT = ROOT / "scripts/refresh-fixtures.sh"
SPEC = importlib.util.spec_from_file_location(
    "compare_contract_overlay", ROOT / "scripts/contracts/compare_contract_overlay.py"
)
overlay = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(overlay)

PHASES = ("committed_backend_branch", "merged_backend")
TRUSTED = ("provenance", "committedInputTree", "trustedMainRevision")
PHASE = ("provenance", "sourceRevisionPhase")
HEX = re.compile(r"[0-9a-f]+")
TIMESTAMP = re.compile(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}")
_WS = " \t\r\n"
_DECODER = json.JSONDecoder()


def _skip(text, i):
    while text[i] in _WS:
        i += 1
    return i


def value_span(text, path):
    """(start, end) of the JSON value at `path`, found by walking the members of each
    object on the way with the stdlib decoder (depth-exact, no regex over the file)."""
    start, end = _skip(text, 0), None
    for key in path:
        assert text[start] == "{", (path, key)
        i = _skip(text, start + 1)
        while True:
            assert text[i] == '"', (path, key, i)
            name, i = scanstring(text, i + 1)
            i = _skip(text, i)
            assert text[i] == ":", (path, key, i)
            i = _skip(text, i + 1)
            end = _DECODER.raw_decode(text, i)[1]
            if name == key:
                start = i
                break
            i = _skip(text, end)
            assert text[i] == ",", f"{key!r} not found on {path}"
            i = _skip(text, i + 1)
    return start, end


def get(document, path):
    text = document.decode()
    start, end = value_span(text, path)
    return json.loads(text[start:end])


def put(document, path, value):
    """Replace the value at `path` with `value` (JSON), keeping every other byte."""
    text = document.decode()
    start, end = value_span(text, path)
    return (text[:start] + json.dumps(value) + text[end:]).encode()


def leaves(node, prefix):
    if isinstance(node, dict):
        for key, child in node.items():
            yield from leaves(child, prefix + (key,))
    else:
        yield prefix


def other_hex(value):
    """The same-length lowercase hex string with its last digit changed."""
    return value[:-1] + ("1" if value[-1] == "0" else "0")


def other_phase(value):
    assert value in PHASES, value
    return next(phase for phase in PHASES if phase != value)


def other_value(value):
    """A different value of the same kind (null becomes a string)."""
    if value is None:
        return "not-null"
    if isinstance(value, bool):
        return not value
    if isinstance(value, (int, float)):
        return value + 1
    if isinstance(value, str):
        if value in PHASES:
            return other_phase(value)
        if HEX.fullmatch(value):
            return other_hex(value)
        if TIMESTAMP.match(value):  # change the last digit of the seconds
            return value[:18] + ("1" if value[18] == "0" else "0") + value[19:]
        return value + "-other"
    if isinstance(value, list):
        return value + [None]
    raise AssertionError(f"unhandled provenance leaf type: {value!r}")


class OverlayCompareTests(unittest.TestCase):
    def setUp(self):
        committed = BUNDLE.read_bytes()
        self.assertEqual(committed.count(b'"trustedMainRevision"'), 1)
        phase = get(committed, PHASE)
        self.assertIn(phase, PHASES)
        flipped = put(committed, PHASE, other_phase(phase))
        # Both allowed phases, whichever one the committed overlay holds.
        self.variants = ((phase, committed), (other_phase(phase), flipped))
        self.assertEqual({get(v, PHASE) for _, v in self.variants}, set(PHASES))

    def assertMatch(self, committed, generated):
        self.assertIsNone(overlay.compare(committed, generated))

    def assertMismatch(self, committed, generated):
        self.assertIsNotNone(overlay.compare(committed, generated))

    def test_identical_overlays_match(self):
        for phase, committed in self.variants:
            with self.subTest(phase=phase):
                self.assertMatch(committed, committed)

    def test_only_trusted_main_revision_moved_matches(self):
        for phase, committed in self.variants:
            with self.subTest(phase=phase):
                moved = put(committed, TRUSTED, other_hex(get(committed, TRUSTED)))
                self.assertNotEqual(moved, committed)
                self.assertMatch(committed, moved)

    def test_every_other_provenance_leaf_is_compared(self):
        for phase, committed in self.variants:
            with self.subTest(phase=phase):
                parsed = json.loads(committed)
                every = set(leaves(parsed["provenance"], ("provenance",)))
                self.assertIn(TRUSTED, every)
                perturbed_paths = set()
                for path in sorted(every - {TRUSTED}):
                    with self.subTest(path=".".join(path)):
                        current = get(committed, path)
                        changed = other_value(current)
                        perturbed = put(committed, path, changed)
                        perturbed_paths.add(path)
                        self.assertNotEqual(perturbed, committed)
                        # Only that leaf moved: the parsed document equals the original with that one leaf set.
                        expected = copy.deepcopy(parsed)
                        node = expected
                        for key in path[:-1]:
                            node = node[key]
                        node[path[-1]] = changed
                        self.assertEqual(json.loads(perturbed), expected)
                        if current is not None:
                            self.assertIs(type(changed), type(current))
                        self.assertMismatch(committed, perturbed)
                # Exhaustive by construction: every leaf of .provenance but the one normalized field.
                self.assertEqual(perturbed_paths | {TRUSTED}, every)

    def test_content_bytes_are_compared(self):
        for phase, committed in self.variants:
            with self.subTest(phase=phase):
                parsed = json.loads(committed)
                # The first leaf of every top-level member but provenance, each changed by its type.
                content = []
                for name, node in parsed.items():
                    if name == "provenance":
                        continue
                    path = next(leaves(node, (name,)), None)
                    if path is not None:
                        content.append(("value " + ".".join(path), put(committed, path, other_value(get(committed, path)))))
                self.assertTrue(content, "the overlay has no content leaf outside provenance")
                tail = committed.rindex(b"}")
                moved = other_hex(get(committed, TRUSTED))
                for label, generated in content + [
                    ("whitespace", committed[:tail] + b" " + committed[tail:]),
                    ("trailing newline", committed.rstrip(b"\n")),
                    ("moved field and a content change", put(content[0][1], TRUSTED, moved)),
                ]:
                    with self.subTest(label=label):
                        self.assertNotEqual(generated, committed)
                        self.assertMismatch(committed, generated)

    def test_trusted_main_revision_format_is_checked(self):
        for phase, committed in self.variants:
            with self.subTest(phase=phase):
                current = get(committed, TRUSTED)
                for bad in ("", current.upper(), current[:39], current + "0", "not-a-sha", None, 0):
                    with self.subTest(bad=bad):
                        broken = put(committed, TRUSTED, bad)
                        self.assertNotEqual(broken, committed)
                        self.assertMismatch(broken, committed)
                        self.assertMismatch(committed, broken)

    def test_missing_field_fails(self):
        for phase, committed in self.variants:
            with self.subTest(phase=phase):
                missing = committed.replace(b'"trustedMainRevision"', b'"trustedMainRevisionX"', 1)
                self.assertNotEqual(missing, committed)
                self.assertMismatch(committed, missing)
                self.assertMismatch(missing, committed)

    def test_duplicated_field_fails(self):
        def doubled(document, first):
            """`document` with a second trustedMainRevision member holding `first` just before the real one."""
            text = document.decode()
            start, _ = value_span(text, TRUSTED)
            line = text.rindex("\n", 0, start) + 1  # the line holding the key
            result = (text[:line] + text[line:start] + json.dumps(first) + ",\n" + text[line:]).encode()
            self.assertEqual(result.count(b'"trustedMainRevision"'), 2)
            return result

        for phase, committed in self.variants:
            with self.subTest(phase=phase):
                current = get(committed, TRUSTED)
                moved = other_hex(current)
                with self.subTest(label="generated doubled"):
                    self.assertMismatch(committed, doubled(committed, current))
                    self.assertMismatch(doubled(committed, current), committed)
                with self.subTest(label="both doubled, the parsed (last) value moved"):
                    # Every byte but the last trustedMainRevision value is equal, so only the
                    # exactly-once guard can reject this pair.
                    both_committed = doubled(committed, current)
                    both_generated = doubled(put(committed, TRUSTED, moved), current)
                    self.assertEqual(json.loads(both_generated)["provenance"]["committedInputTree"]["trustedMainRevision"], moved)
                    self.assertMismatch(both_committed, both_generated)

    def test_refresh_check_uses_the_normalized_compare(self):
        text = SCRIPT.read_text()
        check = text[text.index('if [[ "$mode" == "check" ]]; then'):]
        check = check[: check.index("\nfi\n")]
        self.assertIn("scripts/contracts/compare_contract_overlay.py", check)
        self.assertNotRegex(check, r'cmp -s "\$tmp_first" "\$ios_bundle"')
        self.assertNotRegex(check, r"\bcmp\b")


if __name__ == "__main__":
    unittest.main()
