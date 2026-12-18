#!/usr/bin/env python3
"""Write the release `Secrets.xcconfig` from repository secrets (CL-008, OD-03).

Reads `CF_<KEY>` environment variables (GitHub Actions secrets passed through
`env:`), validates every value with the same rules the app applies at launch
(`ConfigurationValueInspection.preliminaryIssue` plus `AppConfigValidation.swift`),
and writes one `KEY = value` line for every key `Secrets.example.xcconfig`
declares. `//` is escaped as `/$()/` so xcconfig does not read the rest of a
URL as a comment. `SK_ANNUAL_UPFRONT_PRODUCT_ID` is always written empty (OD-05).

The four Cognito hosted-UI keys (`FEDERATION_KEYS`, V5-03, OD-12) are optional:
each is written from its `CF_<KEY>` value when that is set and non-empty, and
written empty otherwise, which keeps the build email-only (OD-38). They are
never required; a set value is refused only when xcconfig would reinterpret
it (`xcconfig-unsafe`). Whether the app offers federated sign-in is decided at
launch by `AppConfig.cognitoHostedUI` and `FederatedSignInAvailability`, not
here.

On any missing, empty, template, placeholder or malformed value it writes
nothing, prints one `refused: <KEY> (from CF_<KEY>): <category>` line per field
and exits 1. It never prints a value. Exit 2 is a usage or I/O error.

`scripts/release/verify_release_archive.py` imports `config_issues` from this
module, so the writer and the built-plist check apply one rule set.

Usage: python3 scripts/release/write_release_xcconfig.py --out Secrets.xcconfig
"""

from __future__ import annotations

import argparse
import os
import re
import sys
from typing import Dict, List, Mapping, Optional, Tuple
from urllib.parse import urlsplit

# Every key Secrets.example.xcconfig declares, in its order.
XCCONFIG_KEYS: Tuple[str, ...] = (
    "API_BASE_URL",
    "COGNITO_REGION",
    "COGNITO_USER_POOL_ID",
    "COGNITO_CLIENT_ID",
    "COGNITO_DOMAIN",
    "COGNITO_FEDERATED_PROVIDERS",
    "COGNITO_SIGN_IN_REDIRECT_URI",
    "COGNITO_SIGN_OUT_REDIRECT_URI",
    "COGNITO_OAUTH_SCOPES",
    "SENTRY_DSN",
    "SK_MONTHLY_PRODUCT_ID",
    "SK_ANNUAL_PRODUCT_ID",
    "SK_ANNUAL_UPFRONT_PRODUCT_ID",
)
UPFRONT_KEY = "SK_ANNUAL_UPFRONT_PRODUCT_ID"
# Optional Cognito hosted-UI keys (V5-03, OD-12): passed through only when set, never required.
FEDERATION_KEYS: Tuple[str, ...] = (
    "COGNITO_FEDERATED_PROVIDERS",
    "COGNITO_SIGN_IN_REDIRECT_URI",
    "COGNITO_SIGN_OUT_REDIRECT_URI",
    "COGNITO_OAUTH_SCOPES",
)
# The eight required keys, read from a `CF_<KEY>` secret. The upfront id has no secret: OD-05.
SECRET_KEYS: Tuple[str, ...] = tuple(
    key for key in XCCONFIG_KEYS if key != UPFRONT_KEY and key not in FEDERATION_KEYS
)
ENV_PREFIX = "CF_"

# OD-05: the only StoreKit product ids the backend accepts.
OD05_PRODUCT_IDS: Dict[str, str] = {
    "SK_MONTHLY_PRODUCT_ID": "com.chapterflow.pro.monthly",
    "SK_ANNUAL_PRODUCT_ID": "com.chapterflow.pro.annual",
}

# OD-03: the production API is double-nested under /app/api on this host.
PRODUCTION_API_HOST = "app.chapterflow.ca"
PRODUCTION_API_PATH = "/app/api"

# ConfigurationValueInspection.isTemplateValue (CoreKit), verbatim.
TEMPLATE_EXACT_VALUES = frozenset({
    "changeme", "change-me", "change_me", "example", "placeholder",
    "replace-me", "replace_me", "sample", "todo", "tbd", "your-value",
})
TEMPLATE_FRAGMENTS: Tuple[str, ...] = (
    "example.com", ".example.", "your-domain", "your_domain",
    "change-me", "change_me", "replace-me", "replace_me", "<", ">",
)

# AppConfigValidation.swift patterns.
REGION_PATTERN = re.compile(r"[a-z]{2}(?:-[a-z0-9]+)+-[0-9]+")
USER_POOL_PATTERN = re.compile(r"[a-z]{2}(?:-[a-z0-9]+)+-[0-9]+_[A-Za-z0-9]+")
CLIENT_ID_PATTERN = re.compile(r"[A-Za-z0-9]{10,128}")


def trimmed(value: str) -> str:
    return value.strip()


