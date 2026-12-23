# SPDX-License-Identifier: GPL-3.0-or-later
"""Easter Egg Hunt on add-on tracks: who qualifies (track.cpp:L634-L650, easter_egg_screen.cpp:L232-L236), and where the
author's eggs land (Track::itemCommand, track.cpp:L2768-L2838).

`ArchiveTests` reads the real upstream zips when a prep cache under build/ has them and skips otherwise.
"""

from __future__ import annotations

import json
import math
import tempfile
import unittest
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx import easter_egg_emit as e

REPO = Path(__file__).resolve().parents[2]
ZIP_CACHES = [REPO / "build" / "conv_salvage" / "_zips", *sorted((REPO / "build").glob("wave*_preview/_zips"))]
QUALIFIED = {
    "calm-luminous-lagoon", "four-paths", "hawkgale-motorway", "icy-downhill", "litspore-moor", "marine-remains",
    "mesa-canyon", "on-the-beach-x", "spell-lab", "stormy-pier", "supertux-raceway", "tall-8", "velstoo",
}


def plane(slope: float, size: float = 40.0) -> list[e.Tri]:
    """The ground y = slope * z, as two triangles."""
    p = [(-size, -slope * size, -size), (size, -slope * size, -size), (size, slope * size, size), (-size, slope * size, size)]
    return [(p[0], p[1], p[2], "g"), (p[0], p[2], p[3], "g")]


def road(slope: float, half: float = 10.0) -> e.RoadQuad:
    """A driveline quad on that ground, wound as STK's are: its normal points up."""
    return e.RoadQuad([(-half, -slope * half, -half), (half, -slope * half, -half), (half, slope * half, half), (-half, slope * half, half)])


class EggModes(unittest.TestCase):
    def test_only_a_racing_track_with_at_least_one_egg_qualifies(self) -> None:
        egg = [[1.0, 2.0, 3.0]]
        self.assertEqual(a.egg_modes("track", {"easy": [], "hard": egg}), ["egghunt"])
        self.assertEqual(a.egg_modes("track", {"easy": [], "medium": [], "hard": []}), [])
        self.assertEqual(a.egg_modes("track", None), [])
        for kind in ("arena", "soccer", "kart"):
            self.assertEqual(a.egg_modes(kind, {"easy": egg}), [], kind)

    def test_the_committed_ledger_catalog_and_fallback_agree(self) -> None:
        ledger = json.loads((REPO / "assets" / "addons_ledger.json").read_text(encoding="utf-8"))["addons"]
        catalog = json.loads((REPO / "assets" / "addons_catalog.json").read_text(encoding="utf-8"))["addons"]
        in_ledger = {x["upstreamId"]: x["addonId"] for x in ledger if x.get("modes") == ["egghunt"]}
        self.assertEqual(set(in_ledger), QUALIFIED)
        self.assertEqual({x["id"] for x in catalog if x.get("modes") == ["egghunt"]}, set(in_ledger.values()))
        lua = (REPO / "src" / "shared" / "addons" / "AddonCatalogFallback.lua").read_text(encoding="utf-8")
        self.assertEqual(lua.count('modes = { "egghunt" },'), len(QUALIFIED))


