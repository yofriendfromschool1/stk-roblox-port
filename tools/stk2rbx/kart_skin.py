# SPDX-License-Identifier: GPL-3.0-or-later
"""Skinned kart parts: real Roblox `Bone` rigs plus the keyframe tables that drive them.

Upstream citations (STK 1.5 rev 18627):
- `src/graphics/sp_mesh_loader.cpp:L405-L418, L698-L766` (per-vertex joint indices / weights, armature block)
- `lib/graphics_engine/include/ge_animation.hpp:L51-L58, L193-L260` (LocRotScale, keyframe interpolation, FK)
- `src/graphics/sp/sp_mesh.cpp:L148-L166` (inverse bind matrices are `inverse(W_j(bind_frame))`)
- `src/karts/kart_model.cpp:L156-L195, L1081-L1210, L1380-L1405` (`<animations>` frame markers, clips, steer frame)

A part is exported with a skeleton only when its vertices actually move in one of the played clips; every other part
stays the static mesh it always was (nothing is re-uploaded for it). The skeleton of a part is the set of joints its
vertices use plus their ancestors, so a chain of `Bone.Transform` values always reaches the part root.

Runtime math (src/shared/kart/KartSkeletonMath.lua): for joint `i` with parent-relative bind pose `n_i` and animated pose
`n'_i`, the Roblox transform is `Q_i^-1 * (n_i^-1 * n'_i) * Q_i` where `Q_i` is the fixed per-bone rotation Roblox's
importer applies to re-orient the bone frame (-Z along the bone). This module stores `d_i = n_i^-1 * n'_i` in Roblox
space (`S = diag(1, 1, -1)` conjugation), so the runtime never needs forward kinematics.
"""

from __future__ import annotations

import json
import math
import struct
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Optional

from .kart_anim import SkinSampler, _world_matrices, clip_frame_ranges, interpolated_poses, read_animation_frames
from .spm_armature import JointPose, Mat4, SpmArmature, mat_mul, read_spm_armatures, rigid_inverse

Vec3 = tuple[float, float, float]
Quat = tuple[float, float, float, float]
SkinRow = tuple[tuple[int, ...], tuple[float, ...]]

MOVING_DISTANCE_M = 0.015  # a vertex "moves" when any played pose displaces it by more than 1.5 cm
MIN_MOVING_VERTICES = 8  # a submesh is rigged when at least this many of its vertices move
DRIVER_MOVING_FRACTION = 0.30  # submeshes above this share overlay (lean / boost / look-back) as one driver group
STEER_BONE_TOKENS = ("steer", "volant", "wheel")
# Joints that belong to the kart body rather than the driver; a submesh weighted mostly on them never gets the
# driver lean / boost / look-back overlay (the root joint of a kart also moves in the win / jump clips).
CHASSIS_BONE_TOKENS = ("car", "kart", "main", "hc.", "engine", "root") + STEER_BONE_TOKENS
MIN_INFLUENCE = 0.02  # weights below this are dropped (the importer discards bones that only carry noise)
QUANT_DIGITS = 5
STATIC_EPS = 1e-5
SIMPLIFY_ROT = 0.01  # radians; keys are dropped when interpolation stays within this and SIMPLIFY_POS
SIMPLIFY_POS = 0.004  # studs
CHUNK_CHARS = 15000  # Roblox string attributes are limited to 16384 characters
MAX_CHUNKS = 24  # 360 KB: xochita (113 moving joints) keeps every second key, all other karts every key
# A vertex with no bone influence stays in the bind pose upstream. glTF needs a weight on every skinned vertex, so
# such vertices bind to this extra motionless root joint, never to one of the part's animated joints.
STATIC_JOINT = -1
STATIC_JOINT_NAME = "OpenKartStatic"


# ---------------------------------------------------------------------------------------------------------
# Small quaternion helpers (x, y, z, w). STK stores LocRotScale rotations with the standard R(q) convention.
# ---------------------------------------------------------------------------------------------------------


def qmul(a: Quat, b: Quat) -> Quat:
    ax, ay, az, aw = a
    bx, by, bz, bw = b
    return (
        aw * bx + ax * bw + ay * bz - az * by,
        aw * by - ax * bz + ay * bw + az * bx,
        aw * bz + ax * by - ay * bx + az * bw,
        aw * bw - ax * bx - ay * by - az * bz,
    )


def qnorm(q: Quat) -> Quat:
    n = math.sqrt(sum(c * c for c in q)) or 1.0
    return (q[0] / n, q[1] / n, q[2] / n, q[3] / n)


def qconj(q: Quat) -> Quat:
    return (-q[0], -q[1], -q[2], q[3])


def qrotate(q: Quat, v: Vec3) -> Vec3:
    x, y, z, w = q
    vx, vy, vz = v
    # v' = v + 2w(q x v) + 2 q x (q x v)
    cx, cy, cz = y * vz - z * vy, z * vx - x * vz, x * vy - y * vx
    dx, dy, dz = y * cz - z * cy, z * cx - x * cz, x * cy - y * cx
    return (vx + 2 * (w * cx + dx), vy + 2 * (w * cy + dy), vz + 2 * (w * cz + dz))


