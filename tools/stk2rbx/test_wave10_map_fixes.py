# tools/stk2rbx/test_wave10_map_fixes.py
# SPDX-License-Identifier: GPL-3.0-or-later
"""Regression tests for the Wave 10 add-on fixes: cz45-dustyrally, earthglider, four-paths, quiet-breeze, valley.

The synthetic tests run anywhere. The `*_archive` ones convert the real upstream zip when it is cached under
build/wave10_preview/_zips (the dry-run cache) and skip otherwise.
"""

from __future__ import annotations

import math
import tempfile
import unittest
import zipfile
from pathlib import Path
from typing import Any, Optional

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx.collision_prisms import convex_prisms
from tools.stk2rbx.kart_emit import SpmSubmeshGeom, is_stray_wheel_submesh
from tools.stk2rbx.spm_writer import SpmSubmesh, build_box_geometry, write_spmn
from tools.stk2rbx.track_environment import parse_environment

REPO = Path(__file__).resolve().parents[2]
ZIPS = REPO / "build" / "wave10_preview" / "_zips"


def cached_zip(upstream_id: str) -> Optional[Path]:
    path = ZIPS / f"{upstream_id}.zip"
    return path if path.is_file() else None


def convert_cached(upstream_id: str, kind: str) -> a.ConversionResult:
    zpath = cached_zip(upstream_id)
    if zpath is None:
        raise unittest.SkipTest(f"{upstream_id}.zip is not in the dry-run cache")
    feed = {
        e.id: e
        for p in (REPO / "assets" / "online_assets_snapshot.xml",)
        if p.is_file()
        for e in a.parse_online_assets_xml(p.read_text(encoding="utf-8", errors="replace"))
    }
    addon = feed.get(upstream_id)
    if addon is None:
        raise unittest.SkipTest(f"{upstream_id} is not in the add-on feed snapshot")
    work = Path(tempfile.mkdtemp(prefix=f"wave10_{upstream_id}_"))
    return a.convert_addon_zip(zpath, addon, work, REPO)


# --- cz45-dustyrally ---------------------------------------------------------------------------------------------

DUSTY_SCENE = """<?xml version="1.0" encoding="utf-8"?>
<scene>
  <track model="czdusvalral_track.spm" x="0" y="0" z="0"/>
  <sun  fog="true" fog-color="255 151 106" fog-max="1.0" fog-start="32.00" fog-end="75.00" xyz="188.93 126.48 142.44" sun-specular="255 255 255" sun-diffuse="255 255 255" ambient="64 64 64"/>
  <sky-color rgb="255 110 48"/>
  <sky-box texture="sbtop.png sbbottom.png sbright.png sbleft.png sbback.png sbfront.png" />
  <camera far="200.0"/>
</scene>
"""


class DustyRallyTests(unittest.TestCase):
    def test_scene_lighting_matches_upstream_values(self) -> None:
        """scene.xml: warm fog, orange sky colour, 64/255 ambient (src/tracks/track.cpp sun handling)."""
        with tempfile.TemporaryDirectory() as tmp:
            scene = Path(tmp) / "scene.xml"
            scene.write_text(DUSTY_SCENE, encoding="utf-8")
            env = parse_environment(scene, True)
        self.assertEqual(env["ambient"], [64, 64, 64])
        self.assertEqual(env["fog"]["color"], [255, 151, 106])
        self.assertEqual((env["fog"]["startM"], env["fog"]["endM"]), (32.0, 75.0))
        self.assertEqual(env["skyColor"], [255, 110, 48])
        self.assertEqual(set(env["skyBoxFiles"]), {"top", "bottom", "front", "back", "left", "right"})
        self.assertEqual(env["sunPosition"][2], -142.44, "STK z is Roblox -z")

    def test_dusty_rally_archive_bundles_every_texture_and_the_sky(self) -> None:
        res = convert_cached("cz45-dustyrally", "track")
        self.assertTrue(res.ok, res.error)
        names = {Path(t).name for t in res.textures}
        self.assertTrue({"dune_terrain.png", "road_base.png"} <= names, "both surface textures are uploaded")
        faces = {f["file"] for f in (res.sky_faces or {}).values()}
        self.assertEqual(faces, {"sbtop.png", "sbbottom.png", "sbright.png", "sbleft.png", "sbback.png", "sbfront.png"})
        for v in res.visuals:
            attrs = v["attrs"]
            self.assertTrue(v["texture"], f"{v['name']} must be textured, not flat grey")
            self.assertNotIn("FlatR", attrs)
            self.assertNotIn("VertexColors", attrs, "the mesh has no vertex colours to multiply the texture by")
        env = res.metadata["trackData"]["environment"]
        self.assertEqual(env["skyColor"], [255, 110, 48])
        self.assertEqual(env["fog"]["color"], [255, 151, 106])


