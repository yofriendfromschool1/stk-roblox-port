# SPDX-License-Identifier: GPL-3.0-or-later
"""Unit tests for tools/stk2rbx XML parsing, mesh inspection, coords, and Rojo emission."""

from __future__ import annotations

import json
import math
import struct
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

from unittest.mock import patch

from tools.stk2rbx.cli import _svn_assets_url, convert_track, main as cli_main
from tools.stk2rbx.coords import (
    STUDS_PER_METER,
    flip_triangle_winding,
    quad_to_rbx_transform,
    stk_heading_to_rbx_matrix,
    stk_hpr_to_rbx_matrix,
    stk_to_rbx_normal,
    stk_to_rbx_pos,
    stk_to_rbx_size,
)
from tools.stk2rbx.asset_cache import AssetCache
from tools.stk2rbx.kart_emit import RbxSubmeshGeom
from tools.stk2rbx.mesh_inspect import audit_mesh
from tools.stk2rbx.mesh_tiling import TILE_MAX_STUDS, tile_oversized_submesh
from tools.stk2rbx.substitute_textures import tiled_noise, write_png
from tools.stk2rbx.track_scene import camel_prefix, parse_lod_groups, resolve_track_models
from tools.stk2rbx.road_probe import RoadPatch, extract_contiguous_road_patch, write_glb
from tools.stk2rbx.track_audit import (
    audit_all,
    classify,
    is_racing_track,
    license_for,
    parse_license_stanzas,
    scan_scene,
)
from tools.stk2rbx.xml_parser import (
    parse_graph_and_quads,
    parse_materials_xml,
    parse_scene_xml,
    parse_track_xml,
)


def _mat3_det(m: list[list[float]]) -> float:
    return (
        m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1])
        - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
        + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
    )


def _mat3_mul_vec(m: list[list[float]], v: tuple[float, float, float]) -> tuple[float, float, float]:
    return (
        m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2],
        m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2],
        m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2],
    )


def _irr_rotate_vect_ref(
    rot_deg: tuple[float, float, float], v: tuple[float, float, float]
) -> tuple[float, float, float]:
    """Direct transcription of Irrlicht CMatrix4::setRotationRadians + rotateVect
    (lib/irrlicht/include/matrix4.h:L828-L855, L1104-L1110).
    """
    rx, ry, rz = (math.radians(a) for a in rot_deg)
    cr, sr = math.cos(rx), math.sin(rx)
    cp, sp = math.cos(ry), math.sin(ry)
    cy, sy = math.cos(rz), math.sin(rz)
    m0, m1, m2 = cp * cy, cp * sy, -sp
    m4, m5, m6 = sr * sp * cy - cr * sy, sr * sp * sy + cr * cy, sr * cp
    m8, m9, m10 = cr * sp * cy + sr * sy, cr * sp * sy - sr * cy, cr * cp
    return (
        v[0] * m0 + v[1] * m4 + v[2] * m8,
        v[0] * m1 + v[1] * m5 + v[2] * m9,
        v[0] * m2 + v[1] * m6 + v[2] * m10,
    )


def _write_synthetic_spm(
    path: Path,
    num_verts: int,
    num_tris: int,
    skinned: bool = False,
    bounds_m: tuple[float, float, float] = (10.0, 2.0, 10.0),
) -> None:
    """Build a valid STK .spm (SPMN or SPMA) binary mesh for testing."""
    buf = bytearray()
    buf.extend(b"SP")
    header_byte = (1 << 3) | (1 if skinned else 2)
    buf.append(header_byte)
    buf.append(0x07)  # normal + vcolor + tangent
    buf.extend(struct.pack("<6f", 0.0, 0.0, 0.0, *bounds_m))
    buf.extend(struct.pack("<H", 1))  # 1 material
    tex = b"sand.png"
    buf.append(len(tex))
    buf.extend(tex)
    buf.append(0)  # no tex2

    buf.extend(struct.pack("<H", 1))  # 1 sector
    buf.extend(struct.pack("<H", 1))  # 1 submesh
    indices_count = num_tris * 3
    buf.extend(struct.pack("<IIH", num_verts, indices_count, 0))

    for i in range(num_verts):
        px = bounds_m[0] if i % 2 == 1 else 0.0
        py = bounds_m[1] if i == 1 else 0.0
        pz = bounds_m[2] if i == 2 else 0.0
        buf.extend(struct.pack("<fff", px, py, pz))
        buf.extend(struct.pack("<I", 0x1FF << 10))  # packed normal
        if i % 2 == 0:
            buf.append(128)  # white vcolor shorthand (1 byte)
        else:
            buf.extend(bytes([255, 200, 100, 50]))  # ci + rgb (4 bytes)
        buf.extend(struct.pack("<I", 0))  # uv1
        buf.extend(struct.pack("<I", 0))  # tangent
        if skinned:
            buf.extend(struct.pack("<4h4H", 0, -1, -1, -1, 15360, 0, 0, 0))

    idx_fmt = "<3H" if num_verts > 255 else "<3B"
    for t in range(num_tris):
        i0 = t % num_verts
        i1 = (t + 1) % num_verts
        i2 = (t + 2) % num_verts
        buf.extend(struct.pack(idx_fmt, i0, i1, i2))

    path.write_bytes(bytes(buf))


def _write_synthetic_b3d(path: Path, num_verts: int, num_tris: int) -> None:
    """Build a minimal Blitz3D .b3d mesh."""
    vrts_payload = bytearray(struct.pack("<iii", 1, 1, 2))  # normal + 1 uv2d
    for i in range(num_verts):
        vrts_payload.extend(struct.pack("<8f", float(i), 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0))
    vrts_chunk = b"VRTS" + struct.pack("<I", len(vrts_payload)) + vrts_payload

    tris_payload = bytearray(struct.pack("<i", 0))
    for t in range(num_tris):
        tris_payload.extend(struct.pack("<3i", t % num_verts, (t + 1) % num_verts, (t + 2) % num_verts))
    tris_chunk = b"TRIS" + struct.pack("<I", len(tris_payload)) + tris_payload

    mesh_payload = struct.pack("<i", 0) + vrts_chunk + tris_chunk
    mesh_chunk = b"MESH" + struct.pack("<I", len(mesh_payload)) + mesh_payload

    node_payload = b"root\x00" + struct.pack("<10f", 0, 0, 0, 1, 1, 1, 1, 0, 0, 0) + mesh_chunk
    node_chunk = b"NODE" + struct.pack("<I", len(node_payload)) + node_payload

    texs_payload = b"track.png\x00" + struct.pack("<ii5f", 1, 2, 0, 0, 1, 1, 0)
    texs_chunk = b"TEXS" + struct.pack("<I", len(texs_payload)) + texs_payload

    brus_payload = struct.pack("<i", 1) + b"mat\x00" + struct.pack("<5f3i", 1, 1, 1, 1, 0, 1, 0, 0)
    brus_chunk = b"BRUS" + struct.pack("<I", len(brus_payload)) + brus_payload

    body = struct.pack("<i", 1) + texs_chunk + brus_chunk + node_chunk
    path.write_bytes(b"BB3D" + struct.pack("<I", len(body)) + body)


