# SPDX-License-Identifier: GPL-3.0-or-later
"""Tests for skinned kart parts and their keyframe tables (kart_skin.py, kart_emit.write_glb_scene)."""

from __future__ import annotations

import json
import math
import struct
import tempfile
import unittest
from pathlib import Path
from typing import Any

from tools.stk2rbx import kart_skin as ks
from tools.stk2rbx.kart_anim import interpolated_poses, read_animation_frames
from tools.stk2rbx.kart_emit import (
    GlbNodeSpec,
    convert_kart,
    convert_submesh_to_rbx,
    parse_kart_xml,
    read_spm_mesh,
    write_glb_scene,
)
from tools.stk2rbx.spm_armature import JointPose, SpmArmature, read_spm_armatures

STK_KARTS = Path(r"C:\dev\stk-assets\karts")
STK_TUX = STK_KARTS / "tux"
NEEDS_TUX = unittest.skipUnless(STK_TUX.is_dir(), r"needs the STK 1.5 karts in C:\dev\stk-assets")


def read_glb(path: Path) -> tuple[dict[str, Any], bytes]:
    data = path.read_bytes()
    magic, version, total = struct.unpack_from("<III", data, 0)
    assert magic == 0x46546C67 and version == 2 and total == len(data)
    json_len, json_type = struct.unpack_from("<II", data, 12)
    assert json_type == 0x4E4F534A
    doc = json.loads(data[20 : 20 + json_len])
    bin_off = 20 + json_len
    bin_len, bin_type = struct.unpack_from("<II", data, bin_off)
    assert bin_type == 0x004E4942
    return doc, data[bin_off + 8 : bin_off + 8 + bin_len]


def accessor_rows(doc: dict[str, Any], blob: bytes, index: int) -> list[tuple[float, ...]]:
    acc = doc["accessors"][index]
    view = doc["bufferViews"][acc["bufferView"]]
    comps = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}[acc["type"]]
    fmt = {5121: "B", 5123: "H", 5125: "I", 5126: "f"}[acc["componentType"]]
    size = struct.calcsize(fmt)
    base = view.get("byteOffset", 0) + acc.get("byteOffset", 0)
    return [
        struct.unpack_from("<" + fmt * comps, blob, base + i * comps * size) for i in range(acc["count"])
    ]


class TestQuaternionAndMatrixHelpers(unittest.TestCase):
    def test_s_conjugation_preserves_determinant_and_orthonormality(self) -> None:
        # The kart export reflects z (S = diag(1, 1, -1)). A reflection of a proper rotation is a proper rotation again
        # (det(S R S) = det(R) = +1), which is why skinned joint frames never come out inside-out.
        q = ks.qnorm((0.3, -0.4, 0.2, 0.8))
        m = ks.quat_to_mat4(q, (0.1, 0.2, 0.3))
        self.assertAlmostEqual(ks.determinant3(m), 1.0, places=9)
        reflected = ks.stk_to_rbx_affine(m)
        self.assertAlmostEqual(ks.determinant3(reflected), 1.0, places=9)
        # and the conjugated matrix is the matrix of the converted quaternion
        want = ks.quat_to_mat4(ks.quat_to_rbx(q), ks.loc_to_rbx((0.1, 0.2, 0.3)))
        for i in range(3):
            for j in range(4):
                self.assertAlmostEqual(reflected[i][j], want[i][j], places=9)

    def test_polar_rotation_removes_scale(self) -> None:
        q = ks.qnorm((0.1, 0.5, -0.3, 0.7))
        m = ks.quat_to_mat4(q, (0, 0, 0))
        scaled = [[m[i][j] * (2.0, 0.5, 3.0)[j] for j in range(3)] + [0.0] for i in range(3)] + [[0, 0, 0, 1.0]]
        r = ks._polar_rotation(scaled)
        rq = ks._mat3_to_quat(r)
        # the polar factor of R * diag(s) is R only when s is a uniform scale; a non-uniform scale still yields a rotation
        self.assertAlmostEqual(abs(sum(a * b for a, b in zip(rq, ks.qnorm(rq)))), 1.0, places=9)
        det = (
            r[0][0] * (r[1][1] * r[2][2] - r[1][2] * r[2][1])
            - r[0][1] * (r[1][0] * r[2][2] - r[1][2] * r[2][0])
            + r[0][2] * (r[1][0] * r[2][1] - r[1][1] * r[2][0])
        )
        self.assertAlmostEqual(det, 1.0, places=9)
        uniform = [[m[i][j] * 2.0 for j in range(3)] + [0.0] for i in range(3)] + [[0, 0, 0, 1.0]]
        got = ks._mat3_to_quat(ks._polar_rotation(uniform))
        self.assertAlmostEqual(abs(sum(a * b for a, b in zip(got, q))), 1.0, places=9)

    def test_delta_pose_composes_back_to_the_animated_pose(self) -> None:
        rest = (ks.qnorm((0.2, 0.1, -0.3, 0.9)), (0.3, 0.4, -0.1))
        now = (ks.qnorm((-0.4, 0.3, 0.2, 0.8)), (0.35, 0.3, 0.0))
        dq, dt = ks.delta_pose(rest, now)
        # rest * d == now
        q = ks.qmul(rest[0], dq)
        rt = ks.qrotate(rest[0], dt)
        self.assertAlmostEqual(abs(sum(a * b for a, b in zip(ks.qnorm(q), now[0]))), 1.0, places=9)
        for i in range(3):
            self.assertAlmostEqual(rest[1][i] + rt[i], now[1][i], places=9)

    def test_ancestors_closure_adds_every_parent_chain(self) -> None:
        parents = [-1, 0, 1, 1, -1, 4]
        self.assertEqual(ks.ancestors_closure(parents, {3}), [0, 1, 3])
        self.assertEqual(ks.ancestors_closure(parents, {5}), [4, 5])
        self.assertEqual(ks.ancestors_closure(parents, {2, 5}), [0, 1, 2, 4, 5])


