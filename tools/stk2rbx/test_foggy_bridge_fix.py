# tools/stk2rbx/test_foggy_bridge_fix.py
# SPDX-License-Identifier: GPL-3.0-or-later
"""Regression tests for the foggy-bridge bottom-loop shortcut (alt2, C3_q142) rock hull fix.

Root cause (docs/divergences.md, 2026-12-21):
1. `split_curved_collision` only received main-loop `drivelineQuadCenters`, omitting `drivelineBranches`,
   so `ColChunk_2897_stk_generic_rock_b` (raw chunk 2317) on shortcut `alt2` (`q140 -> q142 -> q143`)
   stayed unsplit and bridged across the left and center lanes with a vertical wall normal `(0.43, 0.00, -0.90)`.
2. Including branches hit `MAX_CORRIDOR_PRISMS = 1500` on `foggy-bridge`, truncating 7 trailing chunks.
3. The cliff faces under the 29-degree checkered lip are wound inward (`-Z`), so 0.12-stud prisms poked
   6.4 cm proud through the ramp; `ADDON_PRISM_UPRIGHT_DEPTH["foggy-bridge"] = 0.02` sinks them below the lip.
"""

from __future__ import annotations

import math
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Optional

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx.collision_prisms import UPRIGHT_SINK_PER_DEPTH, convex_prisms
from tools.stk2rbx.kart_emit import read_spm_mesh

REPO = Path(__file__).resolve().parents[2]
_CACHE: dict[str, tuple[a.ConversionResult, Path]] = {}


def _zip(addon_id: str) -> Optional[Path]:
    for p in (
        REPO / "build" / "wave13_preview" / "_zips" / f"{addon_id}.zip",
        REPO / "build" / "wave13_fixes" / addon_id / f"{addon_id}.zip",
    ):
        if p.is_file():
            return p
    return None


def _convert(addon_id: str) -> tuple[a.ConversionResult, Path]:
    if addon_id not in _CACHE:
        zpath = _zip(addon_id)
        if zpath is None:
            raise unittest.SkipTest(f"{addon_id}.zip is not cached")
        feed = {
            e.id: e
            for e in a.parse_online_assets_xml(
                (REPO / "assets" / "online_assets_snapshot.xml").read_text(encoding="utf-8", errors="replace")
            )
        }
        if addon_id not in feed:
            raise unittest.SkipTest(f"{addon_id} is not in the feed snapshot")
        work = Path(tempfile.mkdtemp(prefix=f"foggy_fix_{addon_id}_"))
        res = a.convert_addon_zip(zpath, feed[addon_id], work, REPO)
        _CACHE[addon_id] = (res, next(work.rglob("scene.xml")).parent)
    return _CACHE[addon_id]


def _chunk_tris_stk(chunks: list[dict[str, Any]]) -> list[tuple[tuple[float, float, float], tuple[float, float, float], tuple[float, float, float], tuple[float, float, float], str]]:
    """Return `(p0, p1, p2, unit_normal, mat_lower)` in STK coordinates for every triangle in `chunks`."""
    out = []
    for ch in chunks:
        cx, cy, cz = ch["center"]
        v = ch["verts"]
        t = ch["tris"]
        pts = [(cx + v[i], cy + v[i + 1], -(cz + v[i + 2])) for i in range(0, len(v), 3)]
        mat = str(ch.get("material", "")).lower()
        for k in range(0, len(t), 3):
            p0, p1, p2 = pts[t[k] - 1], pts[t[k + 1] - 1], pts[t[k + 2] - 1]
            ux, uy, uz = p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2]
            vx, vy, vz = p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2]
            nx, ny, nz = uy * vz - uz * vy, uz * vx - ux * vz, ux * vy - uy * vx
            ln = math.sqrt(nx * nx + ny * ny + nz * nz)
            if ln > 1e-9:
                out.append((p0, p1, p2, (nx / ln, ny / ln, nz / ln), mat))
    return out


