# tools/stk2rbx/test_valley_zipper_cave.py
# SPDX-License-Identifier: GPL-3.0-or-later
"""Regression tests for valley's floor zippers (`zipper_jungle.png`) and its shortcut cave.

Two converter faults hid in valley's prism table (`addon_sync.ADDON_PRISM_COLLISION["valley"]`):

* its earth strip is wound face-down in places, and prisms went 0.1 UP from such a face, over the zipper pads that sit
  2 cm above the earth (4 of the 6 pads, and the whole dirt road, stood 0.1 above STK's surface);
* the table spelled the rock texture `stktex_generic_rockA.png`, but chunk materials are compared lower-case, so the rock
  was never split: whole 17 x 4 x 21 m hulls filled the mouth of the shortcut cave (x 63..76, z -86..-95).

The synthetic tests run anywhere. The `*_archive` ones convert the real upstream zip when it is cached under
build/wave10_preview/_zips and skip otherwise.
"""

from __future__ import annotations

import math
import unittest
from typing import Any, Optional

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx.test_wave10_map_fixes import convert_cached, highest_floor_under
from tools.stk2rbx.track_emit import _raycast_down_stk

Vec = tuple[float, float, float]


def flat_quad(material: str, y: float, face_down: bool, size: float = 4.0) -> dict[str, Any]:
    """A flat square at height `y` over x, z in -size..size, wound to face up or down."""
    verts = [-size, y, -size, size, y, -size, size, y, size, -size, y, size]
    tris = [1, 3, 2, 1, 4, 3] if face_down else [1, 2, 3, 1, 3, 4]
    return {"material": material, "materialStem": "m", "center": [0.0, 0.0, 0.0], "verts": verts, "tris": tris}


def stk_triangles(chunks: list[dict[str, Any]]) -> list[tuple[Vec, Vec, Vec, str]]:
    out = []
    for ch in chunks:
        cx, cy, cz = ch["center"]
        v, t = ch["verts"], ch["tris"]
        pts = [(cx + v[i], cy + v[i + 1], -(cz + v[i + 2])) for i in range(0, len(v), 3)]  # chunk z is -STK z
        out += [(pts[t[k] - 1], pts[t[k + 1] - 1], pts[t[k + 2] - 1], str(ch["material"])) for k in range(0, len(t), 3)]
    return out


def inside_convex(chunk: dict[str, Any], p: Vec) -> bool:
    """Is the STK-space point `p` inside the closed convex chunk (a prism or a hull)?"""
    cx, cy, cz = chunk["center"]
    v, t = chunk["verts"], chunk["tris"]
    pts = [(cx + v[i], cy + v[i + 1], -(cz + v[i + 2])) for i in range(0, len(v), 3)]
    cen = tuple(sum(q[k] for q in pts) / len(pts) for k in range(3))
    for k in range(0, len(t), 3):
        pa, pb, pc = pts[t[k] - 1], pts[t[k + 1] - 1], pts[t[k + 2] - 1]
        e1 = [pb[i] - pa[i] for i in range(3)]
        e2 = [pc[i] - pa[i] for i in range(3)]
        n = [e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0]]
        length = math.sqrt(sum(c * c for c in n))
        if length < 1e-9:
            continue
        n = [c / length for c in n]
        d = sum(n[i] * pa[i] for i in range(3))
        if sum(n[i] * cen[i] for i in range(3)) - d > 0:  # orient outwards
            n, d = [-c for c in n], -d
        if sum(n[i] * p[i] for i in range(3)) - d > 1e-6:
            return False
    return True


def chunk_bounds(chunk: dict[str, Any]) -> tuple[Vec, Vec]:
    cx, cy, cz = chunk["center"]
    v = chunk["verts"]
    xs = [cx + v[i] for i in range(0, len(v), 3)]
    ys = [cy + v[i + 1] for i in range(0, len(v), 3)]
    zs = [-(cz + v[i + 2]) for i in range(0, len(v), 3)]
    return (min(xs), min(ys), min(zs)), (max(xs), max(ys), max(zs))


class ValleyPrismTableTests(unittest.TestCase):
    def test_material_keys_are_lower_case(self) -> None:
        """`split_curved_collision` compares `material.lower()`: a key with a capital letter can never match."""
        for key in a.VALLEY_PRISM_MATERIALS:
            self.assertEqual(key, key.lower(), key)

    def test_rock_is_split_into_prisms(self) -> None:
        valley = a.ADDON_PRISM_COLLISION["valley"]
        self.assertTrue(valley("stktex_generic_rocka.png", {}), "the rock the cave mouth is made of")
        self.assertTrue(valley("stk_road_dirt.jpg", {}))
        self.assertTrue(valley("stktex_generic_earth_a.png", {}))
        self.assertFalse(valley("grass2.jpg", {}), "terrain keeps whole chunks")
        # The caller lower-cases the chunk's material, exactly as in `split_curved_collision`.
        chunk = flat_quad("stktex_generic_rockA.png", 0.0, face_down=False)
        out = a.split_curved_collision("valley", [chunk, dict(chunk)], {})
        self.assertTrue(all(c is not chunk for c in out), "the rock chunk was replaced by prisms")

    def test_prisms_never_stand_above_a_downward_wound_face(self) -> None:
        """A face wound downwards must not push its prism up over a zipper pad lying 2 cm above it."""
        self.assertIn("valley", a.ADDON_PRISM_EXTRUDE_DOWN)
        for face_down in (False, True):
            with self.subTest(face_down=face_down):
                earth = flat_quad("stktex_generic_earth_a.png", 0.0, face_down)
                out = a.split_curved_collision("valley", [earth], {})
                top = highest_floor_under(out, 0.0, 0.0, y_from=2.0)
                self.assertIsNotNone(top)
                self.assertLess(top, 0.01, "the collision surface is the source face")


