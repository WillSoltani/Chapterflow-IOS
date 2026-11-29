#!/usr/bin/env python3
"""No test double compiles into the Release binary (CR1-release-binary-hygiene-05).

`TestDoubleGatingTests` holds four pins:

- `test_every_test_double_is_debug_only` (invariant 1): a DEBUG-aware scan of
  every Swift file under `Packages/*/Sources` (except `Packages/Fixtures`, a
  test-only target) finds no declaration of a type named Fake*, Mock*, Spy*,
  Stub* or Preview*, or of the four test-only in-memory stores, outside an
  `#if DEBUG` arm, and no line outside an `#if DEBUG` arm that names one of
  those types. An `#else` arm of `#if DEBUG` counts as outside. The scan tracks
  type names only: a preview helper function that returns a double is proved by
  the Release app build, which fails to compile when a `#Preview` outside DEBUG
  calls a helper that is gated.
- `test_no_production_default_constructs_a_double` (invariant 2): no default
  argument or stored-property initializer outside an `#if DEBUG` arm constructs
  one of those types.
- `test_verifier_flags_double_type_names` (invariant 3): the Release-binary rule
  in `scripts/release/verify_release_archive.py` flags those type names in a
  synthetic `nm` listing and in a synthetic Mach-O's Swift type metadata, flags
  the debug-only bundle artefacts, and fails the verifier (exit 1) end to end.
- `test_allowlist_names_only_sibling_owned_files`: the scan's allowlist names
  only files another wave-6 package owns and gates, each with its reason, and
  every entry still matches an ungated hit (a stale entry is deleted).

Hermetic: reads only this repository, resolved from this file's path; no Xcode,
no network. It refuses a scan that read zero files.
"""

from __future__ import annotations

import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Dict, Iterator, List, Optional, Set, Tuple

ROOT = Path(__file__).resolve().parents[2]
PACKAGES = ROOT / "Packages"
VERIFIER = ROOT / "scripts/release/verify_release_archive.py"

# Files another wave-6 package owns and gates in its own branch. Each entry is
# deleted by the integrator once that package is merged (RULES-DIGEST "Other
# wave-6 co-roots and allowlists"). Never add a file this package can edit.
SIBLING_REASON = "gated by W6-TERMS-ONBOARDING; integrator deletes after merge"
SIBLING_OWNED: Dict[str, str] = {
    "Packages/OnboardingFeature/Sources/OnboardingFeature/OnboardingRepository.swift": "W6-TERMS-ONBOARDING",
    "Packages/OnboardingFeature/Sources/OnboardingFeature/OnboardingFlowView.swift": "W6-TERMS-ONBOARDING",
}
ALLOWLIST: Dict[str, str] = {
    "Packages/OnboardingFeature/Sources/OnboardingFeature/OnboardingRepository.swift": SIBLING_REASON,
    "Packages/OnboardingFeature/Sources/OnboardingFeature/OnboardingFlowView.swift": SIBLING_REASON,
}

DOUBLE_NAME = r"(?:Fake|Mock|Spy|Stub|Preview)[A-Za-z0-9]*|InMemory(?:TokenStore|Keychain|AccountPersistenceLoader|ReviewPromptVersionStore)"
DECLARATION = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|internal|package|private|fileprivate|open|final|nonisolated|indirect)\s+)*"
    r"(?:class|struct|actor|enum)\s+(" + DOUBLE_NAME + r")\b"
)
DEBUG_CONDITION = re.compile(r"DEBUG(\s*&&.*)?|.*&&\s*DEBUG")


def swift_sources() -> List[Path]:
    return [
        path
        for path in sorted(PACKAGES.glob("*/Sources/**/*.swift"))
        if "/Fixtures/" not in path.as_posix() and "/.build/" not in path.as_posix()
    ]


def lines_with_debug_state(text: str) -> Iterator[Tuple[int, str, bool]]:
    """(line number, line, inside an `#if DEBUG` arm) for every non-directive line."""
    stack: List[bool] = []
    for number, line in enumerate(text.split("\n"), 1):
        token = line.strip()
        if token.startswith("#if"):
            condition = token[3:].strip()
            stack.append(bool(DEBUG_CONDITION.fullmatch(condition)) and "!DEBUG" not in condition)
            continue
        if token.startswith("#else") or token.startswith("#elseif"):
            if stack:
                stack[-1] = False
            continue
        if token.startswith("#endif"):
            if stack:
                stack.pop()
            continue
        yield number, line, any(stack)


def code(line: str) -> str:
    return line.split("//")[0]


