# SPDX-License-Identifier: GPL-3.0-or-later
"""The selection clip is appended to a skeleton table without touching what the uploaded meshes rely on."""

import re
import unittest
from pathlib import Path

from tools.stk2rbx import kart_selection_clip as clip
from tools.stk2rbx.kart_anim import bind_inverse
from tools.stk2rbx.kart_skin import played_ranges

REPO = Path(__file__).resolve().parents[2]
REST = clip.IDENTITY


class SelectionClipTest(unittest.TestCase):
    def test_merge_keeps_old_keys_and_rests_outside_the_clip(self) -> None:
        old = [[0.0, *REST], [40.0, 1.0, 0, 0, 0, 0, 0, 0]]
        new = [[50.0, *REST], [90.0, *REST]]
        self.assertEqual(clip.merge_rows(old, new, 50, 90, 40.0), old + new)
        self.assertEqual([r[0] for r in clip.merge_rows(old, None, 50, 90, 40.0)], [0.0, 40.0, 50.0, 90.0])
        self.assertEqual(clip.merge_rows(old, None, 50, 90, 40.0)[2][1:], REST)
        self.assertEqual([r[0] for r in clip.merge_rows([], new, 50, 90, 40.0)], [0.0, 40.0, 50.0, 90.0])

    def test_joints_match_by_path_and_bind_pose_in_any_order(self) -> None:
        bind = [0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0]
        table = [["Hand", 2, *bind], ["Arm", 0, *bind]]
        source = [["Arm", 0, *bind], ["Hand", 3, *bind], ["Other", 0, *bind], ["Hand", 1, *bind]]
        self.assertEqual(clip.match_joints(table, source), {1: 4, 2: 1})
        moved = [["Arm", 0, 0.0, 0.0, 0.0, 1.0, 0.5, 0.0, 0.0]]
        self.assertEqual(clip.match_joints([table[1][:1] + [0, *bind]], moved), {})

    def test_new_exports_include_the_clip(self) -> None:
        frames = {"left": 0, "straight": 5, "right": 10, "selection-start": 20, "selection-end": 60}
        self.assertIn((20, 60), played_ranges(frames))
        del frames["selection-end"]
        self.assertEqual(played_ranges(frames), [(0, 10)])

    def test_every_committed_table_that_names_a_clip_holds_its_keys(self) -> None:
        seen = 0
        for path in sorted((REPO / clip.SKELETON_DIR).glob("*.lua")):
            text = path.read_text(encoding="utf-8")
            if not re.search(r'\["selection-start"\]', text):
                continue
            seen += 1
            frames, joints, tracks = clip.parse_table(text)
            start, end = frames["selection-start"], frames["selection-end"]
            for joint, flat in tracks.items():
                keys = flat[0::8]
                self.assertEqual(keys, sorted(keys), f"{path.stem} joint {joints[joint - 1][0]}")
                self.assertTrue(keys[0] < start and start in keys and keys[-1] == end, f"{path.stem} joint {joint}")
        self.assertEqual(seen, 9)


class CollapsedJointTest(unittest.TestCase):
    def test_a_joint_scaled_to_nothing_does_not_cost_the_kart_its_skeleton(self) -> None:
        identity = [[1.0 if i == j else 0.0 for j in range(4)] for i in range(4)]
        collapsed = [[0.0, 0.0, 0.0, 1.0], [0.0, 0.0, 0.0, 2.0], [0.0, 0.0, 0.0, 3.0], [0.0, 0.0, 0.0, 1.0]]
        self.assertEqual(bind_inverse(collapsed), identity)
        moved = [row[:] for row in identity]
        moved[0][3] = 2.0
        self.assertAlmostEqual(bind_inverse(moved)[0][3], -2.0)


if __name__ == "__main__":
    unittest.main()
