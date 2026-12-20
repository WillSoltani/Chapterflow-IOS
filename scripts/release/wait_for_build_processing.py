#!/usr/bin/env python3
"""Wait until App Store Connect reports one uploaded build as processed.

The release lane runs this after `xcrun altool --upload-app` exits 0. No verdict comes from text a tool
prints: the verdict comes from the App Store Connect API's JSON. The script makes read-only calls only:

  GET https://api.appstoreconnect.apple.com/v1/apps    filter[bundleId]=<bundle identifier>
  GET https://api.appstoreconnect.apple.com/v1/builds  filter[app]=<app id>, filter[version]=<build number>,
      filter[preReleaseVersion.version]=<marketing version>, filter[processingState]=PROCESSING,FAILED,INVALID,VALID

It authenticates with an ES256 token (at most 20 minutes long, renewed before it expires) that the system
`openssl` signs with the App Store Connect key file. The key id and the issuer id come from the environment
(ASC_KEY_ID, ASC_ISSUER_ID), never from the command line; the key file is
$HOME/.appstoreconnect/private_keys/AuthKey_<key id>.p8 unless --key-file names another one.

Exit codes:
  0  exactly one build matches and its processingState is VALID (--probe: both lookups answered)
  1  the build FAILED or is INVALID, no app or more than one app has the bundle identifier, more than one
     build matches, or no verdict by --deadline-epoch (--probe: any failure other than access)
  2  access failed: HTTP 401 or 403, or a key file that cannot be read or signed with (no retry)

Missing builds, PROCESSING, a state value it does not know, other HTTP errors, 429 and network errors are
polled again every POLL_INTERVAL seconds until the deadline. The output names the states seen, the poll
count, the HTTP status codes, the build's App Store Connect id and the rate-limit headroom. It never names
the token, the Authorization header, the key, the key id or the issuer id.

--probe makes one app lookup and one builds listing with the same filters, prints the app's bundle
identifier and how many builds match, and exits. It is a read-only rehearsal before the first release.
"""
from __future__ import annotations

import argparse
import base64
import http.client
import json
import math
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Callable, Dict, List, Mapping, Optional, Sequence, Tuple

API_HOST = "https://api.appstoreconnect.apple.com"
APPS_PATH = "/v1/apps"
BUILDS_PATH = "/v1/builds"
AUDIENCE = "appstoreconnect-v1"
PROCESSING_STATES = ("PROCESSING", "FAILED", "INVALID", "VALID")
# Apple refuses a token that expires more than 20 minutes ahead; 15 minutes leaves room for clock skew.
TOKEN_LIFETIME_SECONDS = 900
TOKEN_RENEW_SECONDS = 120
POLL_INTERVAL_SECONDS = 45
REQUEST_TIMEOUT_SECONDS = 20
OPENSSL_TIMEOUT_SECONDS = 10

EXIT_VALID = 0
EXIT_FAILED = 1
EXIT_ACCESS = 2

# Used with fullmatch and anchored with \Z: `$` would also accept a trailing newline.
KEY_ID = re.compile(r"\A[A-Za-z0-9]{1,64}\Z")
BUNDLE_ID = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9.-]*\Z")
VERSION = re.compile(r"\A[0-9]+(\.[0-9]+){0,2}\Z")
RATE_REMAINING = re.compile(r"user-hour-rem:\s*([0-9]+)")

# (method, url, headers, timeout) -> (HTTP status, response headers, body)
Fetch = Callable[[str, str, Dict[str, str], float], Tuple[int, Mapping[str, str], bytes]]
Output = Callable[[str], None]


class KeyUnusable(Exception):
    """The key file cannot be read, or openssl cannot sign with it."""


class AccessDenied(Exception):
    """App Store Connect answered 401 or 403."""

    def __init__(self, status: int) -> None:
        super().__init__(status)
        self.status = status


class Retry(Exception):
    """An answer that decides nothing: a non-200 status other than 401/403, or a body it cannot read."""


