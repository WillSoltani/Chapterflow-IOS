#!/usr/bin/env python3
"""Verify the App Store drafts against local, source-controlled evidence."""

import argparse
import json
import plistlib
import re
import struct
import sys
from pathlib import Path


BANNER = "DRAFT — PENDING OWNER APPROVAL"
TODO = "TODO (owner)"
EULA = "Apple’s Standard Licensed Application End User License Agreement"
EMAIL_ONLY = "This build uses email sign-in only."
FEDERATED = "Sign in with Apple and Google (Cognito hosted UI)."
FALLBACK = "If provider setup is incomplete, the submitted build uses email sign-in only."
SIGN_IN_CONFIRM = "CONFIRM AT W9 (OD-12)"
# Said once in the description and once in the review notes. It follows the
# copyright page of the ChapterFlow website.
ORIGINAL_CONTENT = (
    "ChapterFlow’s summaries, examples and quizzes are original works built around the ideas in non-fiction books; "
    "they are not the original books, and ChapterFlow is not affiliated with their authors or publishers."
)
PAYWALL_LINKS = "Packages/PaywallFeature/Sources/PaywallFeature/PaywallView+Sections.swift"
# Logins are typed into App Store Connect only, so the repository keeps these
# placeholders for good.
REVIEW_ACCOUNTS = {
    "Pro account": "<OWNER: Pro reviewer login>",
    "Account for testing deletion": "<OWNER: expendable reviewer login>",
}
# Planning wording that App Review must never read in the paste block.
INTERNAL = re.compile(r"\b(?:owner|seed(?:ed)?|W\d+|OD-\d+|TODO|ASC)\b", re.I)
PAYWALL_IMAGE = "docs/appstore/subscription-review/paywall.png"
PAYWALL_IMAGE_SIZE = (1320, 2868)
SANDBOX_LANE = {
    "allowlist_secret": "APPLE_IAP_TESTFLIGHT_QA_USER_IDS",
    "switch_variable": "APPLE_IAP_TESTFLIGHT_SANDBOX_ENABLED",
    "switch_value": "1",
}
PROJECT = "ChapterFlow.xcodeproj/project.pbxproj"
ROUTING = "Packages/CoreKit/Sources/CoreKit/Routing/"
CATALOG = "ChapterFlow/Localizable.xcstrings"
LOCAL_CATALOGS = (
    "Packages/Fixtures/Sources/Fixtures/Resources/catalog.json",
    "Packages/Models/Tests/ModelsTests/Resources/prod_catalog.json",
)
WORKFLOW = ".github/workflows/release.yml"
STOREKIT = "Config/StoreKit/ChapterFlow.storekit"
APP_ID = "com.chapterflow.ios"
ASSN_ROUTE = "app/app/api/book/me/billing/apple/notifications/route.ts"
ASSN_PATH = "/" + ASSN_ROUTE.split("/", 1)[1].removesuffix("/route.ts")
HOSTED_KEYS = {
    "CognitoFederatedProviders": "CF_COGNITO_FEDERATED_PROVIDERS",
    "CognitoSignInRedirectURI": "CF_COGNITO_SIGN_IN_REDIRECT_URI",
    "CognitoSignOutRedirectURI": "CF_COGNITO_SIGN_OUT_REDIRECT_URI",
    "CognitoOAuthScopes": "CF_COGNITO_OAUTH_SCOPES",
}
PRODUCTS = {
    "com.chapterflow.pro.monthly": ("6789951571", "7.99", "P1M"),
    "com.chapterflow.pro.annual": ("6787866553", "44.99", "P1Y"),
}
BACKEND_NAMES = {
    "app/app/api/_lib/boot-env-core.ts": {
        "APPLE_IAP_BUNDLE_ID", "APPLE_IAP_APP_APPLE_ID", "APPLE_IAP_SUBSCRIPTION_GROUP_ID",
        "IOS_STOREKIT_PRODUCT_IDS", "IOS_APP_STORE_URL",
    },
    "app/app/api/book/_lib/push-service.ts": {
        "APNS_KEY_ID", "APNS_TEAM_ID", "APNS_AUTH_KEY", "APNS_BUNDLE_ID", "APNS_HOST",
    },
    "app/.well-known/apple-app-site-association/route.ts": {"IOS_APP_TEAM_ID"},
}
REVIEW_FLOWS = {
    "sign-in": "Sign-in",
    "pro-iap": "Pro and in-app purchase",
    "social": "Profiles, reflections and moderation",
    "pairing": "Reading pairs",
    "ask": "Ask the Book",
    "audio": "Background audio",
    "notifications": "Notifications",
    "delete-export": "Account deletion and data export",
    "web-entitlement": "Existing web entitlements",
}
SOCIAL = "Packages/SocialFeature/Sources/SocialFeature/Views/"
REFLECTIONS = SOCIAL + "Reflections/ReflectionsView.swift"
REFLECTIONS_PRIVATE = "Reflections are private to your account."
# A claim that a reflection reaches another reader: visible, shared or
# published, or a reflection author or menu to act on.
REFLECTION_SHARED = re.compile(
    r"\breflections?\b[^.\n]{0,60}\b(?:visible to (?:others|other readers|everyone)|public(?:ly)?|shared with)\b|"
    r"\b(?:publish|share|post)\w*\s+(?:(?:a|an|their|your|his|her)\s+)?reflections?\b|"
    r"\breflections?\b[^.\n]{0,40}\b(?:authors?|menu)\b",
    re.I,
)
# Each UI label the social reviewer path names, and the source that draws it.
SOCIAL_PATH = {
    "Reading Partners": SOCIAL + "ProfileView.swift",
    "View profile": SOCIAL + "PublicProfileView.swift",
    "More actions": SOCIAL + "Safety/SafetyMenuButton.swift",
    "Reflect": "Packages/ReaderFeature/Sources/ReaderFeature/Views/ChapterEndCTA.swift",
    "Scenarios from other readers": "Packages/EngagementFeature/Sources/EngagementFeature/ChapterApply/ChapterApplySheet.swift",
    "Report": "Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenariosView.swift",
}
YES_NO = ("Yes", "No")
FREQUENCY = ("None", "Infrequent", "Frequent")
RATINGS = ("4+", "9+", "13+", "16+", "18+", "Unrated")
# Apple's question list, in Apple's order: the allowed answers, and the lowest
# rating Apple's global table gives an answer. An answer not listed keeps 4+.
# https://developer.apple.com/help/app-store-connect/reference/app-information/age-ratings-values-and-definitions
AGE_SECTIONS = {
    "In-App Controls": {
        "Parental controls": (YES_NO, {}),
        "Age assurance": (YES_NO, {}),
    },
    "Capabilities": {
        "Unrestricted web access": (YES_NO, {"Yes": "16+"}),
        "User-generated content": (YES_NO, {}),
        "Social media": (YES_NO, {"Yes": "13+"}),
        "Social media disabled for users under 13": (YES_NO, {}),
        "Messaging and chat": (YES_NO, {}),
        "Shared location": (YES_NO, {}),
        "Advertising": (YES_NO, {}),
    },
    "Mature Themes": {
        "Profanity or crude humor": (FREQUENCY, {"Infrequent": "9+", "Frequent": "13+"}),
        "Horror or fear themes": (FREQUENCY, {"Infrequent": "9+", "Frequent": "13+"}),
        "Alcohol, tobacco, or drug use or references": (FREQUENCY, {"Infrequent": "13+", "Frequent": "18+"}),
        "Dating and relationships": (YES_NO, {"Yes": "18+"}),
    },
    "Medical or Wellness": {
        "Medical or treatment information": (FREQUENCY, {"Infrequent": "13+", "Frequent": "16+"}),
        "Health or wellness topics": (YES_NO, {"Yes": "9+"}),
    },
    "Sexuality or Nudity": {
        "Mature or suggestive themes": (FREQUENCY, {"Infrequent": "9+", "Frequent": "16+"}),
        "Sexual content or nudity": (FREQUENCY, {"Infrequent": "13+", "Frequent": "18+"}),
        "Graphic sexual content and nudity": (FREQUENCY, {"Infrequent": "Unrated", "Frequent": "Unrated"}),
    },
    "Violence": {
        "Cartoon or fantasy violence": (FREQUENCY, {"Infrequent": "9+", "Frequent": "13+"}),
        "Realistic violence": (FREQUENCY, {"Infrequent": "13+", "Frequent": "18+"}),
        "Prolonged graphic or sadistic realistic violence": (
            FREQUENCY, {"Infrequent": "Unrated", "Frequent": "Unrated"}),
        "Guns or other weapons": (FREQUENCY, {"Infrequent": "9+", "Frequent": "13+"}),
    },
    "Chance-Based Activities": {
        "Gambling": (YES_NO, {"Yes": "18+"}),
        "Simulated gambling": (FREQUENCY, {"Infrequent": "13+", "Frequent": "18+"}),
        "Contests": (FREQUENCY, {"Frequent": "13+"}),
        "Loot boxes": (YES_NO, {"Yes": "9+"}),
    },
}
AGE_ITEMS = {item: rule for rows in AGE_SECTIONS.values() for item, rule in rows.items()}
APP_MANIFEST = "ChapterFlow/PrivacyInfo.xcprivacy"
SDK_MANIFESTS = "docs/ios/SDK-PRIVACY-MANIFESTS.json"
DATA_TYPE = "NSPrivacyCollectedDataType"
PURPOSE = DATA_TYPE + "Purpose"
# Apple's category and label for each data type the app or a library declares.
PRIVACY_TYPES = {
    "EmailAddress": ("Contact Info", "Email Address"),
    "Name": ("Contact Info", "Name"),
    "UserID": ("Identifiers", "User ID"),
    "DeviceID": ("Identifiers", "Device ID"),
    "PurchaseHistory": ("Purchases", "Purchase History"),
    "OtherUserContent": ("User Content", "Other User Content"),
    "ProductInteraction": ("Usage Data", "Product Interaction"),
    "CoarseLocation": ("Location", "Coarse Location"),
    "CrashData": ("Diagnostics", "Crash Data"),
    "PerformanceData": ("Diagnostics", "Performance Data"),
    "OtherDiagnosticData": ("Diagnostics", "Other Diagnostic Data"),
    "OtherDataTypes": ("Other Data", "Other Data Types"),
}
PRIVACY_PURPOSES = {
    "AppFunctionality": "App Functionality",
    "Analytics": "Analytics",
    "DeveloperAdvertising": "Developer’s Advertising or Marketing",
    "ProductPersonalization": "Product Personalization",
}
# Purposes the label always answers, whether or not the app manifest declares
# them. Announcements go out by email and push, and their recipients can be
# chosen by plan, by country and by activity. Activity also decides the
# recommended reading depth.
LABEL_PURPOSES = {
    "EmailAddress": ["DeveloperAdvertising"],
    "DeviceID": ["DeveloperAdvertising"],
    "PurchaseHistory": ["DeveloperAdvertising"],
    "CoarseLocation": ["DeveloperAdvertising"],
    "ProductInteraction": ["DeveloperAdvertising", "ProductPersonalization"],
}
# The label answers Device ID with these values whether or not the app manifest
# declares the type; a manifest that declares it must agree, apart from the
# purpose in LABEL_PURPOSES.
DEVICE_ID = {"linked": True, "tracking": False, "purposes": ["AppFunctionality", "DeveloperAdvertising"]}
LISTING_FIELDS = {
    "locale": "Locale",
    "name": "Name",
    "subtitle": "Subtitle",
    "promotional_text": "Promotional text",
    "description": "Description",
    "keywords": "Keywords",
    "support_url": "Support URL",
    "marketing_url": "Marketing URL",
    "privacy_url": "Privacy policy URL",
    "copyright": "Copyright",
    "primary_category": "Primary category",
    "secondary_category": "Secondary category",
    "eula": "License agreement",
}
DEFERRED_COPY = {
    "OD-08": r"\bcar\s*play\b",
    "OD-09": (
        r"\b(?:offline|on[ -]device)\s+(?:ask|ai)\b|\bask\b[^.!?\n]{0,30}\b(?:works offline|without (?:the )?internet)\b"
        r"|\bconcept[ -]graph\b|\bsmart[ -]highlights?\b"
    ),
    "OD-11": r"\b(?:refer(?:ral|rals| a friend)|gift(?:s|ing|[ -]codes?)?)\b",
    "OD-05": r"\bfamily[ -]sharing\b|\b(?:annual[ -]upfront|upfront annual)\b",
}
COMPETITORS = r"\b(?:blinkist|headway|shortform|getabstract|instaread|four minute books)\b"
STEERING = (
    r"\bstripe\b|\b(?:cheaper|lower[ -]priced?|save money)\b|"
    r"\b(?:buy|purchase|subscribe|upgrade|pay|sign up|get pro)\b[^.!?\n]{0,70}"
    r"\b(?:on (?:the |our )?web(?:site)?|at (?:https?://|(?:app\.)?chapterflow\.ca)|in (?:your |the )?browser|outside (?:the )?app)\b|"
    r"\b(?:website|browser|web)\b[^.!?\n]{0,40}\b(?:to buy|to subscribe|to purchase|to upgrade|checkout)\b"
)
SCIENCE_CLAIM = (
    r"\b(?:scientific(?:ally)?|science[ -]backed|research[ -]backed|evidence[ -]based|proven|"
    r"spaced repetition|active recall|retrieval practice|long[ -]term retention|"
    r"(?:improv\w*|boost\w*|increas\w*)\s+(?:your\s+)?(?:retention|memory|recall|learning)|"
    r"(?:remember|learn)\s+(?:more|faster|better|for longer))\b"
)
CREDENTIAL = re.compile(
    r"BEGIN [A-Z ]*PRIVATE KEY|"
    r"""\b(?i:password|passcode|passwd|pwd|team[_ -]?id|(?:api|auth|secret|private)[_ -]?key|access[_ -]?token|client[_ -]?secret|phone(?:[_ -]?number)?)["'`*]*\s*[:=][ \t]*\S|"""
    r"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b|\b(?:sk|ghp|gho|xox[baprs])[-_][A-Za-z0-9_-]{16,}\b|"
    r"(?<![A-Za-z0-9])(?=[A-Z0-9]{10}\b)(?=[A-Z0-9]*[A-Z])(?=[A-Z0-9]*\d)[A-Z0-9]{10}\b|"
    r"(?<!\w)[A-Za-z0-9_-]+\.p8\b|"
    r"(?<!\w)[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b|"
    r"(?<!\w)(?:\+?1[ .-]?)?(?:\(\d{3}\)[ .-]?|\d{3}[ .-])\d{3}[ .-]\d{4}\b"
)
PLACEHOLDER = re.compile(r"<OWNER: [A-Za-z][A-Za-z0-9 .()/_-]*>")
SECRET_NAME = re.compile(r"\bsecrets\.([A-Z][A-Z0-9_]*)\b")
DOCS = {
    "README.md": "App Store submission drafts",
    "listing.md": "App Store listing and subscriptions",
    "review-notes.md": "App Review notes",
    "demo-accounts.md": "App Review demo accounts",
    "age-rating.md": "Age-rating questionnaire",
    "app-privacy.md": "App Privacy answers",
    "asc-setup-checklist.md": "App Store Connect setup checklist",
}