def is_template_value(value: str) -> bool:
    candidate = value.lower()
    if candidate in TEMPLATE_EXACT_VALUES:
        return True
    return any(fragment in candidate for fragment in TEMPLATE_FRAGMENTS)


def is_x_filled_placeholder(value: str) -> bool:
    significant = [ch for ch in value if ch.isalpha() or ch.isnumeric()]
    x_count = sum(1 for ch in significant if ch in ("x", "X"))
    if x_count < 6 or not significant:
        return False
    return x_count * 2 >= len(significant)


def preliminary_issue(value: Optional[str]) -> Optional[str]:
    """ConfigurationValueInspection.preliminaryIssue: the category, or None."""
    if value is None:
        return "missing"
    candidate = trimmed(value)
    if not candidate:
        return "empty"
    if "$(" in candidate or "${" in candidate:
        return "unexpanded"
    if is_template_value(candidate):
        return "template-value"
    if is_x_filled_placeholder(candidate):
        return "placeholder"
    return None


def has_control_or_space(value: str) -> bool:
    return any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in value)


def is_ascii_alnum(ch: str) -> bool:
    return ch.isascii() and ch.isalnum()


def is_valid_hostname(value: str) -> bool:
    """AppConfigValidation.isValidHostname."""
    if not value or len(value.encode("utf-8")) > 253 or not value.isascii():
        return False
    labels = value.split(".")
    if len(labels) < 2:
        return False
    for label in labels:
        if not label or len(label) > 63:
            return False
        if not (is_ascii_alnum(label[0]) and is_ascii_alnum(label[-1])):
            return False
        if not all(is_ascii_alnum(ch) or ch == "-" for ch in label):
            return False
    return True


def is_valid_region(value: str) -> bool:
    return REGION_PATTERN.fullmatch(value) is not None


def https_url_issue(candidate: str, allow_userinfo: bool) -> Optional[str]:
    """An https URL with a valid hostname; no query or fragment; userinfo only if allowed."""
    if has_control_or_space(candidate) or not candidate.isascii():
        return "malformed"
    if "?" in candidate or "#" in candidate:
        return "malformed"
    try:
        parts = urlsplit(candidate)
        _ = parts.port  # raises ValueError on a malformed port
    except ValueError:
        return "malformed"
    if parts.scheme.lower() != "https":
        return "malformed" if parts.scheme.lower() not in ("http",) else "insecure-transport"
    if not parts.netloc:
        return "malformed"
    has_userinfo = "@" in parts.netloc
    if has_userinfo and not allow_userinfo:
        return "malformed"
    host = parts.hostname
    if host is None or not is_valid_hostname(host):
        return "malformed"
    return None


def api_base_url_issue(candidate: str) -> Optional[str]:
    issue = https_url_issue(candidate, allow_userinfo=False)
    if issue is not None:
        return issue
    parts = urlsplit(candidate)
    host = (parts.hostname or "").lower()
    # Synthetic `*.invalid` hosts are never the production host, so they are exempt.
    if host == PRODUCTION_API_HOST and parts.path != PRODUCTION_API_PATH:
        return "production-path"
    return None


def config_issues(values: Mapping[str, Optional[object]]) -> List[Tuple[str, str]]:
    """(xcconfig key, category) for every unusable value among SECRET_KEYS.

    `values` maps xcconfig key -> value; a missing key or `None` means missing.
    A non-string value is malformed. Mirrors AppConfigValidator.issues, with the
    release-only rules: https only, the production API path, a non-empty https
    Sentry DSN, and the OD-05 product ids.
    """
    issues: List[Tuple[str, str]] = []
    clean: Dict[str, str] = {}
    for key in SECRET_KEYS:
        raw = values.get(key)
        if raw is not None and not isinstance(raw, str):
            issues.append((key, "malformed"))
            continue
        category = preliminary_issue(raw)
        if category is not None:
            issues.append((key, category))
            continue
        assert isinstance(raw, str)
        clean[key] = trimmed(raw)

    def add(key: str, category: Optional[str]) -> None:
        if category is not None:
            issues.append((key, category))

    if "API_BASE_URL" in clean:
        add("API_BASE_URL", api_base_url_issue(clean["API_BASE_URL"]))

    region: Optional[str] = None
    if "COGNITO_REGION" in clean:
        if is_valid_region(clean["COGNITO_REGION"]):
            region = clean["COGNITO_REGION"]
        else:
            add("COGNITO_REGION", "malformed")

    if "COGNITO_USER_POOL_ID" in clean:
        pool = clean["COGNITO_USER_POOL_ID"]
        if USER_POOL_PATTERN.fullmatch(pool) is None:
            add("COGNITO_USER_POOL_ID", "malformed")
        elif region is not None and not pool.startswith(region + "_"):
            add("COGNITO_USER_POOL_ID", "region-mismatch")

    if "COGNITO_CLIENT_ID" in clean and CLIENT_ID_PATTERN.fullmatch(clean["COGNITO_CLIENT_ID"]) is None:
        add("COGNITO_CLIENT_ID", "malformed")

    if "COGNITO_DOMAIN" in clean:
        add("COGNITO_DOMAIN", cognito_domain_issue(clean["COGNITO_DOMAIN"], region))

    if "SENTRY_DSN" in clean:
        add("SENTRY_DSN", https_url_issue(clean["SENTRY_DSN"], allow_userinfo=True))

    for key, expected in OD05_PRODUCT_IDS.items():
        if key in clean and clean[key] != expected:
            add(key, "not-od05-product")

    order = {key: index for index, key in enumerate(XCCONFIG_KEYS)}
    return sorted(set(issues), key=lambda item: (order[item[0]], item[1]))


