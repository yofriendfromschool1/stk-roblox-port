# SPDX-License-Identifier: GPL-3.0-or-later
"""Rigid-fit driver / steering-wheel animation tables for STK kart `.spm` skeletons.

The uploaded kart meshes are static bind-pose geometry (no Roblox bones), and re-uploading every built-in and
add-on kart with a skin is out of scope. Instead this module replays STK's own skeletal animation offline and
fits ONE rigid transform per animated part group and sampled frame, so the client can move the existing
`Driver` / `Body_N` MeshParts through STK's real left/straight/right and win/lose/jump poses.

STK 1.5 rev 18627 sources:
  - lib/graphics_engine/include/ge_animation.hpp:L193-L253 (`getInterpolatedMatrices`: lerp loc, slerp rot, lerp
    scale between neighbouring keys, clamped at the ends) and L137-L148 (`getPose`: world matrix * joint matrix)
  - src/graphics/sp/sp_mesh.cpp:L148-L166 (the joint matrix is `inverse(W_j(bind_frame))`)
  - src/karts/kart_model.cpp:L167-L195 (`<animations>` attributes), L1380-L1405 (steer -> frame mapping)
"""

from __future__ import annotations

import json
import math
import struct
import xml.etree.ElementTree as ET
from pathlib import Path
from typing import Any, Optional

from .spm_armature import (
    JointPose,
    Mat4,
    SpmArmature,
    affine_inverse,
    mat_apply,
    mat_mul,
    pose_matrix,
    read_spm_armatures,
)

Vec3 = tuple[float, float, float]

# A submesh is a candidate when a good share of its vertices move (Tux's torso stays put while the head and arms
# animate, so 0.38 of `tux_body.png` moves). A submesh that mixes a small moving piece into a static chassis (the
# steering wheel baked into Tux `engine.png`: 231 of 1247 vertices) stays below the bar and is left alone.
MOVING_VERTEX_FRACTION = 0.30
MOVING_DISTANCE_M = 0.015
# Fit-quality gates (metres of RMS vertex error of the single rigid transform against STK's skinned pose).
SUBMESH_MAX_RMS_M = 0.08
CLIP_MAX_RMS_M = {"steer": 0.06, "win": 0.15, "lose": 0.15, "jump": 0.15}
SAMPLE_STRIDE = 5
MAX_FIT_VERTICES = 500
STEER_BONE_TOKENS = ("steer", "volant", "wheel")

CLIP_ENDS = (
    ("start-winning", ("end-winning-straight", "end-winning", "start-winning-loop")),
    ("start-losing", ("end-losing-straight", "end-losing", "start-losing-loop")),
    ("start-jump", ("end-jump", "start-jump-loop")),
)


def read_animation_frames(kart_xml: Path) -> tuple[dict[str, int], float]:
    """`<animations>` frame numbers and playback speed (kart_model.cpp:L167-L195, default 25 fps at L156)."""
    el = ET.parse(kart_xml).getroot().find("animations")
    frames: dict[str, int] = {}
    fps = 25.0
    if el is None:
        return frames, fps
    for key, raw in el.attrib.items():
        try:
            value = float(raw)
        except ValueError:
            continue
        if key == "speed":
            fps = value
        else:
            frames[key] = int(value)
    return frames, fps


def _slerp(a: tuple[float, float, float, float], b: tuple[float, float, float, float], t: float):
    dot = sum(x * y for x, y in zip(a, b))
    if dot < 0.0:
        b = (-b[0], -b[1], -b[2], -b[3])
        dot = -dot
    if dot > 0.9995:
        out = tuple(x + (y - x) * t for x, y in zip(a, b))
    else:
        theta = math.acos(min(1.0, dot))
        s = math.sin(theta)
        wa, wb = math.sin((1 - t) * theta) / s, math.sin(t * theta) / s
        out = tuple(wa * x + wb * y for x, y in zip(a, b))
    n = math.sqrt(sum(v * v for v in out)) or 1.0
    return tuple(v / n for v in out)