# --- earthglider -------------------------------------------------------------------------------------------------


def _geom(lo: tuple[float, float, float], hi: tuple[float, float, float]) -> SpmSubmeshGeom:
    return SpmSubmeshGeom(
        submesh_index=0, material_id=0, texture_1="", texture_2="", positions_stk=[lo, hi], normals_stk=[],
        uv1=[], indices_stk=[], bbox_min_stk=lo, bbox_max_stk=hi,
    )


def build_glider_zip(path: Path) -> None:
    """A one-wheel kart like earthglider: untextured white body, and a wheel file with a 2 m cube 7.4 km away."""
    with tempfile.TemporaryDirectory() as tmp:
        kdir = Path(tmp) / "glider"
        kdir.mkdir()
        (kdir / "kart.xml").write_text(
            '<kart name="glider" version="3" model-file="glider.spm" type="heavy" icon-file="icon.png">'
            '<wheels><front-right position="0.0 0.35 0.54" model="wheel.spm"/></wheels></kart>',
            encoding="utf-8",
        )
        body_v, body_i = build_box_geometry((0.0, 0.4, 0.0), (0.3, 0.5, 1.1), (0.0, 0.0, 0.0))
        write_spmn(kdir / "glider.spm", [SpmSubmesh("", body_v, body_i)])
        near_v, near_i = build_box_geometry((0.0, 0.0, 0.0), (0.2, 0.15, 0.22), (0.0, 0.0, 0.0))
        far_v, far_i = build_box_geometry((0.0, 0.0, 7371.0), (2.0, 2.0, 2.0), (0.0, 0.0, 0.0))
        write_spmn(kdir / "wheel.spm", [SpmSubmesh("", far_v, far_i), SpmSubmesh("wheel.png", near_v, near_i)])
        for tex in ("wheel.png", "icon.png"):
            (kdir / tex).write_bytes(b"\x89PNG\r\n\x1a\n")
        with zipfile.ZipFile(path, "w") as zf:
            for f in kdir.rglob("*"):
                if f.is_file():
                    zf.write(f, f"glider/{f.relative_to(kdir).as_posix()}")


GLIDER_FEED = """<?xml version="1.0"?>
<assets version="1" mtime="1" frequency="0">
  <kart id="glider" name="Glider" file="https://example.invalid/k.zip" designer="Kay" revision="1"
        format="3" status="257" license="GPL-3.0" icon="https://example.invalid/i.png"/>
</assets>
"""


