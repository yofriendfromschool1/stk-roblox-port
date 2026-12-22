# SPDX-License-Identifier: GPL-3.0-or-later
"""Wave 14 (15 add-ons, 186 -> 201): the CC0 water stand-in, the policy files and the picks' conversions.

The synthetic tests run anywhere. The `*Archive*` ones convert the real upstream zips when they are cached under
build/wave14_preview/_zips (the prep cache) and skip otherwise.
"""

from __future__ import annotations

import hashlib
import json
import re
import tempfile
import unittest
import zipfile
from pathlib import Path
from typing import Any

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx import substitute_textures as sub
from tools.stk2rbx.test_valley_zipper_cave import pad_exposure, stk_triangles

REPO = Path(__file__).resolve().parents[2]
ZIPS = REPO / "build" / "wave14_preview" / "_zips"

WAVE14 = {
    "the-island": "track",
    "old-xr591": "track",
    "litspore-moor": "track",
    "classic-volcano": "track",
    "old-fort-magma_1": "track",
    "champs-castle": "arena",
    "the-plains": "arena",
    "mall": "arena",
    "another-soccer-field": "soccer",
    "bizarre-darkness": "soccer",
    "blue-fire": "kart",
    "amazing-panda": "kart",
    "race-monster": "kart",
    "gooey": "kart",
    "argo2": "kart",
}
BLOCKED = ("golfgti", "old-mozilla", "transmission", "elephpant", "minix", "penny_1", "penya")
# Open-source, Blender and STK mascots stay unlisted (the same rule as Waves 9 to 13).
NOT_BLOCKED = (
    "ancestral-konqi", "ancestral-konqi_1", "green-konqi-the-first-", "old-konqi--0-8-1-", "konqo", "wilber_1", "choqok",
    "old-suzanne", "bigbuckbunny", "big-buck-bunny--bug-rider_1", "rinky", "pidgineggkart", "ancestral-pidgin", "astroplane",
)
NAMES = (
    "The Island", "Old XR591", "Litspore Moor", "Classic Volcano", "Old Fort Magma", "Champs Castle", "The Plains", "Mall",
    "Another Soccer Field", "Bizarre Darkness", "Blue Fire", "Amazing Panda", "Race Monster", "Gooey", "Argo2",
)


def load_json(rel: str) -> Any:
    return json.loads((REPO / rel).read_text(encoding="utf-8"))


class WaterGlossTests(unittest.TestCase):
    W, H = 128, 96

    def pixels(self) -> list[sub.Pixel]:
        return sub.water_gloss(self.W, self.H, 17, (1, 82, 104), 54)

    def test_it_is_deterministic_translucent_and_near_the_requested_opacity(self) -> None:
        px = self.pixels()
        self.assertEqual(px, self.pixels())
        self.assertEqual(len(px), self.W * self.H)
        alphas = [p[3] for p in px]
        self.assertAlmostEqual(sum(alphas) / len(alphas), 54, delta=8)
        self.assertGreater(min(alphas), 20, "no holes: it is a sheet of water")
        self.assertLess(max(alphas), 130, "the seabed stays visible everywhere")
        mean = [sum(p[i] for p in px) / len(px) for i in range(3)]
        self.assertLess(mean[0], mean[1])
        self.assertLess(mean[1], mean[2])

    def test_it_tiles_without_a_seam(self) -> None:
        px = self.pixels()

        def step(pairs: list[tuple[int, int]]) -> float:
            return sum(abs(px[i][k] - px[j][k]) for i, j in pairs for k in range(4)) / len(pairs)

        w, h = self.W, self.H
        inner_x = step([(y * w + x, y * w + x + 1) for y in range(h) for x in range(w - 1)])
        seam_x = step([(y * w + w - 1, y * w) for y in range(h)])
        inner_y = step([(y * w + x, (y + 1) * w + x) for y in range(h - 1) for x in range(w)])
        seam_y = step([((h - 1) * w + x, x) for x in range(w)])
        self.assertLess(seam_x, inner_x * 1.6 + 1)
        self.assertLess(seam_y, inner_y * 1.6 + 1)


