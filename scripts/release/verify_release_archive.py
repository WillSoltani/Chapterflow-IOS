#!/usr/bin/env python3
"""Verify a built ChapterFlow.app (and the prepared ExportOptions.plist) before export.

Usage:
  python3 scripts/release/verify_release_archive.py --app <path/to/ChapterFlow.app> \
      --expect-version X.Y.Z --expect-build N [--config-check] \
      [--export-options <path/to/ExportOptions.plist>] [--dsyms <path/to/xcarchive/dSYMs>] \
      [--allowlist <path>]

Exit 0: clean. Exit 1: violations, one per line on stdout as
`<rule>: <bundle-relative path>: <field or name>`. Exit 2: usage error, or a
bundle, plist or linkage probe that cannot be read (unknown is never clean).
No line ever carries a value.

Always on:
- `encryption-declaration`: the app Info.plist has ITSAppUsesNonExemptEncryption
  as boolean false (CL-146, OD-23).
- `version-mismatch`: the app and every PlugIns/*.appex carry exactly the
  expected CFBundleShortVersionString and CFBundleVersion (CL-064).
- `framework-min-os` / `framework-unloaded`: every Frameworks/*.framework in the
  app and in each appex has MinimumOSVersion <= the deployment target (18.0) and
  is linked (`otool -L`) by some Mach-O in the bundle other than itself
  (CR1-release-binary-hygiene-06). Matches in the allowlist are printed as
  `allowlisted <rule>: <path>: <field>` and do not fail.
`--config-check` (CL-008 invariant 3): the eight built configuration keys pass
the release config writer's rules (imported from write_release_xcconfig, so the
two rule sets are one; `config-<category>`), and SKAnnualUpfrontProductID is
empty (OD-05).
`--export-options` (CL-008 invariant 6): `teamID` is present, not a template or
placeholder, not TEAM_ID_PLACEHOLDER, and a 10-character Apple Team ID
(`export-team-id`).
`--dsyms` (NL-release-pipeline-08): the archive's dSYMs directory holds
`ChapterFlow.app.dSYM` and one `<name>.appex.dSYM` for each PlugIns/*.appex
(`dsym-missing`), and every LC_UUID of each of those bundles' executables (one
per architecture slice) appears in a Mach-O under that dSYM's
Contents/Resources/DWARF/ (`dsym-uuid-mismatch`). Other dSYMs in the directory
(for example a build plugin's) are ignored; embedded frameworks are not
checked. An executable whose LC_UUID cannot be read, or a missing directory,
exits 2. dSYM rules are never allowlistable.

Always on, never allowlistable (CR1-release-binary-hygiene-05, invariant 3):
- `test-double-type`: the app executable and every PlugIns/*.appex executable
  hold no Swift type named Fake*, Mock*, Spy*, Stub* or Preview*, nor
  InMemoryTokenStore, InMemoryKeychain, InMemoryAccountPersistenceLoader or
  InMemoryReviewPromptVersionStore (`DOUBLE_TYPE_NAME`). It reads both sources
  of a Swift type name in a Mach-O: the type-name strings the Swift runtime
  keeps for every type in `__TEXT,__swift5_types` (they survive symbol
  stripping, so an archive is covered), and, when the executable still has a
  symbol table, the defined nominal type descriptor symbols from `nm -U`,
  demangled by `swift-demangle`. Only types declared in this repository's own
  modules count (`own_modules`: Packages/*/Sources/* and the app's
  and extensions' modules), so a third-party type such as the Sentry SDK's
  private `PreviewRenderer` does not; a type whose module cannot be read counts
  (fail closed). A type the linker dead-stripped is in neither source and is
  not in the binary. A file that is not a Mach-O holds no Swift type and gives
  nothing to read; an unreadable Mach-O or a failed probe exits 2.
- `debug-artefact`: the bundle holds no `*.storekit`, `__preview.dylib` or
  `*.debug.dylib` file.

`--test-linkage-map` is a test-only seam: it replaces the otool probe with a JSON
map of bundle-relative Mach-O path -> linked install names, and says so on
stderr. The release workflow never passes it.
"""

from __future__ import annotations

import argparse
import json
import plistlib
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Set, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
import write_release_xcconfig as config_rules  # noqa: E402  (one rule set with the writer)