class VerificationError(Exception):
    """An error safe to print without echoing source values."""


def require(condition, location, rule, explanation):
    if not condition:
        raise VerificationError(f"{location}: {rule}: {explanation}")


def read(root, relative):
    path = root / relative
    require(path.is_file() and path.resolve().is_relative_to(root), relative,
            "required-file", "expected a file inside the supplied directory")
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as error:
        raise VerificationError(f"{relative}: input-read: could not read UTF-8") from error


def read_json(root, relative):
    def unique_object(pairs):
        result = dict(pairs)
        require(len(result) == len(pairs), relative, "json", "duplicate JSON key")
        return result

    try:
        return json.loads(read(root, relative), object_pairs_hook=unique_object)
    except (ValueError, RecursionError) as error:
        raise VerificationError(f"{relative}: json: invalid JSON") from error


def read_plist(root, relative):
    try:
        data = plistlib.loads(read(root, relative).encode())
        require(isinstance(data, dict), relative, "plist", "expected a plist dictionary")
        return data
    except (ValueError, TypeError, plistlib.InvalidFileException) as error:
        raise VerificationError(f"{relative}: plist: invalid XML plist") from error


def citation(repo, value, location):
    match = re.fullmatch(r"([a-zA-Z0-9_+@./-]+)(?::([1-9][0-9]*))?", value)
    require(match and not Path(match[1]).is_absolute() and ".." not in Path(match[1]).parts
            and not any(part.startswith(".") for part in Path(match[1]).parts)
            and "secrets" not in match[1].lower() and ".p8" not in match[1].lower()
            and not match[1].startswith("docs/appstore/"),
            location, "citation", "expected an existing repo-relative source citation")
    target = repo / match[1]
    require(target.is_file() and not target.is_symlink() and target.resolve().is_relative_to(repo),
            location, "citation", "expected an existing repo-relative source citation")
    if match[2]:
        require(int(match[2]) <= len(read(repo, match[1]).splitlines()), location, "citation",
                "source line does not exist")