def quat_to_rbx(q: Quat) -> Quat:
    """Quaternion of `S R S` for `S = diag(1, 1, -1)`: (x, y, z, w) -> (-x, -y, z, w)."""
    x, y, z, w = qnorm(q)
    return (-x, -y, z, w)


def loc_to_rbx(v: Vec3, studs_per_meter: float = 1.0) -> Vec3:
    return (v[0] * studs_per_meter, v[1] * studs_per_meter, -v[2] * studs_per_meter)


def stk_to_rbx_affine(m: Mat4, studs_per_meter: float = 1.0) -> Mat4:
    s = (1.0, 1.0, -1.0, 1.0)
    out = [[s[i] * m[i][j] * s[j] for j in range(4)] for i in range(4)]
    for i in range(3):
        out[i][3] *= studs_per_meter
    return out


def general_inverse(m: Mat4) -> Mat4:
    """Inverse of an affine matrix whose linear part may be scaled."""
    a, b, c = m[0][0], m[0][1], m[0][2]
    d, e, f = m[1][0], m[1][1], m[1][2]
    g, h, i = m[2][0], m[2][1], m[2][2]
    c00, c01, c02 = e * i - f * h, f * g - d * i, d * h - e * g
    det = a * c00 + b * c01 + c * c02
    if abs(det) < 1e-12:
        raise ValueError("singular joint matrix")
    inv = 1.0 / det
    r = [
        [c00 * inv, (c * h - b * i) * inv, (b * f - c * e) * inv],
        [c01 * inv, (a * i - c * g) * inv, (c * d - a * f) * inv],
        [c02 * inv, (b * g - a * h) * inv, (a * e - b * d) * inv],
    ]
    t = (m[0][3], m[1][3], m[2][3])
    return [
        r[0] + [-(r[0][0] * t[0] + r[0][1] * t[1] + r[0][2] * t[2])],
        r[1] + [-(r[1][0] * t[0] + r[1][1] * t[1] + r[1][2] * t[2])],
        r[2] + [-(r[2][0] * t[0] + r[2][1] * t[1] + r[2][2] * t[2])],
        [0.0, 0.0, 0.0, 1.0],
    ]


def determinant3(m: Mat4) -> float:
    return (
        m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1])
        - m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0])
        + m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0])
    )


# ---------------------------------------------------------------------------------------------------------
# Mesh-wide joint table (joints of every armature are numbered consecutively, sp_mesh_loader.cpp:L296-L300).
# ---------------------------------------------------------------------------------------------------------


@dataclass
class JointTable:
    arms: list[SpmArmature]
    names: list[str]
    parents: list[int]  # global parent index or -1
    arm_of: list[int]
    local_of: list[int]
    bind_world: list["RigidWorld"]  # rigid (rotation, translation) world pose at the armature's bind frame, STK axes
    skin_to_global: dict[int, int] = field(default_factory=dict)  # SPM vertex skin index -> JointTable global index

    @property
    def count(self) -> int:
        return len(self.names)

    def rest_relative(self, g: int) -> tuple[Quat, Vec3]:
        """Parent-relative rigid bind pose in STK axes."""
        p = self.parents[g]
        return _relative(self.bind_world[p] if p >= 0 else None, self.bind_world[g], False, False)


def build_joint_table(arms: list[SpmArmature]) -> JointTable:
    names: list[str] = []
    parents: list[int] = []
    arm_of: list[int] = []
    local_of: list[int] = []
    worlds: list[RigidWorld] = []
    skin_to_global: dict[int, int] = {}
    for ai, arm in enumerate(arms):
        table_base = len(names)
        bind = rigid_worlds(arm, interpolated_poses(arm, arm.bind_frame))
        for local, name in enumerate(arm.joint_names):
            names.append(name)
            p = arm.parents[local]
            parents.append(-1 if p < 0 else table_base + p)
            arm_of.append(ai)
            local_of.append(local)
            worlds.append(bind[local])
        for local in range(arm.used_count):
            skin_to_global[arm.joint_offset + local] = table_base + local
    seen: dict[str, int] = {}
    for i, n in enumerate(names):
        count = seen.get(n, 0)
        seen[n] = count + 1
        if count:
            names[i] = f"{n}~{count}"  # Roblox Bone names must be unique within a part's skeleton
    return JointTable(
        arms=arms,
        names=names,
        parents=parents,
        arm_of=arm_of,
        local_of=local_of,
        bind_world=worlds,
        skin_to_global=skin_to_global,
    )


def ancestors_closure(parents: list[int], used: set[int]) -> list[int]:
    keep: set[int] = set()
    for j in used:
        k = j
        while k >= 0 and k not in keep:
            keep.add(k)
            k = parents[k]
    return sorted(keep)


# ---------------------------------------------------------------------------------------------------------
# Rig analysis: which submeshes move, which of them form the "driver" overlay group.
# ---------------------------------------------------------------------------------------------------------


@dataclass
class SubmeshRig:
    index: int  # original SPM submesh index
    vertex_start: int
    vertex_count: int
    moving: int
    steer_weight: float
    chassis_weight: float = 0.0
    used_joints: set[int] = field(default_factory=set)

    @property
    def moving_fraction(self) -> float:
        return self.moving / self.vertex_count if self.vertex_count else 0.0

    @property
    def rigged(self) -> bool:
        return self.moving >= MIN_MOVING_VERTICES

    @property
    def is_driver(self) -> bool:
        return (
            self.rigged
            and self.moving_fraction >= DRIVER_MOVING_FRACTION
            and self.chassis_weight / max(self.vertex_count, 1) < 0.5
        )