DEPLOYMENT_TARGET: Tuple[int, ...] = (18, 0)
DEFAULT_ALLOWLIST = Path(__file__).resolve().parent / "verifier-allowlist.json"
ALLOWLISTABLE_RULES = frozenset({"framework-min-os", "framework-unloaded"})

# Built Info.plist key for each xcconfig key (Config/Info.plist expansions).
PLIST_KEYS: Dict[str, str] = {
    "API_BASE_URL": "APIBaseURL",
    "COGNITO_REGION": "CognitoRegion",
    "COGNITO_USER_POOL_ID": "CognitoUserPoolID",
    "COGNITO_CLIENT_ID": "CognitoClientID",
    "COGNITO_DOMAIN": "CognitoDomain",
    "SENTRY_DSN": "SentryDSN",
    "SK_MONTHLY_PRODUCT_ID": "SKMonthlyProductID",
    "SK_ANNUAL_PRODUCT_ID": "SKAnnualProductID",
}
UPFRONT_PLIST_KEY = "SKAnnualUpfrontProductID"
ENCRYPTION_KEY = "ITSAppUsesNonExemptEncryption"
VERSION_KEYS = ("CFBundleShortVersionString", "CFBundleVersion")
TEAM_ID_PLACEHOLDER = "TEAM_ID_PLACEHOLDER"
TEAM_ID_PATTERN = re.compile(r"[A-Z0-9]{10}")
VERSION_PATTERN = re.compile(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?")
BUILD_PATTERN = re.compile(r"[1-9][0-9]*")
MACHO_MAGICS = frozenset({
    bytes.fromhex("feedface"), bytes.fromhex("cefaedfe"),
    bytes.fromhex("feedfacf"), bytes.fromhex("cffaedfe"),
    bytes.fromhex("cafebabe"), bytes.fromhex("bebafeca"),
    bytes.fromhex("cafebabf"), bytes.fromhex("bfbafeca"),
})

LC_UUID = 0x1B
# Thin Mach-O magic (as read from the file) -> (struct byte order, header size).
THIN_MACHO = {
    bytes.fromhex("feedface"): (">", 28), bytes.fromhex("cefaedfe"): ("<", 28),
    bytes.fromhex("feedfacf"): (">", 32), bytes.fromhex("cffaedfe"): ("<", 32),
}
# Fat (universal) magic -> fat_arch entry layout (always big-endian).
FAT_MACHO = {bytes.fromhex("cafebabe"): ">iiIII", bytes.fromhex("cafebabf"): ">iiQQII"}
MAX_FAT_SLICES = 32

# Invariant 1 type names of CR1-release-binary-hygiene-05 (scripts/tests/test_ci_test_double_gating.py).
DOUBLE_TYPE_NAME = re.compile(
    r"(?:Fake|Mock|Spy|Stub|Preview)[A-Za-z0-9]*"
    r"|InMemory(?:TokenStore|Keychain|AccountPersistenceLoader|ReviewPromptVersionStore)"
)
DEBUG_ARTEFACTS = re.compile(r".*\.storekit|__preview\.dylib|.*\.debug\.dylib")
LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x2
SWIFT_TYPES_SECTION = b"__swift5_types"
MAX_TYPE_NAME = 1024
MAX_CONTEXT_DEPTH = 32
REPO_ROOT = Path(__file__).resolve().parents[2]
NOMINAL_DESCRIPTOR = "nominal type descriptor for "

Violation = Tuple[str, str, str]


class Unreadable(Exception):
    """The bundle, a plist or the linkage probe could not be read: exit 2."""


def load_plist(path: Path, label: str) -> dict:
    try:
        with path.open("rb") as handle:
            payload = plistlib.load(handle)
    except (OSError, plistlib.InvalidFileException, ValueError) as error:
        raise Unreadable(f"cannot read {label}: {type(error).__name__}") from None
    if not isinstance(payload, dict):
        raise Unreadable(f"{label} is not a dictionary plist")
    return payload


def parse_version(value: object) -> Optional[Tuple[int, ...]]:
    if not isinstance(value, str) or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){0,2}", value.strip()):
        return None
    parts = tuple(int(part) for part in value.strip().split("."))
    return parts + (0,) * (3 - len(parts))


