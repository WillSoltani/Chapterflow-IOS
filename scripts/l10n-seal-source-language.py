#!/usr/bin/env python3
"""Mark every source-language string unit `translated` so the catalogs compile.

WHY THIS EXISTS. `xcrun xcstringstool compile` writes a
`<lang>.lproj/<name>.strings` only for string units whose state is
`"translated"`. `xcstringstool sync` — the extraction step in
`l10n-extract.sh` — leaves an extracted entry either bare (no `localizations`
object at all) or `"state": "new"`. Neither emits. Measured at the revision
that introduced this script, all five committed catalogs compiled to **zero
files at exit status 0**:

    $ xcrun xcstringstool compile -o /tmp/out ChapterFlow/Localizable.xcstrings
    $ find /tmp/out -type f      # nothing

A catalog that compiles to nothing is not catalog-backed. Every
`LocalizedStringKey` in the app was resolving by falling back to its own key,
which renders correct English and hides the defect completely — but it also
means no bundle lookup ever happens, so the OS pseudolanguages are a no-op and
the day a locale is added it ships untranslated no matter how good the catalog
is.

WHY IT IS A SCRIPT AND NOT A CATALOG EDIT. `l10n-extract.sh` regenerates each
catalog from an empty template on every run (see its `reset_catalog`), so a
state typed into Xcode's catalog editor survives exactly until the next
extraction. This has to be produced by the pipeline, and it is: step 5 of
`l10n-extract.sh`.

WHAT IS LOST BY SEALING. For the source language, `state` is the only thing
that distinguishes "just extracted" from "reviewed". It carried no information
here: because extraction restarts from an empty template, *every* key came back
`new` on *every* run, including keys that had shipped for a year. Sealing
trades a field that was constant for a strings table that exists.

Usage:
  l10n-seal-source-language.py --catalog <a.xcstrings> [--catalog <b> …]
  l10n-seal-source-language.py --catalog <a.xcstrings> --check
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from l10n_xcstrings import xcstrings_dump  # noqa: E402  (needs the path above)

TRANSLATED = "translated"


def string_units(localization: dict) -> list[dict]:
    """Every `stringUnit` in a localization, plural/device variations included.

    A localization is either a single `stringUnit` or a `variations` tree
    (`plural`/`device` → category → `stringUnit`). Both have to be sealed: a
    variation left `new` drops that one category from the compiled table while
    its siblings emit, which is worse than not emitting at all because it looks
    like coverage.
    """
    units = []
    if isinstance(localization.get("stringUnit"), dict):
        units.append(localization["stringUnit"])
    variations = localization.get("variations")
    if isinstance(variations, dict):
        for kind in variations.values():
            if isinstance(kind, dict):
                for case in kind.values():
                    if isinstance(case, dict):
                        units.extend(string_units(case))
    return units


def seal(catalog: dict) -> int:
    """Seal every source-language unit. Returns the number of units changed."""
    source = catalog.get("sourceLanguage", "en")
    changed = 0
    for key, entry in catalog.get("strings", {}).items():
        localizations = entry.setdefault("localizations", {})
        localization = localizations.setdefault(source, {})
        units = string_units(localization)
        if not units:
            # A bare entry: the source-language value IS the key. That is what
            # the key-fallback was already rendering, so writing it changes no
            # pixel — it only makes the string reachable through a bundle.
            localization["stringUnit"] = {"state": TRANSLATED, "value": key}
            changed += 1
            continue
        for unit in units:
            unit.setdefault("value", key)
            if unit.get("state") != TRANSLATED:
                unit["state"] = TRANSLATED
                changed += 1
    return changed


def unsealed_keys(catalog: dict) -> list[str]:
    source = catalog.get("sourceLanguage", "en")
    offenders = []
    for key, entry in catalog.get("strings", {}).items():
        localization = entry.get("localizations", {}).get(source, {})
        units = string_units(localization)
        if not units or any(unit.get("state") != TRANSLATED for unit in units):
            offenders.append(key)
    return offenders


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--catalog", action="append", default=[], required=True)
    parser.add_argument(
        "--check", action="store_true",
        help="report unsealed entries and exit non-zero; write nothing.",
    )
    args = parser.parse_args()

    failures = 0
    for catalog_path in args.catalog:
        path = Path(catalog_path)
        catalog = json.loads(path.read_text())
        name = path.parent.name + "/" + path.name

        if args.check:
            offenders = unsealed_keys(catalog)
            if offenders:
                failures += 1
                print(f"  ✗ {name}: {len(offenders)} entr(ies) would not compile, e.g. "
                      + ", ".join(repr(k) for k in sorted(offenders)[:3]))
            else:
                print(f"  ✓ {name}: all {len(catalog.get('strings', {}))} entries sealed")
            continue

        changed = seal(catalog)
        if changed:
            path.write_text(xcstrings_dump(catalog))
        print(f"  {name}: sealed {changed} source-language unit(s)")

    if failures:
        print("✗ run scripts/l10n-seal-source-language.py (or scripts/l10n-extract.sh)")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