class Scan:
    """One DEBUG-aware pass over the package sources."""

    def __init__(self) -> None:
        self.files = swift_sources()
        self.texts = {path: path.read_text(encoding="utf-8") for path in self.files}
        # Every double declaration, gated or not: (relative path, line, name, gated).
        self.declarations: List[Tuple[str, int, str, bool]] = []
        for path, text in self.texts.items():
            for number, line, gated in lines_with_debug_state(text):
                match = DECLARATION.match(line)
                if match:
                    self.declarations.append((self.rel(path), number, match.group(1), gated))
        self.names: Set[str] = {name for _, _, name, _ in self.declarations}
        self.reference = re.compile(r"\b(" + "|".join(map(re.escape, sorted(self.names))) + r")\b") if self.names else None

    @staticmethod
    def rel(path: Path) -> str:
        return path.relative_to(ROOT).as_posix()

    def ungated_declarations(self) -> List[Tuple[str, int, str]]:
        return [(rel, number, name) for rel, number, name, gated in self.declarations if not gated]

    def ungated_users(self) -> List[Tuple[str, int, str]]:
        """Lines outside `#if DEBUG` that name a double and are not its declaration."""
        found = []
        if self.reference is None:
            return found
        for path, text in self.texts.items():
            for number, line, gated in lines_with_debug_state(text):
                if gated or DECLARATION.match(line):
                    continue
                match = self.reference.search(code(line))
                if match:
                    found.append((self.rel(path), number, match.group(1)))
        return found

    def ungated_defaults(self) -> List[Tuple[str, int, str]]:
        """Default arguments or property initializers outside DEBUG that construct a double."""
        found = []
        if not self.names:
            return found
        default = re.compile(
            r"\b\w+\s*:\s*[^=(){}]+=\s*(" + "|".join(map(re.escape, sorted(self.names))) + r")\s*[(.]"
        )
        for path, text in self.texts.items():
            for number, line, gated in lines_with_debug_state(text):
                match = None if gated else default.search(code(line))
                if match:
                    found.append((self.rel(path), number, match.group(1)))
        return found


def outside_allowlist(hits: List[Tuple[str, int, str]]) -> List[str]:
    return [f"{rel}:{number}: {name}" for rel, number, name in hits if rel not in ALLOWLIST]


def import_verifier():
    sys.path.insert(0, str(VERIFIER.parent))
    try:
        import verify_release_archive  # noqa: WPS433 (the module under test)
    finally:
        sys.path.remove(str(VERIFIER.parent))
    return verify_release_archive


# -- synthetic Mach-O with Swift type metadata ---------------------------------

def synthetic_swift_macho(types: List[Tuple[str, Optional[str]]]) -> bytes:
    """A 64-bit little-endian arm64 Mach-O whose __TEXT holds `__swift5_types` and a
    type context descriptor (flags, parent, name) per (type name, module name), laid
    out as the Swift runtime does: each `__swift5_types` entry is a direct relative
    pointer to a descriptor, each descriptor's parent is a relative pointer to its
    module's context descriptor (kind 0), and each name field is a relative pointer
    to a NUL-terminated string. A module of None leaves the parent null."""
    header_size, segment_size, section_size = 32, 72, 80
    commands = segment_size + 2 * section_size
    modules = sorted({module for _, module in types if module is not None})
    types_addr = header_size + commands
    const_addr = types_addr + 4 * len(types)
    module_addr = {module: const_addr + 12 * index for index, module in enumerate(modules)}
    type_addr0 = const_addr + 12 * len(modules)
    names_addr = type_addr0 + 12 * len(types)
    names = b""

    def string(value: str) -> int:
        nonlocal names
        address = names_addr + len(names)
        names += value.encode() + b"\0"
        return address

    descriptors = b""
    for module in modules:
        address = module_addr[module]
        descriptors += struct.pack("<Iii", 0, 0, string(module) - (address + 8))
    entries = b""
    for index, (name, module) in enumerate(types):
        address = type_addr0 + 12 * index
        entries += struct.pack("<i", address - (types_addr + 4 * index))
        parent = 0 if module is None else module_addr[module] - (address + 4)
        descriptors += struct.pack("<Iii", 0x51, parent, string(name) - (address + 8))
    body = entries + descriptors + names
    size = types_addr + len(body)
    segment = struct.pack("<II16sQQQQiiII", 0x19, commands, b"__TEXT", 0, size, 0, size, 5, 5, 2, 0)
    section_types = struct.pack(
        "<16s16sQQIIIIIIII", b"__swift5_types", b"__TEXT", types_addr, len(entries), types_addr, 2, 0, 0, 0, 0, 0, 0
    )
    section_const = struct.pack(
        "<16s16sQQIIIIIIII", b"__const", b"__TEXT", const_addr, len(descriptors) + len(names), const_addr, 2, 0, 0, 0, 0, 0, 0
    )
    header = struct.pack("<IiiIIIII", 0xFEEDFACF, 0x0100000C, 0, 2, 1, commands, 0, 0)
    return header + segment + section_types + section_const + body