def _ray_tri_intersect(
    orig: tuple[float, float, float],
    direction: tuple[float, float, float],
    p0: tuple[float, float, float],
    p1: tuple[float, float, float],
    p2: tuple[float, float, float],
) -> Optional[float]:
    """Two-sided Moller-Trumbore ray-triangle intersection returning distance `t >= 0` or None."""
    e1 = (p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2])
    e2 = (p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2])
    h = (
        direction[1] * e2[2] - direction[2] * e2[1],
        direction[2] * e2[0] - direction[0] * e2[2],
        direction[0] * e2[1] - direction[1] * e2[0],
    )
    det = e1[0] * h[0] + e1[1] * h[1] + e1[2] * h[2]
    if abs(det) < 1e-9:
        return None
    inv = 1.0 / det
    s = (orig[0] - p0[0], orig[1] - p0[1], orig[2] - p0[2])
    u = inv * (s[0] * h[0] + s[1] * h[1] + s[2] * h[2])
    if u < -1e-6 or u > 1.0 + 1e-6:
        return None
    q = (
        s[1] * e1[2] - s[2] * e1[1],
        s[2] * e1[0] - s[0] * e1[2],
        s[0] * e1[1] - s[1] * e1[0],
    )
    v = inv * (direction[0] * q[0] + direction[1] * q[1] + direction[2] * q[2])
    if v < -1e-6 or u + v > 1.0 + 1e-6:
        return None
    t = inv * (e2[0] * q[0] + e2[1] * q[1] + e2[2] * q[2])
    return t if t >= 0.0 else None


def _raycast_tris(
    orig: tuple[float, float, float],
    direction: tuple[float, float, float],
    max_dist: float,
    tris: list[Any],
) -> Optional[tuple[float, tuple[float, float, float], str]]:
    """Closest two-sided hit `(dist, normal_facing_ray, mat)` within `max_dist`."""
    best: Optional[tuple[float, tuple[float, float, float], str]] = None
    for p0, p1, p2, n, mat in tris:
        t = _ray_tri_intersect(orig, direction, p0, p1, p2)
        if t is not None and t <= max_dist and (best is None or t < best[0]):
            dot = n[0] * direction[0] + n[1] * direction[1] + n[2] * direction[2]
            nf = (-n[0], -n[1], -n[2]) if dot > 0 else n
            best = (t, nf, mat)
    return best