class Placement(unittest.TestCase):
    def close(self, got: e.Vec3, want: e.Vec3) -> None:
        self.assertLess(math.dist(got, want), 1e-6, (got, want))

    def test_off_the_road_an_egg_drops_straight_down(self) -> None:
        self.close(e.place_egg((20.0, 15.0, 4.0), True, [road(0.5)], plane(0.5)), (20.0, 2.0, 4.0))

    def test_on_a_sloped_road_it_drops_along_the_road_normal(self) -> None:
        quad = road(0.5)
        self.assertIsNotNone(quad.normal)
        assert quad.normal is not None
        self.assertGreater(quad.normal[1], 0.85, "a 27 degree road still counts as a flat quad")
        start = (0.0, 4.0, 2.0)
        got = e.place_egg(start, True, [quad], plane(0.5))
        self.assertAlmostEqual(got[1], 0.5 * got[2], places=6)
        self.assertGreater(got[2] - start[2], 1.0, "moved along the slope, not straight down")

    def test_a_steep_quad_only_counts_within_its_box(self) -> None:
        quad = road(2.0)
        assert quad.normal is not None
        self.assertLess(quad.normal[1], math.cos(0.5))
        n = quad.normal
        self.assertTrue(quad.contains((n[0] * 4, n[1] * 4, n[2] * 4)))
        self.assertFalse(quad.contains((n[0] * 6, n[1] * 6, n[2] * 6)))
        self.assertFalse(quad.contains((-n[0] * 2, -n[1] * 2, -n[2] * 2)))

    def test_a_twisted_quad_without_a_normal_contains_nothing(self) -> None:
        # spell-lab quad 119: its two halves face opposite ways and cancel.
        quad = e.RoadQuad([(0, 10, 0), (10, 10, 0), (0, 0, 0), (10, 0, 0)])
        self.assertIsNone(quad.normal)
        self.assertFalse(quad.contains((5, 5, 0)))

    def test_drop_false_and_a_missed_ray_keep_the_authored_position(self) -> None:
        self.assertEqual(e.place_egg((1.0, 7.0, 1.0), False, [], plane(0.0)), (1.0, 7.0, 1.0))
        self.assertEqual(e.place_egg((900.0, 7.0, 1.0), True, [], plane(0.0)), (900.0, 7.0, 1.0))


class ArchiveTests(unittest.TestCase):
    def test_a_scan_of_every_published_map_finds_exactly_these_tracks(self) -> None:
        found, scanned, eggs_elsewhere = set(), 0, set()
        for row in json.loads((REPO / "assets" / "addons_ledger.json").read_text(encoding="utf-8"))["addons"]:
            if row["type"] == "kart":
                continue
            path = next((c / f"{row['upstreamId']}.zip" for c in ZIP_CACHES if (c / f"{row['upstreamId']}.zip").is_file()), None)
            if path is None:
                raise unittest.SkipTest(f"{row['upstreamId']}.zip is not in a prep cache")
            scanned += 1
            with zipfile.ZipFile(path) as zf:
                name = next((n for n in zf.namelist() if n.split("/")[-1] == "easter_eggs.xml" and "__MACOSX" not in n), None)
                if name is None:
                    continue
                with tempfile.TemporaryDirectory() as tmp:
                    xml = Path(tmp) / "easter_eggs.xml"
                    xml.write_bytes(zf.read(name))
                    sets = e.parse_easter_eggs(xml)
            if a.egg_modes(row["type"], sets):
                found.add(row["upstreamId"])
            elif e.has_eggs(sets):
                eggs_elsewhere.add(row["upstreamId"])
        self.assertGreaterEqual(scanned, 118)
        self.assertEqual(found, QUALIFIED)
        self.assertEqual(eggs_elsewhere, {"another-soccer-field"}, "eggs on a map STK's Egg Hunt never lists")

    def test_a_converted_track_carries_its_authored_eggs_and_the_mode(self) -> None:
        path = next((c / "velstoo.zip" for c in ZIP_CACHES if (c / "velstoo.zip").is_file()), None)
        if path is None:
            self.skipTest("velstoo.zip is not in a prep cache")
        text = (REPO / "assets" / "online_assets_snapshot.xml").read_text(encoding="utf-8", errors="replace")
        addon = next(x for x in a.parse_online_assets_xml(text) if x.id == "velstoo")
        with tempfile.TemporaryDirectory() as tmp:
            res = a.convert_addon_zip(path, addon, Path(tmp), REPO)
            xml = next(p for p in Path(tmp).rglob("easter_eggs.xml"))
            authored = {node.tag: len(node.findall("easter-egg")) for node in ET.parse(xml).getroot()}
        self.assertTrue(res.ok, res.error)
        self.assertEqual(res.modes, ["egghunt"])
        self.assertEqual({k: len(v) for k, v in res.metadata["eggs"].items()}, authored)
        self.assertEqual(authored, {"easy": 4, "medium": 6, "hard": 9})


if __name__ == "__main__":
    unittest.main()
