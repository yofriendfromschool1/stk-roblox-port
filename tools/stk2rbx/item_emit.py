# SPDX-License-Identifier: GPL-3.0-or-later
"""Batch convert STK 1.5 item & powerup `.spm` meshes to Roblox `.glb` + `.model.json` at METERS_PER_STUD = 1.0."""

from __future__ import annotations

import json
import struct
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Optional

from .coords import METERS_PER_STUD, stk_to_rbx_size
from .kart_emit import (
    FLIP_Y180_MAT3,
    GlbNodeSpec,
    RbxSubmeshGeom,
    SpmMeshData,
    SpmSubmeshGeom,
    _bbox_from_points,
    _make_mesh_part,
    _part_metrics,
    convert_submesh_to_rbx,
    emit_kart_rbxmx,
    read_spm_mesh,
    verify_submesh_outward_winding,
    write_glb_scene,
)
from .rbx_emit import IDENTITY_MAT3, _encode_attributes
from .referee_emit import (
    emit_referee_anim_lua,
    load_referee_skeleton,
    read_referee_config,
    write_skinned_glb,
)
from .spm_armature import (
    SpmArmature,
    check_rigid_reuse,
    mat_apply,
    read_spm_armature,
    rigid_inverse,
    world_matrices_at_key,
)


@dataclass(frozen=True)
class ItemDef:
    item_id: str
    spm_file: str
    xml_key: str
    emit_model_json: bool = True
    scale: float = 1.0


AUTHORITATIVE_ITEMS: tuple[ItemDef, ...] = (
    ItemDef("gift-box", "gift-box.spm", "bonus-box", emit_model_json=True),
    ItemDef("banana", "banana.spm", "banana", emit_model_json=True),
    ItemDef("nitrotank-big", "nitrotank-big.spm", "nitro-big", emit_model_json=True),
    ItemDef("nitrotank-small", "nitrotank-small.spm", "nitro-small", emit_model_json=True),
    ItemDef("bubblegum", "bubblegum.spm", "bubblegum", emit_model_json=True),
    ItemDef("bubblegum-nolok", "bubblegum-nolok.spm", "bubblegum-nolok", emit_model_json=True),
    ItemDef("easter_egg", "easter_egg.spm", "easter-egg", emit_model_json=True),
    ItemDef("bowling", "bowling.spm", "bowling", emit_model_json=True),
    ItemDef("cake", "cake.spm", "cake", emit_model_json=True),
    ItemDef("anchor", "anchor.spm", "anchor", emit_model_json=True),
    ItemDef("rubber_ball", "rubber_ball.spm", "rubber-ball", emit_model_json=True),
    ItemDef("parachute", "parachute.spm", "parachute", emit_model_json=True),
    ItemDef("plunger", "plunger.spm", "plunger", emit_model_json=True),
    ItemDef("swatter", "swatter.spm", "swatter", emit_model_json=True),
    ItemDef("bomb", "bomb.spm", "bomb", emit_model_json=True),
    ItemDef("bubblegum_shield", "bubblegum_shield.spm", "bubblegum-shield", emit_model_json=True),
    ItemDef("referee", "thunderbird.spm", "referee", emit_model_json=True, scale=0.2),
    ItemDef("christmas_hat", "christmas_hat.spm", "christmas-hat", emit_model_json=True),
    ItemDef("easter_ears", "easter_ears.spm", "easter-ears", emit_model_json=True),
)

SUBMESH_FRIENDLY_NAMES: dict[str, str] = {
    "gift-box.png": "Box",
    "gift-loop.png": "Ribbon",
    "stk_mod_nitrobarrel.png": "Barrel",
    "stk_mod_nitrobottle.png": "Bottle",
    "stk_mod_nitrologo.png": "Logo",
    "thunderbird.png": "Body",
    "traffic_light.png": "TrafficLight",
}


def _subpart_name(texture_1: str, index: int, total: int) -> str:
    if total == 1:
        return "Main"
    mapped = SUBMESH_FRIENDLY_NAMES.get(texture_1.lower())
    if mapped:
        return mapped
    return f"Part_{index}"


