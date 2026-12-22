# SPDX-License-Identifier: GPL-3.0-or-later
"""Blitz3D (`.b3d`) reader: synthetic byte fixtures, plus an alignment check on a cached real archive."""

from __future__ import annotations

import math
import struct
import tempfile
import unittest
import zipfile
from pathlib import Path
import xml.etree.ElementTree as ET

from tools.stk2rbx import b3d_reader as B
from tools.stk2rbx.kart_emit import convert_submesh_to_rbx, read_spm_mesh, verify_submesh_outward_winding

REPO_ROOT = Path(__file__).resolve().parents[2]
NO_TURN = (1.0, 0.0, 0.0, 0.0)


def chunk(tag: str, payload: bytes) -> bytes:
    return tag.encode("ascii") + struct.pack("<i", len(payload)) + payload


def cstr(text: str) -> bytes:
    return text.encode("utf-8") + b"\x00"


def texs(*textures: tuple) -> bytes:
    """(name, flags, x scale, y scale)"""
    return chunk("TEXS", b"".join(cstr(n) + struct.pack("<ii5f", f, 2, 0, 0, sx, sy, 0) for n, f, sx, sy in textures))


def brus(slots: int, *brushes: tuple) -> bytes:
    """(rgba, texture ids)"""
    body = struct.pack("<i", slots)
    for rgba, ids in brushes:
        body += cstr("brush") + struct.pack("<5fii", *rgba, 0.0, 1, 0) + struct.pack(f"<{slots}i", *ids)
    return chunk("BRUS", body)


def node(children: bytes = b"", position=(0, 0, 0), scale=(1, 1, 1), rotation=NO_TURN, name: str = "n") -> bytes:
    return chunk("NODE", cstr(name) + struct.pack("<10f", *position, *scale, *rotation) + children)


def vrts(rows, flags: int = 0, sets: int = 1, size: int = 2) -> bytes:
    return chunk("VRTS", struct.pack("<iii", flags, sets, size) + b"".join(struct.pack(f"<{len(r)}f", *r) for r in rows))


def tris(brush: int, *indices: int) -> bytes:
    return chunk("TRIS", struct.pack(f"<i{len(indices)}i", brush, *indices))


def mesh(brush: int, *parts: bytes) -> bytes:
    return chunk("MESH", struct.pack("<i", brush) + b"".join(parts))


def b3d(*chunks: bytes, version: int = 1) -> bytes:
    return chunk("BB3D", struct.pack("<i", version) + b"".join(chunks))


# A floor triangle facing +Y in STK (Irrlicht) space: (p1 - p0) x (p2 - p0) = +Y. Rows are x, y, z, u, v.
FLOOR = [(0, 0, 0, 0.0, 0.0), (0, 0, 2, 0.0, 1.0), (2, 0, 0, 1.0, 0.0)]


def floor_mesh(brush: int = -1) -> bytes:
    return mesh(brush, vrts(FLOOR), tris(-1, 0, 1, 2))


def load(data: bytes, folder: Path | None = None):
    names = {p.name.lower(): p.name for p in folder.iterdir()} if folder else {}
    return B.to_mesh_data(B.parse_b3d_model(data), "m.b3d", names)


