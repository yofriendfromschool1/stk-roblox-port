# SPDX-License-Identifier: GPL-3.0-or-later
"""Thunderbird (start / rescue referee) skinned mesh and skeleton clips from `thunderbird.spm` (STK 1.5 rev 18627).

Upstream: `models/referee.xml` names `thunderbird.spm` (SPMA, two armatures) with the start loop frames 265-290 and the
rescue loop frames 625-700; `src/graphics/referee.cpp:L55-L138` loads it and `L154-L185` / `L315-L324` pick the frames.
  - armature 0 has one joint, `Bone`, which only moves the rigid traffic-light submesh;
  - armature 1 has 30 joints that skin the 150 bird vertices (49 are blended across up to four joints).
Skinning follows `src/graphics/sp/sp_mesh.cpp:L148-L166`: the stored rest matrices are replaced by
`inverse(W_j(bind_frame))`, so a vertex at frame f is `sum_k w_k * W_jk(f) * inverse(W_jk(bind)) * v`.
"""

from __future__ import annotations

import json
import math
import struct
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from .coords import STUDS_PER_METER
from .kart_emit import RbxSubmeshGeom, SpmMeshData, convert_submesh_to_rbx
from .spm_armature import (
    JointPose,
    Mat4,
    SpmArmature,
    mat_apply,
    mat_mul,
    pose_matrix,
    read_spm_armatures,
    rigid_inverse,
    world_matrices_at_key,
)

def lua_num(v: float) -> str:
    text = f"{v:.6f}".rstrip("0").rstrip(".")
    return "0" if text in ("", "-0") else text


REFEREE_SCALE = 0.2  # models/referee.xml scale="0.2 0.2 0.2"
BODY_TEXTURE = "thunderbird.png"
LIGHT_TEXTURE = "traffic_light.png"
# Kept apart from the bird mesh on purpose: it is a rigid part driven by armature 0 (referee.cpp:L95-L135).
BODY_ARMATURE = 1
LIGHT_ARMATURE = 0


BONE_REST_JSON = Path(__file__).parent / "data" / "referee_bone_rest.json"


@dataclass
class BoneRest:
    """Bone rest frames Roblox's importer created for the uploaded skinned body (data/referee_bone_rest.json)."""

    mesh_id: str
    model_asset_id: str
    part_center: tuple[float, float, float]
    bones: list[dict[str, Any]]


def load_bone_rest(path: Path = BONE_REST_JSON) -> BoneRest:
    doc = json.loads(path.read_text(encoding="utf-8"))
    return BoneRest(
        mesh_id=doc["meshId"],
        model_asset_id=doc["modelAssetId"],
        part_center=tuple(doc["partCenter"]),  # type: ignore[arg-type]
        bones=doc["bones"],
    )


def bone_rest_world_positions(rest: BoneRest) -> dict[str, tuple[float, float, float]]:
    """Part-local world position of every bone, chaining the importer's parent-relative CFrames."""
    by_name = {b["name"]: b for b in rest.bones}

    def mat(cf: list[float]) -> Mat4:
        x, y, z = cf[0:3]
        r = cf[3:12]
        return [[r[0], r[1], r[2], x], [r[3], r[4], r[5], y], [r[6], r[7], r[8], z], [0.0, 0.0, 0.0, 1.0]]

    cache: dict[str, Mat4] = {}

    def world(name: str) -> Mat4:
        if name not in cache:
            b = by_name[name]
            m = mat(b["cf"])
            cache[name] = m if not b["parent"] else mat_mul(world(b["parent"]), m)
        return cache[name]

    return {n: (world(n)[0][3], world(n)[1][3], world(n)[2][3]) for n in by_name}


@dataclass
class RefereeConfig:
    """`models/referee.xml` (the code defaults at referee.cpp:L41-L48 are all overridden by it)."""

    model: str
    first_rescue_frame: int
    last_rescue_frame: int
    first_start_frame: int
    last_start_frame: int
    start_offset: tuple[float, float, float]
    scale: float
    start_rotation: tuple[float, float, float]