def check_encryption(app_plist: dict) -> List[Violation]:
    value = app_plist.get(ENCRYPTION_KEY)
    if value is False:  # boolean false only; never 0, "NO" or a missing key
        return []
    return [("encryption-declaration", "Info.plist", ENCRYPTION_KEY)]


def check_versions(rel: str, plist: dict, version: str, build: str) -> List[Violation]:
    found = []
    for key, expected in zip(VERSION_KEYS, (version, build)):
        if plist.get(key) != expected:
            found.append(("version-mismatch", rel, key))
    return found


def check_config(app_plist: dict) -> List[Violation]:
    values = {key: app_plist.get(plist_key) for key, plist_key in PLIST_KEYS.items()}
    found = [
        (f"config-{category}", "Info.plist", PLIST_KEYS[key])
        for key, category in config_rules.config_issues(values)
    ]
    upfront = app_plist.get(UPFRONT_PLIST_KEY)
    if upfront is None:
        found.append(("config-missing", "Info.plist", UPFRONT_PLIST_KEY))
    elif not isinstance(upfront, str) or upfront.strip():
        found.append(("config-not-empty", "Info.plist", UPFRONT_PLIST_KEY))
    return found


def check_export_options(path: Path) -> List[Violation]:
    payload = load_plist(path, "--export-options")
    team_id = payload.get("teamID")
    ok = (
        isinstance(team_id, str)
        and config_rules.preliminary_issue(team_id) is None
        and team_id.strip() != TEAM_ID_PLACEHOLDER
        and TEAM_ID_PATTERN.fullmatch(team_id.strip()) is not None
    )
    return [] if ok else [("export-team-id", path.name, "teamID")]


def bundle_rel(app: Path, path: Path) -> str:
    return path.relative_to(app).as_posix()


def is_macho(path: Path) -> bool:
    try:
        with path.open("rb") as handle:
            return handle.read(4) in MACHO_MAGICS
    except OSError as error:
        raise Unreadable(f"cannot read {path.name}: {type(error).__name__}") from None