def write_app(root: Path, executable: bytes, extra: Dict[str, bytes] = None) -> Path:
    app = root / "ChapterFlow.app"
    app.mkdir(parents=True)
    with (app / "Info.plist").open("wb") as handle:
        plistlib.dump(
            {
                "CFBundleExecutable": "ChapterFlow",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "ITSAppUsesNonExemptEncryption": False,
            },
            handle,
        )
    (app / "ChapterFlow").write_bytes(executable)
    for rel, payload in (extra or {}).items():
        (app / rel).parent.mkdir(parents=True, exist_ok=True)
        (app / rel).write_bytes(payload)
    return app


# The listing `nm -U <executable> | swift-demangle` prints for a Release build.
SYNTHETIC_NM_LISTING = """\
0000000100004000 T _main
0000000100123450 s nominal type descriptor for AIFeature.FakeAudioRepository
0000000100123460 s nominal type descriptor for PaywallFeature.(PreviewSKService in _5F3A2B7C9D1E4F60)
0000000100123470 s nominal type descriptor for Networking.MockAPIClient.Stub
0000000100123480 s nominal type descriptor for Persistence.InMemoryTokenStore
0000000100123490 s nominal type descriptor for AIFeature.MiniPlayerBar
00000001001234a0 s nominal type descriptor for AIFeature.(unique name #1 of PreviewRegistry in $s9AIFeature33_ABCLl7PreviewfMf_)
00000001001234b0 s protocol conformance descriptor for AIFeature.Foo : DeveloperToolsSupport.PreviewRegistry in AIFeature
00000001001234c0 s nominal type descriptor for CoreKit.ReviewPromptVersionStore
00000001001234d0 t type metadata accessor for SwiftUI.PreviewModifier
00000001001234e0 s nominal type descriptor for Sentry.SentryMaskingPreviewView.(PreviewRenderer in _52E5225AC8B1B69B)
"""


