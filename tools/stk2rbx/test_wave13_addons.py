# tools/stk2rbx/test_wave13_addons.py
# SPDX-License-Identifier: GPL-3.0-or-later
"""Wave 13 (15 add-ons, 171 -> 186): the new texture replacement kinds, the upload hash denylist, the stock texture ledger,
the allowlist / blocklist policy and the add-on kart id namespace.

The synthetic tests run anywhere. The `*Archive*` ones convert the real upstream zips when they are cached under
build/wave13_preview/_zips (the prep cache) and skip otherwise.
"""

from __future__ import annotations

import hashlib
import json
import re
import tempfile
import unittest
from pathlib import Path
from typing import Any, Optional

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx import open_cloud_upload as ocu
from tools.stk2rbx import substitute_textures as sub

REPO = Path(__file__).resolve().parents[2]
ZIPS = REPO / "build" / "wave13_preview" / "_zips"

WAVE13 = (
    "on-the-beach-x", "mesa-canyon", "foggy-bridge", "autumn-road-2", "months", "circuit-board", "icy-racing-maze",
    "color-road", "nasty-void", "sara-the-racer", "sara-the-wizard", "timtux", "astro-flat-earth", "supertux-raceway",
    "babyfball",
)
WAVE13_BLOCKED = ("ancestral-nolok_1", "dune_buggy", "ninachu", "cz45-city-drifter", "torx_1")
ICON_IDS = ("icy-racing-maze", "color-road", "nasty-void", "sara-the-racer", "sara-the-wizard")
STOCK_IDS = {
    "grass_dark.jpg": "87623523285883",
    "marble.jpg": "139282710016058",
    "gfx_kartDirt_a_Albedo.png": "123518102995891",
    "stktex_windowsSet_a_gloss.png": "109255387577193",
}
# Raw upstream files whose sha256 must stay on the upload denylist: (add-on id, file, sha256).
RAW_DENYLISTED = (
    ("autumn-road-2", "tex_start.png", "6ade5b29a88a82fa007c9b7c8309a7aff61e88e77a26e7a227a75ade2a0eec73"),
    ("foggy-bridge", "tex_start.png", "6ade5b29a88a82fa007c9b7c8309a7aff61e88e77a26e7a227a75ade2a0eec73"),
    ("icy-racing-maze", "puck.png", "62b234e0ef35ecfb94828530ec6075a2d3dcfea36dbba91be30553509ff21d4f"),
    ("icy-racing-maze", "puckblue.png", "32c0457a9742e67641aa8330bf99b8592559d5c705ac4fd75aaac9ac9b7fb191"),
    ("icy-racing-maze", "puckgreen.png", "1947bf6a3a2ec3d356c53c8284c2f7fc9ebc0e3690f01d19fde8daf809fffd59"),
    ("icy-racing-maze", "puckred.png", "3263aea84f4f6148c37249bdf38c063c6a56af229d21a842f2a6a067fd76a489"),
    ("icy-racing-maze", "puckyellow.png", "f10727c06a17de7281c80b9811a4fc84f62cb042c00105138d4a7a8358d7379e"),
    ("circuit-board", "capacitors.jpg", "2ae0d48526d4f2272e1790a7fd6bc1a006ba8f7fc39d3524139e3feb9b235d38"),
    ("timtux", "wheel.png", "438308bea78faef5116aeefe75f3df81b275a54fe3a03b9bc39ba2816dd04ff9"),
    ("babyfball", "Logosupertuxkarttournament.png", "835eab9e2233ae66ae4e1220196ac89f94a0420c4aa011caa8ac9e8540e4da5e"),
    ("babyfball", "logokimden tournament.png", "53c1f9cf28668d510c0f5e64348c99c9f68db72a0b75498299555f2bedba0d01"),
    ("sara-the-racer", "stkkart_wheel_a.png", "fc035c991d92dc8a777e47c0c6f10e0a8e0329362e82353c9ed6ddd29e72b857"),
    ("sara-the-wizard", "stkkart_wheel_c.png", "922539d82be41c07077713e45d80b9499b60bcf9e96d974e9898c930f5096bd8"),
    ("sara-the-wizard", "stkkart_snowMobileMain.png", "294092c7fc92b44225201f9abcd97c7797169361a9cf77d94ba982c5712f69b1"),
)
# Replaced for a license reason, not a ToS one (no denylist entry wanted): the months trees and the Pexels skies.
NOT_DENYLISTED = {("months", "tree1.png"), ("color-road", "sky.jpg"), ("nasty-void", "sky.jpg")}


