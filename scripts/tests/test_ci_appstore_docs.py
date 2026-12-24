"""Offline behavioral tests for the App Store draft verifier."""

import copy
import importlib.util
import json
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
VERIFIER = ROOT / "scripts/appstore/verify_appstore_docs.py"
PACKAGE = Path("docs/appstore/appstore-package.json")
HOST = "app.chapterflow.ca"
HOOK_INPUT = "CF_COGNITO_FEDERATED_PROVIDERS"
SOCIAL = "Packages/SocialFeature/Sources/SocialFeature/Views/"
REFLECTIONS = SOCIAL + "Reflections/ReflectionsView.swift"
# The controls the social reviewer path names, and the source drawing each one
# (read at the package head, PublicProfileView.swift:394 "View profile").
SOCIAL_LABELS = {
    "Reading Partners": SOCIAL + "ProfileView.swift",
    "View profile": SOCIAL + "PublicProfileView.swift",
    "More actions": SOCIAL + "Safety/SafetyMenuButton.swift",
    "Reflect": "Packages/ReaderFeature/Sources/ReaderFeature/Views/ChapterEndCTA.swift",
    "Scenarios from other readers": "Packages/EngagementFeature/Sources/EngagementFeature/ChapterApply/ChapterApplySheet.swift",
    "Report": "Packages/EngagementFeature/Sources/EngagementFeature/Scenarios/ScenariosView.swift",
}
EULA_URL = "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/"
ASSN_FILES = ("app/app/api/book/me/billing/apple/notifications/route.ts", "docs/ENVIRONMENT.md", "next.config.ts")


