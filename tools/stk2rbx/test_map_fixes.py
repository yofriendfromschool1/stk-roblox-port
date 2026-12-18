# tools/stk2rbx/test_map_fixes.py
# SPDX-License-Identifier: GPL-3.0-or-later
"""Regression tests for the 10 add-on map fixes (wave 6-8)."""

from __future__ import annotations

import json
import math
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

from tools.stk2rbx import addon_sync, track_emit, track_scene, xml_parser
from tools.stk2rbx.kart_emit import read_spm_mesh
from tools.stk2rbx.mesh_inspect import parse_spm

REPO_ROOT = Path(__file__).resolve().parents[2]


class MapFixesTests(unittest.TestCase):
    def test_forward_race_filters_reverse_and_maybelater(self) -> None:
        for cond in ("istreverse", "maybelater", "isnetworkingr"):
            self.assertIn(cond, track_scene._FALSE_IN_FORWARD_RACE)

        scene_xml = """<scene>
  <object id="fwd" model="a.spm" interaction="static" if="isTForward"/>
  <object id="rev" model="b.spm" interaction="static" if="isTReverse"/>
  <object id="later" model="c.spm" interaction="static" if="maybeLater"/>
  <object id="netr" model="d.spm" interaction="static" if="isNetworkingR"/>
</scene>"""
        root = ET.fromstring(scene_xml)
        models = [m.model for m in track_scene.resolve_track_models(Path("."), root)]
        self.assertEqual(models, ["a.spm"])

    def test_stock_textures_ledger_loaded_by_addon_sync(self) -> None:
        base_ids = addon_sync.load_base_texture_ids(REPO_ROOT)
        for tex in (
            "sea2.jpg",
            "stktex_planetearth_a.png",
            "konqi.jpg",
            "hd_beach_01_d.png",
            "stk_generic_pinkcrystal_a.png",
            "gfx_electricarc_a.png",
        ):
            self.assertIn(tex, base_ids, f"missing {tex} from load_base_texture_ids")
            self.assertTrue(base_ids[tex].isdigit(), f"non-numeric image id for {tex}: {base_ids[tex]}")

    def test_konqi_library_no_longer_absent_decorative(self) -> None:
        self.assertNotIn("stklib_konqi_a", addon_sync.ABSENT_DECORATIVE_LIBRARIES)

    def test_prism_collision_registered_for_liquorice_and_stukroche(self) -> None:
        self.assertIn("the-valley-of-liquorice", addon_sync.ADDON_PRISM_COLLISION)
        liq_fn = addon_sync.ADDON_PRISM_COLLISION["the-valley-of-liquorice"]
        self.assertTrue(liq_fn("texture_solid_black_invisible.png", {}))
        self.assertFalse(liq_fn("snow_diff.jpg", {}))

        self.assertIn("stukroche-bay", addon_sync.ADDON_PRISM_COLLISION)
        stk_fn = addon_sync.ADDON_PRISM_COLLISION["stukroche-bay"]
        self.assertTrue(stk_fn("stk_generic_pinkcrystal_a.png", {}))
        self.assertTrue(stk_fn("transparence.png", {}))
        self.assertFalse(stk_fn("waterlc.png", {}))

    def test_subdivide_long_driveline_quads_and_remap_branches(self) -> None:
        main_pts = [
            {"x": 0.0, "y": 0.0, "z": 0.0},
            {"x": 100.0, "y": 0.0, "z": 0.0},
            {"x": 100.0, "y": 0.0, "z": 10.0},
            {"x": 0.0, "y": 0.0, "z": 10.0},
        ]
        norms = [{"x": 0.0, "y": 1.0, "z": 0.0} for _ in main_pts]
        branches = [
            {
                "fromQuad": 1,
                "toQuad": 3,
                "points": [{"x": 100.0, "y": 0.0, "z": 0.0}, {"x": 50.0, "y": 0.0, "z": 50.0}],
                "normals": [{"x": 0.0, "y": 1.0, "z": 0.0}, {"x": 0.0, "y": 1.0, "z": 0.0}],
            }
        ]
        out_pts, out_norms, out_br = addon_sync.subdivide_long_driveline_quads(main_pts, norms, branches)
        self.assertEqual(len(out_pts), len(out_norms))
        for i in range(len(out_pts)):
            a, b = out_pts[i], out_pts[(i + 1) % len(out_pts)]
            dist = math.dist((a["x"], a["y"], a["z"]), (b["x"], b["y"], b["z"]))
            self.assertLessEqual(dist, 14.01)
        self.assertGreater(out_br[0]["fromQuad"], 1)
        self.assertGreater(out_br[0]["toQuad"], out_br[0]["fromQuad"])
        self.assertGreater(len(out_br[0]["points"]), 2)

    def test_cached_map_fixtures_when_present(self) -> None:
        # Volcano anim3/anim7/anim8 subBoxes
        d4 = REPO_ROOT / "build" / "wave8_preview" / "in-the-lair-of-the-volcano" / "x"
        if (d4 / "anim3.spm").is_file():
            sb3 = track_scene._decompose_exact_mover_boxes(d4 / "anim3.spm", (1.0, 1.0, 1.0))
            sb7 = track_scene._decompose_exact_mover_boxes(d4 / "anim7.spm", (1.0, 1.0, 1.0))
            sb8 = track_scene._decompose_exact_mover_boxes(d4 / "anim8.spm", (1.0, 1.0, 1.0))
            self.assertIsNotNone(sb3)
            self.assertIsNotNone(sb7)
            self.assertIsNotNone(sb8)
            assert sb3 and sb7 and sb8
            self.assertGreaterEqual(len(sb3), 2)
            self.assertEqual(len(sb7), 2)
            self.assertEqual(len(sb8), 2)

        # Icy-downhill balloon chromatic vertex colors (submesh 12 yes, pastel wood submesh 18 no)
        d3 = REPO_ROOT / "build" / "wave8_preview" / "icy-downhill" / "x" / "icy-downhill_track.spm"
        if d3.is_file():
            spm = read_spm_mesh(d3)
            self.assertTrue(track_emit._has_chromatic_vcolors(spm.submeshes[12]))
            self.assertFalse(track_emit._has_chromatic_vcolors(spm.submeshes[18]))

        # All 10 maps are present in the ledger (either still queued for republish or already published).
        ledger = json.loads((REPO_ROOT / "assets" / "addons_ledger.json").read_text(encoding="utf-8"))
        by_id = {e.get("upstreamId"): e for e in ledger.get("addons", [])}
        for mid in (
            "bouncy-plungers",
            "bridge-on-the-sea",
            "icy-downhill",
            "in-the-lair-of-the-volcano",
            "the-valley-of-liquorice",
            "xuniav",
            "yenbas",
            "battle-space",
            "electro-station",
            "stukroche-bay",
        ):
            self.assertIn(mid, by_id)
            entry = by_id[mid]
            self.assertTrue(
                entry.get("republish") or entry.get("status") == "published",
                f"{mid} should be queued for republish or published",
            )


if __name__ == "__main__":
    unittest.main()