def interpolated_poses(arm: SpmArmature, frame: float) -> list[JointPose]:
    keys = arm.frames
    if frame <= keys[0][0]:
        return keys[0][1]
    if frame >= keys[-1][0]:
        return keys[-1][1]
    for i in range(len(keys) - 1):
        f1, f2 = keys[i][0], keys[i + 1][0]
        if f1 <= frame < f2:
            t = (frame - f1) / (f2 - f1)
            out: list[JointPose] = []
            for p1, p2 in zip(keys[i][1], keys[i + 1][1]):
                out.append(
                    JointPose(
                        loc=tuple(a + (b - a) * t for a, b in zip(p1.loc, p2.loc)),
                        rot=_slerp(p1.rot, p2.rot, t),
                        scale=tuple(a + (b - a) * t for a, b in zip(p1.scale, p2.scale)),
                    )
                )
            return out
    return keys[-1][1]


def _world_matrices(arm: SpmArmature, poses: list[JointPose]) -> list[Mat4]:
    locals_ = [pose_matrix(p) for p in poses]
    world: list[Optional[Mat4]] = [None] * len(poses)

    def resolve(j: int) -> Mat4:
        cached = world[j]
        if cached is not None:
            return cached
        parent = arm.parents[j]
        result = locals_[j] if parent == -1 else mat_mul(resolve(parent), locals_[j])
        world[j] = result
        return result

    return [resolve(j) for j in range(len(poses))]


def bind_inverse(world: Mat4) -> Mat4:
    """Inverse of a joint's bind matrix. A joint collapsed to nothing in the bind pose (xochita's `fingers.*`) has none:
    `CMatrix4::getInverse` then fails and STK keeps the identity (sp_mesh.cpp:L156-L162)."""
    try:
        return affine_inverse(world)
    except ValueError:
        return [[1.0 if i == j else 0.0 for j in range(4)] for i in range(4)]


class SkinSampler:
    """Skins bind-pose vertices to any frame, across every armature of the mesh (joints are numbered mesh-wide)."""

    def __init__(self, arms: list[SpmArmature]):
        self.arms = arms
        self.total = max((a.joint_offset + a.used_count for a in arms), default=0)
        self.bind = [_world_matrices(a, interpolated_poses(a, a.bind_frame)) for a in arms]
        self.inv_bind = [[bind_inverse(m) for m in w] for w in self.bind]
        self.names = [""] * self.total
        for a in arms:
            for local in range(a.used_count):
                self.names[a.joint_offset + local] = a.joint_names[local]

    def skin_matrices(self, frame: float) -> list[Optional[Mat4]]:
        out: list[Optional[Mat4]] = [None] * self.total
        for a, inv in zip(self.arms, self.inv_bind):
            world = _world_matrices(a, interpolated_poses(a, frame))
            for local in range(a.used_count):
                out[a.joint_offset + local] = mat_mul(world[local], inv[local])
        return out

    def skin_vertex(self, mats: list[Optional[Mat4]], pos: Vec3, joints: tuple[int, ...], weights: tuple[float, ...]):
        total = sum(weights) or 1.0
        x = y = z = 0.0
        for j, w in zip(joints, weights):
            if w <= 0.0:
                continue
            m = mats[j]
            px, py, pz = mat_apply(m, pos) if m is not None else pos
            f = w / total
            x += px * f
            y += py * f
            z += pz * f
        return (x, y, z)


def _jacobi_eigen4(a: list[list[float]]) -> tuple[list[float], list[list[float]]]:
    n = 4
    v = [[1.0 if i == j else 0.0 for j in range(n)] for i in range(n)]
    a = [row[:] for row in a]
    for _ in range(60):
        off = sum(a[i][j] ** 2 for i in range(n) for j in range(i + 1, n))
        if off < 1e-18:
            break
        for p in range(n - 1):
            for q in range(p + 1, n):
                if abs(a[p][q]) < 1e-20:
                    continue
                theta = (a[q][q] - a[p][p]) / (2.0 * a[p][q])
                t = (1.0 if theta >= 0 else -1.0) / (abs(theta) + math.sqrt(theta * theta + 1.0))
                c = 1.0 / math.sqrt(t * t + 1.0)
                s = t * c
                for k in range(n):
                    akp, akq = a[k][p], a[k][q]
                    a[k][p], a[k][q] = c * akp - s * akq, s * akp + c * akq
                for k in range(n):
                    apk, aqk = a[p][k], a[q][k]
                    a[p][k], a[q][k] = c * apk - s * aqk, s * apk + c * aqk
                for k in range(n):
                    vkp, vkq = v[k][p], v[k][q]
                    v[k][p], v[k][q] = c * vkp - s * vkq, s * vkp + c * vkq
    return [a[i][i] for i in range(n)], v


