# tools/stk2rbx/test_wave12_texture_replacements.py
# SPDX-License-Identifier: GPL-3.0-or-later
"""Wave 12: neutral replacements for ToS-flagged add-on textures, the upload size guard and the wave's policy files.

* `shifting-sands--timewarp-` wears `stkflag_stkVertical_a.png` (the SUPER TUX KART logo flag) and
  `supertournament-field` a `Logo.jpg` banner reading "STK / SuperTournament". `ADDON_TEXTURE_REPLACEMENTS` overwrites the
  *extracted* copy during conversion, so the upstream archive is never edited and the raw file is never uploaded.
* `shifting-sands--timewarp-` also ships `gfx_sandAnimated_a.png` (256 x 4096, a 16-frame stepped strip). Open Cloud only
  refuses images of 8000 px or more on a side, so it uploads as it is; the guard fails a conversion that would not.

The synthetic tests run anywhere. The `*_archive` ones convert the real upstream zips when they are cached under
build/wave12_preview/_zips (the prep cache) and skip otherwise.
"""

from __future__ import annotations

import hashlib
import json
import struct
import tempfile
import unittest
import zipfile
from pathlib import Path
from typing import Any, Optional
from unittest import mock

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx import open_cloud_upload as ocu
from tools.stk2rbx import substitute_textures as sub
from tools.stk2rbx.test_valley_zipper_cave import chunk_bounds, pad_exposure, stk_triangles

REPO = Path(__file__).resolve().parents[2]
ZIPS = REPO / "build" / "wave12_preview" / "_zips"
FLAG_ID = "shifting-sands--timewarp-"
FLAG_NAME = "stkflag_stkVertical_a.png"
BANNER_ID = "supertournament-field"
BANNER_NAME = "Logo.jpg"
LOGO_JPG_SHA256 = "1f0a6971ee7b35b4bc593ec485ee750d12f4148ca28de8e47b192405afb855c8"
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


def fake_jpeg(width: int, height: int) -> bytes:
    """A JPEG that is only a header: SOI, a baseline SOF0 with the size, and EOI (enough for `image_size`)."""
    sof = b"\xff\xc0" + struct.pack(">HBHHB", 17, 8, height, width, 3) + b"\x01\x11\x00\x02\x11\x01\x03\x11\x01"
    return b"\xff\xd8" + b"\xff\xe0\x00\x04\x4a\x46" + sof + b"\xff\xd9"


def header_only_png(width: int, height: int) -> bytes:
    """A PNG signature + IHDR chunk with the given size (no pixels): what `image_size` and the size guard read."""
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return PNG_SIGNATURE + struct.pack(">I", len(ihdr)) + b"IHDR" + ihdr + b"\x00\x00\x00\x00"


def alpha_of(path: Path) -> list[list[int]]:
    got = a._png_alpha_rows(path, 1 << 22)
    assert got is not None
    return [list(r) for r in got[1]]


class ReplacementTableTests(unittest.TestCase):
    def test_keys_are_lower_case_and_kinds_exist(self) -> None:
        """`apply_texture_replacements` compares `name.lower()`: a key with a capital letter could never match."""
        for addon_id, files in a.ADDON_TEXTURE_REPLACEMENTS.items():
            for name, kind in files.items():
                self.assertEqual(name, name.lower(), f"{addon_id}/{name}")
                base = kind.partition(":")[0]  # a kind may carry arguments after a colon (Wave 13)
                self.assertTrue(hasattr(sub, base), f"{addon_id}/{name}: substitute_textures.{base} is missing")

    def test_both_wave12_files_are_covered(self) -> None:
        self.assertEqual(a.ADDON_TEXTURE_REPLACEMENTS[FLAG_ID], {FLAG_NAME.lower(): "plain_flag"})
        self.assertEqual(a.ADDON_TEXTURE_REPLACEMENTS[BANNER_ID], {BANNER_NAME.lower(): "plain_banner"})

    def test_raw_logo_banner_is_hash_denylisted(self) -> None:
        self.assertIn(LOGO_JPG_SHA256, ocu.TOS_BLOCKED_SHA256S)


