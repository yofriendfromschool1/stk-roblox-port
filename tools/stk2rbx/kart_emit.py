# SPDX-License-Identifier: GPL-3.0-or-later
"""Parse STK 1.5 kart assets (`kart.xml`, `SPMN`/`SPMA` `.spm` meshes) and emit static assemblies.

Upstream citations (STK 1.5):
- `src/karts/kart_model.cpp:L125-L253, L426-L520, L624-L906` (`KartModel` loadInfo/attachModel/loadModels)
- `src/graphics/sp_mesh_loader.cpp:L255-L445, L554-L766` (`SPMeshLoader` SPMN/SPMA binary layout)
- `lib/graphics_engine/include/ge_animation.hpp:L43-L145` (`LocRotScale` and `Armature::read`)
- `data/official_karts.xml:L18` (Tux collision chassis dimensions `0.821 x 0.675 x 1.437`)
"""

from __future__ import annotations

import base64
import dataclasses
import json
import math
import struct
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape as _xml_escape
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any, Optional

from .coords import (
    METERS_PER_STUD,
    STUDS_PER_METER,
    flip_triangle_winding,
    stk_hpr_to_rbx_matrix,
    stk_to_rbx_normal,
    stk_to_rbx_pos,
    stk_to_rbx_size,
)
from .kart_anim import kart_anim_for_report
from .kart_skin import (
    GlbSkin,
    KartRig,
    SkeletonTable,
    analyze_rig,
    build_part_skin,
    static_skin_rows,
    build_skeleton_table,
    has_unweighted,
    driver_pivot_of,
    joint_node_dicts,
    local_skin_rows,
    pack_ibm,
)
from .rbx_emit import IDENTITY_MAT3, _encode_attributes, _make_part
from .xml_parser import MaterialData, parse_materials_xml

Vec2 = tuple[float, float]
Vec3 = tuple[float, float, float]

MIN_SKINNED_EXTENT_STUDS = 0.002

WHEEL_SLOTS = (
    ("front-left", "WheelFrontLeft"),
    ("front-right", "WheelFrontRight"),
    ("rear-left", "WheelRearLeft"),
    ("rear-right", "WheelRearRight"),
)

FLIP_Y180_MAT3 = [
    [-1.0, 0.0, 0.0],
    [0.0, 1.0, 0.0],
    [0.0, 0.0, -1.0],
]

BODY_TEXTURE_PART_NAMES = {
    "engine.png": "Body_Engine",
    "tuxkart.png": "Body_Chassis",
    "wheel.png": "Body_Steering",
}

OMITTED_UNVERIFIED_TEXTURES = {
    "",
    "gfxglow_white_a.png",
    "gfxglow_blue_a.png",
    "gfxglow_red_a.png",
    "stk_conelight_a.png",
    "stk_headlight_halo_a.png",
}

CC0_SUBSTITUTE_TEXTURES = {
    "stk_headlight_a.png": "cc0_headlight_lens.png",
    "stk_darkgraymetal_a.png": "cc0_dark_gray_metal.png",
    "stk_generic_sand_b.png": "cc0_generic_sand.png",
    "stktex_generic_underwaterrock_a.png": "cc0_underwater_rock.png",
}


def resolve_kart_texture_name(raw_tex: str) -> str:
    return CC0_SUBSTITUTE_TEXTURES.get(raw_tex.lower(), raw_tex)


def is_omitted_texture(raw_tex: str) -> bool:
    return raw_tex.strip().lower() in OMITTED_UNVERIFIED_TEXTURES


def is_omitted_submesh(sub: SpmSubmeshGeom, keep_untextured: bool) -> bool:
    """``keep_untextured`` (add-on karts): a submesh with no texture name is drawn, as STK draws it, and not dropped."""
    if keep_untextured and not sub.texture_1.strip():
        return False
    return is_omitted_texture(sub.texture_1)


# A wheel model is centred on its own origin and is about a quarter of a metre across. An author's leftover object far
# beyond that (earthglider's wheel file carries a 2 m cube 7.4 km away) is never visible in STK (the camera far plane
# culls it) but would stretch the wheel's bounds, radius and spin pivot. Any submesh further than this from the wheel
# origin is a stray. Roblox-side guard only: STK has no equivalent check (src/karts/kart_model.cpp wheel loading).
WHEEL_STRAY_DISTANCE_M = 25.0


def is_stray_wheel_submesh(sub: SpmSubmeshGeom) -> bool:
    """True when the whole submesh lies further than WHEEL_STRAY_DISTANCE_M from the wheel model's origin."""
    lo, hi = sub.bbox_min_stk, sub.bbox_max_stk
    nearest_sq = 0.0
    for axis in range(3):
        gap = max(lo[axis], -hi[axis], 0.0) if lo[axis] > 0.0 or hi[axis] < 0.0 else 0.0
        nearest_sq += gap * gap
    return nearest_sq > WHEEL_STRAY_DISTANCE_M * WHEEL_STRAY_DISTANCE_M


def convert_kart_submesh(sub: SpmSubmeshGeom, keep_untextured: bool) -> RbxSubmeshGeom:
    """`convert_submesh_to_rbx` plus the vertex colours of a kept untextured submesh.

    STK draws it as the white `unicolor_white` texture times the vertex colour, and a vertex without one is white
    (src/graphics/material_manager.cpp:L234-L235, src/graphics/sp_mesh_loader.cpp:L366-L388 (STK 1.5)).
    """
    rbx = convert_submesh_to_rbx(sub)
    if keep_untextured and not sub.texture_1.strip():
        rbx.texture_1 = ""
        rbx.colors = list(sub.vcolors_srgb or [(255, 255, 255)] * len(sub.positions_stk))
    return rbx


# --- Per-part render treatments -------------------------------------------------------------------------------------
# `MeshPart.TextureID` ignores PNG alpha and Roblox has no vertex-alpha blend, so an STK alpha-tested / alpha-blended
# kart submesh would draw as an opaque rectangle (Pidgin's feather strips, Puffy's canopy). Those parts instead get
#  * a pre-serialized `SurfaceAppearance` (AlphaMode = Transparency) when the shader is alphatest/alphablend and the
#    PNG carries an alpha channel (SurfaceAppearance.ColorMap is Plugin-only at runtime, so it must come from the .rbxmx);
#  * a flat `Transparency` of GLASS_TRANSPARENCY when the shader is alphablend but the PNG has no alpha channel
#    (STK blends those by vertex colour alpha, which Roblox cannot read): Puffy's windows and bubble water.
# Scope is limited to the karts below so a re-export never changes a kart nobody asked to touch.
TREATED_KARTS = frozenset({"kiki", "pidgin", "puffy", "wilber"})
GLASS_TRANSPARENCY = 0.6
ALPHA_SHADERS = frozenset({"alphatest", "alphablend"})
# (kart id, lower-case resolved texture) -> animation modes (KartAnimMath.Mode) in which the part is drawn; () = never.
#  * wilber: `stk_headLight_a.png` is the flat lens disc of each lamp; as an opaque white disc it floats in front of the
#    bumper (the CC0 substitute has no glow). The SpotLights (KartHeadlightData) already light the road.
#  * kiki: `PenTablet.png` is stowed flat under the seat in the bind and drive poses and only raised by her win / lose
#    clips (kiki.xml frames 245-607), so it is shown only then.
PROP_VISIBILITY: dict[tuple[str, str], tuple[str, ...]] = {
    ("wilber", "cc0_headlight_lens.png"): (),
    ("kiki", "pentablet.png"): ("win", "lose"),
}


# Skinned parts thinner than Roblox's 0.05-stud padding whose bones sit far from the part render displaced once the
# importer has skinned them: measured in Studio on the hydrated pidgin template, `Body_4` (the feather fan, 0.0093 studs
# thick, one `Kart` bone 0.35 studs below it) drew about 1.1 studs ABOVE the kart (thin dark-red slivers over Pidgin's
# head) while the very same mesh loaded without Bones sat on the rear deck. Such a part stays a plain static mesh (it is
# bound to the kart root only, so nothing is lost). Listed by (kart, lower-case texture); kiki's tablet and wilber's
# lens show the same symptom but are hidden by PROP_VISIBILITY and are left as they are.
STATIC_THIN_PARTS: frozenset[tuple[str, str]] = frozenset({("pidgin", "stktex_aztekfeather_a.png")})

# Textures whose alpha-test line upstream left commented out ("texture used for the 0.9 trailer",
# stk-assets/textures/materials.xml:L100-L106): Pidgin's tail-feather fan is built as flat opaque strips that only read
# as feathers with the cut-out, so the intended alphatest shader is applied.
FORCED_SHADERS: dict[str, str] = {"stktex_aztekfeather_a.png": "alphatest"}


def _shader_of(kart_dir: Path, texture: str, materials: list[MaterialData]) -> str:
    """STK shader of a texture: the kart's materials.xml first, then the shared textures/materials.xml."""
    key = texture.strip().lower()
    if key in FORCED_SHADERS:
        return FORCED_SHADERS[key]
    for m in materials:
        if m.name.strip().lower() == key:
            return m.shader
    shared = kart_dir.parent.parent / "textures" / "materials.xml"
    if shared.is_file():
        try:
            for m in parse_materials_xml(shared):
                if m.name.strip().lower() == key:
                    return m.shader
        except (ET.ParseError, ValueError):
            pass
    return "solid"


def _texture_file(kart_dir: Path, texture: str) -> Optional[Path]:
    for cand in (kart_dir / texture, kart_dir.parent.parent / "textures" / texture):
        if cand.is_file():
            return cand
    return None


def kart_part_treatment(
    kart_id: str, kart_dir: Path, texture: str, materials: list[MaterialData], source_texture: str = ""
) -> Optional[dict[str, Any]]:
    """Render treatment of one skinned kart part (see the block comment above); None = draw it as is.

    `texture` is the resolved name written to the model (a CC0 substitute may differ from the STK file);
    `source_texture` is the STK file name the shader and alpha channel are read from (defaults to `texture`).
    """
    if kart_id not in TREATED_KARTS:
        return None
    modes = PROP_VISIBILITY.get((kart_id, texture.strip().lower()))
    if modes is not None:
        out: dict[str, Any] = {"transparency": 1.0, "reason": "hidden prop" if not modes else "mode-only prop"}
        if modes:
            out["show_modes"] = list(modes)
        return out
    src = source_texture or texture
    shader = _shader_of(kart_dir, src, materials)
    if shader not in ALPHA_SHADERS:
        return None
    from .addon_sync import png_alpha_max  # lazy: addon_sync imports this module

    png = _texture_file(kart_dir, src)
    has_alpha = png is not None and png_alpha_max(png) is not None
    if has_alpha:
        return {"transparency": 0.0, "alpha_surface": True, "reason": f"{shader} cut-out"}
    if shader == "alphablend":
        return {"transparency": GLASS_TRANSPARENCY, "reason": "alphablend without alpha channel (glass)"}
    return None


def _parse_vec3(raw: Optional[str], default: Vec3 = (0.0, 0.0, 0.0)) -> Vec3:
    if not raw:
        return default
    parts = raw.replace(",", " ").split()
    if len(parts) < 3:
        return default
    return (float(parts[0]), float(parts[1]), float(parts[2]))


def _unpack_10bit_signed(val: int) -> float:
    val &= 0x3FF
    return (val - 1024) / 511.0 if val >= 512 else val / 511.0


