# SPDX-License-Identifier: GPL-3.0-or-later
"""Wave 16 (1 track, 216 -> 217): the sign, banner and moon replacements, the policy files and the conversions.

`on-an-iceberg` was prepared and then withdrawn (nudity on the ogre's skin sheets); its conversion is still tested.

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
ZIP_CACHES = sorted((REPO / "build").glob("wave*_preview/_zips"))
WAVE16 = ("cz45-hillside", "on-an-iceberg")
EDITED = {"cz45-hillside": ("signs_tex.png",), "on-an-iceberg": ("baniere.png", "full_moon.png")}
GREY: sub.Pixel = (127, 127, 127, 255)


def load_json(rel: str) -> Any:
    return json.loads((REPO / rel).read_text(encoding="utf-8"))


def replace(aid: str, sheets: dict[str, tuple[int, int, list[sub.Pixel]]]) -> dict[str, list[sub.Pixel]]:
    with tempfile.TemporaryDirectory() as tmp:
        for name, (w, h, px) in sheets.items():
            sub.write_png(Path(tmp) / name, w, h, px)
        a.apply_texture_replacements(aid, Path(tmp))
        return {name: sub.read_png(Path(tmp) / name)[2] for name in sheets}


class EditTests(unittest.TestCase):
    def test_copy_rect_moves_one_panel_over_another(self) -> None:
        px = [(x, y, 0, 255) for y in range(6) for x in range(8)]
        out = sub.copy_rect(px, 8, (0, 0, 3, 2), (5, 4))
        self.assertEqual(out[4 * 8 + 5], (0, 0, 0, 255))
        self.assertEqual(out[5 * 8 + 7], (2, 1, 0, 255))
        self.assertEqual(out[3 * 8 + 5], (5, 3, 0, 255), "outside the target")

    def test_clear_rect_takes_the_column_beside_the_box(self) -> None:
        px = [(x, y, 0, 255) for y in range(4) for x in range(8)]
        self.assertEqual(sub.clear_rect(px, 8, 4, (2, 1, 5, 3), "l")[2 * 8 + 4], (1, 2, 0, 255))
        self.assertEqual(sub.clear_rect(px, 8, 4, (2, 1, 5, 3), "r")[1 * 8 + 2], (5, 1, 0, 255))

    def test_fade_rect_continues_a_gradient_without_a_seam(self) -> None:
        want = [(10 * x + 5 * y, 40, 0, 255) for y in range(8) for x in range(8)]
        px = list(want)
        for y in range(3, 7):
            for x in range(1, 5):
                px[y * 8 + x] = (255, 0, 255, 255)
        self.assertEqual(sub.fade_rect(px, 8, (1, 3, 5, 7), "r"), want)
        self.assertEqual(sub.fade_rect(px, 8, (1, 3, 5, 7), "l"), want)

    def test_an_edit_that_leaves_the_texture_is_refused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "t.png"
            sub.write_png(path, 8, 8, [GREY] * 64)
            for spec in ("copy_rect:0,0,4,4,6,0", "fade_rect:0,0,4,4,r", "fade_rect:4,2,8,4,r", "clear_rect:0,0,4,4,x"):
                with self.assertRaises(ValueError, msg=spec):
                    a.apply_replacement_kind("t", sub, path, 8, 8, spec)

    def test_moon_sky_is_repeatable_and_puts_the_moon_where_asked(self) -> None:
        px = sub.moon_sky(200, 100, 16, 120, 50, 20)
        self.assertEqual(px, sub.moon_sky(200, 100, 16, 120, 50, 20))
        lit = [i for i, p in enumerate(px) if min(p[:3]) > 100 and abs(i % 200 - 120) <= 21 and abs(i // 200 - 50) <= 21]
        self.assertGreater(len(lit), 1000)
        self.assertLess(max(px[5 * 200 + 120][:3]), 30, "sky above the moon")
        self.assertTrue(all(p[3] == 255 for p in px))


class ReplacementTests(unittest.TestCase):
    def test_the_code_strip_and_the_cola_panel_are_gone_from_the_sign_sheet(self) -> None:
        size = 1024
        px = [GREY] * (size * size)

        def panel(x0: int, y0: int, x1: int, y1: int, colour: sub.Pixel) -> None:
            for y in range(y0, y1):
                px[y * size + x0 : y * size + x1] = [colour] * (x1 - x0)

        cola, choco, code, other = (250, 30, 30, 255), (30, 200, 40, 255), (255, 228, 0, 255), (10, 20, 200, 255)
        panel(513, 24, 975, 274, cola)
        panel(510, 292, 972, 542, choco)
        panel(20, 475, 470, 535, code)
        panel(22, 24, 484, 274, other)
        out = replace("cz45-hillside", {"signs_tex.png": (size, size, px)})["signs_tex.png"]
        self.assertNotIn(cola, out)
        self.assertNotIn(code, out)
        self.assertEqual(out[100 * size + 700], choco)
        self.assertEqual(out[500 * size + 100][:3], (0x29, 0x29, 0x29))
        self.assertEqual(out[100 * size + 100], other, "the other panels stay")

    def test_both_banner_logos_are_gone_and_the_moon_is_ours(self) -> None:
        w, h = 512, 256
        ground, logo, start = (240, 255, 255, 255), (250, 160, 0, 255), (10, 60, 90, 255)
        px = [ground] * (w * h)
        for y in range(186, 247):
            for x0, x1 in ((10, 119), (397, 506)):
                px[y * w + x0 : y * w + x1] = [logo] * (x1 - x0)
        for y in range(80, 160):
            px[y * w + 90 : y * w + 420] = [start] * 330
        moon = [(200, 0, 200, 255)] * (2048 * 512)
        out = replace("on-an-iceberg", {"baniere.png": (w, h, px), "full_moon.png": (2048, 512, moon)})
        self.assertNotIn(logo, out["baniere.png"])
        self.assertEqual(out["baniere.png"][120 * w + 250], start, "START stays")
        self.assertNotIn((200, 0, 200, 255), out["full_moon.png"])

    def test_the_moon_counts_as_a_licence_gap_not_a_logo(self) -> None:
        self.assertIn("moon_sky", a.LICENSE_GAP_KINDS)

    def test_a_renamed_upstream_file_fails_the_conversion(self) -> None:
        for aid in WAVE16:
            with tempfile.TemporaryDirectory() as tmp, self.assertRaisesRegex(ValueError, EDITED[aid][0]):
                a.apply_texture_replacements(aid, Path(tmp))


class FilmTests(unittest.TestCase):
    """A blended texture without a solid texel must be blended in Roblox: AlphaMode alone cuts at one half."""

    def attrs(self, material: str, alphas: tuple[int, ...], name: str = "x.png") -> dict[str, Any]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "materials.xml").write_text(f'<materials><material name="{name}" {material}/></materials>', encoding="utf-8")
            sub.write_png(root / name, 8, 8, [(90, 200, 40, alphas[i % len(alphas)]) for i in range(64)])
            ctx = a.VisualContext(root, None, REPO, a.ConversionResult(True, "addon_x", "track"))
            sp = {"texture_1": name, "part_name": name, "size_studs": [10.0, 0.1, 10.0], "triangle_count": 2}
            ctx.add(sp, name, [0.0, 0.0, 0.0], a.IDENTITY_MAT3)
            return dict(ctx.res.visuals[0]["attrs"])

    def test_an_aurora_is_blended_and_not_cut_away(self) -> None:
        for material in ('alpha="Y"', 'shader="alphablend"', 'compositing="blend"'):
            got = self.attrs(material, (0, 60, 109))
            self.assertEqual((got["AlphaMode"], got.get("SurfaceTransparency")), (1, a.FILM_SURFACE_TRANSPARENCY), material)

    def test_a_cutout_with_solid_texels_stays_a_cutout(self) -> None:
        self.assertNotIn("SurfaceTransparency", self.attrs('shader="alphablend"', (0, 242)), "a goal net")
        self.assertNotIn("SurfaceTransparency", self.attrs('shader="alphatest"', (0, 120)), "STK cuts this one too")

    def test_water_and_glows_keep_their_own_rule(self) -> None:
        self.assertEqual(self.attrs('shader="displace" surface="Y"', (41,))["SurfaceTransparency"], a.WATER_SURFACE_TRANSPARENCY)
        self.assertEqual(self.attrs('shader="additive"', (80,))["AlphaMode"], 0)

    def test_an_opaque_or_empty_texture_is_no_film(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "t.png"
            for alpha, want in ((255, False), (0, False), (145, True)):
                sub.write_png(path, 4, 4, [(1, 2, 3, alpha)] * 16)
                self.assertIs(a.is_film_texture(path), want, alpha)
            self.assertIs(a.is_film_texture(None), False)


class PolicyTests(unittest.TestCase):
    def test_hillside_is_allowlisted_with_its_own_icon(self) -> None:
        allow = load_json("assets/addons_allowlist.json")["addons"]
        self.assertGreaterEqual(len(allow), 217)
        rule = allow["cz45-hillside"]
        self.assertIs(rule["tos_verified"], True)
        self.assertIs(rule["auto_update"], True)
        self.assertRegex(rule["license"], r"^GPL")
        # The author's screenshot shows the cola billboard.
        self.assertEqual(rule["icon_file"], "assets/addon_icons/cz45-hillside.png")
        self.assertEqual(sub.read_png(REPO / rule["icon_file"])[:2], (512, 512))

    def test_the_held_and_the_withdrawn_map_are_not_allowlisted(self) -> None:
        allow = load_json("assets/addons_allowlist.json")["addons"]
        for aid in ("old-zen-garden-0-8-x", "on-an-iceberg"):
            self.assertNotIn(aid, allow)

    def test_every_author_in_the_licence_files_is_credited(self) -> None:
        text = (REPO / "assets" / "CREDITS.md").read_text(encoding="utf-8").split(a.ADDON_CREDITS_MARK)[0]
        lua = (REPO / "src" / "shared" / "about" / "CreditsData.lua").read_text(encoding="utf-8")
        authors = {"cz45-hillside": ("CannerZ45",)}
        for aid, names in authors.items():
            rows = [line for line in text.split("\n") if f"(`{aid}`)" in line]
            self.assertEqual(len(rows), 1, aid)
            self.assertNotRegex(rows[0], r"(://|www\.|\.com\b|\.net\b|\.org\b|@|[Dd]iscord)")
            entry = lua[lua.index(f"({aid})") :][:500]
            for name in names:
                self.assertIn(name, rows[0], aid)
                self.assertIn(name, entry, aid)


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
            self._cache[aid] = a.convert_addon_zip(path, feed[aid], Path(tempfile.mkdtemp(prefix=f"wave16_{aid}_")), REPO)
        return self._cache[aid]

    def test_the_raw_pictures_never_ship_and_are_denied_for_upload(self) -> None:
        for aid, names in EDITED.items():
            res = self.convert(aid)
            self.assertTrue(res.ok, f"{aid}: {res.error}")
            shipped = {Path(t).name: Path(t) for t in res.textures}
            with zipfile.ZipFile(self.zip_path(aid)) as zf:
                raw = {n.split("/")[-1]: zf.read(n) for n in zf.namelist() if n.split("/")[-1] in names}
            for name in names:
                digest = hashlib.sha256(raw[name]).hexdigest()
                self.assertIn(digest, upload.TOS_BLOCKED_SHA256S, name)
                self.assertNotEqual(hashlib.sha256(shipped[name].read_bytes()).hexdigest(), digest, name)

    def test_the_bare_ogre_sheets_can_never_be_uploaded(self) -> None:
        with zipfile.ZipFile(self.zip_path("on-an-iceberg")) as zf:
            for name in ("Corps.png", "Jambes.png"):
                raw = next(zf.read(n) for n in zf.namelist() if n.split("/")[-1] == name)
                self.assertIn(hashlib.sha256(raw).hexdigest(), upload.TOS_BLOCKED_SHA256S, name)

    def test_the_palms_keep_their_painted_greens(self) -> None:
        palms = [v for v in self.convert("cz45-hillside").visuals if v["texture"] and Path(v["texture"]).name == "floras.png"]
        self.assertGreater(len(palms), 100)
        self.assertTrue(all(v["attrs"].get("VertexColors") for v in palms), "the sheet itself is grey")

    def test_the_aurora_is_see_through_from_both_sides(self) -> None:
        aurora = [v for v in self.convert("on-an-iceberg").visuals if v["texture"] and "Aurore" in str(v["texture"])]
        self.assertEqual(len(aurora), 1)
        self.assertEqual(aurora[0]["attrs"]["AlphaMode"], 1)
        self.assertEqual(aurora[0]["attrs"]["SurfaceTransparency"], a.FILM_SURFACE_TRANSPARENCY)
        self.assertTrue(aurora[0]["attrs"]["DoubleSided"])


if __name__ == "__main__":
    unittest.main()