@dataclass
class KartRig:
    kart_id: str
    joints: JointTable
    skin: list[SkinRow]
    positions_stk: list[Vec3]
    frames: dict[str, int]
    fps: float
    submeshes: dict[int, SubmeshRig]
    moving_positions: dict[int, list[Vec3]]  # original submesh index -> bind positions (Roblox axes) of moving vertices

    def part_joint_set(self, submesh_indices: list[int]) -> list[int]:
        used: set[int] = set()
        for si in submesh_indices:
            used |= self.submeshes[si].used_joints
        return ancestors_closure(self.joints.parents, used)


def played_ranges(frames: dict[str, int]) -> list[tuple[int, int]]:
    """Frame intervals the runtime can sample: steer strip, backpedal strip, win / lose / jump and kart selection clips."""
    ranges: list[tuple[int, int]] = []
    if all(k in frames for k in ("left", "straight", "right")):
        pts = [frames["left"], frames["straight"], frames["right"]]
        ranges.append((min(pts), max(pts)))
    back = [frames[k] for k in ("backpedal-left", "backpedal", "backpedal-right") if k in frames]
    if len(back) == 3:
        ranges.append((min(back), max(back)))
    if "left" in frames and "right" in frames:
        clips = clip_frame_ranges(frames)
        for name, (lo, hi) in clips.items():
            if name == "steer":
                continue
            kind_ends = {
                "win": ("end-winning", "end-winning-straight", "start-winning-loop"),
                "lose": ("end-losing", "end-losing-straight", "start-losing-loop"),
                "jump": ("end-jump", "start-jump-loop"),
            }[name]
            hi = max([hi] + [frames[k] for k in kind_ends if k in frames])
            ranges.append((lo, hi))
    # the kart selection screen loops this one (player_kart_widget.cpp:L212-L225)
    if frames.get("selection-start", -1) >= 0 and frames.get("selection-end", -1) > frames["selection-start"]:
        ranges.append((frames["selection-start"], frames["selection-end"]))
    return ranges


def analyze_rig(
    kart_dir: Path,
    model_file: str,
    kart_id: str,
    submesh_vertex_counts: list[int],
    submesh_texture_names: list[str],
) -> Optional[KartRig]:
    """Classify every submesh of the kart's SPMA mesh by how much of it moves in the played clips."""
    frames, fps = read_animation_frames(kart_dir / "kart.xml")
    if "left" not in frames or "right" not in frames or "straight" not in frames:
        return None
    arms = read_spm_armatures(kart_dir / model_file)
    skin = arms[0].vertex_skin
    pos = arms[0].vertex_positions
    if sum(submesh_vertex_counts) != len(skin) or len(pos) != len(skin):
        return None
    joints = build_joint_table(arms)
    sampler = SkinSampler(arms)
    g_skin: list[SkinRow] = [
        (tuple(joints.skin_to_global.get(j, -1) if w > 0.0 else -1 for j, w in zip(js, ws)), ws)
        for js, ws in skin
    ]

    probe: set[int] = set()
    for lo, hi in played_ranges(frames):
        probe.update(range(lo, hi + 1, 6))
        probe.add(hi)
    probe.update(v for k, v in frames.items() if v >= 0 and k != "speed")
    probe_frames = sorted(probe)
    mats = {f: sampler.skin_matrices(f) for f in probe_frames}

    rigs: dict[int, SubmeshRig] = {}
    moving_positions: dict[int, list[Vec3]] = {}
    offset = 0
    for index, count in enumerate(submesh_vertex_counts):
        moving = 0
        steer_weight = 0.0
        chassis_weight = 0.0
        used: set[int] = set()
        moved: list[Vec3] = []
        for v in range(offset, offset + count):
            raw_jidx, raw_weights = skin[v]
            jidx, weights = g_skin[v]
            for j, w in zip(jidx, weights):
                if w >= MIN_INFLUENCE:
                    used.add(j)
                    name = joints.names[j].lower() if 0 <= j < joints.count else ""
                    if any(tok in name for tok in STEER_BONE_TOKENS):
                        steer_weight += w
                    if any(tok in name for tok in CHASSIS_BONE_TOKENS):
                        chassis_weight += w
            posed = [sampler.skin_vertex(mats[f], pos[v], raw_jidx, raw_weights) for f in probe_frames]
            lo = [min(p[i] for p in posed) for i in range(3)]
            hi = [max(p[i] for p in posed) for i in range(3)]
            if math.dist(lo, hi) > MOVING_DISTANCE_M:
                moving += 1
                moved.append((pos[v][0], pos[v][1], -pos[v][2]))
        rigs[index] = SubmeshRig(
            index=index,
            vertex_start=offset,
            vertex_count=count,
            moving=moving,
            steer_weight=steer_weight,
            chassis_weight=chassis_weight,
            used_joints={j for j in used if 0 <= j < joints.count},
        )
        moving_positions[index] = moved
        offset += count
    return KartRig(
        kart_id=kart_id,
        joints=joints,
        skin=g_skin,
        positions_stk=pos,
        frames=frames,
        fps=fps,
        submeshes=rigs,
        moving_positions=moving_positions,
    )