def _sanitize_float(val: float, fallback: float = 0.0) -> float:
    return val if math.isfinite(val) else fallback


def _bbox_from_points(points: list[Vec3]) -> tuple[Vec3, Vec3]:
    if not points:
        return (0.0, 0.0, 0.0), (0.0, 0.0, 0.0)
    xs = [p[0] for p in points]
    ys = [p[1] for p in points]
    zs = [p[2] for p in points]
    return (min(xs), min(ys), min(zs)), (max(xs), max(ys), max(zs))


def _bbox_size(bmin: Vec3, bmax: Vec3) -> Vec3:
    return (bmax[0] - bmin[0], bmax[1] - bmin[1], bmax[2] - bmin[2])


def _bbox_center(bmin: Vec3, bmax: Vec3) -> Vec3:
    return (
        0.5 * (bmin[0] + bmax[0]),
        0.5 * (bmin[1] + bmax[1]),
        0.5 * (bmin[2] + bmax[2]),
    )


def _merge_bboxes(boxes: list[tuple[Vec3, Vec3]]) -> tuple[Vec3, Vec3]:
    if not boxes:
        return (0.0, 0.0, 0.0), (0.0, 0.0, 0.0)
    return (
        (min(b[0][0] for b in boxes), min(b[0][1] for b in boxes), min(b[0][2] for b in boxes)),
        (max(b[1][0] for b in boxes), max(b[1][1] for b in boxes), max(b[1][2] for b in boxes)),
    )


@dataclass
class WheelSpec:
    slot: str
    node_name: str
    position_m: Vec3
    model_file: str
    min_suspension_m: float = -0.07
    max_suspension_m: float = 0.20


@dataclass
class NitroEmitterSpec:
    name: str
    position_m: Vec3


@dataclass
class HeadlightSpec:
    position_m: Vec3
    rotation_deg: Vec3
    scale: Vec3
    bone: str
    model_file: str
    color_rgb: tuple[int, int, int] = (255, 245, 220)
    radius: float = 0.0
    energy: float = 0.0
    inner_cone_rad: float = 0.0
    outer_cone_rad: float = 0.0
    light_type: str = ""


@dataclass
class HatSpec:
    position_m: Vec3
    rotation_deg: Vec3
    scale: Vec3
    bone: str


@dataclass
class KartSpec:
    name: str
    version: int
    model_file: str
    icon_file: str
    minimap_icon_file: str
    shadow_file: str
    kart_type: str
    groups: str
    rgb: Vec3
    engine_sound: str
    animations: dict[str, int]
    wheels: list[WheelSpec]
    nitro_emitters: list[NitroEmitterSpec]
    headlights: list[HeadlightSpec]
    hat: Optional[HatSpec]
    exhaust_file: str
    skid_sound: str = ""  # <sounds><skid name=...>: "" = no node, "default" = global skid sfx, else the kart's own .ogg


@dataclass
class SpmArmatureInfo:
    bind_frame: int
    armature_count: int
    joint_used: int
    joint_total: int
    joint_names: list[str]
    parent_indices: list[int]
    keyframe_count: int
    keyframe_indices: list[int]


@dataclass
class SpmSubmeshGeom:
    submesh_index: int
    material_id: int
    texture_1: str
    texture_2: str
    positions_stk: list[Vec3]
    normals_stk: list[Vec3]
    uv1: list[Vec2]
    indices_stk: list[int]
    bbox_min_stk: Vec3
    bbox_max_stk: Vec3
    vcolors_srgb: Optional[list[tuple[int, int, int]]] = None
    uv2: Optional[list[Vec2]] = None


@dataclass
class SpmMeshData:
    file_name: str
    mesh_format: str
    version: int
    flags: int
    header_bbox_min_stk: Vec3
    header_bbox_max_stk: Vec3
    materials: list[tuple[str, str]]
    submeshes: list[SpmSubmeshGeom]
    bbox_min_stk: Vec3
    bbox_max_stk: Vec3
    armature: Optional[SpmArmatureInfo]


@dataclass
class RbxSubmeshGeom:
    texture_1: str
    texture_2: str
    positions_studs: list[Vec3]
    normals_rbx: list[Vec3]
    uv1: list[Vec2]
    indices_rbx: list[int]
    bbox_min_studs: Vec3
    bbox_max_studs: Vec3
    # Per-vertex (local joint indices, weights) when the part is exported with a skeleton (kart_skin.local_skin_rows).
    skin_rows: Optional[list[tuple[tuple[int, ...], tuple[float, ...]]]] = None
    # Per-vertex sRGB colours written as glTF COLOR_0 (an untextured, vertex-painted add-on mesh); Roblox keeps them
    # on the imported mesh and multiplies them by MeshPart.Color.
    colors: Optional[list[tuple[int, int, int]]] = None


def parse_kart_xml(kart_xml_path: Path) -> KartSpec:
    """Parse STK `kart.xml` (`src/karts/kart_model.cpp:L167-L253 (STK 1.5)`)."""
    root = ET.parse(kart_xml_path).getroot()

    sounds_el = root.find("sounds")
    engine_sound = sounds_el.get("engine", "small") if sounds_el is not None else "small"
    skid_el = sounds_el.find("skid") if sounds_el is not None else None
    skid_sound = (skid_el.get("name", "") if skid_el is not None else "").strip()

    animations: dict[str, int] = {}
    anim_el = root.find("animations")
    if anim_el is not None:
        for k, v in anim_el.attrib.items():
            animations[k] = int(v)

    wheels: list[WheelSpec] = []
    wheels_el = root.find("wheels")
    if wheels_el is not None:
        for slot, node_name in WHEEL_SLOTS:
            w_el = wheels_el.find(slot)
            if w_el is None:
                continue
            wheels.append(
                WheelSpec(
                    slot=slot,
                    node_name=node_name,
                    position_m=_parse_vec3(w_el.get("position")),
                    model_file=w_el.get("model", ""),
                    min_suspension_m=float(w_el.get("min-suspension", "-0.07")),
                    max_suspension_m=float(w_el.get("max-suspension", "0.20")),
                )
            )

    nitro_emitters: list[NitroEmitterSpec] = []
    nitro_el = root.find("nitro-emitter")
    if nitro_el is not None:
        for tag in ("nitro-emitter-a", "nitro-emitter-b"):
            ne = nitro_el.find(tag)
            if ne is not None:
                nitro_emitters.append(
                    NitroEmitterSpec(name=tag, position_m=_parse_vec3(ne.get("position")))
                )

    headlights: list[HeadlightSpec] = []
    hl_el = root.find("headlights")
    if hl_el is not None:
        for obj in hl_el.findall("object"):
            raw_color = obj.get("color")
            if raw_color:
                c_parts = [int(float(p)) for p in raw_color.replace(",", " ").split()[:3]]
                color_rgb = (
                    max(0, min(255, c_parts[0])) if len(c_parts) > 0 else 255,
                    max(0, min(255, c_parts[1])) if len(c_parts) > 1 else 245,
                    max(0, min(255, c_parts[2])) if len(c_parts) > 2 else 220,
                )
            else:
                color_rgb = (255, 245, 220)
            headlights.append(
                HeadlightSpec(
                    position_m=_parse_vec3(obj.get("position")),
                    rotation_deg=_parse_vec3(obj.get("rotation")),
                    scale=_parse_vec3(obj.get("scale"), (1.0, 1.0, 1.0)),
                    bone=obj.get("bone", ""),
                    model_file=obj.get("model", ""),
                    color_rgb=color_rgb,
                    radius=float(obj.get("radius", "0.0") or "0.0"),
                    energy=float(obj.get("energy", "0.0") or "0.0"),
                    inner_cone_rad=float(obj.get("inner-cone", "0.0") or "0.0"),
                    outer_cone_rad=float(obj.get("outer-cone", "0.0") or "0.0"),
                    light_type=(obj.get("type") or "").strip().lower(),
                )
            )

    hat: Optional[HatSpec] = None
    hat_el = root.find("hat")
    if hat_el is not None:
        hat = HatSpec(
            position_m=_parse_vec3(hat_el.get("position")),
            rotation_deg=_parse_vec3(hat_el.get("rotation")),
            scale=_parse_vec3(hat_el.get("scale"), (1.0, 1.0, 1.0)),
            bone=hat_el.get("bone", ""),
        )

    exhaust_el = root.find("exhaust")
    exhaust_file = exhaust_el.get("file", "") if exhaust_el is not None else ""

    return KartSpec(
        name=root.get("name", kart_xml_path.parent.name),
        version=int(root.get("version", "0")),
        model_file=root.get("model-file", ""),
        icon_file=root.get("icon-file", ""),
        minimap_icon_file=root.get("minimap-icon-file", ""),
        shadow_file=root.get("shadow-file", ""),
        kart_type=root.get("type", "medium"),
        groups=root.get("groups", "standard"),
        rgb=_parse_vec3(root.get("rgb"), (1.0, 1.0, 1.0)),
        engine_sound=engine_sound,
        skid_sound=skid_sound,
        animations=animations,
        wheels=wheels,
        nitro_emitters=nitro_emitters,
        headlights=headlights,
        hat=hat,
        exhaust_file=exhaust_file,
    )


