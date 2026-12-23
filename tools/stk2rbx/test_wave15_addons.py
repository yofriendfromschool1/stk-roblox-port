# SPDX-License-Identifier: GPL-3.0-or-later
"""Wave 15 (15 add-ons, 201 -> 216): the four logo edits, parkade's prism rule, the policy files and the conversions.

The synthetic tests run anywhere. `ArchiveConversionTests` converts the real upstream zips when one of the prep caches under
build/ has them and skips otherwise.
"""

from __future__ import annotations

import hashlib
import json
import tempfile
import unittest
import zipfile
from pathlib import Path
from typing import Any

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx import open_cloud_upload as upload
from tools.stk2rbx import substitute_textures as sub

REPO = Path(__file__).resolve().parents[2]
ZIP_CACHES = [REPO / "build" / "conv_salvage" / "_zips", *sorted((REPO / "build").glob("wave*_preview/_zips"))]

WAVE15 = {
    "old-around-the-lighthouse": "track",
    "the-old-mine": "track",
    "old-green-hill": "track",
    "old-blackhill-mansion": "track",
    "parkade": "arena",
    "lava-island_1": "arena",
    "interplanetary-war": "arena",
    "alternative-tux": "kart",
    "egg-car": "kart",
    "bryan": "kart",
    "gato-de-terno_1": "kart",
    "plane": "kart",
    "tarentula": "kart",
    "dana": "kart",
    "skirpy": "kart",
}
NAMES = (
    "Old Around the Lighthouse", "The Old Mine", "Old Green Hill", "Old Blackhill Mansion", "Parkade", "Lava island",
    "Interplanetary War", "Alternative Tux", "egg car", "Bryan", "Gato de Terno", "plane", "Tarentula", "Dana", "Skirpy",
)
# add-on -> (file as the archive spells it, a point inside the lettering or logo)
EDITED = {
    "alternative-tux": "wheel.png",
    "skirpy": "Wheel.diffuse.png",
    "bryan": "TexKart.png",
    "tarentula": "eyes_logo.png",
}


def load_json(rel: str) -> Any:
    return json.loads((REPO / rel).read_text(encoding="utf-8"))


def write_sheet(path: Path, size: int, ground: sub.Pixel, marks: list[tuple[int, int, int, int]], ink: sub.Pixel) -> None:
    px = [ground] * (size * size)
    for x0, y0, x1, y1 in marks:
        for y in range(y0, y1):
            px[y * size + x0 : y * size + x1] = [ink] * (x1 - x0)
    sub.write_png(path, size, size, px)


class TextureReplacementTests(unittest.TestCase):
    def test_the_table_names_exactly_the_four_sheets_in_lower_case(self) -> None:
        for aid, name in EDITED.items():
            self.assertEqual(list(a.ADDON_TEXTURE_REPLACEMENTS[aid]), [name.lower()], aid)
        self.assertEqual(
            a.ADDON_TEXTURE_REPLACEMENTS["alternative-tux"]["wheel.png"],
            a.ADDON_TEXTURE_REPLACEMENTS["timtux"]["wheel.png"],
            "the same sheet as timtux, byte for byte",
        )

    def edited(self, aid: str, size: int, ground: sub.Pixel, marks: list[tuple[int, int, int, int]]) -> list[sub.Pixel]:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / EDITED[aid]
            write_sheet(path, size, ground, marks, (230, 120, 40, 255))
            warnings = a.apply_texture_replacements(aid, Path(tmp))
            self.assertEqual(len(warnings), 1, warnings)
            w, h, px = sub.read_png(path)
        self.assertEqual((w, h), (size, size))
        return px

    def test_both_bryan_logos_are_painted_over_and_the_rest_is_left_alone(self) -> None:
        # The bounds the two logos have in the real sheet, plus a mark elsewhere.
        px = self.edited("bryan", 1024, (0, 255, 0, 255), [(784, 414, 861, 444), (597, 983, 674, 1018), (100, 100, 110, 110)])
        for x, y in ((784, 414), (860, 443), (597, 983), (673, 1017)):
            self.assertEqual(px[y * 1024 + x], (0, 255, 0, 255), (x, y))
        self.assertEqual(px[105 * 1024 + 105][:3], (230, 120, 40))

    def test_the_tarentula_logo_is_painted_over_and_the_eyes_are_kept(self) -> None:
        px = self.edited("tarentula", 256, (0, 0, 0, 255), [(83, 185, 233, 230), (24, 20, 40, 36)])
        for x, y in ((83, 185), (232, 229), (150, 200)):
            self.assertEqual(px[y * 256 + x], (0, 0, 0, 255), (x, y))
        self.assertEqual(px[28 * 256 + 32][:3], (230, 120, 40), "the eye dot")

    def test_a_renamed_upstream_file_fails_the_conversion(self) -> None:
        for aid, name in EDITED.items():
            with tempfile.TemporaryDirectory() as tmp, self.assertRaisesRegex(ValueError, name.lower()):
                a.apply_texture_replacements(aid, Path(tmp))


class ParkadePrismTests(unittest.TestCase):
    def test_only_the_ceiling_mesh_becomes_prisms(self) -> None:
        rule = a.ADDON_PRISM_COLLISION["parkade"]
        self.assertTrue(rule("concrete.png", {}))
        for other in ("concrete2.png", "beige_bricks.jpg", "untextured"):
            self.assertFalse(rule(other, {}), other)