def verifier_module():
    spec = importlib.util.spec_from_file_location("appstore_docs", VERIFIER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class VerifyAppStoreDocsTests(unittest.TestCase):
    def run_verifier(self, root, *options):
        return subprocess.run(
            [sys.executable, str(VERIFIER), "--repo", str(root), *options],
            capture_output=True, text=True, check=False, timeout=30,
        )

    def test_repository_docs_pass_at_head(self):
        self.assertTrue((ROOT / PACKAGE).is_file(), "missing App Store draft package")
        result = self.run_verifier(ROOT)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def fixture(self):
        """Copy the draft schema and use synthetic, minimal source evidence."""
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.backend = self.root / "backend"
        self.backend.mkdir()
        self.v = verifier_module()
        self.data = json.loads((ROOT / PACKAGE).read_text(encoding="utf-8"))
        self.data["review"]["flows"]["audio"]["sources"] = ["Config/Info.plist"]
        self.data["age_rating"]["Unrestricted web access"]["source"] = self.v.ROUTING + "ChapterFlowWebLinks.swift"
        shutil.copytree(ROOT / "docs/appstore", self.root / "docs/appstore", ignore=shutil.ignore_patterns("screenshots"))
        for relative in sorted({
            path for paths in (self.data["copy_sources"].values(), self.data["keyword_sources"].values(),
                               (self.data["demo_accounts"]["source"], self.data["demo_accounts"]["scenario"]["source"],
                                self.data["review"]["content"]["source"]),
                               (self.data["age_rating_basis"]["source"],),
                               (row["source"] for row in self.data["app_privacy"]["data_types"].values()),
                               (row["source"] for row in self.data["age_rating"].values() if "source" in row),
                               (path for flow in self.data["review"]["flows"].values() for path in flow["sources"]))
            for path in paths
        }):
            source = relative.split(":")[0]
            self.write(source, "\n" * 100)
        self.write(self.v.ROUTING + "DeepLink.swift", f'static let webAppDomain = "{HOST}"\n')
        self.write(REFLECTIONS, 'Text("Reflections are private to your account.")\n' + "\n" * 100)
        for label, source in SOCIAL_LABELS.items():
            self.write(source, f'Text("{label}")\n' + "\n" * 100)
        self.write(self.v.ROUTING + "ChapterFlowWebLinks.swift",
                   'static let privacy = page("/privacy")\nstatic let support = page("/support")\n')
        self.write(self.v.PAYWALL_LINKS, f'string: "{EULA_URL}"\n' + "\n" * 100)
        self.manifest = {"NSPrivacyTracking": False, "NSPrivacyTrackingDomains": [], "NSPrivacyCollectedDataTypes": [
            self.collected(name) for name in self.data["app_privacy"]["data_types"]
            if name != "OtherDataTypes"
        ]}
        self.plist(self.v.APP_MANIFEST, self.manifest)
        self.write_json(self.v.SDK_MANIFESTS, {"manifests": [
            {"path": "Library.bundle/PrivacyInfo.xcprivacy", "collected": [{
                "type": "NSPrivacyCollectedDataTypeOtherDataTypes", "linked": False, "tracking": False,
                "purposes": ["NSPrivacyCollectedDataTypePurposeAnalytics"],
            }]},
        ]})
        self.paywall_image()
        main = self.data["checklist"]["bundles"]["com.chapterflow.ios"]
        self.data["checklist"]["bundles"] = {"com.chapterflow.ios": main}
        self.plist(main["source"], main["capabilities"])
        self.write(self.v.PROJECT, "buildSettings = {\n"
                   f"CODE_SIGN_ENTITLEMENTS = {main['source']};\n"
                   'TARGETED_DEVICE_FAMILY = "1,2";\n'
                   "PRODUCT_BUNDLE_IDENTIFIER = com.chapterflow.ios;\n};\n")
        self.info = {"UIBackgroundModes": ["audio"]}
        self.plist("Config/Info.plist", self.info)

        self.data["checklist"]["release_secrets"] = {"ASC_KEY_ID": self.v.TODO}
        self.workflow = "env:\n  ASC_KEY_ID: ${{ secrets.ASC_KEY_ID }}\n"
        self.write(self.v.WORKFLOW, self.workflow)
        groups = [{
            "id": "22211821",
            "name": "ChapterFlow Pro",
            "subscriptions": [{
                "productID": row["product_id"], "displayPrice": row["asc_us_price"],
                "recurringSubscriptionPeriod": row["period"], "familyShareable": False,
            } for row in self.data["subscriptions"]],
        }]
        self.storekit = {"subscriptionGroups": groups}
        self.write_json(self.v.STOREKIT, self.storekit)
        for path in self.v.LOCAL_CATALOGS:
            self.write_json(path, {"books": [{"title": "Fixture title", "author": "Fixture author"}]})
        comment = "pending owner approval (OD-20)"
        keys = self.data["checklist"]["tasks"]["od20_catalog"]["keys"]
        self.write_json(self.v.CATALOG, {"sourceLanguage": "en", "strings": {
            key: {"comment": comment} for key in keys
        }})
        self.write_json("scripts/l10n-comments.json", dict.fromkeys(keys, comment))
        self.backend_file("lib/legal-urls.ts", 'path: "/privacy",\npath: "/support",\n')
        entity = self.data["listing"]["copyright"].split(" ", 1)[1]
        self.backend_file("lib/legal-entity.ts", f'export const LEGAL_ENTITY_NAME = "{entity}";\n')
        for relative, names in self.v.BACKEND_NAMES.items():
            self.backend_file(relative, "\n".join(sorted(names)))
        self.backend_file(self.v.ASSN_ROUTE, "export async function POST(request) {}\n")
        self.backend_file("docs/ENVIRONMENT.md", f"https://<prod-apex>{self.v.ASSN_PATH}\n")
        self.backend_file("next.config.ts", "export default {};\n")
        self.sync()

    def write(self, relative, text):
        target = self.root / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")

    def write_json(self, relative, data):
        self.write(relative, json.dumps(data, ensure_ascii=False))

    def plist(self, relative, data):
        self.write(relative, plistlib.dumps(data).decode("utf-8"))

    def collected(self, name):
        row = self.data["app_privacy"]["data_types"][name]
        prefix = "NSPrivacyCollectedDataType"
        return {prefix: prefix + name, prefix + "Linked": row["linked"], prefix + "Tracking": row["tracking"],
                prefix + "Purposes": [f"{prefix}Purpose{purpose}" for purpose in row["purposes"]]}

    def paywall_image(self, size=(1320, 2868)):
        target = self.root / "docs/appstore/subscription-review/paywall.png"
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(b"\x89PNG\r\n\x1a\n\x00\x00\x00\x0dIHDR" + struct.pack(">II", *size))
        return target

    def backend_file(self, relative, text):
        self.write(self.backend / relative.replace("/", "--"), text)

    def sync(self):
        self.write_json(PACKAGE, self.data)
        for name, contents in self.v.render_docs(self.data).items():
            self.write(PACKAGE.parent / name, contents)

    def sync_review(self):
        self.data["review"]["paste_block"] = self.v.review_paste(self.data["review"])
        self.sync()

    def sign_in(self, case, statements):
        self.data["review"]["sign_in"] = {"case": case, "statements": statements}
        self.data["review"]["paste_block"] = self.v.review_paste(self.data["review"])
        self.sync()

    def check(self, rule=None, *, backend=False, upload=False, finding=None):
        options = []
        if backend:
            options.extend(["--backend-dir", str(self.backend)])
        if upload:
            options.append("--for-upload")
        result = self.run_verifier(self.root, *options)
        output = result.stdout + result.stderr
        if rule:
            self.assertEqual(result.returncode, 1, output)
            self.assertIn(f": {rule}:", output)
        else:
            self.assertEqual(result.returncode, 0, output)
            self.assertIn("PASS: App Store ", output)
        if finding:
            self.assertIn(finding, output)
        return output

    def change_listing(self, key, value):
        self.data["listing"][key] = value
        self.sync()

    def test_minimal_fixture_passes_in_each_mode(self):
        self.fixture()
        self.check(finding="NOT EVALUATED: ASSN V2 route")
        self.check(backend=True, finding="EVALUATED: legal URL paths")
        self.check(backend=True, upload=True)

    def test_subtitle_over_30_fails(self):
        self.fixture()
        self.change_listing("subtitle", "a" * 31)
        self.check("listing-subtitle-length")

    def test_keywords_over_100_bytes_fails(self):
        self.fixture()
        self.change_listing("keywords", "é" * 51)
        self.check("listing-keywords-length")

    def test_promotional_text_over_170_fails(self):
        self.fixture()
        self.change_listing("promotional_text", "a" * 171)
        self.check("listing-promotional_text-length")

    def test_privacy_url_differs_from_app_source_fails(self):
        self.fixture()
        self.change_listing("privacy_url", f"https://{HOST}/other")
        self.check("legal-url")

    def test_deferred_feature_mentioned_fails(self):
        self.fixture()
        for claim in ("CarPlay", "offline Ask", "on-device AI", "Concept Graph", "smart highlights",
                      "referrals", "gifts", "gift codes", "Family Sharing", "annual-upfront"):
            with self.subTest(claim=claim):
                self.change_listing("promotional_text", f"Explore {claim} today.")
                self.check("deferred-feature")

    def test_web_purchase_steering_fails(self):
        self.fixture()
        for claim in ("Subscribe on our website.", "Get Pro at chapterflow.ca.", "Use Stripe.", "It is cheaper."):
            with self.subTest(claim=claim):
                self.change_listing("description", claim)
                self.check("web-steering")

    def test_unsourced_science_claim_fails(self):
        self.fixture()
        self.change_listing("description", "Scientifically proven to improve your recall.")
        self.check("science-claim")

    def test_eula_not_standard_fails(self):
        self.fixture()
        self.change_listing("eula", "Custom terms")
        self.check("standard-eula")

    def test_missing_draft_banner_fails(self):
        self.fixture()
        path = self.root / "docs/appstore/README.md"
        baseline = path.read_text(encoding="utf-8")
        path.write_text(baseline.replace(self.v.BANNER, "Release copy"), encoding="utf-8")
        self.check("draft-banner")

    def test_review_notes_missing_required_flow_fails(self):
        self.fixture()
        original = copy.deepcopy(self.data["review"]["flows"])
        for missing in original:
            with self.subTest(missing=missing):
                self.data["review"]["flows"] = {key: flow for key, flow in original.items() if key != missing}
                self.sync()
                self.check("review-flow")

    def test_review_notes_cited_path_missing_fails(self):
        self.fixture()
        self.data["review"]["flows"]["audio"]["sources"] = ["Sources/Missing.swift"]
        self.sync()
        self.check("citation")

    def test_review_notes_paste_block_over_4000_fails(self):
        self.fixture()
        flow = self.data["review"]["flows"]["audio"]
        flow["instructions"] = "a" * 4001
        self.sync_review()
        self.check("review-length")
        # Apple counts bytes: an arrow is one character and three bytes.
        flow["instructions"] = "→" * 300
        self.sync_review()
        paste = self.data["review"]["paste_block"]
        self.assertLess(len(paste), 4000)
        self.assertGreater(len(paste.encode("utf-8")), 4000)
        self.check("review-length")

    def test_demo_account_spec_missing_free_or_pro_fails(self):
        self.fixture()
        accounts = dict(self.data["demo_accounts"]["accounts"])
        for missing in ("Free", "Pro", "Deletion"):
            with self.subTest(missing=missing):
                self.data["demo_accounts"]["accounts"] = {key: row for key, row in accounts.items() if key != missing}
                self.sync()
                self.check("demo-plans")

    def test_password_shaped_value_anywhere_fails(self):
        self.fixture()
        label, example = "Password", "fixture-only-value"
        for name in self.v.DOCS:
            with self.subTest(name=name):
                file = self.root / PACKAGE.parent / name
                original = file.read_text(encoding="utf-8")
                file.write_text(f"{original}\n{label}: {example}\n", encoding="utf-8")
                self.assertNotIn(example, self.check("credential"))
                file.write_text(original, encoding="utf-8")
        self.data["demo_accounts"]["accounts"]["Free"]["password"] = example
        self.write_json(PACKAGE, self.data)
        self.assertNotIn(example, self.check("credential"))

    def test_age_rating_item_without_answer_fails(self):
        self.fixture()
        del self.data["age_rating"]["User-generated content"]["answer"]
        self.sync()
        self.check("age-answer-required")

    def test_age_rating_answer_outside_allowed_set_fails(self):
        self.fixture()
        for answer in ("Frequent", "CONFIRM IN ASC (W9)"):
            self.data["age_rating"]["User-generated content"]["answer"] = answer
            self.sync()
            self.check("age-answer")

    def test_age_rating_follows_apples_question_list(self):
        self.fixture()
        self.assertEqual(len(self.v.AGE_ITEMS), 26)
        original = copy.deepcopy(self.data["age_rating"])
        for item in ("Social media", "Social media disabled for users under 13", "Shared location",
                     "Dating and relationships"):
            with self.subTest(missing=item):
                self.data["age_rating"] = {key: row for key, row in original.items() if key != item}
                self.sync()
                self.check("age-item")
        self.data["age_rating"] = {**original, "AI-generated content": {"answer": "Yes", "reason": "Ask the Book."}}
        self.sync()
        self.check("age-item")
        self.data["age_rating"] = {**original, "Social media": {"answer": "No"}}
        self.sync()
        self.check("age-evidence")

    def test_age_rating_document_states_the_resulting_rating(self):
        self.fixture()
        page = self.root / PACKAGE.parent / "age-rating.md"
        self.assertIn("gives 13+.", page.read_text(encoding="utf-8"))
        for answer, rating in (("Frequent", "18+"), ("None", "13+")):
            self.data["age_rating"]["Realistic violence"]["answer"] = answer
            self.sync()
            self.assertIn(f"gives {rating}.", page.read_text(encoding="utf-8"))
            self.check()
        for row, (allowed, _) in zip(self.data["age_rating"].values(), self.v.AGE_ITEMS.values()):
            row["answer"] = "No" if "No" in allowed else "None"
        self.assertEqual(self.v.age_result(self.data["age_rating"]), "4+")

    # The snapshot in this repository is older than the library, so the page
    # says what it covers and names the later titles that weigh most.
    def test_age_rating_states_which_titles_the_answers_cover(self):
        data = json.loads((ROOT / PACKAGE).read_text(encoding="utf-8"))
        basis = data["age_rating_basis"]
        books = json.loads((ROOT / basis["source"]).read_text(encoding="utf-8"))["books"]
        self.assertIn(f"{len(books)} titles", basis["statement"])
        reasons = " ".join(row["reason"] for row in data["age_rating"].values())
        for title in ("Dopamine Nation", "The Year of Less", "The Molecule of More", "The Willpower Instinct",
                      "Think and Grow Rich"):
            with self.subTest(title=title):
                self.assertNotIn(title, [book["title"] for book in books])
                self.assertIn(title, basis["statement"].split("are only in the second list")[0])
                self.assertIn(title, reasons)
        for item in ("Alcohol, tobacco, or drug use or references", "Sexual content or nudity"):
            self.assertIn("Dopamine Nation", data["age_rating"][item]["reason"])
        drugs = data["age_rating"]["Alcohol, tobacco, or drug use or references"]
        self.assertIn("The Year of Less", drugs["reason"])
        self.assertEqual(drugs["answer"], "Infrequent")
        self.assertIn(basis["statement"], (ROOT / PACKAGE.parent / "age-rating.md").read_text(encoding="utf-8"))

    def test_age_rating_basis_needs_a_statement_and_a_source(self):
        self.fixture()
        for field, value, rule in (("statement", " ", "age-basis"), ("source", "Sources/Missing.json", "citation")):
            with self.subTest(field=field):
                original = self.data["age_rating_basis"][field]
                self.data["age_rating_basis"][field] = value
                self.sync()
                self.check(rule)
                self.data["age_rating_basis"][field] = original

    def test_age_rating_citation_missing_fails(self):
        self.fixture()
        self.data["age_rating"]["User-generated content"]["source"] = "Sources/Missing.swift"
        self.sync()
        self.check("citation")

    def test_checklist_missing_bundle_id_fails(self):
        self.fixture()
        self.data["checklist"]["bundles"].clear()
        self.sync()
        self.check("bundle-id")

    def test_checklist_missing_capability_fails(self):
        self.fixture()
        caps = self.data["checklist"]["bundles"]["com.chapterflow.ios"]["capabilities"]
        del caps["com.apple.developer.associated-domains"]
        self.sync()
        self.check("bundle-capability")

    def test_checklist_missing_release_secret_fails(self):
        self.fixture()
        self.data["checklist"]["release_secrets"].clear()
        self.sync()
        self.check("release-secret")

    def test_checklist_unknown_product_id_fails(self):
        self.fixture()
        self.data["subscriptions"][0]["product_id"] = "com.example.unknown"
        self.sync()
        self.check("product-id")

    def test_checklist_missing_backend_env_name_fails(self):
        self.fixture()
        del self.data["checklist"]["backend_env"]["IOS_APP_TEAM_ID"]
        self.sync()
        self.check("backend-env", backend=True)

    def test_backend_source_missing_env_name_fails(self):
        self.fixture()
        self.backend_file("app/.well-known/apple-app-site-association/route.ts", "export const fixture = {};\n")
        self.check("backend-env-source", backend=True)

    def test_checklist_item_marked_done_fails(self):
        self.fixture()
        self.data["checklist"]["tasks"]["asc_api_key"]["status"] = "DONE"
        self.sync()
        self.check("owner-status")

    def test_zero_bundle_ids_found_fails(self):
        self.fixture()
        self.write(self.v.PROJECT, "buildSettings = {\n};\n")
        self.check("zero-bundle-ids")

    def test_for_upload_fails_when_backend_not_evaluated(self):
        self.fixture()
        self.check("backend-required", upload=True, finding="NOT EVALUATED: OD-04 environment names")

    def test_storekit_price_mismatch_is_a_finding_and_fails_for_upload(self):
        self.fixture()
        self.storekit["subscriptionGroups"][0]["subscriptions"][0]["displayPrice"] = "0.11"
        self.write_json(self.v.STOREKIT, self.storekit)
        self.check(backend=True, finding="FINDING: OD-36: W5-RELEASE-LANE")
        self.check("storekit-price", backend=True, upload=True, finding="FINDING: OD-36")

    def enable_hosted_ui(self):
        self.info.update(dict.fromkeys(self.v.HOSTED_KEYS, "fixture-mapping"))
        self.plist("Config/Info.plist", self.info)
        self.write(self.v.WORKFLOW, self.workflow + "".join(
            f"  {name}: fixture-mapping\n" for name in self.v.HOSTED_KEYS.values()
        ))

    def test_sign_in_case_disagrees_with_info_plist_fails(self):
        self.fixture()
        self.sign_in("federated", [self.v.FEDERATED])
        self.check("sign-in-case")
        self.enable_hosted_ui()
        self.check(backend=True, upload=True)
        self.sign_in("email-only", [self.v.EMAIL_ONLY])
        self.check("sign-in-case")
        self.write(self.v.WORKFLOW, self.workflow + f'  {HOOK_INPUT}: ""\n')
        self.check()
        self.write(self.v.WORKFLOW, self.workflow + f"  {HOOK_INPUT}: # name without a value\n")
        self.check()

    def test_google_without_apple_fails(self):
        self.fixture()
        self.enable_hosted_ui()
        self.sign_in("federated", ["Sign in with Google (Cognito hosted UI)."])
        self.check("google-without-apple")

    def test_applesignin_entitlement_fails(self):
        self.fixture()
        app = self.data["checklist"]["bundles"]["com.chapterflow.ios"]
        app["capabilities"]["com.apple.developer.applesignin"] = ["Default"]
        self.plist(app["source"], app["capabilities"])
        self.sync()
        self.check("applesignin-entitlement")

    def test_conditional_sign_in_case_fails_for_upload_until_one_sentence_remains(self):
        self.fixture()
        self.enable_hosted_ui()
        self.sign_in("federated", [
            f"{self.v.FEDERATED} {self.v.SIGN_IN_CONFIRM}",
            f"{self.v.FALLBACK} {self.v.SIGN_IN_CONFIRM}",
        ])
        self.check(backend=True)
        self.check("conditional-sign-in", backend=True, upload=True)
        self.sign_in("federated", [self.v.FEDERATED])
        self.check(backend=True, upload=True)

    def test_markdown_copy_drift_fails(self):
        self.fixture()
        file = self.root / PACKAGE.parent / "listing.md"
        contents = file.read_text(encoding="utf-8")
        file.write_text(contents.replace(self.data["listing"]["subtitle"], "Read a book"), encoding="utf-8")
        self.check("document-parity")

    def test_unknown_marketing_keyword_fails(self):
        self.fixture()
        for keyword in ("blinkist", "Fixture title", "fixture author"):
            with self.subTest(keyword=keyword):
                self.change_listing("keywords", f"{keyword},reader")
                self.check("keyword-brand")

    def test_missing_project_entitlement_mapping_fails(self):
        self.fixture()
        project = self.root / self.v.PROJECT
        self.write(self.v.PROJECT, re.sub(r"(?m)^CODE_SIGN_ENTITLEMENTS.*\n", "",
                                         project.read_text(encoding="utf-8")))
        self.check("entitlements-file")

    def test_zero_storekit_products_fails(self):
        self.fixture()
        self.storekit["subscriptionGroups"][0]["subscriptions"].clear()
        self.write_json(self.v.STOREKIT, self.storekit)
        self.check("product-id")

    # Gate round 1 (reviewer): reflections are private at HEAD, so no draft may
    # route a profile, Report or Block through a reflection or call one public.
    def test_reflection_shown_to_others_fails_while_reflections_are_private(self):
        self.fixture()
        original = copy.deepcopy(self.data)
        claims = {
            ("age_rating", "User-generated content", "reason"): "Readers can publish reflections visible to others.",
            ("review", "flows", "social", "navigation"):
                "Open a book → open a chapter → Reflections → tap an author to view their public profile.",
            ("review", "flows", "social", "instructions"): "Open the reflection or profile menu to Report or Block.",
        }
        for path, claim in claims.items():
            with self.subTest(path=path):
                self.data = copy.deepcopy(original)
                node = self.data
                for key in path[:-1]:
                    node = node[key]
                node[path[-1]] = f"{claim} {node[path[-1]]}"
                self.data["review"]["paste_block"] = self.v.review_paste(self.data["review"])
                self.sync()
                self.check("reflection-privacy")

    def test_reflection_claim_is_checked_against_the_app_source(self):
        self.fixture()
        self.data["age_rating"]["User-generated content"]["reason"] = "Readers can publish reflections visible to others."
        self.sync()
        self.check("reflection-privacy")
        self.write(REFLECTIONS, 'Text("Reflections are shared with your partner.")\n' + "\n" * 100)
        self.check()

    def test_social_path_control_not_named_cited_or_drawn_fails(self):
        self.fixture()
        original = copy.deepcopy(self.data)
        flow = original["review"]["flows"]["social"]
        for label, source in SOCIAL_LABELS.items():
            self.assertRegex(flow["navigation"] + "\n" + flow["instructions"], rf"\b{re.escape(label)}\b")
            self.assertIn(source, flow["sources"])
        for label, source in SOCIAL_LABELS.items():
            with self.subTest(label=label, broken="text"):
                self.data = copy.deepcopy(original)
                social = self.data["review"]["flows"]["social"]
                for field in ("navigation", "instructions"):
                    social[field] = re.sub(rf"\b{re.escape(label)}\b", "it", social[field])
                self.data["review"]["paste_block"] = self.v.review_paste(self.data["review"])
                self.sync()
                self.check("social-path")
            with self.subTest(label=label, broken="citation"):
                self.data = copy.deepcopy(original)
                self.data["review"]["flows"]["social"]["sources"].remove(source)
                self.sync()
                self.check("social-path")
            with self.subTest(label=label, broken="source"):
                self.data = copy.deepcopy(original)
                self.sync()
                self.write(source, "\n" * 100)
                self.check("social-path")
                self.write(source, f'Text("{label}")\n' + "\n" * 100)

    # There is no staging server, so App Store Connect takes the production
    # address for both notification URLs.
    def test_both_notification_urls_are_the_production_route(self):
        self.fixture()
        url = f"https://{HOST}/app/api/book/me/billing/apple/notifications"
        self.assertEqual(self.data["checklist"]["assn"],
                         {"status": self.v.TODO, "production": url, "sandbox": url})
        self.check()
        original = copy.deepcopy(self.data)
        path = self.v.ASSN_PATH
        for field in ("production", "sandbox"):
            for wrong in (f"https://staging.chapterflow.ca{path}", f"https://<OWNER: staging host>{path}",
                          f"http://{HOST}{path}", f"https://{HOST}{path}/", f"https://{HOST}/other", ""):
                with self.subTest(field=field, wrong=wrong):
                    self.data = copy.deepcopy(original)
                    self.data["checklist"]["assn"][field] = wrong
                    self.sync()
                    self.check("assn-url")

    # Gate round 1 (tester and reviewer): the brief's lane extracts five backend
    # files; a check whose files are absent is NOT EVALUATED, never passed.
    def test_backend_check_without_its_files_is_not_evaluated(self):
        self.fixture()
        for relative in ASSN_FILES:
            (self.backend / relative.replace("/", "--")).unlink()
        output = self.check(backend=True, finding="NOT EVALUATED: ASSN V2 route")
        self.assertIn("EVALUATED: legal URL paths, copyright entity, OD-04 environment names", output)
        for relative in ASSN_FILES:
            self.assertIn(relative, output)
        self.check("backend-required", backend=True, upload=True, finding="NOT EVALUATED: ASSN V2 route")
        self.backend_file(ASSN_FILES[0], "export async function POST(request) {}\n")
        self.check("backend-required", backend=True, upload=True, finding="next.config.ts")
        self.backend_file(ASSN_FILES[1], "no notification URLs\n")
        self.backend_file(ASSN_FILES[2], "export default {};\n")
        self.check("backend-assn", backend=True)

    def test_description_links_terms_and_privacy_and_says_the_content_is_original(self):
        self.fixture()
        original = self.data["listing"]["description"]
        for text, rule in ((f"Terms of Use: {EULA_URL}", "terms-link"),
                           (f"Privacy Policy: https://{HOST}/privacy", "terms-link"),
                           (self.v.ORIGINAL_CONTENT, "original-content")):
            with self.subTest(text=text):
                self.assertIn(text, original)
                changed = original.replace(text, "Read a chapter.")
                self.data["copy_sources"].update(dict.fromkeys(changed.split("\n\n"), self.v.PAYWALL_LINKS))
                self.data["copy_sources"] = {
                    key: value for key, value in self.data["copy_sources"].items()
                    if key in changed.split("\n\n") or key not in original.split("\n\n")
                }
                self.change_listing("description", changed)
                self.check(rule)
                self.fixture()

    def test_copyright_and_marketing_url_formats(self):
        self.fixture()
        entity = self.data["listing"]["copyright"]
        for value in (f"© {entity}", entity.split(" ", 1)[1]):
            with self.subTest(copyright=value):
                self.change_listing("copyright", value)
                self.check("copyright-format")
        self.change_listing("copyright", "2026 Another Company")
        self.check("backend-entity", backend=True)
        self.change_listing("copyright", entity)
        for value in ("", "https://chapterflow.ca", "https://www.chapterflow.ca/app"):
            with self.subTest(marketing=value):
                self.change_listing("marketing_url", value)
                self.check(backend=True, upload=True)
        for value in ("http://chapterflow.ca", "chapterflow.ca", "https://", "https://a b.ca", "TBD"):
            with self.subTest(marketing=value):
                self.change_listing("marketing_url", value)
                self.check("owner-marketing")

    def test_subscription_description_over_45_fails(self):
        self.fixture()
        row = self.data["subscriptions"][0]
        self.data["copy_sources"]["a" * 46] = self.data["copy_sources"].pop(row["description"])
        row["description"] = "a" * 46
        self.sync()
        self.check("subscription-copy")

    def test_subscription_review_note_and_image(self):
        self.fixture()
        row = self.data["subscriptions"][0]
        for field, value in (("review_note", ""), ("review_note", "Two\nlines"),
                             ("review_note", "The owner adds this at W9."), ("review_screenshot", "paywall.png")):
            with self.subTest(field=field, value=value):
                original, row[field] = row[field], value
                self.sync()
                self.check("subscription-review")
                row[field] = original
        self.sync()
        self.paywall_image(size=(100, 100))
        self.check(backend=True)
        self.check("subscription-image", backend=True, upload=True)
        self.paywall_image().unlink()
        self.check(backend=True)
        self.check("subscription-image", backend=True, upload=True)

    def test_planning_words_in_the_review_notes_fail(self):
        self.fixture()
        flow = self.data["review"]["flows"]["pairing"]
        original = flow["instructions"]
        for text in ("Confirm the response target at W9.", "Do this after the owner resets the pair.",
                     "Restore the seeded pair after testing.", "See OD-26.", "TODO: add the login."):
            with self.subTest(text=text):
                flow["instructions"] = f"{original} {text}"
                self.sync_review()
                self.check("review-internal")

    def test_review_notes_keep_the_content_sentence_and_both_login_places(self):
        self.fixture()
        original = copy.deepcopy(self.data["review"])
        for name in original["accounts"]:
            self.assertIn(f"{name}: <OWNER: ", original["paste_block"])
            self.data["review"] = copy.deepcopy(original)
            self.data["review"]["accounts"][name] = "reviewer"
            self.sync_review()
            self.check("review-accounts")
        self.data["review"] = copy.deepcopy(original)
        self.data["review"]["content"]["statement"] = "ChapterFlow has books."
        self.sync_review()
        self.check("original-content")

    def test_demo_scenario_and_sandbox_lane(self):
        self.fixture()
        original = copy.deepcopy(self.data["demo_accounts"])
        for part, key, value, rule in (
            ("scenario", "chapter", 2, "demo-scenario"), ("scenario", "state", "Pending", "demo-scenario"),
            ("sandbox_purchases", "allowlist_secret", "OTHER_NAME", "demo-sandbox"),
            ("sandbox_purchases", "switch_value", "true", "demo-sandbox"),
        ):
            with self.subTest(part=part, key=key):
                self.data["demo_accounts"] = copy.deepcopy(original)
                self.data["demo_accounts"][part][key] = value
                self.sync()
                self.check(rule)
        self.data["demo_accounts"] = copy.deepcopy(original)
        self.data["demo_accounts"]["steps"] = [step for step in original["steps"] if "deploy" not in step]
        self.sync()
        self.check("demo-sandbox")

    def test_setup_tasks_cover_agreements_group_name_and_china(self):
        self.fixture()
        original = copy.deepcopy(self.data["checklist"])
        for task in ("paid_apps_agreement", "trader_status", "digital_goods", "subscription_group"):
            with self.subTest(task=task):
                self.data["checklist"] = copy.deepcopy(original)
                del self.data["checklist"]["tasks"][task]
                self.sync()
                self.check("owner-status")
        self.data["checklist"] = copy.deepcopy(original)
        self.data["checklist"]["tasks"]["availability"]["instructions"] = "Choose all storefronts."
        self.sync()
        self.check("availability-china")
        self.data["checklist"] = copy.deepcopy(original)
        del self.data["checklist"]["app_record"]["subscription_group_display_name"]
        self.sync()
        self.check("app-record")

    # Apple's names for what the app does: a recommended reading depth, and
    # announcement pushes and emails. A manifest may leave these purposes out.
    def test_label_adds_the_personalization_and_marketing_purposes(self):
        marketing, personalization = "DeveloperAdvertising", "ProductPersonalization"
        extra = {"EmailAddress": [marketing], "DeviceID": [marketing], "PurchaseHistory": [marketing],
                 "CoarseLocation": [marketing], "ProductInteraction": [marketing, personalization]}
        self.fixture()
        self.assertEqual({name: sorted(purposes) for name, purposes in self.v.LABEL_PURPOSES.items()}, extra)
        rows = self.data["app_privacy"]["data_types"]
        page = (self.root / PACKAGE.parent / "app-privacy.md").read_text(encoding="utf-8")
        self.assertIn(
            "| Analytics, App Functionality, Developer’s Advertising or Marketing, Product Personalization |", page)
        self.assertIn("| Analytics, Developer’s Advertising or Marketing |", page)
        self.assertEqual(page.count("| App Functionality, Developer’s Advertising or Marketing |"), 3)
        declared = {row["NSPrivacyCollectedDataType"]: row for row in self.manifest["NSPrivacyCollectedDataTypes"]}
        for name, purpose in ((name, purpose) for name, purposes in extra.items() for purpose in purposes):
            with self.subTest(name=name, purpose=purpose):
                self.assertIn(purpose, rows[name]["purposes"])
                rows[name]["purposes"].remove(purpose)
                self.sync()
                self.check("privacy-manifest")
                declared[f"NSPrivacyCollectedDataType{name}"]["NSPrivacyCollectedDataTypePurposes"].remove(
                    f"NSPrivacyCollectedDataTypePurpose{purpose}")
                self.plist(self.v.APP_MANIFEST, self.manifest)
                rows[name]["purposes"] = sorted([*rows[name]["purposes"], purpose])
                self.sync()
                self.check()

    # Announcement recipients can be chosen by plan, country and activity.
    def test_marketing_types_say_how_announcements_use_them(self):
        rows = json.loads((ROOT / PACKAGE).read_text(encoding="utf-8"))["app_privacy"]["data_types"]
        marketing = {name for name, row in rows.items() if "DeveloperAdvertising" in row["purposes"]}
        self.assertEqual(marketing, {"EmailAddress", "DeviceID", "PurchaseHistory", "ProductInteraction",
                                     "CoarseLocation"})
        for name in marketing:
            self.assertIn("announcement", rows[name]["reason"], name)

    def test_manifest_purposes_must_add_up_to_the_label(self):
        self.fixture()
        original = copy.deepcopy(self.data["app_privacy"]["manifest_purposes"])
        for name, purposes in (("CoarseLocation", ["Analytics"]), ("Name", ["Analytics", "AppFunctionality"]),
                               ("DeviceID", None)):
            with self.subTest(name=name):
                changed = {**copy.deepcopy(original), name: purposes}
                self.data["app_privacy"]["manifest_purposes"] = {
                    key: value for key, value in changed.items() if value is not None}
                self.sync()
                self.check("privacy-manifest-purposes")

    # The drafts may be ahead of the app manifest; the upload may not.
    def test_manifest_purpose_difference_is_a_note_and_fails_for_upload(self):
        self.fixture()
        self.assertNotIn("privacy-manifest-differs", self.check(backend=True, upload=True))
        rows = self.manifest["NSPrivacyCollectedDataTypes"]
        prefix = "NSPrivacyCollectedDataType"
        row = next(row for row in rows if row[prefix] == prefix + "PurchaseHistory")
        row[prefix + "Purposes"].remove(prefix + "PurposeDeveloperAdvertising")
        self.plist(self.v.APP_MANIFEST, self.manifest)
        detail = "privacy-manifest-differs: Purchase History lacks Developer’s Advertising or Marketing"
        self.check(finding="NOTE: ChapterFlow/PrivacyInfo.xcprivacy: " + detail)
        self.check("privacy-manifest-differs", backend=True, upload=True,
                   finding="ERROR: ChapterFlow/PrivacyInfo.xcprivacy: " + detail)
        row[prefix + "Purposes"].append(prefix + "PurposeDeveloperAdvertising")
        self.plist(self.v.APP_MANIFEST, self.manifest)
        self.assertNotIn("NOTE: ", self.check())

    # The other direction: the manifest claims a use the package does not ask
    # for. A library declares it as well here, so that the label is still right.
    def test_purpose_only_the_manifest_lists_is_a_note_and_fails_for_upload(self):
        self.fixture()
        prefix = "NSPrivacyCollectedDataType"
        name = next(row for row in self.manifest["NSPrivacyCollectedDataTypes"] if row[prefix] == prefix + "Name")
        record = json.loads((self.root / self.v.SDK_MANIFESTS).read_text(encoding="utf-8"))
        record["manifests"][0]["collected"].append({
            "type": prefix + "Name", "linked": False, "tracking": False, "purposes": [prefix + "PurposeAnalytics"]})
        self.write_json(self.v.SDK_MANIFESTS, record)
        self.data["app_privacy"]["data_types"]["Name"]["purposes"] = ["Analytics", "AppFunctionality"]
        self.sync()
        self.assertNotIn("NOTE: ", self.check())
        name[prefix + "Purposes"].append(prefix + "PurposeAnalytics")
        self.plist(self.v.APP_MANIFEST, self.manifest)
        detail = "privacy-manifest-differs: Name also lists Analytics"
        self.check(finding="NOTE: ChapterFlow/PrivacyInfo.xcprivacy: " + detail)
        self.check("privacy-manifest-differs", backend=True, upload=True,
                   finding="ERROR: ChapterFlow/PrivacyInfo.xcprivacy: " + detail)

    def test_repository_manifest_lists_exactly_the_purposes_of_the_package(self):
        result = self.run_verifier(ROOT)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("privacy-manifest-differs", result.stdout)

    def test_readme_says_how_a_manifest_difference_is_reported(self):
        readme = (ROOT / PACKAGE.parent / "README.md").read_text(encoding="utf-8")
        self.assertNotIn("the app manifest may leave it out", readme)
        self.assertIn("prints a `NOTE` in draft mode and fails with `--for-upload`", readme)
        self.assertIn("If they no longer match the table, that is an error in both modes.", readme)
        self.assertIn("The table is compared with the app and library manifests taken together", readme)
        self.assertIn("A data type that a library manifest declares and only the app manifest leaves out "
                      "is reported in the same way as a missing purpose", readme)

    def test_type_only_the_app_manifest_lacks_is_a_note_and_fails_for_upload(self):
        self.fixture()
        prefix = "NSPrivacyCollectedDataType"
        record = json.loads((self.root / self.v.SDK_MANIFESTS).read_text(encoding="utf-8"))
        record["manifests"][0]["collected"].append({
            "type": prefix + "CrashData", "linked": False, "tracking": False,
            "purposes": [prefix + "PurposeAppFunctionality"]})
        self.write_json(self.v.SDK_MANIFESTS, record)
        self.assertNotIn("NOTE: ", self.check())
        types = self.manifest["NSPrivacyCollectedDataTypes"]
        types[:] = [row for row in types if row[prefix] != prefix + "CrashData"]
        self.plist(self.v.APP_MANIFEST, self.manifest)
        detail = "privacy-manifest-differs: Crash Data lacks App Functionality"
        self.check(finding="NOTE: ChapterFlow/PrivacyInfo.xcprivacy: " + detail)
        self.check("privacy-manifest-differs", backend=True, upload=True,
                   finding="ERROR: ChapterFlow/PrivacyInfo.xcprivacy: " + detail)

    def test_upload_reports_the_manifest_and_the_paywall_image_together(self):
        self.fixture()
        self.manifest["NSPrivacyCollectedDataTypes"].pop(0)
        self.manifest["NSPrivacyCollectedDataTypes"].insert(0, {
            **self.collected("EmailAddress"),
            "NSPrivacyCollectedDataTypePurposes": ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]})
        self.plist(self.v.APP_MANIFEST, self.manifest)
        (self.root / self.v.PAYWALL_IMAGE).unlink()
        output = self.check("privacy-manifest-differs", backend=True, upload=True, finding="paywall.png")
        self.assertEqual(output.count("ERROR: "), 2)

    def test_product_interaction_names_the_events_recorded_without_the_analytics_setting(self):
        label = json.loads((ROOT / PACKAGE).read_text(encoding="utf-8"))["app_privacy"]
        self.assertIn("The server also records events such as quiz attempts",
                      label["data_types"]["ProductInteraction"]["reason"])

    # The steps name what the reviewer sees and hears: the book page's Ask button
    # is a sparkle, and not every chapter has narration.
    def test_review_steps_name_the_ask_button_and_a_chapter_with_narration(self):
        data = json.loads((ROOT / PACKAGE).read_text(encoding="utf-8"))
        flows = data["review"]["flows"]
        self.assertIn("the sparkle button at the top of the book page", flows["ask"]["navigation"])
        page = (ROOT / "Packages/LibraryFeature/Sources/LibraryFeature/Views/BookDetailView.swift").read_text()
        self.assertIn('Label("Ask", systemImage: "sparkles")', page)
        self.assertIn("open <OWNER: book and chapter with narration> → Listen", flows["audio"]["navigation"])
        self.assertIn("confirm the narration plays", data["demo_accounts"]["verification"])

    # The purchase screen shows the names the store has, so they come first.
    def test_paywall_image_is_taken_after_the_display_names_are_entered(self):
        task = json.loads((ROOT / PACKAGE).read_text(encoding="utf-8"))["checklist"]["tasks"]["review_screenshots"]
        readme = (ROOT / PACKAGE.parent / "README.md").read_text(encoding="utf-8")
        for text, steps in ((task["instructions"], ("enter the display names", "take the picture", "upload")),
                            (readme, ("enter each display name", "take the paywall image", "upload it"))):
            places = [text.index(step) for step in steps]
            self.assertEqual(places, sorted(places))

    # App Store Connect takes the copyright on the version page.
    def test_readme_places_the_copyright_on_the_version_page(self):
        readme = (ROOT / PACKAGE.parent / "README.md").read_text(encoding="utf-8")
        for page, present in (("in App Information", False), ("on the iOS version page", True)):
            fields = re.search(rf"Enter the ([^.;|]*) {page}", readme)
            self.assertIsNotNone(fields)
            self.assertEqual("copyright" in fields[1], present, page)

    # A data type that neither the app manifest nor a library manifest declares
    # is an error in the draft mode too; Device ID is one, because no library
    # declares it.
    def test_app_manifest_must_declare_device_id_as_the_label_answers_it(self):
        self.fixture()
        self.check()
        types = self.manifest["NSPrivacyCollectedDataTypes"]
        types[:] = [row for row in types if row["NSPrivacyCollectedDataType"] != "NSPrivacyCollectedDataTypeDeviceID"]
        self.plist(self.v.APP_MANIFEST, self.manifest)
        self.check("privacy-device-id")
        self.check("privacy-device-id", backend=True, upload=True)
        types.append(self.collected("DeviceID"))
        types[-1]["NSPrivacyCollectedDataTypeLinked"] = False
        self.plist(self.v.APP_MANIFEST, self.manifest)
        self.check("privacy-device-id")

    def test_privacy_label_differs_from_the_manifest_fails(self):
        self.fixture()
        original = copy.deepcopy(self.data["app_privacy"])
        for name in original["data_types"]:
            with self.subTest(missing=name):
                self.data["app_privacy"] = copy.deepcopy(original)
                del self.data["app_privacy"]["data_types"][name]
                self.sync()
                self.check("privacy-types")
            for field, value in (("linked", not original["data_types"][name]["linked"]), ("tracking", True),
                                 ("purposes", [])):
                with self.subTest(name=name, field=field):
                    self.data["app_privacy"] = copy.deepcopy(original)
                    self.data["app_privacy"]["data_types"][name][field] = value
                    self.sync()
                    self.check("privacy-manifest")
        self.data["app_privacy"] = {**copy.deepcopy(original), "tracking": "Yes"}
        self.sync()
        self.check("privacy-answers")
        self.data["app_privacy"] = original
        self.sync()
        self.plist(self.v.APP_MANIFEST, {**self.manifest, "NSPrivacyTracking": True})
        self.check("privacy-tracking")
        extra = {**self.collected("Name"), "NSPrivacyCollectedDataType": "NSPrivacyCollectedDataTypePhoneNumber"}
        self.manifest["NSPrivacyCollectedDataTypes"].append(extra)
        self.plist(self.v.APP_MANIFEST, self.manifest)
        self.check("privacy-types")

    def test_backend_dir_without_any_backend_source_fails(self):
        self.fixture()
        shutil.rmtree(self.backend)
        self.backend.mkdir()
        self.check("backend-empty", backend=True)
        self.backend.rmdir()
        self.check("backend-dir", backend=True)


if __name__ == "__main__":
    unittest.main()