def _split_bomb_spm(spm_path: Path, spm: SpmMeshData) -> list[tuple[str, SpmSubmeshGeom]]:
    """Split SPMA bomb.spm into rigid Body (261 tris) and Hand arrow (5 tris, joint 0)."""
    data = spm_path.read_bytes()
    off = 4  # sig(2) + byte2(1) + flags(1)
    flags = data[3]
    read_normal = bool(flags & 1)
    read_vcolor = bool(flags & 2)
    read_tangent = bool(flags & 4)
    off += 24  # header bbox
    mat_count = struct.unpack_from("<H", data, off)[0]
    off += 2
    mats: list[tuple[str, str]] = []
    for _ in range(mat_count):
        t1l = data[off]
        off += 1
        t1 = data[off : off + t1l].decode("utf-8", errors="replace")
        off += t1l
        t2l = data[off]
        off += 1
        t2 = data[off : off + t2l].decode("utf-8", errors="replace")
        off += t2l
        mats.append((t1, t2))
    sec_count = struct.unpack_from("<H", data, off)[0]
    off += 2
    hand_verts: set[int] = set()
    for _ in range(sec_count):
        mc = struct.unpack_from("<H", data, off)[0]
        off += 2
        for _ in range(mc):
            vc, ic, mid = struct.unpack_from("<IIH", data, off)
            off += 10
            t1, t2 = mats[mid]
            for vi in range(vc):
                off += 12
                if read_normal:
                    off += 4
                if read_vcolor:
                    ci = data[off]
                    off += 1
                    if ci != 128:
                        off += 3
                if len(t1) > 0:
                    off += 4
                    if len(t2) > 0:
                        off += 4
                    if read_tangent:
                        off += 4
                j = struct.unpack_from("<4h", data, off)
                off += 8
                w = struct.unpack_from("<4e", data, off)
                off += 8
                if any(jj == 0 and ww > 0.5 for jj, ww in zip(j, w)):
                    hand_verts.add(vi)
            idx_sz = 4 if vc > 65535 else (2 if vc > 255 else 1)
            off += ic * idx_sz

    src = spm.submeshes[0]

    def _extract(want_hand: bool) -> SpmSubmeshGeom:
        remap: dict[int, int] = {}
        pos: list[tuple[float, float, float]] = []
        nrm: list[tuple[float, float, float]] = []
        uvs: list[tuple[float, float]] = []
        idxs: list[int] = []
        for k in range(0, len(src.indices_stk), 3):
            tri = src.indices_stk[k : k + 3]
            is_hand = all(v in hand_verts for v in tri)
            if is_hand != want_hand:
                continue
            for v in tri:
                if v not in remap:
                    remap[v] = len(pos)
                    pos.append(src.positions_stk[v])
                    nrm.append(src.normals_stk[v])
                    uvs.append(src.uv1[v])
                idxs.append(remap[v])
        bmin, bmax = _bbox_from_points(pos)
        return SpmSubmeshGeom(
            submesh_index=1 if want_hand else 0,
            material_id=src.material_id,
            texture_1=src.texture_1,
            texture_2=src.texture_2,
            positions_stk=pos,
            normals_stk=nrm,
            uv1=uvs,
            indices_stk=idxs,
            bbox_min_stk=bmin,
            bbox_max_stk=bmax,
        )

    return [("Body", _extract(False)), ("Hand", _extract(True))]


SWATTER_JOINT_PART_NAMES: dict[int, str] = {0: "Arm", 1: "Hand", 2: "Swatter", 3: "SwatterHead"}
# Rigid-reuse tolerances for carrying swatter.spm parts into swatter_anim.spm's bind pose (spm_armature.check_rigid_reuse).
SWATTER_EXACT_JOINT_TOLERANCE_M = 1e-4
SWATTER_HAND_TOLERANCE_M = 0.02