def read_spm_mesh(spm_path: Path, frame: int = 0) -> SpmMeshData:
    """Read STK binary `.spm` (both static `SPMN` and skinned `SPMA` straight-pose geometry).

    A legacy Blitz3D file (by its `BB3D` magic, whatever its name) is read by `b3d_reader` into the same structure,
    posed at animation ``frame`` when it is skinned (`.spm` geometry is stored in its straight pose).

    Mirrors `src/graphics/sp_mesh_loader.cpp:L255-L445, L554-L715 (STK 1.5)` and
    `lib/graphics_engine/include/ge_animation.hpp:L60-L145 (STK 1.5)`.
    """
    data = spm_path.read_bytes()
    if data[:4] == b"BB3D":
        from .b3d_reader import read_b3d_mesh

        return read_b3d_mesh(spm_path, data, frame)
    if len(data) < 32 or data[:2] != b"SP":
        raise ValueError(f"{spm_path.name}: expected 'SP' header")

    header_byte = data[2]
    version = header_byte >> 3
    if version != 1:
        raise ValueError(f"{spm_path.name}: unsupported SPM version {version}")

    type_code = header_byte & ~0x08
    if type_code == 0:
        raise ValueError(f"{spm_path.name}: SPMS space-partitioned mesh unsupported")
    mesh_format = "SPMA" if type_code == 1 else "SPMN"
    is_skinned = type_code == 1

    flags = data[3]
    read_normal = bool(flags & 0x01)
    read_vcolor = bool((flags >> 1) & 0x01)
    read_tangent = bool((flags >> 2) & 0x01)

    off = 4
    hx0, hy0, hz0, hx1, hy1, hz1 = struct.unpack_from("<6f", data, off)
    off += 24

    mat_count = struct.unpack_from("<H", data, off)[0]
    off += 2
    materials: list[tuple[str, str]] = []
    raw_uv_flags: list[tuple[bool, bool]] = []
    for _ in range(mat_count):
        l1 = data[off]
        off += 1
        raw1 = data[off : off + l1] if l1 > 0 else b""
        t1 = raw1.split(b"\x00", 1)[0].decode("utf-8", errors="replace") if l1 > 0 else ""
        off += l1
        l2 = data[off]
        off += 1
        raw2 = data[off : off + l2] if l2 > 0 else b""
        t2 = raw2.split(b"\x00", 1)[0].decode("utf-8", errors="replace") if l2 > 0 else ""
        off += l2
        materials.append((t1, t2))
        raw_uv_flags.append((l1 > 0, l2 > 0))

    sector_count = struct.unpack_from("<H", data, off)[0]
    off += 2
    submeshes: list[SpmSubmeshGeom] = []

    for _ in range(sector_count):
        sub_count = struct.unpack_from("<H", data, off)[0]
        off += 2
        for _ in range(sub_count):
            v_count, i_count, mat_id = struct.unpack_from("<IIH", data, off)
            off += 10
            if mat_id >= len(materials):
                raise ValueError(f"{spm_path.name}: invalid material id {mat_id}")
            tex1, tex2 = materials[mat_id]
            uv_one, uv_two = raw_uv_flags[mat_id]

            positions: list[Vec3] = []
            normals: list[Vec3] = []
            uv1_list: list[Vec2] = []
            uv2_list: list[Vec2] = []
            vcolors: list[tuple[int, int, int]] = []

            for _ in range(v_count):
                px, py, pz = struct.unpack_from("<fff", data, off)
                off += 12
                positions.append((px, py, pz))

                if read_normal:
                    pn = struct.unpack_from("<I", data, off)[0]
                    off += 4
                    normals.append(
                        (
                            _unpack_10bit_signed(pn),
                            _unpack_10bit_signed(pn >> 10),
                            _unpack_10bit_signed(pn >> 20),
                        )
                    )
                else:
                    normals.append((0.0, 1.0, 0.0))

                # src/graphics/sp_mesh_loader.cpp:L366-L388 (STK 1.5)
                if read_vcolor:
                    ci = data[off]
                    off += 1
                    if ci == 128:
                        vcolors.append((255, 255, 255))
                    else:
                        vcolors.append((data[off], data[off + 1], data[off + 2]))
                        off += 3

                if uv_one:
                    u, v = struct.unpack_from("<ee", data, off)
                    off += 4
                    uv1_list.append((_sanitize_float(u), _sanitize_float(v)))
                    if uv_two:
                        u2, v2 = struct.unpack_from("<ee", data, off)
                        off += 4
                        uv2_list.append((_sanitize_float(u2), _sanitize_float(v2)))
                    if read_tangent:
                        off += 4
                else:
                    uv1_list.append((0.0, 0.0))

                if is_skinned:
                    # 4x int16 joint_idx + 4x float16 weights (sp_mesh_loader.cpp:L405-L418)
                    off += 16

            idx_fmt = "<I" if v_count > 65535 else ("<H" if v_count > 255 else "<B")
            idx_sz = struct.calcsize(idx_fmt)
            indices = [struct.unpack_from(idx_fmt, data, off + k * idx_sz)[0] for k in range(i_count)]
            off += i_count * idx_sz

            s_min, s_max = _bbox_from_points(positions)
            submeshes.append(
                SpmSubmeshGeom(
                    submesh_index=len(submeshes),
                    material_id=mat_id,
                    texture_1=tex1,
                    texture_2=tex2,
                    positions_stk=positions,
                    normals_stk=normals,
                    uv1=uv1_list,
                    indices_stk=indices,
                    bbox_min_stk=s_min,
                    bbox_max_stk=s_max,
                    vcolors_srgb=vcolors if read_vcolor else None,
                    uv2=uv2_list if (uv_one and uv_two) else None,
                )
            )

    armature: Optional[SpmArmatureInfo] = None
    if is_skinned and off < len(data):
        arm_count, bind_frame = struct.unpack_from("<BH", data, off)
        off += 3
        all_names: list[str] = []
        all_parents: list[int] = []
        all_kf_indices: list[int] = []
        total_used = 0
        total_joints = 0
        max_kf_count = 0
        for _ in range(arm_count):
            j_used, j_total = struct.unpack_from("<HH", data, off)
            off += 4
            total_used += j_used
            total_joints += j_total
            for _ in range(j_total):
                nlen = data[off]
                off += 1
                all_names.append(data[off : off + nlen].decode("utf-8", errors="replace"))
                off += nlen
            # m_joint_matrices (LocRotScale = 10 floats = 40 bytes per joint)
            off += j_total * 40
            parents = list(struct.unpack_from(f"<{j_total}h", data, off))
            off += j_total * 2
            all_parents.extend(parents)
            kf_count = struct.unpack_from("<H", data, off)[0]
            off += 2
            max_kf_count = max(max_kf_count, kf_count)
            for _ in range(kf_count):
                kf_idx = struct.unpack_from("<H", data, off)[0]
                off += 2
                all_kf_indices.append(kf_idx)
                off += j_total * 40
        armature = SpmArmatureInfo(
            bind_frame=bind_frame,
            armature_count=arm_count,
            joint_used=total_used,
            joint_total=total_joints,
            joint_names=all_names,
            parent_indices=all_parents,
            keyframe_count=max_kf_count,
            keyframe_indices=all_kf_indices,
        )

    g_min, g_max = _merge_bboxes([(s.bbox_min_stk, s.bbox_max_stk) for s in submeshes])
    return SpmMeshData(
        file_name=spm_path.name,
        mesh_format=mesh_format,
        version=version,
        flags=flags,
        header_bbox_min_stk=(hx0, hy0, hz0),
        header_bbox_max_stk=(hx1, hy1, hz1),
        materials=materials,
        submeshes=submeshes,
        bbox_min_stk=g_min,
        bbox_max_stk=g_max,
        armature=armature,
    )


def convert_submesh_to_rbx(sub: SpmSubmeshGeom) -> RbxSubmeshGeom:
    """Transform STK submesh geometry to Roblox space (`S = diag(1, 1, -1)` + winding flip)."""
    positions_studs: list[Vec3] = [
        (x * STUDS_PER_METER, y * STUDS_PER_METER, -z * STUDS_PER_METER)
        for (x, y, z) in sub.positions_stk
    ]
    normals_rbx: list[Vec3] = [stk_to_rbx_normal(*n) for n in sub.normals_stk]
    indices_rbx = flip_triangle_winding(sub.indices_stk)
    bmin, bmax = _bbox_from_points(positions_studs)
    return RbxSubmeshGeom(
        texture_1=sub.texture_1,
        texture_2=sub.texture_2,
        positions_studs=positions_studs,
        normals_rbx=normals_rbx,
        uv1=list(sub.uv1),
        indices_rbx=indices_rbx,
        bbox_min_studs=bmin,
        bbox_max_studs=bmax,
    )


def verify_submesh_outward_winding(sub_rbx: RbxSubmeshGeom, max_opposed_ratio: float = 0.05) -> None:
    """Assert Z-reflected + flipped triangles face outward along vertex normals."""
    vs = sub_rbx.positions_studs
    ns = sub_rbx.normals_rbx
    idxs = sub_rbx.indices_rbx
    checked = 0
    all_opposed = 0
    for k in range(0, len(idxs), 3):
        i0, i1, i2 = idxs[k], idxs[k + 1], idxs[k + 2]
        p0, p1, p2 = vs[i0], vs[i1], vs[i2]
        e1 = (p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2])
        e2 = (p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2])
        cx = e1[1] * e2[2] - e1[2] * e2[1]
        cy = e1[2] * e2[0] - e1[0] * e2[2]
        cz = e1[0] * e2[1] - e1[1] * e2[0]
        area = 0.5 * math.sqrt(cx * cx + cy * cy + cz * cz)
        if area < 1e-7:
            continue
        checked += 1
        if all(cx * ns[idx][0] + cy * ns[idx][1] + cz * ns[idx][2] < 0.0 for idx in (i0, i1, i2)):
            all_opposed += 1
    if checked > 0 and (all_opposed / checked) > max_opposed_ratio:
        raise AssertionError(
            f"Submesh {sub_rbx.texture_1}: {all_opposed}/{checked} triangles oppose vertex normals"
        )


def rebuild_opposed_normals(
    sub_rbx: RbxSubmeshGeom, repaired: Optional[list[str]], max_opposed_ratio: float = 0.05
) -> RbxSubmeshGeom:
    """`verify_submesh_outward_winding`, with a repair for third-party add-ons.

    STK culls by winding and uses normals only for lighting, so an add-on whose stored normals point the other way
    still draws. With a ``repaired`` list the normals are rebuilt from the winding and the texture is recorded; without
    one (official assets) the mismatch stays an error."""
    try:
        verify_submesh_outward_winding(sub_rbx, max_opposed_ratio=max_opposed_ratio)
        return sub_rbx
    except AssertionError:
        if repaired is None:
            raise
    vs, idxs = sub_rbx.positions_studs, sub_rbx.indices_rbx
    sums = [[0.0, 0.0, 0.0] for _ in vs]
    for k in range(0, len(idxs), 3):
        p0, p1, p2 = vs[idxs[k]], vs[idxs[k + 1]], vs[idxs[k + 2]]
        e1 = (p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2])
        e2 = (p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2])
        face = (e1[1] * e2[2] - e1[2] * e2[1], e1[2] * e2[0] - e1[0] * e2[2], e1[0] * e2[1] - e1[1] * e2[0])
        for i in idxs[k : k + 3]:
            for axis in range(3):
                sums[i][axis] += face[axis]
    normals: list[Vec3] = []
    for total, old in zip(sums, sub_rbx.normals_rbx):
        length = math.sqrt(total[0] ** 2 + total[1] ** 2 + total[2] ** 2)
        normals.append((total[0] / length, total[1] / length, total[2] / length) if length > 1e-12 else old)
    repaired.append(sub_rbx.texture_1 or "untextured")
    return dataclasses.replace(sub_rbx, normals_rbx=normals)


@dataclass
class GlbNodeSpec:
    name: str
    translation_studs: Vec3
    submeshes: list[RbxSubmeshGeom]
    skin: Optional[GlbSkin] = None


