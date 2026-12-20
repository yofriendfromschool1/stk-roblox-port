# SPDX-License-Identifier: GPL-3.0-or-later
"""License-label resolution (no raw feed paths) and per-kart engine/skid sound export."""

from __future__ import annotations

import hashlib
import json
import re
import tempfile
import unittest
from pathlib import Path

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx import catalog_emit
from tools.stk2rbx import open_cloud_upload as upload
from tools.stk2rbx.kart_emit import parse_kart_xml

REPO = Path(__file__).resolve().parents[2]
RAW = "/addons/2/valley/license.json"


def _addon(addon_id: str, license_: str) -> a.OnlineAddon:
    return a.OnlineAddon(
        id=addon_id, type="track", name=addon_id, designer="d", revision=1, format=1, file="x.zip", icon="",
        status=a.AS_APPROVED | a.AS_LATEST | a.AS_DFSG, license=license_, description="", size=1,
    )


class RawLicensePathTests(unittest.TestCase):
    def test_paths_are_detected_and_labels_are_not(self) -> None:
        for raw in (RAW, "/addons/1/earthglider/license.json", "license.json", "C:\\x\\License.txt", "http://x/y", "  /a/b"):
            self.assertTrue(a.is_raw_license_path(raw), raw)
            self.assertEqual(a.clean_feed_license(raw), "", raw)
        for label in ("CC0", "GPL-3.0", "CC-BY-4.0", "CC0 + CC-BY-SA-3.0 + CC-BY-4.0", " GPL ", ""):
            self.assertFalse(a.is_raw_license_path(label), label)
        self.assertEqual(a.clean_feed_license(" GPL "), "GPL")
        self.assertEqual(a.clean_feed_license(None), "")

    def test_resolution_order_is_allowlist_then_archive_then_feed(self) -> None:
        self.assertEqual(a.resolve_license("CC0", "GPL-3.0", "CC-BY-4.0"), "CC0")
        self.assertEqual(a.resolve_license("", "GPL-3.0", "CC-BY-4.0"), "GPL-3.0")
        self.assertEqual(a.resolve_license("", "", "CC-BY-4.0"), "CC-BY-4.0")
        self.assertEqual(a.resolve_license(RAW, "", RAW), "")
        self.assertEqual(a.resolve_license(RAW, "", "GPL"), "GPL")

    def test_license_text_is_parsed_to_labels(self) -> None:
        self.assertEqual(a.license_label_from_text("Released under CC-BY 4.0 by someone"), "CC-BY-4.0")
        self.assertEqual(a.license_label_from_text("Track is CC0. Music CC-BY-SA 3.0."), "CC0 + CC-BY-SA-3.0")
        self.assertEqual(a.license_label_from_text("Released under GNU GPL version 3"), "GPL")
        self.assertEqual(a.license_label_from_text("License: GPL 3.0 and LGPL 2.1"), "GPL-3.0 + LGPL-2.1")
        self.assertEqual(a.license_label_from_text("no license named here"), "")
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "License.txt").write_text("Released under CC-BY 4.0", encoding="utf-8")
            self.assertEqual(a.read_archive_license_label(Path(tmp)), "CC-BY-4.0")
            self.assertEqual(a.read_archive_license_label(Path(tmp) / "missing"), "")

    def test_classify_never_keeps_a_feed_path(self) -> None:
        allow = {"addons": {"valley": {"tos_verified": True, "license": "CC0 + CC-BY-SA-3.0"}}}
        out = a.classify([_addon("valley", RAW)], {"addons": []}, allow, {"keywords": [], "blocked_ids": []})[0]
        self.assertEqual(out.addon.license, "CC0 + CC-BY-SA-3.0")
        self.assertTrue(out.publishable)
        self.assertEqual(out.rule_license, "CC0 + CC-BY-SA-3.0")
        # the reviewed allowlist label wins over a clean feed label too
        out = a.classify([_addon("valley", "GPL")], {"addons": []}, allow, {"keywords": [], "blocked_ids": []})[0]
        self.assertEqual(out.addon.license, "CC0 + CC-BY-SA-3.0")
        # no allowlist license and only a feed path: not publishable (an unverified license is skipped)
        bare = {"addons": {"valley": {"tos_verified": True}}}
        out = a.classify([_addon("valley", RAW)], {"addons": []}, bare, {"keywords": [], "blocked_ids": []})[0]
        self.assertFalse(out.publishable)
        self.assertEqual(out.addon.license, "")
        # a clean feed label is accepted when the allowlist has none
        out = a.classify([_addon("valley", "GPL-3.0")], {"addons": []}, bare, {"keywords": [], "blocked_ids": []})[0]
        self.assertTrue(out.publishable)
        self.assertEqual(out.addon.license, "GPL-3.0")

    def test_build_catalog_drops_a_raw_path(self) -> None:
        ledger = {
            "addons": [
                {
                    "addonId": "addon_v", "upstreamId": "v", "type": "track", "revision": 1, "modelAssetId": "1",
                    "iconAssetId": "2", "status": "published",
                    "meta": {"name": "V", "designer": "d", "license": RAW, "description": ""},
                }
            ]
        }
        self.assertEqual(a.build_catalog(ledger)["addons"][0]["license"], "")