def _split_swatter_spm(
    spm: SpmMeshData, arm: SpmArmature
) -> tuple[list[tuple[str, SpmSubmeshGeom]], int]:
    """Split skinned swatter.spm into one mesh per joint (Arm, Hand, Swatter, SwatterHead), in joint-local space.

    Vertices are carried by inverse(W_j(bind)) so that drawing a part with W_j(frame) reproduces STK's skin matrix
    W_j(frame) * inverse(W_j(bind)) (src/graphics/sp/sp_mesh.cpp:L148-L166), including keyframed joint scale.

    A triangle goes to the joint most of its vertices are primarily weighted to (ties: lowest joint index).
    Returns the named parts and the number of triangles whose vertices span more than one joint.
    """
    src = spm.submeshes[0]
    if len(spm.submeshes) != 1 or len(src.positions_stk) != len(arm.vertex_skin):
        raise ValueError("swatter.spm vertex data does not line up with its skin weights")
    to_local = [rigid_inverse(m) for m in world_matrices_at_key(arm, 0)]
    primary = [skin[0][0] for skin in arm.vertex_skin]
    buckets: dict[int, list[int]] = {j: [] for j in SWATTER_JOINT_PART_NAMES}
    straddling = 0
    for k in range(0, len(src.indices_stk), 3):
        tri = src.indices_stk[k : k + 3]
        joints = [primary[v] for v in tri]
        if len(set(joints)) > 1:
            straddling += 1
        owner = min(set(joints), key=lambda j: (-joints.count(j), j))
        buckets[owner].extend(tri)

    parts: list[tuple[str, SpmSubmeshGeom]] = []
    for joint, tri_indices in buckets.items():
        remap: dict[int, int] = {}
        pos: list[tuple[float, float, float]] = []
        nrm: list[tuple[float, float, float]] = []
        uvs: list[tuple[float, float]] = []
        idxs: list[int] = []
        for v in tri_indices:
            if v not in remap:
                remap[v] = len(pos)
                inv = to_local[joint]
                pos.append(mat_apply(inv, src.positions_stk[v]))
                nx, ny, nz = src.normals_stk[v]
                nrm.append(
                    (
                        inv[0][0] * nx + inv[0][1] * ny + inv[0][2] * nz,
                        inv[1][0] * nx + inv[1][1] * ny + inv[1][2] * nz,
                        inv[2][0] * nx + inv[2][1] * ny + inv[2][2] * nz,
                    )
                )
                uvs.append(src.uv1[v])
            idxs.append(remap[v])
        if not idxs:
            raise ValueError(f"swatter joint {joint} owns no triangles")
        bmin, bmax = _bbox_from_points(pos)
        parts.append(
            (
                SWATTER_JOINT_PART_NAMES[joint],
                SpmSubmeshGeom(
                    submesh_index=joint,
                    material_id=src.material_id,
                    texture_1=src.texture_1,
                    texture_2=src.texture_2,
                    positions_stk=pos,
                    normals_stk=nrm,
                    uv1=uvs,
                    indices_stk=idxs,
                    bbox_min_stk=bmin,
                    bbox_max_stk=bmax,
                ),
            )
        )
    return parts, straddling


def _lua_num(v: float) -> str:
    text = f"{v:.6f}".rstrip("0").rstrip(".")
    return "0" if text in ("", "-0") else text