def check_credentials(value, location):
    scrubbed = PLACEHOLDER.sub("", value)
    require(not CREDENTIAL.search(scrubbed), location, "credential",
            "possible credential or personal contact value (redacted)")


def scan_data(value, location):
    if isinstance(value, dict):
        for key, child in value.items():
            check_credentials(key, location)
            require(not re.fullmatch(r"password|passwd|pwd|passcode|team[_ -]?id|phone", key, re.I)
                    or (isinstance(child, str) and PLACEHOLDER.fullmatch(child)),
                    location, "credential", "credential or contact field requires an owner placeholder")
            if key == "status":
                require(child in (BANNER, TODO), location, "owner-status", "expected draft or owner TODO status")
            scan_data(child, location)
    elif isinstance(value, list):
        for child in value:
            scan_data(child, location)
    elif isinstance(value, str):
        check_credentials(value, location)


def listing_rules(repo, data):
    listing = data["listing"]
    require(set(listing) == set(LISTING_FIELDS), "listing", "listing-fields", "expected all listing fields")
    for field, maximum in {"name": 30, "subtitle": 30, "promotional_text": 170,
                           "description": 4000, "keywords": 100}.items():
        value = listing[field]
        length = len(value.encode("utf-8")) if field == "keywords" else len(value)
        require(value.strip() and 0 < length <= maximum, f"listing.{field}", f"listing-{field}-length",
                f"expected at most {maximum} {'UTF-8 bytes' if field == 'keywords' else 'characters'}")
    keywords = listing["keywords"].split(",")
    require(all(keyword and keyword == keyword.strip() for keyword in keywords)
            and len({keyword.casefold() for keyword in keywords}) == len(keywords),
            "listing.keywords", "keyword-format", "expected comma-separated unique keywords without padding")
    require(not re.search(COMPETITORS, listing["keywords"], re.I), "listing.keywords", "keyword-brand",
            "Guideline 2.3.7 bars competitor names and catalog titles/authors as keywords")
    catalog_terms = {
        " ".join(book[field].casefold().split())
        for path in LOCAL_CATALOGS for book in read_json(repo, path)["books"]
        for field in ("title", "author") if book.get(field)
    }
    require(not {" ".join(keyword.casefold().split()) for keyword in keywords} & catalog_terms,
            "listing.keywords", "keyword-brand", "Guideline 2.3.7 bars catalog titles and authors")
    keyword_sources = data["keyword_sources"]
    require(set(keyword_sources) == set(keywords), "listing.keywords", "keyword-source",
            "each keyword needs its own feature source")
    for keyword in keywords:
        citation(repo, keyword_sources[keyword], "listing.keyword_sources")

    catalog = read_json(repo, CATALOG)
    localizations = {locale for entry in catalog["strings"].values() for locale in entry.get("localizations", {})}
    require(catalog["sourceLanguage"] == "en" and localizations <= {"en"} and listing["locale"] == "en-US",
            "listing.locale", "listing-locale", "expected English (U.S.) for the English-only catalog")
    require(listing["eula"] == EULA, "listing.eula", "standard-eula", "OD-21 requires Apple's standard EULA")
    require(re.fullmatch(r"(?:<OWNER: marketing URL>|https://[a-z0-9-]+(?:\.[a-z0-9-]+)+(?:/[^\s<>]*)?)?",
                         listing["marketing_url"]), "listing.marketing_url", "owner-marketing",
            "expected an https address, an empty value or the owner placeholder")
    require(re.fullmatch(r"\d{4} [^\s©].*", listing["copyright"]), "listing.copyright", "copyright-format",
            "expected the year and the owner; App Store Connect adds the symbol")
    require(all(listing[field].strip() for field in ("copyright", "primary_category", "secondary_category")),
            "listing", "listing-fields", "copyright and both category choices are required")

    links_source = read(repo, ROUTING + "ChapterFlowWebLinks.swift")
    host_source = read(repo, ROUTING + "DeepLink.swift")
    host = re.search(r'\bstatic let webAppDomain\s*=\s*"([a-z0-9.-]+)"', host_source)
    require(host, "listing URLs", "legal-host", "could not read the in-app host")
    path_by_field = {}
    for name in ("privacy", "support"):
        path = re.search(rf'\bstatic let {name}\s*=\s*page\("(/[^"]+)"\)', links_source)
        field = f"{name}_url"
        require(host and path and listing[field] == f"https://{host[1]}{path[1]}",
                f"listing.{field}", "legal-url", "must equal the in-app URL")
        if path:
            path_by_field[field] = path[1]

    copy_fields = {field: listing[field] for field in
                   ("name", "subtitle", "promotional_text", "description", "keywords")}
    for index, product in enumerate(data["subscriptions"]):
        label = f"subscriptions[{index}]"
        for field, limit in (("display_name", 30), ("description", 45)):
            require(0 < len(product[field].strip()) <= len(product[field]) <= limit,
                    f"{label}.{field}", "subscription-copy", f"expected 1–{limit} characters")
            copy_fields[f"{label}.{field}"] = product[field]

    sources = data["copy_sources"]
    for field, copy in copy_fields.items():
        for decision, pattern in DEFERRED_COPY.items():
            require(not re.search(pattern, copy, re.I), field, "deferred-feature",
                    f"launch copy contains a deferred feature ({decision})")
        require(not re.search(STEERING, copy, re.I), field, "web-steering",
                "OD-11 and Guideline 3.1.1 forbid steering and price comparisons")
        require(not re.search(r"[$€£]\s*\d|\b\d+(?:[.,]\d{2})\s*(?:USD|CAD|/\s*(?:mo|yr))\b", copy, re.I),
                field, "listing-price", "OD-36 leaves display prices to App Store Connect")
        if field != "keywords":
            for paragraph in copy.split("\n\n"):
                if re.search(SCIENCE_CLAIM, paragraph, re.I):
                    require(paragraph in data["science_sources"], field, "science-claim",
                            "learning efficacy wording requires an exact claim and a supporting source")
                require(paragraph in sources, field, "copy-source", "listing copy needs a source for each paragraph")
    paragraphs = {paragraph for field, copy in copy_fields.items() if field != "keywords"
                  for paragraph in copy.split("\n\n")}
    require(set(sources) == paragraphs and set(data["science_sources"]) <= paragraphs, "listing",
            "copy-source", "sources must match current listing copy")
    for source in (*sources.values(), *data["science_sources"].values()):
        citation(repo, source, "listing.copy_sources")
    eula = re.search(r'"(https://www\.apple\.com/[^"\s]+/stdeula/)"', read(repo, PAYWALL_LINKS))
    require(eula, PAYWALL_LINKS, "terms-link", "could not read the in-app standard EULA address")
    lines = listing["description"].splitlines()
    require(f"Terms of Use: {eula[1]}" in lines and f"Privacy Policy: {listing['privacy_url']}" in lines,
            "listing.description", "terms-link", "the description must link the terms and the privacy policy")
    require(ORIGINAL_CONTENT in lines, "listing.description", "original-content",
            "the description must say the content is original and not the books")
    return host[1], path_by_field