def fit_rigid(src: list[Vec3], dst: list[Vec3]) -> tuple[tuple[float, float, float, float], Vec3, float]:
    """Horn's closed-form rotation + translation taking `src` onto `dst`: ((x, y, z, w), t, rms)."""
    n = len(src)
    pc = tuple(sum(p[i] for p in src) / n for i in range(3))
    qc = tuple(sum(q[i] for q in dst) / n for i in range(3))
    s = [[0.0] * 3 for _ in range(3)]
    for p, q in zip(src, dst):
        for i in range(3):
            for j in range(3):
                s[i][j] += (p[i] - pc[i]) * (q[j] - qc[j])
    sxx, sxy, sxz = s[0]
    syx, syy, syz = s[1]
    szx, szy, szz = s[2]
    nm = [
        [sxx + syy + szz, syz - szy, szx - sxz, sxy - syx],
        [syz - szy, sxx - syy - szz, sxy + syx, szx + sxz],
        [szx - sxz, sxy + syx, -sxx + syy - szz, syz + szy],
        [sxy - syx, szx + sxz, syz + szy, -sxx - syy + szz],
    ]
    vals, vecs = _jacobi_eigen4(nm)
    k = max(range(4), key=lambda i: vals[i])
    w, x, y, z = (vecs[r][k] for r in range(4))
    norm = math.sqrt(w * w + x * x + y * y + z * z) or 1.0
    w, x, y, z = w / norm, x / norm, y / norm, z / norm
    if w < 0:
        w, x, y, z = -w, -x, -y, -z
    rot = (
        (1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)),
        (2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)),
        (2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)),
    )
    t = tuple(qc[i] - sum(rot[i][j] * pc[j] for j in range(3)) for i in range(3))
    err = 0.0
    for p, q in zip(src, dst):
        for i in range(3):
            d = sum(rot[i][j] * p[j] for j in range(3)) + t[i] - q[i]
            err += d * d
    return (x, y, z, w), t, math.sqrt(err / n)


def _to_rbx(p: Vec3) -> Vec3:
    # STK -> Roblox: S = diag(1, 1, -1), METERS_PER_STUD = 1 (coords.py).
    return (p[0], p[1], -p[2])


def clip_frame_ranges(frames: dict[str, int]) -> dict[str, tuple[int, int]]:
    """Inclusive frame ranges of the steer pose strip and each one-shot clip (kart_model.cpp:L1114-L1123, L1164-L1172)."""
    ranges = {"steer": (min(frames["left"], frames["right"]), max(frames["left"], frames["right"]))}
    for name, (start_key, end_keys) in zip(("win", "lose", "jump"), CLIP_ENDS):
        start = frames.get(start_key)
        if start is None:
            continue
        ranges[name] = (start, next((frames[k] for k in end_keys if k in frames), start))
    return ranges


def _apply_rms(src: list[Vec3], dst: list[Vec3], q: tuple[float, float, float, float], t: Vec3) -> float:
    x, y, z, w = q
    rot = (
        (1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)),
        (2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)),
        (2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)),
    )
    err = 0.0
    for p, d in zip(src, dst):
        for i in range(3):
            e = sum(rot[i][j] * p[j] for j in range(3)) + t[i] - d[i]
            err += e * e
    return math.sqrt(err / max(len(src), 1))


def sample_frames(frames: dict[str, int], stride: int = SAMPLE_STRIDE) -> list[int]:
    wanted = {v for k, v in frames.items() if v >= 0 and k != "speed"}
    for start_key, end_keys in CLIP_ENDS:
        start = frames.get(start_key)
        if start is None:
            continue
        end = next((frames[k] for k in end_keys if k in frames), start)
        wanted.update(range(start, end + 1, stride))
        wanted.add(end)
    return sorted(wanted)