# ---------------------------------------------------------------------------------------------------------
# glTF skin of one part.
# ---------------------------------------------------------------------------------------------------------


@dataclass
class GlbSkin:
    """Skeleton written into one part's `.glb` (pruned to the joints the part uses plus their ancestors).

    Every joint pose is rigid (no scale): the glTF never carries a node scale, so the importer has nothing to bake.
    """

    global_joints: list[int]  # position = local index
    names: list[str]
    parents: list[int]  # local parent index or -1
    rest_loc: list[Vec3]  # Roblox space, studs, parent-relative
    rest_rot: list[Quat]  # Roblox space
    ibm: list[Mat4]  # inverse(W_j(bind)) in Roblox space, W_j rigid

    @property
    def joint_count(self) -> int:
        return len(self.names)


def quat_to_mat4(q: Quat, t: Vec3) -> Mat4:
    x, y, z, w = qnorm(q)
    return [
        [1 - 2 * y * y - 2 * z * z, 2 * x * y - 2 * z * w, 2 * x * z + 2 * y * w, t[0]],
        [2 * x * y + 2 * z * w, 1 - 2 * x * x - 2 * z * z, 2 * y * z - 2 * x * w, t[1]],
        [2 * x * z - 2 * y * w, 2 * y * z + 2 * x * w, 1 - 2 * x * x - 2 * y * y, t[2]],
        [0.0, 0.0, 0.0, 1.0],
    ]


def rbx_world_matrix(w: "RigidWorld") -> Mat4:
    return quat_to_mat4(quat_to_rbx(w.rot), loc_to_rbx(w.loc))


def is_unweighted(rig: KartRig, vertex: int) -> bool:
    joints, weights = rig.skin[vertex]
    return not any(w > 0.0 and 0 <= j < rig.joints.count for j, w in zip(joints, weights))


def has_unweighted(rig: KartRig, submesh_indices: list[int]) -> bool:
    return any(
        is_unweighted(rig, v)
        for si in submesh_indices
        for v in range(rig.submeshes[si].vertex_start, rig.submeshes[si].vertex_start + rig.submeshes[si].vertex_count)
    )


def build_part_skin(rig: KartRig, joint_set: list[int], static: bool = False) -> GlbSkin:
    local_of = {g: i for i, g in enumerate(joint_set)}
    names, parents, locs, rots, ibm = [], [], [], [], []
    for g in joint_set:
        rq, rt = _rel_to_rbx(*rig.joints.rest_relative(g))
        names.append(rig.joints.names[g])
        p = rig.joints.parents[g]
        parents.append(local_of[p] if p >= 0 else -1)
        locs.append(rt)
        rots.append(rq)
        ibm.append(rigid_inverse(rbx_world_matrix(rig.joints.bind_world[g])))
    global_joints = list(joint_set)
    if static:
        identity = (0.0, 0.0, 0.0, 1.0)
        global_joints.append(STATIC_JOINT)
        names.append(STATIC_JOINT_NAME)
        parents.append(-1)
        locs.append((0.0, 0.0, 0.0))
        rots.append(identity)
        ibm.append(quat_to_mat4(identity, (0.0, 0.0, 0.0)))
    return GlbSkin(global_joints=global_joints, names=names, parents=parents, rest_loc=locs, rest_rot=rots, ibm=ibm)


def local_skin_rows(rig: KartRig, submesh_index: int, skin: GlbSkin) -> list[tuple[tuple[int, ...], tuple[float, ...]]]:
    """Per-vertex (local joint indices, normalized weights), four influences each, for one submesh."""
    local_of = {g: i for i, g in enumerate(skin.global_joints)}
    joint_fallback = skin.global_joints[0]
    sm = rig.submeshes[submesh_index]
    rows: list[tuple[tuple[int, ...], tuple[float, ...]]] = []
    for v in range(sm.vertex_start, sm.vertex_start + sm.vertex_count):
        joints, weights = rig.skin[v]
        if STATIC_JOINT in local_of and is_unweighted(rig, v):
            rows.append(((local_of[STATIC_JOINT], 0, 0, 0), (1.0, 0.0, 0.0, 0.0)))
            continue
        pairs = [(local_of[j], w) for j, w in zip(joints, weights) if w >= MIN_INFLUENCE and j in local_of]
        if not pairs:  # every influence was noise: bind to the strongest joint of the part
            best = max(((w, j) for j, w in zip(joints, weights) if j in local_of), default=(1.0, joint_fallback))
            pairs = [(local_of.get(best[1], 0), 1.0)]
        total = sum(w for _, w in pairs)
        pairs = [(j, w / total) for j, w in pairs][:4]
        pairs += [(0, 0.0)] * (4 - len(pairs))
        rows.append((tuple(p[0] for p in pairs), tuple(p[1] for p in pairs)))
    return rows


def static_skin_rows(skin: GlbSkin, count: int) -> list[tuple[tuple[int, ...], tuple[float, ...]]]:
    """Rows binding `count` vertices to the static joint: geometry merged into a skinned part that has no rig of its
    own (a speed-weighted object such as Kiki's tail) keeps its place while the rest of the part is animated."""
    row = ((skin.global_joints.index(STATIC_JOINT), 0, 0, 0), (1.0, 0.0, 0.0, 0.0))
    return [row] * count