class SyntheticBranchAndPrismTests(unittest.TestCase):
    def test_branch_corridor_splits_concave_rock_chunk(self) -> None:
        """A concave rock chunk straddling a `driveline_branches` shortcut must be split even when main loop is far away."""
        # Concave U-shaped rock bracket around Roblox (x=0, y=0..4, z=0), spanning x in [-6, 6], z in [-5, 5].
        verts_world = [
            (-6.0, 0.0, -5.0),
            (-6.0, 3.0, -5.0),
            (-6.0, 0.0, 5.0),
            (-6.0, 3.0, 5.0),
            (6.0, 0.0, 5.0),
            (6.0, 3.0, 5.0),
            (6.0, 0.0, -5.0),
            (6.0, 3.0, -5.0),
        ]
        # Left wall + back wall + right wall (4 verts/wall, open front).
        tris = [1, 2, 3, 2, 4, 3, 3, 4, 5, 4, 6, 5, 5, 6, 7, 6, 8, 7]
        chunk = {
            "material": "stk_generic_rock_b.png",
            "materialStem": "stk_generic_rock_b",
            "center": [0.0, 0.0, 0.0],
            "verts": [c for p in verts_world for c in p],
            "tris": tris,
        }
        main_far = [{"x": 200.0, "y": 0.0, "z": 200.0}]
        branches = [{"points": [{"x": 0.0, "y": 0.0, "z": 0.0}]}]

        unsplit = a.split_curved_collision("foggy-bridge", [chunk], {}, main_far, ())
        self.assertEqual(len(unsplit), 1, "control: without branches the chunk stays whole")

        split = a.split_curved_collision("foggy-bridge", [chunk], {}, main_far, branches)
        self.assertEqual(len(split), 3, "three flat walls must become three separate convex prisms")

    def test_foggy_bridge_upright_depth_sinks_inward_cliff_prism(self) -> None:
        """Upright cliff faces on foggy-bridge get depth=0.02 and sink 0.035 m so they cannot poke through a ramp lip."""
        self.assertEqual(a.ADDON_PRISM_UPRIGHT_DEPTH["foggy-bridge"], 0.02)
        self.assertGreaterEqual(a.ADDON_MAX_CORRIDOR_PRISMS["foggy-bridge"], 2500)
        # Vertical quad at z=0 spanning x=[0,4], y=[0,3], wound so normal faces -Z.
        wall = {
            "material": "stk_generic_rock_b.png",
            "materialStem": "stk_generic_rock_b",
            "center": [0.0, 0.0, 0.0],
            "verts": [0.0, 0.0, 0.0, 0.0, 3.0, 0.0, 4.0, 3.0, 0.0, 4.0, 0.0, 0.0],
            "tris": [1, 2, 3, 1, 3, 4],
        }
        default_prisms = convex_prisms(wall)
        thin_prisms = a.split_curved_collision(
            "foggy-bridge", [wall], {"stk_generic_rock_b.png": {}}, [{"x": 2.0, "y": 1.0, "z": 0.0}], ()
        )
        # Force via ADDON_PRISM_UPRIGHT_DEPTH using convex_prisms comparison directly.
        expected_thin = convex_prisms(wall, upright_depth=0.02)
        self.assertEqual(len(thin_prisms), 1)
        self.assertEqual(len(expected_thin), 1)

        def top_y(ch: dict[str, Any]) -> float:
            return ch["center"][1] + max(ch["verts"][1::3])

        # With default depth (0.12) top stays at 3.0; with upright_depth=0.02 top sinks by 0.02 * UPRIGHT_SINK_PER_DEPTH.
        self.assertAlmostEqual(top_y(default_prisms[0]), 3.0, places=3)
        self.assertAlmostEqual(top_y(expected_thin[0]), 3.0 - 0.02 * UPRIGHT_SINK_PER_DEPTH, places=3)

    def test_material_key_tables_are_strictly_lowercase(self) -> None:
        """Guard against valley-style material-name casing mismatches in converter lookup tables."""
        for name in a.VALLEY_PRISM_MATERIALS:
            self.assertEqual(name, name.lower(), f"VALLEY_PRISM_MATERIALS: {name}")
        for addon_id, mats in a.ADDON_UP_FACING_ONLY.items():
            for m in mats:
                self.assertEqual(m, m.lower(), f"ADDON_UP_FACING_ONLY[{addon_id}]: {m}")
        for addon_id, mats in a.ADDON_GROUND_APRONS.items():
            for m in mats:
                self.assertEqual(m, m.lower(), f"ADDON_GROUND_APRONS[{addon_id}]: {m}")
        for addon_id, table in a.ADDON_TEXTURE_REPLACEMENTS.items():
            for m in table:
                self.assertEqual(m, m.lower(), f"ADDON_TEXTURE_REPLACEMENTS[{addon_id}]: {m}")
        for m in a.UNGRANTED_STOCK_SUBSTITUTES:
            self.assertEqual(m, m.lower(), f"UNGRANTED_STOCK_SUBSTITUTES: {m}")


