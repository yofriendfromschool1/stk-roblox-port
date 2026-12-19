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

    def test_bouncy_plungers_cylinder_shape(self) -> None:
        d = REPO_ROOT / "build" / "wave8_preview" / "bouncy-plungers" / "x"
        if not (d / "scene.xml").is_file():
            self.skipTest("cached bouncy-plungers missing")
        objs, _ = track_scene.resolve_track_objects(d, ET.parse(d / "scene.xml").getroot(), track_emit.mesh_bounds)
        plungers = [o for o in objs if str(o.get("id", "")).startswith("PlungerBoing")]
        self.assertEqual(len(plungers), 6)
        for p in plungers:
            self.assertEqual(p["shape"], "cylinder")

    def test_liquorice_no_track_wide_mover_and_phase1_blue(self) -> None:
        d = REPO_ROOT / "build" / "wave7_preview" / "the-valley-of-liquorice" / "x"
        if not (d / "scene.xml").is_file():
            self.skipTest("cached the-valley-of-liquorice missing")
        from tools.stk2rbx.track_environment import build_tunnel_fill_lights, parse_environment, parse_scene_lights

        root = ET.parse(d / "scene.xml").getroot()
        objs, _ = track_scene.resolve_track_objects(d, root, track_emit.mesh_bounds)
        zipper_movers = [o for o in objs if "Zippers" in str(o.get("id", "")) and o.get("kind") == "mover"]
        self.assertEqual(zipper_movers, [], "driveable animated Zippers*FNetw must not be solid mover boxes")
        models = {m.model for m in track_scene.resolve_track_models(d, root)}
        self.assertIn("BarrierBlue.spm", models)
        self.assertIn("ZippersBlueF.spm", models)
        self.assertNotIn("BarrierRed.spm", models)
        env = parse_environment(d / "scene.xml", False)
        lights = parse_scene_lights(d / "scene.xml", is_during_day=False)
        self.assertTrue(len(lights) > 0)
        quads = track_emit._parse_quads(d / "quads.xml")
        main_loop = track_emit._parse_main_loop_quad_indices(d / "graph.xml", len(quads))
        centers = [
            {
                "x": 0.25 * sum(p[0] for p in quads[qi]),
                "y": 0.25 * sum(p[1] for p in quads[qi]),
                "z": 0.25 * sum(p[2] for p in quads[qi]),
            }
            for qi in main_loop
        ]
        fills = build_tunnel_fill_lights(env, centers, lights, has_lava=False)
        self.assertTrue(len(fills) > 0, "expected night gap fill lights for the-valley-of-liquorice")

    def test_bridge_on_the_sea_water_uv_span_and_opaque_jpeg(self) -> None:
        d = REPO_ROOT / "build" / "wave6_preview" / "bridge-on-the-sea" / "x"
        if not (d / "bridge-track_track.spm").is_file():
            self.skipTest("cached bridge-on-the-sea missing")
        import tempfile

        with tempfile.TemporaryDirectory() as td:
            entries = track_emit._export_spm_submeshes(
                d / "bridge-track_track.spm",
                Path(td),
                prefix="Track",
                only_textures=["sea2.jpg"],
                tile_oversized=True,
            )
            self.assertEqual(len(entries), 4)
            for e in entries:
                span = e.get("uv_span", [0, 0])
                self.assertAlmostEqual(span[0], 18.22, delta=0.5)
                self.assertAlmostEqual(span[1], 18.22, delta=0.5)

    def test_yenbas_excludes_reverse_branch(self) -> None:
        d = REPO_ROOT / "build" / "wave7_preview" / "yenbas" / "x"
        if not (d / "graph.xml").is_file():
            self.skipTest("cached yenbas missing")
        quads = track_emit._parse_quads(d / "quads.xml")
        windows = track_emit._quad_height_windows(d / "quads.xml")
        flags = track_emit._quad_flags(d / "quads.xml")
        branches = track_emit._parse_graph_branches(d / "graph.xml", quads, windows, flags)
        self.assertEqual(len(branches), 2, "DrivelineRev (reverse-only) must be excluded")

    def test_icy_downhill_balloon_glb_has_color0_and_snowyrock_base_id(self) -> None:
        d = REPO_ROOT / "build" / "wave8_preview" / "icy-downhill" / "x"
        if not (d / "icy-downhill_track.spm").is_file():
            self.skipTest("cached icy-downhill missing")
        import struct
        import tempfile

        with tempfile.TemporaryDirectory() as td:
            out_dir = Path(td)
            entries = track_emit._export_spm_submeshes(
                d / "icy-downhill_track.spm",
                out_dir,
                prefix="Track",
                only_textures=["stk_generic_ice_a.png"],
                keep_vertex_colors=True,
                tile_oversized=False,
            )
            self.assertTrue(entries)
            glb_bytes = (out_dir / Path(entries[0]["glb_file"]).name).read_bytes()
            json_len = struct.unpack_from("<I", glb_bytes, 12)[0]
            gltf = json.loads(glb_bytes[20 : 20 + json_len].decode("utf-8"))
            attrs = gltf["meshes"][0]["primitives"][0]["attributes"]
            self.assertIn("COLOR_0", attrs, "icy-downhill balloon glb must carry COLOR_0 vertex colors")

        base_ids = addon_sync.load_base_texture_ids(REPO_ROOT)
        self.assertIn("snowyrock.png", base_ids)
        hdr = addon_sync._png_header(d / "snowyrock.png")
        self.assertIsNotNone(hdr)
        assert hdr is not None
        self.assertEqual(hdr[1], 3)  # paletted PNG triggers base_id reuse

    def test_shrooms_mine_corridor_no_intruding_chunks(self) -> None:
        d = REPO_ROOT / "build" / "wave7_preview" / "shrooms-mine" / "x"
        if not (d / "scene.xml").is_file():
            self.skipTest("cached shrooms-mine missing")
        import shutil
        import tempfile
        with tempfile.TemporaryDirectory() as td:
            work = Path(td)
            for fn in ("quads.xml", "graph.xml"):
                raw = (d / fn).read_bytes()
                repaired, _ = addon_sync.repair_xml(raw)
                (work / fn).write_bytes(repaired)
            quads = track_emit._parse_quads(work / "quads.xml")
            main_loop = track_emit._parse_main_loop_quad_indices(work / "graph.xml", len(quads))
        driveline_centers = [
            {
                "x": 0.25 * sum(p[0] for p in quads[qi]),
                "y": 0.25 * sum(p[1] for p in quads[qi]),
                "z": 0.25 * sum(p[2] for p in quads[qi]),
            }
            for qi in main_loop
        ]
        chunks = track_emit.build_track_collision_chunks(d)
        out = addon_sync.split_curved_collision("shrooms-mine", chunks, {}, driveline_centers)
        self.assertLess(len(out), 6000, f"expected bounded chunk count, got {len(out)}")
        # Specifically verify the tunnel entrance (Z~97.27 STK = -97.27) has no large multi-component
        # wall chunk spanning >= 8 m in Z across the tunnel mouth (X in [75.5, 86.5]).
        # (Note: output convex prisms are already flat single-plane closed hulls.)
        span_intruders = []
        for c in out:
            if c.get("material", "").lower() != "mine_rock2.jpg":
                continue
            b = addon_sync._chunk_world_bounds(c)
            if b is None:
                continue
            x0, x1, y0, y1, z0, z1 = b
            # Roblox Z = -STK Z: tunnel entrance at STK Z=-97.27 -> RBX Z=+97.27, straddling centerline X=81.0
            if x0 < 81.0 and x1 > 81.0 and y0 < 21.8 and y1 > 19.8 and z0 < 98.0 and z1 > 80.0 and (z1 - z0) >= 8.0:
                span_intruders.append((b, len(c.get("tris", ())) // 3))
        self.assertEqual(
            span_intruders, [], f"tunnel entrance hull-bridging chunk must be prism-split: {span_intruders}"
        )

    def test_liquorice_valid_branches_and_desaturated_lighting(self) -> None:
        d = REPO_ROOT / "build" / "wave7_preview" / "the-valley-of-liquorice" / "x"
        if not (d / "graph.xml").is_file():
            self.skipTest("cached the-valley-of-liquorice missing")
        from tools.stk2rbx.track_environment import parse_scene_lights

        quads = track_emit._parse_quads(d / "quads.xml")
        windows = track_emit._quad_height_windows(d / "quads.xml")
        flags = track_emit._quad_flags(d / "quads.xml")
        branches = track_emit._parse_graph_branches(d / "graph.xml", quads, windows, flags)
        pairs = sorted((b["fromQuad"], b["toQuad"]) for b in branches)
        # Exactly the 5 valid main-to-main branches (no B12/B14 cliff jumps, no B08/B11/B15 ai-ignore, no off-main).
        self.assertEqual(pairs, [(29, 63), (210, 242), (264, 283), (269, 282), (283, 311)])
        for b in branches:
            self.assertLess(b["fromQuad"], 341)
            self.assertLess(b["toQuad"], 341)

        lights = parse_scene_lights(d / "scene.xml", is_during_day=False)
        self.assertGreater(len(lights), 0)
        for pl in lights:
            self.assertGreaterEqual(min(pl["color"]), 120, f"light too saturated: {pl}")
            self.assertLessEqual(pl["brightness"], 1.8, f"light too bright: {pl}")

        override = addon_sync.ADDON_ENVIRONMENT_OVERRIDES["the-valley-of-liquorice"]
        self.assertLessEqual(override["exposureCompensation"], 0.25)
        self.assertEqual(override["ambient"], [138, 140, 146])


if __name__ == "__main__":
    unittest.main()