class ImageSizeTests(unittest.TestCase):
    def test_png_and_jpeg_sizes_are_read_from_the_header(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            png, jpg, junk = Path(tmp) / "a.png", Path(tmp) / "b.jpg", Path(tmp) / "c.png"
            png.write_bytes(header_only_png(256, 4096))
            jpg.write_bytes(fake_jpeg(1021, 574))
            junk.write_bytes(b"not an image")
            self.assertEqual(a.image_size(png), (256, 4096))
            self.assertEqual(a.image_size(jpg), (1021, 574))
            self.assertIsNone(a.image_size(junk))
            self.assertIsNone(a.image_size(Path(tmp) / "missing.png"))


class ApplyReplacementTests(unittest.TestCase):
    def make_archive(self, tmp: Path, flag_alpha: list[int]) -> Path:
        """A zip with a logo flag (RGBA, the given alpha per column) and a header-only logo JPEG, plus a bystander."""
        work = tmp / "build"
        work.mkdir()
        w, h = len(flag_alpha), 8
        sub.write_png(work / FLAG_NAME, w, h, [(200, 30, 30, flag_alpha[x]) for _ in range(h) for x in range(w)])
        (work / BANNER_NAME).write_bytes(fake_jpeg(1021, 574))
        sub.write_png(work / "keep.png", 4, 4, [(9, 8, 7, 255)] * 16)
        zpath = tmp / "pack.zip"
        with zipfile.ZipFile(zpath, "w") as z:
            for p in sorted(work.iterdir()):
                z.write(p, f"pack/{p.name}")
        return zpath

    def extract(self, zpath: Path, tmp: Path) -> Path:
        dest = tmp / "src"
        a.safe_extract(zpath, dest)
        return dest

    def test_flag_keeps_size_and_alpha_and_loses_the_logo(self) -> None:
        with tempfile.TemporaryDirectory() as t:
            tmp = Path(t)
            alpha = [0, 0, 255, 255, 255, 255, 255, 255, 0, 0]
            src = self.extract(self.make_archive(tmp, alpha), tmp)
            # the real table owns one name per add-on; build a one-off table for the synthetic archive
            with mock.patch.dict(a.ADDON_TEXTURE_REPLACEMENTS, {"synthetic": {FLAG_NAME.lower(): "plain_flag", BANNER_NAME.lower(): "plain_banner"}}):
                warns = a.apply_texture_replacements("synthetic", src)
            self.assertEqual(len(warns), 2)
            flag = src / "pack" / FLAG_NAME
            self.assertEqual(flag.read_bytes()[:8], PNG_SIGNATURE)
            self.assertEqual(a.image_size(flag), (len(alpha), 8))
            self.assertEqual(alpha_of(flag)[0], alpha, "the cut-out silhouette survives")
            self.assertNotIn((200, 30, 30), self.rgb_set(flag), "the logo colour is gone")

    def rgb_set(self, path: Path) -> set[tuple[int, int, int]]:
        import zlib

        data = path.read_bytes()
        pos, idat = 8, b""
        w = h = 0
        while pos + 8 <= len(data):
            length = int.from_bytes(data[pos : pos + 4], "big")
            kind, body = data[pos + 4 : pos + 8], data[pos + 8 : pos + 8 + length]
            if kind == b"IHDR":
                w, h = int.from_bytes(body[0:4], "big"), int.from_bytes(body[4:8], "big")
            elif kind == b"IDAT":
                idat += body
            pos += 12 + length
        raw = zlib.decompress(idat)  # write_png: filter 0, RGBA 8-bit
        out = set()
        for y in range(h):
            row = raw[y * (1 + 4 * w) + 1 : (y + 1) * (1 + 4 * w)]
            out |= {(row[i], row[i + 1], row[i + 2]) for i in range(0, len(row), 4)}
        return out

    def test_jpg_name_gets_png_bytes_with_the_same_size(self) -> None:
        with tempfile.TemporaryDirectory() as t:
            tmp = Path(t)
            src = self.extract(self.make_archive(tmp, [255] * 6), tmp)
            with mock.patch.dict(a.ADDON_TEXTURE_REPLACEMENTS, {"synthetic": {BANNER_NAME.lower(): "plain_banner"}}):
                a.apply_texture_replacements("synthetic", src)
            banner = src / "pack" / BANNER_NAME
            self.assertEqual(banner.read_bytes()[:8], PNG_SIGNATURE, "meshes still name Logo.jpg, the bytes are a PNG")
            self.assertEqual(a.image_size(banner), (1021, 574))
            self.assertTrue(set(alpha_of(banner)[0]) == {255})
            self.assertEqual((src / "pack" / "keep.png").read_bytes()[:8], PNG_SIGNATURE, "bystanders are untouched")

    def test_upstream_zip_is_never_modified(self) -> None:
        with tempfile.TemporaryDirectory() as t:
            tmp = Path(t)
            zpath = self.make_archive(tmp, [255] * 6)
            before = hashlib.sha256(zpath.read_bytes()).hexdigest()
            src = self.extract(zpath, tmp)
            with mock.patch.dict(a.ADDON_TEXTURE_REPLACEMENTS, {"synthetic": {FLAG_NAME.lower(): "plain_flag"}}):
                a.apply_texture_replacements("synthetic", src)
            self.assertEqual(hashlib.sha256(zpath.read_bytes()).hexdigest(), before)
            with zipfile.ZipFile(zpath) as z:  # and the archived flag still is the original red one
                self.assertEqual(z.read(f"pack/{FLAG_NAME}")[:8], PNG_SIGNATURE)

    def test_other_add_ons_and_missing_targets(self) -> None:
        with tempfile.TemporaryDirectory() as t:
            tmp = Path(t)
            src = self.extract(self.make_archive(tmp, [255] * 6), tmp)
            self.assertEqual(a.apply_texture_replacements("not-in-the-table", src), [])
            with mock.patch.dict(a.ADDON_TEXTURE_REPLACEMENTS, {"synthetic": {"renamed_upstream.png": "plain_flag"}}):
                with self.assertRaisesRegex(ValueError, "not found in the archive"):
                    a.apply_texture_replacements("synthetic", src)

    def test_unreadable_target_fails_loudly(self) -> None:
        with tempfile.TemporaryDirectory() as t:
            tmp = Path(t)
            src = tmp / "src"
            src.mkdir()
            (src / FLAG_NAME).write_bytes(b"corrupt")
            with mock.patch.dict(a.ADDON_TEXTURE_REPLACEMENTS, {"synthetic": {FLAG_NAME.lower(): "plain_flag"}}):
                with self.assertRaisesRegex(ValueError, "not a readable PNG/JPEG"):
                    a.apply_texture_replacements("synthetic", src)

    def test_replacements_carry_no_lettering_or_emblem(self) -> None:
        """The neutral flag is two flat tones and the banner a vertical gradient with a frame: no glyph or logo colours."""
        flag = sub.plain_flag(40, 20)
        self.assertEqual(len({p[:3] for p in flag}), 2)
        banner = sub.plain_banner(200, 100)
        mid_row = banner[50 * 200 : 51 * 200]
        interior = {p[:3] for p in mid_row[20:180]}
        self.assertEqual(len(interior), 1, "no text or emblem across the middle of the banner")


class OversizeGuardTests(unittest.TestCase):
    def test_sand_strip_is_inside_the_open_cloud_limit(self) -> None:
        """gfx_sandAnimated_a.png (256 x 4096) uploads as it is: Image uploads fail only from 8000 px on a side."""
        with tempfile.TemporaryDirectory() as t:
            (Path(t) / "gfx_sandAnimated_a.png").write_bytes(header_only_png(256, 4096))
            (Path(t) / "ground.png").write_bytes(header_only_png(4096, 4096))
            self.assertEqual(a.oversize_images(Path(t)), [])

    def test_an_image_over_the_limit_is_reported(self) -> None:
        with tempfile.TemporaryDirectory() as t:
            (Path(t) / "huge.png").write_bytes(header_only_png(256, a.MAX_UPLOAD_IMAGE_PX))
            (Path(t) / "._huge.png").write_bytes(header_only_png(9000, 9000))
            self.assertEqual(a.oversize_images(Path(t)), [f"huge.png 256x{a.MAX_UPLOAD_IMAGE_PX}"])


class UploadContentTypeTests(unittest.TestCase):
    def sent_type(self, name: str, data: bytes) -> str:
        with tempfile.TemporaryDirectory() as t:
            path = Path(t) / name
            path.write_bytes(data)
            with mock.patch.object(a, "upload_asset", return_value="1") as up, mock.patch.object(ocu, "check_image_tos_gate"):
                a.upload_image("key", "x", path)
            return up.call_args.args[4]

    def test_png_bytes_under_a_jpg_name_upload_as_png(self) -> None:
        self.assertEqual(self.sent_type("Logo.jpg", header_only_png(4, 4)), "image/png")

    def test_real_jpegs_and_pngs_keep_their_type(self) -> None:
        self.assertEqual(self.sent_type("a.jpg", fake_jpeg(4, 4)), "image/jpeg")
        self.assertEqual(self.sent_type("a.png", header_only_png(4, 4)), "image/png")


class Wave12PolicyTests(unittest.TestCase):
    def load(self, name: str) -> dict[str, Any]:
        return json.loads((REPO / "assets" / name).read_text(encoding="utf-8"))

    def test_held_add_ons_stay_out_and_the_replacement_ids_are_allowlisted(self) -> None:
        allow = self.load("addons_allowlist.json")["addons"]
        for held in ("ancestral-nolok_1", "rainy-swamp", "dune_buggy"):
            self.assertNotIn(held, allow, held)
        quarantined = {"on-an-iceberg"}  # prepared, then withdrawn for nudity on two skin sheets
        self.assertEqual(quarantined & set(allow), set())
        for addon_id in set(a.ADDON_TEXTURE_REPLACEMENTS) - quarantined:
            self.assertIn(addon_id, allow)
        self.assertEqual(allow["tux-3000"]["designer"], "Julian Schönbächler & Typhon306")
        self.assertEqual(allow["timothy--character-template-"]["license"], "Public Domain")
        for aid, rule in allow.items():
            self.assertIs(rule["tos_verified"], True, aid)
            self.assertFalse(a.is_raw_license_path(rule["license"]), aid)
            self.assertLessEqual(len(rule.get("designer", "").encode("utf-8")), 48, aid)

    def test_wave12_blocks_and_nothing_allowlisted_is_blocked(self) -> None:
        block = self.load("addons_blocklist.json")["blocked_ids"]
        for aid in ("mozilla--2023-", "licar", "cyberkart_3", "alunya-the-cat", "bublle-racer", "quad-rider",
                    "mike-fast-from-moria-s-race", "moria-on-neonspeedster", "fredy-funny-from-moria-s-race",
                    "sharon-from-moria-s-race"):
            self.assertIn(aid, block)
        for kept in ("old-konqi", "old-pidgin", "beastie", "hexley", "katie_1", "ancestral-kiki", "old-kiki"):
            self.assertNotIn(kept, block, f"{kept} stays allowed, as in Waves 9 and 11")
        self.assertEqual(len(block), len(set(block)))
        self.assertFalse(set(block) & set(self.load("addons_allowlist.json")["addons"]))


def cached_conversion(upstream_id: str) -> a.ConversionResult:
    zpath = ZIPS / f"{upstream_id}.zip"
    if not zpath.is_file():
        raise unittest.SkipTest(f"{upstream_id}.zip is not in the wave 12 prep cache")
    feed = {
        e.id: e
        for e in a.parse_online_assets_xml((REPO / "assets" / "online_assets_snapshot.xml").read_text(encoding="utf-8", errors="replace"))
    }
    addon = feed.get(upstream_id)
    if addon is None:
        raise unittest.SkipTest(f"{upstream_id} is not in the add-on feed snapshot")
    return a.convert_addon_zip(zpath, addon, Path(tempfile.mkdtemp(prefix=f"wave12_{upstream_id}_")), REPO)


class ShiftingSandsArchiveTests(unittest.TestCase):
    _res: Optional[a.ConversionResult] = None

    @classmethod
    def setUpClass(cls) -> None:
        cls._res = cached_conversion(FLAG_ID)

    def test_converts_with_the_logo_flag_replaced(self) -> None:
        res = self._res
        assert res is not None
        self.assertTrue(res.ok, res.error)
        self.assertTrue(any(w.startswith("ToS replacement: " + FLAG_NAME) for w in res.warnings), res.warnings)
        flag = Path(res.work_dir) / "src" / FLAG_NAME
        self.assertEqual(a.image_size(flag), (512, 1024))
        self.assertTrue(any(Path(t).name == FLAG_NAME for t in res.textures), "the replacement is what gets uploaded")
        self.assertNotEqual(hashlib.sha256(flag.read_bytes()).hexdigest(), "52e2d668b820bd4d38b59d8a7ac83612ca9d6252939ad6f77b826dafcb35e6ad")

    def test_sand_strip_converts_and_is_within_the_upload_limit(self) -> None:
        res = self._res
        assert res is not None
        strip = next(Path(t) for t in res.textures if Path(t).name == "gfx_sandAnimated_a.png")
        self.assertEqual(a.image_size(strip), (256, 4096))
        self.assertLess(max(a.image_size(strip) or (0, 0)), a.MAX_UPLOAD_IMAGE_PX)

    def test_orange_booster_pads_are_mostly_the_surface_a_wheel_ray_meets(self) -> None:
        """The real zipper is `stkflag_orangeBooster_a.png` (zipper.png / zipper-effect.png are only decoration). The
        converter never extrudes this track's collision into prisms, so nothing is buried by a face-down winding; where a
        pad is partly covered the upstream ramp mesh (`xx-18.jpg`) rises over it."""
        res = self._res
        assert res is not None
        pads = [c for c in res.collision_chunks if c["material"].lower() == "stkflag_orangebooster_a.png"]
        self.assertEqual(len(pads), 16)
        all_tris = stk_triangles(res.collision_chunks)
        exposure = [pad_exposure(all_tris, c) for c in pads]
        self.assertGreaterEqual(sum(1 for e in exposure if e >= 0.6), 14, exposure)
        quads = res.metadata["trackData"]["drivelineQuadCenters"]
        for c in pads:
            lo, hi = chunk_bounds(c)
            cx, cz = (lo[0] + hi[0]) / 2, (lo[2] + hi[2]) / 2
            self.assertLess(min(((q["x"] - cx) ** 2 + (q["z"] - cz) ** 2) ** 0.5 for q in quads), 9.0, "reachable from the driveline")

    def test_laps_finish_without_the_ctf_script(self) -> None:
        """The synthetic lap walk (0.25 m / 1.5 m) runs inside convert_addon_zip; scripting.as only filters CTF objects."""
        res = self._res
        assert res is not None
        self.assertTrue((Path(res.work_dir) / "src" / "scripting.as").is_file())
        self.assertGreaterEqual(len(res.metadata["trackData"]["checkpoints"]), 2)


class SuperTournamentArchiveTests(unittest.TestCase):
    _res: Optional[a.ConversionResult] = None

    @classmethod
    def setUpClass(cls) -> None:
        cls._res = cached_conversion(BANNER_ID)

    def test_banner_replaced_and_soccer_field_converts(self) -> None:
        res = self._res
        assert res is not None
        self.assertTrue(res.ok, res.error)
        self.assertEqual(res.kind, "soccer")
        banner = Path(res.work_dir) / "src" / BANNER_NAME
        self.assertEqual(banner.read_bytes()[:8], PNG_SIGNATURE)
        self.assertEqual(a.image_size(banner), (1021, 574))
        self.assertNotEqual(hashlib.sha256(banner.read_bytes()).hexdigest(), LOGO_JPG_SHA256)

    def test_zipper_pads_are_reachable_on_the_pitch(self) -> None:
        res = self._res
        assert res is not None
        pads = [c for c in res.collision_chunks if c["material"] == "zipper.png"]
        self.assertGreaterEqual(len(pads), 2)
        all_tris = stk_triangles(res.collision_chunks)
        for c in pads:
            self.assertGreaterEqual(pad_exposure(all_tris, c), 0.9)


if __name__ == "__main__":
    unittest.main()