def review_rules(repo, data, workflow, upload):
    review = data["review"]
    flows = review["flows"]
    require(set(flows) == set(REVIEW_FLOWS), "review.flows", "review-flow",
            "expected all nine reviewer flows")
    for name, flow in flows.items():
        require(flow["navigation"].strip() and flow["instructions"].strip() and flow["sources"],
                f"review.flows.{name}", "review-flow", "expected navigation, instructions and sources")
        for source in flow["sources"]:
            citation(repo, source, f"review.flows.{name}")
    require(len(review["paste_block"].encode("utf-8")) <= 4000, "review.paste_block", "review-length",
            "App Review paste block exceeds 4,000 UTF-8 bytes")
    require(review["content"]["statement"] == ORIGINAL_CONTENT, "review.content", "original-content",
            "the review notes must repeat the description's sentence about original content")
    citation(repo, review["content"]["source"], "review.content")
    require(review["accounts"] == REVIEW_ACCOUNTS, "review.accounts", "review-accounts",
            "keep the placeholders for the Pro and the expendable account")
    require(review["paste_block"] == review_paste(review), "review.paste_block", "review-parity",
            "paste block must contain the sign-in statement and all current reviewer flows")
    require(review["contact"] == {"name": "<OWNER: App Review contact name>",
                                 "email": "<OWNER: App Review contact email>",
                                 "telephone": "<OWNER: App Review contact phone>"},
            "review.contact", "owner-contact", "use the owner contact placeholders")
    # The sign-in statement has its own rule below.
    written = review_paste({**review, "sign_in": {"statements": []}})
    require(not INTERNAL.search(PLACEHOLDER.sub("", written)), "review.paste_block", "review-internal",
            "App Review reads this text; keep planning notes and owner tasks out of it")
    claims = " ".join([review["paste_block"], *review["sign_in"]["statements"]])
    require(not re.search(r"\bgoogle\b", claims, re.I) or re.search(r"\bapple\b", " ".join(
        review["sign_in"]["statements"]), re.I), "review.sign_in", "google-without-apple",
        "OD-38 requires Apple wherever Google is offered")
    require(not re.search(STEERING, review["paste_block"], re.I), "review", "web-steering",
            "reviewer notes must not direct a purchase off the app")
    social = flows["social"]
    social_text = f"{social['navigation']}\n{social['instructions']}"
    for label, source in SOCIAL_PATH.items():
        require(re.search(rf"\b{re.escape(label)}\b", social_text) and source in social["sources"]
                and f'"{label}"' in read(repo, source), "review.flows.social", "social-path",
                "each named control must be cited and drawn by its source at HEAD")

    info = read_plist(repo, "Config/Info.plist")
    # Only inspect whether the workflow mapping has a value. Never echo or
    # interpret the provider list, a release secret.
    provider_input = re.search(r"(?m)^[ \t]*CF_COGNITO_FEDERATED_PROVIDERS:[ \t]*([^\n#]+)", workflow)
    wired = bool(provider_input and provider_input[1].strip() not in {"", '""', "''", "null", "~"})
    federated = "CognitoFederatedProviders" in info and wired
    if federated:
        require(set(HOSTED_KEYS) <= info.keys(), "Config/Info.plist", "hosted-ui-keys",
                "federated release needs all four hosted-UI keys")
    sign_in = review["sign_in"]
    statements = sign_in["statements"]
    conditional = [f"{FEDERATED} {SIGN_IN_CONFIRM}", f"{FALLBACK} {SIGN_IN_CONFIRM}"]
    expected = [conditional, [FEDERATED]] if federated else [[EMAIL_ONLY]]
    require(sign_in["case"] == ("federated" if federated else "email-only") and statements in expected,
            "review.sign_in", "sign-in-case", "sign-in statements disagree with plist and release workflow wiring")
    require(not upload or statements != conditional, "review.sign_in", "conditional-sign-in",
            "confirm the sign-in case and retain one sentence for upload")
    require(not (upload and statements == [FEDERATED] and any(
        not re.search(rf"(?m)^\s*{name}:[ \t]*[^\s#]", workflow) for name in HOSTED_KEYS.values()
    )), WORKFLOW, "hosted-ui-keys", "federated upload needs all four release inputs")