def analyze_kart(
    kart_dir: Path,
    model_file: str,
    submesh_vertex_counts: list[int],
    stride: int = SAMPLE_STRIDE,
) -> Optional[dict[str, Any]]:
    """Per-submesh animation class + sampled rigid transforms. `submesh_vertex_counts` is in file order."""
    frames, fps = read_animation_frames(kart_dir / "kart.xml")
    if "left" not in frames or "right" not in frames or "straight" not in frames:
        return None
    arms = read_spm_armatures(kart_dir / model_file)
    skin = arms[0].vertex_skin
    pos = arms[0].vertex_positions
    if sum(submesh_vertex_counts) != len(skin) or len(pos) != len(skin):
        return None
    sampler = SkinSampler(arms)
    probe_frames = [frames["left"], frames["straight"], frames["right"]]
    for key in ("start-winning-loop", "start-losing-loop", "start-jump-loop"):
        if key in frames:
            probe_frames.append(frames[key])
    probe_mats = [sampler.skin_matrices(f) for f in probe_frames]

    submeshes: list[dict[str, Any]] = []
    offset = 0
    for index, count in enumerate(submesh_vertex_counts):
        moving = 0
        steer_weight = 0.0
        for v in range(offset, offset + count):
            joints, weights = skin[v]
            posed = [sampler.skin_vertex(m, pos[v], joints, weights) for m in probe_mats]
            reach = max(math.dist(a, b) for a in posed for b in posed)
            if reach > MOVING_DISTANCE_M:
                moving += 1
            for j, w in zip(joints, weights):
                name = sampler.names[j].lower() if 0 <= j < len(sampler.names) else ""
                if any(tok in name for tok in STEER_BONE_TOKENS):
                    steer_weight += w
        frac = moving / count if count else 0.0
        group = None
        if frac >= MOVING_VERTEX_FRACTION:
            group = "steer" if steer_weight / max(count, 1) >= 0.5 else "driver"
        submeshes.append(
            {"index": index, "vertices": count, "moving_fraction": round(frac, 3), "group": group, "offset": offset}
        )
        offset += count

    sample_list = sample_frames(frames, stride)
    sample_mats = {f: sampler.skin_matrices(f) for f in sample_list}
    steer_frames = [frames["left"], frames["straight"], frames["right"]]
    clip_ranges = clip_frame_ranges(frames)

    def posed(v: int, f: int) -> Vec3:
        return _to_rbx(sampler.skin_vertex(sample_mats[f], pos[v], *skin[v]))

    def submesh_indices(sm: dict[str, Any]) -> list[int]:
        step = max(1, sm["vertices"] // 120)
        return list(range(sm["offset"], sm["offset"] + sm["vertices"], step))

    groups: dict[str, Any] = {}
    for gname in ("driver", "steer"):
        members = [s for s in submeshes if s["group"] == gname]
        for _ in range(3):  # drop submeshes that do not follow the group's rigid motion, then refit
            if not members:
                break
            idxs = [v for sm in members for v in submesh_indices(sm)]
            idxs = idxs[:: max(1, len(idxs) // MAX_FIT_VERTICES)] if len(idxs) > MAX_FIT_VERTICES else idxs
            src = [_to_rbx(pos[v]) for v in idxs]
            fits = {}
            for f in steer_frames:
                q, t, _ = fit_rigid(src, [posed(v, f) for v in idxs])
                fits[f] = (q, t)
            kept = []
            for sm in members:
                worst = 0.0
                for f in steer_frames:
                    q, t = fits[f]
                    sub = submesh_indices(sm)
                    worst = max(worst, _apply_rms([_to_rbx(pos[v]) for v in sub], [posed(v, f) for v in sub], q, t))
                if worst <= SUBMESH_MAX_RMS_M:
                    kept.append(sm)
            if len(kept) == len(members):
                break
            members = kept
        for s in submeshes:
            if s["group"] == gname and s not in members:
                s["group"] = None
        if not members:
            continue
        idxs = [v for sm in members for v in submesh_indices(sm)]
        if len(idxs) > MAX_FIT_VERTICES:
            idxs = idxs[:: len(idxs) // MAX_FIT_VERTICES]
        src = [_to_rbx(pos[v]) for v in idxs]
        samples: list[list[float]] = []
        rms_by_frame: dict[int, float] = {}
        for f in sample_list:
            q, t, rms = fit_rigid(src, [posed(v, f) for v in idxs])
            samples.append([f, *(round(c, 5) for c in q), *(round(c, 5) for c in t)])
            rms_by_frame[f] = rms
        clip_rms = {
            name: max(r for f, r in rms_by_frame.items() if lo <= f <= hi) for name, (lo, hi) in clip_ranges.items()
        }
        clip_ok = {name: clip_rms[name] <= CLIP_MAX_RMS_M[name] for name in clip_rms}
        groups[gname] = {
            "submeshes": [s["index"] for s in members],
            "samples": samples,
            "clip_rms_m": {k: round(v, 4) for k, v in clip_rms.items()},
            "clip_ok": clip_ok,
            "steer_pose_rms_m": round(clip_rms.get("steer", 0.0), 4),
            "max_rms_m": round(max(rms_by_frame.values()), 4),
            "fit_vertices": len(idxs),
            "pivot": [round(sum(p[i] for p in src) / len(src), 4) for i in range(3)],
        }
    return {"fps": fps, "frames": frames, "submeshes": submeshes, "groups": groups, "stride": stride}


def compact_anim_json(anim: dict[str, Any], limit: int = 15000) -> str:
    """Single-line JSON of `anim` for a Roblox string attribute (add-on karts have no generated Lua module).

    Samples are thinned (named STK frames are always kept) until the text fits `limit`; "" when nothing fits.
    """
    named = set(anim["frames"].values())
    for thin in (1, 2, 3, 4, 6, 8, 12):
        doc: dict[str, Any] = {"fps": anim["fps"], "frames": anim["frames"], "groups": {}}
        for gname, g in anim["groups"].items():
            rows = [r for i, r in enumerate(g["samples"]) if int(r[0]) in named or i % thin == 0]
            doc["groups"][gname] = {"ok": g["clip_ok"], "pivot": g["pivot"], "samples": [v for r in rows for v in r]}
        text = json.dumps(doc, separators=(",", ":"))
        if len(text) <= limit:
            return text
    return ""


def kart_anim_for_report(kart_dir: Path, model_file: str, submesh_vertex_counts: list[int]) -> Optional[dict[str, Any]]:
    try:
        return analyze_kart(kart_dir, model_file, submesh_vertex_counts)
    except (ValueError, IndexError, KeyError, struct.error, ZeroDivisionError, ET.ParseError):
        return None


def emit_kart_anim_luau(reports: list[dict[str, Any]], out_path: Path) -> None:
    """Emit `src/shared/kart/KartAnimData.lua` (one entry per kart with an animated driver or wheel part)."""
    lines = [
        "--!strict",
        "-- src/shared/kart/KartAnimData.lua",
        "-- SPDX-License-Identifier: GPL-3.0-or-later",
        "-- AUTO-GENERATED by tools/stk2rbx/kart_anim.py (rev 18627). Do not edit by hand.",
        "-- ported from src/karts/kart_model.cpp:L167-L195, L1380-L1405 and lib/graphics_engine/include/ge_animation.hpp:L193-L253",
        "-- Samples are flat {frame, qx, qy, qz, qw, tx, ty, tz} rigid fits of STK's skinned animation, kart-local studs.",
        "",
        "export type AnimGroup = { parts: { string }, ok: { [string]: boolean }, pivot: { number }, samples: { number } }",
        "export type KartAnim = { fps: number, frames: { [string]: number }, groups: { [string]: AnimGroup } }",
        "",
        "local KartAnimData = {}",
        "",
        "KartAnimData.karts = table.freeze({",
    ]
    for rep in sorted(reports, key=lambda r: r["kart_id"]):
        anim = rep.get("anim")
        if not anim or not anim.get("groups"):
            continue
        lines.append(f'\t["{rep["kart_id"]}"] = table.freeze({{')
        lines.append(f"\t\tfps = {anim['fps']:g},")
        frames = ", ".join(f'["{k}"] = {v}' for k, v in sorted(anim["frames"].items()))
        lines.append(f"\t\tframes = table.freeze({{ {frames} }}),")
        lines.append("\t\tgroups = table.freeze({")
        for gname, g in sorted(anim["groups"].items()):
            parts = ", ".join(f'"{p}"' for p in g["parts"])
            flat = ", ".join(f"{v:g}" for row in g["samples"] for v in row)
            lines.append(f"\t\t\t{gname} = table.freeze({{")
            lines.append(f"\t\t\t\tparts = table.freeze({{ {parts} }}),")
            ok = ", ".join(f"{k} = {'true' if v else 'false'}" for k, v in sorted(g["clip_ok"].items()))
            lines.append(f"\t\t\t\tok = table.freeze({{ {ok} }}),")
            lines.append(f"\t\t\t\tpivot = table.freeze({{ {', '.join(f'{v:g}' for v in g['pivot'])} }}),")
            lines.append(f"\t\t\t\tsamples = table.freeze({{ {flat} }}),")
            lines.append("\t\t\t}),")
        lines.append("\t\t}),")
        lines.append("\t}),")
    lines.append("}) :: { [string]: KartAnim }")
    lines.append("")
    lines.append("return table.freeze(KartAnimData)")
    lines.append("")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(lines), encoding="utf-8", newline="\n")
