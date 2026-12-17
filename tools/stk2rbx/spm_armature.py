# SPDX-License-Identifier: GPL-3.0-or-later
"""Read the armature, keyframes and per-vertex skin of an STK 1.5 SPMA mesh.

Layout and skinning follow STK 1.5 rev 18627:
  - src/graphics/sp_mesh_loader.cpp:L89-L140, L340-L440 (header, vertex layout), L698-L766 (armature block)
  - lib/graphics_engine/include/ge_animation.hpp:L60-L145 (LocRotScale / Armature::read), L193-L260 (interpolation, FK)
  - src/graphics/sp/sp_mesh.cpp:L148-L166 (the stored rest matrices are replaced by inverse(W_j(bind_frame)) on load)

Matrices are 4x4 column-vector, so `A @ B` applies B first, like Irrlicht's column-major `operator*`.
"""

from __future__ import annotations

import math
import struct
from dataclasses import dataclass, field
from pathlib import Path

Mat4 = list[list[float]]


@dataclass
class JointPose:
    loc: tuple[float, float, float]
    rot: tuple[float, float, float, float]  # x, y, z, w
    scale: tuple[float, float, float]


@dataclass
class SpmArmature:
    joint_names: list[str]
    parents: list[int]  # -1 for the root joint
    bind_frame: int
    frames: list[tuple[int, list[JointPose]]]
    # One entry per vertex in file order: (joint indices, weights).
    vertex_skin: list[tuple[tuple[int, ...], tuple[float, ...]]] = field(default_factory=list)
    vertex_positions: list[tuple[float, float, float]] = field(default_factory=list)
    # Skin-index offset of this armature's first joint in `vertex_skin`
    # (sp_mesh_loader.cpp:L710-L725 accumulates `m_joint_used`, not `joint_total`). `parents` stay local.
    joint_offset: int = 0
    joints_used: int = -1
    # Triangle corners as mesh-wide vertex numbers, three per triangle.
    indices: list[int] = field(default_factory=list)

    @property
    def used_count(self) -> int:
        return len(self.joint_names) if self.joints_used < 0 else self.joints_used


def read_spm_armature(path: Path) -> SpmArmature:
    """Read a single-armature SPMA mesh (swatter, bomb); `read_spm_armatures` handles several."""
    armatures = read_spm_armatures(path)
    if len(armatures) != 1:
        raise ValueError(f"{path}: expected one armature, found {len(armatures)}")
    return armatures[0]


def read_spm_armatures(path: Path) -> list[SpmArmature]:
    """Read every armature of an SPMA mesh (the thunderbird has two: the traffic-light `Bone` and the bird body).

    The bind frame is stored once, ahead of the armature blocks (ge_animation.hpp / sp_mesh_loader.cpp:L698-L766).
    """
    d = path.read_bytes()
    if d[0:2] != b"SP":
        raise ValueError(f"{path}: not an SPM file")
    kind = d[2] & ~0x08
    if kind != 1:
        raise ValueError(f"{path}: not a skinned SPMA mesh")
    flags = d[3]
    read_normal, read_vcolor, read_tangent = bool(flags & 1), bool(flags & 2), bool(flags & 4)
    off = 4 + 24
    (mat_count,) = struct.unpack_from("<H", d, off)
    off += 2
    mats: list[tuple[int, int]] = []
    for _ in range(mat_count):
        n1 = d[off]
        off += 1 + n1
        n2 = d[off]
        off += 1 + n2
        mats.append((n1, n2))
    (sec_count,) = struct.unpack_from("<H", d, off)
    off += 2
    skin: list[tuple[tuple[int, ...], tuple[float, ...]]] = []
    positions: list[tuple[float, float, float]] = []
    indices: list[int] = []
    for _ in range(sec_count):
        (mesh_count,) = struct.unpack_from("<H", d, off)
        off += 2
        for _ in range(mesh_count):
            vc, ic, mid = struct.unpack_from("<IIH", d, off)
            off += 10
            has_t1, has_t2 = mats[mid][0] > 0, mats[mid][1] > 0
            base = len(positions)
            for _ in range(vc):
                positions.append(struct.unpack_from("<3f", d, off))
                off += 12
                if read_normal:
                    off += 4
                if read_vcolor:
                    ci = d[off]
                    off += 1
                    if ci != 128:
                        off += 3
                if has_t1:
                    off += 4
                    if has_t2:
                        off += 4
                    if read_tangent:
                        off += 4
                joints = struct.unpack_from("<4h", d, off)
                off += 8
                weights = struct.unpack_from("<4e", d, off)
                off += 8
                skin.append((tuple(joints), tuple(float(w) for w in weights)))
            size, code = (4, "I") if vc > 65535 else ((2, "H") if vc > 255 else (1, "B"))
            indices.extend(base + i for i in struct.unpack_from(f"<{ic}{code}", d, off))
            off += ic * size

    armature_count = d[off]
    off += 1
    (bind_frame,) = struct.unpack_from("<H", d, off)
    off += 2
    armatures: list[SpmArmature] = []
    joint_offset = 0
    for _ in range(armature_count):
        (joints_used, joint_total) = struct.unpack_from("<HH", d, off)
        off += 4
        names: list[str] = []
        for _ in range(joint_total):
            n = d[off]
            off += 1
            names.append(d[off : off + n].decode("utf-8"))
            off += n
        off += 40 * joint_total  # stored rest matrices; STK replaces them with inverse(W_j(bind_frame))
        parents = list(struct.unpack_from(f"<{joint_total}h", d, off))
        off += 2 * joint_total
        (frame_count,) = struct.unpack_from("<H", d, off)
        off += 2
        frames: list[tuple[int, list[JointPose]]] = []
        for _ in range(frame_count):
            (frame_index,) = struct.unpack_from("<H", d, off)
            off += 2
            poses: list[JointPose] = []
            for _ in range(joint_total):
                t = struct.unpack_from("<10f", d, off)
                off += 40
                poses.append(JointPose(loc=t[0:3], rot=t[3:7], scale=t[7:10]))
            frames.append((frame_index, poses))
        armatures.append(
            SpmArmature(
                joint_names=names,
                parents=parents,
                bind_frame=bind_frame,
                frames=frames,
                vertex_skin=skin,
                vertex_positions=positions,
                joint_offset=joint_offset,
                joints_used=joints_used,
                indices=indices,
            )
        )
        joint_offset += joints_used
    if off != len(d):
        raise ValueError(f"{path}: {len(d) - off} unread trailing bytes")
    return armatures