def pack_ibm(skin: GlbSkin) -> bytes:
    raw = bytearray()
    for m in skin.ibm:
        for col in range(4):
            for row in range(4):
                raw.extend(struct.pack("<f", m[row][col]))
    return bytes(raw)


def joint_node_dicts(skin: GlbSkin, first_child_node: int) -> list[dict[str, Any]]:
    """glTF joint nodes; `first_child_node` is the node index of local joint 0."""
    children: list[list[int]] = [[] for _ in range(skin.joint_count)]
    for j, p in enumerate(skin.parents):
        if p >= 0:
            children[p].append(first_child_node + j)
    nodes: list[dict[str, Any]] = []
    for j in range(skin.joint_count):
        node: dict[str, Any] = {
            "name": skin.names[j],
            "translation": [round(c, 7) for c in skin.rest_loc[j]],
            "rotation": [round(c, 7) for c in skin.rest_rot[j]],
        }
        if children[j]:
            node["children"] = children[j]
        nodes.append(node)
    return nodes


# ---------------------------------------------------------------------------------------------------------
# Keyframe delta tables.
# ---------------------------------------------------------------------------------------------------------


def _round(v: float) -> float:
    r = round(v, QUANT_DIGITS)
    return 0.0 if r == 0 else r


HIDE_SCALE = 0.15  # a joint whose world scale falls below this share of its bind scale is hidden (props toggled by scale)
HIDE_OFFSET_STUDS = 300.0  # Roblox bones cannot scale, so a collapsed joint is moved far below the kart instead


def _polar_rotation(m: Mat4) -> list[list[float]]:
    """Closest rotation of the 3x3 linear part (Newton iteration for the polar factor); scale is dropped."""
    r = [[m[i][j] for j in range(3)] for i in range(3)]
    for _ in range(24):
        a, b, c = r[0]
        d, e, f = r[1]
        g, h, i = r[2]
        c00, c01, c02 = e * i - f * h, f * g - d * i, d * h - e * g
        det = a * c00 + b * c01 + c * c02
        if abs(det) < 1e-12:
            break
        inv_t = [
            [c00 / det, c01 / det, c02 / det],
            [(c * h - b * i) / det, (a * i - c * g) / det, (b * g - a * h) / det],
            [(b * f - c * e) / det, (c * d - a * f) / det, (a * e - b * d) / det],
        ]
        # inverse transpose of r is the matrix whose (row, col) is the cofactor / det
        nxt = [[0.5 * (r[row][col] + inv_t[row][col]) for col in range(3)] for row in range(3)]
        delta = max(abs(nxt[row][col] - r[row][col]) for row in range(3) for col in range(3))
        r = nxt
        if delta < 1e-12:
            break
    return r


def _mat3_to_quat(r: list[list[float]]) -> Quat:
    t = r[0][0] + r[1][1] + r[2][2]
    if t > 0:
        k = math.sqrt(t + 1.0) * 2
        q = ((r[2][1] - r[1][2]) / k, (r[0][2] - r[2][0]) / k, (r[1][0] - r[0][1]) / k, 0.25 * k)
    elif r[0][0] > r[1][1] and r[0][0] > r[2][2]:
        k = math.sqrt(1.0 + r[0][0] - r[1][1] - r[2][2]) * 2
        q = (0.25 * k, (r[0][1] + r[1][0]) / k, (r[0][2] + r[2][0]) / k, (r[2][1] - r[1][2]) / k)
    elif r[1][1] > r[2][2]:
        k = math.sqrt(1.0 + r[1][1] - r[0][0] - r[2][2]) * 2
        q = ((r[0][1] + r[1][0]) / k, 0.25 * k, (r[1][2] + r[2][1]) / k, (r[0][2] - r[2][0]) / k)
    else:
        k = math.sqrt(1.0 + r[2][2] - r[0][0] - r[1][1]) * 2
        q = ((r[0][2] + r[2][0]) / k, (r[1][2] + r[2][1]) / k, 0.25 * k, (r[1][0] - r[0][1]) / k)
    return qnorm(q)


def _world_scale(m: Mat4) -> float:
    return abs(determinant3(m)) ** (1.0 / 3.0)


@dataclass
class RigidWorld:
    rot: Quat  # STK axes
    loc: Vec3  # STK axes, metres
    scale: float


def rigid_worlds(arm: SpmArmature, poses: list[JointPose]) -> list[RigidWorld]:
    out: list[RigidWorld] = []
    for m in _world_matrices(arm, poses):
        out.append(
            RigidWorld(
                rot=_mat3_to_quat(_polar_rotation(m)),
                loc=(m[0][3], m[1][3], m[2][3]),
                scale=_world_scale(m),
            )
        )
    return out


