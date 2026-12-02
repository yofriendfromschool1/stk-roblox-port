# SPDX-License-Identifier: GPL-3.0-or-later
"""Deterministic, self-authored CC0 stand-ins for STK textures that have no upstream license grant.

Nothing here is derived from STK artwork: every pixel comes from the seeded procedural recipes below.
Each recipe records why it exists in ``docs/divergences.md``; the generated PNGs are committed under
``assets/tracks/<track>/textures/`` and credited as ``self-authored`` / ``CC0`` in ``assets/CREDITS.md``.
"""

from __future__ import annotations

import math
import random
import struct
import zlib
from pathlib import Path
from typing import Callable

Pixel = tuple[int, int, int, int]


def write_png(path: Path, width: int, height: int, pixels: list[Pixel]) -> None:
    raw = bytearray()
    for y in range(height):
        raw.append(0)
        for x in range(width):
            raw.extend(pixels[y * width + x])

    def chunk(tag: bytes, data: bytes) -> bytes:
        body = tag + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    png = b"\x89PNG\r\n\x1a\n"
    png += chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0))
    png += chunk(b"IDAT", zlib.compress(bytes(raw), 9))
    png += chunk(b"IEND", b"")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(png)


def _clamp(v: float) -> int:
    return max(0, min(255, int(v)))


def _noise_grid(size: int, seed: int, cells: int) -> Callable[[float, float], float]:
    rng = random.Random(seed)
    grid = [[rng.random() for _ in range(cells + 1)] for _ in range(cells + 1)]

    def sample(u: float, v: float) -> float:
        x, y = (u % 1.0) * cells, (v % 1.0) * cells
        x0, y0 = int(x) % cells, int(y) % cells
        fx, fy = x - int(x), y - int(y)
        sx, sy = fx * fx * (3 - 2 * fx), fy * fy * (3 - 2 * fy)
        a, b = grid[y0][x0], grid[y0][x0 + 1]
        c, d = grid[y0 + 1][x0], grid[y0 + 1][x0 + 1]
        return (a + (b - a) * sx) * (1 - sy) + (c + (d - c) * sx) * sy

    return sample


def tiled_noise(size: int, seed: int, base: tuple[int, int, int], spread: float, cells: int = 8) -> list[Pixel]:
    """Opaque tileable colour noise around ``base`` (rock, bark, soil, wood stand-ins)."""
    n = _noise_grid(size, seed, cells)
    px: list[Pixel] = []
    for y in range(size):
        for x in range(size):
            t = (n(x / size, y / size) - 0.5) * spread
            px.append((_clamp(base[0] + t), _clamp(base[1] + t), _clamp(base[2] + t), 255))
    return px


def leaf_cards(size: int, seed: int, base: tuple[int, int, int], count: int) -> list[Pixel]:
    """Alpha-cutout foliage: overlapping soft ellipses on a transparent background."""
    rng = random.Random(seed)
    px: list[Pixel] = [(base[0], base[1], base[2], 0)] * (size * size)
    blobs = [(rng.random(), rng.random(), 0.05 + rng.random() * 0.09, rng.random()) for _ in range(count)]
    for y in range(size):
        for x in range(size):
            u, v = x / size, y / size
            hit = -1.0
            for cx, cy, r, shade in blobs:
                d = math.hypot(u - cx, (v - cy) * 1.6) / r
                if d < 1.0:
                    hit = max(hit, shade)
            if hit >= 0:
                s = 0.75 + 0.5 * hit
                px[y * size + x] = (_clamp(base[0] * s), _clamp(base[1] * s), _clamp(base[2] * s), 255)
    return px


def water_surface(size: int, seed: int, base: tuple[int, int, int], alpha: int) -> list[Pixel]:
    n = _noise_grid(size, seed, 6)
    px: list[Pixel] = []
    for y in range(size):
        for x in range(size):
            t = (n(x / size, y / size) - 0.5) * 40
            px.append((_clamp(base[0] + t), _clamp(base[1] + t), _clamp(base[2] + t), alpha))
    return px


def soft_clouds(size: int, seed: int) -> list[Pixel]:
    n = _noise_grid(size, seed, 5)
    px: list[Pixel] = []
    for y in range(size):
        for x in range(size):
            a = max(0.0, n(x / size, y / size) - 0.45) * 2.2
            px.append((235, 225, 235, _clamp(a * 200)))
    return px