# ---------------------------------------------------------------------------------------------------------
# Forward kinematics, used by the converter to validate that one rigid part set serves both animations.
# ---------------------------------------------------------------------------------------------------------


def mat_mul(a: Mat4, b: Mat4) -> Mat4:
    return [[sum(a[i][k] * b[k][j] for k in range(4)) for j in range(4)] for i in range(4)]


def mat_apply(m: Mat4, v: tuple[float, float, float]) -> tuple[float, float, float]:
    return (
        m[0][0] * v[0] + m[0][1] * v[1] + m[0][2] * v[2] + m[0][3],
        m[1][0] * v[0] + m[1][1] * v[1] + m[1][2] * v[2] + m[1][3],
        m[2][0] * v[0] + m[2][1] * v[1] + m[2][2] * v[2] + m[2][3],
    )


def rigid_inverse(m: Mat4) -> Mat4:
    r = [[m[j][i] for j in range(3)] for i in range(3)]
    t = [-sum(r[i][k] * m[k][3] for k in range(3)) for i in range(3)]
    return [r[0] + [t[0]], r[1] + [t[1]], r[2] + [t[2]], [0.0, 0.0, 0.0, 1.0]]


def affine_inverse(m: Mat4) -> Mat4:
    """Inverse of an affine matrix whose linear part may carry uniform or non-uniform scale."""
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


def pose_matrix(p: JointPose) -> Mat4:
    """Irrlicht `LocRotScale::toMatrix` (ge_animation.hpp:L51-L58) with the `quaternion::getMatrix` convention."""
    x, y, z, w = p.rot
    n = math.sqrt(x * x + y * y + z * z + w * w)
    x, y, z, w = x / n, y / n, z / n, w / n
    sx, sy, sz = p.scale
    r = (
        (1 - 2 * y * y - 2 * z * z, 2 * x * y - 2 * z * w, 2 * x * z + 2 * y * w),
        (2 * x * y + 2 * z * w, 1 - 2 * x * x - 2 * z * z, 2 * y * z - 2 * x * w),
        (2 * x * z - 2 * y * w, 2 * y * z + 2 * x * w, 1 - 2 * x * x - 2 * y * y),
    )
    return [
        [r[0][0] * sx, r[0][1] * sy, r[0][2] * sz, p.loc[0]],
        [r[1][0] * sx, r[1][1] * sy, r[1][2] * sz, p.loc[1]],
        [r[2][0] * sx, r[2][1] * sy, r[2][2] * sz, p.loc[2]],
        [0.0, 0.0, 0.0, 1.0],
    ]


def world_matrices_at_key(arm: SpmArmature, key_index: int) -> list[Mat4]:
    poses = arm.frames[key_index][1]
    locals_ = [pose_matrix(p) for p in poses]
    world: list[Mat4 | None] = [None] * len(poses)

    def resolve(j: int) -> Mat4:
        # Joints are not guaranteed to follow their parents (the thunderbird lists `neck` before `trunk`).
        cached = world[j]
        if cached is not None:
            return cached
        parent = arm.parents[j]
        result = locals_[j] if parent == -1 else mat_mul(resolve(parent), locals_[j])
        world[j] = result
        return result

    return [resolve(j) for j in range(len(poses))]


def check_rigid_reuse(
    base: SpmArmature, other: SpmArmature
) -> tuple[dict[int, float], int]:
    """Max vertex error per primary joint when `base` (bind pose) vertices are carried into `other`'s bind pose.

    Each vertex of `other` should equal `W_other_j(bind) * inverse(W_base_j(bind)) * v_base`. A zero error
    means the same rigid part meshes can be animated with either armature (skin matrix for `other`'s clip:
    `W_other_j(f) * inverse(W_base_j(bind))`).
    Returns (max error by joint index over rigid vertices, number of blended vertices skipped).
    """
    wb = world_matrices_at_key(base, 0)
    wo = world_matrices_at_key(other, 0)
    carry = [mat_mul(wo[j], rigid_inverse(wb[j])) for j in range(len(wb))]
    worst: dict[int, float] = {}
    blended = 0
    for (pb, (jb, wtb)), po in zip(
        zip(base.vertex_positions, base.vertex_skin), other.vertex_positions, strict=True
    ):
        if abs(wtb[0] - 1.0) > 1e-3:
            blended += 1
            continue
        pred = mat_apply(carry[jb[0]], pb)
        err = max(abs(pred[i] - po[i]) for i in range(3))
        worst[jb[0]] = max(worst.get(jb[0], 0.0), err)
    return worst, blended
