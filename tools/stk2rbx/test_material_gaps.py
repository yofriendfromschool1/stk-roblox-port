# SPDX-License-Identifier: GPL-3.0-or-later
"""Vertex colours on textured meshes, `mask=` cutouts and the old alpha flags (cz45-hillside, old-zen-garden-0-8-x,
on-an-iceberg)."""

from __future__ import annotations

import json
import struct
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path
from unittest import mock

from tools.stk2rbx import addon_sync as a
from tools.stk2rbx import track_emit as T
from tools.stk2rbx.jpeg_reader import decode_jpeg_rgba
from tools.stk2rbx.kart_emit import RbxSubmeshGeom, SpmSubmeshGeom
from tools.stk2rbx.mesh_split import split_by_tint, triangle_count
from tools.stk2rbx.splat_baker import decode_image_rgba
from tools.stk2rbx.substitute_textures import write_png

WHITE, GREEN, BROWN = (255, 255, 255), (16, 121, 0), (112, 42, 24)


def strip(colors: list[tuple[int, int, int]], texture: str = "floras.png") -> SpmSubmeshGeom:
    """One separate triangle per colour, side by side."""
    pos, col = [], []
    for i, c in enumerate(colors):
        pos += [(i * 2.0, 0.0, 0.0), (i * 2.0, 0.0, 1.0), (i * 2.0 + 1.0, 0.0, 0.0)]
        col += [c] * 3
    n = len(pos)
    return SpmSubmeshGeom(
        submesh_index=0, material_id=0, texture_1=texture, texture_2="", positions_stk=pos,
        normals_stk=[(0.0, 1.0, 0.0)] * n, uv1=[(0.5, 0.5)] * n, indices_stk=list(range(n)),
        bbox_min_stk=(0.0, 0.0, 0.0), bbox_max_stk=(len(colors) * 2.0, 0.0, 1.0), vcolors_srgb=col,
    )


def glb_colors(path: str) -> list[tuple[int, ...]]:
    data = Path(path).read_bytes()
    n = struct.unpack("<I", data[12:16])[0]
    doc = json.loads(data[20 : 20 + n])
    index = doc["meshes"][0]["primitives"][0]["attributes"].get("COLOR_0")
    if index is None:
        return []
    acc = doc["accessors"][index]
    view = doc["bufferViews"][acc["bufferView"]]
    start = 28 + n + view.get("byteOffset", 0) + acc.get("byteOffset", 0)
    return [tuple(data[start + 4 * i : start + 4 * i + 3]) for i in range(acc["count"])]


