# SPDX-License-Identifier: GPL-3.0-or-later
"""Regression tests for the conversion fixes that recover add-ons: lap walk, arenas, normals and dependencies."""

from __future__ import annotations

import ast
import dataclasses
import sys
import tempfile
import unittest
from pathlib import Path

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx import track_emit as T
from tools.stk2rbx.kart_emit import RbxSubmeshGeom, rebuild_opposed_normals

PACKAGE = Path(__file__).resolve().parent


def floor(y: float, size: float = 50.0) -> list:
    a_, b, c, d = (-size, y, -size), (-size, y, size), (size, y, size), (size, y, -size)
    return [(a_, b, c, "road"), (a_, c, d, "road")]


class GroundUnderTheDrivelineTest(unittest.TestCase):
    """hello / emule-track / nitro-island-: the highest surface above the quad was a ceiling, 5.8 m over the road."""

    def test_a_ceiling_is_not_the_floor(self) -> None:
        tris = floor(0.0) + floor(5.8)
        self.assertEqual(T.floor_near_stk(0.0, 0.2, 0.0, tris), 0.0)
        p1, p2 = T.snap_lap_line_to_ground([-4.0, 0.2, 0.0], [4.0, 0.2, 0.0], tris)
        self.assertEqual((p1[1], p2[1]), (0.0, 0.0))

    def test_the_floor_below_wins_over_a_nearer_roof(self) -> None:
        self.assertEqual(T.floor_near_stk(0.0, 0.0, 0.0, floor(-4.2) + floor(3.3)), -4.2)  # wet-pipes
        self.assertEqual(T.floor_near_stk(0.0, 0.0, 0.0, floor(3.3)), 3.3)  # road above its quad, nothing below

    def test_top_of_a_road_slab_wins_over_its_underside(self) -> None:
        self.assertEqual(T.floor_near_stk(0.0, -0.4, 0.0, floor(0.0) + floor(-0.5)), 0.0)

    def test_road_far_below_the_quad_is_still_found(self) -> None:
        self.assertEqual(T.floor_near_stk(0.0, 102.08, 0.0, floor(99.9)), 99.9)  # altura-geohatia
        self.assertIsNone(T.floor_near_stk(0.0, 0.0, 0.0, floor(-20.0)))
        self.assertIsNone(T.floor_near_stk(0.0, 0.0, 0.0, []))


class OtherLevelCrossingTest(unittest.TestCase):
    """A route that passes over or under a check line's footprint must not be judged against that line."""

    def test_only_the_crossing_on_the_lines_level_is_judged(self) -> None:
        line = {"id": 0, "kind": "lap", "otherIds": [0], "sameGroup": [0],
                "p1": {"x": -10.0, "y": 0.0, "z": 0.0}, "p2": {"x": 10.0, "y": 0.0, "z": 0.0}}
        # out along y=0, back over the same footprint 20 m higher
        centers = [{"x": 0.0, "y": 0.0, "z": -10.0}, {"x": 0.0, "y": 0.0, "z": 10.0},
                   {"x": 1.0, "y": 20.0, "z": 10.0}, {"x": 1.0, "y": 20.0, "z": -10.0}]

        def probe(x: float, y_from: float, z: float):
            return next((level for level in (20.0, 0.0) if level <= y_from), None)

        data = {"checkpoints": [line], "drivelineQuadCenters": centers}
        self.assertEqual(a.check_line_surface_problems(data, probe), [])
        data["checkpoints"] = [dict(line, p1=dict(line["p1"], y=2.5), p2=dict(line["p2"], y=2.5))]
        self.assertTrue(a.check_line_surface_problems(data, probe), "a line off its own road still fails")