def _relative(parent: Optional[RigidWorld], child: RigidWorld, hide_child: bool, hide_parent: bool) -> tuple[Quat, Vec3]:
    """Parent-relative rigid pose of `child` (STK axes). Hidden joints sit HIDE_OFFSET_STUDS below the kart."""
    loc = child.loc
    if hide_child:
        loc = (loc[0], loc[1] - HIDE_OFFSET_STUDS, loc[2])
    if parent is None:
        return child.rot, loc
    ploc = parent.loc
    if hide_parent:
        ploc = (ploc[0], ploc[1] - HIDE_OFFSET_STUDS, ploc[2])
    inv = qconj(parent.rot)
    return qnorm(qmul(inv, child.rot)), qrotate(inv, (loc[0] - ploc[0], loc[1] - ploc[1], loc[2] - ploc[2]))


def _rel_to_rbx(q: Quat, t: Vec3) -> tuple[Quat, Vec3]:
    return quat_to_rbx(q), loc_to_rbx(t)


def delta_pose(rest: tuple[Quat, Vec3], now: tuple[Quat, Vec3]) -> tuple[Quat, Vec3]:
    """`d = rest^-1 * now` for rigid (rotation, translation) pairs."""
    inv = qconj(rest[0])
    dq = qnorm(qmul(inv, now[0]))
    dt = qrotate(inv, (now[1][0] - rest[1][0], now[1][1] - rest[1][1], now[1][2] - rest[1][2]))
    if dq[3] < 0:  # keep w >= 0 so neighbouring keys interpolate along the short arc
        dq = (-dq[0], -dq[1], -dq[2], -dq[3])
    return dq, dt


def _is_identity(q: Quat, t: Vec3, eps: float = STATIC_EPS) -> bool:
    return abs(abs(q[3]) - 1.0) < eps and all(abs(c) < eps for c in t)


def _same(a: tuple[Quat, Vec3], b: tuple[Quat, Vec3], eps: float = STATIC_EPS) -> bool:
    dot = sum(x * y for x, y in zip(a[0], b[0]))
    return abs(abs(dot) - 1.0) < eps and all(abs(x - y) < eps for x, y in zip(a[1], b[1]))


@dataclass
class SkeletonTable:
    """Per-kart animation data: joint list, parts, and sparse per-joint delta tracks."""

    fps: float
    frames: dict[str, int]
    joint_names: list[str]
    joint_parent: list[int]  # 1-based index into joint list, 0 = none
    joint_rest: list[tuple[Quat, Vec3]]  # Roblox space, parent-relative
    parts: dict[str, list[int]]  # part name -> 1-based joint indices
    tracks: dict[int, list[float]]  # 1-based joint index -> flat {frame, qx, qy, qz, qw, tx, ty, tz, ...}
    driver_parts: list[str]
    driver_pivot: Optional[Vec3]
    stats: dict[str, Any] = field(default_factory=dict)


def _needed_key_frames(frame_list: list[int], ranges: list[tuple[int, int]]) -> list[int]:
    keep: set[int] = set()
    for lo, hi in ranges:
        below = [f for f in frame_list if f <= lo]
        above = [f for f in frame_list if f >= hi]
        lo_key = max(below) if below else frame_list[0]
        hi_key = min(above) if above else frame_list[-1]
        keep.update(f for f in frame_list if lo_key <= f <= hi_key)
    return sorted(keep)


def _lerp_key(a: list[float], b: list[float], t: float) -> tuple[Quat, Vec3]:
    qa, qb = (a[1], a[2], a[3], a[4]), (b[1], b[2], b[3], b[4])
    dot = sum(x * y for x, y in zip(qa, qb))
    if dot < 0:
        qb = (-qb[0], -qb[1], -qb[2], -qb[3])
    q = qnorm(tuple(x + (y - x) * t for x, y in zip(qa, qb)))  # type: ignore[arg-type]
    return q, tuple(a[5 + i] + (b[5 + i] - a[5 + i]) * t for i in range(3))  # type: ignore[return-value]


def simplify_track(rows: list[list[float]], eps_rot: float = SIMPLIFY_ROT, eps_pos: float = SIMPLIFY_POS) -> list[list[float]]:
    """Drop keys that linear interpolation between the kept neighbours reproduces within tolerance (Douglas-Peucker)."""
    if len(rows) <= 2:
        return rows
    keep = [False] * len(rows)
    keep[0] = keep[-1] = True
    stack = [(0, len(rows) - 1)]
    while stack:
        lo, hi = stack.pop()
        worst, worst_k = 0.0, -1
        span = rows[hi][0] - rows[lo][0]
        for k in range(lo + 1, hi):
            t = (rows[k][0] - rows[lo][0]) / span if span else 0.0
            q, p = _lerp_key(rows[lo], rows[hi], t)
            dq = abs(sum(x * y for x, y in zip(q, rows[k][1:5])))
            ang = 2.0 * math.acos(min(1.0, dq))
            err = max(ang / eps_rot, max(abs(p[i] - rows[k][5 + i]) for i in range(3)) / eps_pos)
            if err > worst:
                worst, worst_k = err, k
        if worst > 1.0 and worst_k >= 0:
            keep[worst_k] = True
            stack.append((lo, worst_k))
            stack.append((worst_k, hi))
    return [r for r, k in zip(rows, keep) if k]