def _emit_swatter_anim_lua(
    swatter: SpmArmature, anim: SpmArmature, models_dir_name: str, out_lua: Path, revision: str
) -> dict[str, Any]:
    """Validate that swatter.spm's parts can play swatter_anim.spm, then emit both clips as Luau data."""
    if swatter.joint_names != anim.joint_names or swatter.parents != anim.parents:
        raise ValueError("swatter and swatter_anim armatures differ")
    for arm in (swatter, anim):
        if arm.bind_frame != arm.frames[0][0]:
            raise ValueError("swatter clips are expected to bind at their first keyframe")
    # The part meshes are exported in swatter.spm joint-local space (inverse of its bind world matrix),
    # which is only a rigid inverse when that bind pose is unscaled.
    for pose in swatter.frames[0][1]:
        if any(abs(c - 1.0) > 1e-4 for c in pose.scale):
            raise ValueError("swatter.spm bind pose is expected to be unscaled")
    errors, blended = check_rigid_reuse(swatter, anim)
    for joint, err in errors.items():
        limit = SWATTER_HAND_TOLERANCE_M if joint == 1 else SWATTER_EXACT_JOINT_TOLERANCE_M
        if err > limit:
            raise ValueError(f"swatter_anim vertices drift {err:.5f} m from the swatter parts on joint {joint}")

    def clip(arm: SpmArmature) -> list[str]:
        out_lines: list[str] = []
        for frame_index, poses in arm.frames:
            out_lines.append(f"	{{ frame = {frame_index}, joints = {{")
            for pose in poses:
                loc = ", ".join(_lua_num(c) for c in pose.loc)
                rot = ", ".join(_lua_num(c) for c in pose.rot)
                if any(abs(c - 1.0) > 1e-4 for c in pose.scale):
                    scale = ", ".join(_lua_num(c) for c in pose.scale)
                    out_lines.append(f"		{{ loc = {{ {loc} }}, rot = {{ {rot} }}, scale = {{ {scale} }} }},")
                else:
                    out_lines.append(f"		{{ loc = {{ {loc} }}, rot = {{ {rot} }} }},")
            out_lines.append("	} },")
        return out_lines

    names = ", ".join(f'"{n}"' for n in swatter.joint_names)
    parents = ", ".join(str(p + 1) for p in swatter.parents)  # 1-based, 0 = root
    out: list[str] = [
        "--!strict",
        "-- src/shared/items/SwatterAnimData.lua",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        f"-- AUTO-GENERATED by tools/stk2rbx/item_emit.py from {models_dir_name}/swatter.spm and swatter_anim.spm (STK rev {revision}).",
        "-- Armature layout: lib/graphics_engine/include/ge_animation.hpp:L60-L145. Poses are STK space (Irrlicht, +Z forward):",
        "-- loc in metres, rot a unit quaternion { x, y, z, w }, optional scale (default 1, 1, 1). Frames are keyframe indices,",
        "-- interpolated as in ge_animation.hpp:L193-L242 and composed as W_j = W_parent * T * R * S (L51-L58, L246-L259).",
        "-- Part meshes are exported in swatter.spm joint-local space, so a part is drawn with W_j(frame) for either clip.",
        "",
        "export type JointKey = { loc: { number }, rot: { number }, scale: { number }? }",
        "export type FrameKey = { frame: number, joints: { JointKey } }",
        "",
        "local SwatterAnimData = {}",
        "",
        f"SwatterAnimData.names = table.freeze({{ {names} }})",
        f"SwatterAnimData.parents = table.freeze({{ {parents} }}) -- 1-based parent index, 0 for the root",
        "",
        "-- swatter.spm: bind pose = frame 0; played at 100 fps from TO_TARGET (swatter.cpp:L52, L204-L215).",
        "SwatterAnimData.swatter = table.freeze({",
    ]
    out += clip(swatter)
    out += [
        "}) :: { FrameKey }",
        "",
        "-- swatter_anim.spm: bomb removal, scrubbed at 25 fps (swatter.cpp:L144-L153).",
        "SwatterAnimData.bombRemoval = table.freeze({",
    ]
    out += clip(anim)
    out += ["}) :: { FrameKey }", "", "return SwatterAnimData", ""]
    out_lua.parent.mkdir(parents=True, exist_ok=True)
    out_lua.write_text("\n".join(out), encoding="utf-8")
    return {
        "rigid_reuse_max_error_m_by_joint": {SWATTER_JOINT_PART_NAMES[j]: round(e, 6) for j, e in sorted(errors.items())},
        "blended_vertices_skipped": blended,
    }