def _vec3(text: str) -> tuple[float, float, float]:
    parts = [float(p) for p in text.split()]
    if len(parts) != 3:
        raise ValueError(f"expected 3 numbers, got {text!r}")
    return parts[0], parts[1], parts[2]


def read_referee_config(xml_path: Path) -> RefereeConfig:
    root = ET.parse(xml_path).getroot()
    if root.tag != "referee":
        raise ValueError(f"{xml_path}: expected a <referee> element")
    scale = _vec3(root.attrib["scale"])
    if not (scale[0] == scale[1] == scale[2]):
        raise ValueError("referee scale is expected to be uniform")
    return RefereeConfig(
        model=root.attrib["model"],
        first_rescue_frame=int(root.attrib["first-rescue-frame"]),
        last_rescue_frame=int(root.attrib["last-rescue-frame"]),
        first_start_frame=int(root.attrib["first-start-frame"]),
        last_start_frame=int(root.attrib["last-start-frame"]),
        start_offset=_vec3(root.attrib["start-offset"]),
        scale=scale[0],
        start_rotation=_vec3(root.attrib["start-rotation"]),
    )


# ---------------------------------------------------------------------------------------------------------
# STK space -> Roblox space for transforms: S * M * S with S = diag(1, 1, -1), translation scaled by the model scale
# (a uniform scale about the origin leaves the linear part untouched).
# ---------------------------------------------------------------------------------------------------------

_S = (1.0, 1.0, -1.0, 1.0)


def stk_to_rbx_affine(m: Mat4, scale: float) -> Mat4:
    out = [[_S[i] * m[i][j] * _S[j] for j in range(4)] for i in range(4)]
    for i in range(3):
        out[i][3] *= scale * STUDS_PER_METER
    return out


def general_inverse(m: Mat4) -> Mat4:
    """Inverse of an affine matrix with a possibly scaled linear part."""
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


def _bind_key_index(arm: SpmArmature) -> int:
    for idx, (frame, _) in enumerate(arm.frames):
        if frame == arm.bind_frame:
            return idx
    raise ValueError(f"bind frame {arm.bind_frame} is not a keyframe")


# ---------------------------------------------------------------------------------------------------------
# Reference skinning (STK space), used by the converter checks and the unit tests.
# ---------------------------------------------------------------------------------------------------------


def skin_vertex(
    arm: SpmArmature,
    position: tuple[float, float, float],
    skin: tuple[tuple[int, ...], tuple[float, ...]],
    worlds_at_frame: list[Mat4],
    worlds_at_bind: list[Mat4],
) -> tuple[float, float, float]:
    joints, weights = skin
    total = sum(weights)
    acc = [0.0, 0.0, 0.0]
    for joint_global, w in zip(joints, weights):
        if w <= 0.0:
            continue
        j = joint_global - arm.joint_offset
        skin_mat = mat_mul(worlds_at_frame[j], general_inverse(worlds_at_bind[j]))
        p = mat_apply(skin_mat, position)
        for k in range(3):
            acc[k] += (w / total) * p[k]
    return acc[0], acc[1], acc[2]


# ---------------------------------------------------------------------------------------------------------
# Skinned glTF for the bird body.
# ---------------------------------------------------------------------------------------------------------


def _quat_to_rbx(q: tuple[float, float, float, float]) -> list[float]:
    """Quaternion of S R S for S = diag(1, 1, -1): (x, y, z, w) -> (-x, -y, z, w)."""
    x, y, z, w = q
    n = math.sqrt(x * x + y * y + z * z + w * w)
    return [-x / n, -y / n, z / n, w / n]


def _joint_node(name: str, pose: JointPose, scale: float, children: list[int]) -> dict[str, Any]:
    node: dict[str, Any] = {
        "name": name,
        "translation": [
            round(pose.loc[0] * scale * STUDS_PER_METER, 7),
            round(pose.loc[1] * scale * STUDS_PER_METER, 7),
            round(-pose.loc[2] * scale * STUDS_PER_METER, 7),
        ],
        "rotation": [round(c, 7) for c in _quat_to_rbx(pose.rot)],
    }
    if any(abs(c - 1.0) > 1e-6 for c in pose.scale):
        node["scale"] = [round(c, 7) for c in pose.scale]
    if children:
        node["children"] = children
    return node


