# tools/stk2rbx/test_wave13_icy_maze_pucks.py
# SPDX-License-Identifier: GPL-3.0-or-later
"""icy-racing-maze: the converter hands the runtime five hockey-puck movables and a closed invisible_wall shell.

Native STK collides each `cylinderY` puck with the track mesh, `physics-only` invisible_wall.spm included
(physical_object.cpp:L327-L333, track.cpp:L882-L903). The pass-through was a runtime gap (the movable step had no
horizontal collision, tests/MovablePuckWalls.spec.luau); these tests pin the data the runtime fix relies on.
Skips when the dry-run zip is not cached under build/wave13_preview/_zips.
"""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path

from tools.stk2rbx import addon_sync as a

REPO = Path(__file__).resolve().parents[2]
ZIP = REPO / "build" / "wave13_preview" / "_zips" / "icy-racing-maze.zip"


def convert() -> a.ConversionResult:
    if not ZIP.is_file():
        raise unittest.SkipTest("icy-racing-maze.zip is not in the wave 13 prep cache")
    snap = (REPO / "assets" / "online_assets_snapshot.xml").read_text(encoding="utf-8", errors="replace")
    feed = {e.id: e for e in a.parse_online_assets_xml(snap)}
    if "icy-racing-maze" not in feed:
        raise unittest.SkipTest("icy-racing-maze is not in the add-on feed snapshot")
    return a.convert_addon_zip(ZIP, feed["icy-racing-maze"], Path(tempfile.mkdtemp(prefix="irm_")), REPO)


class IcyRacingMazePuckTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.res = convert()
        cls.td = cls.res.metadata["trackData"]

    def test_five_cylinder_pucks_keep_the_scene_physics(self) -> None:
        pucks = [o for o in self.td["trackObjects"] if o["kind"] == "movable"]
        self.assertEqual(len(pucks), 5)
        for o in pucks:
            self.assertEqual(o["shape"], "cylinder", o["id"])  # scene.xml:L9-L18 cylinderY
            self.assertAlmostEqual(o["half"][0], 0.89375, places=3)  # puck.spm extend.x / 2 (btCylinderShape radius)
            self.assertEqual(o["mass"], 1000.0)
            self.assertEqual(o["friction"], -0.5)  # negative on purpose: the runtime must not turn it into drag
            self.assertEqual(o["restitution"], 0.6)
            self.assertEqual(o["resetWhenBelow"], -15.0)

    def test_no_conversion_warning_hides_a_dropped_wall(self) -> None:
        self.assertFalse([w for w in self.res.warnings if "invisible_wall" in w], self.res.warnings)

    def test_invisible_wall_is_a_closed_collision_shell_around_the_rink(self) -> None:
        """invisible_wall.spm is a zero-thickness octagon (x +-46, z +-39.97 x 1.61, y -5.70..4.21 at y 5.56).

        Its triangles must reach the collision chunks (physics-only keeps collision, drops the visual) on both x faces
        and both z ends, from the floor up to 9.77 m, so a horizontal ray from inside the rink always hits it.
        """
        faces = {"+x": [], "-x": [], "+z": [], "-z": []}
        for c in self.res.collision_chunks:
            if c["material"] != "untextured":
                continue
            cx, cy, cz = c["center"]
            v = c["verts"]
            pts = [(cx + v[i], cy + v[i + 1], -(cz + v[i + 2])) for i in range(0, len(v), 3)]
            for k in range(0, len(c["tris"]), 3):
                tri = [pts[c["tris"][k + j] - 1] for j in range(3)]
                if all(abs(p[0] - 45.99) < 0.02 for p in tri):
                    faces["+x"].append(tri)
                elif all(abs(p[0] + 46.01) < 0.02 for p in tri):
                    faces["-x"].append(tri)
                elif all(abs(p[2] - 64.35) < 0.05 for p in tri):
                    faces["+z"].append(tri)
                elif all(abs(p[2] + 64.35) < 0.05 for p in tri):
                    faces["-z"].append(tri)
        for name, tris in faces.items():
            self.assertTrue(tris, f"no wall triangles on the {name} face")
            top = max(p[1] for t in tris for p in t)
            low = min(p[1] for t in tris for p in t)
            self.assertGreaterEqual(top, 9.7, name)
            self.assertLessEqual(low, -0.1, name)


if __name__ == "__main__":
    unittest.main()