class B3dGeometryTest(unittest.TestCase):
    def test_floor_keeps_stk_space_and_exports_upward(self) -> None:
        sub = load(b3d(node(floor_mesh()))).submeshes[0]
        self.assertEqual(sub.positions_stk, [(0, 0, 0), (0, 0, 2), (2, 0, 0)])
        self.assertEqual(sub.uv1, [(0.0, 0.0), (0.0, 1.0), (1.0, 0.0)])  # no V flip
        self.assertEqual(sub.normals_stk, [(0.0, 1.0, 0.0)] * 3)  # generated from the winding
        rbx = convert_submesh_to_rbx(sub)
        self.assertLess(rbx.positions_studs[1][2], 0.0)  # Z mirrored by the shared converter, not by the reader
        self.assertEqual(rbx.indices_rbx, [0, 2, 1])
        verify_submesh_outward_winding(rbx)

    def test_node_hierarchy_composes_translation_and_scale(self) -> None:
        data = b3d(node(node(floor_mesh(), position=(1, 0, 0), scale=(3, 1, 1)), position=(0, 5, 0), scale=(1, 1, 2)))
        sub = load(data).submeshes[0]
        self.assertEqual(sub.positions_stk, [(1, 5, 0), (1, 5, 4), (7, 5, 0)])

    def test_rotation_is_the_transpose_of_the_textbook_matrix(self) -> None:
        # getMatrix_transposed (quaternion.h:L411-L434): 90 degrees about +Y takes +X to +Z, not to -Z
        half = math.sqrt(0.5)
        data = b3d(node(floor_mesh(), rotation=(half, 0.0, half, 0.0)))
        x, y, z = load(data).submeshes[0].positions_stk[2]
        self.assertAlmostEqual(x, 0.0, places=5)
        self.assertAlmostEqual(y, 0.0, places=5)
        self.assertAlmostEqual(z, 2.0, places=5)

    def test_vertex_layouts(self) -> None:
        normal, colour = (0.0, 1.0, 0.0), (1.0, 0.0, 0.0, 1.0)
        for flags in (0, 1, 2, 3):
            extra = (normal if flags & 1 else ()) + (colour if flags & 2 else ())
            rows = [(*r[:3], *extra, *r[3:]) for r in FLOOR]
            sub = load(b3d(node(mesh(-1, vrts(rows, flags), tris(-1, 0, 1, 2))))).submeshes[0]
            self.assertEqual(sub.uv1[2], (1.0, 0.0), flags)
            self.assertEqual(sub.normals_stk[0], normal, flags)
            self.assertEqual(sub.vcolors_srgb[0], (255, 0, 0) if flags & 2 else (255, 255, 255), flags)

    def test_second_uv_set_is_kept_for_two_layer_materials(self) -> None:
        rows = [(*r[:3], r[3], r[4], 0.5, 0.25) for r in FLOOR]
        data = b3d(
            texs(("a.png", 1, 1, 1), ("b.png", 1, 1, 1)),
            brus(2, ((1, 1, 1, 1), (0, 1))),
            node(mesh(-1, vrts(rows, sets=2), tris(0, 0, 1, 2))),
        )
        sub = load(data).submeshes[0]
        self.assertEqual((sub.texture_1, sub.texture_2), ("a.png", "b.png"))
        self.assertEqual(sub.uv2, [(0.5, 0.25)] * 3)

    def test_secondary_uv_flag_swaps_the_layers(self) -> None:
        data = b3d(
            texs(("lightmap.png", B.SECONDARY_UV_FLAG, 1, 1), ("road.png", 1, 1, 1)),
            brus(2, ((1, 1, 1, 1), (0, 1))),
            node(mesh(-1, vrts(FLOOR), tris(0, 0, 1, 2))),
        )
        sub = load(data).submeshes[0]
        self.assertEqual((sub.texture_1, sub.texture_2), ("road.png", "lightmap.png"))

    def test_empty_slots_compact_scale_applies_and_paths_resolve(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "Road.PNG").write_bytes(b"x")
            data = b3d(
                texs(("..\\textures\\road.png", 1, 2, 4)),
                brus(3, ((0.5, 1.0, 1.0, 1.0), (-1, 0, -1))),
                node(mesh(-1, vrts(FLOOR), tris(0, 0, 1, 2))),
            )
            sub = load(data, Path(tmp)).submeshes[0]
        self.assertEqual((sub.texture_1, sub.texture_2), ("Road.PNG", ""))
        self.assertEqual(sub.uv1[1], (0.0, 4.0))
        self.assertEqual(sub.vcolors_srgb, [(128, 255, 255)] * 3)  # brush colour: the file has no vertex colours

    def test_mesh_brush_supplies_the_texture_but_not_the_colour(self) -> None:
        data = b3d(texs(("a.png", 1, 1, 1)), brus(1, ((0, 0, 0, 1), (0,))), node(floor_mesh(brush=0)))
        sub = load(data).submeshes[0]
        self.assertEqual(sub.texture_1, "a.png")
        self.assertIsNone(sub.vcolors_srgb)

    def test_buffers_sharing_a_texture_merge(self) -> None:
        part = mesh(-1, vrts(FLOOR), tris(0, 0, 1, 2), tris(0, 0, 1, 2))
        data = b3d(texs(("a.png", 1, 1, 1)), brus(1, ((1, 1, 1, 1), (0,))), node(part + node(part)))
        loaded = load(data)
        self.assertEqual(len(loaded.submeshes), 1)
        self.assertEqual(len(loaded.submeshes[0].indices_stk), 12)
        self.assertLess(max(loaded.submeshes[0].indices_stk), len(loaded.submeshes[0].positions_stk))

    def test_read_spm_mesh_dispatches_on_the_magic(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "misnamed.spm"
            path.write_bytes(b3d(node(floor_mesh())))
            self.assertEqual(read_spm_mesh(path).mesh_format, "B3D")


class B3dRigTest(unittest.TestCase):
    def rig(self) -> B.B3dModel:
        def bone(*pairs: tuple) -> bytes:
            return chunk("BONE", b"".join(struct.pack("<if", v, w) for v, w in pairs))

        def keys(flags: int, *frames: tuple) -> bytes:
            body = b"".join(struct.pack(f"<i{len(v)}f", f, *v) for f, *v in frames)
            return chunk("KEYS", struct.pack("<i", flags) + body)

        bones = [node(bone((0, 0.5), (1, 0.0), (0, 0.25)) + keys(1, (1, 0, 0, 0)) + keys(1, (1, 9, 0, 0), (11, 1, 0, 0)))]
        bones += [node(bone((0, w)), name=f"b{i}") for i, w in enumerate((0.1, 0.2, 0.3, 0.05))]
        skeleton = node(floor_mesh() + b"".join(bones) + chunk("ANIM", struct.pack("<iif", 0, 11, 25.0)))
        return B.parse_b3d_model(b3d(skeleton, chunk("SEQS", b"unknown")))

    def test_weights_keys_and_influences(self) -> None:
        model = self.rig()
        first = model.nodes[1]
        self.assertEqual(first.weights, {0: 0.75})  # zero weights dropped, repeats summed
        self.assertEqual(sorted(first.keys[B.KEY_POSITION]), [0, 10])  # zero based, repeated chunks merge
        self.assertEqual(first.keys[B.KEY_POSITION][0], (0.0, 0.0, 0.0))  # a key that does not advance is dropped
        influences = model.influences()[0]
        self.assertEqual([j for j, _ in influences], [0, 3, 2, 1])  # heaviest four of five
        self.assertAlmostEqual(sum(w for _, w in influences), 1.0)
        self.assertTrue(model.rigged)
        self.assertEqual(model.anim_fps, 25.0)

    def posed(self, frame: int, keys: bytes, weights: tuple = ((0, 1.0),)) -> list:
        bone = chunk("BONE", b"".join(struct.pack("<if", v, w) for v, w in weights))
        data = b3d(node(floor_mesh() + node(bone + keys, position=(0, 1, 0))))
        return B.to_mesh_data(B.parse_b3d_model(data), "k.b3d", frame=frame).submeshes[0].positions_stk

    def test_skinned_vertices_are_posed_at_the_frame(self) -> None:
        # bind translation (0, 1, 0); keys move the bone to (4, 1, 0) by zero-based frame 4
        keys = chunk("KEYS", struct.pack("<i", 1) + struct.pack("<i3f", 1, 0, 1, 0) + struct.pack("<i3f", 5, 4, 1, 0))
        self.assertEqual(self.posed(0, keys)[0], (0, 0, 0))
        self.assertEqual(self.posed(2, keys)[0], (2, 0, 0))
        self.assertEqual(self.posed(4, keys)[0], (4, 0, 0))
        self.assertEqual(self.posed(4, keys)[1], (0, 0, 2), "an unweighted vertex does not move")
        self.assertEqual(self.posed(4, keys, ((0, 0.25),))[0], (4, 0, 0), "weights are normalised per vertex")

    def test_bind_pose_without_keys(self) -> None:
        self.assertEqual(self.posed(3, b""), [(0, 0, 0), (0, 0, 2), (2, 0, 0)])

    def test_slerp_takes_the_short_way(self) -> None:
        half = math.sqrt(0.5)
        mid = B._slerp((1.0, 0.0, 0.0, 0.0), (-half, 0.0, -half, 0.0), 0.5)
        # halfway round the 90 degree arc, not the 270 degree one (q and -q are the same rotation)
        self.assertAlmostEqual(abs(mid[0]), math.cos(math.pi / 8), places=6)
        self.assertAlmostEqual(abs(mid[2]), math.sin(math.pi / 8), places=6)


class B3dRejectionTest(unittest.TestCase):
    def assert_rejected(self, data: bytes, text: str) -> None:
        with self.assertRaisesRegex(ValueError, text):
            B.parse_b3d_model(data)

    def test_broken_files_fail_with_a_message(self) -> None:
        good = b3d(node(floor_mesh()))
        self.assert_rejected(b"SP" + good, "BB3D")
        self.assert_rejected(good[:-4], "truncated")
        self.assert_rejected(b3d(node(floor_mesh()), version=200), "version")
        self.assert_rejected(b3d(b"NODE" + struct.pack("<i", 10_000)), "leaves its parent")
        self.assert_rejected(b3d(b"NODE" + struct.pack("<i", -8)), "leaves its parent")
        self.assert_rejected(b3d(node(mesh(-1, vrts(FLOOR), tris(-1, 0, 1, 3)))), "out of range")
        self.assert_rejected(b3d(node(mesh(-1, vrts(FLOOR), tris(4, 0, 1, 2)))), "brush id")
        self.assert_rejected(b3d(node(mesh(-1, vrts(FLOOR, sets=3), tris(-1, 0, 1, 2)))), "texture coordinate")
        self.assert_rejected(b3d(node(mesh(-1, chunk("VRTS", struct.pack("<iiif", 0, 0, 0, 1.0))))), "whole number")
        self.assert_rejected(b3d(node(floor_mesh() + node(chunk("BONE", struct.pack("<if", 9, 1.0))))), "bone weight")

    def test_deep_hierarchy_is_refused(self) -> None:
        data = node(floor_mesh())
        for _ in range(B.MAX_NODE_DEPTH):
            data = node(data)
        self.assert_rejected(b3d(data), "too deep")


class B3dRealArchiveTest(unittest.TestCase):
    """Third-party archives are not committed; this runs where a dry run has cached them."""

    ZIP = REPO_ROOT / "build" / "wave11_preview" / "_zips" / "green-canyon.zip"

    @unittest.skipUnless(ZIP.is_file(), "cached green-canyon.zip not present")
    def test_road_lies_under_the_driveline(self) -> None:
        from tools.stk2rbx import track_emit
        from tools.stk2rbx.addon_sync import find_addon_root, safe_extract
        from tools.stk2rbx.track_profiles import get_profile

        with tempfile.TemporaryDirectory() as tmp:
            safe_extract(self.ZIP, Path(tmp))
            root, _ = find_addon_root(Path(tmp))
            scene = ET.parse(root / "scene.xml").getroot()
            tris_ = track_emit._collect_track_collision_tris_stk(root, scene, get_profile(root.name), None)
            quads = track_emit._parse_quads(root / "quads.xml")

        def hits(z_sign: float) -> int:
            count = 0
            for quad in quads:
                x, y, z = (sum(p[axis] for p in quad) / 4 for axis in range(3))
                hit = track_emit._raycast_down_stk(x, y + 2.0, z * z_sign, tris_)
                count += hit is not None and abs(hit[0] - y) < 1.0
            return count

        self.assertGreater(hits(1.0), 0.95 * len(quads))
        self.assertLess(hits(-1.0), 0.5 * len(quads))


if __name__ == "__main__":
    unittest.main()
