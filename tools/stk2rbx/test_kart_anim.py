# SPDX-License-Identifier: GPL-3.0-or-later
"""Tests for the rigid-fit kart driver / steering animation tables (kart_anim.py)."""

from __future__ import annotations

import json
import math
import unittest
from pathlib import Path

from tools.stk2rbx.kart_anim import (
    analyze_kart,
    clip_frame_ranges,
    compact_anim_json,
    fit_rigid,
    interpolated_poses,
    sample_frames,
)
from tools.stk2rbx.kart_emit import read_spm_mesh

STK_TUX = Path(r"C:\dev\stk-assets\karts\tux")


def _rot_z(deg: float, p: tuple[float, float, float]) -> tuple[float, float, float]:
    c, s = math.cos(math.radians(deg)), math.sin(math.radians(deg))
    return (c * p[0] - s * p[1], s * p[0] + c * p[1], p[2])


class TestFitRigid(unittest.TestCase):
    def test_recovers_known_rotation_and_translation(self) -> None:
        src = [(1.0, 0.0, 0.0), (0.0, 2.0, 0.5), (-1.0, 0.3, 1.0), (0.4, -1.5, -0.7), (0.0, 0.0, 2.0)]
        dst = [(_rot_z(30.0, p)[0] + 0.5, _rot_z(30.0, p)[1] - 0.25, _rot_z(30.0, p)[2] + 0.1) for p in src]
        q, t, rms = fit_rigid(src, dst)
        self.assertLess(rms, 1e-9)
        # rotation about +Z by 30 degrees: (0, 0, sin 15, cos 15)
        self.assertAlmostEqual(q[2], math.sin(math.radians(15.0)), places=6)
        self.assertAlmostEqual(q[3], math.cos(math.radians(15.0)), places=6)
        self.assertAlmostEqual(t[0] + 0.0, 0.5 - (_rot_z(30.0, (0, 0, 0))[0]), places=5)

    def test_identity_for_identical_sets(self) -> None:
        pts = [(0.1, 0.2, 0.3), (1.0, -1.0, 0.5), (-0.4, 0.8, -0.2), (0.0, 0.0, 1.0)]
        q, t, rms = fit_rigid(pts, pts)
        self.assertLess(rms, 1e-9)
        self.assertAlmostEqual(abs(q[3]), 1.0, places=6)
        self.assertLess(max(abs(v) for v in t), 1e-9)


class TestFrames(unittest.TestCase):
    def test_sample_frames_contains_named_frames_and_clip_strides(self) -> None:
        frames = {
            "left": 0,
            "straight": 20,
            "right": 40,
            "start-winning": 60,
            "start-winning-loop": 233,
            "end-winning": 320,
        }
        got = sample_frames(frames, stride=5)
        self.assertEqual(got, sorted(set(got)))
        for named in (0, 20, 40, 60, 233, 320):
            self.assertIn(named, got)
        self.assertIn(65, got)
        self.assertNotIn(1, got)

    def test_clip_frame_ranges(self) -> None:
        ranges = clip_frame_ranges(
            {"left": 40, "straight": 20, "right": 0, "start-jump": 570, "start-jump-loop": 604}
        )
        self.assertEqual(ranges["steer"], (0, 40))
        self.assertEqual(ranges["jump"], (570, 604))
        self.assertNotIn("win", ranges)


class TestCompactJson(unittest.TestCase):
    def _anim(self, rows: int) -> dict:
        samples = [[float(5 * i), 0.0, 0.01 * i, 0.0, 0.9999, 0.001 * i, 0.002, -0.003] for i in range(rows)]
        return {
            "fps": 25.0,
            "frames": {"left": 0, "straight": 20, "right": 40},
            "groups": {
                "driver": {"samples": samples, "clip_ok": {"steer": True}, "pivot": [0.0, 0.35, -0.1]}
            },
        }

    def test_fits_attribute_limit_and_keeps_named_frames(self) -> None:
        text = compact_anim_json(self._anim(400), limit=6000)
        self.assertTrue(text)
        self.assertLessEqual(len(text), 6000)
        doc = json.loads(text)
        flat = doc["groups"]["driver"]["samples"]
        self.assertEqual(len(flat) % 8, 0)
        frames = {flat[i] for i in range(0, len(flat), 8)}
        for named in (0, 20, 40):
            self.assertIn(float(named), frames)

    def test_returns_empty_when_nothing_fits(self) -> None:
        self.assertEqual(compact_anim_json(self._anim(400), limit=50), "")


@unittest.skipUnless(STK_TUX.is_dir(), "stk-assets not available")
class TestTuxAnalysis(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        mesh = read_spm_mesh(STK_TUX / "tux.spm")
        cls.analysis = analyze_kart(STK_TUX, "tux.spm", [len(s.positions_stk) for s in mesh.submeshes])
        cls.textures = [s.texture_1 for s in mesh.submeshes]

    def test_driver_submesh_is_the_only_animated_group(self) -> None:
        assert self.analysis is not None
        driver = self.analysis["groups"]["driver"]
        names = [self.textures[i] for i in driver["submeshes"]]
        self.assertEqual(names, ["tux_body.png"])
        # The steering wheel is baked into engine.png (Steer bone, 231 of 1247 vertices): the chassis submeshes fail
        # the rigid-fit gate, so neither they nor a separate steering group may be moved.
        self.assertNotIn("steer", self.analysis["groups"])
        moved = {self.textures[i] for i in driver["submeshes"]}
        self.assertNotIn("engine.png", moved)
        self.assertNotIn("tuxkart.png", moved)

    def test_fits_are_tight_and_symmetric(self) -> None:
        assert self.analysis is not None
        driver = self.analysis["groups"]["driver"]
        self.assertLess(driver["clip_rms_m"]["steer"], 0.03)
        self.assertTrue(all(driver["clip_ok"].values()))
        rows = {int(r[0]): r for r in driver["samples"]}
        left, straight, right = rows[0], rows[20], rows[40]
        self.assertAlmostEqual(straight[4], 1.0, places=3)
        self.assertAlmostEqual(left[2], -right[2], delta=0.005)  # qy mirrors to ~0.5 deg
        self.assertAlmostEqual(left[5], -right[5], delta=0.005)  # tx mirrors

    def test_interpolation_clamps_and_blends(self) -> None:
        from tools.stk2rbx.spm_armature import read_spm_armatures

        arm = read_spm_armatures(STK_TUX / "tux.spm")[0]
        self.assertEqual(interpolated_poses(arm, -10)[0].loc, arm.frames[0][1][0].loc)
        self.assertEqual(interpolated_poses(arm, 9999)[0].loc, arm.frames[-1][1][0].loc)
        mid = interpolated_poses(arm, 10)
        self.assertEqual(len(mid), len(arm.joint_names))


if __name__ == "__main__":
    unittest.main()