class CheckedInCatalogTests(unittest.TestCase):
    def test_every_catalog_ledger_and_fallback_row_has_a_readable_license(self) -> None:
        allow = json.loads((REPO / "assets" / "addons_allowlist.json").read_text(encoding="utf-8"))["addons"]
        ledger = json.loads((REPO / "assets" / "addons_ledger.json").read_text(encoding="utf-8"))["addons"]
        catalog = json.loads((REPO / "assets" / "addons_catalog.json").read_text(encoding="utf-8"))["addons"]
        self.assertGreaterEqual(len(allow), 143)
        # A freshly allowlisted wave is queued until the next Add-on publish run, so the ledger may trail the allowlist.
        self.assertLessEqual(len(ledger), len(allow))
        self.assertTrue({e["upstreamId"] for e in ledger} <= set(allow))
        self.assertEqual(len(catalog), len(ledger))
        for e in ledger:
            lic = e["meta"]["license"]
            self.assertTrue(lic, e["upstreamId"])
            self.assertFalse(a.is_raw_license_path(lic), f"{e['upstreamId']}: {lic}")
            self.assertEqual(lic, allow[e["upstreamId"]]["license"], e["upstreamId"])
        for e in catalog:
            self.assertTrue(e["license"], e["id"])
            self.assertNotIn("/addons/", e["license"], e["id"])
        fallback = (REPO / "src" / "shared" / "addons" / "AddonCatalogFallback.lua").read_text(encoding="utf-8")
        self.assertIsNone(re.search(r'license = "[^"]*/addons/', fallback))
        self.assertEqual(len(re.findall(r"\n\t\t\tlicense = \"", fallback)), len(catalog))
        credits = (REPO / "assets" / "CREDITS.md").read_text(encoding="utf-8")
        self.assertNotIn("/license.json", credits)

    def test_golem_bight_is_blocklisted(self) -> None:
        block = json.loads((REPO / "assets" / "addons_blocklist.json").read_text(encoding="utf-8"))
        self.assertIn("golem-bight", block["blocked_ids"])
        allow = json.loads((REPO / "assets" / "addons_allowlist.json").read_text(encoding="utf-8"))["addons"]
        self.assertNotIn("golem-bight", allow)


KART_XML = """<kart name="T" version="3" model-file="t.spm" icon-file="i.png" minimap-icon-file="i.png"
  shadow-file="s.png" type="light" groups="standard" rgb="1 1 1">
  {sounds}
  <animations/>
</kart>"""