class SeaglossReplacementTests(unittest.TestCase):
    def test_the_table_names_it_as_a_license_gap(self) -> None:
        self.assertEqual(a.ADDON_TEXTURE_REPLACEMENTS["the-island"], {"seagloss.png": "water_gloss:015268,54,17"})
        self.assertIn("water_gloss", a.LICENSE_GAP_KINDS)

    def test_it_overwrites_the_extracted_copy_at_the_same_size(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "seagloss.png"
            sub.write_png(path, 16, 8, [(255, 0, 0, 255)] * 128)
            warnings = a.apply_texture_replacements("the-island", Path(tmp))
            w, h, px = sub.read_png(path)
        self.assertEqual((w, h), (16, 8))
        self.assertTrue(all(p[3] < 255 and p[0] < p[2] for p in px))
        self.assertEqual(len(warnings), 1)
        self.assertTrue(warnings[0].startswith("License replacement: seagloss.png"), warnings)

    def test_a_renamed_upstream_file_fails_the_conversion(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, self.assertRaisesRegex(ValueError, "seagloss.png"):
            a.apply_texture_replacements("the-island", Path(tmp))


class PolicyTests(unittest.TestCase):
    def test_every_pick_is_allowlisted(self) -> None:
        allow = load_json("assets/addons_allowlist.json")["addons"]
        self.assertGreaterEqual(len(allow), 201)
        for aid in WAVE14:
            self.assertIn(aid, allow)

    def test_wave14_entries_follow_the_policy(self) -> None:
        allow = load_json("assets/addons_allowlist.json")["addons"]
        for aid in WAVE14:
            rule = allow[aid]
            self.assertIs(rule["tos_verified"], True, aid)
            self.assertIs(rule["auto_update"], True, aid)
            self.assertNotIn("skip_icon", rule, aid)
            self.assertRegex(rule["license"], r"^(GPL|CC0|CC-BY-)", aid)
            self.assertNotRegex(rule["license"], r"(/addons/|://|\.com|\.org|\.net|\?)", aid)
            self.assertLessEqual(len(rule.get("designer", "").encode("utf-8")), 48, aid)
        self.assertEqual(allow["argo2"]["icon_file"], "assets/addon_icons/argo2.png")
        self.assertEqual(allow["old-fort-magma_1"]["designer"], "Jean-Manuel Clémençon")
        self.assertEqual(allow["gooey"]["designer"], "Marianne Gagnon & Constantin Pelikan")

    def test_blocklist_additions_and_the_mascots_left_unlisted(self) -> None:
        block = load_json("assets/addons_blocklist.json")
        ids = block["blocked_ids"]
        self.assertEqual(len(ids), len(set(ids)))
        self.assertGreaterEqual(len(ids), 120)
        self.assertEqual(len(block["keywords"]), 45)
        for bid in BLOCKED:
            self.assertIn(bid, ids)
        for kept in NOT_BLOCKED:
            self.assertNotIn(kept, ids, f"{kept} stays unlisted")
        self.assertEqual(set(load_json("assets/addons_allowlist.json")["addons"]) & set(ids), set())

    def test_credit_rows_have_no_urls_addresses_or_garbled_names(self) -> None:
        text = (REPO / "assets" / "CREDITS.md").read_text(encoding="utf-8")
        head, section = text.split(a.ADDON_CREDITS_MARK)
        for name in NAMES:
            self.assertIn(f"| {name} | ", section, name)
        rows = [line for line in head.split("\n") if any(f"(`{aid}`)" in line for aid in WAVE14)]
        self.assertEqual(len(rows), 15)
        for line in rows + [section]:
            self.assertNotRegex(line, r"(://|www\.|\.com\b|\.net\b|\.org\b|@|[Dd]iscord)")
        for rel in ("assets/CREDITS.md", "src/shared/about/CreditsData.lua", "assets/addons_allowlist.json", "assets/addons_catalog.json"):
            self.assertNotIn("????", (REPO / rel).read_text(encoding="utf-8"), rel)

    def test_the_xr591_arc_photographs_are_credited(self) -> None:
        for rel in ("assets/CREDITS.md", "src/shared/about/CreditsData.lua"):
            text = (REPO / rel).read_text(encoding="utf-8")
            for who in ("Axel Rouvin", "Mike Switzerland"):
                self.assertIn(who, text, rel)
        self.assertNotIn("old-xr591", a.ADDON_TEXTURE_REPLACEMENTS, "the author is named, so the textures stay")


class ArchiveConversionTests(unittest.TestCase):
    _cache: dict[str, a.ConversionResult] = {}

    def convert(self, aid: str) -> a.ConversionResult:
        if aid not in self._cache:
            zpath = ZIPS / f"{aid}.zip"
            if not zpath.is_file():
                raise unittest.SkipTest(f"{aid}.zip is not in the wave 14 prep cache")
            feed = {e.id: e for e in a.parse_online_assets_xml((REPO / "assets" / "online_assets_snapshot.xml").read_text(encoding="utf-8", errors="replace"))}
            self._cache[aid] = a.convert_addon_zip(zpath, feed[aid], Path(tempfile.mkdtemp(prefix=f"wave14_{aid}_")), REPO)
        return self._cache[aid]

    def test_all_fifteen_convert_without_errors_within_the_size_limits(self) -> None:
        for aid, kind in WAVE14.items():
            res = self.convert(aid)
            self.assertTrue(res.ok, f"{aid}: {res.error}")
            self.assertEqual(res.error, "", aid)
            self.assertEqual(res.kind, kind, aid)
            self.assertLessEqual(len(res.visuals), 1500, aid)
            self.assertLessEqual(sum(int(v.get("triangles") or 0) for v in res.visuals), 400000, aid)

    def test_the_island_sea_is_the_cc0_water_and_stays_translucent(self) -> None:
        res = self.convert("the-island")
        with zipfile.ZipFile(ZIPS / "the-island.zip") as zf:
            raw = next(zf.read(n) for n in zf.namelist() if n.split("/")[-1] == "seagloss.png" and "__MACOSX" not in n)
        shipped = next(Path(t) for t in res.textures if Path(t).name == "seagloss.png")
        self.assertNotEqual(hashlib.sha256(shipped.read_bytes()).digest(), hashlib.sha256(raw).digest())
        sea = [v for v in res.visuals if v.get("texture") == "seagloss.png"]
        self.assertTrue(sea)
        self.assertTrue(all(v["attrs"]["AlphaMode"] == 1 for v in sea))

    def test_litspore_zipper_pads_are_all_fully_exposed(self) -> None:
        self.assertNotIn("litspore-moor", a.ADDON_PRISM_COLLISION, "no prisms, so no face-down extrusion over a pad")
        res = self.convert("litspore-moor")
        pads = [c for c in res.collision_chunks if c["material"].lower() == "moorzipper.png"]
        self.assertEqual(len(pads), 9)
        all_tris = stk_triangles(res.collision_chunks)
        self.assertGreaterEqual(min(pad_exposure(all_tris, c) for c in pads), 0.99)


if __name__ == "__main__":
    unittest.main()