def tris_in_box(tris: list[tuple[Vec, Vec, Vec, str]], lo: Vec, hi: Vec, pad: float) -> list[tuple[Vec, Vec, Vec, str]]:
    """The triangles whose x/z extent reaches the box `lo`..`hi` grown by `pad` (what a downward ray there can meet)."""
    return [
        t for t in tris
        if max(p[0] for p in t[:3]) >= lo[0] - pad and min(p[0] for p in t[:3]) <= hi[0] + pad
        and max(p[2] for p in t[:3]) >= lo[2] - pad and min(p[2] for p in t[:3]) <= hi[2] + pad
    ]


def pad_exposure(all_tris: list[tuple[Vec, Vec, Vec, str]], chunk: dict[str, Any], grid: int = 12) -> float:
    """Fraction of the zipper pad's footprint whose highest collision surface is the zipper itself."""
    own = stk_triangles([chunk])
    lo, hi = chunk_bounds(chunk)
    tris = tris_in_box(all_tris, lo, hi, 0.5)
    top = hi[1]
    seen = exposed = 0
    for i in range(grid):
        for j in range(grid):
            x = lo[0] + (hi[0] - lo[0]) * (i + 0.5) / grid
            z = lo[2] + (hi[2] - lo[2]) * (j + 0.5) / grid
            if _raycast_down_stk(x, top + 0.9, z, own) is None:
                continue
            hit = _raycast_down_stk(x, top + 0.9, z, tris)
            seen += 1
            exposed += 1 if hit is not None and hit[1] == chunk["material"] else 0
    return exposed / seen if seen else 1.0


class ValleyArchiveTests(unittest.TestCase):
    _res: Optional[a.ConversionResult] = None

    @classmethod
    def setUpClass(cls) -> None:
        cls._res = convert_cached("valley", "track")  # skips the class when the zip is not cached

    def test_converts_cleanly(self) -> None:
        assert self._res is not None
        self.assertTrue(self._res.ok, self._res.error)

    def test_every_zipper_pad_is_the_surface_a_wheel_ray_meets(self) -> None:
        """Before: 4 of 6 pads sat under 0.08 to 0.65 of earth/road, so driving over them fired only sometimes."""
        assert self._res is not None
        pads = [c for c in self._res.collision_chunks if c["material"] == "zipper_jungle.png"]
        self.assertEqual(len(pads), 8, "6 pads, two of them split in two")
        all_tris = stk_triangles(self._res.collision_chunks)
        exposure = [pad_exposure(all_tris, c) for c in pads]
        # The upstream mesh itself covers part of two pads' edges with rock (6 to 8%) and one pad with road (32%): the
        # export must not cover more than that (before the fix 34.8% of the exposed footprint was reachable).
        self.assertGreaterEqual(min(exposure), 0.6, exposure)
        self.assertGreaterEqual(sum(1 for e in exposure if e >= 0.9), 7, exposure)

    def test_dirt_road_sits_on_the_source_surface(self) -> None:
        """The road was exported 0.1 above its triangles (face-down winding extruded upwards)."""
        assert self._res is not None
        quads = self._res.metadata["trackData"]["drivelineQuadCenters"][:200]
        tris = stk_triangles([c for c in self._res.collision_chunks if c["material"] == "stk_road_dirt.jpg"])
        high = 0
        for q in quads:
            near = tris_in_box(tris, (q["x"], 0.0, q["z"]), (q["x"], 0.0, q["z"]), 0.5)
            hit = _raycast_down_stk(q["x"], q["y"] + 1.0, q["z"], near)
            if hit is not None and hit[0] - q["y"] > 0.08:
                high += 1
        self.assertLess(high, 6, "road surface within 8 cm of the driveline on nearly every quad")

    def test_shortcut_cave_mouth_has_no_solid_at_kart_height(self) -> None:
        """Whole rock hulls stood across x 62.7..63.4, z -90..-92.5: a kart hit them and bounced back at 6 m/s."""
        assert self._res is not None
        chunks = self._res.collision_chunks
        tris = tris_in_box(stk_triangles(chunks), (63.0, 0.0, -94.5), (80.0, 0.0, -86.0), 1.0)
        nearby = [(c, chunk_bounds(c)) for c in chunks
                  if chunk_bounds(c)[0][0] < 82 and chunk_bounds(c)[1][0] > 56
                  and chunk_bounds(c)[0][2] < -84 and chunk_bounds(c)[1][2] > -97]
        blocked = []
        for xi in range(0, 18):
            x = 63.0 + xi
            for zi in range(0, 18):
                z = -94.5 + zi * 0.5
                floor = _raycast_down_stk(x, 10.0, z, tris)
                if floor is None or not 5.0 < floor[0] < 7.6:
                    continue
                for h in (0.35, 0.6, 0.9):
                    p = (x, floor[0] + h, z)
                    for c, (lo, hi) in nearby:
                        if lo[0] <= p[0] <= hi[0] and lo[1] <= p[1] <= hi[1] and lo[2] <= p[2] <= hi[2]:
                            if inside_convex(c, p):
                                blocked.append((x, z, h, c["material"]))
        self.assertEqual(blocked, [], "the opening is solid at kart height at these points")

    def test_cave_rock_is_exact_prisms(self) -> None:
        assert self._res is not None
        rock = [c for c in self._res.collision_chunks if c["material"] == "stktex_generic_rockA.png"]
        self.assertGreater(len(rock), 8000, "split into patches (was 3,345 whole chunks)")


if __name__ == "__main__":
    unittest.main()