def write_glb_scene(
    nodes: list[GlbNodeSpec],
    out_glb: Path,
    root_name: str = "Tux",
) -> None:
    """Write a multi-node / multi-primitive binary glTF 2.0 `.glb` file."""
    bin_buf = bytearray()
    buffer_views: list[dict[str, Any]] = []
    accessors: list[dict[str, Any]] = []
    gltf_meshes: list[dict[str, Any]] = []
    material_map: dict[str, int] = {}
    gltf_materials: list[dict[str, Any]] = []

    def _pad4() -> None:
        while len(bin_buf) % 4 != 0:
            bin_buf.append(0)

    def _get_mat_id(tex_name: str) -> int:
        key = tex_name or "default"
        if key not in material_map:
            material_map[key] = len(gltf_materials)
            gltf_materials.append({"name": Path(key).stem if "." in key else key})
        return material_map[key]

    def _append_view(raw: bytes, target: int) -> int:
        _pad4()
        offset = len(bin_buf)
        bin_buf.extend(raw)
        bv_idx = len(buffer_views)
        buffer_views.append(
            {
                "buffer": 0,
                "byteOffset": offset,
                "byteLength": len(raw),
                "target": target,
            }
        )
        return bv_idx

    mesh_nodes: list[dict[str, Any]] = []
    for node in nodes:
        primitives: list[dict[str, Any]] = []
        for sub in node.submeshes:
            pos_raw = bytearray()
            norm_raw = bytearray()
            uv_raw = bytearray()
            for (px, py, pz), (nx, ny, nz), (u, v) in zip(
                sub.positions_studs, sub.normals_rbx, sub.uv1
            ):
                pos_raw.extend(struct.pack("<3f", px, py, pz))
                norm_raw.extend(struct.pack("<3f", nx, ny, nz))
                uv_raw.extend(struct.pack("<2f", u, v))

            use_u32 = len(sub.positions_studs) > 65535
            idx_raw = bytearray()
            idx_fmt = "<I" if use_u32 else "<H"
            for idx in sub.indices_rbx:
                idx_raw.extend(struct.pack(idx_fmt, idx))

            bv_pos = _append_view(bytes(pos_raw), 34962)
            bv_norm = _append_view(bytes(norm_raw), 34962)
            bv_uv = _append_view(bytes(uv_raw), 34962)
            bv_idx = _append_view(bytes(idx_raw), 34963)

            acc_pos = len(accessors)
            accessors.append(
                {
                    "bufferView": bv_pos,
                    "componentType": 5126,
                    "count": len(sub.positions_studs),
                    "type": "VEC3",
                    "min": [round(x, 6) for x in sub.bbox_min_studs],
                    "max": [round(x, 6) for x in sub.bbox_max_studs],
                }
            )
            acc_norm = len(accessors)
            accessors.append(
                {
                    "bufferView": bv_norm,
                    "componentType": 5126,
                    "count": len(sub.normals_rbx),
                    "type": "VEC3",
                }
            )
            acc_uv = len(accessors)
            accessors.append(
                {
                    "bufferView": bv_uv,
                    "componentType": 5126,
                    "count": len(sub.uv1),
                    "type": "VEC2",
                }
            )
            acc_idx = len(accessors)
            accessors.append(
                {
                    "bufferView": bv_idx,
                    "componentType": 5125 if use_u32 else 5123,
                    "count": len(sub.indices_rbx),
                    "type": "SCALAR",
                }
            )

            attributes: dict[str, int] = {
                "POSITION": acc_pos,
                "NORMAL": acc_norm,
                "TEXCOORD_0": acc_uv,
            }
            if sub.colors is not None:
                if len(sub.colors) != len(sub.positions_studs):
                    raise ValueError(f"{node.name}: vertex colours need one entry per vertex")
                col_raw = bytearray()
                for r, g, b in sub.colors:
                    col_raw.extend(struct.pack("<4B", r, g, b, 255))
                attributes["COLOR_0"] = len(accessors)
                accessors.append(
                    {
                        "bufferView": _append_view(bytes(col_raw), 34962),
                        "componentType": 5121,
                        "normalized": True,
                        "count": len(sub.colors),
                        "type": "VEC4",
                    }
                )
            if node.skin is not None:
                if sub.skin_rows is None or len(sub.skin_rows) != len(sub.positions_studs):
                    raise ValueError(f"{node.name}: skinned part needs one skin row per vertex")
                joints_raw = bytearray()
                weights_raw = bytearray()
                for joints, weights in sub.skin_rows:
                    joints_raw.extend(struct.pack("<4B", *joints))
                    weights_raw.extend(struct.pack("<4f", *weights))
                acc_joints = len(accessors)
                accessors.append(
                    {
                        "bufferView": _append_view(bytes(joints_raw), 34962),
                        "componentType": 5121,
                        "count": len(sub.skin_rows),
                        "type": "VEC4",
                    }
                )
                acc_weights = len(accessors)
                accessors.append(
                    {
                        "bufferView": _append_view(bytes(weights_raw), 34962),
                        "componentType": 5126,
                        "count": len(sub.skin_rows),
                        "type": "VEC4",
                    }
                )
                attributes["JOINTS_0"] = acc_joints
                attributes["WEIGHTS_0"] = acc_weights

            primitives.append(
                {
                    "attributes": attributes,
                    "indices": acc_idx,
                    "material": _get_mat_id(sub.texture_1),
                    "mode": 4,
                }
            )

        mesh_idx = len(gltf_meshes)
        gltf_meshes.append({"name": node.name, "primitives": primitives})
        node_dict: dict[str, Any] = {"name": node.name, "mesh": mesh_idx}
        if any(abs(c) > 1e-7 for c in node.translation_studs):
            node_dict["translation"] = [round(c, 6) for c in node.translation_studs]
        if node.skin is not None:
            node_dict["skin"] = 0
        mesh_nodes.append(node_dict)

    skin_json: list[dict[str, Any]] = []
    scene_roots: list[int] = [0]
    skinned = len(nodes) == 1 and nodes[0].skin is not None
    if len(nodes) > 1 and any(n.skin is not None for n in nodes):
        raise ValueError("a skinned part must be written as a single-node glb")
    if skinned:
        part_skin = nodes[0].skin
        assert part_skin is not None
        if part_skin.joint_count > 255:
            raise ValueError("JOINTS_0 is written as UNSIGNED_BYTE")
        ibm_view = _append_view(pack_ibm(part_skin), 0)
        del buffer_views[ibm_view]["target"]
        ibm_acc = len(accessors)
        accessors.append(
            {"bufferView": ibm_view, "componentType": 5126, "count": part_skin.joint_count, "type": "MAT4"}
        )
        first_joint_node = 1  # node 0 is the mesh node
        joint_nodes = joint_node_dicts(part_skin, first_joint_node)
        mesh_nodes.extend(joint_nodes)
        scene_roots.extend(first_joint_node + j for j, p in enumerate(part_skin.parents) if p < 0)
        skin_json = [
            {
                "name": f"{nodes[0].name}_skin",
                "joints": [first_joint_node + j for j in range(part_skin.joint_count)],
                "inverseBindMatrices": ibm_acc,
            }
        ]

    _pad4()
    if len(nodes) == 1 and root_name == nodes[0].name:
        gltf_nodes = mesh_nodes
    else:
        child_indices = list(range(1, len(mesh_nodes) + 1))
        gltf_nodes = [{"name": root_name, "children": child_indices}] + mesh_nodes

    gltf: dict[str, Any] = {
        "asset": {"version": "2.0", "generator": "OpenKart-stk2rbx-kart_emit"},
        "scene": 0,
        "scenes": [{"nodes": scene_roots}],
        "nodes": gltf_nodes,
        "meshes": gltf_meshes,
        "materials": gltf_materials,
        "buffers": [{"byteLength": len(bin_buf)}],
        "bufferViews": buffer_views,
        "accessors": accessors,
    }
    if skin_json:
        gltf["skins"] = skin_json

    json_bytes = json.dumps(gltf, separators=(",", ":")).encode("utf-8")
    while len(json_bytes) % 4 != 0:
        json_bytes += b" "

    total_len = 12 + 8 + len(json_bytes) + 8 + len(bin_buf)
    header = struct.pack("<III", 0x46546C67, 2, total_len)
    json_chunk = struct.pack("<II", len(json_bytes), 0x4E4F534A) + json_bytes
    bin_chunk = struct.pack("<II", len(bin_buf), 0x004E4942) + bytes(bin_buf)

    out_glb.parent.mkdir(parents=True, exist_ok=True)
    out_glb.write_bytes(header + json_chunk + bin_chunk)


def _split_body_and_driver(
    kart_id: str,
    rbx_submeshes: list[RbxSubmeshGeom],
) -> tuple[list[RbxSubmeshGeom], list[RbxSubmeshGeom]]:
    """Split main kart SPMA mesh into driver (`*_body.png`) vs kart body submeshes."""
    driver_tex = f"{kart_id.lower()}_body.png"
    driver = [s for s in rbx_submeshes if s.texture_1.lower() == driver_tex]
    body = [s for s in rbx_submeshes if s.texture_1.lower() != driver_tex]
    if not body and driver:
        return driver, []
    return body, driver


def _mean_vcolor_rgb(vcolors: Optional[list[tuple[int, int, int]]]) -> Optional[list[int]]:
    if not vcolors:
        return None
    n = len(vcolors)
    r = round(sum(c[0] for c in vcolors) / n)
    g = round(sum(c[1] for c in vcolors) / n)
    b = round(sum(c[2] for c in vcolors) / n)
    if (r, g, b) == (255, 255, 255):
        return None
    return [max(0, min(255, r)), max(0, min(255, g)), max(0, min(255, b))]