class PolicyTests(unittest.TestCase):
    def test_every_pick_is_allowlisted_and_follows_the_policy(self) -> None:
        allow = load_json("assets/addons_allowlist.json")["addons"]
        self.assertGreaterEqual(len(allow), 216)
        for aid in WAVE15:
            rule = allow[aid]
            self.assertIs(rule["tos_verified"], True, aid)
            self.assertIs(rule["auto_update"], True, aid)
            self.assertNotIn("skip_icon", rule, aid)
            self.assertRegex(rule["license"], r"^(GPL|CC0|CC-BY-)", aid)
            self.assertNotRegex(rule["license"], r"(/addons/|://|\.com|\.org|\.net|\?)", aid)
            self.assertLessEqual(len(rule.get("designer", "").encode("utf-8")), 48, aid)
        icon = allow["interplanetary-war"]["icon_file"]
        self.assertEqual(icon, "assets/addon_icons/interplanetary-war.png")
        self.assertEqual(sub.read_png(REPO / icon)[:2], (512, 512))

    def test_furcorn_is_blocked_and_nothing_is_both_allowed_and_blocked(self) -> None:
        block = load_json("assets/addons_blocklist.json")
        ids = block["blocked_ids"]
        self.assertIn("furcorn", ids)
        self.assertEqual(len(ids), len(set(ids)))
        self.assertGreaterEqual(len(ids), 121)
        self.assertEqual(set(load_json("assets/addons_allowlist.json")["addons"]) & set(ids), set())

    def test_credit_rows_are_complete_and_name_the_battle_island_author(self) -> None:
        text = (REPO / "assets" / "CREDITS.md").read_text(encoding="utf-8")
        lua = (REPO / "src" / "shared" / "about" / "CreditsData.lua").read_text(encoding="utf-8")
        head, section = text.split(a.ADDON_CREDITS_MARK)
        for name in NAMES:
            self.assertIn(f"| {name} | ", section, name)
        rows = {aid: [line for line in head.split("\n") if f"(`{aid}`)" in line] for aid in WAVE15}
        for aid, found in rows.items():
            self.assertEqual(len(found), 1, aid)
            self.assertNotRegex(found[0], r"(://|www\.|\.com\b|\.net\b|\.org\b|@|[Dd]iscord)")
            self.assertIn(f"({aid})", lua)
        for aid in ("lava-island_1", "interplanetary-war"):
            self.assertIn("Iwan Gabovitch", rows[aid][0], aid)
            entry = lua[lua.index(f"({aid})") :][:300]
            self.assertIn("Iwan Gabovitch", entry, aid)
            self.assertIn("xedgarx", entry, aid)


class ArchiveConversionTests(unittest.TestCase):
    _cache: dict[str, a.ConversionResult] = {}

    def zip_path(self, aid: str) -> Path:
        for folder in ZIP_CACHES:
            path = folder / f"{aid}.zip"
            if path.is_file() and path.stat().st_size > 0:
                return path
        raise unittest.SkipTest(f"{aid}.zip is not in a prep cache")

    def convert(self, aid: str) -> a.ConversionResult:
        if aid not in self._cache:
            path = self.zip_path(aid)
            text = (REPO / "assets" / "online_assets_snapshot.xml").read_text(encoding="utf-8", errors="replace")
            feed = {e.id: e for e in a.parse_online_assets_xml(text)}
            self._cache[aid] = a.convert_addon_zip(path, feed[aid], Path(tempfile.mkdtemp(prefix=f"wave15_{aid}_")), REPO)
        return self._cache[aid]

    def test_all_fifteen_convert_without_errors_within_the_size_limits(self) -> None:
        for aid, kind in WAVE15.items():
            res = self.convert(aid)
            self.assertTrue(res.ok, f"{aid}: {res.error}")
            self.assertEqual(res.kind, kind, aid)
            self.assertLessEqual(len(res.visuals), 1500, aid)
            self.assertLessEqual(sum(int(v.get("triangles") or 0) for v in res.visuals), 400000, aid)

    def test_karts_with_fewer_wheels_than_four_convert(self) -> None:
        for aid, wheels in (("plane", 0), ("egg-car", 1), ("bryan", 3)):
            res = self.convert(aid)
            roles = [str(v["attrs"].get("KartRole", "")).lower() for v in res.visuals]
            self.assertEqual(sum("wheel" in role for role in roles), wheels, aid)
            self.assertGreaterEqual(len(res.visuals), 1, aid)

    def test_the_raw_logo_sheets_never_ship_and_are_denied_for_upload(self) -> None:
        for aid, name in EDITED.items():
            with zipfile.ZipFile(self.zip_path(aid)) as zf:
                raw = next(zf.read(n) for n in zf.namelist() if n.split("/")[-1] == name and "__MACOSX" not in n)
            digest = hashlib.sha256(raw).hexdigest()
            self.assertIn(digest, upload.TOS_BLOCKED_SHA256S, aid)
            shipped = [Path(t) for t in self.convert(aid).textures if Path(t).name.lower() == name.lower()]
            self.assertEqual(len(shipped), 1, aid)
            self.assertNotEqual(hashlib.sha256(shipped[0].read_bytes()).hexdigest(), digest, aid)

    def test_bryan_never_uses_the_stray_jpeg(self) -> None:
        with zipfile.ZipFile(self.zip_path("bryan")) as zf:
            for n in zf.namelist():
                if n.lower().endswith((".b3d", ".xml")):
                    self.assertNotIn(b"texkart.jpg", zf.read(n).lower(), n)
        self.assertNotIn("TexKart.jpg", [Path(t).name for t in self.convert("bryan").textures])

    def test_the_arenas_host_battle_only(self) -> None:
        for aid in ("parkade", "lava-island_1", "interplanetary-war"):
            self.assertEqual(self.convert(aid).modes, ["battle"], aid)


if __name__ == "__main__":
    unittest.main()