def _swap_rig(scale_at: dict[int, float], x_at: dict[int, float], frames: list[int], offset: int) -> SpmArmature:
    """A root + hand armature whose joints take `scale_at[frame]`, the hand also moving to `x_at[frame]`."""
    keys = [
        (
            f,
            [
                JointPose(loc=(0.0, 0.0, 0.0), rot=(0.0, 0.0, 0.0, 1.0), scale=(scale_at[f],) * 3),
                JointPose(loc=(x_at[f], 1.0, 0.0), rot=(0.0, 0.0, 0.0, 1.0), scale=(1.0, 1.0, 1.0)),
            ],
        )
        for f in frames
    ]
    return SpmArmature(joint_names=["Main", "Hand"], parents=[-1, 0], bind_frame=9, frames=keys, joint_offset=offset)


class TestScaleSwappedDriverCopies(unittest.TestCase):
    """bea_1: one driver copy per strip, shown by scale; bones cannot scale, so the first copy must play the others."""

    def rig(self) -> ks.KartRig:
        frames = {"left": 3, "straight": 9, "right": 15, "backpedal-left": 76, "backpedal": 78, "backpedal-right": 80}
        drive = _swap_rig({3: 0.2, 9: 0.2, 15: 0.2, 21: 0.0}, {3: 0.0, 9: 0.0, 15: 0.0, 21: 0.0}, [3, 9, 15, 21], 0)
        back = _swap_rig(
            {3: 0.002, 9: 0.002, 75: 0.002, 76: 0.2, 80: 0.2},
            {3: 0.0, 9: 0.0, 75: 0.0, 76: -2.0, 80: -2.0},
            [3, 9, 75, 76, 80],
            2,
        )
        return ks.KartRig(
            kart_id="swap",
            joints=ks.build_joint_table([drive, back]),
            skin=[],
            positions_stk=[],
            frames=frames,
            fps=25.0,
            submeshes={},
            moving_positions={},
        )

    def test_the_first_copy_takes_the_shown_copys_pose_instead_of_vanishing(self) -> None:
        rig = self.rig()
        self.assertEqual(ks.swap_twins(rig.joints), {0: [1]})
        table = ks.build_skeleton_table(rig, {"Driver": [0, 1, 2, 3]}, [], None)
        self.assertEqual(table.stats["hidden_joints"], [])
        self.assertTrue(set(table.tracks) <= {1, 2}, "the collapsed copy has no track of its own")
        rows = [table.tracks[2][i : i + 8] for i in range(0, len(table.tracks[2]), 8)]
        at = {int(r[0]): r for r in rows}
        for frame in (76, 80):
            # the hand reaches the reverse copy's place (2 m along -x, seen at the drive copy's size 0.2): no -300 studs
            self.assertAlmostEqual(at[frame][5], -2.0 * 0.2, places=4)
            self.assertAlmostEqual(at[frame][6], 0.0, places=4)

    def test_a_single_rig_is_left_alone(self) -> None:
        rig = self.rig()
        rig.joints = ks.build_joint_table(rig.joints.arms[:1])
        self.assertEqual(ks.swap_twins(rig.joints), {})


class TestSimplifyTrack(unittest.TestCase):
    def test_collinear_keys_are_dropped_and_corners_kept(self) -> None:
        rows = [[float(f), 0.0, 0.0, 0.0, 1.0, f * 0.1, 0.0, 0.0] for f in range(0, 11)]
        rows[5][5] += 0.2  # a corner
        out = ks.simplify_track(rows)
        frames = [r[0] for r in out]
        self.assertIn(0.0, frames)
        self.assertIn(10.0, frames)
        self.assertIn(5.0, frames)
        self.assertLess(len(out), len(rows))