def write_skinned_glb(
    sub: RbxSubmeshGeom,
    body: SpmArmature,
    body_skin: list[tuple[tuple[int, ...], tuple[float, ...]]],
    out_glb: Path,
    mesh_name: str,
    scale: float,
) -> dict[str, Any]:
    """Write `sub` (already in Roblox space and scaled) with the 30-joint skeleton of `body`.

    Joint nodes carry the bind pose in Roblox space; `inverseBindMatrices` are `inverse(W_j(bind))`. JOINTS_0 holds
    the armature-local joint index (the file's index minus `joint_offset`).
    """
    if len(body_skin) != len(sub.positions_studs):
        raise ValueError(f"skin has {len(body_skin)} entries for {len(sub.positions_studs)} vertices")
    bind_idx = _bind_key_index(body)
    bind_poses = body.frames[bind_idx][1]
    joint_count = len(body.joint_names)
    if joint_count > 255:
        raise ValueError("JOINTS_0 is written as UNSIGNED_BYTE")

    children: list[list[int]] = [[] for _ in range(joint_count)]
    root_joints: list[int] = []
    for j, parent in enumerate(body.parents):
        if parent < 0:
            root_joints.append(j)
        else:
            children[parent].append(j + 1)  # node 0 is the mesh node
    if len(root_joints) != 1:
        raise ValueError(f"expected one root joint, found {len(root_joints)}")

    nodes: list[dict[str, Any]] = [{"name": mesh_name, "mesh": 0, "skin": 0}]
    for j in range(joint_count):
        nodes.append(_joint_node(body.joint_names[j], bind_poses[j], scale, children[j]))

    worlds = world_matrices_at_key(body, bind_idx)
    ibm = bytearray()
    for j in range(joint_count):
        inv = general_inverse(stk_to_rbx_affine(worlds[j], scale))
        for col in range(4):
            for row in range(4):
                ibm.extend(struct.pack("<f", inv[row][col]))

    bin_buf = bytearray()
    views: list[dict[str, Any]] = []
    accessors: list[dict[str, Any]] = []

    def pad4() -> None:
        while len(bin_buf) % 4:
            bin_buf.append(0)

    def add_view(raw: bytes, target: int | None) -> int:
        pad4()
        view: dict[str, Any] = {"buffer": 0, "byteOffset": len(bin_buf), "byteLength": len(raw)}
        if target is not None:
            view["target"] = target
        bin_buf.extend(raw)
        views.append(view)
        return len(views) - 1

    def add_accessor(view: int, component: int, count: int, kind: str, extra: dict[str, Any] | None = None) -> int:
        acc: dict[str, Any] = {"bufferView": view, "componentType": component, "count": count, "type": kind}
        if extra:
            acc.update(extra)
        accessors.append(acc)
        return len(accessors) - 1

    n = len(sub.positions_studs)
    pos = b"".join(struct.pack("<3f", *p) for p in sub.positions_studs)
    nor = b"".join(struct.pack("<3f", *p) for p in sub.normals_rbx)
    uvs = b"".join(struct.pack("<2f", *p) for p in sub.uv1)
    joints_raw = bytearray()
    weights_raw = bytearray()
    for joints, weights in body_skin:
        pairs = [(j - body.joint_offset, w) for j, w in zip(joints, weights) if w > 0.0]
        if not pairs:
            raise ValueError("vertex without skin weights")
        for local, _ in pairs:
            if not 0 <= local < joint_count:
                raise ValueError(f"joint {local} outside the body armature")
        total = sum(w for _, w in pairs)
        pairs += [(0, 0.0)] * (4 - len(pairs))
        joints_raw.extend(struct.pack("<4B", *[p[0] for p in pairs]))
        weights_raw.extend(struct.pack("<4f", *[p[1] / total for p in pairs]))
    use_u32 = n > 65535
    idx = b"".join(struct.pack("<I" if use_u32 else "<H", i) for i in sub.indices_rbx)

    a_pos = add_accessor(
        add_view(pos, 34962),
        5126,
        n,
        "VEC3",
        {"min": [round(v, 6) for v in sub.bbox_min_studs], "max": [round(v, 6) for v in sub.bbox_max_studs]},
    )
    a_nor = add_accessor(add_view(nor, 34962), 5126, n, "VEC3")
    a_uv = add_accessor(add_view(uvs, 34962), 5126, n, "VEC2")
    a_jnt = add_accessor(add_view(bytes(joints_raw), 34962), 5121, n, "VEC4")
    a_wgt = add_accessor(add_view(bytes(weights_raw), 34962), 5126, n, "VEC4")
    a_idx = add_accessor(add_view(idx, 34963), 5125 if use_u32 else 5123, len(sub.indices_rbx), "SCALAR")
    a_ibm = add_accessor(add_view(bytes(ibm), None), 5126, joint_count, "MAT4")
    pad4()

    gltf: dict[str, Any] = {
        "asset": {"version": "2.0", "generator": "OpenKart-stk2rbx-referee_emit"},
        "scene": 0,
        "scenes": [{"nodes": [0, root_joints[0] + 1]}],
        "nodes": nodes,
        "meshes": [
            {
                "name": mesh_name,
                "primitives": [
                    {
                        "attributes": {
                            "POSITION": a_pos,
                            "NORMAL": a_nor,
                            "TEXCOORD_0": a_uv,
                            "JOINTS_0": a_jnt,
                            "WEIGHTS_0": a_wgt,
                        },
                        "indices": a_idx,
                        "material": 0,
                        "mode": 4,
                    }
                ],
            }
        ],
        "materials": [{"name": Path(sub.texture_1).stem}],
        "skins": [
            {
                "name": f"{mesh_name}_skin",
                "joints": list(range(1, joint_count + 1)),
                "skeleton": root_joints[0] + 1,
                "inverseBindMatrices": a_ibm,
            }
        ],
        "buffers": [{"byteLength": len(bin_buf)}],
        "bufferViews": views,
        "accessors": accessors,
    }
    json_bytes = json.dumps(gltf, separators=(",", ":")).encode("utf-8")
    while len(json_bytes) % 4:
        json_bytes += b" "
    total_len = 12 + 8 + len(json_bytes) + 8 + len(bin_buf)
    blob = (
        struct.pack("<III", 0x46546C67, 2, total_len)
        + struct.pack("<II", len(json_bytes), 0x4E4F534A)
        + json_bytes
        + struct.pack("<II", len(bin_buf), 0x004E4942)
        + bytes(bin_buf)
    )
    out_glb.parent.mkdir(parents=True, exist_ok=True)
    out_glb.write_bytes(blob)
    return {
        "joint_count": joint_count,
        "vertex_count": n,
        "blended_vertices": sum(1 for _, w in body_skin if sum(1 for x in w if x > 1e-3) > 1),
        "glb_bytes": len(blob),
    }


