# tools/stk2rbx/test_wave13_addon_fixes.py
# SPDX-License-Identifier: GPL-3.0-or-later
"""Wave 13 playtest fixes: circuit-board ribbon hulls, color-road slope caps + rescue step-back, nasty-void start grid and
U-turn hulls, mesa-canyon mid-air rescue. Each root cause is pinned on the converted data (docs/divergences.md,
2026-12-21). The archive tests convert the cached upstream zips (build/wave13_preview/_zips, or the fix work area
build/wave13_fixes/<id>/<id>.zip) into a temp dir and skip when none is cached; nothing is published."""

from __future__ import annotations

import math
import tempfile
import unittest
import xml.etree.ElementTree as ET
from collections import defaultdict
from pathlib import Path
from typing import Any, Optional

from tools.stk2rbx import addon_sync as a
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


def convert(addon_id: str) -> tuple[a.ConversionResult, Path]:
    """The converted add-on and the directory its upstream files were extracted into (converted once per run)."""
    if addon_id not in _CACHE:
        zpath = _zip(addon_id)
        if zpath is None:
            raise unittest.SkipTest(f"{addon_id}.zip is not cached")
        feed = {e.id: e for e in a.parse_online_assets_xml((REPO / "assets" / "online_assets_snapshot.xml").read_text(encoding="utf-8", errors="replace"))}
        if addon_id not in feed:
            raise unittest.SkipTest(f"{addon_id} is not in the feed snapshot")
        work = Path(tempfile.mkdtemp(prefix=f"w13fix_{addon_id}_"))
        res = a.convert_addon_zip(zpath, feed[addon_id], work, REPO)
        _CACHE[addon_id] = (res, next(work.rglob("scene.xml")).parent)
    return _CACHE[addon_id]


def chunk_points(chunk: dict[str, Any]) -> list[tuple[float, float, float]]:
    cx, cy, cz = chunk["center"]
    v = chunk["verts"]
    return [(cx + v[i], cy + v[i + 1], -(cz + v[i + 2])) for i in range(0, len(v), 3)]  # chunk z is -STK z