def review_paste(review):
    parts = [
        " ".join(review["sign_in"]["statements"]),
        review["content"]["statement"],
        "\n".join(["Reviewer accounts", "Free account: in the sign-in fields of App Review Information.",
                   *(f"{name}: {login}" for name, login in review["accounts"].items())]),
    ]
    for name, title in REVIEW_FLOWS.items():
        flow = review["flows"][name]
        parts.append(f"{title}\n{flow['navigation']}\n{flow['instructions']}")
    return "\n\n".join(parts)


def reflection_rules(repo, data):
    """Reflections the app keeps private are never described as reaching others."""
    if REFLECTIONS_PRIVATE not in read(repo, REFLECTIONS):
        return

    def strings(value, location):
        if isinstance(value, dict):
            for key, child in value.items():
                yield from strings(child, f"{location}.{key}")
        elif isinstance(value, list):
            for child in value:
                yield from strings(child, location)
        elif isinstance(value, str):
            yield location, value

    for location, value in strings(data, "appstore-package"):
        require(not REFLECTION_SHARED.search(value), location, "reflection-privacy",
                "reflections are private at HEAD; no draft may show them to other readers")


def demo_rules(repo, data):
    demo = data["demo_accounts"]
    require(set(demo["accounts"]) == {"Free", "Pro", "Deletion"}, "demo_accounts.accounts", "demo-plans",
            "expected exactly one Free, one Pro and one expendable reviewer account")
    require(demo["creator"] == "Owner" and demo["timing"] == "After the W8 backend deploy (OD-26)"
            and demo["verification"].strip() and demo["source"], "demo_accounts", "demo-setup",
            "require an owner, W8 dependency, W9 verification and an entitlement citation")
    citation(repo, demo["source"], "demo_accounts.source")
    scenario = demo["scenario"]
    citation(repo, scenario["source"], "demo_accounts.scenario")
    require(scenario["author"] == "Pro" and scenario["reader"] == "Free" and scenario["state"] == "Approved"
            and f"{scenario['book']}, chapter {scenario['chapter']}" in data["review"]["paste_block"],
            "demo_accounts.scenario", "demo-scenario",
            "expected one approved scenario on the chapter the review notes name")
    require(demo["sandbox_purchases"] == SANDBOX_LANE and demo["steps"] and all(
        any(name in step for step in demo["steps"]) for name in (
            SANDBOX_LANE["allowlist_secret"], SANDBOX_LANE["switch_variable"], "deploy")
    ), "demo_accounts.sandbox_purchases", "demo-sandbox",
            "expected the allowlist, the switch and the server deploy by name")
    for name, account in demo["accounts"].items():
        expected = {
            "onboarding": "Complete", "book_in_progress": scenario["book"],
            "reflections": 0 if name == "Deletion" else 1,
            "paired_with": {"Free": "Pro", "Pro": "Free"}.get(name),
            "grant": "Admin Pro grant" if name == "Pro" else "Free plan",
            "proSource": "admin" if name == "Pro" else None,
        }
        require(account == expected, f"demo_accounts.{name}", "demo-state",
                "expected the reviewer seed state and the admin-only Pro grant")


def age_rules(repo, data):
    basis = data["age_rating_basis"]
    require(basis["statement"].strip() and "\n" not in basis["statement"], "age_rating_basis", "age-basis",
            "say which titles the content answers cover")
    citation(repo, basis["source"], "age_rating_basis")
    age = data["age_rating"]
    require(set(age) == set(AGE_ITEMS), "age_rating", "age-item", "expected all questionnaire items")
    for item, (allowed, _) in AGE_ITEMS.items():
        row = age[item]
        require(row.get("answer"), "age_rating", "age-answer-required", "each item requires an answer")
        require(row["answer"] in allowed, "age_rating", "age-answer",
                "answer is outside the item's allowed set")
        require(row.get("reason", "").strip() and "\n" not in row["reason"], "age_rating", "age-evidence",
                "each item requires a one-line reason")
        if row.get("source"):
            citation(repo, row["source"], "age_rating")


def age_result(age):
    """The rating Apple's global table gives these answers."""
    return max((AGE_ITEMS[item][1].get(row.get("answer"), "4+") for item, row in age.items() if item in AGE_ITEMS),
               key=RATINGS.index, default="4+")


def purpose_titles(purposes):
    return ", ".join(PRIVACY_PURPOSES.get(purpose, purpose) for purpose in purposes)


def manifest_difference(planned, declared):
    """How the app manifest's purposes differ from the ones the package asks for, or None."""
    parts = []
    for name in sorted({*planned, *declared}):
        wanted, found = set(planned.get(name, [])), set(declared.get(name, []))
        for verb, purposes in (("lacks", wanted - found), ("also lists", found - wanted)):
            if purposes:
                parts.append(f"{PRIVACY_TYPES[name][1]} {verb} {purpose_titles(sorted(purposes))}")
    return f"{APP_MANIFEST}: privacy-manifest-differs: {'; '.join(parts)}" if parts else None


def privacy_rules(repo, data):
    """The label answers equal what the app and its libraries declare.

    Returns how the app manifest still differs from the package, or None.
    """
    privacy = data["app_privacy"]
    require(privacy["collects_data"] == "Yes" and privacy["tracking"] == "No", "app_privacy", "privacy-answers",
            "expected data collection without tracking")
    manifest = read_plist(repo, APP_MANIFEST)
    require(manifest["NSPrivacyTracking"] is False and manifest["NSPrivacyTrackingDomains"] == [], APP_MANIFEST,
            "privacy-tracking", "the label answers no tracking")
    own = [(row[DATA_TYPE], row[DATA_TYPE + "Linked"], row[DATA_TYPE + "Tracking"], row[DATA_TYPE + "Purposes"])
           for row in manifest["NSPrivacyCollectedDataTypes"]]
    # The record also restates the app's own manifest, which is read above.
    libraries = [(row["type"], row["linked"], row["tracking"], row["purposes"])
                 for library in read_json(repo, SDK_MANIFESTS)["manifests"] if library["path"] != Path(APP_MANIFEST).name
                 for row in library["collected"]]
    expected = {}
    for name, linked, tracking, purposes in own + libraries:
        row = expected.setdefault(name.removeprefix(DATA_TYPE), {"linked": False, "tracking": False, "purposes": []})
        row["linked"] |= linked
        row["tracking"] |= tracking
        row["purposes"] = sorted({*row["purposes"], *(purpose.removeprefix(PURPOSE) for purpose in purposes)})
    expected.setdefault("DeviceID", DEVICE_ID)
    for name, purposes in LABEL_PURPOSES.items():
        if name in expected:
            expected[name] = {**expected[name], "purposes": sorted({*expected[name]["purposes"], *purposes})}
    require(expected["DeviceID"] == DEVICE_ID, APP_MANIFEST, "privacy-device-id",
            "Device ID must be linked, for App Functionality and announcements, without tracking")
    rows = privacy["data_types"]
    require(set(rows) == set(expected) and set(rows) <= set(PRIVACY_TYPES), "app_privacy.data_types", "privacy-types",
            "the label must list exactly the data types the app and its libraries declare")
    for name, row in rows.items():
        require({key: row[key] for key in ("linked", "tracking", "purposes")} == expected[name],
                f"app_privacy.{name}", "privacy-manifest", "the answers must match the privacy manifests")
        require(row["reason"].strip() and "\n" not in row["reason"], f"app_privacy.{name}", "privacy-evidence",
                "each data type requires a one-line reason")
        citation(repo, row["source"], f"app_privacy.{name}")
    # What the app manifest has to list, so that it and the library manifests
    # add up to the label.
    planned = privacy["manifest_purposes"]
    totals = {name: set(purposes) for name, purposes in planned.items()}
    for name, _, _, purposes in libraries:
        totals.setdefault(name.removeprefix(DATA_TYPE), set()).update(
            purpose.removeprefix(PURPOSE) for purpose in purposes)
    require(totals == {name: set(row["purposes"]) for name, row in rows.items()},
            "app_privacy.manifest_purposes", "privacy-manifest-purposes",
            "the purposes for the app manifest and those of the libraries must add up to the label")
    return manifest_difference(planned, {
        name.removeprefix(DATA_TYPE): [purpose.removeprefix(PURPOSE) for purpose in purposes]
        for name, _, _, purposes in own})