class EarthgliderTests(unittest.TestCase):
    def test_stray_wheel_submesh_is_recognised_by_distance(self) -> None:
        self.assertTrue(is_stray_wheel_submesh(_geom((-1.0, -1.0, 7370.1), (1.0, 1.0, 7372.1))))
        self.assertTrue(is_stray_wheel_submesh(_geom((-90.0, 0.0, 0.0), (-60.0, 1.0, 1.0))))
        self.assertFalse(is_stray_wheel_submesh(_geom((-0.11, -0.07, -0.11), (0.11, 0.07, 0.1))))
        self.assertFalse(is_stray_wheel_submesh(_geom((-30.0, -1.0, -1.0), (30.0, 1.0, 1.0))), "straddles the origin")

    def test_a_far_off_wheel_object_no_longer_moves_the_wheel(self) -> None:
        addon = a.parse_online_assets_xml(GLIDER_FEED)[0]
        with tempfile.TemporaryDirectory() as tmp:
            zpath = Path(tmp) / "k.zip"
            build_glider_zip(zpath)
            res = a.convert_addon_zip(zpath, addon, Path(tmp) / "work", REPO)
        self.assertTrue(res.ok, res.error)
        wheels = [v for v in res.visuals if v["attrs"].get("KartRole") == "wheel"]
        self.assertEqual([w["name"] for w in wheels], ["WheelFrontRight"], "no `_p1` piece for the stray cube")
        wheel = wheels[0]
        self.assertLess(wheel["attrs"]["WheelRadiusStuds"], 0.5, "radius from the real wheel, not the 2 m cube")
        self.assertLess(max(abs(c) for c in wheel["size"]), 1.0)
        self.assertLess(abs(wheel["attrs"]["LocalPosZ"]), 2.0, "the wheel stays beside the chassis")
        self.assertNotIn("WheelOffsetZ", wheel["attrs"], "a single piece spins about its own centre")

    def test_unpainted_white_body_is_a_flat_tint_not_full_white(self) -> None:
        addon = a.parse_online_assets_xml(GLIDER_FEED)[0]
        with tempfile.TemporaryDirectory() as tmp:
            zpath = Path(tmp) / "k.zip"
            build_glider_zip(zpath)
            res = a.convert_addon_zip(zpath, addon, Path(tmp) / "work", REPO)
        body = next(v for v in res.visuals if v["attrs"].get("KartRole") == "body")
        rgb = (body["attrs"]["FlatR"], body["attrs"]["FlatG"], body["attrs"]["FlatB"])
        self.assertEqual(rgb, a.UNICOLOR_WHITE_RGB)
        self.assertLess(max(rgb), 255, "full-white albedo blows out under the Roblox sun")
        self.assertNotIn("VertexColors", body["attrs"], "nothing is painted: the tint is applied as a flat colour")

    def test_earthglider_archive_has_one_small_wheel_and_a_grey_body(self) -> None:
        res = convert_cached("earthglider", "kart")
        self.assertTrue(res.ok, res.error)
        wheels = [v for v in res.visuals if v["attrs"].get("KartRole") == "wheel"]
        self.assertEqual(len(wheels), 1)
        self.assertLess(wheels[0]["attrs"]["WheelRadiusStuds"], 0.2)
        self.assertLess(max(wheels[0]["size"]), 0.5)
        chassis = res.metadata["kartData"]["chassis"]["size"]
        self.assertLess(max(chassis), 2.0)
        white = [v for v in res.visuals if v["attrs"].get("KartRole") == "body" and "FlatR" in v["attrs"]]
        self.assertTrue(white and all(v["attrs"]["FlatR"] < 255 for v in white))


# --- four-paths / valley: exact prisms -----------------------------------------------------------------------------


def trough_chunk(material: str) -> dict[str, Any]:
    """A shallow trough (floor y 0 over x -5..5, rims y 1 at x +-9), all faces up: its convex hull is a 1 m high slab."""
    verts = [
        -9.0, 1.0, -3.0, -5.0, 0.0, -3.0, 5.0, 0.0, -3.0, 9.0, 1.0, -3.0,
        -9.0, 1.0, 3.0, -5.0, 0.0, 3.0, 5.0, 0.0, 3.0, 9.0, 1.0, 3.0,
    ]
    tris: list[int] = []
    for col in range(3):  # three strips, each a quad = two triangles, wound counter-clockwise seen from above
        a0, a1, b0, b1 = 1 + col, 2 + col, 5 + col, 6 + col
        tris += [a0, b0, a1, a1, b0, b1]
    return {"material": material, "materialStem": "m", "center": [0.0, 0.0, 0.0], "verts": verts, "tris": tris}


def highest_floor_under(chunks: list[dict[str, Any]], x: float, z: float, y_from: float = 5.0) -> Optional[float]:
    from tools.stk2rbx.track_emit import _raycast_down_stk

    tris = []
    for ch in chunks:
        cx, cy, cz = ch["center"]
        v, t = ch["verts"], ch["tris"]
        pts = [(cx + v[i], cy + v[i + 1], -(cz + v[i + 2])) for i in range(0, len(v), 3)]  # chunk z is -STK z
        tris += [(pts[t[k] - 1], pts[t[k + 1] - 1], pts[t[k + 2] - 1], "m") for k in range(0, len(t), 3)]
    hit = _raycast_down_stk(x, y_from, -z, tris)
    return None if hit is None else hit[0]