class Stop(Exception):
    """A final verdict other than VALID."""

    def __init__(self, code: int, reason: str) -> None:
        super().__init__(reason)
        self.code = code
        self.reason = reason


# -- Token --------------------------------------------------------------------------------------------


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _der_length(der: bytes, at: int) -> Tuple[int, int]:
    if at >= len(der):
        raise ValueError("truncated length")
    first = der[at]
    if first < 0x80:
        return first, at + 1
    count = first & 0x7F
    if count == 0 or count > 2 or at + 1 + count > len(der):
        raise ValueError("unsupported length")
    return int.from_bytes(der[at + 1:at + 1 + count], "big"), at + 1 + count


def _der_integer(der: bytes, at: int) -> Tuple[bytes, int]:
    if at >= len(der) or der[at] != 0x02:
        raise ValueError("expected an INTEGER")
    length, at = _der_length(der, at + 1)
    if length == 0 or at + length > len(der):
        raise ValueError("bad INTEGER length")
    value = der[at:at + length]
    if value[0] & 0x80:
        raise ValueError("negative INTEGER")
    value = value.lstrip(b"\x00")
    if len(value) > 32:
        raise ValueError("INTEGER longer than 32 bytes")
    return value.rjust(32, b"\x00"), at + length


def der_to_raw(der: bytes) -> bytes:
    """An ECDSA P-256 signature as DER (SEQUENCE of r and s) -> the 64-byte r||s form JWS uses."""
    if len(der) < 8 or der[0] != 0x30:
        raise ValueError("expected a SEQUENCE")
    length, at = _der_length(der, 1)
    if at + length != len(der):
        raise ValueError("SEQUENCE length does not match")
    r, at = _der_integer(der, at)
    s, at = _der_integer(der, at)
    if at != len(der):
        raise ValueError("trailing bytes")
    return r + s


