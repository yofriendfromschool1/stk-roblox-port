# SPDX-License-Identifier: GPL-3.0-or-later
"""Build the derived and self-authored VFX textures (standard library only).

1. CC0 substitutes for STK textures that carry no license grant at rev 18627:
   - textures/smoke_nitro.png  -> assets/vfx/particles/smoke_nitro_cc0.png
   - textures/skidmarks.png    -> assets/vfx/skidmarks/skidmarks_cc0.png
   - textures/rain.png         -> assets/vfx/particles/rain_streak_cc0.png
   All are generated procedurally here; no upstream pixels are read.

2. Lossless 90 degree rotations of the CC-BY-SA 3.0 slipstream textures. STK maps U (image X)
   along the funnel (slip_stream.cpp:L283-L415); Roblox maps image Y along a Beam, so the image
   is turned so that upstream X runs down the new Y axis.

Usage (repo root): python tools/vfx/make_vfx_textures.py
"""

from __future__ import annotations

import math
import random
import struct
import zlib
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
SLIPSTREAM_NAMES = ("slipstream", "slipstream2", "slipstream_bonus")

Pixel = tuple[int, int, int, int]


def _chunk(tag: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)


def write_png(path: Path, width: int, height: int, pixels: list[Pixel]) -> None:
    raw = bytearray()
    for y in range(height):
        raw.append(0)  # filter: none
        for r, g, b, a in pixels[y * width : (y + 1) * width]:
            raw += bytes((r, g, b, a))
    header = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(
        PNG_SIGNATURE + _chunk(b"IHDR", header) + _chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + _chunk(b"IEND", b"")
    )


def read_png_rgba8(path: Path) -> tuple[int, int, list[Pixel]]:
    """Decode a non-interlaced 8-bit RGBA PNG."""
    data = path.read_bytes()
    if data[:8] != PNG_SIGNATURE:
        raise ValueError(f"{path} is not a PNG")
    pos = 8
    width = height = 0
    idat = bytearray()
    while pos < len(data):
        (length,) = struct.unpack(">I", data[pos : pos + 4])
        tag = data[pos + 4 : pos + 8]
        body = data[pos + 8 : pos + 8 + length]
        if tag == b"IHDR":
            width, height, depth, color_type, _, _, interlace = struct.unpack(">IIBBBBB", body)
            if depth != 8 or color_type != 6 or interlace != 0:
                raise ValueError(f"{path}: expected 8-bit non-interlaced RGBA")
        elif tag == b"IDAT":
            idat += body
        elif tag == b"IEND":
            break
        pos += 12 + length

    raw = zlib.decompress(bytes(idat))
    stride = width * 4
    previous = bytearray(stride)
    pixels: list[Pixel] = []
    offset = 0
    for _ in range(height):
        filter_type = raw[offset]
        line = bytearray(raw[offset + 1 : offset + 1 + stride])
        offset += stride + 1
        for i in range(stride):
            left = line[i - 4] if i >= 4 else 0
            up = previous[i]
            up_left = previous[i - 4] if i >= 4 else 0
            if filter_type == 1:
                predictor = left
            elif filter_type == 2:
                predictor = up
            elif filter_type == 3:
                predictor = (left + up) // 2
            elif filter_type == 4:
                p = left + up - up_left
                pa, pb, pc = abs(p - left), abs(p - up), abs(p - up_left)
                predictor = left if pa <= pb and pa <= pc else (up if pb <= pc else up_left)
            elif filter_type == 0:
                predictor = 0
            else:
                raise ValueError(f"{path}: unknown filter {filter_type}")
            line[i] = (line[i] + predictor) & 0xFF
        previous = line
        pixels.extend((line[x], line[x + 1], line[x + 2], line[x + 3]) for x in range(0, stride, 4))
    return width, height, pixels


def transpose(width: int, height: int, pixels: list[Pixel]) -> tuple[int, int, list[Pixel]]:
    """Swap the axes: new (x, y) = old (y, x), so old X runs down the new Y."""
    return height, width, [pixels[x * width + y] for y in range(width) for x in range(height)]


class ValueNoise:
    """Seeded, tileable 2D value noise."""

    def __init__(self, seed: int, period_x: int, period_y: int) -> None:
        rng = random.Random(seed)
        self.px = period_x
        self.py = period_y
        self.grid = [rng.random() for _ in range(period_x * period_y)]

    def at(self, x: float, y: float) -> float:
        x0, y0 = math.floor(x), math.floor(y)
        fx, fy = x - x0, y - y0
        fx = fx * fx * (3 - 2 * fx)
        fy = fy * fy * (3 - 2 * fy)

        def sample(ix: int, iy: int) -> float:
            return self.grid[(iy % self.py) * self.px + (ix % self.px)]

        top = sample(x0, y0) * (1 - fx) + sample(x0 + 1, y0) * fx
        bottom = sample(x0, y0 + 1) * (1 - fx) + sample(x0 + 1, y0 + 1) * fx
        return top * (1 - fy) + bottom * fy


