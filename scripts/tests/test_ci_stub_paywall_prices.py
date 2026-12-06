"""Keep the hermetic server paywall aligned with the StoreKit display prices."""

import json
from pathlib import Path
import re
import unittest


class StubPaywallPricesTests(unittest.TestCase):
    def test_stub_paywall_prices_equal_the_storekit_display_prices(self):
        repo = Path(__file__).resolve().parents[2]
        source = (repo / "ChapterFlow/TestSupport/CFStubRoutes.swift").read_text()
        entitlement = re.search(r'\bstatic let entitlementFree = """\s*(.+?)\s*"""', source, re.S)
        self.assertIsNotNone(entitlement)
        paywall = json.loads(entitlement.group(1))["paywall"]
        config = json.loads((repo / "Config/StoreKit/ChapterFlow.storekit").read_text())
        prices = {
            row["productID"]: row["displayPrice"]
            for group in config["subscriptionGroups"]
            for row in group["subscriptions"]
        }
        monthly = "$" + prices["com.chapterflow.pro.monthly"]
        annual = "$" + prices["com.chapterflow.pro.annual"]
        self.assertEqual(paywall["price"], monthly + "/month")
        self.assertCountEqual(
            [(row["id"], row["price"]) for row in paywall["pricingTiers"]],
            [("pro_monthly", monthly), ("pro_annual", annual)],
        )