class TestDoubleGatingTests(unittest.TestCase):
    """CR1-release-binary-hygiene-05: invariants 1-3 and the sibling allowlist."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.scan = Scan()

    def test_every_test_double_is_debug_only(self) -> None:
        self.assertGreater(len(self.scan.files), 0, "the scan read zero files: it certifies nothing")
        self.assertGreater(len(self.scan.declarations), 0, "the scan found no double at all: it certifies nothing")
        declarations = outside_allowlist(self.scan.ungated_declarations())
        users = outside_allowlist(self.scan.ungated_users())
        self.assertEqual(
            declarations,
            [],
            f"{len(declarations)} test-double declaration(s) outside #if DEBUG:\n" + "\n".join(declarations),
        )
        self.assertEqual(
            users,
            [],
            f"{len(users)} line(s) outside #if DEBUG name a test double:\n" + "\n".join(users),
        )

    def test_no_production_default_constructs_a_double(self) -> None:
        self.assertGreater(len(self.scan.files), 0, "the scan read zero files: it certifies nothing")
        defaults = outside_allowlist(self.scan.ungated_defaults())
        self.assertEqual(
            defaults,
            [],
            "a default outside #if DEBUG constructs a test double:\n" + "\n".join(defaults),
        )

    def test_verifier_flags_double_type_names(self) -> None:
        verifier = import_verifier()
        # 1. Every double the source scan finds is a name the binary rule matches.
        self.assertGreater(len(self.scan.names), 0)
        for name in sorted(self.scan.names):
            with self.subTest(declared=name):
                self.assertIsNotNone(verifier.DOUBLE_TYPE_NAME.fullmatch(name))
        for name in ("MiniPlayerBar", "ReviewPromptVersionStore", "InMemoryCache", "PreviewRegistry.Type", "$s9AIFeature"):
            with self.subTest(production=name):
                self.assertIsNone(verifier.DOUBLE_TYPE_NAME.fullmatch(name))

        # 2. nm symbols: defined nominal type descriptors, demangled.
        self.assertEqual(
            verifier.double_types_in_nm_listing(SYNTHETIC_NM_LISTING.splitlines()),
            {"FakeAudioRepository", "PreviewSKService", "MockAPIClient", "Stub", "InMemoryTokenStore"},
        )
        self.assertEqual(verifier.double_types_in_nm_listing([]), set())

        # 3. Swift type-name strings from __swift5_types (they survive symbol stripping),
        #    attributed to the module their parent chain ends in.
        binary = synthetic_swift_macho(
            [("MiniPlayerBar", "AIFeature"), ("FakeLibraryRepository", "LibraryFeature"), ("Stub", None), ("PreviewRenderer", "Sentry")]
        )
        self.assertEqual(
            verifier.swift_type_names(binary, "synthetic"),
            {"MiniPlayerBar", "FakeLibraryRepository", "Stub", "PreviewRenderer"},
        )
        self.assertEqual(
            {(name, module) for name, module in verifier.swift_types(binary, "synthetic") if module},
            {("FakeLibraryRepository", "LibraryFeature"), ("PreviewRenderer", "Sentry")},
        )
        self.assertEqual(verifier.swift_type_names(synthetic_swift_macho([]), "synthetic"), set())
        self.assertEqual(verifier.swift_type_names(b"synthetic, not a Mach-O\n", "synthetic"), set())
        # Our modules come from this repository; a third-party SDK's module is not one of them.
        modules = verifier.own_modules(["ChapterFlow"])
        self.assertTrue({"AIFeature", "LibraryFeature", "Networking", "OnboardingFeature", "ChapterFlow"} <= modules)
        self.assertNotIn("Sentry", modules)

        # 4. End to end: the verifier exits 1 on a double or a debug artefact and 0 when clean.
        tmp = Path(tempfile.mkdtemp(prefix="cf-double-gating-"))
        self.addCleanup(shutil.rmtree, tmp, True)

        def verify(app: Path) -> subprocess.CompletedProcess:
            return subprocess.run(
                [sys.executable, str(VERIFIER), "--app", str(app), "--expect-version", "1.0", "--expect-build", "1"],
                capture_output=True,
                text=True,
                timeout=60,
                check=False,
            )

        clean = verify(
            write_app(
                tmp / "clean",
                synthetic_swift_macho([("MiniPlayerBar", "AIFeature"), ("SessionManager", "AuthKit"), ("PreviewRenderer", "Sentry")]),
            )
        )
        self.assertEqual(clean.returncode, 0, clean.stdout + clean.stderr)
        dirty = verify(
            write_app(
                tmp / "dirty",
                synthetic_swift_macho([("MiniPlayerBar", "AIFeature"), ("FakeAudioRepository", "AIFeature"), ("StubOrphan", None)]),
                {
                    "PlugIns/ShareExtension.appex/Info.plist": plistlib.dumps(
                        {"CFBundleExecutable": "ShareExtension", "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1"}
                    ),
                    "PlugIns/ShareExtension.appex/ShareExtension": synthetic_swift_macho([("SpyNotificationCenter", "ShareExtension")]),
                    "Products.storekit": b"{}",
                    "__preview.dylib": b"",
                    "ChapterFlow.debug.dylib": b"",
                },
            )
        )
        self.assertEqual(dirty.returncode, 1, dirty.stdout + dirty.stderr)
        self.assertEqual(
            set(re.findall(r"^((?:test-double-type|debug-artefact): \S+: \S+)$", dirty.stdout, re.M)),
            {
                "test-double-type: ChapterFlow: FakeAudioRepository",
                "test-double-type: ChapterFlow: StubOrphan",
                "test-double-type: PlugIns/ShareExtension.appex/ShareExtension: SpyNotificationCenter",
                "debug-artefact: Products.storekit: Products.storekit",
                "debug-artefact: __preview.dylib: __preview.dylib",
                "debug-artefact: ChapterFlow.debug.dylib: ChapterFlow.debug.dylib",
            },
        )
        self.assertNotIn("test-double-type", verifier.ALLOWLISTABLE_RULES)
        self.assertNotIn("debug-artefact", verifier.ALLOWLISTABLE_RULES)

    def test_allowlist_names_only_sibling_owned_files(self) -> None:
        for rel, reason in ALLOWLIST.items():
            with self.subTest(entry=rel):
                self.assertIn(rel, SIBLING_OWNED, "the allowlist may name only a file a sibling package owns")
                self.assertEqual(reason, SIBLING_REASON)
                self.assertTrue((ROOT / rel).is_file(), "an allowlisted file must exist")
        hits = self.scan.ungated_declarations() + self.scan.ungated_users()
        hit_files = {rel for rel, _, _ in hits}
        for rel in ALLOWLIST:
            with self.subTest(still_needed=rel):
                self.assertIn(rel, hit_files, "this entry matches nothing any more: the integrator deletes it")


if __name__ == "__main__":
    unittest.main()