# ---------------------------------------------------------------------------------------------------------
# Loading + the Luau clip data.
# ---------------------------------------------------------------------------------------------------------


@dataclass
class RefereeSkeleton:
    body: SpmArmature
    light: SpmArmature
    body_skin: list[tuple[tuple[int, ...], tuple[float, ...]]]
    light_skin: list[tuple[tuple[int, ...], tuple[float, ...]]]


def load_referee_skeleton(spm_path: Path, spm: SpmMeshData) -> RefereeSkeleton:
    """Split the file-order skin table between the bird body and the traffic light submeshes."""
    arms = read_spm_armatures(spm_path)
    if len(arms) != 2:
        raise ValueError(f"{spm_path.name}: expected 2 armatures, found {len(arms)}")
    light, body = arms[LIGHT_ARMATURE], arms[BODY_ARMATURE]
    if len(light.joint_names) != 1 or light.joint_names[0] != "Bone":
        raise ValueError("armature 0 is expected to be the single traffic-light `Bone`")
    textures = [s.texture_1 for s in spm.submeshes]
    if textures != [BODY_TEXTURE, LIGHT_TEXTURE]:
        raise ValueError(f"unexpected thunderbird submeshes: {textures}")
    skin = body.vertex_skin
    n_body = len(spm.submeshes[0].positions_stk)
    n_light = len(spm.submeshes[1].positions_stk)
    if len(skin) != n_body + n_light:
        raise ValueError(f"skin has {len(skin)} entries for {n_body + n_light} vertices")
    body_skin, light_skin = skin[:n_body], skin[n_body:]
    for joints, weights in body_skin:
        if any(w > 0 and not body.joint_offset <= j < body.joint_offset + len(body.joint_names) for j, w in zip(joints, weights)):
            raise ValueError("a body vertex is skinned to a joint outside armature 1")
    for joints, weights in light_skin:
        if any(w > 1e-3 and j != light.joint_offset for j, w in zip(joints, weights)):
            raise ValueError("a traffic-light vertex is not rigidly bound to `Bone`")
    return RefereeSkeleton(body=body, light=light, body_skin=body_skin, light_skin=light_skin)