def flatness(chunk: dict[str, Any]) -> float:
    """Thickness of `chunk` (metres) measured across its largest triangle: a flat prism is thin, a bent hull is not."""
    v, t = chunk["verts"], chunk["tris"]
    best_area, best_n = -1.0, (0.0, 1.0, 0.0)
    for k in range(0, len(t), 3):
        p = [tuple(v[3 * (i - 1) : 3 * i]) for i in t[k : k + 3]]
        u = [p[1][c] - p[0][c] for c in range(3)]
        w = [p[2][c] - p[0][c] for c in range(3)]
        n = [u[1] * w[2] - u[2] * w[1], u[2] * w[0] - u[0] * w[2], u[0] * w[1] - u[1] * w[0]]
        area = math.sqrt(sum(c * c for c in n))
        if area > best_area and area > 0.0:
            best_area, best_n = area, tuple(c / area for c in n)
    proj = [sum(v[i + c] * best_n[c] for c in range(3)) for i in range(0, len(v), 3)]
    return max(proj) - min(proj)


class PrismCollisionTests(unittest.TestCase):
    def test_registration(self) -> None:
        self.assertTrue(a.ADDON_PRISM_COLLISION["four-paths"]("marsroad_blue.jpg", {"hasGravity": True}))
        self.assertTrue(a.ADDON_PRISM_COLLISION["four-paths"]("marsroad_green.jpg", {}), "path 4's road")
        for ramp in ("blumachiaro.png", "blue.png", "cyan.png"):
            self.assertTrue(a.ADDON_PRISM_COLLISION["four-paths"](ramp, {}), f"{ramp} drive-off box")
        self.assertFalse(a.ADDON_PRISM_COLLISION["four-paths"]("road.jpg", {}), "paths 1 and 3 drive clean as hulls")
        valley = a.ADDON_PRISM_COLLISION["valley"]
        self.assertTrue(valley("stk_road_dirt.jpg", {}))
        self.assertFalse(valley("grass2.jpg", {}), "terrain keeps whole chunks")

    def test_trough_chunk_is_split_into_flat_prisms_that_leave_the_floor_open(self) -> None:
        for addon_id, material, flags in (
            ("four-paths", "marsroad_blue.jpg", {"hasGravity": True}),
            ("valley", "stk_road_dirt.jpg", {}),
        ):
            with self.subTest(addon=addon_id):
                chunk = trough_chunk(material)
                out = a.split_curved_collision(addon_id, [chunk], {material.lower(): flags})
                self.assertGreater(len(out), 1, "one prism per flat patch")
                for prism in out:
                    self.assertLess(flatness(prism), 0.2, "every collision piece is a thin flat slab")
                # A whole-chunk hull would bridge the rims and stand 1 m over the floor: the prisms stay at the surface.
                for x in (-3.0, 0.0, 3.0):
                    top = highest_floor_under(out, x, 0.0)
                    self.assertIsNotNone(top)
                    self.assertLess(top, 0.15, f"floor under x={x}")

    def test_four_paths_boxes_keep_only_their_drive_over_tops(self) -> None:
        """A closed box (12 triangles, CCW from outside): only the 2 top triangles stay, so a kart inside is not walled in."""
        x0, x1, y0, y1, z0, z1 = -2.0, 2.0, 0.0, 3.0, -2.0, 2.0
        verts = [x0, y0, z0, x1, y0, z0, x1, y0, z1, x0, y0, z1, x0, y1, z0, x1, y1, z0, x1, y1, z1, x0, y1, z1]
        quads = [(4, 7, 6, 5), (0, 1, 2, 3), (0, 4, 5, 1), (3, 2, 6, 7), (0, 3, 7, 4), (1, 5, 6, 2)]  # top, bottom, 4 sides
        tris: list[int] = []
        for q in quads:
            tris += [q[0] + 1, q[1] + 1, q[2] + 1, q[0] + 1, q[2] + 1, q[3] + 1]
        box = {"material": "blue.png", "materialStem": "blue", "center": [0.0, 0.0, 0.0], "verts": verts, "tris": tris}
        top = a.keep_up_facing_triangles(box)
        assert top is not None
        self.assertEqual(len(top["tris"]) // 3, 2)
        self.assertTrue(all(top["verts"][i + 1] == y1 for i in range(0, len(top["verts"]), 3)), "only top vertices remain")
        out = a.split_curved_collision("four-paths", [box], {"blue.png": {}})
        self.assertGreaterEqual(len(out), 1)
        for prism in out:
            self.assertLess(flatness(prism), 0.2)
            hi = max(prism["verts"][i + 1] for i in range(0, len(prism["verts"]), 3))
            self.assertAlmostEqual(prism["center"][1] + hi, y1, delta=0.01, msg="nothing stands above the top face")
        self.assertIsNone(highest_floor_under(out, 0.0, 0.0, y_from=1.5), "a kart inside the box has no ceiling to hit")
        side = a.split_curved_collision("four-paths", [{**box, "material": "metal_plates.png"}], {"metal_plates.png": {}})
        self.assertEqual(len(side), 1, "other materials are untouched")

    def test_other_add_ons_keep_whole_chunks(self) -> None:
        chunk = trough_chunk("marsroad_blue.jpg")
        out = a.split_curved_collision("some-other-track", [chunk], {"marsroad_blue.jpg": {"hasGravity": True}})
        self.assertEqual(len(out), 1)

    def test_convex_prisms_front_face_is_the_source_surface(self) -> None:
        chunk = trough_chunk("m.jpg")
        self.assertGreater(len(convex_prisms(chunk)), 1)

    def test_four_paths_archive_tube_and_all_paths_are_exact_prisms(self) -> None:
        res = convert_cached("four-paths", "track")
        self.assertTrue(res.ok, res.error)
        tube = [c for c in res.collision_chunks if c["material"] == "marsroad_blue.jpg"]
        self.assertGreater(len(tube), 5000, "the tube became prisms, not 1,900 hulls")
        self.assertLess(max(flatness(c) for c in tube), 0.25)
        for box in ("blue.png", "blumachiaro.png", "cyan.png"):
            pieces = [c for c in res.collision_chunks if c["material"] == box]
            self.assertTrue(pieces, f"{box} keeps its drive-over top")
            self.assertLess(max(flatness(c) for c in pieces), 0.25, f"{box}: thin top slabs, no walls or hulls")
            self.assertLess(len(pieces), 40, f"{box}: far fewer pieces than the 6 faces of a box would give")
        green = [c for c in res.collision_chunks if c["material"] == "marsroad_green.jpg"]
        self.assertGreater(len(green), 5000, "path 4's road is prisms too")
        self.assertLess(max(flatness(c) for c in green), 0.25)
        # Clearance on every path: no phantom surface stands over the racing line of any of the four paths.
        probe = a.surface_probe(res.collision_chunks)
        quads = res.metadata["trackData"]["drivelineQuadCenters"]
        worst = 0.0
        for q in quads:
            floor = probe(q["x"], q["y"] + 3.0, q["z"])
            self.assertIsNotNone(floor, f"road under quad at {q}")
            worst = max(worst, floor - q["y"])
        # Ramp joints sit up to 1 m under their own quad centre; a filled tube or trough would stand metres over it.
        self.assertLess(worst, 1.25, "the highest surface above a driveline quad")

    def test_valley_archive_road_is_prisms_and_continuous(self) -> None:
        res = convert_cached("valley", "track")
        self.assertTrue(res.ok, res.error)
        road = [c for c in res.collision_chunks if c["material"] == "stk_road_dirt.jpg"]
        self.assertGreater(len(road), 6000)
        self.assertLess(max(flatness(c) for c in road), 0.25)
        probe = a.surface_probe(res.collision_chunks)
        quads = res.metadata["trackData"]["drivelineQuadCenters"]
        gaps = 0
        for q in quads:
            floor = probe(q["x"], q["y"] + 1.5, q["z"])
            if floor is None or abs(floor - q["y"]) > 1.0:
                gaps += 1
        self.assertEqual(gaps, 0, "a collision surface under every driveline quad")


# --- valley: nearly opaque texture, four-paths: road hole ----------------------------------------------------------------


class AlphaThresholdTests(unittest.TestCase):
    def _png(self, tmp: Path, alpha: int) -> Path:
        from tools.stk2rbx.substitute_textures import write_png

        path = tmp / f"a{alpha}.png"
        write_png(path, 4, 4, [(120, 80, 40, alpha)] * 16)
        return path

    def test_alpha_254_is_a_plain_texture_not_a_cutout(self) -> None:
        """valley's stktex_generic_earth_a has alpha 254 over 37% of the image; it must not become a `_cut` part."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.assertFalse(a.png_has_translucency(self._png(root, 254)))
            self.assertFalse(a.png_has_translucency(self._png(root, a.ALPHA_OPAQUE_MIN)))
            self.assertTrue(a.png_has_translucency(self._png(root, 128)), "real translucency still counts")
            rows = a.alpha_prefix_rows(self._png(root, 254))
            self.assertTrue(rows is None or all(r[-1] == 0 for r in rows))

    def test_valley_archive_earth_strip_is_one_opaque_part(self) -> None:
        res = convert_cached("valley", "track")
        self.assertTrue(res.ok, res.error)
        names = set(res.glbs)
        self.assertIn("Submesh_16_stktex_generic_earth_a", names)
        self.assertNotIn("Submesh_16_stktex_generic_earth_a_cut", names, "no transparent double-sided earth ribbon")
        earth = next(v for v in res.visuals if v["name"] == "Submesh_16_stktex_generic_earth_a")
        self.assertEqual(earth["attrs"].get("AlphaMode"), 0)


class HolePatchTests(unittest.TestCase):
    def _road_with_hole(self) -> list[dict[str, Any]]:
        """A flat 1 m high road, x -20..20, z -20..20 (STK), with a 4 x 1.6 m hole at x -9..-5, z -135.. (shifted)."""
        chunks = []
        for x in range(-20, 20, 4):
            for z in range(-140, -128, 4):
                if x == -8 and z == -136:
                    continue  # the hole cell (-8..-4, -136..-132) of the road
                v = [x, 1.0, -z, x + 4, 1.0, -z, x + 4, 1.0, -(z + 4), x, 1.0, -(z + 4)]
                chunks.append({"material": "m.jpg", "materialStem": "m", "center": [0.0, 0.0, 0.0], "verts": v,
                               "tris": [1, 2, 3, 1, 3, 4]})
        return chunks

    def test_registered_for_four_paths_only(self) -> None:
        self.assertIn("four-paths", a.ADDON_HOLE_PATCHES)
        self.assertEqual(a.hole_patch_chunks("valley", []), [])

    def test_patch_fills_the_hole_flush_with_the_road(self) -> None:
        road = self._road_with_hole()
        spec = {"material": "marsroad_green.jpg", "x": (-8.0, -4.0), "z": (-136.0, -132.0)}
        saved = dict(a.ADDON_HOLE_PATCHES)
        a.ADDON_HOLE_PATCHES["probe-road"] = [spec]
        try:
            patch = a.hole_patch_chunks("probe-road", road)
        finally:
            a.ADDON_HOLE_PATCHES.clear()
            a.ADDON_HOLE_PATCHES.update(saved)
        self.assertEqual(len(patch), 1)
        self.assertIsNone(highest_floor_under(road, -6.0, 134.0), "the road really has a hole there (z is the chunk-space sign)")
        floor = highest_floor_under(road + patch, -6.0, 134.0)
        self.assertIsNotNone(floor)
        self.assertAlmostEqual(floor, 1.0, delta=0.05)
        self.assertLess(flatness(patch[0]), 0.2)

    def test_four_paths_archive_road_is_continuous_along_the_driveline(self) -> None:
        res = convert_cached("four-paths", "track")
        self.assertTrue(res.ok, res.error)
        probe = a.surface_probe(res.collision_chunks)
        for z in (-133.6, -134.2, -134.8, -135.4):
            for x in (-10.5, -9.0, -8.0, -7.0):
                floor = probe(x, 6.0, z)
                self.assertIsNotNone(floor, (x, z))
                self.assertGreater(floor, 0.9, f"road, not the void below, at ({x}, {z})")


# --- quiet-breeze ------------------------------------------------------------------------------------------------


LAP = {"id": 0, "kind": "lap", "otherIds": [1, 2, 3], "sameGroup": [0],
       "p1": {"x": 15.405, "y": 0.0089, "z": 7.039}, "p2": {"x": 15.405, "y": 0.0089, "z": -7.791}}


def point_inside_convex_chunk(chunk: dict[str, Any], p: tuple[float, float, float]) -> bool:
    """True when `p` (chunk space) is strictly inside the convex hull of a whole-hull chunk (all face planes)."""
    cx, cy, cz = (float(c) for c in chunk["center"])
    v, t = chunk["verts"], chunk["tris"]
    pts = [(cx + v[i], cy + v[i + 1], cz + v[i + 2]) for i in range(0, len(v), 3)]
    if not (min(q[0] for q in pts) < p[0] < max(q[0] for q in pts)):
        return False
    if not (min(q[1] for q in pts) < p[1] < max(q[1] for q in pts)):
        return False
    if not (min(q[2] for q in pts) < p[2] < max(q[2] for q in pts)):
        return False
    ref = tuple(sum(q[k] for q in pts) / len(pts) for k in range(3))
    for k in range(0, len(t), 3):
        a_, b_, c_ = (pts[t[k + m] - 1] for m in range(3))
        u = [b_[m] - a_[m] for m in range(3)]
        w = [c_[m] - a_[m] for m in range(3)]
        n = [u[1] * w[2] - u[2] * w[1], u[2] * w[0] - u[0] * w[2], u[0] * w[1] - u[1] * w[0]]
        if sum(n[m] * (ref[m] - a_[m]) for m in range(3)) > 0:
            n = [-c for c in n]
        if sum(n[m] * (p[m] - a_[m]) for m in range(3)) > 1e-6:
            return False
    return True


class QuietBreezeTests(unittest.TestCase):
    def test_lap_line_reach_is_registered(self) -> None:
        self.assertEqual(a.ADDON_LAP_OVER_HEIGHT_M["quiet-breeze"], 14.0)
        self.assertGreater(0.0089 + a.ADDON_LAP_OVER_HEIGHT_M["quiet-breeze"], 10.6, "reaches the shortcut's launch height")

    def test_corridor_prism_cap_is_raised_for_quiet_breeze(self) -> None:
        self.assertGreater(a.ADDON_MAX_CORRIDOR_PRISMS["quiet-breeze"], a.MAX_CORRIDOR_PRISMS)

    def test_icy_left_bend_has_no_solid_hull_at_kart_height_on_the_road(self) -> None:
        """The autopilot wedged at (-33, -20.3, 223): a whole snow-bank hull sat on the outer road at kart height."""
        res = convert_cached("quiet-breeze", "track")
        self.assertTrue(res.ok, res.error)
        # kart-height points on the road (ice surface y ~ -20.6): the wedge and its neighbours on the bend, STK coords
        for x, y, z in ((-33.0, -19.9, 223.0), (-33.0, -19.9, 222.0), (-31.0, -19.9, 222.5), (-35.0, -19.7, 222.5)):
            inside = [
                (k, ch["material"])
                for k, ch in enumerate(res.collision_chunks)
                if point_inside_convex_chunk(ch, (x, y, -z))
            ]
            self.assertEqual(inside, [], f"solid collision at kart height on the road ({x}, {y}, {z})")

    def test_walk_honours_over_height_like_check_manager(self) -> None:
        old, new = (14.9, 7.0, 0.0), (15.9, 7.0, 0.0)  # airborne 7 m over the line
        self.assertFalse(a._walk_crosses(old, new, dict(LAP)), "STK's +4 m window")
        self.assertTrue(a._walk_crosses(old, new, {**LAP, "overHeight": 14.0}))
        ground_old, ground_new = (14.9, 0.5, 2.0), (15.9, 0.5, 2.0)
        self.assertTrue(a._walk_crosses(ground_old, ground_new, {**LAP, "overHeight": 14.0}), "ground laps still count")
        self.assertFalse(a._walk_crosses((14.9, 15.5, 0.0), (15.9, 15.5, 0.0), {**LAP, "overHeight": 14.0}))

    def test_quiet_breeze_archive_lap_line_carries_over_height_only_on_the_lap(self) -> None:
        res = convert_cached("quiet-breeze", "track")
        self.assertTrue(res.ok, res.error)
        checks = res.metadata["trackData"]["checkpoints"]
        lap = next(c for c in checks if c["kind"] == "lap")
        self.assertEqual(lap["overHeight"], 14.0)
        self.assertTrue(all("overHeight" not in c for c in checks if c["kind"] != "lap"), "activate lines keep STK's window")
        # The elevated shortcut (branch quads 288 -> 305) is the route that leaves the ground behind the line.
        branch = next(b for b in res.metadata["trackData"]["drivelineBranches"] if b["fromQuad"] == 288)
        peak = max(p["y"] for p in branch["points"])
        self.assertGreater(peak, lap["p1"]["y"] + 4.0, "the shortcut really is out of STK's +4 m reach")
        self.assertLess(peak, lap["p1"]["y"] + lap["overHeight"], "and inside the exported reach")


if __name__ == "__main__":
    unittest.main()