def _part_metrics(submeshes: list[RbxSubmeshGeom], origin_studs: Vec3 = (0.0, 0.0, 0.0)) -> dict[str, Any]:
    bmin, bmax = _merge_bboxes([(s.bbox_min_studs, s.bbox_max_studs) for s in submeshes])
    world_min = (bmin[0] + origin_studs[0], bmin[1] + origin_studs[1], bmin[2] + origin_studs[2])
    world_max = (bmax[0] + origin_studs[0], bmax[1] + origin_studs[1], bmax[2] + origin_studs[2])
    return {
        "vertex_count": sum(len(s.positions_studs) for s in submeshes),
        "triangle_count": sum(len(s.indices_rbx) // 3 for s in submeshes),
        "materials": [s.texture_1 for s in submeshes],
        "local_bbox_min_studs": [round(v, 5) for v in bmin],
        "local_bbox_max_studs": [round(v, 5) for v in bmax],
        "size_studs": [round(v, 5) for v in _bbox_size(bmin, bmax)],
        "world_bbox_min_studs": [round(v, 5) for v in world_min],
        "world_bbox_max_studs": [round(v, 5) for v in world_max],
        "world_center_studs": [round(v, 5) for v in _bbox_center(world_min, world_max)],
    }


def _make_mesh_part(
    name: str,
    mesh_id: str,
    texture_id: str,
    size: list[float],
    pos: list[float],
    orient: list[list[float]],
    material: str = "SmoothPlastic",
    attributes: Optional[dict[str, Any]] = None,
    treatment: Optional[dict[str, Any]] = None,
) -> dict[str, Any]:
    props: dict[str, Any] = {
        "Anchored": True,
        "CanCollide": False,
        "CanTouch": False,
        "CanQuery": False,
        "Massless": True,
        "Size": size,
        "Color": [1.0, 1.0, 1.0],
        "Material": material,
        "MeshId": mesh_id,
        "TextureID": texture_id,
        "RenderFidelity": "Precise",
        "CollisionFidelity": "Box",
        "CFrame": {
            "CFrame": {
                "position": pos,
                "orientation": orient,
            }
        },
    }
    merged_attrs: dict[str, Any] = {"MeshAssetId": mesh_id}
    if attributes:
        merged_attrs.update(attributes)
    if treatment:
        props["Transparency"] = float(treatment.get("transparency", 0.0))
        if treatment.get("alpha_surface"):
            props["AlphaSurface"] = True  # serialized as a SurfaceAppearance child; quads are seen from both sides
            props["DoubleSided"] = True
            props["CastShadow"] = False
        if treatment.get("show_modes"):
            merged_attrs["ShowInModes"] = ",".join(treatment["show_modes"])
    props["Attributes"] = _encode_attributes(merged_attrs)
    return {
        "ClassName": "MeshPart",
        "Name": name,
        "Properties": props,
    }


def _skin_attrs(entry: dict[str, Any], meta: dict[str, Any]) -> dict[str, Any]:
    """MeshPart attributes of a skinned part: the hydrator loads its Model asset so the imported `Bone`s survive."""
    if "skinned" not in entry:
        return {}
    attrs: dict[str, Any] = {"KartSkinned": True, "KartBoneCount": int(entry["skinned"]["joints"])}
    model_id = str(meta.get("modelAssetId", "") or "")
    if model_id:
        attrs["KartModelAssetId"] = model_id
    return attrs


def _body_subpart_name(texture_1: str, index: int) -> str:
    return BODY_TEXTURE_PART_NAMES.get(texture_1.lower(), f"Body_{index}")


RBX_MATERIAL_TOKENS: dict[str, int] = {
    "SmoothPlastic": 256,
    "Metal": 1088,
    "Rubber": 1216,
    "Plastic": 256,
}


def _encode_rbx_attrs_binary(attrs: dict[str, Any]) -> str:
    buf = bytearray(struct.pack("<I", len(attrs)))
    for k, v in attrs.items():
        kb = str(k).encode("utf-8")
        buf += struct.pack("<I", len(kb)) + kb
        if isinstance(v, bool):
            buf += struct.pack("<BB", 3, 1 if v else 0)
        elif isinstance(v, (int, float)):
            buf += struct.pack("<Bd", 6, float(v))
        else:
            vb = str(v).encode("utf-8")
            buf += struct.pack("<BI", 2, len(vb)) + vb
    return base64.b64encode(bytes(buf)).decode("ascii")


def _xml_cf(name: str, pos: list[float], orient: list[list[float]]) -> str:
    r00, r01, r02 = orient[0]
    r10, r11, r12 = orient[1]
    r20, r21, r22 = orient[2]
    return (
        f'<CoordinateFrame name="{name}">'
        f"<X>{pos[0]}</X><Y>{pos[1]}</Y><Z>{pos[2]}</Z>"
        f"<R00>{r00}</R00><R01>{r01}</R01><R02>{r02}</R02>"
        f"<R10>{r10}</R10><R11>{r11}</R11><R12>{r12}</R12>"
        f"<R20>{r20}</R20><R21>{r21}</R21><R22>{r22}</R22>"
        "</CoordinateFrame>"
    )


def _xml_vec3(name: str, v: list[float]) -> str:
    return f'<Vector3 name="{name}"><X>{v[0]}</X><Y>{v[1]}</Y><Z>{v[2]}</Z></Vector3>'


def emit_kart_rbxmx(kart_id: str, model_doc: dict[str, Any]) -> str:
    """Serialize a converted kart Model (with InitialSize baked onto MeshParts) to Rojo-compatible `.rbxmx`."""
    ref_id = 0

    def next_ref() -> str:
        nonlocal ref_id
        r = f"RBX{ref_id}"
        ref_id += 1
        return r

    def extract_attrs(props: dict[str, Any]) -> dict[str, Any]:
        raw = props.get("Attributes", {}).get("Attributes", {})
        out: dict[str, Any] = {}
        for k, entry in raw.items():
            if isinstance(entry, dict) and entry:
                out[k] = next(iter(entry.values()))
        return out

    lines: list[str] = ['<roblox version="4">', f'  <Item class="Model" referent="{next_ref()}">']
    m_props = model_doc.get("Properties", {})
    m_attrs = extract_attrs(m_props)
    lines.append("    <Properties>")
    lines.append(f'      <string name="Name">{_xml_escape(kart_id)}</string>')
    if m_attrs:
        lines.append(f'      <BinaryString name="AttributesSerialize">{_encode_rbx_attrs_binary(m_attrs)}</BinaryString>')
    lines.append("    </Properties>")

    for child in model_doc.get("Children", []):
        cname = child["Name"]
        cclass = child["ClassName"]
        cprops = child.get("Properties", {})
        cattrs = extract_attrs(cprops)
        lines.append(f'    <Item class="{cclass}" referent="{next_ref()}">')
        lines.append("      <Properties>")
        lines.append(f'        <string name="Name">{_xml_escape(cname)}</string>')
        if cclass == "MeshPart":
            mesh_id = _xml_escape(str(cprops["MeshId"]))
            tex_id = _xml_escape(str(cprops["TextureID"]))
            sz = cprops["Size"]
            cf = cprops["CFrame"]["CFrame"]
            mat_tok = RBX_MATERIAL_TOKENS.get(str(cprops.get("Material", "SmoothPlastic")), 256)
            lines.append('        <bool name="Anchored">true</bool>')
            lines.append('        <bool name="CanCollide">false</bool>')
            lines.append('        <bool name="CanTouch">false</bool>')
            lines.append('        <bool name="CanQuery">false</bool>')
            lines.append('        <bool name="Massless">true</bool>')
            lines.append(f'        <Content name="MeshId"><url>{mesh_id}</url></Content>')
            lines.append(f'        <Content name="TextureID"><url>{tex_id}</url></Content>')
            lines.append(f'        <token name="Material">{mat_tok}</token>')
            lines.append('        <token name="RenderFidelity">1</token>')
            lines.append('        <token name="CollisionFidelity">2</token>')
            lines.append(f'        {_xml_vec3("InitialSize", sz)}')
            lines.append(f'        {_xml_vec3("size", sz)}')
            lines.append(f'        {_xml_cf("CFrame", cf["position"], cf["orientation"])}')
            if float(cprops.get("Transparency", 0.0)) != 0.0:
                lines.append(f'        <float name="Transparency">{float(cprops["Transparency"])}</float>')
            if cprops.get("DoubleSided"):
                lines.append('        <bool name="DoubleSided">true</bool>')
            if cprops.get("CastShadow") is False:
                lines.append('        <bool name="CastShadow">false</bool>')
        else:
            sz = cprops["Size"]
            cf = cprops["CFrame"]["CFrame"]
            trans = float(cprops.get("Transparency", 0.0))
            lines.append('        <bool name="Anchored">true</bool>')
            lines.append('        <bool name="CanCollide">false</bool>')
            lines.append('        <bool name="CanTouch">false</bool>')
            lines.append('        <bool name="CanQuery">false</bool>')
            lines.append('        <bool name="Massless">true</bool>')
            lines.append(f'        <float name="Transparency">{trans}</float>')
            lines.append(f'        {_xml_vec3("size", sz)}')
            lines.append(f'        {_xml_cf("CFrame", cf["position"], cf["orientation"])}')
        if cattrs:
            lines.append(f'        <BinaryString name="AttributesSerialize">{_encode_rbx_attrs_binary(cattrs)}</BinaryString>')
        lines.append("      </Properties>")
        if cclass == "MeshPart" and cprops.get("AlphaSurface"):
            lines.append(f'      <Item class="SurfaceAppearance" referent="{next_ref()}">')
            lines.append("        <Properties>")
            lines.append('          <string name="Name">SurfaceAppearance</string>')
            lines.append('          <token name="AlphaMode">1</token>')
            lines.append(f'          <Content name="ColorMap"><url>{tex_id}</url></Content>')
            lines.append("        </Properties>")
            lines.append("      </Item>")
        for subchild in child.get("Children", []):
            scname = subchild["Name"]
            scf = subchild["Properties"]["CFrame"]["CFrame"]
            lines.append(f'      <Item class="{subchild["ClassName"]}" referent="{next_ref()}">')
            lines.append("        <Properties>")
            lines.append(f'          <string name="Name">{_xml_escape(scname)}</string>')
            lines.append(f'          {_xml_cf("CFrame", scf["position"], scf["orientation"])}')
            lines.append("        </Properties>")
            lines.append("      </Item>")
        lines.append("    </Item>")

    lines.append("  </Item>")
    lines.append("</roblox>")
    lines.append("")
    return "\n".join(lines)


def emit_kart_model_json(
    kart_id: str,
    spec: KartSpec,
    part_entries: list[dict[str, Any]],
    chassis_bounds_studs: tuple[Vec3, Vec3],
    assets_revision: str = "",
    assets_manifest: Optional[dict[str, Any]] = None,
) -> dict[str, Any]:
    """Build a Rojo 7 `.model.json` Model representing `Body + Driver + 4 Wheels` at `METERS_PER_STUD = 1.0`."""
    c_min, c_max = chassis_bounds_studs
    c_size_raw = _bbox_size(c_min, c_max)
    c_size, _, _ = stk_to_rbx_size(*c_size_raw, min_studs=0.1)
    c_center = _bbox_center(c_min, c_max)

    nitro_children: list[dict[str, Any]] = []
    for ne in spec.nitro_emitters:
        ne_pos = stk_to_rbx_pos(*ne.position_m)
        rel = [round(ne_pos[i] - c_center[i], 4) for i in range(3)]
        nitro_children.append(
            {
                "ClassName": "Attachment",
                "Name": "NitroEmitterA" if ne.name.endswith("-a") else "NitroEmitterB",
                "Properties": {
                    "CFrame": {
                        "CFrame": {
                            "position": rel,
                            "orientation": IDENTITY_MAT3,
                        }
                    }
                },
            }
        )

    chassis_root = _make_part(
        name="ChassisRoot",
        size=c_size,
        pos=[round(v, 4) for v in c_center],
        orient=IDENTITY_MAT3,
        color=[1.0, 0.25, 0.25],
        transparency=1.0,
        can_collide=False,
        can_touch=False,
        can_query=False,
        attributes={
            "RawWidthStuds": round(c_size_raw[0], 5),
            "RawHeightStuds": round(c_size_raw[1], 5),
            "RawLengthStuds": round(c_size_raw[2], 5),
        },
    )
    if nitro_children:
        chassis_root["Children"] = nitro_children

    manifest_parts = assets_manifest.get("parts", {}) if assets_manifest else {}
    children: list[dict[str, Any]] = [chassis_root]

    for entry in part_entries:
        subparts = entry.get("subparts") if assets_manifest and entry.get("subparts") else None
        if subparts:
            for sp in subparts:
                sp_name = sp["part_name"]
                sp_meta = manifest_parts.get(sp_name)
                if not sp_meta:
                    continue
                sp_pos = [round(v, 5) for v in sp["world_center_studs"]]
                sp_size, _, _ = stk_to_rbx_size(*sp["size_studs"], min_studs=0.05)
                flip_y180 = bool(sp_meta.get("importFlipY180", False))
                orient = FLIP_Y180_MAT3 if flip_y180 else IDENTITY_MAT3
                children.append(
                    _make_mesh_part(
                        name=sp_name,
                        mesh_id=sp_meta["meshId"],
                        texture_id=sp_meta["textureId"],
                        size=sp_size,
                        pos=sp_pos,
                        orient=orient,
                        material=sp_meta.get("robloxMaterial", "SmoothPlastic"),
                        treatment=sp.get("treatment"),
                        attributes={
                            **_skin_attrs(sp, sp_meta),
                            "GlbFile": entry["glb_file"],
                            "SourceMaterial": sp["texture_1"],
                            "VertexCount": sp["vertex_count"],
                            "TriangleCount": sp["triangle_count"],
                            "ImportFlipY180": flip_y180,
                            "LocalPosX": sp_pos[0],
                            "LocalPosY": sp_pos[1],
                            "LocalPosZ": sp_pos[2],
                        },
                    )
                )
            continue

        node_name = entry["node_name"]
        p_meta = manifest_parts.get(node_name)
        p_size, _, _ = stk_to_rbx_size(*entry["size_studs"], min_studs=0.05)
        p_pos = [round(v, 5) for v in entry["world_center_studs"]]
        attrs: dict[str, Any] = {
            "GlbFile": entry["glb_file"],
            "VertexCount": entry["vertex_count"],
            "TriangleCount": entry["triangle_count"],
            "Materials": ",".join(entry["materials"]),
            "LocalPosX": p_pos[0],
            "LocalPosY": p_pos[1],
            "LocalPosZ": p_pos[2],
        }
        if "wheel_slot" in entry:
            attrs["WheelSlot"] = entry["wheel_slot"]
            attrs["WheelOriginX"] = entry["origin_studs"][0]
            attrs["WheelOriginY"] = entry["origin_studs"][1]
            attrs["WheelOriginZ"] = entry["origin_studs"][2]
            attrs["WheelRadiusStuds"] = entry["wheel_radius_studs"]

        if p_meta:
            flip_y180 = bool(p_meta.get("importFlipY180", False))
            attrs["ImportFlipY180"] = flip_y180
            attrs.update(_skin_attrs(entry, p_meta))
            children.append(
                _make_mesh_part(
                    name=node_name,
                    mesh_id=p_meta["meshId"],
                    texture_id=p_meta["textureId"],
                    size=p_size,
                    pos=p_pos,
                    orient=FLIP_Y180_MAT3 if flip_y180 else IDENTITY_MAT3,
                    material=p_meta.get("robloxMaterial", "SmoothPlastic"),
                    attributes=attrs,
                )
            )
        else:
            color = [0.22, 0.24, 0.28] if "wheel_slot" in entry else (
                [0.15, 0.15, 0.2] if node_name == "Driver" else [0.85, 0.18, 0.18]
            )
            children.append(
                _make_part(
                    name=node_name,
                    size=p_size,
                    pos=[round(v, 4) for v in entry["world_center_studs"]],
                    orient=IDENTITY_MAT3,
                    color=color,
                    transparency=0.0,
                    can_collide=False,
                    can_touch=False,
                    can_query=False,
                    attributes=attrs,
                )
            )

    hat_attrs: dict[str, Any] = {}
    if spec.hat is not None:
        hat_pos = stk_to_rbx_pos(*spec.hat.position_m)
        hat_orient = stk_hpr_to_rbx_matrix(*spec.hat.rotation_deg)
        hat_attrs["HatBone"] = spec.hat.bone
        hat_attrs["HatSocketPosStuds"] = ",".join(str(v) for v in hat_pos)
        hat_attrs["HatSocketRot00"] = hat_orient[0][0]

    return {
        "ClassName": "Model",
        "Properties": {
            "Attributes": _encode_attributes(
                {
                    "SourceKart": kart_id,
                    "KartName": spec.name,
                    "KartType": spec.kart_type,
                    "SourceRevision": assets_revision,
                    "MetersPerStud": METERS_PER_STUD,
                    "StaticFirstPass": True,
                    "HasUploadedMeshes": bool(manifest_parts),
                    "SkeletalRig": "skinned parts carry Roblox Bones (KartSkinned); tracks in src/shared/kart/skeleton",
                    "HeadlightsExcluded": "headlight.spm excluded (un-audited external textures)",
                    **hat_attrs,
                }
            )
        },
        "Children": children,
    }


def read_official_kart_sizes(official_karts_xml: Path) -> dict[str, list[float]]:
    """[width, height, length] per kart from STK data/official_karts.xml (abstract_kart.cpp:L119-L140)."""
    root = ET.parse(official_karts_xml).getroot()
    return {
        el.get("name", ""): [float(el.get(key, "0")) for key in ("width", "height", "length")]
        for el in root.findall("kart")
    }


def compute_gfx_anchors(spec: KartSpec, size_3dp: list[float]) -> dict[str, Any]:
    """Kart-origin anchors used by the STK kart particle effects, in Roblox space (S = diag(1, 1, -1)).

    `size_3dp` is [width, height, length]: the official values when known, else the mesh bounds
    truncated like KartModel::loadModels (kart_model.cpp:L766-L777).
    Consumers apply the offsets of kart_gfx.cpp:L94-L108.
    """
    wheels = {w.slot: w for w in spec.wheels}
    nitro = {ne.name: ne for ne in spec.nitro_emitters}

    def pos(vec: Vec3) -> list[float]:
        return [round(v, 6) + 0.0 for v in (vec[0], vec[1], -vec[2])]

    width, height, length = size_3dp

    def wheel_pos(slot: str, default_x_sign: float) -> list[float]:
        wheel = wheels.get(slot)
        if wheel is not None:
            return pos(wheel.position_m)
        # Undefined wheels sit at the model corners (kart_model.cpp:L782-L793).
        return pos((default_x_sign * 0.5 * width, 0.0, -0.5 * length))

    front_right = wheels.get("front-right")
    anchors: dict[str, Any] = {
        "length": length,
        "height": height,
        "rearLeftWheel": wheel_pos("rear-left", -1.0),
        "rearRightWheel": wheel_pos("rear-right", 1.0),
        "hasExhaust": bool(spec.exhaust_file),
        # AbstractKart::isWheeless (abstract_kart.cpp:L202-L205): no model for wheel 0 (front-right).
        "wheelless": front_right is None or not front_right.model_file,
    }
    for key, tag in (("nitroA", "nitro-emitter-a"), ("nitroB", "nitro-emitter-b")):
        if tag in nitro:
            anchors[key] = pos(nitro[tag].position_m)
    return anchors


def _anim_report(analysis: Optional[dict[str, Any]], part_entries: list[dict[str, Any]]) -> Optional[dict[str, Any]]:
    """Per-kart animation block: frame table plus, for each group, the emitted part names and its rigid-fit samples."""
    if analysis is None:
        return None
    names_by_group: dict[str, list[str]] = {}
    for entry in part_entries:
        for sp in entry.get("subparts", []):
            if "anim_group" in sp:
                names_by_group.setdefault(sp["anim_group"], []).append(sp["part_name"])
        if "anim_group" in entry:
            names_by_group.setdefault(entry["anim_group"], []).append(entry["node_name"])
    groups: dict[str, Any] = {}
    for gname, g in analysis["groups"].items():
        if gname not in names_by_group:
            continue
        groups[gname] = {
            "parts": names_by_group[gname],
            "samples": g["samples"],
            "clip_rms_m": g["clip_rms_m"],
            "clip_ok": g["clip_ok"],
            "fit_vertices": g["fit_vertices"],
            "pivot": g["pivot"],
        }
    return {"fps": analysis["fps"], "frames": analysis["frames"], "stride": analysis["stride"], "groups": groups}


def convert_kart(
    kart_dir: Path,
    out_model: Path,
    out_glb_dir: Path,
    report_path: Optional[Path] = None,
    revision: str = "",
    assets_manifest_path: Optional[Path] = None,
    official_size: Optional[list[float]] = None,
    max_triangles: Optional[int] = None,
    keep_untextured: bool = False,
    repair_normals: Optional[list[str]] = None,
) -> dict[str, Any]:
    """Convert one STK kart directory into `.glb` meshes + Rojo `.model.json` + JSON audit report.

    ``max_triangles`` (add-on karts only) partitions any part above that many triangles into sibling parts.
    ``keep_untextured`` (add-on karts only) keeps submeshes with no texture, painted by their vertex colours.
    ``repair_normals`` (add-on karts only) collects textures whose normals were rebuilt (`rebuild_opposed_normals`).

    Parts whose vertices move in a played clip get a real glTF skeleton (`kart_skin`); the rest stay static. The
    returned report carries the per-kart `SkeletonTable` under `_skeleton_table` (not serialised into the report file).
    """
    kart_id = kart_dir.name
    if not revision and (kart_dir / "svn_revision.txt").exists():
        revision = (kart_dir / "svn_revision.txt").read_text(encoding="utf-8").strip()

    assets_manifest: Optional[dict[str, Any]] = None
    if assets_manifest_path is not None and assets_manifest_path.exists():
        assets_manifest = json.loads(assets_manifest_path.read_text(encoding="utf-8"))

    spec = parse_kart_xml(kart_dir / "kart.xml")
    materials_path = kart_dir / "materials.xml"
    materials: list[MaterialData] = parse_materials_xml(materials_path) if materials_path.exists() else []

    main_spm = read_spm_mesh(kart_dir / spec.model_file, max(0, spec.animations.get("straight", 0)))
    kept_main_spms = [s for s in main_spm.submeshes if not is_omitted_submesh(s, keep_untextured)]
    main_rbx_subs = [convert_kart_submesh(s, keep_untextured) for s in kept_main_spms]
    src_texture_of: dict[int, str] = {}
    vcolor_rgb_of: dict[int, list[int]] = {}
    for s, sub in zip(kept_main_spms, main_rbx_subs):
        sub.normals_rbx = rebuild_opposed_normals(sub, repair_normals).normals_rbx
        src_texture_of[id(sub)] = sub.texture_1
        sub.texture_1 = resolve_kart_texture_name(sub.texture_1)
        mean_rgb = _mean_vcolor_rgb(s.vcolors_srgb)
        if mean_rgb is not None:
            vcolor_rgb_of[id(sub)] = mean_rgb

    # Rigid-fit driver / steering-wheel animation tables (kart_anim.py); metadata only, meshes stay static.
    anim_analysis = kart_anim_for_report(kart_dir, spec.model_file, [len(s.positions_stk) for s in main_spm.submeshes])
    anim_group_of: dict[int, str] = {}
    if anim_analysis is not None:
        kept_indices = [s.submesh_index for s in main_spm.submeshes if not is_omitted_submesh(s, keep_untextured)]
        group_by_index = {sm["index"]: sm["group"] for sm in anim_analysis["submeshes"] if sm["group"]}
        for sub, orig_index in zip(main_rbx_subs, kept_indices):
            if orig_index in group_by_index:
                anim_group_of[id(sub)] = group_by_index[orig_index]

    # Also include structural speed-weighted objects (e.g. Gnu carpet, Xue propeller, Kiki tail, Sara rail)
    # Upstream: src/karts/kart_model.cpp:L852-L860 (obj.m_location = lm * rm * sm)
    root_xml = ET.parse(kart_dir / "kart.xml").getroot()
    swo_el = root_xml.find("speed-weighted-objects")
    if swo_el is not None:
        for obj_el in swo_el.findall("object"):
            swo_model = obj_el.get("model", "")
            if not swo_model or not (kart_dir / swo_model).is_file():
                continue
            swo_spm = read_spm_mesh(kart_dir / swo_model)
            pos_m = _parse_vec3(obj_el.get("position"))
            rot_deg = _parse_vec3(obj_el.get("rotation"))
            scale = _parse_vec3(obj_el.get("scale"), (1.0, 1.0, 1.0))
            off_rbx = stk_to_rbx_pos(*pos_m)
            rmat = stk_hpr_to_rbx_matrix(*rot_deg)
            sx, sy, sz = scale
            has_scale = any(abs(c - 1.0) > 1e-6 for c in scale)
            has_rot = any(abs(c) > 1e-6 for c in rot_deg)
            has_trans = any(abs(v) > 1e-6 for v in off_rbx)
            inv_sx = 1.0 / sx if abs(sx) >= 1e-9 else 1.0
            inv_sy = 1.0 / sy if abs(sy) >= 1e-9 else 1.0
            inv_sz = 1.0 / sz if abs(sz) >= 1e-9 else 1.0
            for s in swo_spm.submeshes:
                if is_omitted_submesh(s, keep_untextured):
                    continue
                rsub = convert_kart_submesh(s, keep_untextured)
                rsub.texture_1 = resolve_kart_texture_name(rsub.texture_1)
                mean_rgb = _mean_vcolor_rgb(s.vcolors_srgb)
                if mean_rgb is not None:
                    vcolor_rgb_of[id(rsub)] = mean_rgb
                if has_scale or has_rot or has_trans:
                    new_pos: list[Vec3] = []
                    new_norm: list[Vec3] = []
                    for (px, py, pz), (nx, ny, nz) in zip(rsub.positions_studs, rsub.normals_rbx):
                        psx, psy, psz = px * sx, py * sy, pz * sz
                        if has_rot:
                            rx = rmat[0][0] * psx + rmat[0][1] * psy + rmat[0][2] * psz
                            ry = rmat[1][0] * psx + rmat[1][1] * psy + rmat[1][2] * psz
                            rz = rmat[2][0] * psx + rmat[2][1] * psy + rmat[2][2] * psz
                        else:
                            rx, ry, rz = psx, psy, psz
                        new_pos.append((rx + off_rbx[0], ry + off_rbx[1], rz + off_rbx[2]))
                        snx, sny, snz = nx * inv_sx, ny * inv_sy, nz * inv_sz
                        if has_rot:
                            rnx = rmat[0][0] * snx + rmat[0][1] * sny + rmat[0][2] * snz
                            rny = rmat[1][0] * snx + rmat[1][1] * sny + rmat[1][2] * snz
                            rnz = rmat[2][0] * snx + rmat[2][1] * sny + rmat[2][2] * snz
                        else:
                            rnx, rny, rnz = snx, sny, snz
                        nlen = math.sqrt(rnx * rnx + rny * rny + rnz * rnz)
                        new_norm.append((rnx / nlen, rny / nlen, rnz / nlen) if nlen > 1e-9 else (0.0, 1.0, 0.0))
                    rsub.positions_studs = new_pos
                    rsub.normals_rbx = new_norm
                    if sx * sy * sz < 0.0:
                        rsub.indices_rbx = flip_triangle_winding(rsub.indices_rbx)
                    rsub.bbox_min_studs, rsub.bbox_max_studs = _bbox_from_points(rsub.positions_studs)
                main_rbx_subs.append(rebuild_opposed_normals(rsub, repair_normals))

    # Skeletal rig: which submeshes of the SPMA mesh move in a played clip (kart_skin.analyze_rig).
    rig: Optional[KartRig] = None
    orig_index_of: dict[int, int] = {}
    try:
        rig = analyze_rig(
            kart_dir,
            spec.model_file,
            kart_id,
            [len(s.positions_stk) for s in main_spm.submeshes],
            [s.texture_1 for s in main_spm.submeshes],
        )
    except (ValueError, IndexError, KeyError, struct.error, ZeroDivisionError, ET.ParseError):
        rig = None
    if rig is not None:
        kept_for_rig = [s.submesh_index for s in main_spm.submeshes if not is_omitted_submesh(s, keep_untextured)]
        orig_index_of = {id(sub): orig for sub, orig in zip(main_rbx_subs, kept_for_rig)}

    body_subs, driver_subs = _split_body_and_driver(kart_id, main_rbx_subs)
    part_joint_sets: dict[str, list[int]] = {}
    driver_part_names: list[str] = []
    driver_submesh_indices: list[int] = []

    def skin_part(part_name: str, subs: list[RbxSubmeshGeom]) -> Optional[GlbSkin]:
        """Skeleton for a part when any of its submeshes moves; fills `skin_rows` on the submeshes."""
        if rig is None:
            return None
        # Speed-weighted objects appended to the mesh (Kiki's tail) have no rig index. One of them sharing the
        # driver's texture must not leave the whole driver unskinned: the eyes and hair turn with the head, so a
        # static face shows them coming through its forehead.
        matched = [(s, orig_index_of.get(id(s))) for s in subs]
        origs = [o for _, o in matched if o is not None]
        if not any(rig.submeshes[o].rigged for o in origs):
            return None
        if any((kart_id, s.texture_1.lower()) in STATIC_THIN_PARTS for s in subs):
            return None
        # A zero-thickness quad (window, headlight, plate) has no volume to skin and confuses the importer's mesh origin.
        lo, hi = _merge_bboxes([(s.bbox_min_studs, s.bbox_max_studs) for s in subs])
        if min(hi[i] - lo[i] for i in range(3)) < MIN_SKINNED_EXTENT_STUDS:
            return None
        joint_set = rig.part_joint_set(origs)
        if not joint_set:
            return None
        skin = build_part_skin(rig, joint_set, static=len(origs) != len(subs) or has_unweighted(rig, origs))
        for s, o in matched:
            s.skin_rows = (
                local_skin_rows(rig, o, skin) if o is not None else static_skin_rows(skin, len(s.positions_studs))
            )
        part_joint_sets[part_name] = joint_set
        if any(rig.submeshes[o].is_driver for o in origs):
            driver_part_names.append(part_name)
            driver_submesh_indices.extend(o for o in origs if rig.submeshes[o].is_driver)
        return skin

    from .mesh_split import merge_by_texture, partition_by_material, split_by_triangle_limit  # it imports this module

    def rename_part(old: str, names: list[str]) -> None:
        """The skeleton table keys parts by name: list every chunk of a split part under its joint set."""
        if old in part_joint_sets:
            joint_set = part_joint_sets.pop(old)
            part_joint_sets.update({n: joint_set for n in names})
        if old in driver_part_names:
            at = driver_part_names.index(old)
            driver_part_names[at : at + 1] = names

    combined_chassis_bounds = _merge_bboxes(
        [(s.bbox_min_studs, s.bbox_max_studs) for s in main_rbx_subs]
    )

    glb_nodes: list[GlbNodeSpec] = []
    part_entries: list[dict[str, Any]] = []

    out_glb_dir.mkdir(parents=True, exist_ok=True)

    if body_subs:
        body_glb_name = f"{kart_id}_body.glb"
        body_node = GlbNodeSpec(name="Body", translation_studs=(0.0, 0.0, 0.0), submeshes=body_subs)
        write_glb_scene([body_node], out_glb_dir / body_glb_name, root_name="Body")
        glb_nodes.append(body_node)
        metrics = _part_metrics(body_subs)
        metrics["node_name"] = "Body"
        metrics["glb_file"] = body_glb_name
        metrics["origin_studs"] = [0.0, 0.0, 0.0]
        metrics["subparts"] = []
        for idx, sub in enumerate(body_subs):
            base_name = _body_subpart_name(sub.texture_1, idx)
            sp_skin = skin_part(base_name, [sub])  # before the split, which carries the skin rows along
            chunks = split_by_triangle_limit(sub, max_triangles) if max_triangles is not None else [sub]
            names = [base_name] if len(chunks) == 1 else [f"{base_name}_p{n}" for n in range(1, len(chunks) + 1)]
            if len(chunks) > 1:
                rename_part(base_name, names)
            for sp_name, chunk in zip(names, chunks):
                sp_glb_name = f"{kart_id}_{sp_name}.glb"
                write_glb_scene(
                    [GlbNodeSpec(name=sp_name, translation_studs=(0.0, 0.0, 0.0), submeshes=[chunk], skin=sp_skin)],
                    out_glb_dir / sp_glb_name,
                    root_name=sp_name,
                )
                sp_m = _part_metrics([chunk])
                if sp_skin is not None:
                    sp_m["skinned"] = {"joints": sp_skin.joint_count}
                sp_m["part_name"] = sp_name
                sp_m["texture_1"] = sub.texture_1
                if chunk.colors is not None:
                    sp_m["vertex_colors"] = True  # painted into the glb (COLOR_0)
                    if all(c == (255, 255, 255) for c in chunk.colors):
                        sp_m["vertex_colors_uniform_white"] = True  # STK's plain `unicolor_white` body, nothing painted
                elif id(sub) in vcolor_rgb_of:
                    sp_m["vertex_color_rgb"] = vcolor_rgb_of[id(sub)]
                treatment = kart_part_treatment(
                    kart_id,
                    kart_dir,
                    sub.texture_1,
                    materials,
                    source_texture=src_texture_of.get(id(sub), sub.texture_1),
                )
                if treatment is not None:
                    sp_m["treatment"] = treatment
                sp_m["glb_file"] = sp_glb_name
                if id(sub) in anim_group_of:
                    sp_m["anim_group"] = anim_group_of[id(sub)]
                metrics["subparts"].append(sp_m)
        part_entries.append(metrics)

    if driver_subs:
        driver_skin = skin_part("Driver", driver_subs)
        if driver_skin is not None:
            driver_subs = merge_by_texture(driver_subs)
        bins = partition_by_material(driver_subs, max_triangles) if max_triangles is not None else [driver_subs]
        names = ["Driver"] if len(bins) == 1 else [f"Driver_p{n}" for n in range(1, len(bins) + 1)]
        if len(bins) > 1:
            rename_part("Driver", names)
        driver_groups = {anim_group_of.get(id(sub)) for sub in driver_subs}
        for name, subs in zip(names, bins):
            driver_glb_name = f"{kart_id}_driver.glb" if len(bins) == 1 else f"{kart_id}_{name}.glb"
            driver_node = GlbNodeSpec(name=name, translation_studs=(0.0, 0.0, 0.0), submeshes=subs, skin=driver_skin)
            write_glb_scene([driver_node], out_glb_dir / driver_glb_name, root_name=name)
            # The assembly glb stays a static preview.
            glb_nodes.append(GlbNodeSpec(name=name, translation_studs=(0.0, 0.0, 0.0), submeshes=subs))
            metrics = _part_metrics(subs)
            if driver_skin is not None:
                metrics["skinned"] = {"joints": driver_skin.joint_count}
            metrics["node_name"] = name
            metrics["glb_file"] = driver_glb_name
            if len(driver_groups) == 1 and None not in driver_groups:
                metrics["anim_group"] = next(iter(driver_groups))
            metrics["origin_studs"] = [0.0, 0.0, 0.0]
            part_entries.append(metrics)

    for w in spec.wheels:
        if not w.model_file:
            continue
        w_spm = read_spm_mesh(kart_dir / w.model_file)
        w_subs = [
            convert_kart_submesh(s, keep_untextured)
            for s in w_spm.submeshes
            if not is_omitted_submesh(s, keep_untextured) and not is_stray_wheel_submesh(s)
        ]
        for sub in w_subs:
            sub.normals_rbx = rebuild_opposed_normals(sub, repair_normals).normals_rbx
            sub.texture_1 = resolve_kart_texture_name(sub.texture_1)
        origin_pos = stk_to_rbx_pos(*w.position_m)
        origin_tuple: Vec3 = (origin_pos[0], origin_pos[1], origin_pos[2])
        whole = _part_metrics(w_subs, origin_studs=origin_tuple)
        # A MeshPart is either textured or vertex-painted, never both: painted submeshes go in their own parts.
        # The textured ones come first, so they keep the slot's name.
        textured = [s for s in w_subs if s.colors is None]
        painted = [s for s in w_subs if s.colors is not None]
        if max_triangles is not None and len({s.texture_1 for s in textured}) > 1:
            bins = [
                [piece]
                for sub in merge_by_texture(textured)
                for piece in split_by_triangle_limit(sub, max_triangles)
            ] + (partition_by_material(painted, max_triangles) if painted else [])
        else:
            bins = [
                b
                for group in (textured, painted)
                if group
                for b in (partition_by_material(group, max_triangles) if max_triangles is not None else [group])
            ]
        for n, subs in enumerate(bins):
            # The first chunk keeps the slot's name (KartPresentation looks wheels up by it).
            name = w.node_name if n == 0 else f"{w.node_name}_p{n}"
            stem = Path(w.model_file).stem
            w_glb_name = f"{stem}.glb" if len(bins) == 1 else f"{stem}_{name}.glb"
            w_local_node = GlbNodeSpec(name=name, translation_studs=(0.0, 0.0, 0.0), submeshes=subs)
            write_glb_scene([w_local_node], out_glb_dir / w_glb_name, root_name=name)

            glb_nodes.append(GlbNodeSpec(name=name, translation_studs=origin_tuple, submeshes=subs))
            metrics = _part_metrics(subs, origin_studs=origin_tuple)
            metrics["node_name"] = name
            metrics["glb_file"] = w_glb_name
            metrics["wheel_slot"] = w.slot
            metrics["origin_studs"] = list(origin_pos)
            metrics["wheel_radius_studs"] = round(0.5 * whole["size_studs"][1], 5)
            if all(s.colors is not None for s in subs):
                metrics["vertex_colors"] = True
            if len(bins) > 1:
                metrics["wheel_pivot_studs"] = whole["world_center_studs"]
            part_entries.append(metrics)

    assembly_glb_path = out_glb_dir / f"{kart_id}_assembly.glb"
    write_glb_scene(glb_nodes, assembly_glb_path, root_name=spec.name)

    skeleton_table: Optional[SkeletonTable] = None
    if rig is not None and part_joint_sets:
        pivot = driver_pivot_of(rig, driver_submesh_indices)
        skeleton_table = build_skeleton_table(
            rig,
            part_joint_sets,
            [n for n in driver_part_names] if pivot is not None else [],
            pivot,
        )

    model_doc = emit_kart_model_json(
        kart_id=kart_id,
        spec=spec,
        part_entries=part_entries,
        chassis_bounds_studs=combined_chassis_bounds,
        assets_revision=revision,
        assets_manifest=assets_manifest,
    )
    out_model.parent.mkdir(parents=True, exist_ok=True)
    if out_model.suffix.lower() == ".rbxmx":
        out_model.write_text(emit_kart_rbxmx(kart_id, model_doc), encoding="utf-8")
    else:
        out_model.write_text(json.dumps(model_doc, indent=2) + "\n", encoding="utf-8")

    c_size = _bbox_size(*combined_chassis_bounds)
    trunc_3dp = [int(v * 1000) / 1000.0 for v in c_size]
    full_assembly_bounds = _merge_bboxes(
        [
            (
                (p["world_bbox_min_studs"][0], p["world_bbox_min_studs"][1], p["world_bbox_min_studs"][2]),
                (p["world_bbox_max_studs"][0], p["world_bbox_max_studs"][1], p["world_bbox_max_studs"][2]),
            )
            for p in part_entries
        ]
    )

    report: dict[str, Any] = {
        "kart_id": kart_id,
        "kart_name": spec.name,
        "assets_revision": revision,
        "meters_per_stud": METERS_PER_STUD,
        "main_mesh_format": main_spm.mesh_format,
        "armature": asdict(main_spm.armature) if main_spm.armature is not None else None,
        "body_driver_combined_bounds_studs": {
            "min": [round(v, 5) for v in combined_chassis_bounds[0]],
            "max": [round(v, 5) for v in combined_chassis_bounds[1]],
            "size": [round(v, 5) for v in c_size],
            "truncated_3dp": trunc_3dp,
        },
        "full_assembly_bounds_studs": {
            "min": [round(v, 5) for v in full_assembly_bounds[0]],
            "max": [round(v, 5) for v in full_assembly_bounds[1]],
            "size": [round(v, 5) for v in _bbox_size(*full_assembly_bounds)],
        },
        "total_vertices": sum(p["vertex_count"] for p in part_entries),
        "total_triangles": sum(p["triangle_count"] for p in part_entries),
        "materials": [asdict(m) for m in materials],
        "gfx_anchors": compute_gfx_anchors(spec, official_size or trunc_3dp),
        "parts": part_entries,
        "anim": _anim_report(anim_analysis, part_entries),
        "skeleton": None
        if skeleton_table is None
        else {
            "parts": skeleton_table.parts and {k: len(v) for k, v in skeleton_table.parts.items()},
            "driver_parts": skeleton_table.driver_parts,
            "stats": skeleton_table.stats,
        },
        "_skeleton_table": skeleton_table,
        "assembly_glb": str(assembly_glb_path.as_posix()),
        "model_json": str(out_model.as_posix()),
    }

    if report_path is not None:
        report_path.parent.mkdir(parents=True, exist_ok=True)
        public = {k: v for k, v in report.items() if not k.startswith("_")}
        report_path.write_text(json.dumps(public, indent=2) + "\n", encoding="utf-8")

    return report


def emit_kart_bounds_luau(reports: list[dict[str, Any]], out_path: Path) -> None:
    """Emit src/shared/kart/KartBoundsData.lua with expected submesh bounds for all converted karts."""
    lines = [
        "--!strict",
        "-- src/shared/kart/KartBoundsData.lua",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        "-- AUTO-GENERATED by tools/stk2rbx/kart_emit.py (METERS_PER_STUD = 1.0, rev 18627).",
        "",
        "local KartBoundsData = {}",
        "",
        "KartBoundsData.TOLERANCE_STUDS = 0.005",
        "",
        "-- Kart-origin particle anchors (kart.xml reflected into Roblox space) and the model",
        "-- height/length from STK data/official_karts.xml.",
        "export type GfxAnchors = {",
        "\tlength: number,",
        "\theight: number,",
        "\trearLeftWheel: { number },",
        "\trearRightWheel: { number },",
        "\thasExhaust: boolean,",
        "\twheelless: boolean,",
        "\tnitroA: { number }?,",
        "\tnitroB: { number }?,",
        "}",
        "",
        "KartBoundsData.karts = table.freeze({",
    ]
    for rep in sorted(reports, key=lambda r: r["kart_id"]):
        kid = rep["kart_id"]
        lines.append(f'\t["{kid}"] = table.freeze({{')
        for p in rep.get("parts", []):
            subparts = p.get("subparts")
            if subparts:
                for sp in subparts:
                    sz = sp["size_studs"]
                    lines.append(
                        f'\t\t["{sp["part_name"]}"] = table.freeze({{ {sz[0]}, {sz[1]}, {sz[2]} }}),'
                    )
            else:
                sz = p["size_studs"]
                lines.append(
                    f'\t\t["{p["node_name"]}"] = table.freeze({{ {sz[0]}, {sz[1]}, {sz[2]} }}),'
                )
        lines.append("\t}),")
    lines.append("}) :: { [string]: { [string]: { number } } }")
    lines.append("")
    lines.append("-- Table literals take the annotated type here, so the optional fields type-check.")
    lines.append("local function gfx(value: GfxAnchors): GfxAnchors")
    lines.append("\treturn table.freeze(value)")
    lines.append("end")
    lines.append("")
    lines.append("KartBoundsData.gfxAnchors = table.freeze({")
    for rep in sorted(reports, key=lambda r: r["kart_id"]):
        anchors = rep["gfx_anchors"]
        lines.append(f'\t["{rep["kart_id"]}"] = gfx({{')
        lines.append(f'\t\tlength = {anchors["length"]},')
        lines.append(f'\t\theight = {anchors["height"]},')
        for key in ("rearLeftWheel", "rearRightWheel", "nitroA", "nitroB"):
            if key in anchors:
                x, y, z = anchors[key]
                lines.append(f"\t\t{key} = table.freeze({{ {x}, {y}, {z} }}),")
        for key in ("hasExhaust", "wheelless"):
            lines.append(f'\t\t{key} = {"true" if anchors[key] else "false"},')
        lines.append("\t}),")
    lines.append("}) :: { [string]: GfxAnchors }")
    lines.append("")
    lines.append("return table.freeze(KartBoundsData)")
    lines.append("")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(lines), encoding="utf-8", newline="\n")