class WalkTouchingTheLineTest(unittest.TestCase):
    """ahhcienda / dry-sand / space-race: a walk sample landed exactly on the lap line and the crossing was lost."""

    def test_a_step_that_stops_on_the_line_counts_as_in_the_runtime(self) -> None:
        line = {"p1": {"x": -5.0, "y": 0.0, "z": 0.0}, "p2": {"x": 5.0, "y": 0.0, "z": 0.0}}
        self.assertTrue(a._walk_crosses((0.0, 0.0, -0.5), (0.0, 0.0, 0.0), line))
        self.assertTrue(a._walk_crosses((0.0, 0.0, 0.0), (0.0, 0.0, 0.5), line))
        self.assertTrue(a._walk_crosses((0.0, 0.0, -0.5), (0.0, 0.0, 0.5), line))
        self.assertFalse(a._walk_crosses((6.0, 0.0, -0.5), (6.0, 0.0, 0.0), line), "past the line's end")
        self.assertFalse(a._walk_crosses((0.0, 0.0, -1.0), (0.0, 0.0, -0.5), line))
        self.assertFalse(a._walk_crosses((0.0, 9.0, -0.5), (0.0, 9.0, 0.0), line), "above the height window")


class EmptyQuadsArenaTest(unittest.TestCase):
    def test_a_quads_file_without_quads_is_no_driveline(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self.assertFalse(T.has_driveline(Path(tmp)))
            path = Path(tmp) / "quads.xml"
            path.write_text("<quads>\n</quads>\n", encoding="utf-8")
            self.assertFalse(T.has_driveline(Path(tmp)))  # wooded-skyway
            path.write_text('<quads><quad p0="0 0 0" p1="1 0 0" p2="1 0 1" p3="0 0 1"/></quads>', encoding="utf-8")
            self.assertTrue(T.has_driveline(Path(tmp)))


class OpposedNormalsTest(unittest.TestCase):
    def sub(self) -> RbxSubmeshGeom:
        positions = [(0.0, 0.0, 0.0), (0.0, 0.0, 1.0), (1.0, 0.0, 0.0)]  # winding faces +Y
        return RbxSubmeshGeom("a.png", "", positions, [(0.0, -1.0, 0.0)] * 3, [(0.0, 0.0)] * 3, [0, 1, 2],
                              (0.0, 0.0, 0.0), (1.0, 0.0, 1.0))

    def test_official_assets_still_fail(self) -> None:
        with self.assertRaises(AssertionError):
            rebuild_opposed_normals(self.sub(), None)

    def test_add_on_normals_follow_the_winding_and_are_reported(self) -> None:
        repaired: list[str] = []
        fixed = rebuild_opposed_normals(self.sub(), repaired)
        self.assertEqual(fixed.normals_rbx, [(0.0, 1.0, 0.0)] * 3)
        self.assertEqual(fixed.indices_rbx, [0, 1, 2])
        self.assertEqual(repaired, ["a.png"])
        good = dataclasses.replace(self.sub(), normals_rbx=[(0.0, 1.0, 0.0)] * 3)
        self.assertIs(rebuild_opposed_normals(good, repaired), good)
        self.assertEqual(repaired, ["a.png"])


class StandardLibraryOnlyTest(unittest.TestCase):
    """The weekly GitHub Actions publish installs nothing: everything `addon_sync` can import must be stdlib."""

    def test_add_on_conversion_imports_only_the_standard_library(self) -> None:
        seen: set[str] = set()
        queue = ["addon_sync", "b3d_reader"]
        foreign: dict[str, str] = {}
        while queue:
            module = queue.pop()
            if module in seen:
                continue
            seen.add(module)
            tree = ast.parse((PACKAGE / f"{module}.py").read_text(encoding="utf-8"))
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    names = [(alias.name, 0) for alias in node.names]
                elif isinstance(node, ast.ImportFrom):
                    names = [(node.module or "", node.level)]
                    if node.level and not node.module:
                        names = [(alias.name, node.level) for alias in node.names]
                else:
                    continue
                for name, level in names:
                    local = name.removeprefix("tools.stk2rbx.").split(".")[0]
                    if level or name.startswith("tools.stk2rbx."):
                        if (PACKAGE / f"{local}.py").is_file():
                            queue.append(local)
                    elif name.split(".")[0] not in sys.stdlib_module_names:
                        foreign[name] = module
        self.assertIn("track_emit", seen)
        self.assertEqual(foreign, {})


if __name__ == "__main__":
    unittest.main()