class TriIndex:
    """Highest triangle surface under a point (x, z) between y_lo and y_hi."""

    CELL = 4.0

    def __init__(self, tris: list[tuple[Any, Any, Any]]) -> None:
        self.tris: list[tuple[Any, Any, Any]] = tris
        self.grid: dict[tuple[int, int], list[int]] = defaultdict(list)
        c = self.CELL
        for i, (p, q, r) in enumerate(tris):
            for gx in range(int(min(p[0], q[0], r[0]) // c), int(max(p[0], q[0], r[0]) // c) + 1):
                for gz in range(int(min(p[2], q[2], r[2]) // c), int(max(p[2], q[2], r[2]) // c) + 1):
                    self.grid[(gx, gz)].append(i)

    def top(self, x: float, z: float, y_lo: float, y_hi: float) -> Optional[float]:
        best = None
        for i in self.grid.get((int(x // self.CELL), int(z // self.CELL)), ()):
            p0, p1, p2 = self.tris[i]
            d = (p1[0] - p0[0]) * (p2[2] - p0[2]) - (p1[2] - p0[2]) * (p2[0] - p0[0])
            if abs(d) < 1e-12:
                continue
            u = ((x - p0[0]) * (p2[2] - p0[2]) - (z - p0[2]) * (p2[0] - p0[0])) / d
            v = ((p1[0] - p0[0]) * (z - p0[2]) - (p1[2] - p0[2]) * (x - p0[0])) / d
            if u >= -1e-6 and v >= -1e-6 and u + v <= 1 + 1e-6:
                y = p0[1] + u * (p1[1] - p0[1]) + v * (p2[1] - p0[1])
                if y_lo <= y <= y_hi and (best is None or y > best):
                    best = y
        return best


def source_tris(root: Path, texture: str) -> list[tuple[Any, Any, Any]]:
    scene = ET.fromstring(a.repair_xml((root / "scene.xml").read_bytes())[0])
    mesh = read_spm_mesh(root / scene.find("track").get("model"))
    out = []
    for s in mesh.submeshes:
        if (s.texture_1 or "").lower() == texture:
            for i in range(0, len(s.indices_stk), 3):
                out.append(tuple(s.positions_stk[j] for j in s.indices_stk[i : i + 3]))
    return out


def collision_tris(res: a.ConversionResult, material: str) -> list[tuple[Any, Any, Any]]:
    out = []
    for c in res.collision_chunks:
        if str(c["material"]).lower() != material:
            continue
        pts = chunk_points(c)
        t = c["tris"]
        out.extend(tuple(pts[k - 1] for k in t[i : i + 3]) for i in range(0, len(t), 3))
    return out


def worst_excess(res: a.ConversionResult, root: Path, material: str, box: tuple[float, float, float, float], step: float) -> float:
    """Highest the converted collision stands above the source mesh of `material` inside box (x0, x1, z0, z1)."""
    src, col = TriIndex(source_tris(root, material)), TriIndex(collision_tris(res, material))
    worst, x = 0.0, box[0]
    while x < box[1]:
        z = box[2]
        while z < box[3]:
            s = src.top(x, z, -1e9, 1e9)
            if s is not None:
                c = col.top(x, z, s - 1.0, s + 1.0)
                if c is not None:
                    worst = max(worst, c - s)
            z += step
        x += step
    return worst


class CircuitBoardTests(unittest.TestCase):
    def test_ribbon_and_board_chunks_are_exact_prisms(self) -> None:
        """Whole-chunk hulls of the ribbon stood 0.3 to 4 m over its surface at the board junctions, under the board and at
        the exit before the finish (hullscan: 100% of quads 68-75, 85-113). STK collides with the triangles."""
        rule = a.ADDON_PRISM_COLLISION.get("circuit-board")
        self.assertIsNotNone(rule)
        self.assertTrue(rule("ribbon.jpg", {"hasGravity": True}))
        self.assertTrue(rule("pcp_main.jpg", {"hasGravity": True}))
        self.assertFalse(rule("capacitors.jpg", {}))
        self.assertEqual(a.ADDON_PRISM_ROAD_UPRIGHT_DEPTH["circuit-board"], 0.02)
        res, _ = convert("circuit-board")
        ribbon = [c for c in res.collision_chunks if c["material"] == "ribbon.jpg"]
        self.assertGreater(len(ribbon), 400)  # 135 whole chunks before the split
        self.assertLessEqual(max(len(c["verts"]) // 3 for c in ribbon), 24)  # a hull of a bent band had 100+ vertices

    def test_finish_exit_ribbon_has_no_ridge(self) -> None:
        res, root = convert("circuit-board")
        self.assertLessEqual(worst_excess(res, root, "ribbon.jpg", (57.0, 66.0, 60.0, 84.0), 0.2), 0.3)


class ColorRoadTests(unittest.TestCase):
    def test_start_slope_has_no_flat_end_cap_ridges(self) -> None:
        """The 24 degree slope after the lap line (STK x 13..45): flat 12 cm prism end caps stood 3 to 6 cm over the road, so
        has-gravity wheel rays got horizontal normals (kart.cpp:L1632-L1638)."""
        res, root = convert("color-road")
        self.assertTrue(res.ok, res.error)
        self.assertEqual(a.ADDON_PRISM_ROAD_UPRIGHT_DEPTH["color-road"], 0.02)
        self.assertLessEqual(worst_excess(res, root, "road.png", (13.0, 45.0, -9.0, 5.0), 0.2), 0.03)

    def test_rescue_steps_back_like_the_upstream_sector(self) -> None:
        """The slanted zipper brick rescued the kart 1.3 m before its lip at standstill, then again (track_sector.cpp:L144-L159)."""
        self.assertIn("color-road", a.ADDON_RESCUE_STEPS_BACK)
        res, _ = convert("color-road")
        self.assertTrue(res.metadata["trackData"]["rescueStepsBack"])


class NastyVoidTests(unittest.TestCase):
    SERVER_GRID_LATERAL_M = 2.4  # GreyboxKartServer.gridOffsetPos / modeGridPos: slot 0 +- 2.4 m
    KART_HALF_WIDTH_M = 0.65

    def test_start_slot_zero_is_on_the_centre_line(self) -> None:
        """STK slot 0 of a 4-per-row grid is 2.25 m left of centre (drive_graph.cpp:L422-L424); the server adds +-2.4 m, so
        the outer column stood 4.65 m from the middle of an 8 m road, a wheel off the dish and onto the rail."""
        res, _ = convert("nasty-void")
        td = res.metadata["trackData"]
        s0 = td["startTransforms"][0]
        near = min(td["drivelineQuadCenters"], key=lambda c: math.hypot(c["x"] - s0["pos"]["x"], c["z"] - s0["pos"]["z"]))
        right = (math.cos(s0["yawRad"]), -math.sin(s0["yawRad"]))
        lateral = (s0["pos"]["x"] - near["x"]) * right[0] + (s0["pos"]["z"] - near["z"]) * right[1]
        self.assertLess(abs(lateral) + self.SERVER_GRID_LATERAL_M + self.KART_HALF_WIDTH_M, 4.0)

    def test_u_turn_road_is_prisms(self) -> None:
        """Hulls of the banked U-turn's 20 m asphalt chunks stood up to 2.1 m over the road."""
        res, _ = convert("nasty-void")
        big = [
            c for c in res.collision_chunks
            if c["material"] == "asphalt.png"
            and -175 <= c["center"][0] <= -125
            and 155 <= c["center"][2] <= 222
            and max(c["verts"][0::3]) - min(c["verts"][0::3]) > 10
        ]
        self.assertEqual(big, [])


class MesaCanyonTests(unittest.TestCase):
    def test_mid_air_rescue_waits_for_the_reset_floor(self) -> None:
        """Native rescues a falling kart only with no floor below it or on a reset material under the wheels
        (kart.cpp:L1696-L1713); OpenKart's EdgeRescue fired over the 24 m shortcut gap's reset floors."""
        self.assertIn("mesa-canyon", a.ADDON_EDGE_RESCUE_DEFERS_TO_RESET)
        res, _ = convert("mesa-canyon")
        self.assertTrue(res.metadata["trackData"]["edgeRescueDefersToReset"])
        other, _ = convert("circuit-board")
        self.assertNotIn("edgeRescueDefersToReset", other.metadata["trackData"])


if __name__ == "__main__":
    unittest.main()