def _emit_bounds_lua(items_report: list[dict[str, Any]], out_lua: Path, revision: str) -> None:
    lines: list[str] = [
        "--!strict",
        "-- src/shared/items/ItemBoundsData.lua",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        f"-- AUTO-GENERATED by tools/stk2rbx/item_emit.py (METERS_PER_STUD = {METERS_PER_STUD}, rev {revision}).",
        "",
        "export type ItemSubmeshBounds = {",
        "\tsize: { number },",
        "\tcenter: { number },",
        "\ttexture: string,",
        "}",
        "",
        "local ItemBoundsData = {}",
        "",
        "ItemBoundsData.TOLERANCE_STUDS = 0.002",
        "",
        "ItemBoundsData.items = table.freeze({",
    ]
    for item in items_report:
        item_id = item["item_id"]
        lines.append(f'\t["{item_id}"] = table.freeze({{')
        for sp in item["subparts"]:
            clamped_size, _, _ = stk_to_rbx_size(*sp["size_studs"], min_studs=0.05)
            sx, sy, sz = clamped_size
            cx, cy, cz = sp["world_center_studs"]
            tex = sp["texture_1"].replace('"', '\\"')
            lines.append(f'\t\t["{sp["part_name"]}"] = table.freeze({{')
            lines.append(f"\t\t\tsize = table.freeze({{ {sx}, {sy}, {sz} }}),")
            lines.append(f"\t\t\tcenter = table.freeze({{ {cx}, {cy}, {cz} }}),")
            lines.append(f'\t\t\ttexture = "{tex}",')
            lines.append("\t\t}),")
        lines.append("\t}),")
    lines.append("}) :: { [string]: { [string]: ItemSubmeshBounds } }")
    lines.append("")
    lines.append("return ItemBoundsData")
    lines.append("")
    out_lua.parent.mkdir(parents=True, exist_ok=True)
    out_lua.write_text("\n".join(lines), encoding="utf-8")


def _build_item_model_json(
    item_entry: dict[str, Any],
    manifest_items: dict[str, Any],
    revision: str,
) -> dict[str, Any]:
    item_id = item_entry["item_id"]
    item_meta = manifest_items.get(item_id, {})
    parts_meta = item_meta.get("parts", {})
    children: list[dict[str, Any]] = []

    for sp in item_entry["subparts"]:
        sp_name = sp["part_name"]
        sp_pos = [round(v, 5) for v in sp["world_center_studs"]]
        sp_size, _, _ = stk_to_rbx_size(*sp["size_studs"], min_studs=0.05)
        p_meta = parts_meta.get(sp_name)
        if not (p_meta and p_meta.get("meshId")):
            raise ValueError(
                f"Missing uploaded meshId for {item_id}.{sp_name} in manifest (primitive Part fallback disabled)"
            )
        flip_y180 = bool(p_meta.get("importFlipY180", False))
        attrs: dict[str, Any] = {
            "GlbFile": sp["glb_file"],
            "SourceMaterial": sp["texture_1"],
            "VertexCount": sp["vertex_count"],
            "TriangleCount": sp["triangle_count"],
            "ImportFlipY180": flip_y180,
            "LocalPosX": sp_pos[0],
            "LocalPosY": sp_pos[1],
            "LocalPosZ": sp_pos[2],
        }
        if sp.get("skinned_joints"):
            # The runtime hydrator must load this part's Model asset: InsertService:CreateMeshPartAsync drops the importer's
            # Bones, so a part hydrated that way renders its bind pose and Bone.Transform deforms nothing.
            attrs["KartSkinned"] = True
            attrs["KartBoneCount"] = int(sp["skinned_joints"])
            model_asset_id = str(p_meta.get("modelAssetId", "") or "")
            if model_asset_id:
                attrs["KartModelAssetId"] = model_asset_id
        children.append(
            _make_mesh_part(
                name=sp_name,
                mesh_id=p_meta["meshId"],
                texture_id=p_meta.get("textureId", ""),
                size=sp_size,
                pos=sp_pos,
                orient=FLIP_Y180_MAT3 if flip_y180 else IDENTITY_MAT3,
                material=p_meta.get("robloxMaterial", "SmoothPlastic"),
                attributes=attrs,
            )
        )

    return {
        "ClassName": "Model",
        "Properties": {
            "Attributes": _encode_attributes(
                {
                    "ItemId": item_id,
                    "SourceModel": item_entry["spm_file"],
                    "XmlKey": item_entry["xml_key"],
                    "SourceRevision": revision,
                    "MetersPerStud": METERS_PER_STUD,
                    "HasUploadedMeshes": True,
                }
            )
        },
        "Children": children,
    }