def extract_kart_headlights(kart_xml_path: Path) -> list[dict[str, Any]]:
    """Extract forward headlight origins/colors/cones from ``kart.xml`` (``kart_model.cpp:L910-L1035``)."""
    spec = parse_kart_xml(kart_xml_path)
    out: list[dict[str, Any]] = []
    for hl in spec.headlights:
        if hl.light_type == "mesh" or "tail" in hl.model_file.lower():
            continue
        x, y, z = hl.position_m
        # STK +Z forward -> Roblox -Z forward
        rbx_pos = [round(x, 4), round(y, 4), round(-z, 4)]
        outer_deg = round(math.degrees(hl.outer_cone_rad), 1) if hl.outer_cone_rad > 0.0 else 65.0
        out.append(
            {
                "pos": rbx_pos,
                "color": [hl.color_rgb[0], hl.color_rgb[1], hl.color_rgb[2]],
                "outerConeDeg": outer_deg,
                "radius": round(hl.radius, 2) if hl.radius > 0.0 else 5.0,
                "energy": round(hl.energy, 2) if hl.energy > 0.0 else 1.5,
            }
        )
    return out


def emit_kart_headlights_luau(assets_karts_dir: Path, out_path: Path) -> None:
    """Emit ``src/shared/kart/KartHeadlightData.lua`` from every kart's ``kart.xml``."""
    lines = [
        "--!strict",
        "-- src/shared/kart/KartHeadlightData.lua",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        "-- AUTO-GENERATED by tools/stk2rbx/kart_emit.py (METERS_PER_STUD = 1.0, rev 18627).",
        "-- ported from src/karts/kart_model.cpp:L910-L1035 and stk-assets/karts/*/kart.xml (STK 1.5 rev 18627).",
        "",
        "export type HeadlightXmlSpec = {",
        "\tpos: { number },",
        "\tcolor: { number },",
        "\touterConeDeg: number,",
        "\tradius: number,",
        "\tenergy: number,",
        "}",
        "",
        "local KartHeadlightData = {}",
        "",
        "local function lamp(v: HeadlightXmlSpec): HeadlightXmlSpec",
        "\treturn table.freeze(v)",
        "end",
        "",
        "KartHeadlightData.karts = table.freeze({",
    ]
    for kd in sorted(p for p in assets_karts_dir.iterdir() if p.is_dir()):
        kx = kd / "kart.xml"
        if not kx.is_file():
            continue
        lamps = extract_kart_headlights(kx)
        lines.append(f'\t["{kd.name}"] = table.freeze({{')
        for l in lamps:
            p = l["pos"]
            c = l["color"]
            lines.append(
                f"\t\tlamp({{ pos = table.freeze({{ {p[0]}, {p[1]}, {p[2]} }}), "
                f"color = table.freeze({{ {c[0]}, {c[1]}, {c[2]} }}), "
                f"outerConeDeg = {l['outerConeDeg']}, radius = {l['radius']}, energy = {l['energy']} }}),"
            )
        lines.append("\t}),")
    lines.append("}) :: { [string]: { HeadlightXmlSpec } }")
    lines.append("")
    lines.append("return table.freeze(KartHeadlightData)")
    lines.append("")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(lines), encoding="utf-8", newline="\n")