def sign(signing_input: bytes, key_file: Path, openssl: str = "openssl") -> bytes:
    try:
        with open(key_file, "rb") as handle:
            if not handle.read(1):
                raise KeyUnusable("the key file is empty")
    except OSError:
        raise KeyUnusable("the key file cannot be read") from None
    try:
        result = subprocess.run(
            [openssl, "dgst", "-sha256", "-sign", str(key_file)],
            input=signing_input,
            capture_output=True,
            timeout=OPENSSL_TIMEOUT_SECONDS,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        raise KeyUnusable("openssl could not be run") from None
    # openssl's own messages name the key file's path, so they are never printed.
    if result.returncode != 0:
        raise KeyUnusable("openssl could not sign with the key file")
    try:
        return der_to_raw(result.stdout)
    except ValueError:
        raise KeyUnusable("openssl did not return a P-256 ECDSA signature") from None


def make_token(key_id: str, issuer_id: str, key_file: Path, now: float, openssl: str = "openssl") -> Tuple[str, int]:
    """(token, expiry epoch) for an App Store Connect team key."""
    issued = int(now)
    expires = issued + TOKEN_LIFETIME_SECONDS
    header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    claims = {"iss": issuer_id, "iat": issued, "exp": expires, "aud": AUDIENCE}
    signing_input = ".".join(
        b64url(json.dumps(part, separators=(",", ":"), sort_keys=True).encode("utf-8")) for part in (header, claims)
    )
    signature = sign(signing_input.encode("ascii"), key_file, openssl)
    return f"{signing_input}.{b64url(signature)}", expires


class TokenSource:
    def __init__(self, key_id: str, issuer_id: str, key_file: Path, openssl: str = "openssl") -> None:
        self._key_id, self._issuer_id, self._key_file, self._openssl = key_id, issuer_id, key_file, openssl
        self._token: Optional[str] = None
        self._expires = 0

    def get(self, now: float) -> str:
        if self._token is None or now >= self._expires - TOKEN_RENEW_SECONDS:
            self._token, self._expires = make_token(self._key_id, self._issuer_id, self._key_file, now, self._openssl)
        return self._token


# -- Requests -----------------------------------------------------------------------------------------


def _query(pairs: Sequence[Tuple[str, str]]) -> str:
    # Brackets in the filter names are percent-encoded; the comma that separates listed values is kept.
    return urllib.parse.urlencode(pairs, quote_via=urllib.parse.quote, safe=",")


def apps_url(bundle_id: str) -> str:
    return f"{API_HOST}{APPS_PATH}?" + _query([("filter[bundleId]", bundle_id), ("fields[apps]", "bundleId"), ("limit", "200")])


def builds_url(app_id: str, marketing_version: str, build_number: str) -> str:
    return f"{API_HOST}{BUILDS_PATH}?" + _query(
        [
            ("filter[app]", app_id),
            ("filter[version]", build_number),
            ("filter[preReleaseVersion.version]", marketing_version),
            ("filter[processingState]", ",".join(PROCESSING_STATES)),
            ("fields[builds]", "version,processingState,uploadedDate"),
            ("limit", "10"),
        ]
    )


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """A redirect would carry the Authorization header to another URL: refuse it (it surfaces as a 3xx)."""

    def redirect_request(self, *args, **kwargs):  # noqa: ANN002, ANN003
        return None


def urllib_fetch(method: str, url: str, headers: Dict[str, str], timeout: float) -> Tuple[int, Mapping[str, str], bytes]:
    if method != "GET" or not url.startswith(API_HOST + "/"):
        raise ValueError("only GET requests to the App Store Connect API are allowed")
    request = urllib.request.Request(url, headers=headers, method="GET")
    opener = urllib.request.build_opener(_NoRedirect)
    try:
        with opener.open(request, timeout=timeout) as response:
            return response.status, dict(response.headers.items()), response.read()
    except urllib.error.HTTPError as error:
        status, answer = error.code, dict(error.headers.items()) if error.headers else {}
        error.close()
        return status, answer, b""


# -- Decisions (pure) ---------------------------------------------------------------------------------


def _resources(document: object) -> List[dict]:
    if not isinstance(document, dict) or not isinstance(document.get("data"), list):
        raise Retry("the response has no data list")
    return [item for item in document["data"] if isinstance(item, dict)]


def _attributes(item: dict) -> dict:
    attributes = item.get("attributes")
    return attributes if isinstance(attributes, dict) else {}


def app_id_for(document: object, bundle_id: str) -> str:
    """The id of the one app whose bundle identifier is exactly bundle_id; Stop(1) for none or several."""
    apps = [item for item in _resources(document) if item.get("type") == "apps" and _attributes(item).get("bundleId") == bundle_id]
    if len(apps) != 1:
        raise Stop(EXIT_FAILED, f"{len(apps)} apps in App Store Connect have bundle identifier {bundle_id}; exactly one is required")
    app_id = apps[0].get("id")
    if not isinstance(app_id, str) or not app_id:
        raise Retry("the app has no id")
    return app_id


def matching_builds(document: object, build_number: str) -> List[dict]:
    return [item for item in _resources(document) if item.get("type") == "builds" and _attributes(item).get("version") == build_number]


def decide(document: object, build_number: str) -> Tuple[str, Optional[str], Optional[str]]:
    """(verdict, build id, processing state) for one builds listing.

    verdict: "valid" (exactly one build, VALID), "failed" (exactly one build, FAILED or INVALID),
    "ambiguous" (more than one build matches), or "waiting" (no build yet, PROCESSING, or a state value
    this script does not know).
    """
    builds = matching_builds(document, build_number)
    if len(builds) > 1:
        return "ambiguous", None, None
    if not builds:
        return "waiting", None, None
    build = builds[0]
    build_id = build.get("id") if isinstance(build.get("id"), str) else None
    state = _attributes(build).get("processingState")
    state = state if isinstance(state, str) else None
    if state == "VALID":
        return "valid", build_id, state
    if state in ("FAILED", "INVALID"):
        return "failed", build_id, state
    return "waiting", build_id, state


# -- The client ---------------------------------------------------------------------------------------


class Client:
    def __init__(self, tokens: TokenSource, fetch: Fetch, clock: Callable[[], float], out: Output) -> None:
        self.tokens, self.fetch, self.clock, self.out = tokens, fetch, clock, out
        self.statuses: List[int] = []

    def get(self, label: str, url: str) -> object:
        token = self.tokens.get(self.clock())
        headers = {"Authorization": "Bearer " + token, "Accept": "application/json"}
        status, answer, body = self.fetch("GET", url, headers, REQUEST_TIMEOUT_SECONDS)
        self.statuses.append(status)
        remaining = None
        for name, value in (answer or {}).items():
            if name.lower() == "x-rate-limit":
                match = RATE_REMAINING.search(str(value))
                remaining = match.group(1) if match else None
        self.out(f"GET {label}: HTTP {status}" + (f" (rate limit remaining this hour: {remaining})" if remaining is not None else ""))
        if status in (401, 403):
            raise AccessDenied(status)
        if status != 200:
            raise Retry(f"HTTP {status}")
        try:
            return json.loads(body.decode("utf-8"))
        except (UnicodeDecodeError, ValueError):
            raise Retry("the response body is not JSON") from None


TRANSIENT = (Retry, OSError, http.client.HTTPException, ValueError)


def wait_for_processing(
    client: Client,
    bundle_id: str,
    marketing_version: str,
    build_number: str,
    deadline: float,
    sleep: Callable[[float], None],
) -> int:
    out = client.out
    out(f"Waiting for App Store Connect to process {bundle_id} {marketing_version} ({build_number}).")
    app_id: Optional[str] = None
    states: List[str] = []
    polls = 0
    while True:
        polls += 1
        try:
            if app_id is None:
                app_id = app_id_for(client.get("apps", apps_url(bundle_id)), bundle_id)
                out(f"App Store Connect app id: {app_id}")
            verdict, build_id, state = decide(client.get("builds", builds_url(app_id, marketing_version, build_number)), build_number)
            if verdict == "ambiguous":
                seen = "more than one build"
            elif build_id is None and state is None:
                seen = "no build yet"
            else:
                seen = state or "no state"
            states.append(seen)
            out(f"Poll {polls}: {seen}" + (f" (build {build_id})" if build_id else ""))
            if verdict == "valid":
                out(f"Build {build_id} is VALID after {polls} poll(s). States seen: {', '.join(states)}.")
                return EXIT_VALID
            if verdict == "failed":
                out(f"Build {build_id} is {state}. States seen: {', '.join(states)}.")
                return EXIT_FAILED
            if verdict == "ambiguous":
                out(f"More than one build matches {marketing_version} ({build_number}); none is chosen.")
                return EXIT_FAILED
        except Stop as stop:
            out(stop.reason)
            return stop.code
        except TRANSIENT as error:
            out(f"Poll {polls}: no answer that decides ({type(error).__name__}); trying again.")
        remaining = deadline - client.clock()
        if remaining < POLL_INTERVAL_SECONDS:
            out(
                f"No verdict by the deadline after {polls} poll(s). States seen: {', '.join(states) or 'none'}. "
                f"HTTP statuses: {', '.join(str(code) for code in client.statuses) or 'none'}."
            )
            return EXIT_FAILED
        sleep(POLL_INTERVAL_SECONDS)


def probe(client: Client, bundle_id: str, marketing_version: str, build_number: str) -> int:
    out = client.out
    try:
        app_id = app_id_for(client.get("apps", apps_url(bundle_id)), bundle_id)
        out(f"App: bundle identifier {bundle_id}, App Store Connect app id {app_id}")
        builds = matching_builds(client.get("builds", builds_url(app_id, marketing_version, build_number)), build_number)
    except Stop as stop:
        out(stop.reason)
        return EXIT_FAILED
    except TRANSIENT as error:
        out(f"Probe failed ({type(error).__name__}).")
        return EXIT_FAILED
    states = [str(_attributes(build).get("processingState")) for build in builds]
    out(f"Builds matching {marketing_version} ({build_number}): {len(builds)}" + (f" ({', '.join(states)})" if states else ""))
    return EXIT_VALID


# -- Command line -------------------------------------------------------------------------------------


class _Parser(argparse.ArgumentParser):
    def error(self, message: str) -> None:  # usage errors are failures, not access failures
        self.print_usage(sys.stderr)
        self.exit(EXIT_FAILED, f"{self.prog}: {message}\n")


def parse(argv: Optional[Sequence[str]]) -> argparse.Namespace:
    parser = _Parser(description="Confirm through the App Store Connect API that one uploaded build processed.")
    parser.add_argument("--bundle-id", required=True)
    parser.add_argument("--version", required=True, help="marketing version (CFBundleShortVersionString)")
    parser.add_argument("--build", required=True, help="build number (CFBundleVersion)")
    parser.add_argument("--deadline-epoch", type=float, help="give up after this UNIX time (required unless --probe)")
    parser.add_argument("--key-file", help="the .p8 key file; default ~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8")
    parser.add_argument("--probe", action="store_true", help="one app lookup and one builds listing, then exit")
    args = parser.parse_args(argv)
    if not BUNDLE_ID.fullmatch(args.bundle_id):
        parser.error("--bundle-id is not a bundle identifier")
    for name in ("version", "build"):
        if not VERSION.fullmatch(getattr(args, name)):
            parser.error(f"--{name} is not a version number")
    if not args.probe and args.deadline_epoch is None:
        parser.error("--deadline-epoch is required unless --probe")
    if args.deadline_epoch is not None and not math.isfinite(args.deadline_epoch):
        parser.error("--deadline-epoch is not a finite number")
    return args


def main(
    argv: Optional[Sequence[str]] = None,
    env: Optional[Mapping[str, str]] = None,
    fetch: Fetch = urllib_fetch,
    clock: Callable[[], float] = time.time,
    sleep: Callable[[float], None] = time.sleep,
    out: Optional[Output] = None,
    openssl: str = "openssl",
) -> int:
    if out is None:
        def out(line: str) -> None:
            print(line, flush=True)

    args = parse(argv)
    env = os.environ if env is None else env
    key_id, issuer_id = env.get("ASC_KEY_ID", ""), env.get("ASC_ISSUER_ID", "")
    if not KEY_ID.fullmatch(key_id) or not issuer_id.strip():
        out("ASC_KEY_ID and ASC_ISSUER_ID must be set in the environment (a key id is letters and digits).")
        return EXIT_ACCESS
    if args.key_file:
        key_file = Path(args.key_file)
    else:
        home = Path(env["HOME"]) if env.get("HOME") else Path.home()
        key_file = home / ".appstoreconnect" / "private_keys" / f"AuthKey_{key_id}.p8"
    client = Client(TokenSource(key_id, issuer_id, key_file, openssl), fetch, clock, out)
    try:
        if args.probe:
            return probe(client, args.bundle_id, args.version, args.build)
        return wait_for_processing(client, args.bundle_id, args.version, args.build, args.deadline_epoch, sleep)
    except KeyUnusable as error:
        out(f"The App Store Connect key cannot be used: {error}.")
        return EXIT_ACCESS
    except AccessDenied as denied:
        out(f"App Store Connect refused access (HTTP {denied.status}); not retried.")
        return EXIT_ACCESS
    except Exception as error:  # never print a message that could carry a request's headers
        out(f"Unexpected failure ({type(error).__name__}).")
        return EXIT_FAILED


if __name__ == "__main__":
    sys.exit(main())
