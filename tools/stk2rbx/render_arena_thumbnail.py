# SPDX-License-Identifier: GPL-3.0-or-later
"""Flat-shaded preview of an add-on soccer arena, for an add-on whose own screenshot may not be uploaded.

Draws only geometry, in flat colours chosen by material: no STK texture, puck, logo or text can reach the image.
Used for `fan`, whose screenshot shows the STK-logo puck (assets/addons_allowlist.json `icon_file`).

    python -m tools.stk2rbx.render_arena_thumbnail <extracted add-on dir> <out.png>
"""
from __future__ import annotations

import math
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

from .addon_sync import repair_xml
from .substitute_textures import write_png
from .track_emit import _transform_sub_stk, read_spm_mesh

WIDTH, HEIGHT, SUPERSAMPLE = 640, 360, 2
YAW_DEG, PITCH_DEG = 58.0, 38.0
MAX_BASE_Y = 8.0  # metres: roof, balloons and gantries above this would hide the pitch
FIT_MARGIN = 0.04
BACKGROUND_TOP, BACKGROUND_BOTTOM = (30, 44, 68), (12, 18, 30)
MATERIAL_RGB = {
    "bablue.jpg": (52, 118, 214),
    "bared.jpg": (206, 68, 62),
    "goal.png": (232, 236, 244),
    "stk_greymetal_a.png": (176, 184, 196),
    "stk_metalrustedblue_a.png": (92, 116, 148),
}
DEFAULT_RGB = (128, 134, 146)
SEE_THROUGH = {"goal.png": 0.4}  # the net: blended, never hides what is behind it


def _triangles(src: Path):
    """(material, three STK-space points) of the track mesh and every placed, visible scene object."""
    scene = ET.fromstring(repair_xml((src / "scene.xml").read_bytes())[0])
    placed = [(read_spm_mesh(src / scene.find("track").get("model")).submeshes, None)]
    for obj in scene.findall("object"):
        # Physics-only boxes and the movable puck (STK logo) are left out.
        if obj.get("interaction") != "ghost" or not (src / obj.get("model", "")).is_file():
            continue
        xyz, hpr, scale = (tuple(float(v) for v in obj.get(k).split()) for k in ("xyz", "hpr", "scale"))
        placed.append((read_spm_mesh(src / obj.get("model")).submeshes, (xyz, hpr, scale)))
    for submeshes, transform in placed:
        for sub in submeshes:
            if transform is not None:
                sub = _transform_sub_stk(sub, *transform)
            material = (sub.texture_1 or "").lower()
            for i in range(0, len(sub.indices_stk), 3):
                points = [sub.positions_stk[j] for j in sub.indices_stk[i : i + 3]]
                if min(p[1] for p in points) <= MAX_BASE_Y:
                    yield material, points


def render(src: Path, out: Path) -> None:
    yaw, pitch = math.radians(YAW_DEG), math.radians(PITCH_DEG)
    cy, sy, cp, sp = math.cos(yaw), math.sin(yaw), math.cos(pitch), math.sin(pitch)

    def project(p):
        x, y, z = p
        rx, rz = x * cy - z * sy, x * sy + z * cy
        return rx, y * cp + rz * sp, rz * cp - y * sp  # screen x, screen up, depth (larger = farther)

    tris = [(m, [project(p) for p in pts], pts) for m, pts in _triangles(src)]
    xs = [p[0] for _, q, _ in tris for p in q]
    ys = [p[1] for _, q, _ in tris for p in q]
    w, h = WIDTH * SUPERSAMPLE, HEIGHT * SUPERSAMPLE
    scale = (1.0 - 2.0 * FIT_MARGIN) * min(w / (max(xs) - min(xs)), h / (max(ys) - min(ys)))
    mid_x, mid_y = (max(xs) + min(xs)) / 2, (max(ys) + min(ys)) / 2

    pixels = [
        tuple(int(a + (b - a) * row / h) for a, b in zip(BACKGROUND_TOP, BACKGROUND_BOTTOM))
        for row in range(h)
        for _ in range(w)
    ]
    depth = [math.inf] * (w * h)
    light = (0.35, 0.85, -0.4)
    norm = math.sqrt(sum(c * c for c in light))
    # Opaque first, then the blended net, far to near.
    tris.sort(key=lambda t: (t[0] in SEE_THROUGH, -sum(p[2] for p in t[1])))
    for material, q, pts in tris:
        a, b, c = pts
        u, v = [b[i] - a[i] for i in range(3)], [c[i] - a[i] for i in range(3)]
        n = (u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0])
        length = math.sqrt(sum(k * k for k in n)) or 1.0
        shade = 0.55 + 0.45 * abs(sum(n[i] * light[i] for i in range(3))) / (length * norm)
        shade *= max(0.55, 1.0 + min(0.0, sum(p[1] for p in pts) / 3.0) * 0.14)  # the pits read as deep
        rgb = tuple(min(255, int(k * shade)) for k in MATERIAL_RGB.get(material, DEFAULT_RGB))
        alpha = SEE_THROUGH.get(material, 1.0)
        s = [((p[0] - mid_x) * scale + w / 2, h / 2 - (p[1] - mid_y) * scale, p[2]) for p in q]
        (x0, y0, z0), (x1, y1, z1), (x2, y2, z2) = s
        det = (y1 - y2) * (x0 - x2) + (x2 - x1) * (y0 - y2)
        if abs(det) < 1e-9:
            continue
        for py in range(max(0, int(min(y0, y1, y2))), min(h, int(max(y0, y1, y2)) + 1)):
            for px in range(max(0, int(min(x0, x1, x2))), min(w, int(max(x0, x1, x2)) + 1)):
                l0 = ((y1 - y2) * (px + 0.5 - x2) + (x2 - x1) * (py + 0.5 - y2)) / det
                l1 = ((y2 - y0) * (px + 0.5 - x2) + (x0 - x2) * (py + 0.5 - y2)) / det
                l2 = 1.0 - l0 - l1
                if l0 < -1e-9 or l1 < -1e-9 or l2 < -1e-9:
                    continue
                z = l0 * z0 + l1 * z1 + l2 * z2
                i = py * w + px
                if z >= depth[i] + 1e-6:
                    continue
                if alpha >= 1.0:
                    depth[i] = z
                    pixels[i] = rgb
                else:
                    pixels[i] = tuple(int(o + (k - o) * alpha) for o, k in zip(pixels[i], rgb))

    small = []
    for row in range(HEIGHT):
        for col in range(WIDTH):
            block = [
                pixels[(row * SUPERSAMPLE + dy) * w + col * SUPERSAMPLE + dx]
                for dy in range(SUPERSAMPLE)
                for dx in range(SUPERSAMPLE)
            ]
            small.append((*(sum(p[i] for p in block) // len(block) for i in range(3)), 255))
    write_png(out, WIDTH, HEIGHT, small)


if __name__ == "__main__":
    render(Path(sys.argv[1]), Path(sys.argv[2]))
