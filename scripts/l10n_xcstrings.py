"""Xcode-identical `.xcstrings` serialization, shared by the l10n scripts.

Extracted from `l10n-filter-previews.py` when a second script
(`l10n-seal-source-language.py`) had to rewrite the same files: two copies of a
byte-for-byte formatter is one copy too many — the day they drift, every
catalog diff becomes unreadable and the drift is invisible in review.
"""
from __future__ import annotations

import json


def xcstrings_dump(obj, indent=0):
    """Serialize to Xcode's exact `.xcstrings` JSON style (byte-for-byte).

    Xcode uses 2-space indent, a ` : ` key/value separator, sorted keys, empty
    objects rendered as `{<newline><blank><indent>}`, and NO trailing newline.
    Matching it keeps `git diff`s to just the changed keys.
    """
    pad, pad2 = "  " * indent, "  " * (indent + 1)
    if isinstance(obj, dict):
        if not obj:
            return "{\n\n" + pad + "}"
        body = ",\n".join(
            f"{pad2}{json.dumps(k, ensure_ascii=False)} : {xcstrings_dump(obj[k], indent + 1)}"
            for k in sorted(obj)
        )
        return "{\n" + body + "\n" + pad + "}"
    if isinstance(obj, list):
        if not obj:
            return "[\n\n" + pad + "]"
        body = ",\n".join(pad2 + xcstrings_dump(v, indent + 1) for v in obj)
        return "[\n" + body + "\n" + pad + "]"
    if isinstance(obj, bool):
        return "true" if obj else "false"
    if isinstance(obj, (int, float)):
        return json.dumps(obj)
    return json.dumps(obj, ensure_ascii=False)