def swap_twins(joints: JointTable) -> dict[int, list[int]]:
    """Primary armature index -> the armatures that are shrunk duplicates of it.

    Some add-on karts (bea_1) carry one full copy of the driver per animation strip and swap them by joint scale: STK
    shows one copy and collapses the others (ge_animation.hpp:L51-L58 scales the joint matrices). A twin has the same
    joint names and hierarchy as the primary and is collapsed, on every joint, at the bind frame.
    """

    def tree(arm: SpmArmature) -> dict[str, Optional[str]]:
        return {n: arm.joint_names[p] if p >= 0 else None for n, p in zip(arm.joint_names, arm.parents)}

    def shrunk(a: int, b: int) -> bool:
        """Every joint of armature `a` is collapsed at its bind frame next to the same joint of `b`."""
        scale_of = {}
        for g in range(joints.count):
            if joints.arm_of[g] in (a, b):
                scale_of[(joints.arm_of[g], joints.arms[joints.arm_of[g]].joint_names[joints.local_of[g]])] = (
                    joints.bind_world[g].scale
                )
        return all(scale_of[(a, n)] < HIDE_SCALE * scale_of[(b, n)] for n in joints.arms[a].joint_names)

    out: dict[int, list[int]] = {}
    taken: set[int] = set()
    for p, primary in enumerate(joints.arms):
        names = tree(primary)
        if p in taken or len(names) != len(primary.joint_names):
            continue
        twins = [
            t
            for t, arm in enumerate(joints.arms)
            if t != p and t not in taken and tree(arm) == names and shrunk(t, p)
        ]
        if twins:
            out[p] = twins
            taken.update(twins)
    return out