def _smoothstep(edge0: float, edge1: float, x: float) -> float:
    t = min(1.0, max(0.0, (x - edge0) / (edge1 - edge0)))
    return t * t * (3 - 2 * t)


def make_smoke_puff(size: int = 128) -> list[Pixel]:
    """Soft, lumpy, faint cyan puff (nitro exhaust smoke).

    Matches the aggregate look of upstream smoke_nitro.png so the alphablend puffs tint the scene
    slightly instead of greying out the additive blue flame behind them. Only these measured
    statistics were taken from upstream (no pixels are read or copied): alpha-weighted RGB about
    (143, 193, 203), peak alpha about 38/255, mean alpha about 15/255.
    """
    coarse = ValueNoise(1701, 8, 8)
    fine = ValueNoise(42, 16, 16)
    pixels: list[Pixel] = []
    peak_alpha = 0.15  # 38/255
    tint = (143, 193, 203)
    for y in range(size):
        for x in range(size):
            u = (x + 0.5) / size * 2 - 1
            v = (y + 0.5) / size * 2 - 1
            lump = coarse.at((u + 1) * 3.2, (v + 1) * 3.2) - 0.5
            grain = fine.at((u + 1) * 7.0, (v + 1) * 7.0) - 0.5
            radius = math.hypot(u, v) + 0.30 * lump + 0.08 * grain
            body = (1 - _smoothstep(0.45, 1.0, radius)) * (0.62 + 0.30 * lump + 0.12 * grain)
            alpha = min(1.0, max(0.0, body)) * peak_alpha / 0.71
            shade = 1.0 + 0.10 * lump
            r, g, b = (min(255, max(0, int(round(c * shade)))) for c in tint)
            pixels.append((r, g, b, int(round(min(peak_alpha, alpha) * 255))))
    return pixels


def make_skid_ribbon(width: int = 64, height: int = 512) -> list[Pixel]:
    """Tyre rubber ribbon: soft edges across X, tread grooves running along Y (tiles in Y).

    White RGB so the Trail's vertex colour supplies STK's skid grey (skid_marks.cpp:L48-L50).
    """
    streak = ValueNoise(7, 32, 8)
    speckle = ValueNoise(99, 32, 128)
    grooves = (0.30, 0.50, 0.70)
    pixels: list[Pixel] = []
    for y in range(height):
        for x in range(width):
            u = (x + 0.5) / width
            edge = _smoothstep(0.0, 0.16, u) * _smoothstep(0.0, 0.16, 1 - u)
            groove = 1.0
            for centre in grooves:
                groove *= 1 - 0.45 * (1 - _smoothstep(0.015, 0.045, abs(u - centre)))
            along = streak.at(x / width * 32, y / height * 8)
            grain = speckle.at(x / width * 32, y / height * 128)
            alpha = edge * groove * (0.78 + 0.22 * along) * (0.82 + 0.28 * grain)
            pixels.append((255, 255, 255, int(round(min(1.0, max(0.0, alpha)) * 255))))
    return pixels


def make_rain_streak(size: int = 64) -> list[Pixel]:
    """One thin vertical raindrop streak, fading out at both ends (rain weather particle)."""
    pixels: list[Pixel] = []
    for y in range(size):
        for x in range(size):
            across = abs((x + 0.5) / size - 0.5)
            along = (y + 0.5) / size
            core = 1 - _smoothstep(0.008, 0.028, across)
            ends = _smoothstep(0.02, 0.4, along) * _smoothstep(0.02, 0.15, 1 - along)
            pixels.append((205, 215, 230, int(round(min(1.0, core * ends) * 190))))
    return pixels


def main() -> None:
    rain = REPO_ROOT / "assets" / "vfx" / "particles" / "rain_streak_cc0.png"
    write_png(rain, 64, 64, make_rain_streak())
    print(f"wrote {rain.relative_to(REPO_ROOT)}")

    smoke = REPO_ROOT / "assets" / "vfx" / "particles" / "smoke_nitro_cc0.png"
    write_png(smoke, 128, 128, make_smoke_puff())
    print(f"wrote {smoke.relative_to(REPO_ROOT)}")

    ribbon = REPO_ROOT / "assets" / "vfx" / "skidmarks" / "skidmarks_cc0.png"
    write_png(ribbon, 64, 512, make_skid_ribbon())
    print(f"wrote {ribbon.relative_to(REPO_ROOT)}")

    slip_dir = REPO_ROOT / "assets" / "vfx" / "slipstream"
    for name in SLIPSTREAM_NAMES:
        width, height, pixels = read_png_rgba8(slip_dir / f"{name}.png")
        out = slip_dir / f"{name}_rot.png"
        write_png(out, *transpose(width, height, pixels))
        print(f"wrote {out.relative_to(REPO_ROOT)}")


if __name__ == "__main__":
    main()