class VertexColourTest(unittest.TestCase):
    def export(self, sub: SpmSubmeshGeom, cutout: bool, keep: bool = True, tint: bool = True) -> list[dict]:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        mesh = mock.Mock()
        mesh.submeshes = [sub]
        with mock.patch.object(T, "read_spm_mesh", return_value=mesh):
            return T._export_spm_submeshes(
                Path("x.spm"), Path(tmp.name), prefix="P", keep_vertex_colors=keep, is_cutout=lambda _t: cutout,
                takes_tint=lambda _t: tint,
            )

    def test_the_tint_is_reencoded_because_stk_multiplies_in_linear_light(self) -> None:
        self.assertEqual(T.linear_tint_to_srgb((0, 255, 55)), (0, 255, 128))

    def test_white_paint_and_built_in_tracks_are_left_alone(self) -> None:
        self.assertIsNone(T.textured_vertex_tint(strip([WHITE, (250, 255, 246)])))
        self.assertIsNone(T.textured_vertex_tint(strip([GREEN], texture="")))  # untextured: its own path
        entry = self.export(strip([GREEN, BROWN]), cutout=False, keep=False)[0]
        self.assertNotIn("textured_vertex_colors", entry)
        self.assertEqual(glb_colors(entry["glb_file"]), [])

    def test_an_opaque_textured_mesh_keeps_its_colours_in_the_glb(self) -> None:
        entries = self.export(strip([GREEN, WHITE, BROWN]), cutout=False)
        self.assertEqual(len(entries), 1)
        self.assertTrue(entries[0]["textured_vertex_colors"])
        got = set(glb_colors(entries[0]["glb_file"]))
        self.assertEqual(got, {T.linear_tint_to_srgb(c) for c in (GREEN, WHITE, BROWN)})

    def test_a_cutout_is_split_into_one_part_per_tint(self) -> None:
        entries = self.export(strip([GREEN, BROWN, GREEN, (18, 119, 2)]), cutout=True)
        self.assertEqual([e["triangle_count"] for e in entries], [3, 1])
        self.assertEqual(entries[1]["surface_tint"], list(T.linear_tint_to_srgb(BROWN)))
        self.assertEqual(len({e["part_name"] for e in entries}), 2)
        for e in entries:
            self.assertEqual(glb_colors(e["glb_file"]), [])  # a SurfaceAppearance would ignore them

    def test_wind_weights_of_the_grass_shader_are_not_a_tint(self) -> None:
        entry = self.export(strip([GREEN, BROWN]), cutout=True, tint=False)[0]
        self.assertNotIn("surface_tint", entry)
        self.assertNotIn("textured_vertex_colors", entry)
        for shader in ("grass", "decal", "displace", "roadblending"):
            self.assertIn(shader, a.UNTINTED_SHADERS)
        for shader in ("solid", "alphatest", "alphablend", "unlit", "normalmap"):
            self.assertNotIn(shader, a.UNTINTED_SHADERS)

    def test_grey_paint_on_leaves_is_wind_not_colour(self) -> None:
        grey = strip([(0, 0, 0), (90, 90, 90), WHITE])
        leaf = self.export(grey, cutout=True)
        self.assertEqual(len(leaf), 1)
        self.assertNotIn("surface_tint", leaf[0])
        self.assertEqual(glb_colors(leaf[0]["glb_file"]), [])
        self.assertTrue(self.export(grey, cutout=False)[0]["textured_vertex_colors"])  # baked shading on a wall stays

    def test_split_by_tint_keeps_every_triangle_and_caps_the_groups(self) -> None:
        colors = [(i * 25, 255 - i * 25, 0) for i in range(10)]
        sub = strip(colors)
        rbx = RbxSubmeshGeom(
            texture_1="t", texture_2="", positions_studs=sub.positions_stk, normals_rbx=sub.normals_stk, uv1=sub.uv1,
            indices_rbx=sub.indices_stk, bbox_min_studs=(0, 0, 0), bbox_max_studs=(1, 1, 1), colors=sub.vcolors_srgb,
        )
        groups = split_by_tint(rbx, 4)
        self.assertEqual(len(groups), 4)
        self.assertEqual(sum(triangle_count(g) for _, g in groups), 10)
        self.assertEqual(len(split_by_tint(rbx, 1)), 1)