def build_body_submesh(spm: SpmMeshData) -> RbxSubmeshGeom:
    """Roblox-space bird body (already scaled by the caller, like every other item)."""
    return convert_submesh_to_rbx(spm.submeshes[0])


def _keys_bracketing(arm: SpmArmature, first: int, last: int) -> list[tuple[int, list[JointPose]]]:
    """Keyframes covering the loop [first, last], including the neighbours it interpolates from."""
    frames = arm.frames
    lo = max((i for i, (f, _) in enumerate(frames) if f <= first), default=0)
    hi = min((i for i, (f, _) in enumerate(frames) if f >= last), default=len(frames) - 1)
    return frames[lo : hi + 1]


def _clip_lines(keys: list[tuple[int, list[JointPose]]], indent: str) -> list[str]:
    out: list[str] = []
    for frame_index, poses in keys:
        out.append(f"{indent}{{")
        out.append(f"{indent}\tframe = {frame_index},")
        out.append(f"{indent}\tjoints = {{")
        for pose in poses:
            loc = ", ".join(lua_num(c) for c in pose.loc)
            rot = ", ".join(lua_num(c) for c in pose.rot)
            if any(abs(c - 1.0) > 1e-4 for c in pose.scale):
                scale = ", ".join(lua_num(c) for c in pose.scale)
                out.append(f"{indent}\t\t{{ loc = {{ {loc} }}, rot = {{ {rot} }}, scale = {{ {scale} }} }},")
            else:
                out.append(f"{indent}\t\t{{ loc = {{ {loc} }}, rot = {{ {rot} }} }},")
        out.append(f"{indent}\t}},")
        out.append(f"{indent}}},")
    return out