def paywall_image_rules(repo):
    path = repo / PAYWALL_IMAGE
    require(path.is_file() and not path.is_symlink(), PAYWALL_IMAGE, "subscription-image",
            "--for-upload requires the paywall image for the subscription review")
    header = path.read_bytes()[:24]
    require(header[:8] == b"\x89PNG\r\n\x1a\n" and header[12:16] == b"IHDR"
            and struct.unpack(">II", header[16:24]) == PAYWALL_IMAGE_SIZE, PAYWALL_IMAGE, "subscription-image",
            "expected a 1320 × 2868 PNG")


def entitlements(repo, project):
    configs = re.findall(r"\bbuildSettings\s*=\s*\{(.*?)\n\s*\};", project, re.S)
    discovered = set(re.findall(r'\bPRODUCT_BUNDLE_IDENTIFIER\s*=\s*"?([\w.-]+)"?\s*;', project))
    require(discovered, PROJECT, "zero-bundle-ids", "found zero bundle IDs")
    result = {}
    for config in configs:
        bundle = re.search(r'\bPRODUCT_BUNDLE_IDENTIFIER\s*=\s*"?([\w.-]+)"?\s*;', config)
        source = re.search(r'\bCODE_SIGN_ENTITLEMENTS\s*=\s*"?([\w./-]+)"?\s*;', config)
        if bundle and bundle[1] != f"{APP_ID}.uitests":
            require(source, PROJECT, "entitlements-file", "shipping bundle lacks an entitlements mapping")
            if source:
                result.setdefault(bundle[1], set()).add(source[1])
    require(result, PROJECT, "zero-entitlements", "found zero shipping entitlements files")
    require(set(result) == discovered - {f"{APP_ID}.uitests"}, PROJECT, "entitlements-file",
            "could not map every shipping bundle to its entitlements")
    checked = {}
    # Inspect tracked project source roots, including an unreferenced plist added
    # to a target directory. Avoid traversing package checkout/build caches.
    files = {path.as_posix() for paths in result.values() for path in map(Path, paths)}
    files.update(path.relative_to(repo).as_posix() for path in repo.glob("*/*.entitlements")
                 if path.is_file() and not path.parent.name.startswith("."))
    for source in sorted(files):
        caps = read_plist(repo, source)
        require("com.apple.developer.applesignin" not in caps, source, "applesignin-entitlement",
                "OD-38 uses Cognito hosted UI without the native entitlement")
        checked[source] = caps
    actual = {}
    for bundle, paths in sorted(result.items()):
        require(len(paths) == 1, PROJECT, "entitlements-file", "bundle uses different entitlements files by configuration")
        source = next(iter(paths))
        actual[bundle] = {"status": TODO, "source": source, "capabilities": checked[source]}
    return actual


def release_secret_names(workflow):
    return set(SECRET_NAME.findall("\n".join(
        line for line in workflow.splitlines() if not line.lstrip().startswith("#")
    )))


def checklist_rules(repo, data, project, workflow, upload, host):
    checklist = data["checklist"]
    actual_bundles = entitlements(repo, project)
    bundles = checklist["bundles"]
    require(bundles.keys() == actual_bundles.keys(), "checklist.bundles", "bundle-id",
            "checklist must cover exactly the shipping bundle IDs")
    for bundle in bundles.keys() & actual_bundles.keys():
        require(bundles[bundle] == actual_bundles[bundle], "checklist.bundles", "bundle-capability",
                "capabilities and entitlement source must match the shipping bundle")
    require(checklist["release_secrets"] == {name: TODO for name in release_secret_names(workflow)}
            and checklist["release_secrets"], "checklist.release_secrets", "release-secret",
            "release secrets must match the workflow exactly, by name")
    expected_env = {name: TODO for names in BACKEND_NAMES.values() for name in names}
    expected_env["APNS_HOST"] = TODO
    require(checklist["backend_env"] == expected_env, "checklist.backend_env", "backend-env",
            "expected exactly the OD-04 backend names, including the unset-in-prod APNS_HOST")
    require(checklist["backend_env_notes"] == {"APNS_HOST": "Leave unset in production."},
            "checklist.backend_env_notes", "backend-env", "APNS_HOST must stay unset in production")

    record = checklist["app_record"]
    require(record == {"status": TODO, "team": "<OWNER: Apple Team ID>", "bundle_id": APP_ID,
                       "apple_id": "6787864558", "subscription_group_id": "22211821",
                       "subscription_group_name": "ChapterFlow Pro",
                       "subscription_group_display_name": "ChapterFlow Pro"},
            "checklist.app_record", "app-record", "expected the existing OD-04 app and subscription group")
    kit = read_json(repo, STOREKIT)
    groups = kit["subscriptionGroups"]
    kit_rows = [row for group in groups for row in group["subscriptions"]]
    kit_products = {row["productID"]: row for row in kit_rows}
    drafts = {row["product_id"]: row for row in data["subscriptions"]}
    require(kit_products and len(kit_products) == len(kit_rows) and len(drafts) == len(data["subscriptions"])
            and kit_products.keys() == drafts.keys() == PRODUCTS.keys() and not kit.get("products")
            and not kit.get("nonRenewingSubscriptionProducts") and not kit.get("nonConsumableProducts"),
            "checklist.products", "product-id", "expected exactly both OD-04 StoreKit products")
    require(len(groups) == 1 and groups[0]["id"] == record["subscription_group_id"]
            and groups[0]["name"] == record["subscription_group_name"],
            STOREKIT, "subscription-group", "StoreKit group must match OD-04")
    for product_id in sorted(PRODUCTS.keys() & kit_products.keys() & drafts.keys()):
        apple_id, expected_price, period = PRODUCTS[product_id]
        row = drafts[product_id]
        require((row["apple_id"], row["asc_us_price"], row["period"], row["status"], row["asc_record_state"])
                == (apple_id, expected_price, period, TODO, "Missing Metadata"), "checklist.products",
                "product-record", "draft must match the recorded OD-04 subscription metadata, price and status")
        require(row["review_note"].strip() and "\n" not in row["review_note"] and len(row["review_note"]) <= 4000
                and not INTERNAL.search(row["review_note"]) and row["review_screenshot"] == PAYWALL_IMAGE,
                "checklist.products", "subscription-review", "expected one review-note line and the paywall image path")
        source = kit_products[product_id]
        require(source["recurringSubscriptionPeriod"] == period and source["familyShareable"] is False,
                STOREKIT, "product-configuration", "OD-05 requires recurring products with Family Sharing disabled")
        if source["displayPrice"] != expected_price:
            print("FINDING: OD-36: W5-RELEASE-LANE: StoreKit displayPrice differs from ASC for " + product_id)
            require(not upload, STOREKIT, "storekit-price", "OD-36 mismatch blocks upload")

    tasks = {"paid_apps_agreement", "trader_status", "digital_goods", "subscription_group",
             "availability", "provisioning", "review_screenshots", "review_contact",
             "asc_api_key", "apns_key", "od20_catalog", "cognito_hosted_ui", "terms_deploy"}
    require(checklist["tasks"].keys() == tasks and all(
        row.get("status") == TODO and row.get("instructions", "").strip()
        for row in checklist["tasks"].values()
    ), "checklist.tasks", "owner-status", "each required checklist action must be an owner TODO")
    require("China mainland unselected" in checklist["tasks"]["availability"]["instructions"], "checklist.tasks",
            "availability-china", "apps with book content need a publishing permit there")
    comments = read_json(repo, "scripts/l10n-comments.json")
    catalog = read_json(repo, CATALOG)["strings"]
    od20 = {key for key, entry in catalog.items() if "pending owner approval (OD-20)" in entry.get("comment", "")}
    require(od20 and od20 == set(checklist["tasks"]["od20_catalog"]["keys"]) == {
        key for key, comment in comments.items() if "pending owner approval (OD-20)" in comment
    }, "checklist.tasks.od20_catalog", "od20-keys", "expected the marked catalog keys")
    require(checklist["tasks"]["cognito_hosted_ui"]["inputs"] == sorted(HOSTED_KEYS.values()),
            "checklist.tasks.cognito_hosted_ui", "hosted-ui-keys", "expected all four release input names")
    require(checklist["tasks"]["terms_deploy"]["route"] == "POST /book/me/terms",
            "checklist.tasks.terms_deploy", "terms-deploy", "expected the W8 terms deployment owner action")
    # There is no staging server: App Store Connect gets the production address
    # for the Production URL and for the Sandbox URL.
    assn_url = f"https://{host}{ASSN_PATH}"
    require(checklist["assn"] == {"status": TODO, "production": assn_url, "sandbox": assn_url},
            "checklist.assn", "assn-url",
            "expected the production notification route for both Production and Sandbox")