class AppearanceTest(unittest.TestCase):
    def context(self, root: Path) -> a.VisualContext:
        return a.VisualContext(root, None, root, a.ConversionResult(True, "x"))

    def test_attributes_and_serialized_tint(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_png(root / "leaf.png", 2, 1, [(0, 255, 0, 255), (0, 0, 0, 0)])
            (root / "materials.xml").write_text('<materials><material name="leaf.png" shader="alphatest"/></materials>')
            ctx = self.context(root)
            base = {"part_name": "P", "size_studs": [1, 1, 1], "triangle_count": 1, "glb_file": "p.glb"}
            identity = [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
            ctx.add({**base, "texture_1": "leaf.png", "surface_tint": [10, 200, 30]}, "A", [0, 0, 0], identity)
            attrs = ctx.res.visuals[-1]["attrs"]
            self.assertEqual((attrs["AlphaMode"], attrs["TintR"], attrs["TintG"], attrs["TintB"]), (1, 10, 200, 30))
            xml = a._alpha_surface_appearance({**attrs, "TextureImageId": "123"}, lambda: "R1")
            color = ET.fromstring(xml).find(".//Color3[@name='Color']")
            assert color is not None
            self.assertAlmostEqual(float(color.findtext("G") or 0), 200 / 255, places=5)
            self.assertNotIn("Color3", a._alpha_surface_appearance({"AlphaMode": 1, "TextureImageId": "123"}, lambda: "R"))

            write_png(root / "road.png", 1, 1, [(90, 90, 90, 255)])
            ctx.add({**base, "texture_1": "road.png", "textured_vertex_colors": True}, "B", [0, 0, 0], identity)
            road = ctx.res.visuals[-1]
            self.assertTrue(road["attrs"]["VertexColors"])
            self.assertEqual(road["texture"], "road.png")  # the texture stays: the colours multiply it


class OldMaterialFlagsTest(unittest.TestCase):
    def flags(self, attrs: str) -> str:
        return a.legacy_compositing(ET.fromstring(f"<material name='x.png' {attrs}/>"))

    def test_flags_follow_material_cpp(self) -> None:
        self.assertEqual(self.flags('alpha="Y"'), "blend")
        self.assertEqual(self.flags('transparency="Y"'), "test")
        self.assertEqual(self.flags('additive="Y"'), "blend")  # alphablend, not additive
        self.assertEqual(self.flags('transparency="Y" alpha="Y"'), "blend")
        self.assertEqual(self.flags('alpha="N"'), "")
        self.assertEqual(self.flags('alpha="Y" shader="solid"'), "")

    def test_explicit_compositing_wins(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "materials.xml").write_text(
                '<materials><material name="Aurora.png" alpha="Y"/><material name="b.png" alpha="Y" compositing="test"/>'
                "</materials>"
            )
            meta = a.load_material_meta(root, None)
            self.assertEqual(meta["aurora.png"]["compositing"], "blend")
            self.assertEqual(meta["b.png"]["compositing"], "test")


class MaskTest(unittest.TestCase):
    def test_mask_red_becomes_alpha(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_png(root / "Leaves.png", 2, 2, [(10, 20, 30, 255)] * 4)
            write_png(root / "leaves_alpha.png", 1, 2, [(255, 0, 0, 255), (0, 255, 255, 255)])  # smaller: scaled
            mats = {"leaves.png": {"mask": "leaves_alpha.png", "compositing": "blend"}, "gone.png": {"mask": "x.png"}}
            got = a.merge_mask_textures(root, None, mats, {})
            self.assertEqual(got, {"leaves.png": "leaves_masked.png"})
            merged = decode_image_rgba(root / "leaves_masked.png")
            self.assertEqual(bytes(merged.rgba), bytes([10, 20, 30, 255] * 2 + [10, 20, 30, 0] * 2))
            self.assertTrue(a.is_translucent(mats["leaves.png"], root / "leaves_masked.png"))

    def test_a_missing_mask_comes_from_stock_only_with_a_grant(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root, assets = Path(tmp) / "addon", Path(tmp) / "stk"
            (assets / "textures").mkdir(parents=True)
            root.mkdir()
            write_png(root / "leaves.png", 1, 1, [(1, 2, 3, 255)])
            write_png(assets / "textures" / "leaves_alpha.png", 1, 1, [(0, 0, 0, 255)])
            mats = {"leaves.png": {"mask": "leaves_alpha.png", "compositing": "blend"}}
            (assets / "textures" / "licenses.txt").write_text("Files:\n other.png\n")
            self.assertEqual(a.merge_mask_textures(root, assets, mats, {}), {})
            (assets / "textures" / "licenses.txt").write_text("Files:\n leaves_alpha.png\n")
            self.assertEqual(a.merge_mask_textures(root, assets, mats, {}), {"leaves.png": "leaves_masked.png"})

    def test_a_stock_texture_uses_the_uploaded_merged_version(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mats = {"coniferous_tree.jpg": {"mask": "coniferous_tree_alpha.jpg", "shader": "alphatest"}}
            self.assertEqual(
                a.merge_mask_textures(Path(tmp), None, mats, {"coniferous_tree_masked.png": "1"}),
                {"coniferous_tree.jpg": "coniferous_tree_masked.png"},
            )
            self.assertEqual(a.merge_mask_textures(Path(tmp), None, mats, {}), {})


class JpegReaderTest(unittest.TestCase):
    """The Linux publisher's decoder against the platform's own (Windows only), and its refusals."""

    def test_matches_the_system_decoder(self) -> None:
        import sys

        source = Path(__file__).resolve().parents[3] / "stk-assets" / "textures" / "palmtree3_alpha.jpg"
        if sys.platform != "win32" or not source.is_file():
            self.skipTest("needs Windows and stk-assets")
        width, height, mine = decode_jpeg_rgba(source.read_bytes())
        system = decode_image_rgba(source)
        self.assertEqual((width, height), (system.width, system.height))
        diffs = [abs(x - y) for x, y in zip(mine[0::4], system.rgba[0::4])]
        self.assertLess(sum(diffs) / len(diffs), 1.5)

    def test_refuses_what_it_cannot_read(self) -> None:
        with self.assertRaises(ValueError):
            decode_jpeg_rgba(b"\x89PNG")
        progressive = b"\xff\xd8\xff\xc2\x00\x0b\x08\x00\x08\x00\x08\x01\x01\x11\x00"
        with self.assertRaises(ValueError):
            decode_jpeg_rgba(progressive)


if __name__ == "__main__":
    unittest.main()