def convert_items(
    models_dir: Path,
    out_glb_dir: Path,
    out_models_dir: Path,
    report_path: Path,
    out_bounds_lua: Optional[Path] = None,
    assets_manifest_path: Optional[Path] = None,
    revision: str = "18627",
    out_swatter_anim_lua: Optional[Path] = None,
    glb_only: bool = False,
    out_referee_anim_lua: Optional[Path] = None,
) -> dict[str, Any]:
    """Batch convert every authoritative STK 1.5 item `.spm` into `.glb`, report, and `.model.json`."""
    manifest_items: dict[str, Any] = {}
    if assets_manifest_path is not None and assets_manifest_path.is_file():
        manifest_doc = json.loads(assets_manifest_path.read_text(encoding="utf-8"))
        manifest_items = manifest_doc.get("items", {})

    out_glb_dir.mkdir(parents=True, exist_ok=True)
    out_models_dir.mkdir(parents=True, exist_ok=True)

    items_report: list[dict[str, Any]] = []
    swatter_extra: dict[str, Any] = {}
    referee_extra: dict[str, Any] = {}

    for item_def in AUTHORITATIVE_ITEMS:
        spm_path = models_dir / item_def.spm_file
        if not spm_path.is_file():
            raise FileNotFoundError(f"Missing authoritative item mesh: {spm_path}")

        spm = read_spm_mesh(spm_path)
        unsplit_bounds_subs: list[RbxSubmeshGeom] | None = None
        if item_def.scale != 1.0:
            sc = item_def.scale
            for s in spm.submeshes:
                s.positions_stk = [(x * sc, y * sc, z * sc) for (x, y, z) in s.positions_stk]
        if item_def.item_id == "bomb" and spm.mesh_format == "SPMA":
            named_stk = _split_bomb_spm(spm_path, spm)
            rbx_pairs: list[tuple[str, RbxSubmeshGeom]] = [
                (pname, convert_submesh_to_rbx(sub)) for (pname, sub) in named_stk
            ]
        elif item_def.item_id == "swatter" and spm.mesh_format == "SPMA":
            swatter_arm = read_spm_armature(spm_path)
            named_stk, straddling = _split_swatter_spm(spm, swatter_arm)
            rbx_pairs = [(pname, convert_submesh_to_rbx(sub)) for (pname, sub) in named_stk]
            # Parts are in joint-local space, so the whole-item size comes from the unsplit bind-pose mesh.
            unsplit_bounds_subs = [convert_submesh_to_rbx(spm.submeshes[0])]
            swatter_extra["straddling_triangles"] = straddling
            if out_swatter_anim_lua is not None:
                anim_path = models_dir / "swatter_anim.spm"
                swatter_extra.update(
                    _emit_swatter_anim_lua(
                        swatter_arm, read_spm_armature(anim_path), models_dir.name, out_swatter_anim_lua, revision
                    )
                )
        else:
            rbx_pairs = [
                (_subpart_name(s.texture_1, idx, len(spm.submeshes)), convert_submesh_to_rbx(s))
                for idx, s in enumerate(spm.submeshes)
            ]
        referee_skeleton = None
        if item_def.item_id == "referee" and spm.mesh_format == "SPMA":
            referee_skeleton = load_referee_skeleton(spm_path, spm)
            if out_referee_anim_lua is not None:
                referee_extra.update(
                    emit_referee_anim_lua(
                        referee_skeleton,
                        read_referee_config(models_dir / "referee.xml"),
                        models_dir.name,
                        out_referee_anim_lua,
                        revision,
                    )
                )
        rbx_subs: list[RbxSubmeshGeom] = [sub for (_, sub) in rbx_pairs]
        for sub in rbx_subs:
            verify_submesh_outward_winding(sub, max_opposed_ratio=0.10)

        item_sub_dir = out_glb_dir / item_def.item_id
        item_sub_dir.mkdir(parents=True, exist_ok=True)

        subparts: list[dict[str, Any]] = []
        for idx, (pname, sub) in enumerate(rbx_pairs):
            stem = pname.lower() if item_def.item_id in ("bomb", "swatter") else (Path(sub.texture_1).stem if sub.texture_1 else f"sub{idx}")
            glb_name = f"{item_def.item_id}_{idx}_{stem}.glb" if len(rbx_subs) > 1 else f"{item_def.item_id}.glb"
            if referee_skeleton is not None and pname == "Body":
                # The bird is skinned to the 30-joint armature; the traffic light stays a rigid mesh (referee.cpp:L95-L135).
                referee_extra["body_glb"] = write_skinned_glb(
                    sub, referee_skeleton.body, referee_skeleton.body_skin, item_sub_dir / glb_name, pname, item_def.scale
                )
            else:
                node = GlbNodeSpec(name=pname, translation_studs=(0.0, 0.0, 0.0), submeshes=[sub])
                write_glb_scene([node], item_sub_dir / glb_name, root_name=pname)
            metrics = _part_metrics([sub])
            metrics["part_name"] = pname
            metrics["texture_1"] = sub.texture_1
            metrics["glb_file"] = f"{item_def.item_id}/{glb_name}"
            if referee_skeleton is not None and pname == "Body":
                metrics["skinned_joints"] = len(referee_skeleton.body.joint_names)
            subparts.append(metrics)

        if len(rbx_subs) > 1 and item_def.item_id != "swatter":
            assembly_node = GlbNodeSpec(name=item_def.item_id, translation_studs=(0.0, 0.0, 0.0), submeshes=rbx_subs)
            write_glb_scene([assembly_node], item_sub_dir / f"{item_def.item_id}_assembly.glb", root_name=item_def.item_id)

        whole_metrics = _part_metrics(unsplit_bounds_subs or rbx_subs)
        entry: dict[str, Any] = {
            "item_id": item_def.item_id,
            "spm_file": item_def.spm_file,
            "xml_key": item_def.xml_key,
            "mesh_format": spm.mesh_format,
            "vertex_count": whole_metrics["vertex_count"],
            "triangle_count": whole_metrics["triangle_count"],
            "size_studs": whole_metrics["size_studs"],
            "local_bbox_min_studs": whole_metrics["local_bbox_min_studs"],
            "local_bbox_max_studs": whole_metrics["local_bbox_max_studs"],
            "textures": [s.texture_1 for s in rbx_subs],
            "subparts": subparts,
        }
        items_report.append(entry)

        if item_def.emit_model_json and not glb_only:
            model_doc = _build_item_model_json(entry, manifest_items, revision)
            (out_models_dir / f"{item_def.item_id}.rbxmx").write_text(
                emit_kart_rbxmx(item_def.item_id, model_doc), encoding="utf-8"
            )

    full_report = {
        "assets_revision": revision,
        "meters_per_stud": METERS_PER_STUD,
        "item_count": len(items_report),
        "items": items_report,
    }
    if swatter_extra:
        full_report["swatter"] = swatter_extra
    if referee_extra:
        full_report["referee"] = referee_extra
    report_path.parent.mkdir(parents=True, exist_ok=True)
    report_path.write_text(json.dumps(full_report, indent=2) + "\n", encoding="utf-8")

    if out_bounds_lua is not None:
        _emit_bounds_lua(items_report, out_bounds_lua, revision)

    return full_report