def backend_rules(backend, data, host, paths, upload):
    checks = {
        "legal URL paths": ("lib/legal-urls.ts",),
        "copyright entity": ("lib/legal-entity.ts",),
        "OD-04 environment names": tuple(BACKEND_NAMES),
        "ASSN V2 route": (ASSN_ROUTE, "docs/ENVIRONMENT.md", "next.config.ts"),
    }
    if backend is None:
        for check in checks:
            print(f"NOT EVALUATED: {check}")
        require(not upload, "backend", "backend-required", "--for-upload requires backend source evidence")
        return
    require(backend.is_dir(), "--backend-dir", "backend-dir", "expected a directory of extracted backend files")

    def name(relative):
        return relative.replace("/", "--")

    def source(relative):
        return read(backend, name(relative))

    # A check runs only when every file it reads was extracted; otherwise it is
    # reported NOT EVALUATED with the missing files named, never passed.
    evaluated, skipped = [], []
    for check, files in checks.items():
        missing = [relative for relative in files if not (backend / name(relative)).exists()]
        if missing:
            print(f"NOT EVALUATED: {check} (missing from --backend-dir: {', '.join(missing)})")
            skipped.append(check)
        else:
            evaluated.append(check)
    require(evaluated, "--backend-dir", "backend-empty", "the directory holds none of the backend sources")

    if "legal URL paths" in evaluated:
        legal = source("lib/legal-urls.ts")
        for path in paths.values():
            require(re.search(rf'\bpath\s*:\s*"{re.escape(path)}"', legal),
                    "backend/lib/legal-urls.ts", "backend-legal-url", "legal path is missing")
    if "copyright entity" in evaluated:
        entity = re.search(r'\bLEGAL_ENTITY_NAME\s*=\s*"([^"]+)"', source("lib/legal-entity.ts"))
        require(entity and re.fullmatch(rf"\d{{4}} {re.escape(entity[1])}", data["listing"]["copyright"]),
                "listing.copyright", "backend-entity", "copyright must name the backend legal entity")
    if "OD-04 environment names" in evaluated:
        for relative, names in BACKEND_NAMES.items():
            code = source(relative)
            for env in sorted(names):
                require(re.search(rf"\b{re.escape(env)}\b", code), f"checklist.backend_env.{env}",
                        "backend-env-source", "OD-04 variable name is missing from its backend source")
    if "ASSN V2 route" in evaluated:
        route = source(ASSN_ROUTE)
        guide = source("docs/ENVIRONMENT.md")
        config = source("next.config.ts")
        require(re.search(r"\bexport\s+(?:async\s+)?function\s+POST\b", route)
                and f"https://<prod-apex>{ASSN_PATH}" in guide
                and not re.search(r"(?m)^\s*basePath\s*:", config),
                "checklist.assn", "backend-assn", "expected POST route and the production URL in the environment guide")
    print("EVALUATED: " + ", ".join(evaluated))
    require(not (upload and skipped), "backend", "backend-required",
            "--for-upload requires every backend check to be evaluated")


def block(value):
    return f"```text\n{value}\n```"


def section(heading, content):
    return f"## {heading}\n\n{content}"


def items(data):
    return "\n".join(f"- {key} — {value}" for key, value in data.items())


