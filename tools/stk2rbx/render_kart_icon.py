# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline thumbnail of a converted add-on kart: the assembly ``.glb`` z-buffered and textured on a transparent ground,
with the STK-style white outline. Only the model is drawn (no HUD, cursor, text or logo of our own).

Used for an allowlist ``icon_file`` when the archive's own icon cannot be uploaded or is unreadable. Run from the repo
root on the converter's extracted copy, so texture replacements are already applied:

    python -m tools.stk2rbx.render_kart_icon <assembly.glb> <texture_dir> <out.png> [--yaw 35] [--elevation 22]

The GLB is in Roblox space (right-handed, +Y up, the kart faces -Z). At yaw 0 the camera stands in front of the kart and
looks along +Z, so the screen's right is world -X: drawing +X to the right would mirror the picture. A positive
elevation puts the camera above the kart. Standard library only; a non-8-bit PNG or a JPEG texture needs Pillow.
"""

from __future__ import annotations

import argparse
import json
import math
import struct
from pathlib import Path
from typing import Iterator, Optional

from .substitute_textures import Pixel, read_png, write_png

DEFAULT_YAW_DEG = 35.0
DEFAULT_ELEVATION_DEG = 22.0
ICON_SIZE = 512
SUPERSAMPLE = 3
OUTLINE_PX = 4  # white rim at the final size, as STK kart icons have
MARGIN = 0.08
_UNTEXTURED = (170, 170, 170, 255)

Vec = tuple[float, float, float]
Texture = tuple[int, int, list[Pixel]]


def _quat_matrix(q: list[float]) -> list[list[float]]:
    x, y, z, w = q
    return [
        [1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
        [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
        [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)],
    ]


def read_glb_triangles(path: Path) -> Iterator[tuple[list[Vec], list[tuple[float, float]], Optional[list[Vec]], str]]:
    """``(corners, uvs, vertex colours 0..1 or None, material name)`` for every triangle, node transforms applied."""
    data = path.read_bytes()
    if data[:4] != b"glTF":
        raise ValueError(f"{path.name}: not a binary glTF")
    json_len = struct.unpack("<I", data[12:16])[0]
    doc = json.loads(data[20 : 20 + json_len])
    blob = data[20 + json_len + 8 :]

    def values(index: int) -> list[tuple[float, ...]]:
        acc = doc["accessors"][index]
        view = doc["bufferViews"][acc["bufferView"]]
        code, size = {5126: ("f", 4), 5123: ("H", 2), 5125: ("I", 4), 5121: ("B", 1)}[acc["componentType"]]
        count = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}[acc["type"]]
        offset = view.get("byteOffset", 0) + acc.get("byteOffset", 0)
        stride = view.get("byteStride") or count * size
        return [struct.unpack_from("<" + code * count, blob, offset + k * stride) for k in range(acc["count"])]

    def walk(node_index: int, parents: list[dict]) -> Iterator:
        node = doc["nodes"][node_index]
        chain = [node, *parents]

        def place(p: tuple[float, ...]) -> Vec:
            x, y, z = p
            for n in chain:  # node first, then its parents
                sx, sy, sz = n.get("scale", (1, 1, 1))
                x, y, z = x * sx, y * sy, z * sz
                if "rotation" in n:
                    m = _quat_matrix(n["rotation"])
                    x, y, z = (m[r][0] * x + m[r][1] * y + m[r][2] * z for r in range(3))
                tx, ty, tz = n.get("translation", (0, 0, 0))
                x, y, z = x + tx, y + ty, z + tz
            return (x, y, z)

        if "mesh" in node:
            for prim in doc["meshes"][node["mesh"]]["primitives"]:
                attrs = prim["attributes"]
                pos = [place(p) for p in values(attrs["POSITION"])]
                uv = values(attrs["TEXCOORD_0"]) if "TEXCOORD_0" in attrs else [(0.0, 0.0)] * len(pos)
                colours = None
                if "COLOR_0" in attrs:
                    den = {5126: 1.0, 5123: 65535.0, 5121: 255.0}[doc["accessors"][attrs["COLOR_0"]]["componentType"]]
                    colours = [tuple(min(1.0, v / den) for v in c[:3]) for c in values(attrs["COLOR_0"])]
                name = doc["materials"][prim["material"]]["name"] if "material" in prim else ""
                idx = [int(v[0]) for v in values(prim["indices"])]
                for k in range(0, len(idx) - 2, 3):
                    tri = idx[k : k + 3]
                    yield [pos[i] for i in tri], [uv[i] for i in tri], [colours[i] for i in tri] if colours else None, name
        for child in node.get("children", []):
            yield from walk(child, chain)

    scene = doc["scenes"][doc.get("scene", 0)]
    for root in scene.get("nodes", [0]):
        yield from walk(root, [])


def _load_texture(folder: Path, name: str) -> Optional[Texture]:
    stem = name.lower()
    found = next(
        (p for p in sorted(folder.rglob("*")) if p.stem.lower() == stem and p.suffix.lower() in (".png", ".jpg", ".jpeg")),
        None,
    )
    if found is None:
        return None
    try:
        return read_png(found)
    except ValueError:
        from PIL import Image  # only for a JPEG or a 16-bit / interlaced PNG

        with Image.open(found) as im:
            rgba = im.convert("RGBA")
            return rgba.width, rgba.height, list(rgba.getdata())


def camera(point: Vec, yaw_deg: float, elevation_deg: float) -> Vec:
    """World point -> ``(screen x to the right, screen y up, depth away from the camera)``."""
    yaw, el = math.radians(yaw_deg), math.radians(elevation_deg)
    x = point[0] * math.cos(yaw) - point[2] * math.sin(yaw)
    z = point[0] * math.sin(yaw) + point[2] * math.cos(yaw)
    y = point[1] * math.cos(el) + z * math.sin(el)
    depth = z * math.cos(el) - point[1] * math.sin(el)
    return (-x, y, depth)  # the camera looks along +Z, so world +X is on its left


def render(
    glb: Path,
    texture_dir: Path,
    yaw_deg: float = DEFAULT_YAW_DEG,
    elevation_deg: float = DEFAULT_ELEVATION_DEG,
    size: int = ICON_SIZE,
    supersample: int = SUPERSAMPLE,
    outline_px: int = OUTLINE_PX,
) -> list[Pixel]:
    """``size`` x ``size`` RGBA pixels, row major, top row first."""
    tris = [([camera(p, yaw_deg, elevation_deg) for p in pts], uvs, cols, name) for pts, uvs, cols, name in read_glb_triangles(glb)]
    if not tris:
        raise ValueError(f"{glb.name}: no triangles")
    big = size * supersample
    xs = [p[0] for pts, *_ in tris for p in pts]
    ys = [p[1] for pts, *_ in tris for p in pts]
    scale = (1 - 2 * MARGIN) * big / max(max(xs) - min(xs), max(ys) - min(ys), 1e-9)
    mid_x, mid_y = (max(xs) + min(xs)) / 2, (max(ys) + min(ys)) / 2
    textures: dict[str, Optional[Texture]] = {}
    colour: list[Optional[tuple[int, int, int]]] = [None] * (big * big)
    zbuf = [math.inf] * (big * big)

    for pts, uvs, cols, name in tris:
        if name not in textures:
            textures[name] = _load_texture(texture_dir, name)
        tex = textures[name]
        (ax, ay, az), (bx, by, bz), (cx, cy, cz) = [
            ((p[0] - mid_x) * scale + big / 2, big / 2 - (p[1] - mid_y) * scale, p[2]) for p in pts
        ]
        den = (by - cy) * (ax - cx) + (cx - bx) * (ay - cy)
        if abs(den) < 1e-9:
            continue
        # Two-sided light from above, in front and slightly to one side (view space, y up, depth away).
        u = [pts[1][i] - pts[0][i] for i in range(3)]
        w = [pts[2][i] - pts[0][i] for i in range(3)]
        n = [u[1] * w[2] - u[2] * w[1], u[2] * w[0] - u[0] * w[2], u[0] * w[1] - u[1] * w[0]]
        length = math.sqrt(sum(k * k for k in n)) or 1.0
        sign = -1.0 if n[2] > 0 else 1.0  # face the camera
        light = 0.55 + 0.45 * max(0.0, sign * (-0.3 * n[0] + 0.8 * n[1] - 0.5 * n[2]) / length)
        tint = [sum(c[i] for c in cols) / 3 for i in range(3)] if cols else (1.0, 1.0, 1.0)

        for y in range(max(0, int(min(ay, by, cy))), min(big - 1, int(max(ay, by, cy)) + 1) + 1):
            dy = y + 0.5 - cy
            row = y * big
            inside = False
            for x in range(max(0, int(min(ax, bx, cx))), min(big - 1, int(max(ax, bx, cx)) + 1) + 1):
                dx = x + 0.5 - cx
                l1 = ((by - cy) * dx + (cx - bx) * dy) / den
                l2 = ((cy - ay) * dx + (ax - cx) * dy) / den
                l3 = 1.0 - l1 - l2
                if l1 < -1e-9 or l2 < -1e-9 or l3 < -1e-9:
                    if inside:
                        break
                    continue
                inside = True
                z = l1 * az + l2 * bz + l3 * cz
                if z >= zbuf[row + x]:
                    continue
                if tex:
                    tw, th, data = tex
                    tu = l1 * uvs[0][0] + l2 * uvs[1][0] + l3 * uvs[2][0]
                    tv = l1 * uvs[0][1] + l2 * uvs[1][1] + l3 * uvs[2][1]
                    texel = data[int((tv % 1.0) * th) % th * tw + int((tu % 1.0) * tw) % tw]
                else:
                    texel = _UNTEXTURED
                if texel[3] < 128:
                    continue
                zbuf[row + x] = z
                colour[row + x] = tuple(min(255, int(texel[i] * light * tint[i])) for i in range(3))  # type: ignore[assignment]

    return _compose(colour, size, supersample, outline_px * supersample)


def _compose(colour: list[Optional[tuple[int, int, int]]], size: int, supersample: int, radius: int) -> list[Pixel]:
    """Add the white outline at the supersampled size, then box-filter down with premultiplied alpha."""
    big = size * supersample
    covered = bytes(0 if c is None else 1 for c in colour)
    across = bytearray(big * big)
    for y in range(big):
        row = covered[y * big : (y + 1) * big]
        if 1 in row:
            for x in range(big):
                across[y * big + x] = row.find(1, max(0, x - radius), x + radius + 1) >= 0
    rim = bytearray(big * big)
    for x in range(big):
        column = bytes(across[x::big])
        if 1 in column:
            for y in range(big):
                rim[y * big + x] = column.find(1, max(0, y - radius), y + radius + 1) >= 0
    out: list[Pixel] = []
    for y in range(size):
        for x in range(size):
            r = g = b = hits = 0
            for sy in range(y * supersample, (y + 1) * supersample):
                for sx in range(x * supersample, (x + 1) * supersample):
                    i = sy * big + sx
                    c = colour[i]
                    if c is None:
                        if not rim[i]:
                            continue
                        c = (255, 255, 255)
                    r, g, b, hits = r + c[0], g + c[1], b + c[2], hits + 1
            if hits:
                out.append((r // hits, g // hits, b // hits, hits * 255 // (supersample * supersample)))
            else:
                out.append((0, 0, 0, 0))
    return out


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("glb", type=Path, help="the converted kart's *_assembly.glb")
    parser.add_argument("textures", type=Path, help="folder holding its textures (the converter's extracted copy)")
    parser.add_argument("out", type=Path)
    parser.add_argument("--yaw", type=float, default=DEFAULT_YAW_DEG)
    parser.add_argument("--elevation", type=float, default=DEFAULT_ELEVATION_DEG)
    args = parser.parse_args(argv)
    write_png(args.out, ICON_SIZE, ICON_SIZE, render(args.glb, args.textures, args.yaw, args.elevation))
    print(f"saved {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