class KartAudioExportTests(unittest.TestCase):
    def _parse(self, sounds: str):
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "kart.xml"
            p.write_text(KART_XML.format(sounds=sounds), encoding="utf-8")
            return parse_kart_xml(p)

    def test_engine_and_skid_are_parsed_from_kart_xml(self) -> None:
        pepper = self._parse('<sounds engine="small"><skid name="skid.ogg"/></sounds>')
        self.assertEqual((pepper.engine_sound, pepper.skid_sound), ("small", "skid.ogg"))
        tux = self._parse('<sounds engine="large"><skid name="default"/></sounds>')
        self.assertEqual((tux.engine_sound, tux.skid_sound), ("large", "default"))
        none = self._parse('<sounds engine="none"/>')
        self.assertEqual((none.engine_sound, none.skid_sound), ("none", ""))
        missing = self._parse("")
        self.assertEqual((missing.engine_sound, missing.skid_sound), ("small", ""))  # kart_properties.cpp:L101

    def test_catalog_audio_values(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "openkart"
            kart = Path(tmp) / "stk-assets" / "karts"
            root.mkdir()
            for kid, sounds in (
                ("pepper", '<sounds engine="small"><skid name="skid.ogg"/></sounds>'),
                ("tux", '<sounds engine="large"/>'),
                ("glider", '<sounds engine="none"/>'),
                ("odd", '<sounds engine="warp"/>'),
            ):
                (kart / kid).mkdir(parents=True)
                (kart / kid / "kart.xml").write_text(KART_XML.format(sounds=sounds), encoding="utf-8")
            self.assertEqual(catalog_emit.kart_audio(root, "pepper"), {"engineSound": "small", "skidSound": "skid.ogg"})
            self.assertEqual(catalog_emit.kart_audio(root, "tux"), {"engineSound": "large", "skidSound": ""})
            self.assertEqual(catalog_emit.kart_audio(root, "glider")["engineSound"], "none")
            self.assertEqual(catalog_emit.kart_audio(root, "odd")["engineSound"], "small")  # upstream falls back to small
            self.assertEqual(catalog_emit.kart_audio(root, "absent"), {"engineSound": "large", "skidSound": ""})

    def test_checked_in_catalog_matches_the_official_kart_xml(self) -> None:
        text = (REPO / "src" / "shared" / "menu" / "CatalogData.lua").read_text(encoding="utf-8")
        self.assertEqual(text.count("engineSound = "), 18)
        pepper = re.search(r'id = "sara_the_racer",.*?\n\t\t\},', text, re.S)
        assert pepper is not None
        self.assertIn('engineSound = "small"', pepper.group(0))
        self.assertIn('skidSound = "skid.ogg"', pepper.group(0))
        assets = REPO.parent / "stk-assets" / "karts"
        if assets.is_dir():
            self.assertEqual(
                catalog_emit.format_luau(catalog_emit.build_catalog(REPO)), text, "re-run tools/stk2rbx/catalog_emit.py"
            )


class KartSkidAssetTests(unittest.TestCase):
    """A kart's own <skid name="x.ogg"/> must resolve to its own uploaded asset, never the shared tire-screech."""

    def _manifest(self) -> dict:
        return json.loads((REPO / "assets" / "audio" / "roblox_assets.json").read_text(encoding="utf-8"))

    def _catalog_asset(self, sfx_id: str) -> str:
        text = (REPO / "src" / "shared" / "audio" / "SfxCatalog.lua").read_text(encoding="utf-8")
        match = re.search(rf'\t{sfx_id} = table\.freeze\(\{{\s*id = "{sfx_id}",\s*assetId = "rbxassetid://(\d*)"', text)
        self.assertIsNotNone(match, f"SfxCatalog has no {sfx_id} entry")
        assert match is not None
        return match.group(1)

    def test_custom_skid_discovery_ignores_default_missing_and_absent_nodes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            karts = Path(tmp)
            for kart_id, node, has_file in (
                ("pepper", '<skid name="skid.ogg"/>', True),
                ("tux", '<skid name="default"/>', False),
                ("ghost", '<skid name="gone.ogg"/>', False),
                ("plain", "", False),
            ):
                (karts / kart_id).mkdir()
                (karts / kart_id / "kart.xml").write_text(f"<kart><sounds engine=\"small\">{node}</sounds></kart>", encoding="utf-8")
                if has_file:
                    (karts / kart_id / "skid.ogg").write_bytes(b"OggS")
            self.assertEqual(sorted(upload.custom_kart_skids(karts)), ["pepper"])

    def test_pepper_skid_is_her_own_asset_not_the_shared_one(self) -> None:
        manifest = self._manifest()
        own = manifest["kart_skids"]["sara_the_racer"]
        shared = manifest["sounds"]["skid"]["assetId"]
        self.assertTrue(own["assetId"].isdigit())
        self.assertNotEqual(own["assetId"], shared, "Pepper must not reuse the shared tire-screech asset")
        self.assertEqual(own["moderationState"], "Approved")
        self.assertEqual(own["license"], "CC0")
        self.assertEqual(self._catalog_asset("skid_sara_the_racer"), own["assetId"])
        self.assertEqual(self._catalog_asset("skid"), shared)

    def test_every_official_kart_with_a_custom_skid_is_uploaded_and_registered(self) -> None:
        karts = REPO.parent / "stk-assets" / "karts"
        if not karts.is_dir():
            self.skipTest("stk-assets checkout not present")
        manifest = self._manifest()
        shared = manifest["sounds"]["skid"]["assetId"]
        custom = upload.custom_kart_skids(karts)
        self.assertIn("sara_the_racer", custom)
        for kart_id, path in custom.items():
            meta = manifest.get("kart_skids", {}).get(kart_id)
            self.assertIsNotNone(meta, f"{kart_id} has a custom skid but no kart_skids upload")
            assert meta is not None
            self.assertEqual(meta["sha256"], hashlib.sha256(path.read_bytes()).hexdigest(), f"{kart_id} file changed")
            self.assertNotEqual(meta["assetId"], shared)
            self.assertEqual(self._catalog_asset(f"skid_{kart_id}"), meta["assetId"], f"{kart_id} catalog id")
            self.assertNotEqual(
                hashlib.sha256(path.read_bytes()).hexdigest(),
                hashlib.sha256((REPO.parent / "stk-vrport" / "stk-vr-1.5" / "data" / "sfx" / "skid.ogg").read_bytes()).hexdigest()
                if (REPO.parent / "stk-vrport" / "stk-vr-1.5" / "data" / "sfx" / "skid.ogg").is_file()
                else "",
                f"{kart_id} skid.ogg is identical to the shared sound",
            )


if __name__ == "__main__":
    unittest.main()
