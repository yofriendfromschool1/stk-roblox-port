# SPDX-License-Identifier: GPL-3.0-or-later
"""Tests for tools/stk2rbx/export_badge_icons.py (Roblox Badge icons + checklist)."""

from __future__ import annotations

import re
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

try:
    from PIL import Image
except ImportError:  # pragma: no cover - Pillow is required for the exporter itself
    Image = None

REPO = Path(__file__).resolve().parents[2]
ACHIEVEMENTS_XML = REPO.parent / "stk-code" / "data" / "achievements.xml"


@unittest.skipIf(Image is None, "Pillow not installed")
@unittest.skipUnless(ACHIEVEMENTS_XML.exists(), "../stk-code not checked out")
class ExportBadgeIconsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        from tools.stk2rbx import export_badge_icons as mod

        cls.mod = mod
        cls.tmp = tempfile.TemporaryDirectory()
        cls.root = Path(cls.tmp.name)
        (cls.root / "assets" / "gui" / "menu").mkdir(parents=True)
        for tier in ("bronze", "silver", "gold", "platinum"):
            src = REPO / "assets" / "gui" / "menu" / f"cup_{tier}.png"
            (cls.root / "assets" / "gui" / "menu" / src.name).write_bytes(src.read_bytes())
        cls.badges = mod.export(cls.root, ACHIEVEMENTS_XML)

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    def test_icons_are_512_rgba_png_with_transparent_corners(self) -> None:
        for b in self.badges:
            path = self.root / "assets" / "badge_icons" / b.icon_file
            with Image.open(path) as im:
                self.assertEqual(im.format, "PNG", b.id)
                self.assertEqual(im.size, (512, 512), b.id)
                self.assertEqual(im.mode, "RGBA", b.id)
                self.assertEqual(im.getpixel((0, 0))[3], 0, f"{b.id}: corner must be transparent")
                self.assertEqual(im.getpixel((256, 256))[3], 255, f"{b.id}: centre must be opaque")

    def test_artwork_stays_inside_circular_safe_zone(self) -> None:
        import math

        for b in self.badges:
            with Image.open(self.root / "assets" / "badge_icons" / b.icon_file) as im:
                alpha = im.split()[3]
                for x in range(0, 512, 4):
                    for y in range(0, 512, 4):
                        if math.hypot(x - 256, y - 256) > 256:
                            self.assertEqual(alpha.getpixel((x, y)), 0, f"{b.id} paints outside the circle")

    def test_checklist_covers_every_official_achievement_with_goals(self) -> None:
        text = (self.root / "docs" / "roblox-badges-checklist.md").read_text(encoding="utf-8")
        root = ET.parse(ACHIEVEMENTS_XML).getroot()
        for el in root.findall("achievement"):
            if el.attrib.get("secret") == "yes" and el.find("goal") is None:
                self.assertNotIn(el.attrib["name"], text)  # goal-less secret can never unlock
                continue
            self.assertIn(el.attrib["name"], text)
            self.assertIn(self.mod.DESCRIPTION_OVERRIDES.get(int(el.attrib["id"]), el.attrib["description"]), text)
        for name in ("Bronze Cup Master", "Silver Cup Master", "Gold Cup Master", "Platinum Cup Master", "Platinum Master"):
            self.assertIn(name, text)
        self.assertEqual(len(re.findall(r"^\| \d+ \|", text, re.M)), len(self.badges))
        self.assertNotRegex(text.lower().replace("](", ""), r"https?://|www\.")

    def test_badge_config_lists_the_same_ids_as_the_checklist(self) -> None:
        cfg = (REPO / "src" / "shared" / "achievements" / "BadgeConfig.lua").read_text(encoding="utf-8")
        block = cfg.split("BADGEABLE = table.freeze({", 1)[1].split("})", 1)[0]
        cfg_ids = re.findall(r'"([^"]+)"', block)
        self.assertEqual(sorted(cfg_ids), sorted(b.id for b in self.badges))

    def test_defs_lua_contains_every_badge_name(self) -> None:
        defs = (REPO / "src" / "shared" / "achievements" / "AchievementDefs.lua").read_text(encoding="utf-8")
        for b in self.badges:
            self.assertIn(b.name, defs, b.id)

    def test_limits_and_url_guard(self) -> None:
        bad = self.mod.Badge("x", "n" * 51, "d", "racing", "gold", "openkart")
        with self.assertRaises(ValueError):
            self.mod.validate([bad])
        url = self.mod.Badge("y", "Name", "visit example.com now", "racing", "gold", "openkart")
        with self.assertRaises(ValueError):
            self.mod.validate([url])


if __name__ == "__main__":
    unittest.main()