class FoggyBridgeArchiveTests(unittest.TestCase):
    def test_conversion_splits_bottom_loop_rock_cliff(self) -> None:
        res, _ = _convert("foggy-bridge")
        self.assertTrue(res.ok, res.error)
        self.assertEqual(res.error, "")

        # No concave multi-face rock chunk (>12 tris / >8 verts) may overlap the C3_q142 crest box.
        bad = []
        for idx, ch in enumerate(res.collision_chunks, 1):
            if str(ch.get("material", "")).lower() != "stk_generic_rock_b.png":
                continue
            b = a._chunk_world_bounds(ch)
            if b is None:
                continue
            x0, x1, y0, y1, rz0, rz1 = b
            sz0, sz1 = -rz1, -rz0
            if x1 >= 0.0 and x0 <= 15.0 and y1 >= 91.0 and y0 <= 96.0 and sz1 >= -118.0 and sz0 <= -106.0:
                nt = len(ch["tris"]) // 3
                nv = len(ch["verts"]) // 3
                if nt > 12 or nv > 8:
                    bad.append((idx, nt, nv, (round(x0, 2), round(x1, 2), round(y0, 2), round(y1, 2), round(sz0, 2), round(sz1, 2))))
        self.assertEqual(bad, [], f"unsplit rock chunks remain in C3_q142 crest box: {bad}")

    def test_bottom_loop_crest_lanes_are_clear_and_smooth(self) -> None:
        """Sweep kart-height rays across Left/Center/Right lanes up the dirt ramp and over the C3_q142 checkered crest."""
        res, _ = _convert("foggy-bridge")
        near_chunks = []
        for ch in res.collision_chunks:
            b = a._chunk_world_bounds(ch)
            if b is None:
                continue
            x0, x1, y0, y1, rz0, rz1 = b
            sz0, sz1 = -rz1, -rz0
            if x1 >= -5.0 and x0 <= 25.0 and y1 >= 90.0 and y0 <= 108.0 and sz1 >= -126.0 and sz0 <= -95.0:
                near_chunks.append(ch)
        tris = _chunk_tris_stk(near_chunks)

        # STK direction from q140 (10.5, -120.5) toward q143 (4.5, -102.0).
        sx0, sz0 = 10.5, -120.5
        sx1, sz1 = 4.5, -102.0
        dl = math.hypot(sx1 - sx0, sz1 - sz0)
        fx, fz = (sx1 - sx0) / dl, (sz1 - sz0) / dl
        # Right vector in STK XZ (matches Studio test: rbx_dir=(fx,0,-fz), rbx_right=(fz,0,fx) -> stk_right=(fz, -fx)).
        rx, rz = fz, -fx

        for lane_name, lat in (("LEFT", -2.5), ("CENTER", 0.0), ("RIGHT", 2.0)):
            prev_norm: Optional[tuple[float, float, float]] = None
            zipper_samples = 0
            d = 4.0
            while d <= 10.5 + 1e-6:
                px = sx0 + fx * d + rx * lat
                pz = sz0 + fz * d + rz * lat
                gnd = _raycast_tris((px, 98.0, pz), (0.0, -1.0, 0.0), 12.0, tris)
                if gnd is not None:
                    dist_down, gn, gmat = gnd
                    gy = 98.0 - dist_down
                    if gmat == "stkflag_greencheckborard_a.png":
                        zipper_samples += 1
                    # Never let rock poke above the checkered strip on this lane.
                    if prev_norm is not None and gn[1] > 0.70 and prev_norm[1] > 0.70:
                        dot = gn[0] * prev_norm[0] + gn[1] * prev_norm[1] + gn[2] * prev_norm[2]
                        self.assertGreater(
                            dot,
                            0.90,
                            f"{lane_name} d={d:.2f} normal discontinuity dot={dot:.3f} prev={prev_norm} cur={gn} mat={gmat}",
                        )
                    prev_norm = gn
                    # Kart-height forward rays across chassis bottom..top.
                    for h in (0.25, 0.45, 0.85, 1.25):
                        hit = _raycast_tris((px, gy + h, pz), (fx, 0.0, fz), 0.9, tris)
                        if hit is not None:
                            _, hn, hmat = hit
                            self.assertGreaterEqual(
                                hn[1],
                                0.70,
                                f"{lane_name} d={d:.2f} h={h:.2f} blocked by {hmat} norm={hn} at stk({px:.2f},{gy:.2f},{pz:.2f})",
                            )
                d += 0.25
            self.assertGreaterEqual(zipper_samples, 3, f"{lane_name} missed checkered zipper strip")

    def test_rock_does_not_protrude_above_c3_zipper_strip(self) -> None:
        res, root = _convert("foggy-bridge")
        scene = ET.fromstring(a.repair_xml((root / "scene.xml").read_bytes())[0])
        mesh = read_spm_mesh(root / scene.find("track").get("model"))
        sub_chk = next(s for s in mesh.submeshes if (s.texture_1 or "").lower() == "stkflag_greencheckborard_a.png")
        c3_tris = []
        for i in range(0, len(sub_chk.indices_stk), 3):
            tri = tuple(sub_chk.positions_stk[j] for j in sub_chk.indices_stk[i : i + 3])
            if min(p[2] for p in tri) < -100.0:
                c3_tris.append(tri)
        self.assertEqual(len(c3_tris), 6, "expected 6 triangles on C3_q142 checkered strip")

        rock_chunks = [
            ch
            for ch in res.collision_chunks
            if str(ch.get("material", "")).lower() == "stk_generic_rock_b.png"
            and (b := a._chunk_world_bounds(ch)) is not None
            and b[1] >= 0.0
            and b[0] <= 15.0
            and b[3] >= 91.0
            and b[2] <= 99.0
            and -b[4] >= -122.0
            and -b[5] <= -106.0
        ]
        rock_tris = _chunk_tris_stk(rock_chunks)
        for p0, p1, p2 in c3_tris:
            for u in (0.15, 0.35, 0.55, 0.75):
                for v in (0.15, 0.35, 0.55, 0.75):
                    if u + v > 0.9:
                        continue
                    w = 1.0 - u - v
                    x = u * p0[0] + v * p1[0] + w * p2[0]
                    y = u * p0[1] + v * p1[1] + w * p2[1]
                    z = u * p0[2] + v * p1[2] + w * p2[2]
                    hit = _raycast_tris((x, y + 1.5, z), (0.0, -1.0, 0.0), 3.0, rock_tris)
                    if hit is not None:
                        rock_y = y + 1.5 - hit[0]
                        self.assertLessEqual(
                            rock_y - y,
                            0.02,
                            f"rock protrudes {rock_y - y:.3f} m above C3 zipper at ({x:.2f},{y:.2f},{z:.2f})",
                        )

    def test_all_thirty_zipper_triangles_stay_exposed(self) -> None:
        res, root = _convert("foggy-bridge")
        scene = ET.fromstring(a.repair_xml((root / "scene.xml").read_bytes())[0])
        mesh = read_spm_mesh(root / scene.find("track").get("model"))
        sub_chk = next(s for s in mesh.submeshes if (s.texture_1 or "").lower() == "stkflag_greencheckborard_a.png")
        chk_tris = [tuple(sub_chk.positions_stk[j] for j in sub_chk.indices_stk[i : i + 3]) for i in range(0, len(sub_chk.indices_stk), 3)]
        self.assertEqual(len(chk_tris), 30)

        # Build spatial grid over all collision chunks.
        grid: dict[tuple[int, int], list[Any]] = {}
        cell = 8.0
        for tri in _chunk_tris_stk(res.collision_chunks):
            p0, p1, p2 = tri[0], tri[1], tri[2]
            for gx in range(math.floor(min(p0[0], p1[0], p2[0]) / cell), math.floor(max(p0[0], p1[0], p2[0]) / cell) + 1):
                for gz in range(math.floor(min(p0[2], p1[2], p2[2]) / cell), math.floor(max(p0[2], p1[2], p2[2]) / cell) + 1):
                    grid.setdefault((gx, gz), []).append(tri)

        for ti, (p0, p1, p2) in enumerate(chk_tris):
            hits = 0
            total = 0
            for u in (0.15, 0.35, 0.55, 0.75):
                for v in (0.15, 0.35, 0.55, 0.75):
                    if u + v > 0.9:
                        continue
                    w = 1.0 - u - v
                    x = u * p0[0] + v * p1[0] + w * p2[0]
                    y = u * p0[1] + v * p1[1] + w * p2[1]
                    z = u * p0[2] + v * p1[2] + w * p2[2]
                    hit = _raycast_tris((x, y + 1.5, z), (0.0, -1.0, 0.0), 3.0, grid.get((math.floor(x / cell), math.floor(z / cell)), []))
                    total += 1
                    if hit is not None and hit[2] == "stkflag_greencheckborard_a.png":
                        hits += 1
            self.assertGreaterEqual(hits / total, 0.80, f"zipper tri {ti} only {hits}/{total} exposed")


if __name__ == "__main__":
    unittest.main()