def render_docs(data):
    listing = [section(label, block(data["listing"][key])) for key, label in LISTING_FIELDS.items()]
    for product in data["subscriptions"]:
        listing.append(section(product["product_id"], "\n\n".join([
            "Display name", block(product["display_name"]), "Description",
            block(product["description"]), "Review note", block(product["review_note"]),
            f"Review screenshot: `{product['review_screenshot']}`", "Price as configured in App Store Connect.",
        ])))
    listing.append(section("Copy sources", items({
        claim.replace("\n", " "): f"`{source}`" for claim, source in data["copy_sources"].items()
    })))
    listing.append(section("Keyword sources", items({
        keyword: f"`{source}`" for keyword, source in data["keyword_sources"].items()
    })))
    if data["science_sources"]:
        listing.append(section("Learning claim sources", items(data["science_sources"])))

    review = data["review"]
    notes = [
        section("App Review contact", items(review["contact"])),
        section("Review Notes paste block", block(review["paste_block"])),
        section("Source references", f"- Original content — `{review['content']['source']}`\n" + "\n".join(
            f"- {REVIEW_FLOWS[name]} — " + ", ".join(f"`{path}`" for path in review["flows"][name]["sources"])
            for name in REVIEW_FLOWS if name in review["flows"]
        )),
    ]
    demo = data["demo_accounts"]
    accounts = [
        section("Owner setup", f"{demo['creator']} · {demo['timing']}\n\n" + "\n".join(
            f"{number}. {step}" for number, step in enumerate(demo["steps"], 1))),
        section("W9 verification", demo["verification"] + f"\n\nSource: `{demo['source']}`"),
        *[section(name, items({key: str(value) if value is not None else "none"
                               for key, value in account.items()}))
          for name, account in demo["accounts"].items()],
        section("Approved scenario", items({key: f"`{value}`" if key == "source" else value
                                            for key, value in demo["scenario"].items()})),
        section("Sandbox purchases", items({key: f"`{value}`" for key, value in demo["sandbox_purchases"].items()})),
    ]
    age = [f"With these answers, Apple’s global age-rating table gives {age_result(data['age_rating'])}.",
           f"{data['age_rating_basis']['statement']}\n\nSource: `{data['age_rating_basis']['source']}`"]
    for title, rules in AGE_SECTIONS.items():
        rows = []
        for item in rules:
            row = data["age_rating"].get(item, {})
            rows.append("\n\n".join([f"### {item}", row.get("answer", ""), row.get("reason", ""),
                                     *([f"Source: `{row['source']}`"] if row.get("source") else [])]))
        age.append(section(title, "\n\n".join(rows)))

    label = data["app_privacy"]
    table = ["| Data type | Category | Collected | Linked to the user | Purposes | Used for tracking |",
             "|---|---|---|---|---|---|"]
    details = []
    for name, row in label["data_types"].items():
        category, title = PRIVACY_TYPES.get(name, ("", name))
        table.append(f"| {title} | {category} | Yes | {'Yes' if row['linked'] else 'No'} | "
                     f"{purpose_titles(row['purposes'])} | "
                     f"{'Yes' if row['tracking'] else 'No'} |")
        details.append(f"- {title} — {row['reason']} Source: `{row['source']}`")
    privacy = [
        section("First questions", items({
            "Do you or your third-party partners collect data from this app?": label["collects_data"],
            "Is any of it used to track people?": label["tracking"],
            "Privacy policy URL": data["listing"]["privacy_url"],
        })),
        section("Data types", "\n".join(table)),
        section("What each data type covers", "\n".join(details)),
        section("Purposes for the app’s privacy manifest",
                f"`{APP_MANIFEST}` must list these purposes, so that it and this label agree.\n\n" + items({
                    PRIVACY_TYPES.get(name, ("", name))[1]: purpose_titles(purposes)
                    for name, purposes in label["manifest_purposes"].items()})),
    ]

    setup = data["checklist"]
    bundles = []
    for bundle, row in setup["bundles"].items():
        caps = {f"`{key}`": ", ".join(f"`{value}`" for value in (
            values if isinstance(values, list) else [values])
        ) for key, values in row["capabilities"].items()}
        extra = ("\n\nThe app-private keychain group is the signed application identifier. "
                 "Push uses the distribution profile’s production APNs entitlement."
                 if bundle == APP_ID else "")
        bundles.append(f"### {bundle}\n\n{row['status']} · `{row['source']}`\n\n{items(caps)}{extra}")
    products = [f"- `{row['product_id']}` — {row['status']} · ASC product {row['apple_id']} · "
                f"{row['asc_record_state']} · US ${row['asc_us_price']} · {row['period']}"
                for row in data["subscriptions"]]
    tasks = []
    for name, row in setup["tasks"].items():
        detail = "\n".join(f"- `{value}`" for value in [*row.get("inputs", []), *row.get("keys", [])])
        if row.get("route"):
            detail = f"`{row['route']}`"
        tasks.append(f"### {name.replace('_', ' ').title()}\n\n{row['status']}\n\n{row['instructions']}"
                     + (f"\n\n{detail}" if detail else ""))
    checklist = [
        section("Existing app record", items(setup["app_record"])),
        section("App IDs and capabilities", "\n\n".join(bundles)),
        section("Subscription records", "\n".join(products)),
        section("App Store Server Notifications V2", items(setup["assn"])),
        section("Release workflow secret names", items(setup["release_secrets"])),
        section("Backend production environment names", items({
            name: status + (f" · {setup['backend_env_notes'][name]}" if name in setup["backend_env_notes"] else "")
            for name, status in setup["backend_env"].items()
        })),
        section("Owner actions", "\n\n".join(tasks)),
    ]
    return {
        name: f"# {DOCS[name]}\n\n{BANNER}\n\n" + "\n\n".join(sections) + "\n"
        for name, sections in {
            "listing.md": listing, "review-notes.md": notes, "demo-accounts.md": accounts,
            "age-rating.md": age, "app-privacy.md": privacy, "asc-setup-checklist.md": checklist,
        }.items()
    }


def upload_rules(repo, difference):
    """Report the app manifest and the paywall image together: each may still be open."""
    problems = [difference] if difference else []
    try:
        paywall_image_rules(repo)
    except VerificationError as error:
        problems.append(str(error))
    if problems:
        raise VerificationError("\nERROR: ".join(problems))


def verify(repo, backend, upload):
    files = {name: read(repo, f"docs/appstore/{name}") for name in DOCS}
    relative = "docs/appstore/appstore-package.json"
    data = read_json(repo, relative)
    require(data.get("status") == BANNER, relative, "draft-banner", "expected the draft status")
    scan_data(data, relative)
    for name, contents in files.items():
        require(BANNER in contents.splitlines(), f"docs/appstore/{name}", "draft-banner", "expected the draft banner")
        check_credentials(contents, f"docs/appstore/{name}")
    workflow = read(repo, WORKFLOW)
    project = read(repo, PROJECT)
    host, paths = listing_rules(repo, data)
    review_rules(repo, data, workflow, upload)
    reflection_rules(repo, data)
    demo_rules(repo, data)
    age_rules(repo, data)
    difference = privacy_rules(repo, data)
    checklist_rules(repo, data, project, workflow, upload, host)
    for name, expected in render_docs(data).items():
        require(files[name] == expected, f"docs/appstore/{name}", "document-parity",
                "Markdown fields must mirror the JSON package exactly")
    backend_rules(backend, data, host, paths, upload)
    if upload:
        upload_rules(repo, difference)
    elif difference:
        print(f"NOTE: {difference}")
    label = "upload checks" if upload else "draft checks"
    print(f"PASS: App Store {label}; {len(files)} Markdown drafts and one JSON package")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=Path("."))
    parser.add_argument("--backend-dir", type=Path)
    parser.add_argument("--for-upload", action="store_true")
    args = parser.parse_args()
    try:
        verify(args.repo.resolve(), args.backend_dir.resolve() if args.backend_dir else None, args.for_upload)
    except VerificationError as error:
        print(f"ERROR: {error}", file=sys.stderr)
        return 1
    except (AttributeError, IndexError, KeyError, OSError, TypeError, ValueError, RecursionError):
        print("ERROR: appstore-package.json or source fixture: schema: missing or invalid field (value withheld)",
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