def otool_linkage(app: Path) -> Dict[str, List[str]]:
    """bundle-relative Mach-O path -> install names from `otool -L` (real probe)."""
    machos = [p for p in sorted(app.rglob("*")) if p.is_file() and not p.is_symlink() and is_macho(p)]
    if not machos:
        raise Unreadable("no Mach-O found in the bundle; linkage is unknown")
    otool = shutil.which("otool")
    if otool is None:
        raise Unreadable("otool not found on PATH; framework linkage is unknown")
    linkage: Dict[str, List[str]] = {}
    for path in machos:
        try:
            result = subprocess.run(
                [otool, "-L", str(path)], capture_output=True, text=True, timeout=120, check=False
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            raise Unreadable(f"otool failed on {bundle_rel(app, path)}: {type(error).__name__}") from None
        if result.returncode != 0:
            raise Unreadable(f"otool -L exited {result.returncode} on {bundle_rel(app, path)}")
        names = []
        for line in result.stdout.splitlines():
            if line.startswith(("\t", " ")):
                names.append(line.strip().split(" (compatibility version", 1)[0].strip())
        linkage[bundle_rel(app, path)] = names
    return linkage


def stub_linkage(app: Path, map_path: Path) -> Dict[str, List[str]]:
    try:
        payload = json.loads(map_path.read_text())
    except (OSError, ValueError) as error:
        raise Unreadable(f"cannot read --test-linkage-map: {type(error).__name__}") from None
    if not isinstance(payload, dict) or not all(
        isinstance(k, str) and isinstance(v, list) and all(isinstance(n, str) for n in v)
        for k, v in payload.items()
    ):
        raise Unreadable("--test-linkage-map must map paths to lists of install names")
    for rel in payload:
        if not (app / rel).is_file():
            raise Unreadable("--test-linkage-map names a file that is not in the bundle")
    return payload


def slice_uuid(handle, offset: int, label: str) -> str:
    """The LC_UUID of the thin Mach-O at `offset` (exactly one is required)."""
    handle.seek(offset)
    magic = handle.read(4)
    if magic not in THIN_MACHO:
        raise Unreadable(f"{label} is not a Mach-O")
    order, header_size = THIN_MACHO[magic]
    header = magic + handle.read(header_size - 4)
    if len(header) != header_size:
        raise Unreadable(f"{label} has a truncated Mach-O header")
    ncmds, sizeofcmds = struct.unpack(order + "II", header[16:24])
    commands = handle.read(sizeofcmds)
    if len(commands) != sizeofcmds:
        raise Unreadable(f"{label} has truncated load commands")
    uuids: List[str] = []
    position = 0
    for _ in range(ncmds):
        if position + 8 > len(commands):
            raise Unreadable(f"{label} has truncated load commands")
        command, size = struct.unpack(order + "II", commands[position:position + 8])
        if size < 8 or position + size > len(commands):
            raise Unreadable(f"{label} has a malformed load command")
        if command == LC_UUID:
            if size < 24:
                raise Unreadable(f"{label} has a malformed LC_UUID")
            uuids.append(commands[position + 8:position + 24].hex().upper())
        position += size
    if len(uuids) != 1:
        raise Unreadable(f"{label} has {len(uuids)} LC_UUID load commands, not 1")
    return uuids[0]


def macho_uuids(path: Path, label: str) -> Set[str]:
    """Every architecture slice's LC_UUID of a thin or fat Mach-O (unknown is never empty)."""
    try:
        with path.open("rb") as handle:
            magic = handle.read(4)
            if magic not in FAT_MACHO:
                return {slice_uuid(handle, 0, label)}
            raw = handle.read(4)
            count = struct.unpack(">I", raw)[0] if len(raw) == 4 else 0
            if not 0 < count <= MAX_FAT_SLICES:
                raise Unreadable(f"{label} has an unreadable fat header")
            entry = struct.Struct(FAT_MACHO[magic])
            offsets = []
            for _ in range(count):
                raw = handle.read(entry.size)
                if len(raw) != entry.size:
                    raise Unreadable(f"{label} has a truncated fat header")
                offsets.append(entry.unpack(raw)[2])
            return {slice_uuid(handle, offset, label) for offset in offsets}
    except OSError as error:
        raise Unreadable(f"cannot read {label}: {type(error).__name__}") from None


def dsym_uuids(dsym: Path) -> Set[str]:
    """LC_UUIDs of the Mach-O files under <name>.dSYM/Contents/Resources/DWARF/ (a bad file adds none)."""
    found: Set[str] = set()
    dwarf = dsym / "Contents" / "Resources" / "DWARF"
    for path in sorted(p for p in dwarf.glob("*") if p.is_file()) if dwarf.is_dir() else []:
        try:
            found |= macho_uuids(path, f"{dsym.name}/{path.name}")
        except Unreadable:
            continue  # a payload whose UUID cannot be read symbolicates nothing: the match below fails
    return found


def check_dsyms(app: Path, app_plist: dict, appexes: List[Path], dsyms: Path) -> Tuple[List[Violation], int]:
    if not dsyms.is_dir():
        raise Unreadable("--dsyms is not a directory")
    bundles = [(app, app_plist, "Info.plist")] + [
        (appex, load_plist(appex / "Info.plist", f"{bundle_rel(app, appex)}/Info.plist"), f"{bundle_rel(app, appex)}/Info.plist")
        for appex in appexes
    ]
    found: List[Violation] = []
    for bundle, plist, plist_label in bundles:
        executable = plist.get("CFBundleExecutable")
        if not isinstance(executable, str) or not executable.strip() or "/" in executable:
            raise Unreadable(f"{plist_label} has no usable CFBundleExecutable")
        binary = bundle / executable
        rel = bundle_rel(app, binary)
        if not binary.is_file():
            raise Unreadable(f"{rel} is not in the bundle")
        expected = macho_uuids(binary, rel)
        dsym = dsyms / f"{bundle.name}.dSYM"
        if not dsym.is_dir():
            found.append(("dsym-missing", rel, dsym.name))
        elif not expected <= dsym_uuids(dsym):
            found.append(("dsym-uuid-mismatch", rel, dsym.name))
    return found, len(bundles) - 1


def macho_slices(data: bytes, label: str) -> List[Tuple[int, str, int]]:
    """(offset, struct byte order, header size) of every 64-bit slice; [] for a file that is not a Mach-O."""
    magic = data[:4]
    if magic in FAT_MACHO:
        entry = struct.Struct(FAT_MACHO[magic])
        count = struct.unpack(">I", data[4:8])[0] if len(data) >= 8 else 0
        if not 0 < count <= MAX_FAT_SLICES or len(data) < 8 + count * entry.size:
            raise Unreadable(f"{label} has an unreadable fat header")
        offsets = [entry.unpack_from(data, 8 + index * entry.size)[2] for index in range(count)]
        slices = []
        for offset in offsets:
            slices += [(offset + inner, order, size) for inner, order, size in macho_slices(data[offset:], label)]
        return slices
    if magic in (bytes.fromhex("feedfacf"), bytes.fromhex("cffaedfe")):
        order, size = THIN_MACHO[magic]
        return [(0, order, size)]
    if magic in THIN_MACHO:
        raise Unreadable(f"{label} is a 32-bit Mach-O; its Swift types are unknown")
    return []


def load_commands(data: bytes, offset: int, order: str, header_size: int, label: str) -> List[Tuple[int, bytes]]:
    if len(data) < offset + header_size:
        raise Unreadable(f"{label} has a truncated Mach-O header")
    ncmds, sizeofcmds = struct.unpack_from(order + "II", data, offset + 16)
    start = offset + header_size
    if len(data) < start + sizeofcmds:
        raise Unreadable(f"{label} has truncated load commands")
    commands, position = [], start
    for _ in range(ncmds):
        if position + 8 > start + sizeofcmds:
            raise Unreadable(f"{label} has truncated load commands")
        command, size = struct.unpack_from(order + "II", data, position)
        if size < 8 or position + size > start + sizeofcmds:
            raise Unreadable(f"{label} has a malformed load command")
        commands.append((command, data[position:position + size]))
        position += size
    return commands


def swift_types(data: bytes, label: str) -> Set[Tuple[str, Optional[str]]]:
    """(type name, module name) for every entry of each slice's __swift5_types.

    Each entry is a direct relative pointer to a type context descriptor (flags,
    parent, name). The module is found by following the parent pointers to the
    module context (kind 0); it is None when a parent is indirect (in another
    image) or the chain does not end in a module, so the caller can fail closed.
    """
    found: Set[Tuple[str, Optional[str]]] = set()
    for offset, order, header_size in macho_slices(data, label):
        segments, types = [], None
        for command, body in load_commands(data, offset, order, header_size, label):
            if command != LC_SEGMENT_64:
                continue
            if len(body) < 72:
                raise Unreadable(f"{label} has a malformed segment")
            vmaddr, _, fileoff, filesize, _, _, nsects, _ = struct.unpack_from(order + "QQQQiiII", body, 24)
            segments.append((vmaddr, fileoff, filesize))
            if len(body) < 72 + nsects * 80:
                raise Unreadable(f"{label} has a malformed segment")
            for index in range(nsects):
                sectname = body[72 + index * 80:72 + index * 80 + 16].rstrip(b"\0")
                if sectname == SWIFT_TYPES_SECTION:
                    types = struct.unpack_from(order + "QQI", body, 72 + index * 80 + 32)

        def file_offset(address: int) -> int:
            for vmaddr, fileoff, filesize in segments:
                if vmaddr <= address < vmaddr + filesize:
                    return offset + fileoff + (address - vmaddr)
            raise Unreadable(f"{label} has a Swift type pointer outside its segments")

        def int32(address: int) -> int:
            position = file_offset(address)
            if position + 4 > len(data):
                raise Unreadable(f"{label} has a truncated Swift type descriptor")
            return struct.unpack_from(order + "i", data, position)[0]

        def name_of(descriptor: int) -> str:
            start = file_offset(descriptor + 8 + int32(descriptor + 8))
            end = data.find(b"\0", start, start + MAX_TYPE_NAME)
            if end < 0:
                raise Unreadable(f"{label} has an unterminated Swift type name")
            return data[start:end].decode("utf-8", "replace")

        def module_of(descriptor: int) -> Optional[str]:
            for _ in range(MAX_CONTEXT_DEPTH):
                parent = int32(descriptor + 4)
                if parent == 0 or parent & 1:
                    return None  # no parent, or one in another image: unknown
                descriptor = descriptor + 4 + parent
                if int32(descriptor) & 0x1F == 0:  # ContextDescriptorKind.module
                    return name_of(descriptor)
            return None

        if types is None:
            continue
        address, size, _ = types
        for entry in range(address, address + size - size % 4, 4):
            relative = int32(entry)
            if relative & 3:
                raise Unreadable(f"{label} has an indirect __swift5_types entry; its type name is unknown")
            descriptor = entry + relative
            name = name_of(descriptor)
            found.add((name, module_of(descriptor) if DOUBLE_TYPE_NAME.fullmatch(name) else None))
    return found


def swift_type_names(data: bytes, label: str) -> Set[str]:
    """Every type name in each slice's __swift5_types."""
    return {name for name, _ in swift_types(data, label)}


def own_modules(executables: Iterable[str] = ()) -> Set[str]:
    """This repository's Swift modules: every Packages/*/Sources/* target, plus the app's and extensions'
    own modules, named after their executables (SharedExtensionKit's files compile into the extensions).
    A third-party type, such as a private `PreviewRenderer` inside the Sentry SDK, is not one of ours
    and is not a test double of this app."""
    modules = {path.name for path in REPO_ROOT.glob("Packages/*/Sources/*") if path.is_dir()}
    if not modules:
        raise Unreadable("no Swift module found under the repository; the app's own types are unknown")
    return modules | set(executables)


def has_symbol_table(data: bytes, label: str) -> bool:
    for offset, order, header_size in macho_slices(data, label):
        for command, body in load_commands(data, offset, order, header_size, label):
            if command == LC_SYMTAB and len(body) >= 24 and struct.unpack_from(order + "I", body, 12)[0] > 0:
                return True
    return False


def double_types_in_nm_listing(lines: Iterable[str], modules: Optional[Set[str]] = None) -> Set[str]:
    """Double type names among the nominal type descriptors of a demangled `nm -U` listing, counting
    only types declared in one of `modules` (default: this repository's own modules)."""
    modules = own_modules() if modules is None else modules
    found: Set[str] = set()
    for line in lines:
        if NOMINAL_DESCRIPTOR not in line:
            continue
        entity = line.split(NOMINAL_DESCRIPTOR, 1)[1].strip()
        if "macro expansion" in entity or "unique name" in entity:
            continue  # a #Preview registry the compiler generated, never a declared type
        owner = re.match(r"(?:\(extension in ([A-Za-z_][A-Za-z0-9_]*)\):)?([A-Za-z_][A-Za-z0-9_]*)", entity)
        if owner is None or (owner.group(1) or owner.group(2)) not in modules:
            continue
        # Each component after the module: `.Name`, or `(Name in _HASH)` for a private type.
        for name in re.findall(r"[.(]([A-Za-z_][A-Za-z0-9_]*)", entity):
            if DOUBLE_TYPE_NAME.fullmatch(name):
                found.add(name)
    return found


def tool(name: str) -> List[str]:
    found = shutil.which(name)
    if found:
        return [found]
    xcrun = shutil.which("xcrun")
    if xcrun:
        return [xcrun, name]
    raise Unreadable(f"{name} not found on PATH; the symbol table cannot be read")


def nm_double_types(path: Path, label: str, modules: Set[str]) -> Set[str]:
    """The double type names among the executable's defined, demangled nominal type descriptors."""
    try:
        listing = subprocess.run(tool("nm") + ["-U", str(path)], capture_output=True, text=True, timeout=600, check=False)
        if listing.returncode != 0:
            raise Unreadable(f"nm -U exited {listing.returncode} on {label}")
        mangled = [line.split()[-1] for line in listing.stdout.splitlines() if line.strip().endswith("Mn")]
        if not mangled:
            return set()
        demangled = subprocess.run(
            tool("swift-demangle"), input="\n".join(mangled) + "\n", capture_output=True, text=True, timeout=600, check=False
        )
        if demangled.returncode != 0:
            raise Unreadable(f"swift-demangle exited {demangled.returncode} on {label}")
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Unreadable(f"the symbol probe failed on {label}: {type(error).__name__}") from None
    return double_types_in_nm_listing(demangled.stdout.splitlines(), modules)


def check_test_doubles(app: Path, app_plist: dict, appexes: List[Path]) -> List[Violation]:
    """Invariant 3: no double type in the app or extension executables; no debug artefact in the bundle."""
    found: List[Violation] = []
    bundles = [(app, app_plist, "Info.plist")] + [
        (appex, load_plist(appex / "Info.plist", f"{bundle_rel(app, appex)}/Info.plist"), f"{bundle_rel(app, appex)}/Info.plist")
        for appex in appexes
    ]
    executables = []
    for _, plist, plist_label in bundles:
        executable = plist.get("CFBundleExecutable")
        if not isinstance(executable, str) or not executable.strip() or "/" in executable:
            raise Unreadable(f"{plist_label} has no usable CFBundleExecutable")
        executables.append(executable)
    modules = own_modules(executables)
    for (bundle, _, _), executable in zip(bundles, executables):
        binary = bundle / executable
        rel = bundle_rel(app, binary)
        try:
            data = binary.read_bytes()
        except OSError as error:
            raise Unreadable(f"cannot read {rel}: {type(error).__name__}") from None
        # A double declared in one of our modules, or one whose module cannot be read (fail closed).
        names = {
            name for name, module in swift_types(data, rel)
            if DOUBLE_TYPE_NAME.fullmatch(name) and (module is None or module in modules)
        }
        if has_symbol_table(data, rel):
            names |= nm_double_types(binary, rel, modules)
        found += [("test-double-type", rel, name) for name in sorted(names)]
    for path in sorted(app.rglob("*")):
        if DEBUG_ARTEFACTS.fullmatch(path.name):
            found.append(("debug-artefact", bundle_rel(app, path), path.name))
    return found


def embedded_frameworks(app: Path) -> List[Path]:
    containers = [app] + sorted(p for p in (app / "PlugIns").glob("*.appex") if p.is_dir())
    found: List[Path] = []
    for container in containers:
        found.extend(sorted(p for p in (container / "Frameworks").glob("*.framework") if p.is_dir()))
    return found


def check_frameworks(app: Path, frameworks: List[Path], linkage: Dict[str, List[str]]) -> List[Violation]:
    found: List[Violation] = []
    for framework in frameworks:
        rel = bundle_rel(app, framework)
        plist = load_plist(framework / "Info.plist", f"{rel}/Info.plist")
        name = framework.name[: -len(".framework")]
        executable = plist.get("CFBundleExecutable") if isinstance(plist.get("CFBundleExecutable"), str) else name
        min_os = parse_version(plist.get("MinimumOSVersion"))
        target = DEPLOYMENT_TARGET + (0,) * (3 - len(DEPLOYMENT_TARGET))
        if min_os is None or min_os > target:
            found.append(("framework-min-os", rel, "MinimumOSVersion"))
        own_binary = f"{rel}/{executable}"
        suffix = f"{name}.framework/{executable}"
        linked = any(
            install_name == suffix or install_name.endswith("/" + suffix)
            for macho, names in linkage.items()
            if macho != own_binary
            for install_name in names
        )
        if not linked:
            found.append(("framework-unloaded", rel, name))
    return found


def load_allowlist(path: Path) -> List[dict]:
    try:
        payload = json.loads(path.read_text())
    except (OSError, ValueError) as error:
        raise Unreadable(f"cannot read the allowlist: {type(error).__name__}") from None
    entries = payload.get("entries") if isinstance(payload, dict) else None
    if not isinstance(entries, list):
        raise Unreadable("the allowlist has no `entries` list")
    for entry in entries:
        if not isinstance(entry, dict):
            raise Unreadable("an allowlist entry is not an object")
        rules = entry.get("rules")
        if not isinstance(rules, list) or not rules or not set(rules) <= ALLOWLISTABLE_RULES:
            raise Unreadable(f"an allowlist entry names a rule outside {sorted(ALLOWLISTABLE_RULES)}")
        for field in ("path", "reason", "validation", "issue"):
            if not isinstance(entry.get(field), str) or not entry[field].strip():
                raise Unreadable(f"an allowlist entry has no `{field}`")
    return entries


def split_allowlisted(violations: Iterable[Violation], entries: List[dict]) -> Tuple[List[Violation], List[Violation], Set[int]]:
    failing: List[Violation] = []
    allowed: List[Violation] = []
    used: Set[int] = set()
    for violation in violations:
        rule, rel, _ = violation
        match = next(
            (index for index, entry in enumerate(entries) if entry["path"] == rel and rule in entry["rules"]),
            None,
        )
        if match is None:
            failing.append(violation)
        else:
            allowed.append(violation)
            used.add(match)
    return failing, allowed, used


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Verify a built ChapterFlow.app before export.")
    parser.add_argument("--app", required=True, help="path to the built ChapterFlow.app")
    parser.add_argument("--expect-version", required=True, help="expected CFBundleShortVersionString (X.Y or X.Y.Z)")
    parser.add_argument("--expect-build", required=True, help="expected CFBundleVersion (positive integer)")
    parser.add_argument("--config-check", action="store_true", help="check the built configuration keys (invariant 3)")
    parser.add_argument("--export-options", help="prepared ExportOptions.plist to check for a real teamID (invariant 6)")
    parser.add_argument("--dsyms", help="the archive's dSYMs directory: require a matching dSYM per app and appex")
    parser.add_argument("--allowlist", default=str(DEFAULT_ALLOWLIST), help="framework allowlist JSON")
    parser.add_argument("--test-linkage-map", help=argparse.SUPPRESS)
    return parser


def run(args: argparse.Namespace) -> int:
    if VERSION_PATTERN.fullmatch(args.expect_version) is None:
        print("verify_release_archive: --expect-version must be X.Y or X.Y.Z", file=sys.stderr)
        return 2
    if BUILD_PATTERN.fullmatch(args.expect_build) is None:
        print("verify_release_archive: --expect-build must be a positive integer", file=sys.stderr)
        return 2
    app = Path(args.app)
    if not app.is_dir():
        raise Unreadable("--app is not a directory")

    entries = load_allowlist(Path(args.allowlist))
    app_plist = load_plist(app / "Info.plist", "Info.plist")
    violations: List[Violation] = []
    violations += check_encryption(app_plist)
    violations += check_versions("Info.plist", app_plist, args.expect_version, args.expect_build)
    appexes = sorted(p for p in (app / "PlugIns").glob("*.appex") if p.is_dir())
    for appex in appexes:
        rel = f"{bundle_rel(app, appex)}/Info.plist"
        violations += check_versions(rel, load_plist(appex / "Info.plist", rel), args.expect_version, args.expect_build)

    frameworks = embedded_frameworks(app)
    if frameworks:
        if args.test_linkage_map:
            print(
                "verify_release_archive: linkage probe replaced by --test-linkage-map (test seam; not a release check)",
                file=sys.stderr,
            )
            linkage = stub_linkage(app, Path(args.test_linkage_map))
        else:
            linkage = otool_linkage(app)
        violations += check_frameworks(app, frameworks, linkage)

    if args.config_check:
        violations += check_config(app_plist)
    if args.export_options:
        violations += check_export_options(Path(args.export_options))
    dsym_note = "dSYMs off"
    if args.dsyms:
        dsym_violations, dsym_appexes = check_dsyms(app, app_plist, appexes, Path(args.dsyms))
        violations += dsym_violations
        dsym_note = f"dSYMs checked for app + {dsym_appexes} appex"
    violations += check_test_doubles(app, app_plist, appexes)

    failing, allowed, used = split_allowlisted(violations, entries)
    for rule, rel, field in allowed:
        print(f"allowlisted {rule}: {rel}: {field}")
    for rule, rel, field in failing:
        print(f"{rule}: {rel}: {field}")
    for index, entry in enumerate(entries):
        if index not in used:
            print(f"verify_release_archive: note: allowlist entry {entry['path']} matched nothing", file=sys.stderr)
    print(
        f"verify_release_archive: checked app + {len(appexes)} appex, {len(frameworks)} framework(s); "
        f"config-check {'on' if args.config_check else 'off'}, export-options {'on' if args.export_options else 'off'}, "
        f"{dsym_note}; "
        f"{len(failing)} violation(s), {len(allowed)} allowlisted",
        file=sys.stderr,
    )
    return 1 if failing else 0


def main(argv: Optional[List[str]] = None) -> int:
    args = build_parser().parse_args(argv)
    try:
        return run(args)
    except Unreadable as error:
        print(f"verify_release_archive: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