@NEEDS_TUX
class TestFrameMarkers(unittest.TestCase):
    def test_tux_animation_markers_come_from_kart_xml(self) -> None:
        frames, fps = read_animation_frames(STK_TUX / "kart.xml")
        self.assertEqual(fps, 25.0)
        self.assertEqual((frames["left"], frames["straight"], frames["right"]), (0, 20, 40))
        self.assertEqual(frames["start-winning"], 60)
        self.assertEqual(frames["start-losing"], 340)

    def test_played_ranges_cover_steer_and_clips_only(self) -> None:
        frames, _ = read_animation_frames(STK_TUX / "kart.xml")
        ranges = ks.played_ranges(frames)
        self.assertIn((0, 40), ranges)
        self.assertTrue(any(lo == 60 and hi >= 320 for lo, hi in ranges), "win clip range")
        self.assertTrue(any(lo == 340 and hi >= 550 for lo, hi in ranges), "lose clip range")


@NEEDS_TUX
class TestTuxSkinnedExport(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = tempfile.TemporaryDirectory()
        cls.dir = Path(cls.tmp.name)
        cls.report = convert_kart(STK_TUX, cls.dir / "tux.rbxmx", cls.dir / "glb", revision="18627")
        cls.table: ks.SkeletonTable = cls.report["_skeleton_table"]

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    def test_rigged_parts_are_skinned_and_static_parts_are_not(self) -> None:
        by_name: dict[str, dict[str, Any]] = {}
        for p in self.report["parts"]:
            for sp in p.get("subparts") or [p]:
                by_name[sp.get("part_name") or p["node_name"]] = sp
        self.assertIn("skinned", by_name["Driver"])
        self.assertEqual(by_name["Driver"]["skinned"]["joints"], 14)
        self.assertIn("skinned", by_name["Body_Engine"])  # the steering wheel is skinned to the Steer bone
        for wheel in ("WheelFrontLeft", "WheelFrontRight", "WheelRearLeft", "WheelRearRight"):
            self.assertNotIn("skinned", by_name[wheel], f"{wheel} stays a static mesh")
        self.assertEqual(self.table.driver_parts, ["Driver"], "chassis parts never take the driver overlay")

    def test_glb_skin_buffers_are_valid(self) -> None:
        doc, blob = read_glb(self.dir / "glb" / "tux_driver.glb")
        self.assertEqual(len(doc["skins"]), 1)
        skin = doc["skins"][0]
        joints = skin["joints"]
        self.assertEqual(len(joints), 14)
        node_names = [doc["nodes"][j]["name"] for j in joints]
        self.assertEqual(len(set(node_names)), 14, "unique bone names")
        for j in joints:
            self.assertNotIn("scale", doc["nodes"][j], "no node carries a scale: Roblox bones cannot scale")

        prim = doc["meshes"][0]["primitives"][0]
        attrs = prim["attributes"]
        jrows = accessor_rows(doc, blob, attrs["JOINTS_0"])
        wrows = accessor_rows(doc, blob, attrs["WEIGHTS_0"])
        count = doc["accessors"][attrs["POSITION"]]["count"]
        self.assertEqual(len(jrows), count)
        self.assertEqual(len(wrows), count)
        for jr, wr in zip(jrows, wrows):
            self.assertAlmostEqual(sum(wr), 1.0, places=5, msg="WEIGHTS_0 is normalized")
            self.assertTrue(all(0 <= j < len(joints) for j in jr), "JOINTS_0 indexes the skin")
            self.assertTrue(all(w >= 0.0 for w in wr))
            for j, w in zip(jr, wr):
                if w == 0.0:
                    self.assertEqual(j, 0, "unused influences point at joint 0")

    def test_inverse_bind_matrices_invert_the_rest_world_and_keep_handedness(self) -> None:
        doc, blob = read_glb(self.dir / "glb" / "tux_driver.glb")
        skin = doc["skins"][0]
        ibm = accessor_rows(doc, blob, skin["inverseBindMatrices"])
        self.assertEqual(len(ibm), len(skin["joints"]))
        nodes = doc["nodes"]
        parent_of: dict[int, int] = {}
        for ni, node in enumerate(nodes):
            for c in node.get("children", []):
                parent_of[c] = ni

        def local(ni: int) -> ks.Mat4:
            node = nodes[ni]
            return ks.quat_to_mat4(tuple(node["rotation"]), tuple(node["translation"]))  # type: ignore[arg-type]

        def world(ni: int) -> ks.Mat4:
            m = local(ni)
            return m if ni not in parent_of else ks.mat_mul(world(parent_of[ni]), m)

        for joint_node, flat in zip(skin["joints"], ibm):
            inv = [[flat[col * 4 + row] for col in range(4)] for row in range(4)]  # column-major -> rows
            prod = ks.mat_mul(world(joint_node), inv)
            for i in range(4):
                for j in range(4):
                    self.assertAlmostEqual(prod[i][j], 1.0 if i == j else 0.0, places=5)
            self.assertAlmostEqual(ks.determinant3(inv), 1.0, places=5, msg="rigid, proper rotation (det +1)")

    def test_rest_joint_poses_reproduce_the_stk_bind_world_after_the_z_reflection(self) -> None:
        spec = parse_kart_xml(STK_TUX / "kart.xml")
        arms = read_spm_armatures(STK_TUX / spec.model_file)
        joints = ks.build_joint_table(arms)
        doc, _ = read_glb(self.dir / "glb" / "tux_driver.glb")
        skin = doc["skins"][0]
        names = {doc["nodes"][j]["name"]: j for j in skin["joints"]}
        parent_of: dict[int, int] = {}
        for ni, node in enumerate(doc["nodes"]):
            for c in node.get("children", []):
                parent_of[c] = ni

        def world(ni: int) -> ks.Mat4:
            node = doc["nodes"][ni]
            m = ks.quat_to_mat4(tuple(node["rotation"]), tuple(node["translation"]))  # type: ignore[arg-type]
            return m if ni not in parent_of else ks.mat_mul(world(parent_of[ni]), m)

        for g, name in enumerate(joints.names):
            if name not in names:
                continue
            w = joints.bind_world[g]
            want = ks.quat_to_mat4(ks.quat_to_rbx(w.rot), ks.loc_to_rbx(w.loc))
            got = world(names[name])
            for i in range(4):
                for j in range(4):
                    self.assertAlmostEqual(got[i][j], want[i][j], places=4, msg=f"{name}[{i}][{j}]")

    def test_keyframe_deltas_rebuild_the_stk_skeleton_at_steer_and_win_frames(self) -> None:
        spec = parse_kart_xml(STK_TUX / "kart.xml")
        arms = read_spm_armatures(STK_TUX / spec.model_file)
        joints = ks.build_joint_table(arms)
        table = self.table
        frames, _ = read_animation_frames(STK_TUX / "kart.xml")
        idx_of = {name: i + 1 for i, name in enumerate(table.joint_names)}

        def track_at(track: list[float], frame: float) -> tuple[ks.Quat, ks.Vec3]:
            rows = [track[i : i + 8] for i in range(0, len(track), 8)]
            if frame <= rows[0][0]:
                return tuple(rows[0][1:5]), tuple(rows[0][5:8])  # type: ignore[return-value]
            if frame >= rows[-1][0]:
                return tuple(rows[-1][1:5]), tuple(rows[-1][5:8])  # type: ignore[return-value]
            for a, b in zip(rows, rows[1:]):
                if a[0] <= frame <= b[0]:
                    q, t = ks._lerp_key(a, b, (frame - a[0]) / (b[0] - a[0]))
                    return q, t
            raise AssertionError("frame outside the track")

        for frame_name in ("left", "right", "start-winning-loop", "start-losing-loop"):
            frame = float(frames[frame_name])
            worlds = ks.rigid_worlds(arms[0], interpolated_poses(arms[0], frame))
            rbx_world: dict[int, ks.Pose] = {}  # type: ignore[name-defined]

            def resolve(g: int) -> tuple[ks.Quat, ks.Vec3]:
                if g in rbx_world:
                    return rbx_world[g]  # type: ignore[return-value]
                name = joints.names[g]
                j = idx_of[name]
                rq, rt = table.joint_rest[j - 1]
                if j in table.tracks:
                    dq, dt = track_at(table.tracks[j], frame)
                else:
                    dq, dt = (0.0, 0.0, 0.0, 1.0), (0.0, 0.0, 0.0)
                lq = ks.qnorm(ks.qmul(rq, dq))
                rot_t = ks.qrotate(rq, dt)
                lt = (rt[0] + rot_t[0], rt[1] + rot_t[1], rt[2] + rot_t[2])
                p = joints.parents[g]
                if p < 0:
                    out = (lq, lt)
                else:
                    pq, pt = resolve(p)
                    pr = ks.qrotate(pq, lt)
                    out = (ks.qnorm(ks.qmul(pq, lq)), (pt[0] + pr[0], pt[1] + pr[1], pt[2] + pr[2]))
                rbx_world[g] = out  # type: ignore[assignment]
                return out

            for g, name in enumerate(joints.names):
                if name not in idx_of:
                    continue
                q, t = resolve(g)
                want_t = ks.loc_to_rbx(worlds[g].loc)
                want_q = ks.quat_to_rbx(worlds[g].rot)
                for i in range(3):
                    self.assertAlmostEqual(t[i], want_t[i], delta=2e-3, msg=f"{frame_name} {name} position")
                self.assertGreater(abs(sum(a * b for a, b in zip(q, want_q))), 1 - 1e-3, f"{frame_name} {name} rotation")

    def test_static_joints_have_no_track_and_tracks_are_sparse(self) -> None:
        self.assertLess(len(self.table.tracks), len(self.table.joint_names) + 1)
        for j, flat in self.table.tracks.items():
            self.assertEqual(len(flat) % 8, 0)
            self.assertGreaterEqual(len(flat), 16, "an animated joint needs at least two keys")
            frames = flat[0::8]
            self.assertEqual(frames, sorted(frames))
        self.assertLess(self.table.stats["keys"], self.table.stats["raw_keys"], "simplification removed keys")

    def test_compact_chunks_round_trip_to_valid_json_within_the_attribute_limit(self) -> None:
        chunks = ks.compact_skeleton_chunks(self.table)
        self.assertTrue(chunks)
        for c in chunks:
            self.assertLessEqual(len(c), ks.CHUNK_CHARS)
        doc = json.loads("".join(chunks))
        self.assertEqual(set(doc), {"fps", "frames", "joints", "parts", "tracks", "driver"})
        self.assertEqual(len(doc["joints"]), len(self.table.joint_names))
        self.assertIn("Driver", doc["parts"])

    def test_luau_module_lists_every_joint_part_and_track(self) -> None:
        out = self.dir / "tux.lua"
        ks.emit_skeleton_luau("tux", self.table, out)
        text = out.read_text(encoding="utf-8")
        self.assertTrue("-- stylua: ignore start" in text and "-- stylua: ignore end" in text, "paired stylua markers")
        self.assertTrue("-- AUTO-GENERATED" in text, "generated header")
        for name in self.table.joint_names:
            self.assertTrue(f'"{name}"' in text, f"joint {name} listed")
        self.assertEqual(text.count("\t\t["), len(self.table.tracks) + len(self.table.parts))


class TestUnweightedVerticesStayStill(unittest.TestCase):
    def test_vertices_without_bones_bind_to_a_motionless_joint_not_the_first_one(self) -> None:
        from tools.stk2rbx.kart_skin import STATIC_JOINT_NAME, KartRig, SubmeshRig, build_part_skin, has_unweighted, local_skin_rows
        from tools.stk2rbx.kart_skin import JointTable, RigidWorld

        joints = JointTable(
            arms=[],
            names=["SteeringArm"],
            parents=[-1],
            arm_of=[0],
            local_of=[0],
            bind_world=[RigidWorld(rot=(0.0, 0.0, 0.0, 1.0), loc=(0.0, 1.0, 0.0), scale=1.0)],
        )
        none = ((-1, -1, -1, -1), (0.0, 0.0, 0.0, 0.0))  # liz.spm's hull vertices
        rig = KartRig(
            kart_id="t",
            joints=joints,
            skin=[((0, -1, -1, -1), (1.0, 0.0, 0.0, 0.0)), none],
            positions_stk=[(0.0, 0.0, 0.0)] * 2,
            frames={},
            fps=25.0,
            submeshes={0: SubmeshRig(index=0, vertex_start=0, vertex_count=2, moving=1, steer_weight=0.0)},
            moving_positions={},
        )
        self.assertTrue(has_unweighted(rig, [0]))
        skin = build_part_skin(rig, [0], static=True)
        self.assertEqual(skin.names, ["SteeringArm", STATIC_JOINT_NAME])
        rows = local_skin_rows(rig, 0, skin)
        self.assertEqual(rows[0][0][0], 0)
        self.assertEqual(rows[1], ((1, 0, 0, 0), (1.0, 0.0, 0.0, 0.0)))


class TestWriteSkinnedGlbGuards(unittest.TestCase):
    def test_skinned_part_needs_skin_rows(self) -> None:
        sub = convert_submesh_to_rbx(
            read_spm_mesh(STK_TUX / "tux.spm").submeshes[0]
        ) if STK_TUX.is_dir() else None
        if sub is None:
            self.skipTest("needs the STK 1.5 karts")
        skin = ks.GlbSkin(
            global_joints=[0], names=["Root"], parents=[-1], rest_loc=[(0.0, 0.0, 0.0)], rest_rot=[(0.0, 0.0, 0.0, 1.0)],
            ibm=[[[1.0 if i == j else 0.0 for j in range(4)] for i in range(4)]],
        )
        sub.skin_rows = None
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaises(ValueError):
                write_glb_scene([GlbNodeSpec("P", (0.0, 0.0, 0.0), [sub], skin=skin)], Path(tmp) / "p.glb", root_name="P")


class TestKartRenderTreatments(unittest.TestCase):
    """Pidgin feathers / window, Kiki's tablet, Puffy's glass and Wilber's headlight discs (kart_emit.kart_part_treatment)."""

    def _treat(self, kart: str, texture: str, source: str = ""):
        from tools.stk2rbx.kart_emit import kart_part_treatment
        from tools.stk2rbx.xml_parser import parse_materials_xml

        kdir = STK_KARTS / kart
        mats = parse_materials_xml(kdir / "materials.xml") if (kdir / "materials.xml").is_file() else []
        return kart_part_treatment(kart, kdir, texture, mats, source_texture=source)

    @NEEDS_TUX
    def test_pidgin_feathers_and_window_get_an_alpha_surface_appearance(self) -> None:
        feather = self._treat("pidgin", "stktex_aztekFeather_a.png")
        window = self._treat("pidgin", "pidginwindow.png")
        for t in (feather, window):
            self.assertIsNotNone(t)
            self.assertTrue(t["alpha_surface"])
            self.assertEqual(t["transparency"], 0.0)
        # the kart body's own alpha channel is a gloss mask, never a cut-out
        self.assertIsNone(self._treat("pidgin", "pidgin-kart.png"))
        self.assertIsNone(self._treat("pidgin", "pidgin.png"))

    @NEEDS_TUX
    def test_puffy_windows_are_semi_transparent_glass(self) -> None:
        for tex in ("window.png", "water-P.png"):
            t = self._treat("puffy", tex)
            self.assertIsNotNone(t, tex)
            self.assertFalse(t.get("alpha_surface"), "the PNG has no alpha to cut out")
            self.assertTrue(0.55 <= t["transparency"] <= 0.65, t)
        self.assertIsNone(self._treat("puffy", "puffy.png"), "the shell stays opaque")

    @NEEDS_TUX
    def test_kiki_tablet_is_hidden_outside_win_and_lose(self) -> None:
        t = self._treat("kiki", "PenTablet.png")
        self.assertEqual(t["transparency"], 1.0)
        self.assertEqual(t["show_modes"], ["win", "lose"])
        self.assertIsNone(self._treat("kiki", "kiki_kart.png"))

    @NEEDS_TUX
    def test_wilber_headlight_discs_are_hidden_for_good(self) -> None:
        t = self._treat("wilber", "cc0_headlight_lens.png", source="stk_headLight_a.png")
        self.assertEqual(t["transparency"], 1.0)
        self.assertNotIn("show_modes", t)
        self.assertIsNone(self._treat("wilber", "wilber_diffuse_2.png"))

    @NEEDS_TUX
    def test_other_karts_are_left_alone(self) -> None:
        self.assertIsNone(self._treat("tux", "tuxkart.png"))
        self.assertIsNone(self._treat("amanda", "cc0_headlight_lens.png", source="stk_headLight_a.png"))

    def test_rbxmx_serializes_surface_appearance_transparency_and_mode_attribute(self) -> None:
        from tools.stk2rbx.kart_emit import _make_mesh_part, emit_kart_rbxmx

        def part(name: str, treatment):
            return _make_mesh_part(
                name, "rbxassetid://1", "rbxassetid://987", [1, 1, 1], [0, 0, 0], [[1, 0, 0], [0, 1, 0], [0, 0, 1]],
                treatment=treatment,
            )

        doc = {
            "Properties": {},
            "Children": [
                part("Cut", {"transparency": 0.0, "alpha_surface": True}),
                part("Glass", {"transparency": 0.6}),
                part("Prop", {"transparency": 1.0, "show_modes": ["win", "lose"]}),
                part("Plain", None),
            ],
        }
        xml = emit_kart_rbxmx("probe", doc)
        self.assertEqual(xml.count('class="SurfaceAppearance"'), 1, "only the cut-out part")
        self.assertIn('<token name="AlphaMode">1</token>', xml)
        self.assertIn('<Content name="ColorMap"><url>rbxassetid://987</url></Content>', xml)
        self.assertIn('<bool name="DoubleSided">true</bool>', xml)
        self.assertIn('<float name="Transparency">0.6</float>', xml)
        self.assertIn('<float name="Transparency">1.0</float>', xml)
        self.assertEqual(xml.count('name="Transparency"'), 2, "opaque parts write no Transparency")
        self.assertIsNotNone(doc["Children"][2]["Properties"]["Attributes"])
        self.assertIn("ShowInModes", json.dumps(doc["Children"][2]["Properties"]["Attributes"]))
        self.assertNotIn("ShowInModes", json.dumps(doc["Children"][0]["Properties"]["Attributes"]))

    def test_committed_kart_templates_carry_the_treatments(self) -> None:
        root = Path(__file__).resolve().parents[2] / "assets" / "roblox" / "karts"
        text = {k: (root / f"{k}.rbxmx").read_text(encoding="utf-8") for k in ("pidgin", "puffy", "kiki", "wilber")}
        self.assertEqual(text["pidgin"].count('class="SurfaceAppearance"'), 2, "feathers + window")
        self.assertEqual(text["puffy"].count('name="Transparency">0.6<'), 2, "window + bubble water")
        self.assertEqual(text["kiki"].count('name="Transparency">1.0<'), 2, "ChassisRoot + the tablet")
        self.assertEqual(text["wilber"].count('name="Transparency">1.0<'), 2, "ChassisRoot + the headlight discs")
        self.assertEqual(text["kiki"].count("SurfaceAppearance"), 0)
        tux = (root / "tux.rbxmx").read_text(encoding="utf-8")
        self.assertEqual(tux.count("SurfaceAppearance"), 0, "untreated karts are byte-for-byte unaffected")


class TestStaticThinParts(unittest.TestCase):
    """Pidgin's feather fan drew ~1.1 studs above the kart when skinned (kart_emit.STATIC_THIN_PARTS)."""

    @unittest.skipUnless((STK_KARTS / "pidgin").is_dir(), r"needs the STK 1.5 karts in C:\dev\stk-assets")
    def test_pidgin_feather_is_a_plain_mesh_while_the_driver_stays_skinned(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            rep = convert_kart(STK_KARTS / "pidgin", Path(td) / "pidgin.rbxmx", Path(td) / "glb", revision="18627")
        parts = {sp["part_name"]: sp for p in rep["parts"] for sp in (p.get("subparts") or [])}
        feather = next(sp for sp in parts.values() if sp["texture_1"].lower() == "stktex_aztekfeather_a.png")
        self.assertNotIn("skinned", feather, "no Bones on the thin feather fan")
        self.assertTrue(any("skinned" in sp for sp in parts.values()), "the driver and body keep their Bones")
        skeleton_parts = rep["skeleton"]["parts"]
        self.assertNotIn(feather["part_name"], skeleton_parts)

    def test_committed_pidgin_manifest_uses_a_static_feather_mesh(self) -> None:
        root = Path(__file__).resolve().parents[2]
        doc = json.loads((root / "assets" / "karts" / "pidgin" / "roblox_assets.json").read_text(encoding="utf-8"))
        feather = next(m for m in doc["parts"].values() if m["material"].lower() == "stktex_aztekfeather_a.png")
        self.assertIs(feather.get("skinned"), False)
        self.assertTrue(feather["meshId"].startswith("rbxassetid://"), "resolved to a mesh id")
        self.assertNotIn("boneCount", feather)
        driver = doc["parts"]["Body_2"]
        self.assertIs(driver.get("skinned"), True, "the animated driver is untouched")
        skel = (root / "src" / "shared" / "kart" / "skeleton" / "pidgin.lua").read_text(encoding="utf-8")
        self.assertNotIn('["Body_4"]', skel)


class MergedDriverSkin(unittest.TestCase):
    """Kiki: a speed-weighted tail shares the body texture, so it joins the driver part without a rig of its own."""

    def test_the_unrigged_submesh_is_static_and_the_part_is_one_primitive(self) -> None:
        from tools.stk2rbx.kart_emit import RbxSubmeshGeom
        from tools.stk2rbx.mesh_split import merge_by_texture

        def sub(tex: str, rows: list) -> RbxSubmeshGeom:
            pts = [(0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (0.0, 1.0, 0.0)]
            return RbxSubmeshGeom(tex, "", pts, [(0.0, 0.0, 1.0)] * 3, [(0.0, 0.0)] * 3, [0, 1, 2], (0, 0, 0), (1, 1, 0), rows)

        skin = ks.GlbSkin(global_joints=[4, ks.STATIC_JOINT], names=["Head", "Static"], parents=[-1, -1], rest_loc=[(0, 0, 0)] * 2, rest_rot=[(0, 0, 0, 1)] * 2, ibm=[None, None])
        tail = ks.static_skin_rows(skin, 3)
        self.assertEqual(tail, [((1, 0, 0, 0), (1.0, 0.0, 0.0, 0.0))] * 3)
        merged = merge_by_texture([sub("body.png", [((0, 0, 0, 0), (1.0, 0.0, 0.0, 0.0))] * 3), sub("body.png", tail)])
        self.assertEqual(len(merged), 1, "the importer makes one MeshPart per primitive")
        self.assertEqual(len(merged[0].skin_rows), 6)
        self.assertEqual(merged[0].indices_rbx, [0, 1, 2, 3, 4, 5])

    def test_committed_kiki_skeleton_moves_the_face_with_the_eyes(self) -> None:
        text = (Path(__file__).resolve().parents[2] / "src/shared/kart/skeleton/kiki.lua").read_text(encoding="utf-8")
        head = next(i for i, line in enumerate(text.split("joints = {")[1].splitlines()[1:], 1) if '"Head"' in line)
        driver = text.split('["Driver"] = {')[1].split("}")[0]
        self.assertIn(head, [int(n) for n in driver.split(",")])

    def test_multi_armature_skin_offset_uses_joints_used_not_joint_total(self) -> None:
        import struct
        from tools.stk2rbx.kart_anim import SkinSampler
        from tools.stk2rbx.kart_skin import analyze_rig
        from tools.stk2rbx.spm_armature import read_spm_armatures

        def pack_lrs(loc: tuple[float, float, float], rot: tuple[float, float, float, float], scale: tuple[float, float, float]) -> bytes:
            return struct.pack("<10f", *loc, *rot, *scale)

        # Build a minimal 2-armature SPMA mesh:
        #   Arm 0: joints_used=1, joint_total=2 (bind scale 0.6), frames 0 and 10
        #   Arm 1: joints_used=1, joint_total=1 (bind scale 1.0), frames 0 and 10 (moves in clip)
        #   10 vertices on submesh 0 bound to skin index 1 (= Arm 1 joint 0, NOT Arm 0's unused joint 1)
        buf = bytearray()
        buf += b"SP" + bytes([(1 << 3) | 1, 0])  # SPMA v1, flags=0
        buf += struct.pack("<6f", -1.0, -1.0, -1.0, 1.0, 1.0, 1.0)
        buf += struct.pack("<H", 1) + bytes([5]) + b"a.png" + bytes([0])
        buf += struct.pack("<HH", 1, 1)  # 1 sector, 1 submesh
        vc, ic = 10, 3
        buf += struct.pack("<IIH", vc, ic, 0)
        for v in range(vc):
            buf += struct.pack("<3f", float(v) * 0.1, 0.0, 0.0)
            buf += struct.pack("<ee", 0.0, 0.0)
            buf += struct.pack("<4h", 1, -1, -1, -1)
            buf += struct.pack("<4e", 1.0, 0.0, 0.0, 0.0)
        buf += bytes([0, 1, 2])
        # Armature header: 2 armatures, bind_frame=10
        buf += struct.pack("<BH", 2, 10)
        # Arm 0: used=1, total=2
        buf += struct.pack("<HH", 1, 2)
        for n in (b"Arm0Used", b"Arm0Unused"):
            buf += bytes([len(n)]) + n
        buf += pack_lrs((0, 0, 0), (0, 0, 0, 1), (0.6, 0.6, 0.6)) * 2
        buf += struct.pack("<2h", -1, -1)
        buf += struct.pack("<H", 2)
        buf += struct.pack("<H", 0) + pack_lrs((0, 0, 0), (0, 0, 0, 1), (0.6, 0.6, 0.6)) * 2
        buf += struct.pack("<H", 10) + pack_lrs((0, 0, 0), (0, 0, 0, 1), (0.6, 0.6, 0.6)) * 2
        # Arm 1: used=1, total=1
        buf += struct.pack("<HH", 1, 1)
        buf += bytes([len(b"Arm1Joint")]) + b"Arm1Joint"
        buf += pack_lrs((0, 0, 0), (0, 0, 0, 1), (1, 1, 1))
        buf += struct.pack("<h", -1)
        buf += struct.pack("<H", 2)
        buf += struct.pack("<H", 0) + pack_lrs((0.2, 0.0, 0.0), (0, 0, 0, 1), (1, 1, 1))
        buf += struct.pack("<H", 10) + pack_lrs((0.0, 0.0, 0.0), (0, 0, 0, 1), (1, 1, 1))

        with tempfile.TemporaryDirectory() as tmp:
            kdir = Path(tmp)
            spm = kdir / "test.spm"
            spm.write_bytes(bytes(buf))
            (kdir / "kart.xml").write_text(
                '<kart name="T" version="3" model-file="test.spm"><animations left="0" straight="10" right="10"/></kart>',
                encoding="utf-8",
            )
            arms = read_spm_armatures(spm)
            self.assertEqual((arms[0].joint_offset, arms[0].used_count), (0, 1))
            self.assertEqual((arms[1].joint_offset, arms[1].used_count), (1, 1))
            sampler = SkinSampler(arms)
            mats_bind = sampler.skin_matrices(10)
            p_bind = sampler.skin_vertex(mats_bind, (0.5, 0.0, 0.0), (0, -1, -1, -1), (1.0, 0.0, 0.0, 0.0))
            self.assertAlmostEqual(p_bind[0], 0.5, places=5)
            rig = analyze_rig(kdir, "test.spm", "t", [vc], ["a.png"])
            self.assertIsNotNone(rig)
            assert rig is not None
            self.assertTrue(rig.submeshes[0].rigged)
            self.assertEqual([rig.joints.names[j] for j in rig.submeshes[0].used_joints], ["Arm1Joint"])


if __name__ == "__main__":
    unittest.main()