def cognito_domain_issue(candidate: str, region: Optional[str]) -> Optional[str]:
    """AppConfigValidator.validateDomain."""
    if any(token in candidate for token in ("://", "/", "?", "#")) or not is_valid_hostname(candidate):
        return "malformed"
    hostname = candidate.lower()
    if hostname != "amazoncognito.com" and not hostname.endswith(".amazoncognito.com"):
        return None
    labels = hostname.split(".")
    if len(labels) != 5 or labels[1] != "auth" or not is_valid_region(labels[2]):
        return "malformed"
    if region is not None and labels[2] != region:
        return "region-mismatch"
    return None


def xcconfig_unsafe(value: str) -> bool:
    """A value xcconfig would reinterpret: any `$` (build-setting expansion) or a line break."""
    return "$" in value or "\n" in value or "\r" in value


def escape_xcconfig(value: str) -> str:
    """Escape every `//` as `/$()/` (xcconfig reads `//` as a comment)."""
    escaped = value
    while "//" in escaped:
        escaped = escaped.replace("//", "/$()/")
    return escaped


def render(values: Mapping[str, str]) -> str:
    lines = ["// Generated by scripts/release/write_release_xcconfig.py from repository secrets. Never commit."]
    for key in XCCONFIG_KEYS:
        value = "" if key == UPFRONT_KEY else escape_xcconfig(values.get(key, ""))
        lines.append(f"{key} = {value}" if value else f"{key} =")
    return "\n".join(lines) + "\n"


def read_secrets(environ: Mapping[str, str]) -> Dict[str, Optional[str]]:
    return {key: environ.get(ENV_PREFIX + key) for key in SECRET_KEYS}


def read_federation(environ: Mapping[str, str]) -> Dict[str, str]:
    """The optional hosted-UI values that are set (trimmed, non-empty); an unset key is absent."""
    found = {key: trimmed(environ.get(ENV_PREFIX + key) or "") for key in FEDERATION_KEYS}
    return {key: value for key, value in found.items() if value}


def refusals(values: Mapping[str, Optional[str]]) -> List[Tuple[str, str]]:
    issues = config_issues(values)
    flagged = {key for key, _ in issues}
    for key in SECRET_KEYS:
        raw = values.get(key)
        if key not in flagged and isinstance(raw, str) and xcconfig_unsafe(trimmed(raw)):
            issues.append((key, "xcconfig-unsafe"))
    order = {key: index for index, key in enumerate(XCCONFIG_KEYS)}
    return sorted(issues, key=lambda item: (order[item[0]], item[1]))


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--out", required=True, help="path of the Secrets.xcconfig to create (must not exist)")
    args = parser.parse_args(argv)

    values = read_secrets(os.environ)
    federation = read_federation(os.environ)
    problems = refusals(values) + [(key, "xcconfig-unsafe") for key, value in federation.items() if xcconfig_unsafe(value)]
    order = {key: index for index, key in enumerate(XCCONFIG_KEYS)}
    problems.sort(key=lambda item: (order[item[0]], item[1]))
    if problems:
        for key, category in problems:
            print(f"refused: {key} (from {ENV_PREFIX}{key}): {category}", file=sys.stderr)
        print(
            f"write_release_xcconfig: {len(problems)} field(s) refused; nothing written",
            file=sys.stderr,
        )
        return 1

    clean = {key: trimmed(values[key] or "") for key in SECRET_KEYS}
    clean.update(federation)
    content = render(clean)
    try:
        fd = os.open(args.out, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        print("write_release_xcconfig: refusing to overwrite an existing file at --out", file=sys.stderr)
        return 2
    except OSError as error:
        print(f"write_release_xcconfig: cannot create --out ({error.strerror})", file=sys.stderr)
        return 2
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
    except OSError as error:
        try:
            os.unlink(args.out)
        except OSError:
            pass
        print(f"write_release_xcconfig: write failed ({error.strerror})", file=sys.stderr)
        return 2
    os.chmod(args.out, 0o600)
    print(f"write_release_xcconfig: wrote {len(XCCONFIG_KEYS)} keys", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