def load_json(rel: str) -> Any:
    return json.loads((REPO / rel).read_text(encoding="utf-8"))


def write_test_png(path: Path, width: int, height: int, pixels: list[tuple[int, int, int, int]]) -> None:
    sub.write_png(path, width, height, pixels)


class ReplacementKindTests(unittest.TestCase):
    def test_table_covers_the_twelve_replaced_add_ons(self) -> None:
        for aid in ("autumn-road-2", "foggy-bridge", "icy-racing-maze", "circuit-board", "months", "timtux", "color-road",
                    "nasty-void", "babyfball", "sara-the-racer", "sara-the-wizard", "astro-flat-earth"):
            self.assertIn(aid, a.ADDON_TEXTURE_REPLACEMENTS, aid)
        t = a.ADDON_TEXTURE_REPLACEMENTS
        self.assertEqual(t["autumn-road-2"], {"tex_start.png": "plain_banner"})
        self.assertEqual(t["foggy-bridge"], {"tex_start.png": "plain_banner"})
        self.assertEqual(set(t["icy-racing-maze"]), {"puck.png", "puckblue.png", "puckgreen.png", "puckred.png", "puckyellow.png"})
        self.assertEqual(set(t["months"]), {"cha-tree-3.png", "tree1.png", "tree3.png", "tree4.png", "tree5.png"})
        self.assertEqual(set(t["babyfball"]), {"logosupertuxkarttournament.png", "logokimden tournament.png"})
        self.assertEqual(set(t["color-road"]) | set(t["nasty-void"]), {"sky.jpg"})
        self.assertNotIn("on-the-beach-x", t, "OTBzipper.png is Fort Magma's zipper.png (CC-BY-SA 3.0, Dakal): licensed, kept")

    def test_every_kind_spec_parses(self) -> None:
        """Run each table entry against a temp PNG of the right size: bad arguments fail here, not in CI."""
        with tempfile.TemporaryDirectory() as tmp:
            for aid, files in a.ADDON_TEXTURE_REPLACEMENTS.items():
                for name, spec in files.items():
                    path = Path(tmp) / f"{aid}_{Path(name).stem}.png"
                    write_test_png(path, 1210, 1024, [(60, 60, 60, 255)] * (1210 * 1024))
                    a.apply_replacement_kind(aid, sub, path, 1210, 1024, spec)
                    self.assertTrue(path.read_bytes().startswith(b"\x89PNG"), f"{aid}/{name}")

    def test_bad_specs_are_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "x.png"
            write_test_png(path, 8, 8, [(0, 0, 0, 255)] * 64)
            for spec in ("nope", "plain_puck:zz", "quad_atlas:000000,111111", "clear_rect:1,2,3,4,x", "fill_rect:1,2,3,ffffff", "erase_text:1,2"):
                with self.assertRaises(ValueError, msg=spec):
                    a.apply_replacement_kind("t", sub, path, 8, 8, spec)

    def test_plain_banner_keeps_the_alpha_silhouette(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "b.png"
            px = [(9, 9, 9, 0 if y < 4 else 255) for y in range(10) for _ in range(20)]
            write_test_png(path, 20, 10, px)
            a.apply_replacement_kind("t", sub, path, 20, 10, "plain_banner")
            _, _, out = sub.read_png(path)
            self.assertEqual({p[3] for p in out[: 20 * 4]}, {0})
            self.assertEqual({p[3] for p in out[20 * 4 :]}, {255})

    def test_a_jpeg_name_gets_png_bytes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "capacitors.jpg"
            path.write_bytes(b"\xff\xd8" + b"\xff\xe0\x00\x04\x4a\x46" + b"\xff\xc0" + bytes([0, 17, 8, 2, 0, 2, 0, 3, 1, 17, 0, 2, 17, 1, 3, 17, 1]) + b"\xff\xd9")
            a.apply_replacement_kind("circuit-board", sub, path, 512, 512, "quad_atlas:161616,feb800,a5a5a5,3c1cc5")
            w, h, px = sub.read_png(path)
            self.assertEqual((w, h), (512, 512))
            self.assertEqual((px[0][:3], px[511][:3], px[511 * 512][:3], px[-1][:3]), ((22, 22, 22), (254, 184, 0), (165, 165, 165), (60, 28, 197)))


class GeneratorTests(unittest.TestCase):
    def test_png_roundtrip_through_the_editor_decoder(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "r.png"
            px = [((x * 7) % 256, (y * 13) % 256, (x + y) % 256, 255 - (x % 3)) for y in range(9) for x in range(11)]
            write_test_png(path, 11, 9, px)
            self.assertEqual(sub.read_png(path), (11, 9, px))

    def test_read_png_rejects_what_it_cannot_decode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            junk = Path(tmp) / "j.png"
            junk.write_bytes(b"not a png")
            with self.assertRaises(ValueError):
                sub.read_png(junk)

    def test_puck_is_a_ring_on_the_ground_colour_without_lettering(self) -> None:
        px = sub.plain_puck(64, 64, (3, 205, 15))
        self.assertEqual(px[0], (3, 205, 15, 255))
        self.assertEqual(px[32 * 64 + 32], (3, 205, 15, 255), "centre is plain: no logo")
        self.assertIn((252, 252, 252, 255), px)
        self.assertEqual({p[3] for p in px}, {255})

    def test_quad_atlas_has_exactly_four_flat_colours(self) -> None:
        px = sub.quad_atlas(16, 16, (1, 2, 3), (4, 5, 6), (7, 8, 9), (10, 11, 12))
        self.assertEqual({p[:3] for p in px}, {(1, 2, 3), (4, 5, 6), (7, 8, 9), (10, 11, 12)})
        self.assertEqual((px[0][:3], px[15][:3], px[15 * 16][:3], px[-1][:3]), ((1, 2, 3), (4, 5, 6), (7, 8, 9), (10, 11, 12)))

    def test_tree_sprite_is_seeded_alpha_cut_with_a_trunk(self) -> None:
        a1, a2, b = sub.tree_sprite(64, 64, 11), sub.tree_sprite(64, 64, 11), sub.tree_sprite(64, 64, 13)
        self.assertEqual(a1, a2)
        self.assertNotEqual(a1, b)
        alphas = {p[3] for p in a1}
        self.assertEqual(alphas, {0, 255})
        self.assertEqual(a1[0][3], 0, "corner is transparent")
        self.assertEqual(a1[60 * 64 + 32][3], 255, "the trunk runs down to the foot of the sprite")

    def test_starfield_is_seeded_dark_and_opaque(self) -> None:
        s1, s2 = sub.starfield(48, 48, 7), sub.starfield(48, 48, 7)
        self.assertEqual(s1, s2)
        self.assertNotEqual(s1, sub.starfield(48, 48, 9))
        self.assertEqual({p[3] for p in s1}, {255})
        self.assertLess(sum(p[0] + p[1] + p[2] for p in s1) / len(s1) / 3, 80)

    def test_starfield_replacement_is_capped_and_square(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "sky.jpg"
            path.write_bytes(b"x")
            a.apply_replacement_kind("nasty-void", sub, path, 4992, 3648, "starfield:9")
            self.assertEqual(a.image_size(path), (a.STARFIELD_MAX_PX, a.STARFIELD_MAX_PX))
            self.assertLess(a.STARFIELD_MAX_PX, a.MAX_UPLOAD_IMAGE_PX)

    def test_clear_and_fill_rect(self) -> None:
        w, h = 12, 10
        px = [(10 * y, 0, 0, 255) for y in range(h) for _ in range(w)]
        px[4 * w + 5] = (255, 255, 255, 255)  # a "letter" pixel
        down = sub.clear_rect(px, w, h, (3, 3, 9, 6), "d")
        up = sub.clear_rect(px, w, h, (3, 3, 9, 6), "u")
        self.assertEqual(down[4 * w + 5], px[6 * w + 5], "the box takes the row below")
        self.assertEqual(up[4 * w + 5], px[2 * w + 5], "the box takes the row above")
        self.assertEqual(down[0], px[0])
        filled = sub.fill_rect(px, w, (3, 3, 9, 6), (7, 8, 9))
        self.assertEqual(filled[4 * w + 5], (7, 8, 9, 255))
        self.assertEqual(filled[9 * w + 11], px[9 * w + 11])

    def test_erase_text_removes_small_blobs_and_keeps_big_shapes_and_edge_touchers(self) -> None:
        w, h = 60, 40
        px = [(40, 40, 40, 255)] * (w * h)

        def paint(x0: int, y0: int, x1: int, y1: int) -> None:
            for y in range(y0, y1):
                for x in range(x0, x1):
                    px[y * w + x] = (210, 210, 210, 255)

        paint(10, 15, 14, 22)  # a letter: small, away from the edge
        paint(20, 14, 23, 20)  # another letter
        paint(30, 5, 54, 30)  # a wheel face: larger than max_dim
        paint(2, 30, 5, 36)  # a blob that touches the box edge (box starts at x = 2)
        out = sub.erase_text(px, w, (2, 4, 58, 38), 120, 10)
        for x, y in ((11, 18), (21, 16)):
            self.assertLess(out[y * w + x][0], 80, "letter removed")
        self.assertEqual(out[15 * w + 40], (210, 210, 210, 255), "the wheel face stays")
        self.assertEqual(out[32 * w + 3], (210, 210, 210, 255), "a blob cut by the box edge stays")
        self.assertEqual(out[0], px[0])


class DenylistTests(unittest.TestCase):
    def test_every_raw_flagged_file_is_hash_denylisted(self) -> None:
        for aid, name, digest in RAW_DENYLISTED:
            self.assertIn(digest, ocu.TOS_BLOCKED_SHA256S, f"{aid}/{name}")
        self.assertEqual(len({d for _, _, d in RAW_DENYLISTED}), len(RAW_DENYLISTED) - 1, "the start banner is shared by two add-ons")

    def test_license_only_swaps_are_not_denylisted(self) -> None:
        for aid, name in NOT_DENYLISTED:
            self.assertIn(aid, a.ADDON_TEXTURE_REPLACEMENTS)
            self.assertIn(name.lower(), a.ADDON_TEXTURE_REPLACEMENTS[aid])

    def test_the_gate_blocks_a_denylisted_file_by_content_not_name(self) -> None:
        # The synthetic bytes are not a denylisted file, so the gate passes them when verified.
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "puck.png"
            write_test_png(path, 4, 4, [(0, 0, 0, 255)] * 16)
            ocu.check_image_tos_gate(path, tos_verified=True)

    def test_every_cached_raw_file_matches_its_denylisted_hash(self) -> None:
        import zipfile

        checked = 0
        for aid, name, digest in RAW_DENYLISTED:
            zpath = ZIPS / f"{aid}.zip"
            if not zpath.is_file():
                continue
            with zipfile.ZipFile(zpath) as zf:
                members = [m for m in zf.namelist() if m.split("/")[-1] == name and "__MACOSX" not in m]
                self.assertTrue(members, f"{aid} has no {name}")
                self.assertEqual(hashlib.sha256(zf.read(members[0])).hexdigest(), digest, f"{aid}/{name}")
                checked += 1
        if not checked:
            self.skipTest("no wave 13 zips cached")


class StockLedgerTests(unittest.TestCase):
    def test_the_four_uploaded_images_are_registered(self) -> None:
        doc = load_json("assets/stock_textures_roblox.json")
        for name, asset_id in STOCK_IDS.items():
            self.assertEqual(doc["textures"][name], f"rbxassetid://{asset_id}")
        self.assertEqual(len(set(doc["textures"].values())), len(doc["textures"]), "no asset id is shared by two textures")

    def test_addon_sync_resolves_them_as_base_textures(self) -> None:
        ids = a.load_base_texture_ids(REPO)
        for name, asset_id in STOCK_IDS.items():
            self.assertEqual(ids[name.lower()], asset_id)


class PolicyTests(unittest.TestCase):
    def test_allowlist_and_blocklist_counts(self) -> None:
        allow = load_json("assets/addons_allowlist.json")["addons"]
        block = load_json("assets/addons_blocklist.json")
        self.assertGreaterEqual(len(allow), 186)
        self.assertEqual(len(block["blocked_ids"]), len(set(block["blocked_ids"])), "no duplicate blocked id")
        self.assertGreaterEqual(len(block["blocked_ids"]), 113)
        self.assertEqual(len(block["keywords"]), 45)
        self.assertEqual(set(allow) & set(block["blocked_ids"]), set())

    def test_wave13_entries_follow_the_policy(self) -> None:
        allow = load_json("assets/addons_allowlist.json")["addons"]
        for aid in WAVE13:
            rule = allow[aid]
            self.assertIs(rule["tos_verified"], True, aid)
            self.assertIs(rule["auto_update"], True, aid)
            self.assertNotIn("skip_icon", rule, aid)
            lic = rule["license"]
            self.assertFalse(re.search(r"(/addons/|://|\.com|\.org|\.net)", lic), lic)
            self.assertRegex(lic, r"^(GPL|CC0|CC-BY-|public|Public)")
            self.assertLessEqual(len(rule.get("designer", "").encode("utf-8")), 48, aid)
            if aid in ICON_IDS:
                self.assertEqual(rule["icon_file"], f"assets/addon_icons/{aid}.png")
                self.assertTrue((REPO / rule["icon_file"]).is_file(), aid)
            else:
                self.assertNotIn("icon_file", rule, aid)
        self.assertEqual(allow["circuit-board"]["designer"], "J.Y.Amihud")
        self.assertEqual(allow["foggy-bridge"]["license"].split(" + ")[0], "GPL", "unversioned GPL keeps the plain label")

    def test_no_blender_dumbass_credit_anywhere(self) -> None:
        for rel in ("assets/addons_allowlist.json", "assets/addons_catalog.json", "assets/CREDITS.md", "src/shared/about/CreditsData.lua"):
            text = (REPO / rel).read_text(encoding="utf-8").lower()
            self.assertNotIn("blenderdumbass", text, rel)
            self.assertNotIn("blender dumbass", text, rel)

    def test_wave13_credit_rows_exist_without_urls(self) -> None:
        text = (REPO / "assets" / "CREDITS.md").read_text(encoding="utf-8")
        section = text.split(a.ADDON_CREDITS_MARK)[1]
        for name in ("On The Beach X", "Mesa Canyon", "Foggy Bridge", "Autumn Road 2", "Months", "Circuit Board", "Icy Racing Maze",
                     "Color Road", "Nasty Void", "Sara the Racer", "Sara the Wizard", "TimTux", "Astro Flat Earth",
                     "Supertux Raceway", "BabyFBall"):
            self.assertIn(f"| {name} | ", section, name)
        self.assertNotRegex(section, r"(://|www\.|\.com\b|\.net\b|\.org\b|@)")
        head = text.split(a.ADDON_CREDITS_MARK)[0]
        for who in ("Keith333", "Bart Kelsey", "Emil Persson", "Samuncle", "Marianne Gagnon"):
            self.assertIn(who, head, who)
        for asset_id in STOCK_IDS.values():
            self.assertIn(asset_id, head)

    def test_wave13_blocklist_additions_and_held_ids(self) -> None:
        block = set(load_json("assets/addons_blocklist.json")["blocked_ids"])
        for bid in WAVE13_BLOCKED:
            self.assertIn(bid, block, bid)
        for kept in ("rainy-swamp", "old-pidgin", "old-adiumy", "old-konqi", "young-konqi", "old-gnu", "old-beastie", "beastie",
                     "hexley", "hexley--wilber-s-kart-", "old-emule", "katie_1", "minetest-sam", "ancestral-kiki", "old-kiki"):
            self.assertNotIn(kept, block, f"{kept} stays unlisted")
        allow = load_json("assets/addons_allowlist.json")["addons"]
        for bid in WAVE13_BLOCKED + ("rainy-swamp",):
            self.assertNotIn(bid, allow, bid)


class KartIdNamespaceTests(unittest.TestCase):
    """`sara-the-racer` / `sara-the-wizard` share a name with the built-in Pepper (`sara_the_racer`) and Sara (`sara_the_wizard`)."""

    def builtin_kart_ids(self) -> set[str]:
        text = (REPO / "src" / "shared" / "menu" / "CatalogData.lua").read_text(encoding="utf-8")
        return set(re.findall(r'^\s*id = "([a-z0-9_]+)",$', text, re.M))

    def test_addon_ids_never_equal_a_built_in_kart_id_under_any_normalisation(self) -> None:
        builtin = self.builtin_kart_ids()
        self.assertIn("sara_the_racer", builtin)
        self.assertIn("sara_the_wizard", builtin)
        feed = {e.id: e for e in a.parse_online_assets_xml((REPO / "assets" / "online_assets_snapshot.xml").read_text(encoding="utf-8", errors="replace"))}
        for upstream in ("sara-the-racer", "sara-the-wizard"):
            rid = feed[upstream].roblox_id
            self.assertEqual(rid, "addon_" + upstream.replace("-", "_"))
            for variant in (rid, rid.replace("_", "-"), upstream):
                self.assertNotIn(variant, builtin, f"{variant} must not be a built-in kart id")
            # The only string equal to a built-in id is the add-on id with its prefix removed: nothing may do that.
            self.assertEqual(rid[len(a.ID_PREFIX) :], upstream.replace("-", "_"))
            self.assertTrue(rid.startswith(a.ID_PREFIX))
            self.assertNotIn(rid, builtin)

    def test_no_runtime_code_strips_the_addon_prefix(self) -> None:
        for rel in ("src/shared/addons/AddonCatalog.lua", "src/server/AddonService.lua", "src/client/AddonClient.lua", "src/shared/addons/AddonKartPreview.lua"):
            text = (REPO / rel).read_text(encoding="utf-8")
            self.assertNotRegex(text, r'gsub\(\s*"\^addon_', rel)
            self.assertNotRegex(text, r"string\.sub\([^)]*#\s*\w+\.ID_PREFIX\s*\+\s*1", rel)

    def test_addon_kart_display_names_differ_from_the_built_in_ones(self) -> None:
        text = (REPO / "src" / "shared" / "menu" / "CatalogData.lua").read_text(encoding="utf-8")
        builtin_names = {n.lower() for n in re.findall(r'^\s*name = "([^"]+)",$', text, re.M)}
        self.assertTrue({"pepper", "sara"} <= builtin_names)
        for name in ("sara the racer", "sara the wizard"):
            self.assertNotIn(name, builtin_names)

    def test_sara_karts_have_no_custom_skid_so_no_sfx_key_is_needed(self) -> None:
        for upstream in ("sara-the-racer", "sara-the-wizard"):
            zpath = ZIPS / f"{upstream}.zip"
            if not zpath.is_file():
                self.skipTest("wave 13 zips not cached")
            import zipfile

            with zipfile.ZipFile(zpath) as zf:
                xml = next(zf.read(n).decode("utf-8", "replace") for n in zf.namelist() if n.endswith("kart.xml") and "__MACOSX" not in n)
            self.assertNotIn("<skid", xml, upstream)


def cached_conversion(upstream_id: str) -> a.ConversionResult:
    zpath = ZIPS / f"{upstream_id}.zip"
    if not zpath.is_file():
        raise unittest.SkipTest(f"{upstream_id}.zip is not in the wave 13 prep cache")
    feed = {e.id: e for e in a.parse_online_assets_xml((REPO / "assets" / "online_assets_snapshot.xml").read_text(encoding="utf-8", errors="replace"))}
    addon = feed.get(upstream_id)
    if addon is None:
        raise unittest.SkipTest(f"{upstream_id} is not in the add-on feed snapshot")
    return a.convert_addon_zip(zpath, addon, Path(tempfile.mkdtemp(prefix=f"wave13_{upstream_id}_")), REPO)


class ArchiveConversionTests(unittest.TestCase):
    """Every Wave 13 archive converts with 0 errors (this includes the synthetic lap walk) and ships only sanitised textures."""

    _cache: dict[str, a.ConversionResult] = {}

    def convert(self, aid: str) -> a.ConversionResult:
        if aid not in self._cache:
            self._cache[aid] = cached_conversion(aid)
        return self._cache[aid]

    def test_all_fifteen_convert_clean_and_never_ship_a_denylisted_file(self) -> None:
        deny = ocu.TOS_BLOCKED_SHA256S
        # Underwear on skin, found on 2026-12-23: the upload gate refuses a republish until this sheet has a replacement.
        open_cases = {("sara-the-wizard", "stkkart_textileSara.png")}
        for aid in WAVE13:
            res = self.convert(aid)
            self.assertTrue(res.ok, f"{aid}: {res.error}")
            self.assertEqual(res.error, "", aid)
            self.assertLessEqual(len(res.visuals), 1500, aid)
            self.assertLessEqual(sum(int(v.get("triangles") or 0) for v in res.visuals), 400000, aid)
            for tex in res.textures:
                p = Path(tex)
                if p.suffix.lower() in (".png", ".jpg", ".jpeg") and p.is_file():
                    denied = hashlib.sha256(p.read_bytes()).hexdigest() in deny
                    self.assertEqual(denied, (aid, p.name) in open_cases, f"{aid}/{p.name}")
                    size = a.image_size(p)
                    self.assertTrue(size is None or max(size) < a.MAX_UPLOAD_IMAGE_PX, f"{aid}/{p.name}")

    def test_stock_uploads_remove_the_flat_tint_warnings(self) -> None:
        for aid in ("foggy-bridge", "mesa-canyon", "on-the-beach-x", "supertux-raceway"):
            res = self.convert(aid)
            self.assertFalse([w for w in res.warnings if "flat tint" in w], f"{aid}: {res.warnings}")

    def test_replacements_are_reported_for_each_replaced_archive(self) -> None:
        for aid, files in a.ADDON_TEXTURE_REPLACEMENTS.items():
            if not (ZIPS / f"{aid}.zip").is_file() or aid in ("shifting-sands--timewarp-", "supertournament-field"):
                continue
            res = self.convert(aid)
            hits = [w for w in res.warnings if w.startswith("ToS replacement:")]
            self.assertGreaterEqual(len(hits), len(files), aid)

    def test_astro_flat_earth_caption_is_gone_and_maps_are_small_enough(self) -> None:
        res = self.convert("astro-flat-earth")
        src = Path(res.work_dir) / "src"
        for name in ("flat earth.png", "flat earth2.png"):
            w, h, px = sub.read_png(src / name)
            self.assertEqual((w, h), (1024, 525))
            for x in range(915, 1018):
                self.assertEqual(px[500 * w + x], px[493 * w + x], f"{name}: caption rows copy the clean row above")

    def test_sara_textures_are_clean_where_the_caption_and_plate_were(self) -> None:
        racer = Path(self.convert("sara-the-racer").work_dir) / "src" / "stkkart_wheel_a.png"
        w, h, px = sub.read_png(racer)
        for x in range(100, 246):
            self.assertEqual(px[178 * w + x], px[189 * w + x], "caption rows copy the clean row below")
        wizard = Path(self.convert("sara-the-wizard").work_dir) / "src" / "stkkart_snowMobileMain.png"
        w, h, px = sub.read_png(wizard)
        self.assertEqual({px[700 * w + x][:3] for x in range(845, 984)}, {(236, 236, 236)}, "licence plate interior is blank")


if __name__ == "__main__":
    unittest.main()