def sky_gradient(size: int, seed: int, top: tuple[int, int, int], horizon: tuple[int, int, int], stars: int) -> list[Pixel]:
    """Vertical gradient (``horizon`` at the bottom) with seeded stars; side faces of the sky box."""
    rng = random.Random(seed)
    star = {(rng.randrange(size), rng.randrange(size // 2)) for _ in range(stars)}
    px: list[Pixel] = []
    for y in range(size):
        t = y / (size - 1)
        col = [top[i] + (horizon[i] - top[i]) * (t**1.6) for i in range(3)]
        for x in range(size):
            if (x, y) in star:
                px.append((255, 250, 235, 255))
            else:
                px.append((_clamp(col[0]), _clamp(col[1]), _clamp(col[2]), 255))
    return px


def sky_zenith(size: int, seed: int, color: tuple[int, int, int], stars: int) -> list[Pixel]:
    rng = random.Random(seed)
    star = {(rng.randrange(size), rng.randrange(size)) for _ in range(stars)}
    return [(255, 250, 235, 255) if (x, y) in star else (*color, 255) for y in range(size) for x in range(size)]


def solid(size: int, color: tuple[int, int, int, int]) -> list[Pixel]:
    return [color] * (size * size)


def striped_barrier(
    size: int, seed: int, col_a: tuple[int, int, int], col_b: tuple[int, int, int], stripes: int = 4
) -> list[Pixel]:
    """Alternating diagonal barrier stripes with slight surface noise (CC0 stand-in)."""
    n = _noise_grid(size, seed, 8)
    px: list[Pixel] = []
    period = max(1, size // max(1, stripes))
    for y in range(size):
        for x in range(size):
            band = ((x + y) // period) % 2
            base = col_a if band == 0 else col_b
            t = (n(x / size, y / size) - 0.5) * 18.0
            px.append((_clamp(base[0] + t), _clamp(base[1] + t), _clamp(base[2] + t), 255))
    return px


def screenshot_card(width: int, height: int, top: tuple[int, int, int], bottom: tuple[int, int, int]) -> list[Pixel]:
    """Plain two-tone card used where the upstream screenshot has no license grant."""
    px: list[Pixel] = []
    for y in range(height):
        t = y / (height - 1)
        col = [top[i] + (bottom[i] - top[i]) * t for i in range(3)]
        px.extend([(_clamp(col[0]), _clamp(col[1]), _clamp(col[2]), 255)] * width)
    return px


_PIXEL_GLYPHS_5X7: dict[str, tuple[str, ...]] = {
    "S": ("01111", "10000", "10000", "01110", "00001", "00001", "11110"),
    "T": ("11111", "00100", "00100", "00100", "00100", "00100", "00100"),
    "A": ("01110", "10001", "10001", "11111", "10001", "10001", "10001"),
    "R": ("11110", "10001", "10001", "11110", "10100", "10010", "10001"),
    "I": ("11111", "00100", "00100", "00100", "00100", "00100", "11111"),
    "L": ("10000", "10000", "10000", "10000", "10000", "10000", "11111"),
    "O": ("01110", "10001", "10001", "10001", "10001", "10001", "01110"),
    "N": ("10001", "11001", "10101", "10011", "10001", "10001", "10001"),
    " ": ("00000", "00000", "00000", "00000", "00000", "00000", "00000"),
}


def inn_sign(size: int = 128) -> list[Pixel]:
    """Self-authored CC0 wooden sign reading 'SAILOR INN' (replaces scotland/tux_inn.png)."""
    px = tiled_noise(size, 41, (18, 34, 62), 20, cells=6)
    border = (64, 68, 76, 255)
    bw = max(4, size // 16)
    for y in range(size):
        for x in range(size):
            if x < bw or x >= size - bw or y < bw // 2 or y >= size - bw // 2:
                px[y * size + x] = border
    sx, sy = max(1, size // 64), max(1, size // 48)
    for line_idx, word in enumerate(("SAILOR", "INN")):
        glyph_w, gap_w = 5 * sx, max(1, sx)
        total_w = len(word) * glyph_w + (len(word) - 1) * gap_w
        start_x = (size - total_w) // 2
        start_y = int(size * (0.20 + line_idx * 0.34))
        for gi, ch in enumerate(word):
            rows = _PIXEL_GLYPHS_5X7[ch]
            gx0 = start_x + gi * (glyph_w + gap_w)
            for r_idx, row in enumerate(rows):
                for c_idx, bit in enumerate(row):
                    if bit != "1":
                        continue
                    for yy in range(start_y + r_idx * sy, min(size, start_y + (r_idx + 1) * sy)):
                        for xx in range(gx0 + c_idx * sx, min(size, gx0 + (c_idx + 1) * sx)):
                            px[yy * size + xx] = (242, 244, 248, 255)
    return px


def start_banner(
    width: int = 1024,
    height: int = 512,
    color: tuple[int, int, int] = (246, 105, 159),
) -> list[Pixel]:
    """Self-authored CC0 pixel-art 'START' banner aligned to starting_sign.spm UV bounds (y=52..137, x=268..736)."""
    px: list[Pixel] = [(0, 0, 0, 0)] * (width * height)
    word = "START"
    # 5 glyphs * 5 cols + 4 gaps * 2 cols = 33 cols; scale=14 -> 462 px wide (x=281..743), 7*12=84 px tall (y=52..136).
    sx = max(1, (width * 14) // 1024)
    sy = max(1, (height * 12) // 512)
    glyph_w = 5 * sx
    gap_w = 2 * sx
    total_w = len(word) * glyph_w + (len(word) - 1) * gap_w
    start_x = (width - total_w) // 2
    start_y = (height * 52) // 512
    rgba = (color[0], color[1], color[2], 255)
    for gi, ch in enumerate(word):
        rows = _PIXEL_GLYPHS_5X7[ch]
        gx0 = start_x + gi * (glyph_w + gap_w)
        for r_idx, row in enumerate(rows):
            for c_idx, bit in enumerate(row):
                if bit != "1":
                    continue
                py0 = start_y + r_idx * sy
                px0 = gx0 + c_idx * sx
                for yy in range(py0, min(height, py0 + sy)):
                    base = yy * width
                    for xx in range(px0, min(width, px0 + sx)):
                        px[base + xx] = rgba
    return px


def checkerboard(
    size: int = 128,
    seed: int = 31,
    c1: tuple[int, int, int] = (232, 232, 236),
    c2: tuple[int, int, int] = (28, 30, 34),
    tiles: int = 8,
) -> list[Pixel]:
    """Deterministic CC0 checkerboard pattern."""
    cell = max(1, size // tiles)
    n = _noise_grid(size, seed, 8)
    out: list[Pixel] = []
    for y in range(size):
        for x in range(size):
            base = c1 if ((x // cell) + (y // cell)) % 2 == 0 else c2
            delta = (n(x / size, y / size) - 0.5) * 8
            out.append((_clamp(base[0] + delta), _clamp(base[1] + delta), _clamp(base[2] + delta), 255))
    return out


def brick_wall(
    size: int = 128,
    seed: int = 32,
    brick: tuple[int, int, int] = (146, 72, 54),
    mortar: tuple[int, int, int] = (178, 170, 158),
    rows: int = 8,
) -> list[Pixel]:
    """Deterministic CC0 running-bond brick wall texture."""
    row_h = max(4, size // rows)
    brick_w = row_h * 2
    n = _noise_grid(size, seed, 12)
    out: list[Pixel] = []
    for y in range(size):
        r = y // row_h
        ry = y % row_h
        x_off = (brick_w // 2) if (r % 2 == 1) else 0
        for x in range(size):
            cx = (x + x_off) % brick_w
            is_mortar = ry < 2 or cx < 2
            b = mortar if is_mortar else brick
            delta = (n(x / size, y / size) - 0.5) * 18
            out.append((_clamp(b[0] + delta), _clamp(b[1] + delta), _clamp(b[2] + delta), 255))
    return out


def log_bark(
    size: int = 128,
    seed: int = 33,
    base: tuple[int, int, int] = (96, 66, 44),
) -> list[Pixel]:
    """Deterministic CC0 horizontal wood-log bark texture."""
    n1 = _noise_grid(size, seed, 16)
    n2 = _noise_grid(size, seed + 1, 8)
    out: list[Pixel] = []
    for y in range(size):
        band = 12.0 * ((y % 16) / 16.0 - 0.5)
        for x in range(size):
            ridge = 20.0 * (n1(x / (size * 2), y / size) - 0.5)
            fine = 10.0 * (n2(x / size, y / size) - 0.5)
            d = band + ridge + fine
            out.append((_clamp(base[0] + d), _clamp(base[1] + d * 0.85), _clamp(base[2] + d * 0.7), 255))
    return out