def emit_referee_anim_lua(
    skeleton: RefereeSkeleton,
    config: RefereeConfig,
    models_dir_name: str,
    out_lua: Path,
    revision: str,
) -> dict[str, Any]:
    """`RefereeAnimData.lua`: both armatures' bind pose and the keys of the start and rescue loops (STK space)."""

    def armature_block(name: str, arm: SpmArmature) -> list[str]:
        bind_idx = _bind_key_index(arm)
        names = ", ".join(f'"{n}"' for n in arm.joint_names)
        parents = ", ".join(str(p + 1) for p in arm.parents)  # 1-based, 0 = root
        lines = [
            f"RefereeAnimData.{name} = table.freeze({{",
            f"\tnames = table.freeze({{ {names} }}),",
            f"\tparents = table.freeze({{ {parents} }}), -- 1-based parent index, 0 for the root",
            "\t-- Bind pose (frame %d): the skin matrices are W_j(frame) * inverse(W_j(bind)) (sp_mesh.cpp:L148-L166)."
            % arm.bind_frame,
            "\tbind = table.freeze({",
        ]
        lines += _clip_lines([arm.frames[bind_idx]], "\t\t")
        lines += ["\t}) :: { FrameKey },", "\tstart = table.freeze({"]
        start_keys = _keys_bracketing(arm, config.first_start_frame, config.last_start_frame)
        lines += _clip_lines(start_keys, "\t\t")
        lines += ["\t}) :: { FrameKey },", "\trescue = table.freeze({"]
        rescue_keys = _keys_bracketing(arm, config.first_rescue_frame, config.last_rescue_frame)
        lines += _clip_lines(rescue_keys, "\t\t")
        lines += ["\t}) :: { FrameKey },", "})", ""]
        return lines

    out: list[str] = [
        "--!strict",
        "-- src/shared/items/RefereeAnimData.lua",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        f"-- AUTO-GENERATED by tools/stk2rbx/referee_emit.py from {models_dir_name}/thunderbird.spm and referee.xml (STK rev {revision}).",
        "-- Armature layout: lib/graphics_engine/include/ge_animation.hpp:L60-L145. Poses are STK space (Irrlicht, +Z forward):",
        "-- loc in metres (before the referee.xml scale), rot a unit quaternion { x, y, z, w }, optional scale (default 1, 1, 1).",
        "-- Only the keys that the start loop and the rescue loop interpolate between are kept (frames are keyframe indices).",
        "",
        "export type JointKey = { loc: { number }, rot: { number }, scale: { number }? }",
        "export type FrameKey = { frame: number, joints: { JointKey } }",
        "",
        "local RefereeAnimData = {}",
        "",
        "-- models/referee.xml",
        "RefereeAnimData.config = table.freeze({",
        f'\tmodel = "{config.model}",',
        f"\tfirstStartFrame = {config.first_start_frame},",
        f"\tlastStartFrame = {config.last_start_frame},",
        f"\tfirstRescueFrame = {config.first_rescue_frame},",
        f"\tlastRescueFrame = {config.last_rescue_frame},",
        "\tstartOffset = table.freeze({ %s }),"
        % ", ".join(lua_num(c) for c in config.start_offset),
        f"\tscale = {lua_num(config.scale)},",
        "\tstartRotation = table.freeze({ %s })," % ", ".join(lua_num(c) for c in config.start_rotation),
        "})",
        "",
        "-- Armature 1: the 30 joints that skin the bird (`Body`).",
    ]
    rest = load_bone_rest()
    if sorted(b["name"] for b in rest.bones) != sorted(skeleton.body.joint_names):
        raise ValueError("referee_bone_rest.json does not list the body armature joints")
    out += [
        "-- Roblox importer rest frames of the uploaded skinned body (tools/stk2rbx/data/referee_bone_rest.json): Bone.CFrame",
        "-- relative to the parent Bone (`parent` empty = the MeshPart), as x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22.",
        "RefereeAnimData.boneRest = table.freeze({",
        f'	meshId = "{rest.mesh_id}",',
        "	partCenter = table.freeze({ %s })," % ", ".join(lua_num(c) for c in rest.part_center),
        "	bones = table.freeze({",
    ]
    for b in rest.bones:
        out.append(
            '		{ name = "%s", parent = "%s", cf = { %s } },'
            % (b["name"], b["parent"], ", ".join(lua_num(c) for c in b["cf"]))
        )
    out += ["	}),", "})", ""]
    out += armature_block("body", skeleton.body)
    out += ["-- Armature 0: the single `Bone` that moves the rigid `TrafficLight`."]
    out += armature_block("light", skeleton.light)
    out += ["return RefereeAnimData", ""]
    out_lua.parent.mkdir(parents=True, exist_ok=True)
    out_lua.write_text("\n".join(out), encoding="utf-8")
    return {
        "body_start_keys": len(_keys_bracketing(skeleton.body, config.first_start_frame, config.last_start_frame)),
        "body_rescue_keys": len(_keys_bracketing(skeleton.body, config.first_rescue_frame, config.last_rescue_frame)),
        "light_start_keys": len(_keys_bracketing(skeleton.light, config.first_start_frame, config.last_start_frame)),
        "light_rescue_keys": len(_keys_bracketing(skeleton.light, config.first_rescue_frame, config.last_rescue_frame)),
    }