def build_skeleton_table(
    rig: KartRig,
    part_joint_sets: dict[str, list[int]],
    driver_parts: list[str],
    driver_pivot: Optional[Vec3],
) -> SkeletonTable:
    union = sorted({g for js in part_joint_sets.values() for g in js})
    index_of = {g: i + 1 for i, g in enumerate(union)}
    names = [rig.joints.names[g] for g in union]
    parent = [index_of.get(rig.joints.parents[g], 0) if rig.joints.parents[g] >= 0 else 0 for g in union]
    rest_stk = {g: rig.joints.rest_relative(g) for g in union}
    rest = [_rel_to_rbx(*rest_stk[g]) for g in union]

    ranges = played_ranges(rig.frames)
    tracks: dict[int, list[float]] = {}
    hidden_joints: set[int] = set()
    raw_keys = 0
    twins_of = swap_twins(rig.joints)
    collapsed_copies = {t for twins in twins_of.values() for t in twins}
    for ai, arm in enumerate(rig.joints.arms):
        members = [g for g in union if rig.joints.arm_of[g] == ai]
        # A collapsed duplicate driver gets no track: it stays the speck it is in the bind pose, and the copy that is
        # exported at full size plays its animation instead (below).
        if not members or ai in collapsed_copies:
            continue
        twins = [rig.joints.arms[t] for t in twins_of.get(ai, [])]
        frame_list = sorted({f for a in (arm, *twins) for f, _ in a.frames})
        needed = _needed_key_frames(frame_list, ranges)
        worlds_at = {f: rigid_worlds(arm, interpolated_poses(arm, f)) for f in needed}
        twins_at = [{f: rigid_worlds(t, interpolated_poses(t, f)) for f in needed} for t in twins]

        def shown(g: int, f: int) -> tuple[RigidWorld, bool]:
            """World pose of joint `g` at frame `f`, from whichever copy STK is showing, and whether none is."""
            local = rig.joints.local_of[g]
            limit = HIDE_SCALE * rig.joints.bind_world[g].scale
            own = worlds_at[f][local]
            if own.scale >= limit:
                return own, False
            for twin, at in zip(twins, twins_at):
                other = at[f][twin.joint_names.index(arm.joint_names[local])]
                if other.scale >= limit:
                    return other, False
            return own, True

        for g in members:
            parent_g = rig.joints.parents[g]
            seq: list[tuple[int, tuple[Quat, Vec3]]] = []
            for f in needed:
                world, hide = shown(g, f)
                parent_world, hide_parent = shown(parent_g, f) if parent_g >= 0 else (None, False)
                if hide:
                    hidden_joints.add(g)
                now = _relative(parent_world, world, hide, hide_parent)
                dq, dt = delta_pose(rest_stk[g], now)
                seq.append((f, (quat_to_rbx(dq), loc_to_rbx(dt))))
            if all(_is_identity(q, t) for _, (q, t) in seq):
                continue
            rows = [[float(f), *q, *t] for f, (q, t) in seq]
            raw_keys += len(rows)
            rows = simplify_track(rows)
            flat: list[float] = []
            for r in rows:
                flat.extend([r[0], *(_round(c) for c in r[1:])])
            tracks[index_of[g]] = flat
    parts = {name: [index_of[g] for g in js] for name, js in part_joint_sets.items()}
    stats = {
        "joints": len(union),
        "animated_joints": len(tracks),
        "raw_keys": raw_keys,
        "keys": sum(len(v) // 8 for v in tracks.values()),
        "hidden_joints": sorted(rig.joints.names[g] for g in hidden_joints),
    }
    return SkeletonTable(
        fps=rig.fps,
        frames={k: v for k, v in rig.frames.items()},
        joint_names=names,
        joint_parent=parent,
        joint_rest=rest,
        parts=parts,
        tracks=tracks,
        driver_parts=driver_parts,
        driver_pivot=driver_pivot,
        stats=stats,
    )


def driver_pivot_of(rig: KartRig, driver_submeshes: list[int]) -> Optional[Vec3]:
    pts = [p for si in driver_submeshes for p in rig.moving_positions[si]]
    if not pts:
        return None
    return tuple(round(sum(p[i] for p in pts) / len(pts), 4) for i in range(3))  # type: ignore[return-value]


# ---------------------------------------------------------------------------------------------------------
# Emitters.
# ---------------------------------------------------------------------------------------------------------


def _g(v: float) -> str:
    return f"{v:g}"


def skeleton_to_dict(table: SkeletonTable) -> dict[str, Any]:
    return {
        "fps": table.fps,
        "frames": table.frames,
        "joints": [
            [n, p, *rot, *loc] for n, p, (rot, loc) in zip(table.joint_names, table.joint_parent, table.joint_rest)
        ],
        "parts": table.parts,
        "tracks": {str(k): v for k, v in table.tracks.items()},
        "driver": {"parts": table.driver_parts, "pivot": list(table.driver_pivot)}
        if table.driver_parts and table.driver_pivot is not None
        else None,
    }


def emit_skeleton_luau(kart_id: str, table: SkeletonTable, out_path: Path) -> None:
    lines = [
        "--!strict",
        f"-- src/shared/kart/skeleton/{kart_id}.lua",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        "-- AUTO-GENERATED by tools/stk2rbx/kart_skin.py (rev 18627). Do not edit by hand.",
        "-- ported from src/karts/kart_model.cpp:L156-L195, L1081-L1210, L1380-L1405 and",
        "-- lib/graphics_engine/include/ge_animation.hpp:L193-L260.",
        "-- joints[i] = { name, parent (0 = none), qx, qy, qz, qw, tx, ty, tz } is the parent-relative bind pose (Roblox axes);",
        "-- tracks[i] = flat { frame, qx, qy, qz, qw, tx, ty, tz, ... } holds d = bind^-1 * pose per animated joint.",
        "",
        "type Data = {",
        "\tfps: number,",
        "\tframes: { [string]: number },",
        "\tjoints: { { any } },",
        "\tparts: { [string]: { number } },",
        "\ttracks: { [number]: { number } },",
        "\tdriver: { parts: { string }, pivot: { number } }?,",
        "}",
        "",
        "-- stylua: ignore start",
        "local data: Data = {",
        f"\tfps = {_g(table.fps)},",
    ]
    frames = ", ".join(f'["{k}"] = {v}' for k, v in sorted(table.frames.items()))
    lines.append(f"\tframes = {{ {frames} }},")
    lines.append("\tjoints = {")
    for n, p, (rot, loc) in zip(table.joint_names, table.joint_parent, table.joint_rest):
        nums = ", ".join(_g(round(c, 7)) for c in (*rot, *loc))
        lines.append(f'\t\t{{ "{n}", {p}, {nums} }},')
    lines.append("\t},")
    lines.append("\tparts = {")
    for name, idxs in sorted(table.parts.items()):
        lines.append(f'\t\t["{name}"] = {{ {", ".join(str(i) for i in idxs)} }},')
    lines.append("\t},")
    lines.append("\ttracks = {")
    for j, flat in sorted(table.tracks.items()):
        lines.append(f"\t\t[{j}] = {{ {', '.join(_g(v) for v in flat)} }},")
    lines.append("\t},")
    if table.driver_parts and table.driver_pivot is not None:
        parts = ", ".join(f'"{p}"' for p in table.driver_parts)
        pivot = ", ".join(_g(v) for v in table.driver_pivot)
        lines.append(f"\tdriver = {{ parts = {{ {parts} }}, pivot = {{ {pivot} }} }},")
    lines.append("}")
    lines.append("-- stylua: ignore end")
    lines.append("")
    lines.append("return table.freeze(data)")
    lines.append("")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(lines), encoding="utf-8", newline="\n")


def thin_tracks(tracks: dict[int, list[float]], keep_frames: set[float], step: int) -> dict[int, list[float]]:
    out: dict[int, list[float]] = {}
    for j, flat in tracks.items():
        rows = [flat[i : i + 8] for i in range(0, len(flat), 8)]
        sel = [r for k, r in enumerate(rows) if k == 0 or k == len(rows) - 1 or r[0] in keep_frames or k % step == 0]
        out[j] = [v for r in sel for v in r]
    return out


def compact_skeleton_chunks(table: SkeletonTable, chunk: int = CHUNK_CHARS, max_chunks: int = MAX_CHUNKS) -> list[str]:
    """Single-line JSON of `table` split into string-attribute sized chunks; [] when even the thinnest copy is too big."""
    named = {float(v) for k, v in table.frames.items() if v >= 0}
    for step in (1, 2, 3, 4, 6, 8, 12):
        doc = skeleton_to_dict(table)
        doc["tracks"] = {str(j): [round(v, 4) for v in flat] for j, flat in thin_tracks(table.tracks, named, step).items()}
        text = json.dumps(doc, separators=(",", ":"))
        pieces = [text[i : i + chunk] for i in range(0, len(text), chunk)]
        if len(pieces) <= max_chunks:
            return pieces
    return []
