# tools/stk2rbx/test_universal_fixes.py
# SPDX-License-Identifier: GPL-3.0-or-later
"""Unit tests for universal light export, tunnel fill lights, and addon blocklist/removal."""

from __future__ import annotations

import json
import tempfile
import unittest
from pathlib import Path

from tools.stk2rbx import track_environment


class UniversalFixesTests(unittest.TestCase):
    def test_parse_scene_lights_extracts_point_spot_fire_and_bloom(self) -> None:
        scene_xml = """<scene>
  <light xyz="1 2 3" color="255 200 100" distance="20" energy="2.0"/>
  <light xyz="10 4 -5" type="spot" hpr="10 45 0" outer-cone="55" color="255 255 220" distance="30" energy="1.5"/>
  <particle-emitter id="torch_1" kind="fire.xml" xyz="20 3 4"/>
  <object id="lava_orb" forcedbloom="true" xyz="-15 1 8"/>
  <light xyz="1.1 2.0 3.1" color="100 100 100" distance="5" energy="0.2"/>
</scene>
"""
        with tempfile.TemporaryDirectory() as tmp:
            scene_path = Path(tmp) / "scene.xml"
            scene_path.write_text(scene_xml, encoding="utf-8")
            lights = track_environment.parse_scene_lights(scene_path, is_during_day=False)
            # Duplicate within 2.5 studs is merged, leaving 4 lights
            self.assertEqual(len(lights), 4)
            spots = [pl for pl in lights if pl.get("kind") == "spot"]
            self.assertEqual(len(spots), 1)
            self.assertIn("dir", spots[0])
            self.assertEqual(spots[0]["angle"], 55.0)

    def test_parse_scene_lights_caps_at_max_scene_lights(self) -> None:
        elems = [
            f'<light xyz="{i * 5} 2 0" color="255 200 150" distance="15" energy="1.0"/>'
            for i in range(80)
        ]
        scene_xml = "<scene>\n" + "\n".join(elems) + "\n</scene>\n"
        with tempfile.TemporaryDirectory() as tmp:
            scene_path = Path(tmp) / "scene.xml"
            scene_path.write_text(scene_xml, encoding="utf-8")
            lights = track_environment.parse_scene_lights(scene_path, is_during_day=True)
            self.assertEqual(len(lights), track_environment.MAX_SCENE_LIGHTS)

    def test_build_tunnel_fill_lights_emits_for_dark_volcano_and_skips_daylight(self) -> None:
        centers = [{"x": i * 20.0, "y": 0.0, "z": 0.0} for i in range(6)]
        dark_env = {
            "isDuringDay": True,
            "fog": {"startM": 20.0, "maxFraction": 1.0, "color": [88, 16, 10]},
        }
        fills = track_environment.build_tunnel_fill_lights(dark_env, centers, [], has_lava=True)
        self.assertGreater(len(fills), 0)
        self.assertEqual(fills[0]["color"], [255, 160, 95])

        bright_env = {"isDuringDay": True, "fog": {"startM": 200.0, "maxFraction": 0.5, "color": [220, 230, 255]}}
        bright_fills = track_environment.build_tunnel_fill_lights(bright_env, centers, [], has_lava=False)
        self.assertEqual(bright_fills, [])

    def test_warpseye_and_battery_jumpscare_ffa_removed_and_blocklisted(self) -> None:
        repo_root = Path(__file__).resolve().parents[2]
        removed = {"warpseye", "battery-jumpscare-ffa"}
        removed_addon_ids = {"addon_warpseye", "addon_battery_jumpscare_ffa"}

        blocklist = json.loads((repo_root / "assets" / "addons_blocklist.json").read_text(encoding="utf-8"))
        for tid in removed:
            self.assertIn(tid, blocklist.get("blocked_ids", []))

        allowlist = json.loads((repo_root / "assets" / "addons_allowlist.json").read_text(encoding="utf-8"))
        for tid in removed:
            self.assertNotIn(tid, allowlist.get("addons", {}))

        ledger = json.loads((repo_root / "assets" / "addons_ledger.json").read_text(encoding="utf-8"))
        for entry in ledger.get("addons", []):
            self.assertNotIn(entry.get("upstreamId"), removed)
            self.assertNotIn(entry.get("addonId"), removed_addon_ids)

        catalog = json.loads((repo_root / "assets" / "addons_catalog.json").read_text(encoding="utf-8"))
        for entry in catalog.get("addons", []):
            self.assertNotIn(entry.get("upstreamId"), removed)
            self.assertNotIn(entry.get("id"), removed_addon_ids)


if __name__ == "__main__":
    unittest.main()