class TestStk2Rbx(unittest.TestCase):
    def test_coords_and_orientation(self) -> None:
        pos = stk_to_rbx_pos(1.0, 2.0, 10.0)
        self.assertEqual(pos, [1.0, 2.0, -10.0])

        clamped, raw, exceeds = stk_to_rbx_size(2500.0, 1.0, 2.0)
        self.assertTrue(exceeds)
        self.assertAlmostEqual(raw[0], 2500.0 * STUDS_PER_METER, places=2)
        self.assertEqual(clamped[0], 2048.0)

        mat = stk_hpr_to_rbx_matrix(45.0, 15.0, -10.0)
        self.assertAlmostEqual(_mat3_det(mat), 1.0, places=5)

        # Verify S * R_irr * S equivalence for asymmetric Irrlicht XYZ rotations
        for hpr in [(30.0, 45.0, -20.0), (-90.0, 131.4, 5.7)]:
            r_rbx = stk_hpr_to_rbx_matrix(*hpr)
            self.assertAlmostEqual(_mat3_det(r_rbx), 1.0, places=5)
            v_stk = (0.3, -0.7, 1.2)
            v_rot_stk = _irr_rotate_vect_ref(hpr, v_stk)
            expected_rbx = (v_rot_stk[0], v_rot_stk[1], -v_rot_stk[2])
            actual_rbx = _mat3_mul_vec(r_rbx, (v_stk[0], v_stk[1], -v_stk[2]))
            for a, b in zip(actual_rbx, expected_rbx):
                self.assertAlmostEqual(a, b, places=5)

        # Verify <start h="90"/> rotates Roblox forward (0, 0, -1) to (+1, 0, 0)
        h90 = stk_heading_to_rbx_matrix(90.0)
        self.assertAlmostEqual(_mat3_det(h90), 1.0, places=5)
        fwd90 = _mat3_mul_vec(h90, (0.0, 0.0, -1.0))
        self.assertAlmostEqual(fwd90[0], 1.0, places=5)
        self.assertAlmostEqual(fwd90[1], 0.0, places=5)
        self.assertAlmostEqual(fwd90[2], 0.0, places=5)

        qpos, qmat, qsize = quad_to_rbx_transform(
            (-2.0, 0.0, 0.0),
            (2.0, 0.0, 0.0),
            (2.0, 0.0, 4.0),
            (-2.0, 0.0, 4.0),
        )
        self.assertAlmostEqual(_mat3_det(qmat), 1.0, places=5)
        self.assertAlmostEqual(qpos[2], -2.0 * STUDS_PER_METER, places=2)
        self.assertEqual(qsize[1], 0.5)

        # LookVector (-col2) must align with Quad 0 -> Quad 1 direction
        pos0, mat0, _ = quad_to_rbx_transform((-2.0, 0.0, 0.0), (2.0, 0.0, 0.0), (2.0, 0.0, 4.0), (-2.0, 0.0, 4.0))
        pos1, _, _ = quad_to_rbx_transform((-2.0, 0.0, 4.0), (2.0, 0.0, 4.0), (2.0, 0.0, 8.0), (-2.0, 0.0, 8.0))
        look0 = (-mat0[0][2], -mat0[1][2], -mat0[2][2])
        step01 = (pos1[0] - pos0[0], pos1[1] - pos0[1], pos1[2] - pos0[2])
        self.assertGreater(look0[0] * step01[0] + look0[1] * step01[1] + look0[2] * step01[2], 0.0)

    def test_winding_flip_and_normal_transform(self) -> None:
        # Triangle in STK (+X right, +Y up, +Z forward) whose (p1-p0)x(p2-p0) points +Y
        verts_stk = [(0.0, 0.0, 1.0), (1.0, 0.0, 0.0), (0.0, 0.0, 0.0)]
        n_stk = (0.0, 1.0, 0.0)
        indices = [0, 1, 2]

        def face_normal(vs: list[tuple[float, float, float]], idx: list[int]) -> tuple[float, float, float]:
            a, b, c = vs[idx[0]], vs[idx[1]], vs[idx[2]]
            e1 = (b[0] - a[0], b[1] - a[1], b[2] - a[2])
            e2 = (c[0] - a[0], c[1] - a[1], c[2] - a[2])
            return (
                e1[1] * e2[2] - e1[2] * e2[1],
                e1[2] * e2[0] - e1[0] * e2[2],
                e1[0] * e2[1] - e1[1] * e2[0],
            )

        n_raw = face_normal(verts_stk, indices)
        self.assertGreater(n_raw[0] * n_stk[0] + n_raw[1] * n_stk[1] + n_raw[2] * n_stk[2], 0.0)

        verts_rbx = [(x, y, -z) for (x, y, z) in verts_stk]
        n_rbx = stk_to_rbx_normal(*n_stk)

        # Without flipping winding, Z-reflection turns outward normal inward!
        unflipped = face_normal(verts_rbx, indices)
        self.assertLess(unflipped[0] * n_rbx[0] + unflipped[1] * n_rbx[1] + unflipped[2] * n_rbx[2], 0.0)

        # With flip_triangle_winding, face normal aligns with transformed vertex normal
        flipped_indices = flip_triangle_winding(indices)
        self.assertEqual(flipped_indices, [0, 2, 1])
        flipped = face_normal(verts_rbx, flipped_indices)
        self.assertGreater(flipped[0] * n_rbx[0] + flipped[1] * n_rbx[1] + flipped[2] * n_rbx[2], 0.0)

    def test_upstream_graph_and_item_defaults(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            # Graph with two paths from 0 -> 3: 0->1->3 (10m) vs 0->2->3 (18m)
            (tdir / "quads.xml").write_text(
                "<quads>"
                '<quad p0="-1 0 0" p1="1 0 0" p2="1 0 2" p3="-1 0 2"/>'
                '<quad p0="-1 0 5" p1="1 0 5" p2="1 0 7" p3="-1 0 7"/>'
                '<quad p0="9 0 9" p1="11 0 9" p2="11 0 11" p3="9 0 11"/>'
                '<quad p0="-1 0 10" p1="1 0 10" p2="1 0 12" p3="-1 0 12"/>'
                "</quads>",
                encoding="utf-8",
            )
            (tdir / "graph.xml").write_text(
                "<graph>"
                '<edge from="0" to="1"/><edge from="1" to="3"/>'
                '<edge from="0" to="2"/><edge from="2" to="3"/>'
                '<edge from="3" to="0"/>'
                "</graph>",
                encoding="utf-8",
            )
            (tdir / "scene.xml").write_text('<scene><item x="0" y="5" z="0"/></scene>', encoding="utf-8")

            graph = parse_graph_and_quads(tdir / "quads.xml", tdir / "graph.xml")
            self.assertEqual(graph.min_height_testing, -1.0)
            self.assertEqual(graph.max_height_testing, 5.0)
            expected_long = math.hypot(10.0, 9.0) + math.hypot(10.0, 1.0)
            self.assertAlmostEqual(graph.quads[3].distance_from_start, expected_long, places=4)

            scene = parse_scene_xml(tdir / "scene.xml")
            self.assertTrue(scene.items[0].drop)

    @unittest.skipUnless(
        Path(r"C:\dev\stk-assets\tracks\sandtrack").exists(),
        "sandtrack upstream assets not fetched",
    )
    def test_sandtrack_driveline_forward_direction(self) -> None:
        sdir = Path(r"C:\dev\stk-assets\tracks\sandtrack")
        graph = parse_graph_and_quads(sdir / "quads.xml", sdir / "graph.xml")
        self.assertEqual(len(graph.quads), 303)
        for q in graph.quads:
            pos, mat, _ = quad_to_rbx_transform(*q.points)
            nxt = graph.quads[q.successors[0]]
            npos, _, _ = quad_to_rbx_transform(*nxt.points)
            look = (-mat[0][2], -mat[1][2], -mat[2][2])
            step = (npos[0] - pos[0], npos[1] - pos[1], npos[2] - pos[2])
            dot = look[0] * step[0] + look[1] * step[1] + look[2] * step[2]
            self.assertGreater(dot, 0.0, f"Quad_{q.index:03d} LookVector opposed successor step")

    @unittest.skipUnless(
        Path(r"C:\dev\stk-assets\tracks\sandtrack\sandtrack_track.spm").exists(),
        "sandtrack_track.spm upstream asset not fetched",
    )
    def test_sandtrack_spm_winding_audit(self) -> None:
        spm_path = Path(r"C:\dev\stk-assets\tracks\sandtrack\sandtrack_track.spm")
        data = spm_path.read_bytes()
        off = 4
        flags = data[3]
        read_normal = bool(flags & 1)
        read_vcolor = bool(flags & 2)
        read_tangent = bool(flags & 4)
        self.assertTrue(read_normal)
        off += 24
        mat_count = struct.unpack_from("<H", data, off)[0]
        off += 2
        mats: list[tuple[str, str]] = []
        for _ in range(mat_count):
            l1 = data[off]
            off += 1
            t1 = data[off : off + l1].decode("utf-8", errors="replace")
            off += l1
            l2 = data[off]
            off += 1
            t2 = data[off : off + l2].decode("utf-8", errors="replace")
            off += l2
            mats.append((t1, t2))
        sec_count = struct.unpack_from("<H", data, off)[0]
        off += 2
        self.assertEqual(sec_count, 1)
        sub_count = struct.unpack_from("<H", data, off)[0]
        off += 2

        def _s10(v: int) -> float:
            v &= 0x3FF
            return (v - 1024) / 511.0 if v >= 512 else v / 511.0

        all_three_verts_opposed = 0
        non_degenerate_zero_dot = 0
        road_non_deg_neg = 0

        for _ in range(sub_count):
            vc, ic, mid = struct.unpack_from("<IIH", data, off)
            off += 10
            tex = mats[mid][0]
            uv1, uv2 = len(mats[mid][0]) > 0, len(mats[mid][1]) > 0
            vs: list[tuple[float, float, float]] = []
            ns: list[tuple[float, float, float]] = []
            for _ in range(vc):
                px, py, pz = struct.unpack_from("<fff", data, off)
                off += 12
                vs.append((px, py, pz))
                pn = struct.unpack_from("<I", data, off)[0]
                off += 4
                ns.append((_s10(pn), _s10(pn >> 10), _s10(pn >> 20)))
                if read_vcolor:
                    ci = data[off]
                    off += 1
                    if ci != 128:
                        off += 3
                if uv1:
                    off += 4
                    if uv2:
                        off += 4
                    if read_tangent:
                        off += 4

            idx_fmt = "<I" if vc > 65535 else ("<H" if vc > 255 else "<B")
            sz = struct.calcsize(idx_fmt)
            idxs = [struct.unpack_from(idx_fmt, data, off + k * sz)[0] for k in range(ic)]
            off += ic * sz

            flipped = flip_triangle_winding(idxs)
            for t in range(0, len(flipped), 3):
                # Test in Roblox RH frame after S = diag(1, 1, -1) and flip_triangle_winding
                i0, i1, i2 = flipped[t], flipped[t + 1], flipped[t + 2]
                p0 = (vs[i0][0], vs[i0][1], -vs[i0][2])
                p1 = (vs[i1][0], vs[i1][1], -vs[i1][2])
                p2 = (vs[i2][0], vs[i2][1], -vs[i2][2])
                e1 = (p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2])
                e2 = (p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2])
                cx = e1[1] * e2[2] - e1[2] * e2[1]
                cy = e1[2] * e2[0] - e1[0] * e2[2]
                cz = e1[0] * e2[1] - e1[1] * e2[0]
                area = 0.5 * math.sqrt(cx * cx + cy * cy + cz * cz)
                n_avg = stk_to_rbx_normal(
                    (ns[i0][0] + ns[i1][0] + ns[i2][0]) / 3.0,
                    (ns[i0][1] + ns[i1][1] + ns[i2][1]) / 3.0,
                    (ns[i0][2] + ns[i1][2] + ns[i2][2]) / 3.0,
                )
                d = cx * n_avg[0] + cy * n_avg[1] + cz * n_avg[2]
                if d == 0.0 and area >= 1e-6:
                    non_degenerate_zero_dot += 1
                if d < 0.0 and area >= 1e-5:
                    if tex == "road.jpg":
                        road_non_deg_neg += 1
                    n_verts = [stk_to_rbx_normal(*ns[idx]) for idx in (i0, i1, i2)]
                    if all(cx * nv[0] + cy * nv[1] + cz * nv[2] < 0.0 for nv in n_verts):
                        all_three_verts_opposed += 1

        self.assertEqual(non_degenerate_zero_dot, 0)
        self.assertEqual(road_non_deg_neg, 0)
        self.assertEqual(all_three_verts_opposed, 0)

    def test_glb_writer_header_and_json_chunk(self) -> None:
        patch = RoadPatch(
            vertices=[(0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (0.0, 0.0, -1.0)],
            normals=[(0.0, 1.0, 0.0), (0.0, 1.0, 0.0), (0.0, 1.0, 0.0)],
            triangles=[(0, 1, 2)],
            size_studs=(1.0, 0.0, 1.0),
            seed_stk_center_m=(0.0, 0.0, 0.0),
        )
        with tempfile.TemporaryDirectory() as tmp:
            glb_path = Path(tmp) / "probe.glb"
            write_glb(patch, glb_path)
            raw = glb_path.read_bytes()
            magic, version, total_len = struct.unpack_from("<III", raw, 0)
            self.assertEqual(magic, 0x46546C67)
            self.assertEqual(version, 2)
            self.assertEqual(total_len, len(raw))
            jlen, jtype = struct.unpack_from("<II", raw, 12)
            self.assertEqual(jtype, 0x4E4F534A)
            doc = json.loads(raw[20 : 20 + jlen].decode("utf-8"))
            self.assertEqual(doc["meshes"][0]["primitives"][0]["indices"], 2)

    @unittest.skipUnless(
        Path(r"C:\dev\stk-assets\tracks\sandtrack\sandtrack_track.spm").exists(),
        "sandtrack_track.spm upstream asset not fetched",
    )
    def test_sandtrack_road_probe_patch(self) -> None:
        sdir = Path(r"C:\dev\stk-assets\tracks\sandtrack")
        patch = extract_contiguous_road_patch(
            sdir / "sandtrack_track.spm", quads_path=sdir / "quads.xml", max_triangles=64
        )
        self.assertEqual(len(patch.triangles), 64)
        self.assertTrue(all(s < 2048.0 for s in patch.size_studs))

    def test_xml_and_mesh_pipeline(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp) / "testtrack"
            tdir.mkdir()

            (tdir / "track.xml").write_text(
                '<track name="Test Sand" designer="Tester" version="7" default-number-of-laps="3"/>',
                encoding="utf-8",
            )
            (tdir / "quads.xml").write_text(
                '<quads>'
                '<quad p0="-5 0 0" p1="5 0 0" p2="5 0 10" p3="-5 0 10"/>'
                '<quad p0="0:3" p1="0:2" p2="5 0 20" p3="-5 0 20"/>'
                "</quads>",
                encoding="utf-8",
            )
            (tdir / "graph.xml").write_text(
                '<graph><node-list from-quad="0" to-quad="1"/><edge-loop from="0" to="1"/></graph>',
                encoding="utf-8",
            )
            (tdir / "scene.xml").write_text(
                '<scene>'
                '<track model="track.spm" xyz="0 0 0" hpr="0 0 0">'
                '<static-object model="palm.b3d" xyz="5 0 5" hpr="0 0 0" scale="1 1 1" interaction="physics-only"/>'
                '</track>'
                '<object id="palm" type="movable" model="palm.b3d" xyz="10 0 10" hpr="0 90 0" scale="1 1 1"/>'
                '<checks><check-line kind="lap" p1="-5 0 0" p2="5 0 0" active="true"/></checks>'
                '<item x="1.4" y="0" z="2.8"/>'
                '<start position="0" xyz="0 0 2" h="0"/>'
                "</scene>",
                encoding="utf-8",
            )

            _write_synthetic_spm(tdir / "track.spm", num_verts=300, num_tris=25000, skinned=False, bounds_m=(2500.0, 10.0, 20.0))
            _write_synthetic_b3d(tdir / "palm.b3d", num_verts=6, num_tris=4)

            tinfo = parse_track_xml(tdir / "track.xml")
            self.assertEqual(tinfo.name, "Test Sand")
            graph = parse_graph_and_quads(tdir / "quads.xml", tdir / "graph.xml")
            self.assertEqual(len(graph.quads), 2)
            self.assertEqual(graph.quads[1].successors, [0])
            self.assertAlmostEqual(graph.lap_length, 20.0, places=3)

            scene = parse_scene_xml(tdir / "scene.xml")
            self.assertEqual(len(scene.checks), 1)
            self.assertEqual(len(scene.items), 1)
            self.assertAlmostEqual(scene.items[0].xyz[0], 1.4, places=4)
            self.assertEqual(len(scene.objects), 2)

            spm_audit = audit_mesh(tdir / "track.spm")
            self.assertEqual(spm_audit.mesh_format, "SPMN")
            self.assertEqual(spm_audit.triangle_count, 25000)
            self.assertTrue(spm_audit.exceeds_20k_whole)
            self.assertTrue(spm_audit.exceeds_2048_studs)
            self.assertGreater(spm_audit.submeshes[0].max_triangle_extent_m, 0.0)
            self.assertEqual(
                _svn_assets_url("tracks/sandtrack", "18627"),
                "https://svn.code.sf.net/p/supertuxkart/code/!svn/bc/18627/stk-assets/tracks/sandtrack",
            )

            b3d_audit = audit_mesh(tdir / "palm.b3d")
            self.assertEqual(b3d_audit.mesh_format, "B3D")
            self.assertEqual(b3d_audit.triangle_count, 4)

            out_model = Path(tmp) / "testtrack.model.json"
            out_report = Path(tmp) / "report.json"
            report = convert_track(tdir, out_model, out_report, revision="12345")
            self.assertTrue(out_model.exists())
            self.assertTrue(out_report.exists())
            self.assertEqual(report["mesh_formats_found"], ["B3D", "SPMN"])
            self.assertEqual(len(report["cap_violations"]), 1)

            # Verify materials.xml parser against sandtrack's 7 materials
            mats_xml = Path(tmp) / "materials.xml"
            mats_xml.write_text(
                "<materials>"
                '<material name="oasis-water.png" shader="displace" ignore="Y"/>'
                '<material name="pyramidwall.jpg" high-adhesion="Y"/>'
                '<material name="road.jpg" normal-map="road_nm.png"/>'
                '<material name="sand.png" slowdown-time="1.50" max-speed="0.50"/>'
                '<material name="seabed.jpg" reset="Y"/>'
                '<material name="transparence2.png" collision-detect="Y" collision-reaction="reset"/>'
                '<material name="water_light.png" surface="Y" falling-effect="Y"/>'
                "</materials>",
                encoding="utf-8",
            )
            mats = {m.name: m for m in parse_materials_xml(mats_xml)}
            self.assertEqual(len(mats), 7)
            self.assertTrue(mats["oasis-water.png"].ignore)
            self.assertTrue(mats["pyramidwall.jpg"].high_adhesion)
            self.assertAlmostEqual(mats["sand.png"].max_speed_fraction, 0.5)
            self.assertAlmostEqual(mats["sand.png"].slowdown_time, 1.5)
            self.assertTrue(mats["seabed.jpg"].reset)
            self.assertEqual(mats["transparence2.png"].collision_reaction, "reset")
            self.assertTrue(mats["water_light.png"].falling_effect)
            self.assertTrue(mats["water_light.png"].reset)

            model_doc = json.loads(out_model.read_text(encoding="utf-8"))
            folders = {c["Name"]: c for c in model_doc["Children"]}
            self.assertNotIn("MainTrack", folders)
            for fname in ("Driveline", "Checkpoints", "Items", "SceneObjects", "StartPositions"):
                for part in folders[fname]["Children"]:
                    props = part["Properties"]
                    self.assertFalse(props["CanCollide"], f"{fname}/{part['Name']} CanCollide")
                    self.assertEqual(props["CanQuery"], props["CanCollide"], f"{fname}/{part['Name']} CQ==CC")

    def test_spm_writer_roundtrip_and_winding(self) -> None:
        from tools.stk2rbx.road_probe import _read_spm_submesh
        from tools.stk2rbx.spm_writer import SpmSubmesh, build_box_geometry, write_spmn

        v1, i1 = build_box_geometry((0.0, -1.0, 0.0), (20.0, 2.0, 40.0), (0.0, 0.0, 0.0))
        v2, i2 = build_box_geometry((28.0, 4.18, 45.0), (16.0, 1.0, 36.0), (0.0, 0.0, 35.0))
        self.assertEqual(len(v1), 24)
        self.assertEqual(len(i1), 36)
        self.assertEqual(len(v2), 24)
        self.assertEqual(len(i2), 36)

        with tempfile.TemporaryDirectory() as tmp:
            spm_path = Path(tmp) / "test_arena.spm"
            write_spmn(
                spm_path,
                [
                    SpmSubmesh(texture_1="road.jpg", vertices=v1, indices=i1),
                    SpmSubmesh(texture_1="pyramidwall.jpg", vertices=v2, indices=i2),
                ],
            )
            audit = audit_mesh(spm_path)
            self.assertEqual(audit.mesh_format, "SPMN")
            self.assertEqual(audit.vertex_count, 48)
            self.assertEqual(audit.triangle_count, 24)
            self.assertEqual(audit.submesh_count, 2)

            for tex in ("road.jpg", "pyramidwall.jpg"):
                vs, ns, idxs = _read_spm_submesh(spm_path, target_texture=tex)
                for k in range(0, len(idxs), 3):
                    a, b, c = vs[idxs[k]], vs[idxs[k + 1]], vs[idxs[k + 2]]
                    e1 = (b[0] - a[0], b[1] - a[1], b[2] - a[2])
                    e2 = (c[0] - a[0], c[1] - a[1], c[2] - a[2])
                    cr = (
                        e1[1] * e2[2] - e1[2] * e2[1],
                        e1[2] * e2[0] - e1[0] * e2[2],
                        e1[0] * e2[1] - e1[1] * e2[0],
                    )
                    n = ns[idxs[k]]
                    self.assertGreater(cr[0] * n[0] + cr[1] * n[1] + cr[2] * n[2], 0.0)

    def test_arena_spec_dual_emit_parity(self) -> None:
        from tools.stk2rbx.arena_emit import DEFAULT_SPEC_PATH, emit_roblox_luau, emit_stk_track, load_arena_spec

        spec = load_arena_spec(DEFAULT_SPEC_PATH)
        self.assertEqual(len(spec["boxes"]), 13)
        self.assertEqual(len(spec["materials"]), 7)
        self.assertEqual(len(spec["items"]), 10)
        self.assertEqual(len(spec["driveline"]["points"]), 48)
        self.assertTrue(spec["driveline"]["closed_loop"])

        with tempfile.TemporaryDirectory() as tmp:
            luau_out = Path(tmp) / "GreyboxArenaData.lua"
            stk_out = Path(tmp) / "openkart_arena"
            emit_roblox_luau(spec, luau_out)
            emit_stk_track(spec, stk_out)

            luau_src = luau_out.read_text(encoding="utf-8")
            for box in spec["boxes"]:
                self.assertIn(f'name = "{box["name"]}"', luau_src)
            self.assertIn("drivelineClosedLoop = true", luau_src)
            self.assertIn("{ x = 0.0, y = 0.0, z = 6.0 }", luau_src)
            self.assertIn("{ x = 115.0, y = 0.0, z = -49.0 }", luau_src)
            # Check STK +Z=72.5 -> Roblox -Z=-72.5 on SandPatch
            self.assertIn("pos = { 0.0, -0.098, -72.5 }", luau_src)
            # Check items parity in Luau (STK +Z -> Roblox -Z)
            self.assertIn('itemType = "small-nitro"', luau_src)
            self.assertIn('itemType = "big-nitro"', luau_src)
            self.assertIn('itemType = "item"', luau_src)
            self.assertIn('itemType = "banana"', luau_src)
            self.assertIn("pos = { -6.0, 0.5, -24.0 }", luau_src)

            spm_path = stk_out / "openkart_arena_track.spm"
            audit = audit_mesh(spm_path)
            self.assertEqual(audit.mesh_format, "SPMN")
            self.assertEqual(audit.triangle_count, 13 * 12)
            for fname in ("track.xml", "materials.xml", "quads.xml", "graph.xml", "scene.xml", "sand.png", "road.jpg"):
                self.assertTrue((stk_out / fname).exists(), f"Missing {fname}")
            quads_xml = (stk_out / "quads.xml").read_text(encoding="utf-8")
            graph_xml = (stk_out / "graph.xml").read_text(encoding="utf-8")
            self.assertEqual(quads_xml.count("<quad "), 48)
            self.assertIn('<edge-loop from="0" to="47"/>', graph_xml)
            scene_xml = (stk_out / "scene.xml").read_text(encoding="utf-8")
            self.assertIn('<small-nitro x="-4.0" y="0.4" z="12.0"/>', scene_xml)
            self.assertIn('<big-nitro x="4.0" y="0.4" z="18.0"/>', scene_xml)
            self.assertIn('<item x="0.0" y="0.5" z="24.0"/>', scene_xml)
            self.assertIn('<banana x="-14.0" y="0.35" z="16.0"/>', scene_xml)

    def test_kart_emitter_synthetic_spma_assembly(self) -> None:
        from tools.stk2rbx.kart_emit import convert_kart

        with tempfile.TemporaryDirectory() as tmp:
            kdir = Path(tmp) / "tux"
            kdir.mkdir()
            (kdir / "kart.xml").write_text(
                '<kart name="Tux" version="3" model-file="tux.spm" type="medium">'
                "<wheels>"
                '<front-left position="-0.32 0.11 0.41" model="wheel-front-left.spm"/>'
                '<front-right position="0.32 0.11 0.41" model="wheel-front-right.spm"/>'
                '<rear-left position="-0.36 0.14 -0.34" model="wheel-rear-left.spm"/>'
                '<rear-right position="0.36 0.14 -0.34" model="wheel-rear-right.spm"/>'
                "</wheels>"
                "<nitro-emitter>"
                '<nitro-emitter-a position="0.2 0.36 -0.58"/>'
                '<nitro-emitter-b position="-0.2 0.36 -0.58"/>'
                "</nitro-emitter>"
                "</kart>",
                encoding="utf-8",
            )
            # Build a 2-submesh SPMA main mesh (tuxkart.png + tux_body.png) with 1-bone armature trailer
            buf = bytearray()
            buf.extend(b"SP")
            buf.append((1 << 3) | 1)  # v1 SPMA
            buf.append(0x01)  # read_normal only
            buf.extend(struct.pack("<6f", -0.4, 0.1, -0.7, 0.4, 0.8, 0.7))
            buf.extend(struct.pack("<H", 2))
            for tex in (b"tuxkart.png", b"tux_body.png"):
                buf.append(len(tex))
                buf.extend(tex)
                buf.append(0)
            buf.extend(struct.pack("<H", 1))  # 1 sector
            buf.extend(struct.pack("<H", 2))  # 2 submeshes
            # Submesh 0: tuxkart.png (Body)
            buf.extend(struct.pack("<IIH", 3, 3, 0))
            for px, py, pz in ((-0.4, 0.1, 0.7), (0.4, 0.1, 0.7), (0.0, 0.1, -0.7)):
                buf.extend(struct.pack("<3f", px, py, pz))
                buf.extend(struct.pack("<I", 0x1FF << 10))
                buf.extend(struct.pack("<ee", 0.0, 0.0))
                buf.extend(struct.pack("<4h4H", 0, -1, -1, -1, 15360, 0, 0, 0))
            buf.extend(struct.pack("<3B", 0, 1, 2))
            # Submesh 1: tux_body.png (Driver)
            buf.extend(struct.pack("<IIH", 3, 3, 1))
            for px, py, pz in ((-0.15, 0.2, 0.2), (0.15, 0.2, 0.2), (0.0, 0.8, -0.1)):
                buf.extend(struct.pack("<3f", px, py, pz))
                buf.extend(struct.pack("<I", 0x1FF << 10))
                buf.extend(struct.pack("<ee", 0.0, 0.0))
                buf.extend(struct.pack("<4h4H", 0, -1, -1, -1, 15360, 0, 0, 0))
            buf.extend(struct.pack("<3B", 0, 1, 2))
            # Minimal valid SPMA armature trailer (1 joint, 1 keyframe at frame 20)
            buf.extend(struct.pack("<BH", 1, 20))
            buf.extend(struct.pack("<HH", 1, 1))
            buf.append(3)
            buf.extend(b"Car")
            buf.extend(struct.pack("<10f", 0, 0, 0, 0, 0, 0, 1, 1, 1, 1))
            buf.extend(struct.pack("<h", -1))
            buf.extend(struct.pack("<H", 1))
            buf.extend(struct.pack("<H10f", 20, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1))
            (kdir / "tux.spm").write_bytes(bytes(buf))

            from tools.stk2rbx.spm_writer import SpmSubmesh, build_box_geometry, write_spmn

            for wf, r in (
                ("wheel-front-left.spm", 0.11),
                ("wheel-front-right.spm", 0.11),
                ("wheel-rear-left.spm", 0.14),
                ("wheel-rear-right.spm", 0.14),
            ):
                wv, wi = build_box_geometry((0.0, 0.0, 0.0), (0.2, r * 2.0, r * 2.0), (0.0, 0.0, 0.0))
                write_spmn(kdir / wf, [SpmSubmesh(texture_1="wheel.png", vertices=wv, indices=wi)])

            out_dir = Path(tmp) / "out"
            out_model = out_dir / "tux.model.json"
            out_glb_dir = out_dir / "glb"
            report = convert_kart(kdir, out_model, out_glb_dir, revision="18627")

            raw_glb = (out_glb_dir / "tux_assembly.glb").read_bytes()
            magic, version, total_len = struct.unpack_from("<III", raw_glb, 0)
            self.assertEqual(magic, 0x46546C67)
            self.assertEqual(version, 2)
            self.assertEqual(total_len, len(raw_glb))
            jlen, _ = struct.unpack_from("<II", raw_glb, 12)
            gltf = json.loads(raw_glb[20 : 20 + jlen].decode("utf-8"))
            node_map = {n["name"]: n for n in gltf["nodes"]}
            for expected in ("Tux", "Body", "Driver", "WheelFrontLeft", "WheelFrontRight", "WheelRearLeft", "WheelRearRight"):
                self.assertIn(expected, node_map)
            # STK +Z forward -> Roblox -Z forward at METERS_PER_STUD = 1.0
            self.assertEqual(node_map["WheelFrontLeft"]["translation"], [-0.32, 0.11, -0.41])
            self.assertEqual(node_map["WheelRearRight"]["translation"], [0.36, 0.14, 0.34])
            self.assertEqual(report["body_driver_combined_bounds_studs"]["size"], [0.8, 0.7, 1.4])

            model_doc = json.loads(out_model.read_text(encoding="utf-8"))
            child_names = {c["Name"] for c in model_doc["Children"]}
            self.assertEqual(
                child_names,
                {"ChassisRoot", "Body", "Driver", "WheelFrontLeft", "WheelFrontRight", "WheelRearLeft", "WheelRearRight"},
            )

            # NitroEmitterA/B sit on ChassisRoot at the reflected kart.xml points
            chassis = next(c for c in model_doc["Children"] if c["Name"] == "ChassisRoot")
            centre = chassis["Properties"]["CFrame"]["CFrame"]["position"]
            emitters = {c["Name"]: c["Properties"]["CFrame"]["CFrame"]["position"] for c in chassis["Children"]}
            self.assertEqual(set(emitters), {"NitroEmitterA", "NitroEmitterB"})
            anchors = report["gfx_anchors"]
            for name, key, x in (("NitroEmitterA", "nitroA", 0.2), ("NitroEmitterB", "nitroB", -0.2)):
                self.assertEqual(anchors[key], [x, 0.36, 0.58])
                for axis in range(3):
                    self.assertAlmostEqual(emitters[name][axis] + centre[axis], anchors[key][axis], delta=2e-4)
            self.assertEqual(anchors["rearRightWheel"], [0.36, 0.14, 0.34])
            self.assertEqual(anchors["rearLeftWheel"], [-0.36, 0.14, 0.34])
            self.assertFalse(anchors["wheelless"])
            self.assertFalse(anchors["hasExhaust"])

    @unittest.skipUnless(
        Path(r"C:\dev\stk-assets\karts").is_dir() and Path(r"C:\dev\stk-code\data\official_karts.xml").exists(),
        "upstream karts or official_karts.xml not present",
    )
    def test_kart_gfx_anchors_match_upstream_roster(self) -> None:
        import xml.etree.ElementTree as ET
        from tools.stk2rbx.kart_emit import compute_gfx_anchors, parse_kart_xml, read_official_kart_sizes

        sizes = read_official_kart_sizes(Path(r"C:\dev\stk-code\data\official_karts.xml"))
        self.assertEqual(len(sizes), 18)
        wheelless = []
        for kart_id, size in sizes.items():
            kart_xml = Path(r"C:\dev\stk-assets\karts") / kart_id / "kart.xml"
            anchors = compute_gfx_anchors(parse_kart_xml(kart_xml), size)
            self.assertEqual([anchors["height"], anchors["length"]], size[1:])
            if anchors["wheelless"]:
                wheelless.append(kart_id)
            root = ET.parse(kart_xml).getroot()
            for key, tag in (("nitroA", "nitro-emitter-a"), ("nitroB", "nitro-emitter-b")):
                x, y, z = (float(v) for v in root.find("nitro-emitter").find(tag).get("position").split())
                for got, want in zip(anchors[key], (x, y, -z)):
                    self.assertAlmostEqual(got, want, delta=1e-6)
        self.assertEqual(sorted(wheelless), ["gnu", "sara_the_racer", "xue"])
        # Default wheel corners for a kart without <wheels> (kart_model.cpp:L782-L793)
        gnu = compute_gfx_anchors(parse_kart_xml(Path(r"C:\dev\stk-assets\karts\gnu\kart.xml")), sizes["gnu"])
        self.assertAlmostEqual(gnu["rearRightWheel"][0], 0.5 * sizes["gnu"][0], delta=1e-6)
        self.assertAlmostEqual(gnu["rearRightWheel"][2], 0.5 * sizes["gnu"][2], delta=1e-6)

    @unittest.skipUnless(
        Path(r"C:\dev\stk-assets\karts\tux\kart.xml").exists()
        and Path(r"C:\dev\stk-code\data\official_karts.xml").exists(),
        "tux upstream assets or official_karts.xml not present",
    )
    def test_tux_mesh_bounds_match_official_karts_xml(self) -> None:
        import xml.etree.ElementTree as ET
        from tools.stk2rbx.kart_emit import convert_kart, parse_kart_xml

        official_root = ET.parse(r"C:\dev\stk-code\data\official_karts.xml").getroot()
        tux_entry = next(el for el in official_root.findall("kart") if el.get("name") == "tux")
        expected_w = float(tux_entry.get("width", "0"))
        expected_h = float(tux_entry.get("height", "0"))
        expected_l = float(tux_entry.get("length", "0"))

        kdir = Path(r"C:\dev\stk-assets\karts\tux")
        spec = parse_kart_xml(kdir / "kart.xml")
        with tempfile.TemporaryDirectory() as tmp:
            out_model = Path(tmp) / "tux.model.json"
            out_glb_dir = Path(tmp) / "glb"
            report = convert_kart(kdir, out_model, out_glb_dir, revision="18627")

            bounds = report["body_driver_combined_bounds_studs"]
            w, h, length = bounds["size"]
            # At METERS_PER_STUD = 1.0, emitted Body+Driver mesh bounds match official_karts.xml within 2 mm
            self.assertAlmostEqual(w, expected_w, delta=0.002)
            self.assertAlmostEqual(h, expected_h, delta=0.002)
            self.assertAlmostEqual(length, expected_l, delta=0.002)
            # And exact KartModel::loadModels 3-decimal truncation (kart_model.cpp:L775-L777)
            self.assertEqual(bounds["truncated_3dp"], [expected_w, expected_h, expected_l])

            # Check wheel radii vs kart.xml vertical wheel centers (wheel bottoms touch Y = 0)
            parts_by_name = {p["node_name"]: p for p in report["parts"]}
            for wheel in spec.wheels:
                p = parts_by_name[wheel.node_name]
                self.assertAlmostEqual(p["wheel_radius_studs"], wheel.position_m[1], delta=0.001)
                self.assertAlmostEqual(p["origin_studs"][2], -wheel.position_m[2], delta=1e-4)

            arm = report["armature"]
            self.assertIsNotNone(arm)
            self.assertEqual(arm["bind_frame"], 20)
            self.assertEqual(arm["joint_used"], 16)
            self.assertEqual(arm["keyframe_count"], 60)

    def test_item_mesh_bounds_match_source_spm(self) -> None:
        from tools.stk2rbx.item_emit import AUTHORITATIVE_ITEMS, convert_items
        from tools.stk2rbx.spm_writer import SpmSubmesh, SpmVertex, build_box_geometry, write_spmn

        def make_synthetic_manifest(items_dir: Path, out_manifest: Path) -> Path:
            items_map: dict[str, Any] = {}
            for item_def in AUTHORITATIVE_ITEMS:
                if item_def.spm_file == "gift-box.spm":
                    parts = {
                        "Box": {"meshId": "rbxassetid://1001", "textureId": "", "importFlipY180": True},
                        "Ribbon": {"meshId": "rbxassetid://1002", "textureId": "", "importFlipY180": True},
                    }
                elif item_def.spm_file == "nitrotank-big.spm":
                    parts = {
                        "Barrel": {"meshId": "rbxassetid://1003", "textureId": "", "importFlipY180": True},
                        "Logo": {"meshId": "rbxassetid://1004", "textureId": "", "importFlipY180": True},
                    }
                elif item_def.spm_file == "nitrotank-small.spm":
                    parts = {
                        "Bottle": {"meshId": "rbxassetid://1005", "textureId": "", "importFlipY180": True},
                        "Logo": {"meshId": "rbxassetid://1006", "textureId": "", "importFlipY180": True},
                    }
                else:
                    parts = {"Main": {"meshId": "rbxassetid://1000", "textureId": "", "importFlipY180": True}}
                items_map[item_def.item_id] = {"parts": parts}
            out_manifest.write_text(json.dumps({"items": items_map}), encoding="utf-8")
            return out_manifest

        # 1) Synthetic multi-submesh SPMN roundtrip check (no primitive Part fallback)
        with tempfile.TemporaryDirectory() as tmp:
            mdir = Path(tmp) / "models"
            mdir.mkdir()
            for item_def in AUTHORITATIVE_ITEMS:
                if item_def.spm_file == "gift-box.spm":
                    v0, i0 = build_box_geometry((0.0, 0.45, 0.0), (0.88, 0.70, 0.88))
                    v1, i1 = build_box_geometry((0.0, 0.58, 0.0), (0.90, 0.99, 0.90))
                    write_spmn(
                        mdir / item_def.spm_file,
                        [
                            SpmSubmesh("gift-box.png", v0, i0),
                            SpmSubmesh("gift-loop.png", v1, i1),
                        ],
                    )
                elif item_def.spm_file == "nitrotank-big.spm":
                    v0, i0 = build_box_geometry((0.0, 0.5, 0.0), (0.81, 1.39, 1.39))
                    v1, i1 = build_box_geometry((0.0, 0.5, 0.0), (0.80, 0.86, 0.86))
                    write_spmn(
                        mdir / item_def.spm_file,
                        [
                            SpmSubmesh("stk_mod_nitroBarrel.png", v0, i0),
                            SpmSubmesh("stk_mod_nitroLogo.png", v1, i1),
                        ],
                    )
                elif item_def.spm_file == "nitrotank-small.spm":
                    v0, i0 = build_box_geometry((0.0, 0.4, 0.0), (0.40, 0.72, 0.72))
                    v1, i1 = build_box_geometry((0.0, 0.4, 0.0), (0.28, 0.58, 0.58))
                    write_spmn(
                        mdir / item_def.spm_file,
                        [
                            SpmSubmesh("stk_mod_nitroBottle.png", v0, i0),
                            SpmSubmesh("stk_mod_nitroLogo.png", v1, i1),
                        ],
                    )
                else:
                    vs, idxs = build_box_geometry((0.0, 0.5, 0.0), (0.6, 1.0, 0.6))
                    write_spmn(mdir / item_def.spm_file, [SpmSubmesh("placeholder.png", vs, idxs)])

            manifest_path = make_synthetic_manifest(mdir, Path(tmp) / "manifest.json")
            rep = convert_items(
                models_dir=mdir,
                out_glb_dir=Path(tmp) / "glbs",
                out_models_dir=Path(tmp) / "rbx_items",
                report_path=Path(tmp) / "items-report.json",
                out_bounds_lua=Path(tmp) / "ItemBoundsData.lua",
                assets_manifest_path=manifest_path,
                revision="test",
            )
            self.assertEqual(rep["item_count"], len(AUTHORITATIVE_ITEMS))
            gb = next(it for it in rep["items"] if it["item_id"] == "gift-box")
            self.assertEqual(len(gb["subparts"]), 2)
            self.assertAlmostEqual(gb["subparts"][0]["size_studs"][0], 0.88, delta=0.001)
            self.assertAlmostEqual(gb["subparts"][1]["size_studs"][1], 0.99, delta=0.001)
            for item_def in AUTHORITATIVE_ITEMS:
                rbxmx = (Path(tmp) / "rbx_items" / f"{item_def.item_id}.rbxmx").read_text(encoding="utf-8")
                self.assertIn('class="MeshPart"', rbxmx)
                self.assertNotIn('class="Part"', rbxmx)

        # 2) Upstream STK 1.5 models bounds audit when installed
        stk_models = Path(r"C:\Program Files\SuperTuxKart 1.5\data\models")
        manifest_file = Path("assets/items/roblox_assets.json")
        if stk_models.is_dir() and manifest_file.is_file():
            with tempfile.TemporaryDirectory() as tmp:
                rep = convert_items(
                    models_dir=stk_models,
                    out_glb_dir=Path(tmp) / "glbs",
                    out_models_dir=Path(tmp) / "rbx_items",
                    report_path=Path(tmp) / "items-report.json",
                    out_bounds_lua=Path(tmp) / "ItemBoundsData.lua",
                    assets_manifest_path=manifest_file,
                    revision="18627",
                )
                by_id = {it["item_id"]: it for it in rep["items"]}
                for item_def in AUTHORITATIVE_ITEMS:
                    audit = audit_mesh(stk_models / item_def.spm_file)
                    emitted = by_id[item_def.item_id]
                    for ax in range(3):
                        src_size = (audit.bbox_max_m[ax] - audit.bbox_min_m[ax]) * STUDS_PER_METER * item_def.scale
                        self.assertAlmostEqual(emitted["size_studs"][ax], src_size, delta=0.001)

                    # Also verify every exported GLB file accessor bounds match its subpart size
                    if audit.mesh_format == "SPMA" and item_def.item_id == "swatter":
                        expected_parts = 4  # one part per joint, in joint-local space
                    elif audit.mesh_format == "SPMA" and item_def.item_id == "bomb":
                        expected_parts = 2
                    else:
                        expected_parts = len(audit.submeshes)
                    self.assertEqual(len(emitted["subparts"]), expected_parts)
                    for idx, sp in enumerate(emitted["subparts"]):
                        glb_path = Path(tmp) / "glbs" / sp["glb_file"]
                        data = glb_path.read_bytes()
                        jlen = struct.unpack_from("<I", data, 12)[0]
                        gltf = json.loads(data[20 : 20 + jlen].decode("utf-8"))
                        pos_acc = next(a for a in gltf["accessors"] if a.get("type") == "VEC3" and "min" in a)
                        for ax in range(3):
                            glb_size = pos_acc["max"][ax] - pos_acc["min"][ax]
                            self.assertAlmostEqual(glb_size, sp["size_studs"][ax], delta=0.001)
                            if expected_parts == len(audit.submeshes):
                                src_sub = audit.submeshes[idx]
                                src_sub_size = (src_sub.bbox_max_m[ax] - src_sub.bbox_min_m[ax]) * STUDS_PER_METER * item_def.scale
                                self.assertAlmostEqual(glb_size, src_sub_size, delta=0.001)

    def test_fetch_models_delegates_to_svn_dir(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            dest = Path(tmp) / "models"
            with patch(
                "tools.stk2rbx.cli._fetch_svn_dir",
                return_value=("18627", ["banana.spm", "gift-box.spm", "nitrotank-big.spm", "nitrotank-small.spm"]),
            ) as mock_fetch:
                rc = cli_main(["fetch-models", "--dest", str(dest), "--revision", "18627", "--include-media"])
            self.assertEqual(rc, 0)
            mock_fetch.assert_called_once_with("models", dest, revision="18627", include_media=True)

    def test_sandtrack_per_material_chunks_ground_items_and_branches(self) -> None:
        from tools.stk2rbx.track_emit import (
            _parse_graph_branches,
            _parse_quads,
            build_track_collision_chunks,
            export_track_glbs,
            verify_canonical_transforms,
        )

        track_dir = Path(r"C:\dev\stk-assets\tracks\sandtrack")
        if not track_dir.is_dir():
            self.skipTest("Local C:\\dev\\stk-assets\\tracks\\sandtrack not present")

        quads = _parse_quads(track_dir / "quads.xml")
        branches = _parse_graph_branches(track_dir / "graph.xml", quads)
        self.assertEqual(len(branches), 1)
        self.assertEqual(branches[0]["fromQuad"], 148)
        self.assertEqual(branches[0]["toQuad"], 207)
        self.assertEqual(len(branches[0]["points"]), 48)

        chunks = build_track_collision_chunks(track_dir)
        self.assertGreater(len(chunks), 200)
        for ch in chunks:
            self.assertTrue(ch["material"])
            self.assertNotEqual(ch["material"].lower(), "oasis-water.png")

        with tempfile.TemporaryDirectory() as tmp:
            report = export_track_glbs(track_dir, Path(tmp), include_aux=True)
            verify_canonical_transforms(report, chunks)

    def test_catalog_emit_playable_tracks_and_18_karts(self) -> None:
        from tools.stk2rbx.catalog_emit import build_catalog

        repo_root = Path(__file__).resolve().parents[2]
        catalog = build_catalog(repo_root)
        self.assertEqual(
            [t["id"] for t in catalog["tracks"]],
            [
                "sandtrack",
                "zengarden",
                "abyss",
                "lighthouse",
                "snowmountain",
                "xr591",
                "scotland",
                "ravenbridge_mansion",
                "snowtuxpeak",
                "olivermath",
                "mines",
                "fortmagma",
                "minigolf",
                "stk_enterprise",
                "volcano_island",
                "black_forest",
                "hacienda",
                "cornfield_crossing",
                "gran_paradiso_island",
                "candela_city",
                "cocoa_temple",
                "icy_soccer_field",
                "alien_signal",
                "ancient_colosseum_labyrinth",
                "arena_candela_city",
                "battleisland",
                "cave",
                "lasdunasarena",
                "pumpkin_park",
                "stadium",
                "temple",
                "hole_drop",
                "lasdunassoccer",
                "oasis",
                "soccer_field",
                "xr_soccer",
            ],
        )
        # Arena and soccer cards carry a menu thumbnail like every race track.
        self.assertTrue(all(t["screenshotId"].startswith("rbxassetid://") for t in catalog["tracks"]))
        self.assertEqual(
            [t["id"] for t in catalog["tracks"] if t.get("arena")],
            [
                "icy_soccer_field",
                "alien_signal",
                "ancient_colosseum_labyrinth",
                "arena_candela_city",
                "battleisland",
                "cave",
                "lasdunasarena",
                "pumpkin_park",
                "stadium",
                "temple",
                "hole_drop",
                "lasdunassoccer",
                "oasis",
                "soccer_field",
                "xr_soccer",
            ],
        )
        expected_karts = [
            "adiumy",
            "amanda",
            "beastie",
            "emule",
            "gavroche",
            "gnu",
            "hexley",
            "kiki",
            "konqi",
            "nolok",
            "pidgin",
            "puffy",
            "sara_the_racer",
            "sara_the_wizard",
            "suzanne",
            "tux",
            "wilber",
            "xue",
        ]
        self.assertEqual([k["id"] for k in catalog["karts"]], expected_karts)
        self.assertTrue(all(t["playable"] for t in catalog["tracks"]))
        self.assertTrue(all(k["playable"] for k in catalog["karts"]))
        ids = [t["screenshotId"] for t in catalog["tracks"]]
        # arena_candela_city and candela_city ship identical upstream screenshot.jpg bytes (deduplicated in ledger).
        self.assertEqual(len(set(ids)), len(ids) - 1, "track screenshotIds must be distinct except candela_city/arena_candela_city")
        zen = next(t for t in catalog["tracks"] if t["id"] == "zengarden")
        self.assertEqual(zen["screenshotId"], "rbxassetid://109667483620273")

    def test_emit_track_rbxmx_shaders_and_backface_culling(self) -> None:
        from tools.stk2rbx.track_emit import DEFAULT_MATTE_ROUGHNESS_ID, emit_track_rbxmx
        from tools.stk2rbx.track_profiles import TrackProfile

        report = {
            "track_id": "testtrack",
            "submeshes": [
                {"part_name": "Sub_displace", "texture_1": "water.png", "triangle_count": 2, "vertex_count": 4, "world_center_studs": [0, 0, 0], "size_studs": [2, 2, 2]},
                {"part_name": "Sub_solid", "texture_1": "wall.png", "triangle_count": 2, "vertex_count": 4, "world_center_studs": [0, 0, 0], "size_studs": [2, 2, 2]},
                {"part_name": "Sub_nobc", "texture_1": "flag.png", "triangle_count": 2, "vertex_count": 4, "world_center_studs": [0, 0, 0], "size_studs": [2, 2, 2]},
                {"part_name": "Sub_alpha", "texture_1": "leaf.png", "triangle_count": 2, "vertex_count": 4, "world_center_studs": [0, 0, 0], "size_studs": [2, 2, 2]},
            ],
        }
        manifest = {
            "textures": {
                "water.png": "rbxassetid://11",
                "wall.png": "rbxassetid://12",
                "flag.png": "rbxassetid://13",
                "leaf.png": "rbxassetid://14",
            },
            "submeshes": {
                "Sub_displace": {"meshId": "rbxassetid://21"},
                "Sub_solid": {"meshId": "rbxassetid://22"},
                "Sub_nobc": {"meshId": "rbxassetid://23"},
                "Sub_alpha": {"meshId": "rbxassetid://24"},
            },
        }
        mats_meta = {
            "water.png": {"shader": "displace", "normal_map": "", "gloss_map": ""},
            "wall.png": {"shader": "solid", "normal_map": "", "gloss_map": ""},
            "flag.png": {"shader": "solid", "backface_culling": False, "normal_map": "", "gloss_map": ""},
            "leaf.png": {"shader": "alphatest", "normal_map": "", "gloss_map": ""},
        }
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "testtrack.rbxmx"
            emit_track_rbxmx(report, manifest, out, materials_meta=mats_meta, profile=TrackProfile(track_id="testtrack"))
            root = ET.fromstring(out.read_text(encoding="utf-8"))
        by_name: dict[str, tuple[str, str, str, str]] = {}
        for item in root.iter("Item"):
            if item.get("class") != "MeshPart":
                continue
            props = item.find("Properties")
            name = next(s.text for s in props.findall("string") if s.get("name") == "Name")
            bools = {b.get("name"): b.text for b in props.findall("bool")}
            sa = item.find("Item").find("Properties")
            am = next(t.text for t in sa.findall("token") if t.get("name") == "AlphaMode")
            rm = next(c.find("url").text for c in sa.findall("Content") if c.get("name") == "RoughnessMap")
            by_name[name] = (bools["DoubleSided"], bools["CastShadow"], am, rm)
        self.assertEqual(by_name["Sub_displace"], ("true", "false", "1", DEFAULT_MATTE_ROUGHNESS_ID))
        self.assertEqual(by_name["Sub_solid"], ("false", "true", "0", DEFAULT_MATTE_ROUGHNESS_ID))
        self.assertEqual(by_name["Sub_nobc"], ("true", "true", "0", DEFAULT_MATTE_ROUGHNESS_ID))
        self.assertEqual(by_name["Sub_alpha"], ("false", "true", "1", DEFAULT_MATTE_ROUGHNESS_ID))

    def test_resolve_track_models_skips_reverse_only_objects(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            scene = ET.fromstring(
                "<scene><track model='main.spm'>"
                "<static-object model='forward.spm'/>"
                "<static-object model='rev.spm' if='isTrackReverse'/>"
                "</track>"
                "<object type='animation' interaction='ghost' model='fwd_anim.spm'/>"
                "<object type='animation' interaction='ghost' model='rev_anim.spm' if='isReverse'/>"
                "</scene>"
            )
            placed = resolve_track_models(Path(tmp), scene)
            self.assertEqual([p.model for p in placed], ["forward.spm", "fwd_anim.spm"])

    def test_excise_buried_slow_triangles_and_split_components(self) -> None:
        import dataclasses
        from tools.stk2rbx.kart_emit import SpmSubmeshGeom
        from tools.stk2rbx.track_emit import (
            _build_road_grid,
            _excise_buried_slow_triangles,
            _split_connected_components,
        )
        from tools.stk2rbx.xml_parser import MaterialData

        # Road strip x in [-5, 5], z in [-10, 10], y = 1.0
        road_sub = SpmSubmeshGeom(
            submesh_index=0,
            material_id=0,
            texture_1="road.png",
            texture_2="",
            positions_stk=[(-5.0, 1.0, -10.0), (5.0, 1.0, -10.0), (5.0, 1.0, 10.0), (-5.0, 1.0, 10.0)],
            normals_stk=[(0.0, 1.0, 0.0)] * 4,
            uv1=[(0.0, 0.0)] * 4,
            indices_stk=[0, 2, 1, 0, 3, 2],
            bbox_min_stk=(-5.0, 1.0, -10.0),
            bbox_max_stk=(5.0, 1.0, 10.0),
        )
        # Grass at y = 0.95 (5 cm below road) spanning x in [-20, 20], z in [-10, 10]
        grass_buried = SpmSubmeshGeom(
            submesh_index=1,
            material_id=1,
            texture_1="grass.png",
            texture_2="",
            positions_stk=[(-20.0, 0.95, -10.0), (20.0, 0.95, -10.0), (20.0, 0.95, 10.0), (-20.0, 0.95, 10.0)],
            normals_stk=[(0.0, 1.0, 0.0)] * 4,
            uv1=[(0.0, 0.0)] * 4,
            indices_stk=[0, 2, 1, 0, 3, 2],
            bbox_min_stk=(-20.0, 0.95, -10.0),
            bbox_max_stk=(20.0, 0.95, 10.0),
        )
        # Grass at y = -2.0 (3 m below bridge) must be preserved
        grass_under_bridge = dataclasses.replace(
            grass_buried,
            positions_stk=[(-20.0, -2.0, -10.0), (20.0, -2.0, -10.0), (20.0, -2.0, 10.0), (-20.0, -2.0, 10.0)],
            bbox_min_stk=(-20.0, -2.0, -10.0),
            bbox_max_stk=(20.0, -2.0, 10.0),
        )
        mats = {
            "road.png": MaterialData(name="road.png", max_speed_fraction=1.0),
            "grass.png": MaterialData(name="grass.png", max_speed_fraction=0.75),
        }
        grid = _build_road_grid([(road_sub, "road.png"), (grass_buried, "grass.png")], mats)
        excised = _excise_buried_slow_triangles(grass_buried, grid)
        self.assertGreater(len(excised.indices_stk), 0)
        # No kept triangle centroid should lie inside the road strip x in [-4.5, 4.5]
        tris = [
            (excised.indices_stk[k], excised.indices_stk[k + 1], excised.indices_stk[k + 2])
            for k in range(0, len(excised.indices_stk), 3)
        ]
        for i0, i1, i2 in tris:
            cx = (excised.positions_stk[i0][0] + excised.positions_stk[i1][0] + excised.positions_stk[i2][0]) / 3.0
            self.assertGreater(abs(cx), 4.5)
        comps = _split_connected_components(tris, excised.positions_stk)
        self.assertEqual(len(comps), 2, "left and right embankments must split into 2 disjoint components")

        preserved = _excise_buried_slow_triangles(grass_under_bridge, grid)
        self.assertEqual(len(preserved.indices_stk), 6)


RACE_TRACK_IDS = [
    "abyss",
    "black_forest",
    "candela_city",
    "cocoa_temple",
    "cornfield_crossing",
    "fortmagma",
    "gran_paradiso_island",
    "hacienda",
    "lighthouse",
    "mines",
    "minigolf",
    "olivermath",
    "ravenbridge_mansion",
    "sandtrack",
    "scotland",
    "snowmountain",
    "snowtuxpeak",
    "stk_enterprise",
    "volcano_island",
    "xr591",
    "zengarden",
]


class TestTrackAudit(unittest.TestCase):
    def test_tier_rules(self) -> None:
        self.assertEqual(classify(["particle-emitter", "lightshaft", "displace", "decorative-animation"])[0], 1)
        self.assertEqual(classify(["weather"])[0], 2)
        self.assertEqual(classify(["billboard", "sfx-emitter", "has-gravity", "zipper"])[0], 2)
        self.assertEqual(classify(["weather", "check-sphere"])[0], 3)
        # Ported by CheckCannon / CannonAnimation / TrackObjectWorld (library variants via the recursive
        # `track_scene.resolve_track_objects`): no longer blockers.
        for ported in (
            "cannon",
            "movable-physics",
            "moving-obstacle",
            "explode-object",
            "flatten-object",
            "library-movable-physics",
            "library-moving-obstacle",
            "library-explode-object",
            "library-flatten-object",
        ):
            self.assertEqual(classify(["weather", ported])[0], 2, ported)
            self.assertEqual(classify([ported])[0], 1, ported)

    def test_disabled_library_movables_are_counted_next_to_the_total(self) -> None:
        from collections import Counter

        from tools.stk2rbx.track_audit import PORTED_MECHANICS, TrackAudit, _mechanic_cell

        scene = (
            "<scene>"
            '<object type="movable" id="a" model="a.spm" shape="box" mass="1"/>'
            '<object type="movable" id="b" model="b.spm" shape="box" mass="1" if="false"/>'
            '<object type="movable" id="c" model="c.spm" shape="box" mass="1" if="isEasterEgg"/>'
            "</scene>"
        )
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "scene.xml"
            path.write_text(scene, encoding="utf-8")
            mechanics = scan_scene(path)[0]
        self.assertEqual(mechanics["movable-physics"], 3)
        self.assertEqual(mechanics["movable-physics-disabled"], 1)  # only the literal `false`
        audit = TrackAudit(track_id="t", name="T", laps=3, is_during_day=True, mechanics=Counter(mechanics))
        self.assertEqual(_mechanic_cell(audit, PORTED_MECHANICS), "movable-physics×3 (1 disabled by `if=false`)")

    def test_unverified_music_gets_a_verified_fallback_note(self) -> None:
        from tools.stk2rbx.track_audit import MusicInfo, TrackAudit, _notes

        audits = [
            TrackAudit(track_id="candela_city", name="C", laps=3, is_during_day=False, music=[MusicInfo("theGreatFair.music")]),
            TrackAudit(track_id="cocoa_temple", name="T", laps=3, is_during_day=True, music=[MusicInfo("cocoa_river.music")]),
            TrackAudit(track_id="zengarden", name="Z", laps=4, is_during_day=False, music=[MusicInfo("garden.music", license="CC-BY-SA 3.0")]),
        ]
        text = "\n".join(_notes(audits))
        self.assertIn("`theGreatFair.music`", text)
        self.assertIn("`SkyVibe-HighFrequency`", text)
        self.assertIn("`cocoa_river.music`", text)
        self.assertIn("`hacienda`", text)
        self.assertNotIn("garden.music", text)

    def test_race_track_filter(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            for attrs, expected in (
                ("", True),
                ('ctf="Y"', True),
                ('arena="Y"', False),
                ('soccer="Y"', False),
                ('internal="Y"', False),
                ('cutscene="Y"', False),
            ):
                path = Path(tmp) / "track.xml"
                path.write_text(f'<track name="T" version="7" {attrs}/>', encoding="utf-8")
                self.assertEqual(is_racing_track(parse_track_xml(path)), expected, attrs)

    def test_scene_mechanics_respect_interaction(self) -> None:
        scene = (
            "<scene>"
            '<object type="animation" interaction="ghost" model="a.spm"><curve/></object>'
            '<object type="animation" interaction="static" model="b.spm"><curve/></object>'
            '<object type="movable" interaction="movable" model="c.spm"/>'
            '<checks><cannon p1="0 0 0" p2="1 0 0"/></checks>'
            "</scene>"
        )
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "scene.xml"
            path.write_text(scene, encoding="utf-8")
            mechanics = scan_scene(path)[0]
        self.assertEqual(mechanics["decorative-animation"], 1)
        self.assertEqual(mechanics["moving-obstacle"], 1)
        self.assertEqual(mechanics["movable-physics"], 1)
        self.assertEqual(mechanics["cannon"], 1)

    def test_license_stanzas(self) -> None:
        text = "Files: *.music\nLicense: NA\n\nFiles: a.ogg\n b.ogg\nLicense: CC-BY-SA 3.0\n"
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "licenses.txt"
            path.write_text(text, encoding="utf-8")
            stanzas = parse_license_stanzas(path)
        self.assertEqual(license_for(stanzas, "b.ogg"), "CC-BY-SA 3.0")
        self.assertEqual(license_for(stanzas, "A.ogg"), "CC-BY-SA 3.0 (listed as a.ogg)")
        self.assertEqual(license_for(stanzas, "missing.ogg"), "")

    @unittest.skipUnless(
        Path(r"C:\dev\stk-assets\tracks\zengarden\track.xml").exists(), "run `stk2rbx fetch-meta` first"
    )
    def test_audit_finds_the_21_official_race_tracks(self) -> None:
        audits = {a.track_id: a for a in audit_all(Path(r"C:\dev\stk-assets"))}
        self.assertEqual(sorted(audits), RACE_TRACK_IDS)
        self.assertEqual(audits["sandtrack"].tier, 1)
        self.assertEqual(audits["zengarden"].tier, 1)
        self.assertEqual(audits["lighthouse"].tier, 2)
        self.assertEqual(audits["olivermath"].tier, 1)  # only a cannon, now ported
        # Library movables / movers are ported: the last Tier 3 tracks keep only their Tier 2 mechanics.
        self.assertEqual(audits["cornfield_crossing"].tier, 1)
        for track_id in ("candela_city", "cocoa_temple", "gran_paradiso_island", "hacienda"):
            self.assertEqual(audits[track_id].tier, 2, track_id)
        cocoa = audits["cocoa_temple"].mechanics
        self.assertEqual(cocoa["library-movable-physics"], 200)
        self.assertEqual(cocoa["library-movable-physics-disabled"], 189)
        self.assertEqual(audits["candela_city"].mechanics["library-moving-obstacle"], 2)
        self.assertEqual(sum(1 for a in audits.values() if a.tier == 3), 0)
        for track_id, music_file in (("candela_city", "theGreatFair.music"), ("cocoa_temple", "cocoa_river.music")):
            self.assertEqual([m.license for m in audits[track_id].music], [""], music_file)  # still unverified


SANDTRACK_ASSETS = Path(r"C:\dev\stk-assets\tracks\sandtrack\sandtrack_track.spm")


@unittest.skipUnless(SANDTRACK_ASSETS.exists(), r"needs the sandtrack fetch in C:\dev\stk-assets")
class TestSandtrackReemit(unittest.TestCase):
    """The generic emitter must reproduce the shipped Shifting Sands files byte for byte."""

    @classmethod
    def setUpClass(cls) -> None:
        import json
        import shutil
        import subprocess
        import xml.etree.ElementTree as ET

        from tools.stk2rbx import track_emit as te

        cls.repo = Path(__file__).resolve().parents[2]
        assets = Path(r"C:\dev\stk-assets")
        track = assets / "tracks" / "sandtrack"
        cls.tmp = tempfile.TemporaryDirectory()
        out = Path(cls.tmp.name)
        glb = out / "glb"
        report = te.export_track_glbs(track, glb, include_aux=True, assets_root=assets)
        chunks = te.build_track_collision_chunks(track, assets_root=assets)
        te.verify_canonical_transforms(report, chunks)
        te.emit_track_collision_lua(chunks, out / "SandtrackCollisionData.lua", "18627")
        te.emit_track_data_lua(report, out / "SandtrackData.lua", "18627")
        manifest = json.loads((cls.repo / "assets/tracks/sandtrack/roblox_assets.json").read_text(encoding="utf-8"))
        meta: dict[str, dict[str, str]] = {}
        for mpath in (track.parents[1] / "textures" / "materials.xml", track / "materials.xml"):
            if mpath.is_file():
                for m in ET.parse(mpath).getroot().iter("material"):
                    name = (m.get("name") or "").lower()
                    entry = meta.setdefault(name, {"normal_map": ""})
                    if m.get("normal-map"):
                        entry["normal_map"] = m.get("normal-map", "")
        te.emit_track_rbxmx(report, manifest, out / "sandtrack.rbxmx", materials_meta=meta)
        cls.have_stylua = shutil.which("stylua") is not None
        if cls.have_stylua:
            subprocess.run(
                ["stylua", str(out / "SandtrackData.lua"), str(out / "SandtrackCollisionData.lua")], check=True
            )
        cls.out = out

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    @staticmethod
    def _same(a: Path, b: Path) -> bool:
        return a.read_bytes().replace(b"\r\n", b"\n") == b.read_bytes().replace(b"\r\n", b"\n")

    def test_rbxmx_is_identical(self) -> None:
        self.assertTrue(self._same(self.out / "sandtrack.rbxmx", self.repo / "assets/roblox/tracks/sandtrack.rbxmx"))

    def test_lua_data_is_identical(self) -> None:
        if not self.have_stylua:
            self.skipTest("stylua not installed")
        self.assertTrue(self._same(self.out / "SandtrackData.lua", self.repo / "src/shared/track/SandtrackData.lua"))
        self.assertTrue(
            self._same(
                self.out / "SandtrackCollisionData.lua", self.repo / "src/server/trackdata/SandtrackCollisionData.lua"
            )
        )

    def test_visual_parts_never_collide_or_query(self) -> None:
        import xml.etree.ElementTree as ET

        root = ET.parse(self.out / "sandtrack.rbxmx").getroot()
        parts = [i for i in root.iter("Item") if i.get("class") == "MeshPart"]
        self.assertGreater(len(parts), 100)
        for part in parts:
            props = part.find("Properties")
            flags = {b.get("name"): b.text for b in props.findall("bool")}
            self.assertEqual(flags["CanCollide"], "false")
            self.assertEqual(flags["CanQuery"], "false")
            self.assertEqual(flags["CanTouch"], "false")
            self.assertEqual(flags["Anchored"], "true")
        names = {n.text for n in root.iter("string") if n.get("name") == "Name"}
        self.assertNotIn("MainTrack", names)


class TestMultiTrackPipeline(unittest.TestCase):
    def test_asset_cache_uploads_identical_bytes_once(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            a, b, c = root / "a.png", root / "b.png", root / "c.png"
            a.write_bytes(b"same bytes")
            b.write_bytes(b"same bytes")  # same content, different track / name
            c.write_bytes(b"other bytes")
            cache = AssetCache(root / "ledger.json")
            calls: list[str] = []

            def upload(path: Path) -> str:
                calls.append(path.name)
                return f"id-{len(calls)}"

            self.assertEqual(cache.cached_upload(a, "Decal", upload, "t1/a"), ("id-1", False))
            self.assertEqual(cache.cached_upload(b, "Decal", upload, "t2/b"), ("id-1", True))
            self.assertEqual(cache.cached_upload(c, "Decal", upload, "t2/c"), ("id-2", False))
            # Same bytes uploaded as a different asset type is a different asset.
            self.assertEqual(cache.cached_upload(a, "Model", upload, "t1/a"), ("id-3", False))
            self.assertEqual(calls, ["a.png", "c.png", "a.png"])
            self.assertEqual((cache.stats.hits, cache.stats.misses), (1, 3))
            # The ledger survives a reload and a resolved id alone counts as a hit.
            reloaded = AssetCache(root / "ledger.json")
            reloaded.record(c, "Decal", resolved_id="rbxassetid://77")
            self.assertTrue(reloaded.cached_upload(c, "Decal", upload, "t3/c", dry_run=True)[1])
            self.assertEqual(calls, ["a.png", "c.png", "a.png"])

    def test_lod_group_uses_highest_detail_first(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            scene = ET.fromstring(
                "<scene><lod><group name='bridge'>"
                "<static-object lod_distance='500' lod_group='bridge' model='b500.spm'/>"
                "<static-object lod_distance='50' lod_group='bridge' model='b50.spm'/>"
                "<static-object lod_distance='150' lod_group='bridge' model='b150.spm'/>"
                "</group></lod>"
                "<track model='main.spm'>"
                "<static-object lod_instance='true' lod_group='bridge' xyz='1 2 3' scale='2 2 2'/>"
                "<static-object model='ground.spm' interaction='physics-only'/>"
                "</track>"
                "<object type='animation' interaction='ghost' model='clouds.spm'/>"
                "</scene>"
            )
            self.assertEqual(parse_lod_groups(scene)["bridge"][0][0], "b50.spm")
            placed = resolve_track_models(root, scene)
            self.assertEqual([p.model for p in placed], ["b50.spm", "ground.spm", "clouds.spm"])
            self.assertEqual(placed[0].collide, "exact")  # LOD node collides with its first model
            self.assertTrue(placed[0].visual)
            self.assertFalse(placed[1].visual)  # physics-only is collision only
            self.assertEqual(placed[2].collide, "none")  # ghost objects have no body
            self.assertEqual(camel_prefix("bridge_LOD50.spm"), "BridgeLod50")

    def test_substitute_textures_are_deterministic_pngs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            one, two = Path(tmp) / "one.png", Path(tmp) / "two.png"
            write_png(one, 16, 16, tiled_noise(16, 5, (100, 100, 100), 30))
            write_png(two, 16, 16, tiled_noise(16, 5, (100, 100, 100), 30))
            self.assertEqual(one.read_bytes(), two.read_bytes())
            self.assertEqual(one.read_bytes()[1:4], b"PNG")


class TestOpenCloudTosGate(unittest.TestCase):
    def test_hard_blocked_filename_rejected_even_when_verified(self) -> None:
        from tools.stk2rbx.open_cloud_upload import TOSComplianceError, check_image_tos_gate

        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / "stkflag_pinkStartingLine_a.png"
            bad.write_bytes(b"not-even-used")
            with self.assertRaises(TOSComplianceError) as ctx:
                check_image_tos_gate(bad, tos_verified=True)
            self.assertIn("HARD DENYLIST", str(ctx.exception))

    def test_blocked_sha256_rejected_even_if_renamed_and_verified(self) -> None:
        from tools.stk2rbx import open_cloud_upload as ocu

        with tempfile.TemporaryDirectory() as tmp:
            renamed = Path(tmp) / "innocent_looking_name.png"
            renamed.write_bytes(b"blocked-raw-bytes")
            import hashlib

            digest = hashlib.sha256(b"blocked-raw-bytes").hexdigest()
            with patch.object(ocu, "TOS_BLOCKED_SHA256S", frozenset({digest})):
                with self.assertRaises(ocu.TOSComplianceError) as ctx:
                    ocu.check_image_tos_gate(renamed, tos_verified=True)
                self.assertIn("HASH DENYLIST", str(ctx.exception))

    def test_risky_and_unverified_filenames_require_verification(self) -> None:
        from tools.stk2rbx.open_cloud_upload import TOSComplianceError, check_image_tos_gate

        with tempfile.TemporaryDirectory() as tmp:
            for risky_name in ("track_banner.png", "sponsor_sign.png", "donate_flag.png", "promo_ad.png"):
                p = Path(tmp) / risky_name
                p.write_bytes(b"clean-bytes")
                with self.assertRaises(TOSComplianceError) as ctx:
                    check_image_tos_gate(p, tos_verified=False)
                self.assertIn("RISKY TEXTURE NAME", str(ctx.exception))

            grass = Path(tmp) / "grass.png"
            grass.write_bytes(b"clean-bytes")
            with self.assertRaises(TOSComplianceError) as ctx:
                check_image_tos_gate(grass, tos_verified=False)
            self.assertIn("UNVERIFIED IMAGE", str(ctx.exception))

            # Allowed when explicitly verified via flag or manifest list
            check_image_tos_gate(grass, tos_verified=True)
            check_image_tos_gate(Path(tmp) / "track_banner.png", verified_files={"track_banner.png"})

    def test_upload_decal_image_enforces_gate_before_http(self) -> None:
        from tools.stk2rbx import open_cloud_upload as ocu

        with tempfile.TemporaryDirectory() as tmp:
            banner = Path(tmp) / "track_banner.png"
            banner.write_bytes(b"clean-png")
            with patch.object(ocu, "_http_json") as mock_http:
                with self.assertRaises(ocu.TOSComplianceError):
                    ocu.upload_decal_image(banner, "Test", "123", "key")
                mock_http.assert_not_called()

                mock_http.return_value = {"done": True, "response": {"assetId": "999"}}
                asset_id = ocu.upload_decal_image(banner, "Test", "123", "key", tos_verified=True)
                self.assertEqual(asset_id, "999")
                mock_http.assert_called_once()

    def test_start_banner_has_clean_top_start_and_transparent_bottom(self) -> None:
        from tools.stk2rbx.substitute_textures import start_banner

        px = start_banner(1024, 512)
        self.assertEqual(len(px), 1024 * 512)
        # Top region (y=52..137) has opaque pink START pixels
        top_opaque = sum(1 for y in range(52, 138) for x in range(1024) if px[y * 1024 + x][3] == 255)
        self.assertGreater(top_opaque, 5000)
        # Lower region (y >= 175) where Donate.supertuxkart.net used to live is 100% transparent
        bottom_opaque = sum(1 for y in range(175, 512) for x in range(1024) if px[y * 1024 + x][3] != 0)
        self.assertEqual(bottom_opaque, 0)


STK_MODELS = Path(r"C:\dev\stk-assets\models")


@unittest.skipUnless(
    (STK_MODELS / "swatter.spm").exists() and (STK_MODELS / "swatter_anim.spm").exists(),
    "Local stk-assets swatter meshes not present",
)
class TestSwatterArmature(unittest.TestCase):
    """swatter.spm / swatter_anim.spm skeleton, joint split and Luau clip emission (swatter.cpp, ge_animation.hpp)."""

    def test_armature_parse_matches_the_spm_layout(self) -> None:
        from tools.stk2rbx.spm_armature import read_spm_armature

        swatter = read_spm_armature(STK_MODELS / "swatter.spm")
        anim = read_spm_armature(STK_MODELS / "swatter_anim.spm")
        self.assertEqual(swatter.joint_names, ["Arm", "Hand", "Swatter", "Swatter.001"])
        self.assertEqual(swatter.parents, [-1, 0, 1, 2])
        self.assertEqual(anim.joint_names, swatter.joint_names)
        self.assertEqual(len(swatter.vertex_skin), 573)
        self.assertEqual(len(anim.vertex_skin), 573)
        self.assertEqual([f for f, _ in swatter.frames][0], 0)
        self.assertEqual([f for f, _ in swatter.frames][-1], 39)
        self.assertEqual([f for f, _ in anim.frames][-1], 39)
        # The head squashes on impact (keyframe 18): scale 1.5 x 0.8 x 1.17.
        squash = dict(swatter.frames)[18][3].scale
        self.assertAlmostEqual(squash[0], 1.5, places=3)
        self.assertAlmostEqual(squash[1], 0.8, places=3)

    def test_parts_carry_into_the_bomb_removal_pose(self) -> None:
        from tools.stk2rbx.spm_armature import check_rigid_reuse, read_spm_armature

        errors, blended = check_rigid_reuse(
            read_spm_armature(STK_MODELS / "swatter.spm"), read_spm_armature(STK_MODELS / "swatter_anim.spm")
        )
        self.assertEqual(blended, 21)
        for joint in (0, 2, 3):
            self.assertLess(errors[joint], 1e-4, f"joint {joint} is an exact rigid copy")
        # A few hand vertices differ by up to 1.9 cm between the two meshes (docs/divergences.md).
        self.assertLess(errors[1], 0.02)

    def test_split_keeps_every_triangle_in_joint_local_space(self) -> None:
        from tools.stk2rbx.item_emit import _split_swatter_spm
        from tools.stk2rbx.kart_emit import read_spm_mesh
        from tools.stk2rbx.spm_armature import read_spm_armature

        spm = read_spm_mesh(STK_MODELS / "swatter.spm")
        arm = read_spm_armature(STK_MODELS / "swatter.spm")
        parts, straddling = _split_swatter_spm(spm, arm)
        self.assertEqual([name for name, _ in parts], ["Arm", "Hand", "Swatter", "SwatterHead"])
        self.assertEqual(sum(len(sub.indices_stk) // 3 for _, sub in parts), len(spm.submeshes[0].indices_stk) // 3)
        self.assertEqual(straddling, 30)
        # Joint-local space: the head part is centred near its joint origin, not 1.5 m up the model.
        head = dict(parts)["SwatterHead"]
        top = max(p[1] for p in head.positions_stk)
        self.assertLess(abs(top), 0.1)

    def test_emitted_luau_clip_data_is_valid(self) -> None:
        from tools.stk2rbx.item_emit import _emit_swatter_anim_lua
        from tools.stk2rbx.spm_armature import read_spm_armature

        with tempfile.TemporaryDirectory() as td:
            out = Path(td) / "SwatterAnimData.lua"
            report = _emit_swatter_anim_lua(
                read_spm_armature(STK_MODELS / "swatter.spm"),
                read_spm_armature(STK_MODELS / "swatter_anim.spm"),
                "models",
                out,
                "18627",
            )
            text = out.read_text(encoding="utf-8")
        self.assertIn("SPDX-License-Identifier: GPL-3.0-or-later", text)
        self.assertIn("SwatterAnimData.swatter = table.freeze({", text)
        self.assertIn("SwatterAnimData.bombRemoval = table.freeze({", text)
        self.assertEqual(text.count("{ frame = "), 24)  # 12 keyframes per clip
        self.assertIn("scale = { 1.5, 0.8, 1.169229 }", text)
        self.assertEqual(report["blended_vertices_skipped"], 21)


@unittest.skipUnless((STK_MODELS / "thunderbird.spm").is_file(), "stk-assets thunderbird.spm not available")
class TestThunderbirdArmature(unittest.TestCase):
    """thunderbird.spm: two armatures, skinned bird body, rigid traffic light (referee.cpp, sp_mesh.cpp:L148-L166)."""

    @classmethod
    def setUpClass(cls) -> None:
        from tools.stk2rbx.kart_emit import read_spm_mesh
        from tools.stk2rbx.referee_emit import load_referee_skeleton, read_referee_config

        cls.path = STK_MODELS / "thunderbird.spm"
        cls.spm = read_spm_mesh(cls.path)
        cls.skeleton = load_referee_skeleton(cls.path, cls.spm)
        cls.config = read_referee_config(STK_MODELS / "referee.xml")

    def test_two_armatures_with_global_joint_numbering(self) -> None:
        from tools.stk2rbx.spm_armature import read_spm_armatures

        light, body = read_spm_armatures(self.path)
        self.assertEqual(light.joint_names, ["Bone"])
        self.assertEqual(len(body.joint_names), 30)
        self.assertEqual((light.joint_offset, body.joint_offset), (0, 1))
        self.assertEqual(len(body.vertex_skin), 238)
        self.assertEqual(len(self.skeleton.body_skin), 150)
        self.assertEqual(len(self.skeleton.light_skin), 88)
        blended = sum(1 for _, w in self.skeleton.body_skin if sum(1 for x in w if x > 1e-3) > 1)
        self.assertEqual(blended, 49)
        # `neck` is listed before its parent `trunk`: forward kinematics must not assume parent-first order.
        self.assertLess(body.joint_names.index("neck"), body.joint_names.index("trunk"))

    def test_referee_xml_values(self) -> None:
        c = self.config
        self.assertEqual((c.first_start_frame, c.last_start_frame), (265, 290))
        self.assertEqual((c.first_rescue_frame, c.last_rescue_frame), (625, 700))
        self.assertEqual(c.start_offset, (-1.2, 2.0, 2.0))
        self.assertAlmostEqual(c.scale, 0.2)
        self.assertEqual(c.start_rotation, (0.0, 180.0, 0.0))

    def test_skinning_reproduces_the_bind_pose_and_moves_the_wings(self) -> None:
        from tools.stk2rbx.referee_emit import skin_vertex
        from tools.stk2rbx.spm_armature import world_matrices_at_key

        body = self.skeleton.body
        positions = self.spm.submeshes[0].positions_stk
        bind_worlds = world_matrices_at_key(body, 0)
        for pos, skin in zip(positions, self.skeleton.body_skin):
            out = skin_vertex(body, pos, skin, bind_worlds, bind_worlds)
            for a, b in zip(out, pos):
                self.assertAlmostEqual(a, b, places=5)
        # Start loop key 274: the wings flap up from the flat bind pose.
        key = next(i for i, (f, _) in enumerate(body.frames) if f == 274)
        flap = world_matrices_at_key(body, key)
        moved = [
            math.dist(skin_vertex(body, p, s, flap, bind_worlds), p)
            for p, s in zip(positions, self.skeleton.body_skin)
        ]
        self.assertGreater(max(moved), 0.3)
        self.assertTrue(all(math.isfinite(m) for m in moved))

    def test_traffic_light_is_rigid_and_scaled(self) -> None:
        light = self.skeleton.light
        for joints, weights in self.skeleton.light_skin:
            self.assertEqual(joints[0], 0)
            self.assertAlmostEqual(weights[0], 1.0, places=3)
        self.assertAlmostEqual(dict(light.frames)[0][0].scale[0], 2.41, places=2)
        # The light is scaled to nothing during the rescue loop (it is not shown there).
        self.assertTrue(all(c < 1e-3 for c in dict(light.frames)[659][0].scale))

    def test_skinned_glb_is_consistent(self) -> None:
        from tools.stk2rbx.referee_emit import build_body_submesh, stk_to_rbx_affine, write_skinned_glb
        from tools.stk2rbx.spm_armature import JointPose, mat_mul, pose_matrix, world_matrices_at_key

        spm = type(self).spm
        saved = [list(s.positions_stk) for s in spm.submeshes]
        try:
            for s in spm.submeshes:
                s.positions_stk = [(x * 0.2, y * 0.2, z * 0.2) for x, y, z in s.positions_stk]
            sub = build_body_submesh(spm)
            with tempfile.TemporaryDirectory() as td:
                out = Path(td) / "body.glb"
                info = write_skinned_glb(sub, self.skeleton.body, self.skeleton.body_skin, out, "Body", 0.2)
                blob = out.read_bytes()
        finally:
            for s, p in zip(spm.submeshes, saved):
                s.positions_stk = p
        self.assertEqual(info["joint_count"], 30)
        self.assertEqual(info["blended_vertices"], 49)
        json_len, json_type = struct.unpack_from("<II", blob, 12)
        self.assertEqual(json_type, 0x4E4F534A)
        gltf = json.loads(blob[20 : 20 + json_len])
        bin_off = 20 + json_len + 8
        skin = gltf["skins"][0]
        self.assertEqual(len(skin["joints"]), 30)
        prim = gltf["meshes"][0]["primitives"][0]
        self.assertEqual(set(prim["attributes"]), {"POSITION", "NORMAL", "TEXCOORD_0", "JOINTS_0", "WEIGHTS_0"})

        def view_bytes(acc_idx: int) -> bytes:
            acc = gltf["accessors"][acc_idx]
            view = gltf["bufferViews"][acc["bufferView"]]
            return blob[bin_off + view["byteOffset"] : bin_off + view["byteOffset"] + view["byteLength"]]

        n = gltf["accessors"][prim["attributes"]["POSITION"]]["count"]
        self.assertEqual(n, 150)
        weights = struct.unpack(f"<{n * 4}f", view_bytes(prim["attributes"]["WEIGHTS_0"]))
        joints = struct.unpack(f"<{n * 4}B", view_bytes(prim["attributes"]["JOINTS_0"]))
        for v in range(n):
            self.assertAlmostEqual(sum(weights[v * 4 : v * 4 + 4]), 1.0, places=5)
            self.assertTrue(all(j < 30 for j in joints[v * 4 : v * 4 + 4]))

        # inverseBindMatrices * (node world from the glTF TRS) == identity, in Roblox space.
        ibm = struct.unpack(f"<{30 * 16}f", view_bytes(skin["inverseBindMatrices"]))
        nodes = gltf["nodes"]
        parent_of = {c: i for i, nd in enumerate(nodes) for c in nd.get("children", [])}

        def local(node: dict) -> list[list[float]]:
            return pose_matrix(
                JointPose(
                    loc=tuple(node["translation"]),
                    rot=tuple(node["rotation"]),
                    scale=tuple(node.get("scale", (1.0, 1.0, 1.0))),
                )
            )

        def world(i: int) -> list[list[float]]:
            m = local(nodes[i])
            return m if i not in parent_of else mat_mul(world(parent_of[i]), m)

        worlds = world_matrices_at_key(self.skeleton.body, 0)
        for j, node_idx in enumerate(skin["joints"]):
            inv = [[ibm[j * 16 + col * 4 + row] for col in range(4)] for row in range(4)]
            prod = mat_mul(inv, world(node_idx))
            for r in range(4):
                for c in range(4):
                    self.assertAlmostEqual(prod[r][c], 1.0 if r == c else 0.0, places=4)
            # The glTF joint world equals the converter's S*M*S conversion of the STK bind world matrix.
            expect = stk_to_rbx_affine(worlds[j], 0.2)
            got = world(node_idx)
            for r in range(3):
                for c in range(4):
                    self.assertAlmostEqual(got[r][c], expect[r][c], places=4)

    def test_importer_bone_rest_frames_match_the_stk_bind_pose(self) -> None:
        """Roblox's importer re-orients the bones, but their positions must be (-x, y, z) * 0.2 * STK minus the centre."""
        from tools.stk2rbx.referee_emit import REFEREE_SCALE, bone_rest_world_positions, load_bone_rest
        from tools.stk2rbx.spm_armature import world_matrices_at_key

        rest = load_bone_rest()
        positions = bone_rest_world_positions(rest)
        body = self.skeleton.body
        self.assertEqual(sorted(positions), sorted(body.joint_names))
        worlds = world_matrices_at_key(body, 0)
        cx, cy, cz = rest.part_center
        for j, name in enumerate(body.joint_names):
            sx, sy, sz = (worlds[j][i][3] * REFEREE_SCALE for i in range(3))
            self.assertLess(math.dist((-sx - cx, sy - cy, sz - cz), positions[name]), 1e-4, name)
        for bone in rest.bones:
            r = bone["cf"][3:12]
            for a in range(3):
                for b in range(3):
                    dot = sum(r[a * 3 + k] * r[b * 3 + k] for k in range(3))
                    self.assertAlmostEqual(dot, 1.0 if a == b else 0.0, places=3, msg=bone["name"])

    def test_emitted_anim_lua_keys_cover_both_loops(self) -> None:
        import re

        from tools.stk2rbx.referee_emit import emit_referee_anim_lua

        with tempfile.TemporaryDirectory() as td:
            out = Path(td) / "RefereeAnimData.lua"
            info = emit_referee_anim_lua(self.skeleton, self.config, "models", out, "18627")
            text = out.read_text(encoding="utf-8")
        self.assertEqual(info["body_start_keys"], 8)
        self.assertEqual(info["body_rescue_keys"], 20)
        self.assertIn("firstStartFrame = 265", text)
        self.assertIn("lastRescueFrame = 700", text)
        self.assertIn("RefereeAnimData.body", text)
        self.assertIn("RefereeAnimData.light", text)
        # The start loop must be bracketed by keys on both sides (key <= 265 and key >= 290).
        body_start = text.split("RefereeAnimData.body")[1].split("start = ")[1].split("rescue = ")[0]
        frames = [int(x) for x in re.findall(r"frame = (\d+)", body_start)]
        self.assertLessEqual(frames[0], 265)
        self.assertGreaterEqual(frames[-1], 290)


class ZipperHasGravityAndToSGateTests(unittest.TestCase):
    def test_parse_materials_zipper_and_has_gravity(self) -> None:
        from tools.stk2rbx.xml_parser import parse_materials_xml

        xml_text = """<materials>
  <material name="snowroad.jpg" has-gravity="Y"/>
  <material name="zipper_mansion.png">
    <zipper duration="1.0" max-speed-increase="8.0" fade-out-time="1.2" speed-gain="0.8" engine-force="250.0" min-speed="10.0"/>
  </material>
  <material name="gfx_booster_AlphaTest.png" shader="alphatest">
    <zipper duration="3.5" max-speed-increase="15.0" fade-out-time="3.0" speed-gain="4.5" sengine-force="300.0" min-speed="37.0"/>
  </material>
</materials>"""
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "materials.xml"
            p.write_text(xml_text, encoding="utf-8")
            mats = {m.name.lower(): m for m in parse_materials_xml(p)}

        sr = mats["snowroad.jpg"]
        self.assertTrue(sr.has_gravity)
        self.assertTrue(sr.high_adhesion)  # has-gravity forces high-adhesion per material.cpp:L397

        zm = mats["zipper_mansion.png"]
        self.assertTrue(zm.is_zipper)
        self.assertAlmostEqual(zm.zipper_duration, 1.0)
        self.assertAlmostEqual(zm.zipper_max_speed_increase, 8.0)
        self.assertAlmostEqual(zm.zipper_fade_out_time, 1.2)
        self.assertAlmostEqual(zm.zipper_speed_gain, 0.8)
        self.assertAlmostEqual(zm.zipper_engine_force, 250.0)
        self.assertAlmostEqual(zm.zipper_min_speed, 10.0)

        zb = mats["gfx_booster_alphatest.png"]
        self.assertTrue(zb.is_zipper)
        self.assertAlmostEqual(zb.zipper_engine_force, 300.0)
        self.assertAlmostEqual(zb.zipper_min_speed, 37.0)

    def test_water_element_and_ignored_libraries(self) -> None:
        import xml.etree.ElementTree as ET
        from tools.stk2rbx.track_scene import resolve_scene

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            tdir = root / "tracks" / "demo"
            tdir.mkdir(parents=True)
            scene_root = ET.fromstring(
                '<scene>\n  <track model="track.spm"/>\n  <water model="sea.spm"/>\n  <library name="gfx_lightning_a" x="0" y="0" z="0"/>\n</scene>'
            )
            scene = resolve_scene(tdir, scene_root, root / "library", ignored_libraries=frozenset({"gfx_lightning_a"}))
            self.assertEqual(scene.main_model, "track.spm")
            self.assertEqual(len(scene.track_models), 1)
            self.assertEqual(scene.track_models[0].model, "sea.spm")
            self.assertEqual(scene.track_models[0].collide, "none")
            self.assertEqual(len(scene.library_nodes), 0)

    def test_tos_blocklist_rejects_scotland_tux_inn(self) -> None:
        from tools.stk2rbx.open_cloud_upload import check_image_tos_gate

        with tempfile.TemporaryDirectory() as td:
            bad = Path(td) / "tux_inn.png"
            bad.write_bytes(b"dummy")
            with self.assertRaises(RuntimeError):
                check_image_tos_gate(bad, tos_verified=True)


class TestCannonEmit(unittest.TestCase):
    """Cannons live in <checks> next to check lines (check_manager.cpp:L40-L67)."""

    SCENE = """<scene>
  <checks>
    <check-lap kind="lap" other-ids="1" same-group="0" p1="0 0 0" p2="10 0 0" min-height="0"/>
    <cannon p1="-3 0 5" p2="3 0 5" target-p1="-3 10 45" target-p2="3 10 45">
      <curve channel="LocXYZ" speed="20.00" interpolation="bezier" extend="const">
        <point c="0 0 5" h1="0 0 0" h2="0 2.5 15"/>
        <point c="0 10 45" h1="0 7.5 35" h2="0 10 50"/>
      </curve>
    </cannon>
    <check-line kind="activate" other-ids="0" same-group="2" p1="0 0 60" p2="10 0 60" min-height="0"/>
  </checks>
</scene>"""

    def _quads(self) -> list:
        # One road quad under the start line, tilted 45 degrees about X: normal (0, .707, -.707) or its flip.
        return [[(-5.0, 0.0, 0.0), (5.0, 0.0, 0.0), (5.0, 0.0, 10.0), (-5.0, 0.0, 10.0)]]

    def test_check_lines_keep_their_check_index_and_skip_cannons(self) -> None:
        from tools.stk2rbx.track_emit import parse_scene_checkpoints

        root = ET.fromstring(self.SCENE)
        checks = parse_scene_checkpoints(root, [])
        self.assertEqual([c["id"] for c in checks], [0, 2])
        self.assertEqual([c["kind"] for c in checks], ["lap", "activate"])

    def test_cannon_geometry_curve_and_index(self) -> None:
        from tools.stk2rbx.track_emit import parse_scene_cannons

        root = ET.fromstring(self.SCENE)
        cannons = parse_scene_cannons(root, self._quads())
        self.assertEqual(len(cannons), 1)
        cn = cannons[0]
        self.assertEqual(cn["id"], 1)
        self.assertEqual(cn["p1"], [-3.0, 0.0, 5.0])
        self.assertEqual(cn["target2"], [3.0, 10.0, 45.0])
        self.assertEqual(cn["curve"]["speed"], 20.0)
        self.assertEqual(cn["curve"]["interpolation"], "bezier")
        self.assertEqual(cn["curve"]["extend"], "const")
        self.assertEqual(len(cn["curve"]["points"]), 2)
        self.assertEqual(cn["curve"]["points"][0], [0.0, 0.0, 5.0, 0.0, 0.0, 0.0, 0.0, 2.5, 15.0])
        # Flat road quad under the start line -> up; nothing under the target line -> default up.
        self.assertEqual(cn["normal"], [0.0, 1.0, 0.0])
        self.assertEqual(cn["targetNormal"], [0.0, 1.0, 0.0])

    def test_cannon_plane_normal_follows_a_tilted_road_quad(self) -> None:
        from tools.stk2rbx.track_emit import _road_normal_at

        quad = [[(-5.0, 0.0, 0.0), (5.0, 0.0, 0.0), (5.0, 5.0, 10.0), (-5.0, 5.0, 10.0)]]
        n = _road_normal_at((0.0, 2.5, 5.0), quad)
        self.assertGreater(n[1], 0.0)
        self.assertAlmostEqual(math.hypot(n[1], n[2]), 1.0, places=5)
        self.assertLess(n[2], 0.0)  # leans back against the climb direction

    def test_cannon_without_curve_or_target_is_rejected(self) -> None:
        from tools.stk2rbx.track_emit import parse_scene_cannons

        no_curve = ET.fromstring(
            '<scene><checks><cannon p1="0 0 0" p2="1 0 0" target-p1="0 1 9" target-p2="1 1 9"/></checks></scene>'
        )
        with self.assertRaises(ValueError):
            parse_scene_cannons(no_curve, [])
        no_target = ET.fromstring(
            '<scene><checks><cannon p1="0 0 0" p2="1 0 0"><curve channel="LocXYZ"/></cannon></checks></scene>'
        )
        with self.assertRaises(ValueError):
            parse_scene_cannons(no_target, [])

    def test_data_module_emits_cannons_only_when_present(self) -> None:
        from tools.stk2rbx.track_emit import emit_track_data_lua, parse_scene_cannons

        root = ET.fromstring(self.SCENE)
        report = {
            "track_id": "cannontest",
            "startTransforms": [{"slot": 0, "posStk": [0, 0, 0], "yawStkRad": 0.0}],
            "minimapBounds": {"minX": 0, "maxX": 1, "minZ": 0, "maxZ": 1, "range": 1},
            "drivelineQuadCenters": [{"x": 0, "y": 0, "z": 0}],
            "drivelineBranches": [],
            "checkpoints": [],
            "items": [],
            "voidResetYMeters": -50.0,
            "submeshes": [],
            "auxMeshes": [],
        }
        with tempfile.TemporaryDirectory() as tmp:
            plain = Path(tmp) / "PlainData.lua"
            emit_track_data_lua(report, plain, "18627")
            self.assertNotIn(".cannons", plain.read_text(encoding="utf-8"))
            report["cannons"] = parse_scene_cannons(root, [])
            withc = Path(tmp) / "CannontestData.lua"
            emit_track_data_lua(report, withc, "18627")
            text = withc.read_text(encoding="utf-8")
            self.assertIn("CannontestData.cannons = table.freeze({", text)
            self.assertIn("id = 1,", text)
            self.assertIn('channel = "LocXYZ",', text)
            self.assertIn("speed = 20.0,", text)
            self.assertIn("table.freeze({ 0.0, 0.0, 5.0, 0.0, 0.0, 0.0, 0.0, 2.5, 15.0 })", text)


class TestTrackObjectEmit(unittest.TestCase):
    """Movers, movables and explode objects (track_object.cpp:L312-L375, physical_object.cpp:L72-L130)."""

    SCENE = """<scene>
  <track model="t.spm"/>
  <object id="cart.001" type="animation" xyz="50 -4 -196" hpr="0 33.6 0" scale="1 1 1"
          interaction="explode" shape="box" model="cart_hit.spm" explode="y" skeletal-animation="false">
    <curve channel="LocX" interpolation="bezier" extend="cyclic">
      <p c="1.000 -1.931" h1="-20.160 -1.931" h2="22.160 -1.931"/>
      <p c="55.535 -8.025" h1="36.200 -8.025" h2="76.453 -8.025"/>
    </curve>
  </object>
  <object type="movable" id="Cube.005" xyz="-4 -2 -74" hpr="0 0 0" scale="2 2 2" shape="box" mass="50.0"
          model="phys_box_tnt.spm"/>
  <object type="movable" id="ball" xyz="1 0 1" hpr="0 0 0" shape="sphere" mass="15" model="ball.spm" if="isNotNetworking"/>
  <object id="rail" type="animation" xyz="0 0 0" interaction="ghost" model="cloud.spm">
    <curve channel="LocY" interpolation="linear" extend="cyclic"><p c="1 0"/><p c="10 1"/></curve>
  </object>
  <object id="wall" xyz="0 0 0" interaction="static" shape="exact" model="wall.spm"/>
  <object id="spike" xyz="0 0 0" interaction="reset" shape="box" model="spike.spm" reset="y"/>
  <object id="rev" xyz="0 0 0" interaction="static" shape="box" model="rev.spm" if="isTrackReverse"/>
</scene>"""

    BOUNDS = {
        "cart_hit.spm": ((-1.0, 0.0, -2.0), (1.0, 2.0, 2.0)),
        "phys_box_tnt.spm": ((-0.5, 0.0, -0.5), (0.5, 1.0, 0.5)),
        "ball.spm": ((-0.4, 0.0, -0.4), (0.4, 0.8, 0.4)),
        "spike.spm": ((-1.0, 0.0, -1.0), (1.0, 1.0, 1.0)),
        "cloud.spm": ((-1.0, 0.0, -1.0), (1.0, 1.0, 1.0)),
    }

    def _bounds(self, path: Path):  # type: ignore[no-untyped-def]
        return self.BOUNDS.get(path.name)

    def test_classification_follows_interaction_type_curve_and_flags(self) -> None:
        from tools.stk2rbx.track_scene import classify_track_object, stk_bool

        root = ET.fromstring(self.SCENE)
        kinds = {el.get("id"): classify_track_object(el) for el in root.findall("object")}
        self.assertEqual(kinds["cart.001"], "mover")
        self.assertEqual(kinds["Cube.005"], "movable")
        self.assertEqual(kinds["ball"], "movable")
        self.assertEqual(kinds["rail"], "visual")  # ghost animation emits visual-only IPO
        self.assertEqual(kinds["wall"], "")  # plain static collision
        self.assertEqual(kinds["spike"], "mover")  # reset flag => static kart-effect body
        self.assertEqual(kinds["rev"], "")
        # xml_node.cpp:L432
        self.assertTrue(all(stk_bool(v) for v in ("y", "Y", "true", "True", "t", "1", "yes")))
        self.assertFalse(any(stk_bool(v) for v in ("n", "false", "0", "", None, "off")))

    def test_objects_are_resolved_with_bounds_scale_curves_and_conditions(self) -> None:
        from tools.stk2rbx.track_emit import mesh_bounds  # noqa: F401  (module-level helper exists)
        from tools.stk2rbx.track_scene import resolve_track_objects

        root = ET.fromstring(self.SCENE)
        objs, notes = resolve_track_objects(Path("."), root, self._bounds)
        by_id = {o["id"]: o for o in objs}
        self.assertEqual(sorted(by_id), ["Cube.005", "ball", "cart.001", "rail", "spike"])
        self.assertEqual(by_id["rail"]["kind"], "visual")
        cart = by_id["cart.001"]
        self.assertEqual(cart["kind"], "mover")
        self.assertEqual(cart["half"], [1.0, 1.0, 2.0])
        self.assertEqual(cart["center"], [0.0, 1.0, 0.0])
        self.assertTrue(cart["explode"])
        self.assertEqual(cart["fps"], 25.0)
        self.assertEqual(cart["curves"][0]["channel"], "LocX")
        self.assertEqual(cart["curves"][0]["points"][0], [1.0, -1.931, -1.931, -1.931])
        self.assertEqual(cart["curves"][0]["points"][1], [55.535, -8.025, -8.025, -8.025])
        crate = by_id["Cube.005"]
        self.assertEqual(crate["mass"], 50.0)
        self.assertEqual(crate["half"], [1.0, 1.0, 1.0])  # mesh extent * scale 2 / 2
        self.assertEqual(crate["center"], [0.0, 1.0, 0.0])
        self.assertNotIn("explode", crate)
        ball = by_id["ball"]
        self.assertEqual(ball["shape"], "sphere")
        self.assertAlmostEqual(ball["half"][0], 0.4)  # half the largest extent
        self.assertEqual(ball["ifCond"], "isNotNetworking")
        self.assertTrue(by_id["spike"]["reset"])
        self.assertEqual(notes, [])

    def test_unknown_shapes_fall_back_to_a_box_and_missing_meshes_are_reported(self) -> None:
        from tools.stk2rbx.track_scene import resolve_track_objects

        root = ET.fromstring(
            '<scene><object id="c" type="movable" shape="cylinderY" mass="5" model="a.spm" xyz="0 0 0"/>'
            '<object id="k" type="movable" shape="cone" mass="5" model="a.spm" xyz="0 0 0"/>'
            '<object id="m" type="movable" shape="box" mass="5" model="missing.spm" xyz="0 0 0"/></scene>'
        )
        objs, notes = resolve_track_objects(
            Path("."), root, lambda p: ((0.0, 0.0, 0.0), (1.0, 2.0, 1.0)) if p.name == "a.spm" else None
        )
        self.assertEqual([o["id"] for o in objs], ["c", "k"])
        self.assertEqual(objs[0]["shape"], "cylinder")
        self.assertEqual(objs[1]["shape"], "box")
        self.assertTrue(any("cone" in n for n in notes))
        self.assertTrue(any("missing.spm" in n for n in notes))

    def test_track_objects_are_not_baked_into_track_collision_but_keep_their_visuals(self) -> None:
        from tools.stk2rbx.track_scene import resolve_track_models

        root = ET.fromstring(self.SCENE)
        placed = {p.model: p for p in resolve_track_models(Path("."), root)}
        self.assertEqual(placed["cart_hit.spm"].collide, "none")
        self.assertEqual(placed["cart_hit.spm"].object_id, "cart.001")
        self.assertEqual(placed["phys_box_tnt.spm"].object_id, "Cube.005")
        self.assertTrue(placed["cart_hit.spm"].visual)
        # A reverse-only static prop is still dropped for the forward track; a reverse-only *movable* is kept.
        self.assertNotIn("rev.spm", placed)
        self.assertIn("ball.spm", placed)  # if=isNotNetworking is resolved at runtime
        self.assertEqual(placed["wall.spm"].collide, "exact")
        self.assertEqual(placed["wall.spm"].object_id, "")

    def test_data_module_emits_track_objects_only_when_present(self) -> None:
        from tools.stk2rbx.track_emit import emit_track_data_lua
        from tools.stk2rbx.track_scene import resolve_track_objects

        root = ET.fromstring(self.SCENE)
        objs, _ = resolve_track_objects(Path("."), root, self._bounds)
        report = {
            "track_id": "objtest",
            "startTransforms": [{"slot": 0, "posStk": [0, 0, 0], "yawStkRad": 0.0}],
            "minimapBounds": {"minX": 0, "maxX": 1, "minZ": 0, "maxZ": 1, "range": 1},
            "drivelineQuadCenters": [{"x": 0, "y": 0, "z": 0}],
            "drivelineBranches": [],
            "checkpoints": [],
            "items": [],
            "voidResetYMeters": -50.0,
            "submeshes": [],
            "auxMeshes": [],
        }
        with tempfile.TemporaryDirectory() as tmp:
            plain = Path(tmp) / "PlainData.lua"
            emit_track_data_lua(report, plain, "18627")
            self.assertNotIn("trackObjects", plain.read_text(encoding="utf-8"))
            report["trackObjects"] = objs
            out = Path(tmp) / "ObjtestData.lua"
            emit_track_data_lua(report, out, "18627")
            text = out.read_text(encoding="utf-8")
            self.assertIn("ObjtestData.trackObjects = table.freeze({", text)
            self.assertIn('id = "cart.001",', text)
            self.assertIn("explode = true,", text)
            self.assertIn("mass = 50.0,", text)
            self.assertIn('ifCond = "isNotNetworking",', text)
            self.assertIn('channel = "LocX",', text)
            self.assertIn("table.freeze({ 1.0, -1.931, -1.931, -1.931 })", text)

    def test_black_forest_lighting_overrides_are_emitted(self) -> None:
        from tools.stk2rbx.track_environment import environment_lua
        from tools.stk2rbx.track_profiles import BLACK_FOREST_PROFILE

        profile = BLACK_FOREST_PROFILE
        self.assertEqual(profile.ambient_override, (118, 126, 150))
        self.assertEqual(profile.sun_tint_strength, 0.35)
        env = {
            "isDuringDay": True,
            "ambient": list(profile.ambient_override),
            "sunTintStrength": profile.sun_tint_strength,
        }
        text = "\n".join(environment_lua(env))
        self.assertIn("ambient = { 118, 126, 150 },", text)
        self.assertIn("sunTintStrength = 0.35,", text)

    def test_skybox_order_maps_stk_to_roblox_cubemap(self) -> None:
        from tools.stk2rbx.track_environment import parse_environment

        with tempfile.TemporaryDirectory() as tmp:
            scene = Path(tmp) / "scene.xml"
            scene.write_text(
                '<scene><sky-box texture="up.jpg dn.jpg east.jpg west.jpg south.jpg north.jpg"/></scene>',
                encoding="utf-8",
            )
            env = parse_environment(scene, True)
            self.assertEqual(
                env["skyBoxFiles"],
                {
                    "top": "up.jpg",
                    "bottom": "dn.jpg",
                    "back": "east.jpg",
                    "front": "west.jpg",
                    "right": "south.jpg",
                    "left": "north.jpg",
                },
            )

    def test_emit_rbxmx_preserves_unscaled_initial_size(self) -> None:
        from tools.stk2rbx.track_emit import emit_track_rbxmx

        report = {
            "track_id": "scotland",
            "submeshes": [],
            "auxMeshes": [
                {
                    "part_name": "AuxNessy_00",
                    "model": "nessy.spm",
                    "prefix": "AuxNessy",
                    "submesh_index": 0,
                    "texture_1": "grass.png",
                    "triangle_count": 2,
                    "vertex_count": 3,
                    "world_center_studs": [0.0, 10.0, 0.0],
                    "size_studs": [20.0, 40.0, 60.0],
                }
            ],
            "auxInstances": [
                {
                    "model": "nessy.spm",
                    "posStk": [0.0, 0.0, 0.0],
                    "hprDeg": [0.0, 0.0, 0.0],
                    "scale": [0.13, 0.13, 0.13],
                    "visual": True,
                }
            ],
            "libraryMeshes": [],
            "libraryProxies": [],
        }
        manifest = {
            "textures": {"grass.png": "rbxassetid://1"},
            "submeshes": {"AuxNessy_00": {"meshId": "rbxassetid://2"}},
        }
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "scotland.rbxmx"
            emit_track_rbxmx(report, manifest, out)
            xml_text = out.read_text(encoding="utf-8")
            self.assertIn('<Vector3 name="InitialSize"><X>20.0</X><Y>40.0</Y><Z>60.0</Z></Vector3>', xml_text)
            self.assertIn('<Vector3 name="size"><X>2.6</X><Y>5.2</Y><Z>7.8</Z></Vector3>', xml_text)

    def test_near_driveline_subdivision_and_floor_wall_split(self) -> None:
        from tools.stk2rbx.kart_emit import SpmSubmeshGeom
        from tools.stk2rbx.track_emit import _chunk_submesh_per_material
        from tools.stk2rbx.track_profiles import ChunkRules

        # 40-stud floor quad + 40-stud vertical wall sharing an edge near driveline (0, 0, 0)
        sub = SpmSubmeshGeom(
            submesh_index=0,
            texture_1="wood_planks1.jpg",
            texture_2="",
            material_id=0,
            positions_stk=[
                (-20.0, 0.0, -2.0),
                (20.0, 0.0, -2.0),
                (20.0, 0.0, 2.0),
                (-20.0, 0.0, 2.0),
                (-20.0, 10.0, -2.0),
                (20.0, 10.0, -2.0),
            ],
            normals_stk=[(0.0, 1.0, 0.0)] * 6,
            uv1=[(0.0, 0.0)] * 6,
            indices_stk=[0, 2, 1, 0, 3, 2, 0, 1, 5, 0, 5, 4],
            bbox_min_stk=(-20.0, 0.0, -2.0),
            bbox_max_stk=(20.0, 10.0, 2.0),
        )
        from tools.stk2rbx.kart_emit import convert_submesh_to_rbx

        chunks = _chunk_submesh_per_material(
            convert_submesh_to_rbx(sub),
            "wood_planks1.jpg",
            [(0.0, 0.0, 0.0)],
            ChunkRules(zone_everything=True),
        )
        # Subdivided into multiple <=12-stud chunks and wall separated from floor
        self.assertGreaterEqual(len(chunks), 4)
        floor_chunks = 0
        for ch in chunks:
            ys = ch["verts"][1::3]
            cy = ch["center"][1]
            # Floor chunks are extruded downward by 0.5 studs, keeping exact top Y=0 without mixing y=10 wall vertices
            if all(cy + y < 0.05 for y in ys):
                floor_chunks += 1
                self.assertAlmostEqual(cy + max(ys), 0.0, places=3)
                self.assertAlmostEqual(max(ys) - min(ys), 0.5, places=3)
                # Verify watertight closed solid (every welded directed edge has its opposite)
                v = ch["verts"]
                t = ch["tris"]
                edge_counts: dict[tuple[int, int], int] = {}
                for k in range(0, len(t), 3):
                    a, b, c = t[k] - 1, t[k + 1] - 1, t[k + 2] - 1
                    for e in ((a, b), (b, c), (c, a)):
                        edge_counts[e] = edge_counts.get(e, 0) + 1
                for u, w in edge_counts:
                    self.assertEqual(edge_counts.get((w, u), 0), edge_counts[(u, w)])
        self.assertGreaterEqual(floor_chunks, 3)

    def test_extrude_floor_chunk_watertight_welded_split_uvs(self) -> None:
        from tools.stk2rbx.track_emit import _extrude_floor_chunk_studs

        # 2 triangles forming a flat quad, but with 6 unshared vertex indices (mimicking split UVs/normals)
        verts = [
            (0.0, 2.0, 0.0),
            (4.0, 2.0, -4.0),
            (4.0, 2.0, 0.0),
            (0.0, 2.0, 0.0),
            (0.0, 2.0, -4.0),
            (4.0, 2.0, -4.0),
        ]
        tris = [1, 2, 3, 4, 5, 6]
        out_verts, out_tris = _extrude_floor_chunk_studs(verts, tris, 0.5)
        self.assertEqual(len(out_verts), 8)
        self.assertEqual(len(out_tris) // 3, 12)
        self.assertAlmostEqual(max(v[1] for v in out_verts), 2.0, places=4)
        self.assertAlmostEqual(min(v[1] for v in out_verts), 1.5, places=4)
        edge_counts: dict[tuple[int, int], int] = {}
        for k in range(0, len(out_tris), 3):
            a, b, c = out_tris[k] - 1, out_tris[k + 1] - 1, out_tris[k + 2] - 1
            for e in ((a, b), (b, c), (c, a)):
                edge_counts[e] = edge_counts.get(e, 0) + 1
        for u, w in edge_counts:
            self.assertEqual(edge_counts.get((w, u), 0), edge_counts[(u, w)])

    def test_extrude_floor_chunk_nonmanifold_fallback(self) -> None:
        from tools.stk2rbx.track_emit import _extrude_floor_chunk_studs

        # Two overlapping triangles sharing a directed edge (non-manifold)
        verts = [(0.0, 1.0, 0.0), (2.0, 1.0, -2.0), (2.0, 1.0, 0.0), (1.0, 1.0, -3.0)]
        tris = [1, 2, 3, 1, 2, 4]
        out_verts, out_tris = _extrude_floor_chunk_studs(verts, tris, 0.5)
        self.assertEqual(len(out_verts), 12)
        self.assertEqual(len(out_tris) // 3, 16)
        edge_counts: dict[tuple[int, int], int] = {}
        for k in range(0, len(out_tris), 3):
            a, b, c = out_tris[k] - 1, out_tris[k + 1] - 1, out_tris[k + 2] - 1
            for e in ((a, b), (b, c), (c, a)):
                edge_counts[e] = edge_counts.get(e, 0) + 1
        for u, w in edge_counts:
            self.assertEqual(edge_counts.get((w, u), 0), edge_counts[(u, w)])

    def test_emit_rbxmx_emits_expected_mesh_size_attrs_for_scaled_parts(self) -> None:
        from tools.stk2rbx.track_emit import emit_track_rbxmx

        report = {
            "track_id": "scotland",
            "submeshes": [
                {
                    "part_name": "Submesh_00_road",
                    "submesh_index": 0,
                    "texture_1": "grass.png",
                    "triangle_count": 2,
                    "vertex_count": 3,
                    "world_center_studs": [0.0, 0.0, 0.0],
                    "size_studs": [10.0, 1.0, 10.0],
                }
            ],
            "auxMeshes": [
                {
                    "part_name": "AuxNessy_00",
                    "model": "nessy.spm",
                    "prefix": "AuxNessy",
                    "submesh_index": 0,
                    "texture_1": "grass.png",
                    "triangle_count": 2,
                    "vertex_count": 3,
                    "world_center_studs": [0.0, 10.0, 0.0],
                    "size_studs": [20.0, 40.0, 60.0],
                }
            ],
            "auxInstances": [
                {
                    "model": "nessy.spm",
                    "posStk": [0.0, 0.0, 0.0],
                    "hprDeg": [0.0, 0.0, 0.0],
                    "scale": [0.13, 0.13, 0.13],
                    "visual": True,
                }
            ],
            "libraryMeshes": [],
            "libraryProxies": [],
        }
        manifest = {
            "textures": {"grass.png": "rbxassetid://1"},
            "submeshes": {
                "Submesh_00_road": {"meshId": "rbxassetid://3"},
                "AuxNessy_00": {"meshId": "rbxassetid://2"},
            },
        }
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "scotland.rbxmx"
            emit_track_rbxmx(report, manifest, out)
            xml_text = out.read_text(encoding="utf-8")
            import base64
            import re

            blobs = [base64.b64decode(m) for m in re.findall(r'<BinaryString name="AttributesSerialize">([^<]+)</BinaryString>', xml_text)]
            hits = sum(1 for b in blobs if b"ExpectedMeshSizeX" in b)
            # Only the scaled AuxNessy_00 part gets ExpectedMeshSizeX, not unscaled Submesh_00_road
            self.assertEqual(hits, 1)

    def test_parse_scene_items_filters_ctf_if_easter_and_drop(self) -> None:
        import xml.etree.ElementTree as ET
        from tools.stk2rbx.track_emit import parse_scene_items

        scene_xml = """<scene>
          <banana id="b_norm" x="12.63" y="1.0" z="59.79" ctf="false"/>
          <banana id="b_ctf" x="10.0" y="1.0" z="13.0" ctf="true"/>
          <item id="i_rev" x="1.0" y="1.0" z="2.0" if="isTrackReverse"/>
          <easter-egg id="e1" x="3.0" y="1.0" z="4.0"/>
          <big-nitro id="n_nodrop" x="5.0" y="4.5" z="6.0" drop="false"/>
          <small-nitro id="n_drop" x="5.0" z="6.0"/>
        </scene>"""
        tris = [((-50.0, 0.25, -50.0), (50.0, 0.25, -50.0), (0.0, 0.25, 200.0), "road.jpg")]
        normal_items = parse_scene_items(ET.fromstring(scene_xml), track_tris=tris, strict=True, is_ctf=False)
        self.assertEqual([it["itemType"] for it in normal_items], ["banana", "big-nitro", "small-nitro"])
        self.assertEqual(normal_items[0]["pos"], [12.63, 0.25, -59.79])
        self.assertEqual(normal_items[1]["pos"], [5.0, 4.5, -6.0])
        self.assertFalse(normal_items[1]["drop"])
        self.assertEqual(normal_items[2]["pos"], [5.0, 0.25, -6.0])

        ctf_items = parse_scene_items(ET.fromstring(scene_xml), track_tris=tris, strict=True, is_ctf=True)
        self.assertEqual([it["itemType"] for it in ctf_items], ["banana"])
        self.assertEqual(ctf_items[0]["pos"], [10.0, 0.25, -13.0])

    def test_olivermath_scene_items_exact_stk_counts(self) -> None:
        import xml.etree.ElementTree as ET
        from collections import Counter
        from tools.stk2rbx.track_emit import parse_scene_items

        scene_path = Path(r"C:\dev\stk-assets\tracks\olivermath\scene.xml")
        if not scene_path.is_file():
            self.skipTest("stk-assets olivermath/scene.xml not present")
        items = parse_scene_items(ET.parse(scene_path).getroot(), track_tris=None, strict=False)
        counts = Counter(it["itemType"] for it in items)
        self.assertEqual(len(items), 33)
        self.assertEqual(counts["banana"], 1)
        self.assertEqual(counts["item"], 11)
        self.assertEqual(counts["small-nitro"], 17)
        self.assertEqual(counts["big-nitro"], 4)

    def test_spm_vcolor_bake_and_emit_rbxmx(self) -> None:
        from tools.stk2rbx.kart_emit import SpmSubmeshGeom, read_spm_mesh
        from tools.stk2rbx.track_emit import _bake_untextured_vcolor_submesh, emit_track_rbxmx

        om_spm = Path(r"C:\dev\stk-assets\tracks\olivermath\olivermath_track.spm")
        if om_spm.is_file():
            mesh = read_spm_mesh(om_spm)
            vcols = mesh.submeshes[0].vcolors_srgb
            self.assertIsNotNone(vcols)
            assert vcols is not None
            self.assertTrue(any(c != (255, 255, 255) for c in vcols))

        sub = SpmSubmeshGeom(
            submesh_index=0,
            material_id=0,
            texture_1="",
            texture_2="",
            positions_stk=[(0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (1.0, 1.0, 0.0)],
            normals_stk=[(0.0, 0.0, 1.0)] * 4,
            uv1=[(0.0, 0.0)] * 4,
            indices_stk=[0, 1, 2, 1, 3, 2],
            bbox_min_stk=(0.0, 0.0, 0.0),
            bbox_max_stk=(1.0, 1.0, 0.0),
            vcolors_srgb=[(255, 0, 0), (255, 0, 0), (255, 0, 0), (0, 255, 0)],
        )
        with tempfile.TemporaryDirectory() as tmp:
            tex_dir = Path(tmp) / "textures"
            baked, uniform_rgb, baked_tex = _bake_untextured_vcolor_submesh(sub, "Submesh_00_submesh", tex_dir)
            self.assertIsNone(uniform_rgb)
            self.assertEqual(baked_tex, "submesh_00_submesh_vcol_cc0.png")
            self.assertTrue((tex_dir / "submesh_00_submesh_vcol_cc0.png").is_file())
            self.assertEqual(len(baked.uv1), 6)

            report = {
                "track_id": "test",
                "submeshes": [
                    {
                        "part_name": "Submesh_00_submesh",
                        "submesh_index": 0,
                        "texture_1": "",
                        "vertex_count": 3,
                        "triangle_count": 1,
                        "world_center_studs": [0.0, 0.0, 0.0],
                        "size_studs": [2.0, 2.0, 2.0],
                        "vertex_color_rgb": [17, 144, 195],
                    }
                ],
                "auxMeshes": [],
                "auxInstances": [],
                "libraryMeshes": [
                    {
                        "part_name": "Lib_stklib_stkVertical_a_00_stkflag_stkVertical_a",
                        "library_name": "stklib_stkVertical_a",
                        "model": "stklib_stkVertical_a_main.spm",
                        "submesh_index": 0,
                        "texture_1": "stkflag_stkVertical_a.png",
                        "vertex_count": 4,
                        "triangle_count": 2,
                        "world_center_studs": [0.0, -4.5, 0.0],
                        "size_studs": [2.0, 9.9929, 0.1],
                        "vertex_color_tint": [100, 100, 100],
                    }
                ],
                "libraryProxies": [
                    {
                        "index": 33,
                        "library_name": "stklib_stkVertical_a",
                        "id": "stklib_stkVertical_a_main_proxy",
                        "model": "stklib_stkVertical_a_main.spm",
                        "posStk": [45.89, 32.03, 51.64],
                        "hprDeg": [0.0, 0.0, 0.0],
                        "scale": [3.0, 3.0, 3.0],
                    }
                ],
            }
            manifest = {
                "textures": {"stkflag_stkVertical_a.png": "rbxassetid://9"},
                "submeshes": {
                    "Submesh_00_submesh": {"meshId": "rbxassetid://1"},
                    "Lib_stklib_stkVertical_a_00_stkflag_stkVertical_a": {"meshId": "rbxassetid://2"},
                },
            }
            out_rbxmx = Path(tmp) / "test.rbxmx"
            emit_track_rbxmx(
                report,
                manifest,
                out_rbxmx,
                materials_meta={"stkflag_stkvertical_a.png": {"shader": "grass"}},
            )
            xml_text = out_rbxmx.read_text(encoding="utf-8")
            import base64
            import re

            self.assertIn('<Color3uint8 name="Color3uint8">', xml_text)
            self.assertNotIn('<Color3 name="Color">', xml_text)
            blobs = [
                base64.b64decode(m)
                for m in re.findall(r'<BinaryString name="AttributesSerialize">([^<]+)</BinaryString>', xml_text)
            ]
            self.assertTrue(any(b"ExpectedMeshSizeX" in b for b in blobs))

    def test_tier2_tier3_library_movables_movers_triggers_sfx_billboards(self) -> None:
        import xml.etree.ElementTree as ET
        from tools.stk2rbx.track_scene import (
            resolve_action_triggers,
            resolve_billboards,
            resolve_sfx_emitters,
            resolve_track_objects,
        )

        with tempfile.TemporaryDirectory() as tmp:
            root_dir = Path(tmp)
            track_dir = root_dir / "track"
            lib_root = root_dir / "library"
            track_dir.mkdir()
            (lib_root / "stklib_vase").mkdir(parents=True)
            (lib_root / "stklib_flame").mkdir(parents=True)
            (lib_root / "stklib_monkey").mkdir(parents=True)

            (lib_root / "stklib_vase" / "node.xml").write_text(
                """<scene>
                  <object type="movable" id="vase_main" xyz="1 0 0" hpr="0 0 0" scale="1 1 1" shape="cylinderY" mass="50.0" model="vase.spm"/>
                  <object type="movable" id="vase_shard" xyz="0 1 0" hpr="0 0 0" scale="1 1 1" shape="box" mass="10.0" model="vase.spm" if="false"/>
                </scene>""",
                encoding="utf-8",
            )
            (lib_root / "stklib_flame" / "node.xml").write_text(
                """<scene>
                  <object type="animation" id="flame_anim" xyz="0 2 0" hpr="0 0 0" scale="1 1 1" interaction="static" shape="box" model="flame.spm">
                    <curve channel="LocY" interpolation="linear" extend="const"><p c="1 2"/><p c="26 5"/></curve>
                  </object>
                  <object type="billboard" id="bb_lib" texture="glow.png" xyz="0 3 0" width="4.0" height="4.0" fadeout="true" start="10" end="50"/>
                </scene>""",
                encoding="utf-8",
            )
            (lib_root / "stklib_monkey" / "node.xml").write_text(
                """<scene>
                  <object type="action-trigger" trigger-type="point" id="banana_trig" action="throwBanana" distance="25.0" reenable-timeout="5.0" triggered-object="monkey_main" xyz="0 0 5"/>
                </scene>""",
                encoding="utf-8",
            )
            scene_root = ET.fromstring(
                """<scene>
                  <library name="stklib_vase" id="vase_inst" xyz="10 0 20" hpr="0 0 0" scale="2 2 2"/>
                  <library name="stklib_flame" id="flame_inst" xyz="30 5 -10" hpr="0 0 0" scale="1 1 1"/>
                  <library name="stklib_monkey" id="monkey_inst" xyz="5 0 10" hpr="0 0 0" scale="1 1 1"/>
                  <object type="sfx-emitter" id="sfx1" sound="river_loop.ogg" rolloff="0.1" volume="0.8" max_dist="100" xyz="1 2 3" play-when-near="true" distance="12"/>
                  <object type="billboard" id="bb1" texture="halo.png" xyz="4 5 6" width="3.0" height="3.0"/>
                </scene>"""
            )
            fake_bounds = lambda _p: ((-0.5, -0.5, -0.5), (0.5, 0.5, 0.5))
            objs, _notes = resolve_track_objects(track_dir, scene_root, fake_bounds, library_root=lib_root)
            by_id = {o["id"]: o for o in objs}
            self.assertIn("Lib_001_vase_main", by_id)
            self.assertEqual(by_id["Lib_001_vase_main"]["pos"], [12.0, 0.0, 20.0])
            self.assertEqual(by_id["Lib_001_vase_main"]["scale"], [2.0, 2.0, 2.0])
            self.assertEqual(by_id["Lib_001_vase_shard"]["ifCond"], "false")
            self.assertIn("Lib_002_flame_anim", by_id)
            self.assertEqual(by_id["Lib_002_flame_anim"]["parentPos"], [30.0, 5.0, -10.0])

            triggers = resolve_action_triggers(track_dir, scene_root, library_root=lib_root)
            self.assertEqual(len(triggers), 1)
            self.assertEqual(triggers[0]["pos"], [5.0, 0.0, 15.0])
            self.assertEqual(triggers[0]["action"], "throwBanana")
            self.assertEqual(triggers[0]["reenableTimeoutSec"], 5.0)

            emitters = resolve_sfx_emitters(track_dir, scene_root, library_root=lib_root)
            self.assertEqual(len(emitters), 1)
            self.assertEqual(emitters[0]["sound"], "river_loop.ogg")
            self.assertTrue(emitters[0]["playWhenNear"])
            self.assertEqual(emitters[0]["distance"], 12.0)

            bbs = resolve_billboards(track_dir, scene_root, library_root=lib_root)
            self.assertEqual(len(bbs), 2)
            bb_by_id = {b["id"]: b for b in bbs}
            self.assertEqual(bb_by_id["Lib_002_bb_lib"]["pos"], [30.0, 8.0, -10.0])
            self.assertTrue(bb_by_id["Lib_002_bb_lib"]["fadeout"])


_STK_ASSETS_ROOT = Path(r"C:\dev\stk-assets")


def _mat3_mul(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(3)) for j in range(3)] for i in range(3)]


def _mat3_vec(m, v):
    return [sum(m[i][k] * v[k] for k in range(3)) for i in range(3)]


class TestLibraryTrackObjectExtraction(unittest.TestCase):
    """`<library>` movables and moving obstacles: recursion, transform composition, ordering and real counts."""

    @staticmethod
    def _bounds(_path):
        return ((-0.5, -0.5, -0.5), (0.5, 0.5, 0.5))

    def _scene(self, tmp: str, libs: dict[str, str], scene_xml: str):
        import xml.etree.ElementTree as ET

        root_dir = Path(tmp)
        track_dir = root_dir / "track"
        lib_root = root_dir / "library"
        track_dir.mkdir()
        for name, xml in libs.items():
            (lib_root / name).mkdir(parents=True)
            (lib_root / name / "node.xml").write_text(xml, encoding="utf-8")
        return track_dir, lib_root, ET.fromstring(scene_xml)

    def _assert_pose_matches_rbx_composition(self, entry, chain) -> None:
        """`chain` is [(pos, hpr, scale), ...] outermost first. Compose it in Roblox space (each pose conjugated by
        S = diag(1, 1, -1) separately: S*(Pp + Rp*sp*Pc) == S*Pp + (S*Rp*S)*sp*(S*Pc)) and compare with the
        emitted STK-space pose passed through the same S."""
        from tools.stk2rbx.coords import STUDS_PER_METER, stk_hpr_to_rbx_matrix

        pos = [0.0, 0.0, 0.0]
        rot = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
        scale = 1.0
        for p, hpr, s in chain:
            local = [p[0], p[1], -p[2]]  # S * child position (metres)
            scaled = [c * scale for c in local]
            moved = _mat3_vec(rot, scaled)
            pos = [pos[i] + moved[i] for i in range(3)]
            rot = _mat3_mul(rot, stk_hpr_to_rbx_matrix(*hpr))
            scale *= s[0]
        epos = entry["pos"]
        emitted_pos = [epos[0], epos[1], -epos[2]]
        for i in range(3):
            self.assertAlmostEqual(emitted_pos[i], pos[i], delta=2e-4, msg=f"pos[{i}]")
        emitted_rot = stk_hpr_to_rbx_matrix(*entry["hpr"])
        for i in range(3):
            for j in range(3):
                self.assertAlmostEqual(emitted_rot[i][j], rot[i][j], delta=2e-4, msg=f"rot[{i}][{j}]")
        self.assertAlmostEqual(entry["scale"][0], scale, delta=1e-4)
        self.assertGreater(STUDS_PER_METER, 0)

    def test_library_movable_composition_matches_rbx_space_under_S(self) -> None:
        from tools.stk2rbx.track_scene import resolve_track_objects

        parent = ((12.0, 3.0, -7.0), (5.0, 40.0, 15.0), (1.6, 1.6, 1.6))
        child = ((1.5, 0.5, -2.0), (10.0, 30.0, -20.0), (1.0, 1.0, 1.0))
        with tempfile.TemporaryDirectory() as tmp:
            track_dir, lib_root, scene = self._scene(
                tmp,
                {
                    "stklib_vase": (
                        '<scene><object type="movable" id="vase" xyz="1.5 0.5 -2" hpr="10 30 -20" scale="1 1 1" '
                        'shape="cylinderY" mass="100.0" model="vase.spm"/></scene>'
                    )
                },
                '<scene><library name="stklib_vase" id="v" xyz="12 3 -7" hpr="5 40 15" scale="1.6 1.6 1.6"/></scene>',
            )
            objs, _ = resolve_track_objects(track_dir, scene, self._bounds, library_root=lib_root)
        self.assertEqual([o["id"] for o in objs], ["Lib_001_vase"])
        self.assertEqual(objs[0]["kind"], "movable")
        self.assertEqual(objs[0]["mass"], 100.0)
        self.assertNotIn("parentPos", objs[0])  # unparented: the absolute pose is baked (track_object.cpp:L268-L305)
        self._assert_pose_matches_rbx_composition(objs[0], [parent, child])

    def test_library_mover_keeps_local_ipo_pose_and_carries_parent_transform(self) -> None:
        from tools.stk2rbx.track_scene import resolve_track_objects

        flame = (
            '<scene><object id="Circle" type="animation" xyz="0 1.6 0" hpr="0 0 0" scale="1 1 1" '
            'interaction="static" shape="box" model="flame.spm">'
            + "".join(
                f'<curve channel="{ch}" interpolation="bezier" extend="cyclic">'
                '<p c="1 0" h1="-3 0" h2="5 0"/><p c="13 1" h1="8 1" h2="14 1"/></curve>'
                for ch in ("LocX", "LocZ", "LocY", "ScaleX", "ScaleZ", "ScaleY")
            )
            + "</object></scene>"
        )
        with tempfile.TemporaryDirectory() as tmp:
            track_dir, lib_root, scene = self._scene(
                tmp,
                {"gfx_flame": flame},
                '<scene><library name="gfx_flame" id="f" xyz="-259 -11 1" hpr="0 30 0" scale="2 2 2"/>'
                '<library name="gfx_flame" id="g" xyz="-259 -11 -1" hpr="0 0 0" scale="1 1 1"/></scene>',
            )
            objs, _ = resolve_track_objects(track_dir, scene, self._bounds, library_root=lib_root)
        self.assertEqual([o["id"] for o in objs], ["Lib_001_Circle", "Lib_002_Circle"])
        first = objs[0]
        self.assertEqual(first["kind"], "mover")
        self.assertEqual(first["pos"], [0.0, 1.6, 0.0])  # local; the runtime composes the parent each tick
        self.assertEqual(first["parentPos"], [-259.0, -11.0, 1.0])
        self.assertEqual(first["parentHpr"], [0.0, 30.0, 0.0])
        self.assertEqual(first["parentScale"], [2.0, 2.0, 2.0])
        self.assertEqual(len(first["curves"]), 6)
        self.assertEqual(first["half"], [1.0, 1.0, 1.0])  # 0.5 * parent scale 2
        self.assertEqual(objs[1]["parentPos"], [-259.0, -11.0, -1.0])

    def test_nested_library_recursion_composes_every_level_and_guards_cycles(self) -> None:
        from tools.stk2rbx.track_scene import resolve_track_objects

        outer = ((4.0, 0.0, 9.0), (0.0, 25.0, 0.0), (2.0, 2.0, 2.0))
        mid = ((1.0, 2.0, -3.0), (10.0, 0.0, 5.0), (1.5, 1.5, 1.5))
        leaf = ((0.5, 0.25, 0.75), (0.0, 15.0, 0.0), (1.0, 1.0, 1.0))
        with tempfile.TemporaryDirectory() as tmp:
            track_dir, lib_root, scene = self._scene(
                tmp,
                {
                    "outer": '<scene><library name="mid" id="m" xyz="1 2 -3" hpr="10 0 5" scale="1.5 1.5 1.5"/></scene>',
                    "mid": (
                        '<scene><object type="movable" id="box" xyz="0.5 0.25 0.75" hpr="0 15 0" scale="1 1 1" '
                        'shape="box" mass="5" model="b.spm"/>'
                        '<library name="loop" id="l" xyz="0 0 0" hpr="0 0 0" scale="1 1 1"/></scene>'
                    ),
                    "loop": '<scene><library name="loop" id="l2" xyz="0 0 0" hpr="0 0 0" scale="1 1 1"/>'
                    '<object type="movable" id="spin" xyz="0 0 0" hpr="0 0 0" scale="1 1 1" shape="box" mass="1" '
                    'model="b.spm"/></scene>',
                },
                '<scene><library name="outer" id="o" xyz="4 0 9" hpr="0 25 0" scale="2 2 2"/></scene>',
            )
            objs, _ = resolve_track_objects(track_dir, scene, self._bounds, library_root=lib_root)
        by_id = {o["id"]: o for o in objs}
        self.assertIn("Lib_001_001_box", by_id)
        # `loop` references itself: expanded once, never recursed into again.
        self.assertIn("Lib_001_001_001_spin", by_id)
        self.assertEqual(len([o for o in objs if o["id"].endswith("_spin")]), 1)
        self._assert_pose_matches_rbx_composition(by_id["Lib_001_001_box"], [outer, mid, leaf])

    def test_objects_come_out_in_upstream_load_order_and_keep_if_false(self) -> None:
        from tools.stk2rbx.track_scene import resolve_track_objects

        with tempfile.TemporaryDirectory() as tmp:
            track_dir, lib_root, scene = self._scene(
                tmp,
                {
                    "stklib_vase": (
                        '<scene><object type="movable" id="main" xyz="0 0 0" hpr="0 0 0" scale="1 1 1" '
                        'shape="box" mass="50" model="v.spm"/>'
                        '<object type="movable" id="shard" xyz="0 1 0" hpr="0 0 0" scale="1 1 1" shape="box" '
                        'mass="10" model="v.spm" if="false"/></scene>'
                    )
                },
                '<scene>'
                '<object type="movable" id="first" xyz="0 0 0" shape="box" mass="1" model="c.spm"/>'
                '<library name="stklib_vase" id="a" xyz="5 0 5" hpr="0 0 0" scale="1 1 1"/>'
                '<object type="movable" id="second" xyz="1 0 0" shape="box" mass="1" model="c.spm"/>'
                '<library name="stklib_vase" id="b" xyz="9 0 5" hpr="0 0 0" scale="1 1 1"/>'
                '</scene>',
            )
            objs, _ = resolve_track_objects(track_dir, scene, self._bounds, library_root=lib_root)
        self.assertEqual(
            [o["id"] for o in objs],
            ["first", "Lib_001_main", "Lib_001_shard", "second", "Lib_002_main", "Lib_002_shard"],
        )
        by_id = {o["id"]: o for o in objs}
        self.assertEqual(by_id["Lib_002_shard"]["ifCond"], "false")
        self.assertNotIn("ifCond", by_id["Lib_001_main"])

    def test_ignored_library_still_consumes_its_index(self) -> None:
        from tools.stk2rbx.track_scene import resolve_track_objects

        node = (
            '<scene><object type="movable" id="m" xyz="0 0 0" hpr="0 0 0" scale="1 1 1" shape="box" mass="1" '
            'model="v.spm"/></scene>'
        )
        with tempfile.TemporaryDirectory() as tmp:
            track_dir, lib_root, scene = self._scene(
                tmp,
                {"skipme": node, "keepme": node},
                '<scene><library name="skipme" id="a" xyz="0 0 0"/><library name="keepme" id="b" xyz="1 0 0"/></scene>',
            )
            objs, _ = resolve_track_objects(
                track_dir, scene, self._bounds, library_root=lib_root, ignored_libraries=frozenset({"skipme"})
            )
        self.assertEqual([o["id"] for o in objs], ["Lib_002_m"])

    @unittest.skipUnless(_STK_ASSETS_ROOT.exists(), "stk-assets not available")
    def test_real_tracks_dry_run_library_object_counts(self) -> None:
        import xml.etree.ElementTree as ET
        from tools.stk2rbx.track_scene import (
            _FALSE_IN_FORWARD_RACE,
            _resolve_model,
            _walk_scene,
            classify_track_object,
            parse_lod_groups,
            resolve_track_objects,
        )

        def live(o) -> bool:
            return (o.get("ifCond") or "").strip().lower() not in _FALSE_IN_FORWARD_RACE

        # track -> (library movables, of which live, library movers, distinct (library, mesh) movable pairs)
        expected = {
            "cornfield_crossing": (126, 0, 0, 7),
            "gran_paradiso_island": (149, 2, 0, 8),
            "cocoa_temple": (200, 11, 0, 8),
            "candela_city": (0, 0, 2, 0),
            "hacienda": (4, 4, 0, 1),
        }
        for track_id, (n_movable, n_live, n_mover, n_pairs) in expected.items():
            with self.subTest(track=track_id):
                track_dir = _STK_ASSETS_ROOT / "tracks" / track_id
                scene = ET.parse(track_dir / "scene.xml").getroot()
                library_root = _STK_ASSETS_ROOT / "library"
                objs, _ = resolve_track_objects(track_dir, scene, self._bounds, library_root=library_root)
                lib = [o for o in objs if o["id"].startswith("Lib_")]
                movables = [o for o in lib if o["kind"] == "movable"]
                self.assertEqual(len(movables), n_movable)
                self.assertEqual(len([o for o in movables if live(o)]), n_live)
                self.assertEqual(len([o for o in lib if o["kind"] == "mover"]), n_mover)
                # STK disables every dynamic object past the 15th when networked (track_object_manager.cpp:L71-L102).
                dynamic_live = [o for o in objs if o["kind"] == "movable" and o.get("mass", 0) > 0 and live(o)]
                self.assertLessEqual(len(dynamic_live), 15)
                pairs = set()
                for owner, _idx, el in _walk_scene(track_dir, scene, library_root, frozenset()):
                    if owner is not None and el.tag == "object" and classify_track_object(el) == "movable":
                        pairs.add((owner.name, _resolve_model(el, parse_lod_groups(owner.root))[0]))
                # Mesh dedup: hundreds of instances share these few library meshes, exported/uploaded once each.
                self.assertEqual(len(pairs), n_pairs)
                if track_id == "candela_city":
                    movers = sorted((o for o in lib if o["kind"] == "mover"), key=lambda o: o["parentPos"][2])
                    self.assertEqual([m["parentPos"] for m in movers], [[-259.0, -11.0, -1.0], [-259.0, -11.0, 1.0]])
                    self.assertTrue(all(len(m["curves"]) == 6 for m in movers))


class TestCornfieldGranParadisoToSGate(unittest.TestCase):
    """The ToS-gate textures of the two tracks are aliased away and their stand-ins are generated."""

    def test_offending_textures_are_aliased_and_never_staged_raw(self) -> None:
        from tools.stk2rbx.open_cloud_upload import TOS_HARD_BLOCKED_FILENAMES
        from tools.stk2rbx.track_profiles import get_profile

        expected = {
            "cornfield_crossing": {"stk_antennasign_a.png", "stktex_generic_wooda.png"},
            "gran_paradiso_island": {
                "stk_antennasign_a.png",
                "stkflag_oceanicairlinesad_a.png",
                "stkspon_japimpactdonator_a.png",
                "stktex_beachball_a.png",
                "stktex_generic_wooda.png",
            },
        }
        for track_id, names in expected.items():
            profile = get_profile(track_id)
            self.assertTrue(names <= set(profile.texture_aliases), track_id)
            for name in names:
                self.assertIn(profile.texture_aliases[name], profile.substitute_textures)
        self.assertIn("stktex_beachball_a.png", TOS_HARD_BLOCKED_FILENAMES)

    def test_substitutes_and_repaints_cover_every_alias(self) -> None:
        from tools.stk2rbx.track_pipeline import SANITIZE_JOBS, _recipes
        from tools.stk2rbx.track_profiles import get_profile

        for track_id in ("cornfield_crossing", "gran_paradiso_island"):
            profile = get_profile(track_id)
            produced = set(_recipes(track_id)) | {job[1] for job in SANITIZE_JOBS.get(track_id, [])}
            produced.add("wood_substitute_cc0.png")  # shared sandtrack stand-in, copied by generate_substitutes
            self.assertTrue(set(profile.substitute_textures) <= produced, track_id)


class TestSplatBaker(unittest.TestCase):
    def test_splatting_bakes_detail_layers_per_frag_weights_and_outputs_uv2(self) -> None:
        from tools.stk2rbx.kart_emit import SpmSubmeshGeom
        from tools.stk2rbx.splat_baker import bake_splatting_submesh, decode_image_rgba
        from tools.stk2rbx.substitute_textures import write_png

        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            # 16x16 RGBA splat mask: top-left=R(1,0,0), top-right=G(0,1,0), bottom-left=B(0,0,1), bottom-right=(0,0,0)->layer3
            mask_px = []
            for y in range(16):
                for x in range(16):
                    if y < 8 and x < 8:
                        mask_px.append((255, 0, 0, 255))
                    elif y < 8 and x >= 8:
                        mask_px.append((0, 255, 0, 255))
                    elif y >= 8 and x < 8:
                        mask_px.append((0, 0, 255, 255))
                    else:
                        mask_px.append((0, 0, 0, 255))
            mask_path = tdir / "splat.png"
            write_png(mask_path, 16, 16, mask_px)

            layer_colors = [
                (180, 120, 90, 255),   # detail0 (R)
                (70, 150, 60, 255),    # detail1 (G)
                (110, 110, 130, 255),  # detail2 (B)
                (210, 190, 140, 255),  # detail3 (1 - R - G - B)
            ]
            layer_paths = []
            for idx, col in enumerate(layer_colors):
                lp = tdir / f"layer{idx}.png"
                write_png(lp, 4, 4, [col] * 16)
                layer_paths.append(lp)

            sub = SpmSubmeshGeom(
                submesh_index=0,
                material_id=0,
                texture_1="dirt.jpg",
                texture_2="splat.png",
                positions_stk=[(0.0, 0.0, 0.0), (10.0, 0.0, 0.0), (10.0, 0.0, 10.0), (0.0, 0.0, 10.0)],
                normals_stk=[(0.0, 1.0, 0.0)] * 4,
                uv1=[(0.0, 0.0), (8.0, 0.0), (8.0, 8.0), (0.0, 8.0)],
                uv2=[(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)],
                indices_stk=[0, 1, 2, 0, 2, 3],
                bbox_min_stk=(0.0, 0.0, 0.0),
                bbox_max_stk=(10.0, 0.0, 10.0),
            )
            out_dir = tdir / "out"
            baked_sub, baked_name = bake_splatting_submesh(sub, "Submesh_00_dirt", mask_path, layer_paths, out_dir, out_size=32)

            self.assertTrue(baked_name.startswith("submesh_00_dirt_splat_"))
            self.assertEqual(baked_sub.texture_1, baked_name)
            self.assertEqual(baked_sub.uv1, sub.uv2)

            img = decode_image_rgba(out_dir / baked_name)
            def px(x: int, y: int) -> tuple[int, int, int]:
                i = (y * img.width + x) * 4
                return (img.rgba[i], img.rgba[i + 1], img.rgba[i + 2])

            # Sample well inside each quadrant (away from 50/50 bilinear boundary at x=16,y=16)
            for coord, expected in [((4, 4), (180, 120, 90)), ((27, 4), (70, 150, 60)), ((4, 27), (110, 110, 130)), ((27, 27), (210, 190, 140))]:
                actual = px(*coord)
                for a, e in zip(actual, expected):
                    self.assertLessEqual(abs(a - e), 2, f"pixel {coord}: got {actual}, expected {expected}")

    def test_decal_bakes_uv2_overlay_over_base(self) -> None:
        from tools.stk2rbx.kart_emit import SpmSubmeshGeom
        from tools.stk2rbx.splat_baker import bake_decal_submesh, decode_image_rgba
        from tools.stk2rbx.substitute_textures import write_png

        with tempfile.TemporaryDirectory() as tmp:
            tdir = Path(tmp)
            base_path = tdir / "base.png"
            decal_path = tdir / "decal.png"
            write_png(base_path, 4, 4, [(100, 150, 200, 255)] * 16)
            # Left half transparent, right half opaque red decal
            decal_px = [(0, 0, 0, 0) if x < 8 else (220, 40, 40, 255) for y in range(16) for x in range(16)]
            write_png(decal_path, 16, 16, decal_px)

            sub = SpmSubmeshGeom(
                submesh_index=1,
                material_id=1,
                texture_1="wood.png",
                texture_2="",
                positions_stk=[(0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (1.0, 0.0, 1.0), (0.0, 0.0, 1.0)],
                normals_stk=[(0.0, 1.0, 0.0)] * 4,
                uv1=[(0.0, 0.0), (4.0, 0.0), (4.0, 4.0), (0.0, 4.0)],
                uv2=[(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)],
                indices_stk=[0, 1, 2, 0, 2, 3],
                bbox_min_stk=(0.0, 0.0, 0.0),
                bbox_max_stk=(1.0, 0.0, 1.0),
            )
            baked_sub, baked_name = bake_decal_submesh(sub, "Submesh_01_wood", base_path, decal_path, tdir / "out", out_size=32)
            self.assertEqual(baked_sub.uv1, sub.uv2)
            img = decode_image_rgba(tdir / "out" / baked_name)
            i_left = (8 * img.width + 4) * 4
            i_right = (8 * img.width + 27) * 4
            self.assertLessEqual(abs(img.rgba[i_left] - 100), 2)
            self.assertLessEqual(abs(img.rgba[i_right] - 220), 2)


class TestCommittedMeshIds(unittest.TestCase):
    def test_every_committed_mesh_id_is_an_uploaded_mesh(self) -> None:
        """A short id (e.g. 1064183) is a stock Roblox mesh and renders as a giant stretched blotch."""
        root = Path(__file__).resolve().parents[2]
        for manifest in sorted((root / "assets" / "tracks").glob("*/roblox_assets.json")):
            doc = json.loads(manifest.read_text(encoding="utf-8"))
            for part, meta in doc.get("submeshes", {}).items():
                mesh_id = str(meta.get("meshId", ""))
                if mesh_id:
                    self.assertRegex(mesh_id, r"^rbxassetid://\d{12,}$", f"{manifest.parent.name}/{part}")


class TestMeshTiling(unittest.TestCase):
    @staticmethod
    def _ramp(width: float, depth: float, rise: float) -> RbxSubmeshGeom:
        """Two triangles spanning a sloped quad; UV runs 0..1 across X, normals tilt with the slope."""
        norm = (0.0, 1.0, 0.0)
        pos = [(0.0, 0.0, 0.0), (width, rise, 0.0), (width, rise, depth), (0.0, 0.0, depth)]
        uv = [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)]
        return RbxSubmeshGeom(
            texture_1="t.jpg",
            texture_2="",
            positions_studs=pos,
            normals_rbx=[norm] * 4,
            uv1=uv,
            indices_rbx=[0, 2, 1, 0, 3, 2],
            bbox_min_studs=(0.0, 0.0, 0.0),
            bbox_max_studs=(width, rise, depth),
        )

    @staticmethod
    def _area(g: RbxSubmeshGeom) -> float:
        total = 0.0
        for k in range(0, len(g.indices_rbx), 3):
            p0, p1, p2 = (g.positions_studs[i] for i in g.indices_rbx[k : k + 3])
            e1 = [p1[a] - p0[a] for a in range(3)]
            e2 = [p2[a] - p0[a] for a in range(3)]
            cx = e1[1] * e2[2] - e1[2] * e2[1]
            cy = e1[2] * e2[0] - e1[0] * e2[2]
            cz = e1[0] * e2[1] - e1[1] * e2[0]
            total += 0.5 * math.sqrt(cx * cx + cy * cy + cz * cz)
        return total

    def test_fitting_mesh_is_untouched(self) -> None:
        sub = self._ramp(500.0, 300.0, 40.0)
        tiles = tile_oversized_submesh(sub)
        self.assertEqual(len(tiles), 1)
        self.assertIs(tiles[0][1], sub)

    def test_oversized_mesh_splits_into_exact_tiles(self) -> None:
        sub = self._ramp(4150.0, 4360.0, 1000.0)
        tiles = tile_oversized_submesh(sub)
        self.assertEqual(len(tiles), 9)
        for _cell, tile in tiles:
            for a in range(3):
                self.assertLessEqual(tile.bbox_max_studs[a] - tile.bbox_min_studs[a], TILE_MAX_STUDS + 1e-3)
        self.assertAlmostEqual(sum(self._area(t) for _, t in tiles), self._area(sub), delta=self._area(sub) * 1e-6)
        # No stretching: the lowest and highest vertices keep their upstream heights.
        self.assertAlmostEqual(max(p[1] for _, t in tiles for p in t.positions_studs), 1000.0, places=3)
        for _cell, tile in tiles:
            for (px, _py, _pz), (u, _v) in zip(tile.positions_studs, tile.uv1):
                self.assertAlmostEqual(u, px / 4150.0, places=4)  # UV interpolated at every cut

    def test_committed_manifests_have_no_capped_visual_submesh(self) -> None:
        """A 2048-capped mesh would be stretched by the per-axis clamp of MeshPart.Size (Black Forest hill)."""
        root = Path(__file__).resolve().parents[2]
        for manifest in sorted((root / "assets" / "tracks").glob("*/roblox_assets.json")):
            doc = json.loads(manifest.read_text(encoding="utf-8"))
            for part, meta in doc.get("submeshes", {}).items():
                size = meta.get("meshSize")
                if part.startswith("Submesh_") and size:
                    self.assertLess(max(size), 2047.9, f"{manifest.parent.name}/{part}")


class TestQuadNormalsForRescue(unittest.TestCase):
    """Per-quad road-plane normals emitted for banked/slanted rescue poses (linear_world.cpp:L854-L868)."""

    def test_flat_quad_points_up(self) -> None:
        from tools.stk2rbx.track_emit import _quad_plane_normal

        n = _quad_plane_normal([(0.0, 0.0, 0.0), (4.0, 0.0, 0.0), (4.0, 0.0, 4.0), (0.0, 0.0, 4.0)])
        self.assertEqual(n[1], 1.0)
        self.assertAlmostEqual(abs(n[0]) + abs(n[2]), 0.0)

    def test_slanted_quad_is_unit_and_follows_its_winding(self) -> None:
        from tools.stk2rbx.track_emit import _quad_plane_normal

        # A quad tilted 60 degrees about the X axis. STK's winding gives the road side (graph.cpp:L611); reversed, the
        # same sheet is the underside of a road, as on smash-dark's ceiling.
        rise, run = math.sin(math.radians(60.0)), math.cos(math.radians(60.0))
        quad = [(0.0, 0.0, 0.0), (4.0, 0.0, 0.0), (4.0, 4.0 * rise, 4.0 * run), (0.0, 4.0 * rise, 4.0 * run)]
        for q, side in ((quad, 1.0), (list(reversed(quad)), -1.0)):
            n = _quad_plane_normal(q)
            self.assertAlmostEqual(math.sqrt(sum(c * c for c in n)), 1.0, places=3)
            self.assertAlmostEqual(math.degrees(math.acos(side * n[1])), 60.0, delta=0.1)

    def test_degenerate_quad_falls_back_to_up(self) -> None:
        from tools.stk2rbx.track_emit import _quad_plane_normal

        self.assertEqual(_quad_plane_normal([(1.0, 1.0, 1.0)] * 4), [0.0, 1.0, 0.0])

    def test_patcher_inserts_normals_once(self) -> None:
        from tools.stk2rbx.add_quad_normals import patch_text

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            track = root / "toy"
            track.mkdir()
            (track / "quads.xml").write_text(
                '<quads><quad p0="0 0 0" p1="4 0 0" p2="4 0 4" p3="0 0 4"/>'
                '<quad p0="0:3" p1="0:2" p2="4 0 8" p3="0 0 8"/></quads>'
            )
            (track / "graph.xml").write_text(
                '<graph><node-list from-quad="0" to-quad="1"/><edge from="0" to="1"/><edge from="1" to="0"/></graph>'
            )
            text = "\n".join(
                [
                    'ToyData.trackId = "toy"',
                    "ToyData.drivelineQuadCenters = table.freeze({",
                    "\ttable.freeze({ x = 2.0, y = 0.0, z = 2.0 }),",
                    "\ttable.freeze({ x = 2.0, y = 0.0, z = 6.0 }),",
                    "})",
                    "",
                    "ToyData.drivelineBranches = table.freeze({",
                    "})",
                    "",
                ]
            )
            patched, changed = patch_text(text, root)
            self.assertTrue(changed)
            self.assertIn("ToyData.drivelineQuadNormals = table.freeze({", patched)
            self.assertEqual(patched.count("x = 0.0, y = 1.0, z = 0.0"), 2)
            again, changed_again = patch_text(patched, root)
            self.assertFalse(changed_again)
            self.assertEqual(again, patched)


class TestCarvedAndUnlicensedTextures(unittest.TestCase):
    """hacienda's carved plank and the shared chess.png never ship on the built-in tracks."""

    REPO = Path(__file__).resolve().parents[2]

    def test_arenas_and_hacienda_use_the_stand_ins(self) -> None:
        from tools.stk2rbx.track_profiles import get_profile

        self.assertEqual(get_profile("hacienda").texture_aliases["wood_i.png"], "wood_l.png")
        for track in ("volcano_island", "ancient_colosseum_labyrinth"):
            profile = get_profile(track)
            self.assertEqual(profile.texture_aliases["chess.png"], "chess_checker_cc0.png")
            self.assertIn("chess_checker_cc0.png", profile.substitute_textures)

    def test_no_track_ships_or_references_the_raw_files(self) -> None:
        for manifest_path in (self.REPO / "assets" / "tracks").glob("*/roblox_assets.json"):
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
            track = manifest_path.parent.name
            self.assertNotIn("chess.png", manifest.get("textures", {}), track)
            self.assertFalse((manifest_path.parent / "textures" / "chess.png").exists(), track)
        self.assertFalse((self.REPO / "assets/tracks/hacienda/textures/wood_i.png").exists())
        for track in ("volcano_island", "ancient_colosseum_labyrinth"):
            manifest = json.loads((self.REPO / f"assets/tracks/{track}/roblox_assets.json").read_text(encoding="utf-8"))
            self.assertIn("chess_checker_cc0.png", manifest["textures"])


class TestEasterEggAndGrandPrixExport(unittest.TestCase):
    """easter_eggs.xml / .grandprix export (easter_egg_hunt.cpp:L78-L132, grand_prix_data.cpp:L324-L351)."""

    EGG_XML = (
        '<?xml version="1.0"?><EasterEggHunt>'
        '<easy><easter-egg x="1.5" y="2" z="10" h="0"/><easter-egg x="3" y="4" z="-6" h="0"/></easy>'
        "<medium></medium>"
        '<hard><easter-egg x="5" y="6" z="7" h="0"/><bogus/></hard>'
        "</EasterEggHunt>"
    )

    def _write(self, td: str, name: str, text: str) -> Path:
        path = Path(td) / name
        path.write_text(text, encoding="utf-8")
        return path

    def test_parse_keeps_empty_sets_and_ignores_unknown_nodes(self) -> None:
        from tools.stk2rbx.easter_egg_emit import has_eggs, parse_easter_eggs

        with tempfile.TemporaryDirectory() as td:
            sets = parse_easter_eggs(self._write(td, "easter_eggs.xml", self.EGG_XML))
        self.assertEqual(sorted(sets), ["easy", "hard", "medium"])
        self.assertEqual(len(sets["easy"]), 2)
        self.assertEqual(sets["medium"], [])
        self.assertEqual(sets["hard"], [(5.0, 6.0, 7.0)])
        self.assertTrue(has_eggs(sets))

    def test_empty_file_has_no_eggs(self) -> None:
        from tools.stk2rbx.easter_egg_emit import has_eggs, parse_easter_eggs

        xml = "<EasterEggHunt><easy></easy><medium></medium><hard></hard></EasterEggHunt>"
        with tempfile.TemporaryDirectory() as td:
            sets = parse_easter_eggs(self._write(td, "easter_eggs.xml", xml))
        self.assertFalse(has_eggs(sets))

    def test_wrong_root_is_rejected(self) -> None:
        from tools.stk2rbx.easter_egg_emit import parse_easter_eggs

        with tempfile.TemporaryDirectory() as td:
            with self.assertRaises(ValueError):
                parse_easter_eggs(self._write(td, "easter_eggs.xml", "<Other/>"))

    def test_drop_and_z_negation(self) -> None:
        from tools.stk2rbx.easter_egg_emit import drop_and_transform

        sets = {"easy": [(1.5, 2.0, 10.0), (3.0, 4.0, -6.0)]}
        calls: list[tuple[float, float, float]] = []

        def raycast(x: float, y: float, z: float, _tris: object):
            calls.append((x, y, z))
            return (0.5, "m") if x < 2 else None  # second egg misses and keeps its file height

        out = drop_and_transform(sets, [((0, 0, 0), (1, 0, 0), (0, 0, 1), "m")], raycast)
        self.assertAlmostEqual(calls[0][1], 2.1)  # ray starts 0.1 above the file position (track.cpp:L2813)
        self.assertEqual(out["easy"][0], [1.5, 0.5, -10.0])  # S = diag(1, 1, -1)
        self.assertEqual(out["easy"][1], [3.0, 4.0, 6.0])

    def test_lua_output_is_compact_and_only_lists_given_tracks(self) -> None:
        from tools.stk2rbx.easter_egg_emit import emit_easter_egg_lua

        lua = emit_easter_egg_lua({"toy": {"easy": [[1.0, 2.5, -3.0]], "medium": []}})
        self.assertIn("	toy = {", lua)
        self.assertIn("easy = { { 1, 2.5, -3 } },", lua)
        self.assertIn("medium = {},", lua)
        self.assertNotIn("black_forest", lua)

    def test_difficulty_nodes_are_independent_sets(self) -> None:
        """Nodes are not cumulative: STK loads one node (easter_egg_hunt.cpp:L96-L106), so medium != easy + medium."""
        from tools.stk2rbx.easter_egg_emit import parse_easter_eggs

        with tempfile.TemporaryDirectory() as td:
            sets = parse_easter_eggs(self._write(td, "easter_eggs.xml", self.EGG_XML))
        self.assertEqual([len(sets[k]) for k in ("easy", "medium", "hard")], [2, 0, 1])

    @unittest.skipUnless(_STK_ASSETS_ROOT.exists(), "stk-assets not available")
    def test_real_tracks_egg_counts_per_difficulty(self) -> None:
        """Counts straight from stk-assets/tracks/<id>/easter_eggs.xml (rev-17016 export, pinned 1.5 data)."""
        from tools.stk2rbx.easter_egg_emit import parse_easter_eggs

        expected = {
            "mines": (7, 8, 11),
            "olivermath": (7, 8, 8),
            "zengarden": (6, 4, 4),
            "minigolf": (6, 6, 6),
        }
        for track_id, counts in expected.items():
            with self.subTest(track=track_id):
                sets = parse_easter_eggs(_STK_ASSETS_ROOT / "tracks" / track_id / "easter_eggs.xml")
                self.assertEqual(tuple(len(sets[k]) for k in ("easy", "medium", "hard")), counts)
                self.assertNotIn("best", sets)  # BEST falls back to the hardest defined node

    def test_mode_gated_object_is_exported_with_modecond(self) -> None:
        """`isEasterEgg`, `isCTF`, and `isNotCTF` are kept (tagged), while non-networked objects are dropped."""
        from tools.stk2rbx.track_scene import resolve_track_models

        scene = ET.fromstring(
            "<scene><track model='main.spm'/>"
            "<object id='ramp' type='animation' interaction='static' shape='exact' model='ramp.spm' if='isEasterEgg'/>"
            "<object id='plain' type='animation' interaction='static' shape='exact' model='plain.spm'/>"
            "<object id='ctf' type='animation' interaction='static' shape='exact' model='ctf.spm' if='isCTF'/>"
            "<object id='notctf' type='animation' interaction='static' shape='exact' model='notctf.spm' if='isNotCTF'/>"
            "<object id='offline' type='animation' interaction='static' shape='exact' model='offline.spm' if='isNotNetworking'/>"
            "</scene>"
        )
        placed = {p.model: p for p in resolve_track_models(Path("."), scene)}
        self.assertEqual(placed["ramp.spm"].mode_cond, "iseasteregg")
        self.assertEqual(placed["ramp.spm"].collide, "exact")
        self.assertEqual(placed["plain.spm"].mode_cond, "")
        self.assertEqual(placed["ctf.spm"].mode_cond, "isctf")
        self.assertEqual(placed["notctf.spm"].mode_cond, "isnotctf")
        self.assertNotIn("offline.spm", placed)

    def test_gated_collision_is_separate_from_always_on_collision(self) -> None:
        from tools.stk2rbx.track_emit import collision_submeshes
        from tools.stk2rbx.track_profiles import TrackProfile

        # Only the filtering is under test: patch the mesh reader so no .spm files are needed.
        class _Sub:
            texture_1 = "wood.png"

        class _Mesh:
            submeshes = [_Sub()]

        scene = ET.fromstring(
            "<scene><track model='main.spm'/>"
            "<object id='ramp' type='animation' interaction='static' shape='exact' model='ramp.spm' if='isEasterEgg'/>"
            "</scene>"
        )
        with tempfile.TemporaryDirectory() as td, patch(
            "tools.stk2rbx.track_emit.read_spm_mesh", return_value=_Mesh()
        ), patch("tools.stk2rbx.track_emit._transform_sub_stk", side_effect=lambda sub, *_a: sub), patch(
            "tools.stk2rbx.track_emit._main_mesh_name", return_value="main.spm"
        ), patch("tools.stk2rbx.track_emit.load_material_flags", return_value={}):
            track_dir = Path(td)
            profile = TrackProfile(track_id="toy")
            always = collision_submeshes(track_dir, scene, profile, None)
            gated = collision_submeshes(track_dir, scene, profile, None, gate="iseasteregg")
        self.assertEqual(len(always), 1)  # the main mesh only
        self.assertEqual(len(gated), 1)  # the ramp only, no main mesh

    def test_olivermath_exports_distinct_race_vs_ctf_objects(self) -> None:
        from tools.stk2rbx.track_emit import collision_submeshes
        from tools.stk2rbx.track_profiles import get_profile
        from tools.stk2rbx.track_scene import resolve_track_models

        oliver_dir = Path(__file__).resolve().parents[3] / "stk-assets" / "tracks" / "olivermath"
        assets_root = oliver_dir.parent.parent
        if not (oliver_dir / "scene.xml").is_file():
            self.skipTest("stk-assets olivermath missing")
        scene_root = ET.parse(oliver_dir / "scene.xml").getroot()
        placed = {p.model: p for p in resolve_track_models(oliver_dir, scene_root)}
        self.assertIn("non_ctf_mesh.spm", placed)
        self.assertEqual(placed["non_ctf_mesh.spm"].mode_cond, "isnotctf")
        self.assertIn("easter_egg_ruler.spm", placed)
        self.assertEqual(placed["easter_egg_ruler.spm"].mode_cond, "iseasteregg")

        profile = get_profile("olivermath")
        not_ctf_cols = collision_submeshes(oliver_dir, scene_root, profile, assets_root, gate="isnotctf")
        egg_cols = collision_submeshes(oliver_dir, scene_root, profile, assets_root, gate="iseasteregg")
        self.assertGreater(len(not_ctf_cols), 0)
        self.assertGreater(len(egg_cols), 0)

    def test_generalized_mode_conditions_parsed(self) -> None:
        from tools.stk2rbx.track_scene import is_mode_gated_condition, resolve_track_models

        for expr in ("ctf", "battle", "soccer", "3strikes", "ffa", "egg-hunt", "during-race", "!ctf", "not battle", "battle && !ctf"):
            self.assertTrue(is_mode_gated_condition(expr), expr)
        scene = ET.fromstring(
            "<scene><track model='main.spm'/>"
            "<object id='a' type='animation' interaction='static' shape='exact' model='a.spm' if='battle'/>"
            "<object id='b' type='animation' interaction='static' shape='exact' model='b.spm' if='!soccer'/>"
            "<object id='c' type='animation' interaction='static' shape='exact' model='c.spm' if='during-race'/>"
            "</scene>"
        )
        placed = {p.model: p for p in resolve_track_models(Path("."), scene)}
        self.assertEqual(placed["a.spm"].mode_cond, "battle")
        self.assertEqual(placed["b.spm"].mode_cond, "!soccer")
        self.assertEqual(placed["c.spm"].mode_cond, "during-race")

    def test_static_library_child_hidden_by_if_false_is_dropped(self) -> None:
        from tools.stk2rbx.track_scene import resolve_library

        with tempfile.TemporaryDirectory() as td:
            lib = Path(td) / "toylib"
            lib.mkdir()
            (lib / "node.xml").write_text(
                "<scene>"
                "<object id='main' type='animation' interaction='static' shape='exact' model='main.spm'/>"
                "<object id='debris' type='animation' interaction='static' shape='box' model='debris.spm' if='false'/>"
                "</scene>",
                encoding="utf-8",
            )
            children, _nested = resolve_library(lib, "toylib")
        self.assertEqual([c.model for c in children], ["main.spm"])

    def test_zengarden_rock_chunks_are_small_so_the_cave_stays_open(self) -> None:
        """Coarse rock chunks let Roblox's convex decomposition fill the cave tunnel (docs/divergences.md)."""
        from tools.stk2rbx.track_profiles import get_profile

        zoned = get_profile("zengarden").chunk_rules.zoned_cells
        for tex in ("stk_generic_rocksnow_a.png", "stk_generic_rocksnow_b.png", "to_black_rockmountain.png"):
            with self.subTest(texture=tex):
                near_xz, _near_y, far_xz, _far_y = zoned[tex]
                self.assertLessEqual(max(near_xz, far_xz), 12.0)

    def test_parse_grandprix(self) -> None:
        from tools.stk2rbx.grandprix_emit import emit_grandprix_lua, parse_grandprix

        xml = (
            '<supertuxkart_grand_prix name="Toy Cup">'
            '<track id="a" laps="3" reverse="false"/><track id="b" laps="2" reverse="true"/>'
            "</supertuxkart_grand_prix>"
        )
        with tempfile.TemporaryDirectory() as td:
            cup = parse_grandprix(self._write(td, "9_toycup.grandprix", xml))
        self.assertEqual(cup["id"], "toycup")
        self.assertEqual(cup["name"], "Toy Cup")
        self.assertEqual([(t["trackId"], t["laps"], t["reverse"]) for t in cup["tracks"]], [("a", 3, False), ("b", 2, True)])
        self.assertIn('{ trackId = "b", laps = 2, reverse = true },', emit_grandprix_lua([cup]))

    def test_grandprix_requires_laps(self) -> None:
        from tools.stk2rbx.grandprix_emit import parse_grandprix

        xml = '<supertuxkart_grand_prix name="X"><track id="a" reverse="false"/></supertuxkart_grand_prix>'
        with tempfile.TemporaryDirectory() as td:
            with self.assertRaises(ValueError):
                parse_grandprix(self._write(td, "1_x.grandprix", xml))

    def test_official_cups_if_checkout_present(self) -> None:
        from tools.stk2rbx.grandprix_emit import load_cups

        gp_dir = Path(r"C:\dev\stk-code\data\grandprix")
        if not gp_dir.is_dir():
            self.skipTest("stk-code checkout not present")
        cups = load_cups(gp_dir)
        self.assertEqual([c["name"] for c in cups], ["Penguin Playground", "Off the Beaten Track", "To the Moon and Back", "At World's End"])
        self.assertTrue(all(len(c["tracks"]) == 5 for c in cups))
        self.assertEqual([t["laps"] for t in cups[0]["tracks"]], [3, 3, 3, 2, 3])


class TestArenaSoccerExport(unittest.TestCase):
    """Battle / CTF / soccer extraction under S = diag(1, 1, -1) (arena_scene.py, navmesh.py, arena_emit_data.py)."""

    NAVMESH = (
        '<navmesh><height-testing min="-2" max="6"/><MaxVertsPerPoly nvp="4"/>'
        '<vertices><vertex x="0" y="0" z="0"/><vertex x="4" y="0" z="0"/><vertex x="4" y="1" z="6"/>'
        '<vertex x="0" y="1" z="6"/><vertex x="8" y="0" z="0"/><vertex x="8" y="1" z="6"/></vertices>'
        '<faces><face indices="0 1 2 3" adjacents="1"/><face indices="1 4 5 2" adjacents="0"/></faces></navmesh>'
    )

    TRACK_SOCCER = '<track name="Mini Field" soccer="Y" version="7"/>'
    TRACK_BATTLE = '<track name="Mini Arena" arena="Y" ctf="Y" max-arena-players="6" version="7"/>'

    SCENE_SOCCER = (
        "<scene>"
        '<track model="f.spm" x="0" y="0" z="0"/>'
        '<object type="movable" id="Ball" xyz="1 2 3" hpr="0 0 0" scale="1 1 1" shape="{shape}" mass="20.0" '
        'model="ball.spm" soccer_ball="true" restitution="0.6" {extra}/>'
        '<checks><check-line kind="lap" p1="-1 0" p2="1 0" min-height="0"/>'
        '<goal p1="10 0.07 64.5" p2="-10 0.07 64.5" first_goal="true"/>'
        '<goal p1="-10 0.07 -64.5" p2="10 0.07 -64.5"/></checks>'
        '<start x="-0.05" y="0.1" z="52.18" h="180"/><start x="-0.01" y="0.1" z="-53.06" h="0"/>'
        "</scene>"
    )

    SCENE_BATTLE = (
        "<scene><track model='a.spm' x='0' y='0' z='0'/>"
        '<start x="1" y="2" z="3" h="90"/><ctf-start x="4" y="5" z="6" h="-48"/>'
        '<red-flag x="45.1" y="2.38" z="83.13" h="0"/><blue-flag x="-86.32" y="1.08" z="-70.12" h="180"/>'
        '<item id="a" x="1" y="1" z="1" ctf="false"/><item id="b" x="2" y="1" z="2" ctf="true"/>'
        "</scene>"
    )

    def _track(self, td: str, track_xml: str, scene_xml: str, navmesh: str | None = None) -> Path:
        d = Path(td) / "tracks" / "t"
        d.mkdir(parents=True)
        (d / "track.xml").write_text(track_xml, encoding="utf-8")
        (d / "scene.xml").write_text(scene_xml, encoding="utf-8")
        if navmesh is not None:
            (d / "navmesh.xml").write_text(navmesh, encoding="utf-8")
        return d

    def test_navmesh_parse_and_s_flip(self) -> None:
        from tools.stk2rbx.navmesh import navmesh_to_rbx, parse_navmesh

        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "navmesh.xml"
            p.write_text(self.NAVMESH, encoding="utf-8")
            nav = parse_navmesh(p)
            self.assertEqual((nav["heightMin"], nav["heightMax"]), (-2.0, 6.0))
            self.assertEqual(nav["quads"], [[0, 1, 2, 3], [1, 4, 5, 2]])
            self.assertEqual(nav["adjacents"], [[1], [0]])
            rbx = navmesh_to_rbx(nav)
            self.assertEqual(rbx["vertices"][2], [4.0, 1.0, -6.0])  # z negated
            self.assertEqual(rbx["quads"][0], [0, 3, 2, 1])  # winding reversed by det(S) = -1
            self.assertEqual(rbx["adjacents"], [[1], [0]])  # topology unchanged

    def test_navmesh_defaults_and_bad_index(self) -> None:
        from tools.stk2rbx.navmesh import parse_navmesh

        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "navmesh.xml"
            p.write_text('<navmesh><vertices><vertex x="0" y="0" z="0"/></vertices><faces/></navmesh>', encoding="utf-8")
            nav = parse_navmesh(p)
            self.assertEqual((nav["heightMin"], nav["heightMax"]), (-1.0, 5.0))  # graph.cpp:L44-L45
            p.write_text(
                '<navmesh><vertices><vertex x="0" y="0" z="0"/></vertices>'
                '<faces><face indices="0 0 0 9" adjacents=""/></faces></navmesh>',
                encoding="utf-8",
            )
            with self.assertRaises(ValueError):
                parse_navmesh(p)

    def test_battle_starts_ctf_starts_flags_and_items(self) -> None:
        from tools.stk2rbx.arena_scene import classify_track, parse_arena_scene

        with tempfile.TemporaryDirectory() as td:
            d = self._track(td, self.TRACK_BATTLE, self.SCENE_BATTLE)
            flags = classify_track(d / "track.xml")
            self.assertTrue(flags["isArena"] and flags["isCtf"] and not flags["isSoccer"])
            self.assertEqual(flags["maxPlayers"], 6)
            scene = parse_arena_scene(d / "scene.xml")
            self.assertEqual(scene["battleStarts"], [{"pos": [1.0, 2.0, -3.0], "yawRad": round(math.pi / 2, 6)}])
            self.assertEqual(scene["ctfStarts"][0]["pos"], [4.0, 5.0, -6.0])
            self.assertAlmostEqual(scene["ctfStarts"][0]["yawRad"], math.radians(-48), places=5)
            self.assertEqual(scene["flags"]["red"]["pos"], [45.1, 2.38, -83.13])
            self.assertEqual(scene["flags"]["blue"]["pos"], [-86.32, 1.08, 70.12])
            self.assertEqual([i["ctfOnly"] for i in scene["items"]], [False, True])  # track.cpp:L2755
            self.assertIsNone(scene["ball"])

    def test_soccer_goal_lines_and_first_goal(self) -> None:
        from tools.stk2rbx.arena_scene import parse_arena_scene

        with tempfile.TemporaryDirectory() as td:
            d = self._track(td, self.TRACK_SOCCER, self.SCENE_SOCCER.format(shape="sphere", extra=""))
            goals = parse_arena_scene(d / "scene.xml")["goals"]
            self.assertEqual(len(goals), 2)
            self.assertEqual(goals[0], {"p1": [10.0, 0.07, -64.5], "p2": [-10.0, 0.07, -64.5], "firstGoal": True})
            self.assertEqual(goals[1]["p1"], [-10.0, 0.07, 64.5])
            self.assertFalse(goals[1]["firstGoal"])

    def test_glow_ball_exports_glow_and_own_visual(self) -> None:
        from tools.stk2rbx.arena_emit_data import ball_visual
        from tools.stk2rbx.arena_scene import parse_arena_scene

        with tempfile.TemporaryDirectory() as td:
            d = self._track(td, self.TRACK_SOCCER, self.SCENE_SOCCER.format(shape="sphere", extra='glow="18 255 0"'))
            ball = parse_arena_scene(d / "scene.xml")["ball"]
            self.assertEqual(ball["glow"], [18, 255, 0])
            plain = parse_arena_scene(self._track(td + "/p", self.TRACK_SOCCER, self.SCENE_SOCCER.format(shape="sphere", extra="")) / "scene.xml")["ball"]
            self.assertNotIn("glow", plain)

            repo = Path(td) / "repo"
            (repo / "assets" / "tracks" / "t").mkdir(parents=True)
            manifest = {
                "submeshes": {"AuxSoccerBall_00_ball": {"texture": "ball.png", "meshId": "rbxassetid://1", "meshSize": [1, 2, 3]}},
                "textures": {"ball.png": "rbxassetid://2", "soccer_ball.png": "rbxassetid://3"},
            }
            (repo / "assets" / "tracks" / "t" / "roblox_assets.json").write_text(json.dumps(manifest), encoding="utf-8")
            self.assertEqual(
                ball_visual("t", ball, repo),
                {"meshId": "rbxassetid://1", "textureId": "rbxassetid://2", "meshSize": [1.0, 2.0, 3.0]},
            )
            # a stock ball (shared soccer_ball.png, no glow) keeps the shared item
            manifest["submeshes"]["AuxSoccerBall_00_ball"]["texture"] = "soccer_ball.png"
            (repo / "assets" / "tracks" / "t" / "roblox_assets.json").write_text(json.dumps(manifest), encoding="utf-8")
            self.assertIsNone(ball_visual("t", plain, repo))
            self.assertIsNone(ball_visual("t", {"shape": "cylinderY"}, repo))

    def test_sphere_ball_geometry_and_defaults(self) -> None:
        from tools.stk2rbx.arena_scene import parse_arena_scene

        bbox = ((-0.8795, -0.919, -0.8928), (0.8795, 0.919, 0.8928))  # soccer_ball.spm AABB
        with tempfile.TemporaryDirectory() as td:
            d = self._track(td, self.TRACK_SOCCER, self.SCENE_SOCCER.format(shape="sphere", extra=""))
            ball = parse_arena_scene(d / "scene.xml", lambda _m: bbox)["ball"]
            self.assertEqual(ball["shape"], "sphere")
            self.assertEqual((ball["mass"], ball["restitution"]), (20.0, 0.6))
            self.assertEqual(ball["friction"], 0.5)  # physical_object.cpp:L117 default
            self.assertEqual(ball["angularDamping"], 0.5)  # physical_object.cpp:L124 default
            self.assertEqual(ball["pos"], [1.0, 2.0, -3.0])
            self.assertAlmostEqual(ball["halfExtentsM"][0], 0.919, places=3)  # 0.5 * max(extend)
            self.assertEqual(ball["halfExtentsM"][0], ball["halfExtentsM"][2])

    def test_icy_cylinder_puck_extraction(self) -> None:
        from tools.stk2rbx.arena_scene import parse_arena_scene

        extra = (
            'friction="0.5" linear-factor="1.0 1.0 1.0" angular-factor="0.0 1.0 0.0" '
            'linear-damping="0.0" angular-damping="0.9"'
        )
        bbox = ((-0.8896, -1.3410, -0.9294), (0.8979, -0.6228, 0.8581))  # puck.spm AABB (rev 18627)
        with tempfile.TemporaryDirectory() as td:
            d = self._track(td, self.TRACK_SOCCER, self.SCENE_SOCCER.format(shape="cylinderY", extra=extra))
            puck = parse_arena_scene(d / "scene.xml", lambda _m: bbox)["ball"]
            self.assertEqual(puck["shape"], "cylinderY")
            self.assertEqual(puck["angularFactor"], [0.0, 1.0, 0.0])  # yaw only: it slides, never rolls
            self.assertEqual(puck["angularDamping"], 0.9)
            ex = puck["halfExtentsM"]
            self.assertAlmostEqual(ex[1], 0.5 * 0.7182, places=3)  # half the puck height
            self.assertGreater(ex[0], 4 * ex[1] / 2.5)  # wide flat disc, not a ball
            # PhysicalObject::m_radius = 0.5 * length_2d(extend) (physical_object.cpp:L323)
            self.assertAlmostEqual(puck["stkRadiusM"], 0.5 * math.hypot(1.7875, 1.7875), places=2)
            self.assertAlmostEqual(puck["meshOffsetM"][1], 0.9819, places=3)  # -0.5 * (max + min).y

    def test_unsupported_shape_rejected(self) -> None:
        from tools.stk2rbx.arena_scene import parse_arena_scene

        with tempfile.TemporaryDirectory() as td:
            d = self._track(td, self.TRACK_SOCCER, self.SCENE_SOCCER.format(shape="box", extra=""))
            with self.assertRaises(ValueError):
                parse_arena_scene(d / "scene.xml")

    def test_emit_requires_goals_and_ball_for_soccer(self) -> None:
        from tools.stk2rbx.arena_emit_data import build_arena_data

        with tempfile.TemporaryDirectory() as td:
            d = self._track(td, self.TRACK_SOCCER, "<scene><start x='0' y='0' z='0' h='0'/></scene>")
            with self.assertRaises(ValueError):
                build_arena_data("t", Path(td))
            self.assertTrue(d.is_dir())

    def test_emit_arena_lua_and_index(self) -> None:
        from tools.stk2rbx.arena_emit_data import run_emit_arena

        bbox_spm = Path(r"C:\dev\stk-assets\tracks\soccer_field\soccer_ball.spm")
        if not bbox_spm.is_file():
            self.skipTest("soccer_field.spm not fetched")
        with tempfile.TemporaryDirectory() as td:
            assets = Path(td) / "assets"
            d = assets / "tracks" / "t"
            d.mkdir(parents=True)
            (d / "track.xml").write_text(self.TRACK_SOCCER, encoding="utf-8")
            (d / "scene.xml").write_text(
                self.SCENE_SOCCER.replace("ball.spm", "soccer_ball.spm").format(shape="sphere", extra=""), encoding="utf-8"
            )
            (d / "navmesh.xml").write_text(self.NAVMESH, encoding="utf-8")
            (d / "soccer_ball.spm").write_bytes(bbox_spm.read_bytes())
            repo = Path(td) / "repo"
            repo.mkdir()
            result = run_emit_arena("t", repo, assets)
            self.assertEqual((result["kind"], result["goals"], result["navQuads"]), ("soccer", 2, 2))
            lua = (repo / "src/shared/track/arena/TArenaData.lua").read_text(encoding="utf-8")
            self.assertIn('trackId = "t",', lua)
            self.assertIn("firstGoal = true,", lua)
            self.assertIn("minimapBounds", lua)
            index = (repo / "src/shared/track/arena/ArenaIndex.lua").read_text(encoding="utf-8")
            self.assertIn('t = require("./TArenaData")', index)

    def test_arena_audit_classifies_modes(self) -> None:
        from tools.stk2rbx.arena_audit import audit_arena, render_markdown

        with tempfile.TemporaryDirectory() as td:
            d = self._track(td, self.TRACK_BATTLE, self.SCENE_BATTLE, self.NAVMESH)
            a = audit_arena(Path(td), d)
            assert a is not None
            self.assertEqual((a.kind, a.is_ctf, a.nav_quads, a.ctf_starts), ("battle", True, 2, 1))
            text = render_markdown([a], "18627")
            self.assertIn("## Battle arenas", text)
            self.assertIn("(45.1, 2.38, -83.13)", text)

    def test_non_arena_track_is_not_audited(self) -> None:
        from tools.stk2rbx.arena_audit import audit_arena

        with tempfile.TemporaryDirectory() as td:
            d = self._track(td, '<track name="Race" version="7"/>', "<scene/>")
            self.assertIsNone(audit_arena(Path(td), d))

    def test_no_profile_takes_the_flat_colour_shortcut(self) -> None:
        """Arenas and soccer fields export with their real textures like every race track (icy was flat tan)."""
        from tools.stk2rbx.track_profiles import _PROFILES, get_profile

        for track_id, profile in _PROFILES.items():
            self.assertFalse(profile.meshes_only, f"{track_id}: meshes-only export leaves the track untextured")
            self.assertEqual(profile.flat_colors, {}, f"{track_id}: flat colours replace real textures")
        # a track without a profile (every future arena) gets the textured default too
        self.assertFalse(get_profile("some_future_arena").meshes_only)

    def test_icy_puck_logo_is_repainted_before_upload(self) -> None:
        """The puck texture bears the upstream game logo; only its repainted copy may be uploaded (AGENTS.md)."""
        from tools.stk2rbx.track_pipeline import SANITIZE_JOBS
        from tools.stk2rbx.track_profiles import get_profile

        profile = get_profile("icy_soccer_field")
        job = SANITIZE_JOBS["icy_soccer_field"][0]
        self.assertEqual(job[0], "puck.png")
        self.assertEqual(profile.texture_aliases["puck.png"], job[1])
        self.assertIn(job[1], profile.substitute_textures)
        # the disc must stay inside the ring (ring radius 88..104 px, lettering within 84 px of the centre)
        _, _, x, y, w, h, mode = job
        self.assertEqual(mode, "filldisc:0,0,0")
        self.assertEqual((x + w / 2, y + h / 2), (128, 128))
        self.assertTrue(84 <= w / 2 < 88, f"disc radius {w / 2} must cover the lettering without touching the ring")

    def test_parse_scene_lights_and_ancient_colosseum_profile(self) -> None:
        from tools.stk2rbx.track_environment import parse_scene_lights
        from tools.stk2rbx.track_profiles import ANCIENT_COLOSSEUM_LABYRINTH_PROFILE

        self.assertTrue(ANCIENT_COLOSSEUM_LABYRINTH_PROFILE.export_scene_lights)
        self.assertTrue(ANCIENT_COLOSSEUM_LABYRINTH_PROFILE.headlights)
        self.assertIsNotNone(ANCIENT_COLOSSEUM_LABYRINTH_PROFILE.ambient_override)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib_dir = root / "library" / "torch_lib"
            lib_dir.mkdir(parents=True)
            (lib_dir / "node.xml").write_text(
                '<node><light xyz="0 2 1" distance="10" energy="1.0" color="255 150 50"/></node>',
                encoding="utf-8",
            )
            scene = root / "scene.xml"
            scene.write_text(
                "<scene>"
                '<light xyz="10 1 -5" distance="12" energy="1.5" color="255 200 100"/>'
                '<library name="torch_lib" xyz="20 0 0" hpr="0 0 0" scale="1 1 1"/>'
                "</scene>",
                encoding="utf-8",
            )
            lights = parse_scene_lights(scene, root)
            self.assertEqual(len(lights), 2)
            # Direct light: STK (10, 1, -5) -> Roblox (10, 1, 5)
            self.assertEqual(lights[0]["pos"], [10.0, 1.0, 5.0])
            # Library light: STK (20+0, 0+2, 0+1) -> Roblox (20, 2, -1)
            self.assertEqual(lights[1]["pos"], [20.0, 2.0, -1.0])

    def test_extract_kart_headlights_filters_taillights(self) -> None:
        from tools.stk2rbx.kart_emit import extract_kart_headlights

        with tempfile.TemporaryDirectory() as td:
            kx = Path(td) / "kart.xml"
            kx.write_text(
                '<kart name="Test" version="3">'
                "<headlights>"
                '<object position="-0.2 0.3 0.7" radius="5.0" energy="1.5" outer-cone="0.785" type="spot"/>'
                '<object position="0 0 0" type="mesh" model="tail_light.spm"/>'
                "</headlights>"
                "</kart>",
                encoding="utf-8",
            )
            lamps = extract_kart_headlights(kx)
            self.assertEqual(len(lamps), 1)
            self.assertEqual(lamps[0]["pos"], [-0.2, 0.3, -0.7])
            self.assertAlmostEqual(lamps[0]["outerConeDeg"], 45.0, places=1)

    def test_temple_and_hole_drop_profiles_and_flooding_gate(self) -> None:
        from tools.stk2rbx.track_profiles import get_profile
        from tools.stk2rbx.track_scene import _skip_for_forward_track

        temple = get_profile("temple")
        self.assertEqual(temple.music_override, "hacienda")
        self.assertIn("transparence2.png", temple.invisible_textures)
        self.assertEqual(temple.texture_aliases["stktex_generic_wooda.png"], "wood_substitute_cc0.png")

        hole_drop = get_profile("hole_drop")
        self.assertTrue(hole_drop.export_scene_lights)
        self.assertTrue(hole_drop.headlights)
        self.assertIsNotNone(hole_drop.ambient_override)

        flood_el = ET.fromstring('<object id="waterdeath" if="hasFlooding" />')
        no_flood_el = ET.fromstring('<object id="sign1_no_flood" if="hasNoFlooding" />')
        self.assertTrue(_skip_for_forward_track(flood_el))
        self.assertFalse(_skip_for_forward_track(no_flood_el))

    def test_hole_drop_goal_openings_have_no_convex_hull_bridge(self) -> None:
        """No hole_drop collision chunk convex hull may bridge across the 4 goal pit openings."""
        import math
        from tools.stk2rbx.track_emit import build_track_collision_chunks
        from tools.stk2rbx.track_profiles import get_profile

        track_dir = Path(__file__).resolve().parents[3] / "stk-assets" / "tracks" / "hole_drop"
        assets_root = track_dir.parents[1]
        if not track_dir.is_dir():
            self.skipTest("stk-assets/tracks/hole_drop not present")

        def convex_hull_2d(pts: list[tuple[float, float]]) -> list[tuple[float, float]]:
            pts = sorted({(round(x, 4), round(z, 4)) for x, z in pts})
            if len(pts) <= 2:
                return pts
            def cross(o: tuple[float, float], a: tuple[float, float], b: tuple[float, float]) -> float:
                return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])
            lower: list[tuple[float, float]] = []
            for p in pts:
                while len(lower) >= 2 and cross(lower[-2], lower[-1], p) <= 0:
                    lower.pop()
                lower.append(p)
            upper: list[tuple[float, float]] = []
            for p in reversed(pts):
                while len(upper) >= 2 and cross(upper[-2], upper[-1], p) <= 0:
                    upper.pop()
                upper.append(p)
            return lower[:-1] + upper[:-1]

        def pt_in_convex(x: float, z: float, hull: list[tuple[float, float]]) -> bool:
            if len(hull) < 3:
                return False
            for i in range(len(hull)):
                a, b = hull[i], hull[(i + 1) % len(hull)]
                if (b[0] - a[0]) * (z - a[1]) - (b[1] - a[1]) * (x - a[0]) < -1e-6:
                    return False
            return True

        chunks = build_track_collision_chunks(track_dir, get_profile("hole_drop"), assets_root)
        holes_rbx = [(-11.33, -47.73), (11.33, -47.73), (-11.33, 47.73), (11.33, 47.73)]
        intrusions: list[tuple[str, float, tuple[float, float]]] = []
        for ch in chunks:
            cx, cy, cz = ch["center"]
            vs = ch["verts"]
            ys = [cy + vs[i + 1] for i in range(0, len(vs), 3)]
            if max(ys) < -4.8 or min(ys) > 2.0:
                continue
            pts2d = [(cx + vs[i], cz + vs[i + 2]) for i in range(0, len(vs), 3)]
            xs = [p[0] for p in pts2d]
            zs = [p[1] for p in pts2d]
            hull = convex_hull_2d(pts2d)
            for hx, hz in holes_rbx:
                if max(xs) < hx - 5.5 or min(xs) > hx + 5.5 or max(zs) < hz - 5.5 or min(zs) > hz + 5.5:
                    continue
                for ix in range(-10, 11):
                    for iz in range(-10, 11):
                        r = math.hypot(ix * 0.5, iz * 0.5)
                        if r <= 5.4 and pt_in_convex(hx + ix * 0.5, hz + iz * 0.5, hull):
                            intrusions.append((ch["material"], round(r, 2), (hx, hz)))
                            break
        self.assertEqual(intrusions, [], f"Convex hull bridged hole opening: {intrusions[:5]}")

    def test_lasdunassoccer_and_oasis_profiles_and_goal_mouths(self) -> None:
        from tools.stk2rbx.track_emit import build_track_collision_chunks
        from tools.stk2rbx.track_profiles import get_profile

        lasdunas = get_profile("lasdunassoccer")
        self.assertEqual(lasdunas.texture_aliases["stkflag_lasdunasarena_a.png"], "stkflag_lasDunasArena_a_sanitized.png")
        self.assertEqual(lasdunas.texture_aliases["stktex_beachball_a.png"], "beachball_substitute_cc0.png")
        self.assertTrue(lasdunas.export_scene_lights)
        self.assertTrue(lasdunas.headlights)
        self.assertIsNotNone(lasdunas.ambient_override)

        oasis = get_profile("oasis")
        self.assertTrue(oasis.chunk_rules.split_concave_bands)
        track_dir = Path(__file__).resolve().parents[3] / "stk-assets" / "tracks" / "oasis"
        assets_root = track_dir.parents[1]
        if not track_dir.is_dir():
            self.skipTest("stk-assets/tracks/oasis not present")

        def convex_hull_2d(pts: list[tuple[float, float]]) -> list[tuple[float, float]]:
            pts = sorted({(round(x, 4), round(z, 4)) for x, z in pts})
            if len(pts) <= 2:
                return pts
            def cross(o: tuple[float, float], a: tuple[float, float], b: tuple[float, float]) -> float:
                return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])
            lower: list[tuple[float, float]] = []
            for p in pts:
                while len(lower) >= 2 and cross(lower[-2], lower[-1], p) <= 0:
                    lower.pop()
                lower.append(p)
            upper: list[tuple[float, float]] = []
            for p in reversed(pts):
                while len(upper) >= 2 and cross(upper[-2], upper[-1], p) <= 0:
                    upper.pop()
                upper.append(p)
            return lower[:-1] + upper[:-1]

        def pt_in_convex(x: float, z: float, hull: list[tuple[float, float]]) -> bool:
            if len(hull) < 3:
                return False
            for i in range(len(hull)):
                a, b = hull[i], hull[(i + 1) % len(hull)]
                if (b[0] - a[0]) * (z - a[1]) - (b[1] - a[1]) * (x - a[0]) < -1e-6:
                    return False
            return True

        chunks = build_track_collision_chunks(track_dir, oasis, assets_root)
        goal_probes = [(0.0, -83.14), (0.0, -85.0), (-5.0, -85.0), (0.0, 83.14), (0.0, 85.0)]
        intrusions: list[tuple[str, tuple[float, float]]] = []
        for ch in chunks:
            cx, cy, cz = ch["center"]
            vs = ch["verts"]
            ys = [cy + vs[i + 1] for i in range(0, len(vs), 3)]
            if max(ys) < -0.5 or min(ys) > 3.0:
                continue
            hull = convex_hull_2d([(cx + vs[i], cz + vs[i + 2]) for i in range(0, len(vs), 3)])
            for gx, gz in goal_probes:
                if pt_in_convex(gx, gz, hull):
                    intrusions.append((ch["material"], (gx, gz)))
        self.assertEqual(intrusions, [], f"Convex hull bridged oasis goal mouth: {intrusions[:5]}")


class TestSkinnedItemPartAttributes(unittest.TestCase):
    """A skinned item part must tell the hydrator to load its Model asset, or the importer's Bones are lost."""

    @staticmethod
    def _entry() -> dict:
        def sub(name: str, skinned: int | None) -> dict:
            d = {
                "part_name": name,
                "glb_file": f"referee/{name}.glb",
                "texture_1": f"{name}.png",
                "vertex_count": 3,
                "triangle_count": 1,
                "size_studs": [1.0, 1.0, 1.0],
                "world_center_studs": [0.0, 0.0, 0.0],
            }
            if skinned is not None:
                d["skinned_joints"] = skinned
            return d

        return {"item_id": "referee", "spm_file": "thunderbird.spm", "xml_key": "referee", "subparts": [sub("Body", 30), sub("TrafficLight", None)]}

    def test_skinned_body_carries_hydrator_attributes(self) -> None:
        from tools.stk2rbx.item_emit import _build_item_model_json

        manifest = {
            "referee": {
                "parts": {
                    "Body": {"meshId": "rbxassetid://1", "textureId": "rbxassetid://2", "modelAssetId": "104788740020251"},
                    "TrafficLight": {"meshId": "rbxassetid://3", "textureId": "rbxassetid://4", "modelAssetId": "96667120546356"},
                }
            }
        }
        doc = _build_item_model_json(self._entry(), manifest, "18627")
        parts = {c["Name"]: c["Properties"]["Attributes"]["Attributes"] for c in doc["Children"]}
        body = parts["Body"]
        self.assertEqual(body["KartSkinned"], {"Bool": True})
        self.assertEqual(body["KartBoneCount"], {"Int32": 30})
        self.assertEqual(body["KartModelAssetId"], {"String": "104788740020251"})
        # The rigid traffic light keeps the CreateMeshPartAsync path.
        for key in ("KartSkinned", "KartBoneCount", "KartModelAssetId"):
            self.assertNotIn(key, parts["TrafficLight"])


if __name__ == "__main__":
    unittest.main()
