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


def _periodic_noise(seed: int, cells: int) -> Callable[[float, float], float]:
    """Value noise in 0..1 that repeats exactly with period 1 on both axes (`_noise_grid` leaves a seam)."""
    rng = random.Random(seed)
    grid = [[rng.random() for _ in range(cells)] for _ in range(cells)]

    def sample(u: float, v: float) -> float:
        x, y = (u % 1.0) * cells, (v % 1.0) * cells
        x0, y0 = int(x) % cells, int(y) % cells
        x1, y1 = (x0 + 1) % cells, (y0 + 1) % cells
        fx, fy = x - int(x), y - int(y)
        sx, sy = fx * fx * (3 - 2 * fx), fy * fy * (3 - 2 * fy)
        return (grid[y0][x0] + (grid[y0][x1] - grid[y0][x0]) * sx) * (1 - sy) + (
            grid[y1][x0] + (grid[y1][x1] - grid[y1][x0]) * sx
        ) * sy

    return sample


def water_gloss(width: int, height: int, seed: int, base: tuple[int, int, int], alpha: int) -> list[Pixel]:
    """A tileable translucent sea surface: a broad swell with short lighter wavelets, mean opacity about ``alpha``.

    CC0 stand-in for a water sheet drawn over a seabed, so the bottom must stay visible through it."""
    swell = _periodic_noise(seed, 5)
    bend = _periodic_noise(seed + 1, 7)
    ripple = _periodic_noise(seed + 2, 14)
    patch = _periodic_noise(seed + 3, 9)
    px: list[Pixel] = []
    for y in range(height):
        v = y / height
        for x in range(width):
            u = x / width
            s = swell(u, v) - 0.5
            # crest lines of a noise field squeezed three times vertically, broken into dashes by a second field
            ridge = 1.0 - abs(ripple(u + 0.05 * bend(u, v), 3.0 * v + 0.05 * bend(v, u)) - 0.5) * 2.0
            glint = max(0.0, ridge - 0.8) / 0.2 * max(0.0, min(1.0, (patch(u, v) - 0.35) * 3.0))
            px.append(
                (
                    _clamp(base[0] + s * 26 + glint * 60),
                    _clamp(base[1] + s * 36 + glint * 80),
                    _clamp(base[2] + s * 40 + glint * 80),
                    _clamp(alpha + s * 22 + glint * 44 - 4),  # -4 offsets the mean the wavelets add
                )
            )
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


def _fill_rect(
    px: list[Pixel], width: int, x0: int, y0: int, x1: int, y1: int, color: tuple[int, int, int, int]
) -> None:
    for y in range(max(0, y0), min(len(px) // width, y1)):
        base = y * width
        for x in range(max(0, x0), min(width, x1)):
            px[base + x] = color


def plain_poster(width: int, height: int, seed: int = 61) -> list[Pixel]:
    """Text-free poster: sand band with a framed picture over a sea-green to deep-teal gradient.

    Self-authored CC0 stand-in for olivermath/stkflag_monoTubeAd_a.png, whose last line is a donation URL.
    """
    n = _noise_grid(max(width, height), seed, 8)
    px: list[Pixel] = []
    for y in range(height):
        t = y / (height - 1)
        if t < 0.26:
            col = (226, 204, 150)
        elif t < 0.64:
            k = (t - 0.26) / 0.38
            col = (138 - 40 * k, 168 - 30 * k, 128 + 10 * k)
        else:
            k = (t - 0.64) / 0.36
            col = (98 - 76 * k, 138 - 66 * k, 138 - 48 * k)
        for x in range(width):
            j = (n(x / width, y / height) - 0.5) * 10.0
            px.append((_clamp(col[0] + j), _clamp(col[1] + j), _clamp(col[2] + j), 255))
    m = max(6, width // 40)
    _fill_rect(px, width, m, m, width - m, int(height * 0.24), (118, 150, 176, 255))
    _fill_rect(px, width, 2 * m, 2 * m, width - 2 * m, int(height * 0.24) - m, (176, 204, 220, 255))
    # Plain route-map style bars instead of lettering.
    for i in range(3):
        top = int(height * (0.34 + 0.07 * i))
        right = int(width * (0.58 + 0.08 * i))
        _fill_rect(px, width, int(width * 0.16), top, right, top + max(4, height // 100), (70, 78, 76, 255))
    return px


def led_strip(width: int, height: int, seed: int = 75) -> list[Pixel]:
    """Text-free LED ticker: near-black panel with a dotted dim-amber row.

    Self-authored CC0 stand-in for candela_city/stktex_lasDunasSponsors_a.png (third-party brand names).
    """
    n = _noise_grid(max(width, height), seed, 6)
    px: list[Pixel] = []
    for y in range(height):
        for x in range(width):
            j = (n(x / width, y / height) - 0.5) * 6.0
            lit = height * 0.28 <= y < height * 0.72 and (x // 6) % 2 == 0 and (y // 6) % 2 == 0 and (x // 90) % 3 != 2
            col = (150, 70, 30) if lit else (10, 14, 10)
            px.append((_clamp(col[0] + j), _clamp(col[1] + j), _clamp(col[2] + j), 255))
    return px


def plain_screen(width: int, height: int, seed: int = 62) -> list[Pixel]:
    """Text-free device screen: dark status bar, light body with grey placeholder lines, dark footer.

    Self-authored CC0 stand-in for olivermath/stkflag_smartphoneLandscape_a.png and stkflag_computerSpam_a.png
    (an off-platform social call to action and a scam-mail text).
    """
    n = _noise_grid(max(width, height), seed, 6)
    px: list[Pixel] = []
    bar = max(4, height // 14)
    for y in range(height):
        for x in range(width):
            j = (n(x / width, y / height) - 0.5) * 6.0
            if y < bar:
                col = (24, 32, 48)
            elif y > height - bar:
                col = (60, 64, 72)
            else:
                col = (240, 241, 244)
            px.append((_clamp(col[0] + j), _clamp(col[1] + j), _clamp(col[2] + j), 255))
    step = max(8, height // 12)
    for i, y in enumerate(range(bar + step, height - bar - step, step)):
        w = int(width * (0.84 - 0.18 * ((i * 7) % 4) / 3.0))
        left = int(width * 0.08)
        _fill_rect(px, width, left, y, left + w, y + max(3, step // 3), (172, 176, 184, 255))
    return px


def desktop_screen(size: int = 1024, seed: int = 63) -> list[Pixel]:
    """Text-free desktop: green hill gradient, one blue-titled window, taskbar.

    Self-authored CC0 stand-in for olivermath/stkflag_computerScreen_a.png (a scam-mail inbox).
    """
    n = _noise_grid(size, seed, 8)
    px: list[Pixel] = []
    for y in range(size):
        t = y / (size - 1)
        for x in range(size):
            j = (n(x / size, y / size) - 0.5) * 36.0
            col = (30 + 20 * t, 80 + 40 * (1 - t), 90 + 30 * t)
            px.append((_clamp(col[0] + j), _clamp(col[1] + j), _clamp(col[2] + j), 255))
    _fill_rect(px, size, 28, 90, 982, 890, (54, 140, 208, 255))
    _fill_rect(px, size, 34, 152, 276, 884, (36, 44, 52, 255))
    _fill_rect(px, size, 282, 152, 976, 884, (74, 92, 100, 255))
    for i in range(6):
        _fill_rect(px, size, 48, 180 + i * 56, 48 + 150 + (i % 3) * 22, 196 + i * 56, (190, 196, 200, 255))
    _fill_rect(px, size, 0, size - 62, size, size, (0, 98, 190, 255))
    return px


def beach_quads(size: int = 512) -> list[Pixel]:
    """Four flat colour panels plus a pink strip (no characters or logos).

    Self-authored CC0 stand-in for olivermath/stktex_beachball_a.png, which paints project mascots.
    """
    px: list[Pixel] = []
    half, strip = int(size * 0.386), int(size * 0.772)
    for y in range(size):
        for x in range(size):
            if x >= strip:
                col = (255, 86, 156)
            elif y < half:
                col = (240, 20, 20) if x < half else (0, 200, 30)
            else:
                col = (246, 204, 0) if x < half else (0, 150, 200)
            px.append((col[0], col[1], col[2], 255))
    return px


def classroom_wall(width: int, height: int, seed: int, window: bool) -> list[Pixel]:
    """Plain classroom wall: beige plaster, a white board, optional window, dark floor strip.

    Self-authored CC0 stand-in for olivermath/mathclasseast.png, whose poster carries a national flag.
    """
    n = _noise_grid(max(width, height), seed, 10)
    px: list[Pixel] = []
    for y in range(height):
        for x in range(width):
            j = (n(x / width, y / height) - 0.5) * 14.0
            px.append((_clamp(214 + j), _clamp(208 + j), _clamp(186 + j), 255))
    _fill_rect(px, width, int(width * 0.30), int(height * 0.28), int(width * 0.66), int(height * 0.78), (226, 229, 232, 255))
    _fill_rect(px, width, int(width * 0.30), int(height * 0.78), int(width * 0.66), int(height * 0.81), (118, 96, 70, 255))
    if window:
        _fill_rect(px, width, int(width * 0.72), 0, int(width * 0.97), int(height * 0.74), (92, 138, 150, 255))
        _fill_rect(px, width, int(width * 0.74), int(height * 0.05), int(width * 0.95), int(height * 0.72), (150, 186, 214, 255))
    _fill_rect(px, width, 0, int(height * 0.96), width, height, (36, 56, 52, 255))
    return px

def dimpled_ball(size: int, seed: int, base: tuple[int, int, int], cols: int = 8, depth: float = 70.0) -> list[Pixel]:
    """Opaque tileable golf-ball dimples: a hex grid of soft shaded pits on an off-white shell (CC0, no text)."""
    rng = random.Random(seed)
    cell = size / cols
    radius = 0.46 * cell
    jitter = [[(rng.random() - 0.5) * 0.06 * cell for _ in range(cols)] for _ in range(cols)]
    px: list[Pixel] = []
    for y in range(size):
        for x in range(size):
            best = 1e9
            hx = hy = 0.0
            r0 = int(y // cell)
            for dr in (-1, 0, 1):
                r = r0 + dr
                off = 0.5 * cell if r % 2 else 0.0
                for dc in (-1, 0, 1, 2):
                    c = int(x // cell) + dc
                    cx = (c + 0.5) * cell + off + jitter[r % cols][c % cols]
                    cy = (r + 0.5) * cell
                    d = math.hypot(x - cx, y - cy)
                    if d < best:
                        best, hx, hy = d, x - cx, y - cy
            if best < radius:
                t = best / radius
                shade = -depth * (1.0 - t * t) ** 1.5
                # Light from the upper left: the far wall of a pit is lit, the near wall is shadowed.
                shade += 22.0 * (-(hx + hy) / (radius * 1.414)) * (1.0 - (1.0 - t) ** 2) * t
            else:
                shade = 0.0
            px.append((_clamp(base[0] + shade), _clamp(base[1] + shade), _clamp(base[2] + shade), 255))
    return px


# --------------------------------------------------------------------------- high-detail add-on terrain substitutes

def plain_flag(width: int, height: int, alpha: list[list[int]] | None = None) -> list[Pixel]:
    """Self-authored CC0 two-tone banner without any emblem or lettering (replaces an upstream logo flag).

    `alpha` is the per-row alpha of the texture being replaced: keeping it keeps the flag's cut-out silhouette, so the
    mesh that wears the texture looks the same as before minus the logo. None = fully opaque."""
    base, stripe = (84, 128, 92), (158, 200, 150)
    out: list[Pixel] = []
    for y in range(height):
        row = alpha[y] if alpha is not None and y < len(alpha) else None
        for x in range(width):
            a = row[x] if row is not None and x < len(row) else 255
            in_stripe = width * 0.30 <= x < width * 0.70
            r, g, b = stripe if in_stripe else base
            out.append((r, g, b, a))
    return out


def plain_banner(width: int, height: int, alpha: list[list[int]] | None = None) -> list[Pixel]:
    """Self-authored CC0 blue gradient banner with a thin white frame and no lettering (replaces an upstream logo banner).

    `alpha` is the per-row alpha of the texture being replaced (a start banner is a strip with transparent margins):
    keeping it keeps the silhouette. None = fully opaque."""
    top, bottom = (44, 118, 204), (22, 74, 148)
    frame = max(3, min(width, height) // 40)
    out: list[Pixel] = []
    for y in range(height):
        t = y / max(1, height - 1)
        col = tuple(int(top[i] + (bottom[i] - top[i]) * t) for i in range(3))
        row = alpha[y] if alpha is not None and y < len(alpha) else None
        for x in range(width):
            on_frame = frame * 2 <= x < frame * 3 or width - frame * 3 <= x < width - frame * 2
            on_frame = on_frame or frame * 2 <= y < frame * 3 or height - frame * 3 <= y < height - frame * 2
            inside = frame * 2 <= x < width - frame * 2 and frame * 2 <= y < height - frame * 2
            a = row[x] if row is not None and x < len(row) else 255
            r, g, b = (235, 240, 248) if on_frame and inside else col
            out.append((r, g, b, a))
    return out


# --- Wave 13 replacement generators -------------------------------------------------------------------------------------


def plain_puck(width: int, height: int, color: tuple[int, int, int]) -> list[Pixel]:
    """Self-authored CC0 puck face: a flat colour with a thin white ring and no lettering (replaces the STK-logo pucks)."""
    cx, cy = (width - 1) / 2, (height - 1) / 2
    outer, thick = min(width, height) * 0.43, min(width, height) * 0.025
    out: list[Pixel] = []
    for y in range(height):
        for x in range(width):
            d = math.hypot(x - cx, y - cy)
            ring = outer - thick <= d <= outer
            out.append((252, 252, 252, 255) if ring else (color[0], color[1], color[2], 255))
    return out


def quad_atlas(
    width: int,
    height: int,
    top_left: tuple[int, int, int],
    top_right: tuple[int, int, int],
    bottom_left: tuple[int, int, int],
    bottom_right: tuple[int, int, int],
) -> list[Pixel]:
    """Self-authored CC0 four-quadrant colour atlas, no lettering (replaces circuit-board's STK / RISC-V capacitor sheet)."""
    out: list[Pixel] = []
    for y in range(height):
        for x in range(width):
            left, top = x < width // 2, y < height // 2
            c = (top_left if left else top_right) if top else (bottom_left if left else bottom_right)
            out.append((c[0], c[1], c[2], 255))
    return out


def tree_sprite(width: int, height: int, seed: int, leaf: tuple[int, int, int] = (58, 112, 52)) -> list[Pixel]:
    """Self-authored CC0 alpha-cut tree billboard: a trunk and a crown of overlapping leaf blobs on transparency.

    Replaces Speed Dreams photo trees (Free Art License) in `months`; seeded, so the output is byte-stable."""
    rng = random.Random(seed)
    trunk_x0, trunk_x1 = 0.46, 0.54
    blobs = []
    for _ in range(70):
        ang, rad = rng.random() * math.tau, math.sqrt(rng.random())
        cx, cy = 0.5 + math.cos(ang) * rad * 0.34, 0.36 + math.sin(ang) * rad * 0.28
        blobs.append((cx, cy, 0.07 + rng.random() * 0.06, rng.random()))
    out: list[Pixel] = []
    for y in range(height):
        v = y / max(1, height - 1)
        for x in range(width):
            u = x / max(1, width - 1)
            if trunk_x0 <= u <= trunk_x1 and 0.5 <= v <= 0.97:
                shade = 0.8 + 0.2 * ((u - trunk_x0) / (trunk_x1 - trunk_x0))
                out.append((_clamp(92 * shade), _clamp(66 * shade), _clamp(42 * shade), 255))
                continue
            hit = -1.0
            for cx, cy, r, tone in blobs:
                if ((u - cx) / r) ** 2 + ((v - cy) / (r * 0.85)) ** 2 <= 1.0:
                    hit = max(hit, tone)
            if hit < 0:
                out.append((leaf[0], leaf[1], leaf[2], 0))
            else:
                k = 0.72 + 0.5 * hit
                out.append((_clamp(leaf[0] * k), _clamp(leaf[1] * k), _clamp(leaf[2] * k), 255))
    return out


def starfield(width: int, height: int, seed: int) -> list[Pixel]:
    """Self-authored CC0 night sky: a deep-blue gradient, a faint diagonal band and seeded stars (replaces Pexels photos)."""
    rng = random.Random(seed)
    stars = {(rng.randrange(width), rng.randrange(height)): 0.35 + rng.random() * 0.65 for _ in range(max(40, width * height // 900))}
    out: list[Pixel] = []
    for y in range(height):
        for x in range(width):
            u, v = x / max(1, width - 1), y / max(1, height - 1)
            base = (8 + 10 * v, 10 + 12 * v, 30 + 34 * v)
            band = max(0.0, 1.0 - abs((u - v) - 0.05) * 4.0)
            glow = band * band * 34.0
            r, g, b = base[0] + glow * 0.7, base[1] + glow * 0.6, base[2] + glow
            star = stars.get((x, y))
            if star is not None:
                r = g = b = 255 * star
            out.append((_clamp(r), _clamp(g), _clamp(b), 255))
    return out


def moon_sky(width: int, height: int, seed: int, cx: int, cy: int, radius: int) -> list[Pixel]:
    """Self-authored CC0 night sky with a full moon at (`cx`, `cy`): seeded stars on near-black, a disc with noise "seas",
    a few bright-rimmed craters and a darker limb. Nothing is taken from the picture it replaces but the moon's place."""
    rng = random.Random(seed)
    out: list[Pixel] = [(2, 3, 8, 255)] * (width * height)
    for _ in range(width * height // 2600):
        x, y, v = rng.randrange(width), rng.randrange(height), 70 + rng.randrange(186)
        out[y * width + x] = (_clamp(v * 0.9), _clamp(v * 0.94), v, 255)
        if v > 235 and x + 1 < width:
            out[y * width + x + 1] = (120, 126, 140, 255)
    ragged, grain = _noise_grid(256, seed + 1, 13), _noise_grid(256, seed + 2, 28)
    seas = []  # (x, y, radius) of the dark plains, gathered on the upper left like on any full moon drawing
    for _ in range(9):
        seas.append((rng.uniform(-0.65, 0.55), rng.uniform(-0.6, 0.4), rng.uniform(0.12, 0.26)))
    craters = []
    for _ in range(26):
        ang, dist, size = rng.random() * math.tau, math.sqrt(rng.random()) * 0.88, 0.025 + rng.random() ** 2 * 0.09
        craters.append((math.cos(ang) * dist, math.sin(ang) * dist, size))
    for y in range(max(0, cy - radius - 1), min(height, cy + radius + 2)):
        for x in range(max(0, cx - radius - 1), min(width, cx + radius + 2)):
            u, v = (x - cx) / radius, (y - cy) / radius
            d = math.hypot(u, v)
            cover = max(0.0, min(1.0, (1.0 - d) * radius + 0.5))
            if cover <= 0.0:
                continue
            gx, gy = (u + 1) * 0.49, (v + 1) * 0.49  # stays inside one noise tile
            depth = sum(math.exp(-((u - sx) ** 2 + (v - sy) ** 2) / (sr * sr)) for sx, sy, sr in seas)
            sea = max(0.0, min(1.0, (depth + (ragged(gx, gy) - 0.5) * 0.9 - 0.55) * 1.8))
            shade = 0.95 - 0.3 * sea + (grain(gx, gy) - 0.5) * 0.12
            for kx, ky, size in craters:
                k = math.hypot(u - kx, v - ky) / size
                if k < 1.25:
                    shade += 0.09 if k > 0.8 else -0.07
            shade *= 0.72 + 0.28 * math.sqrt(max(0.0, 1.0 - min(1.0, d) ** 2))
            back = out[y * width + x]
            disc = (236 * shade, 232 * shade, 218 * shade)
            out[y * width + x] = (
                _clamp(back[0] + (disc[0] - back[0]) * cover),
                _clamp(back[1] + (disc[1] - back[1]) * cover),
                _clamp(back[2] + (disc[2] - back[2]) * cover),
                255,
            )
    return out


# --- in-place edits of an existing PNG (a caption, a printed plate) ---------------------------------------------------


def read_png(path: Path) -> tuple[int, int, list[Pixel]]:
    """Decode an 8-bit, non-interlaced PNG (grey, RGB, palette, grey+alpha or RGBA) to RGBA tuples."""
    data = path.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError(f"{path.name}: not a PNG")
    pos, idat, plte, trns = 8, bytearray(), b"", b""
    width = height = depth = ctype = interlace = 0
    while pos + 8 <= len(data):
        length, tag = struct.unpack(">I4s", data[pos : pos + 8])
        body = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if tag == b"IHDR":
            width, height, depth, ctype, _comp, _filt, interlace = struct.unpack(">IIBBBBB", body)
        elif tag == b"PLTE":
            plte = body
        elif tag == b"tRNS":
            trns = body
        elif tag == b"IDAT":
            idat += body
        elif tag == b"IEND":
            break
    if depth != 8 or interlace != 0 or ctype not in (0, 2, 3, 4, 6):
        raise ValueError(f"{path.name}: only 8-bit non-interlaced PNGs can be edited (depth {depth}, type {ctype}, interlace {interlace})")
    channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[ctype]
    stride = width * channels
    raw = zlib.decompress(bytes(idat))
    rows: list[bytearray] = []
    prev = bytearray(stride)
    for y in range(height):
        ft = raw[y * (stride + 1)]
        line = bytearray(raw[y * (stride + 1) + 1 : (y + 1) * (stride + 1)])
        for i in range(stride):
            a = line[i - channels] if i >= channels else 0
            b = prev[i]
            c = prev[i - channels] if i >= channels else 0
            if ft == 1:
                line[i] = (line[i] + a) & 255
            elif ft == 2:
                line[i] = (line[i] + b) & 255
            elif ft == 3:
                line[i] = (line[i] + ((a + b) >> 1)) & 255
            elif ft == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
            elif ft != 0:
                raise ValueError(f"{path.name}: bad PNG filter {ft}")
        rows.append(line)
        prev = line
    px: list[Pixel] = []
    for line in rows:
        for x in range(width):
            if ctype == 6:
                px.append((line[4 * x], line[4 * x + 1], line[4 * x + 2], line[4 * x + 3]))
            elif ctype == 2:
                px.append((line[3 * x], line[3 * x + 1], line[3 * x + 2], 255))
            elif ctype == 0:
                px.append((line[x], line[x], line[x], 255))
            elif ctype == 4:
                px.append((line[2 * x], line[2 * x], line[2 * x], line[2 * x + 1]))
            else:
                i = line[x]
                alpha = trns[i] if i < len(trns) else 255
                px.append((plte[3 * i], plte[3 * i + 1], plte[3 * i + 2], alpha))
    return width, height, px


def fill_rect(px: list[Pixel], width: int, box: tuple[int, int, int, int], color: tuple[int, int, int]) -> list[Pixel]:
    """Paint `box` (x0, y0, x1, y1; end-exclusive) a single colour, keeping each pixel's alpha."""
    x0, y0, x1, y1 = box
    out = list(px)
    for y in range(y0, y1):
        for x in range(x0, x1):
            out[y * width + x] = (color[0], color[1], color[2], out[y * width + x][3])
    return out


def copy_rect(px: list[Pixel], width: int, box: tuple[int, int, int, int], to: tuple[int, int]) -> list[Pixel]:
    """Copy `box` (end-exclusive) over the same-sized area whose top left corner is `to`: covers one panel of a sign sheet
    with another panel of the same sheet."""
    x0, y0, x1, y1 = box
    out = list(px)
    for y in range(y0, y1):
        dst = (to[1] + y - y0) * width + to[0]
        out[dst : dst + x1 - x0] = px[y * width + x0 : y * width + x1]
    return out


def clear_rect(px: list[Pixel], width: int, height: int, box: tuple[int, int, int, int], source: str) -> list[Pixel]:
    """Overwrite `box` with the row just below ('d') or above ('u') it, column by column, or with the column just left
    ('l') or right ('r') of it, row by row: removes a printed caption, or a logo that sits on a frame."""
    x0, y0, x1, y1 = box
    out = list(px)
    if source in ("l", "r"):
        ref = max(0, x0 - 1) if source == "l" else min(width - 1, x1)
        for y in range(y0, y1):
            out[y * width + x0 : y * width + x1] = [px[y * width + ref]] * (x1 - x0)
        return out
    ref = min(height - 1, y1) if source == "d" else max(0, y0 - 1)
    for x in range(x0, x1):
        src = px[ref * width + x]
        for y in range(y0, y1):
            out[y * width + x] = src
    return out


def fade_rect(px: list[Pixel], width: int, box: tuple[int, int, int, int], side: str) -> list[Pixel]:
    """Continue a soft gradient into `box` from the row above it and the column left ('l') or right ('r') of it (sum of both
    edges minus their shared corner), so a painted-out logo leaves no seam."""
    x0, y0, x1, y1 = box
    ref = x0 - 1 if side == "l" else x1
    corner = px[(y0 - 1) * width + ref]
    out = list(px)
    for y in range(y0, y1):
        edge = px[y * width + ref]
        for x in range(x0, x1):
            top = px[(y0 - 1) * width + x]
            r, g, b = (_clamp(top[i] + edge[i] - corner[i]) for i in range(3))
            out[y * width + x] = (r, g, b, edge[3])
    return out


def erase_text(
    px: list[Pixel], width: int, box: tuple[int, int, int, int], threshold: int, max_dim: int
) -> list[Pixel]:
    """Remove light lettering on a dark ground inside `box`: every bright blob (mean channel above `threshold`) that does
    not touch the box edge and is at most `max_dim` px across is repainted with the dark ground around it. Large bright
    shapes (a wheel face) and anything cut by the box edge stay."""
    x0, y0, x1, y1 = box

    def bright(x: int, y: int) -> bool:
        r, g, b, a = px[y * width + x]
        return a > 0 and (r + g + b) / 3 > threshold

    seen: set[tuple[int, int]] = set()
    removed: set[tuple[int, int]] = set()
    for sy in range(y0, y1):
        for sx in range(x0, x1):
            if (sx, sy) in seen or not bright(sx, sy):
                continue
            comp, stack, touches = [], [(sx, sy)], False
            seen.add((sx, sy))
            while stack:
                x, y = stack.pop()
                comp.append((x, y))
                if x in (x0, x1 - 1) or y in (y0, y1 - 1):
                    touches = True
                for dx in (-1, 0, 1):
                    for dy in (-1, 0, 1):
                        nx, ny = x + dx, y + dy
                        if x0 <= nx < x1 and y0 <= ny < y1 and (nx, ny) not in seen and bright(nx, ny):
                            seen.add((nx, ny))
                            stack.append((nx, ny))
            xs, ys = [p[0] for p in comp], [p[1] for p in comp]
            if not touches and max(max(xs) - min(xs), max(ys) - min(ys)) + 1 <= max_dim:
                removed.update(comp)
    grown = set(removed)
    for x, y in removed:
        for dx in (-2, -1, 0, 1, 2):
            for dy in (-2, -1, 0, 1, 2):
                if x0 <= x + dx < x1 and y0 <= y + dy < y1:
                    grown.add((x + dx, y + dy))
    out = list(px)
    for x, y in grown:
        acc, n = [0, 0, 0], 0
        for rad in (4, 8, 14):
            for dx in range(-rad, rad + 1):
                for dy in range(-rad, rad + 1):
                    nx, ny = x + dx, y + dy
                    if x0 <= nx < x1 and y0 <= ny < y1 and (nx, ny) not in grown and not bright(nx, ny):
                        p = px[ny * width + nx]
                        acc[0] += p[0]
                        acc[1] += p[1]
                        acc[2] += p[2]
                        n += 1
            if n >= 6:
                break
        if n:
            out[y * width + x] = (acc[0] // n, acc[1] // n, acc[2] // n, px[y * width + x][3])
    return out


SUBSTITUTE_SIZE = 512  # px; every terrain stand-in is at least this (the old 256 px single-octave noise looked blurry)


def _wrap_fbm(size: int, seed: int, octaves: int, base_cells: int = 4, gain: float = 0.5) -> list[float]:
    """Seamless fractal value noise in 0..1, row-major ``size * size`` (every octave's lattice wraps)."""
    rng = random.Random(seed)
    total = [0.0] * (size * size)
    amp, norm, cells = 1.0, 0.0, base_cells
    for _ in range(octaves):
        grid = [[rng.random() for _ in range(cells)] for _ in range(cells)]
        idx0: list[int] = []
        idx1: list[int] = []
        wts: list[float] = []
        for p in range(size):
            f = p / size * cells
            i0 = int(f)
            t = f - i0
            idx0.append(i0 % cells)
            idx1.append((i0 + 1) % cells)
            wts.append(t * t * (3 - 2 * t))
        for y in range(size):
            ra, rb, wy = grid[idx0[y]], grid[idx1[y]], wts[y]
            row = y * size
            for x in range(size):
                x0, x1, wx = idx0[x], idx1[x], wts[x]
                top = ra[x0] + (ra[x1] - ra[x0]) * wx
                bot = rb[x0] + (rb[x1] - rb[x0]) * wx
                total[row + x] += (top + (bot - top) * wy) * amp
        norm += amp
        amp *= gain
        cells *= 2
    return [v / norm for v in total]


def _mix(a: tuple[int, int, int], b: tuple[int, int, int], t: float) -> tuple[float, float, float]:
    t = max(0.0, min(1.0, t))
    return (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t)


def _px(c: tuple[float, float, float], shade: float = 1.0) -> Pixel:
    return (_clamp(c[0] * shade), _clamp(c[1] * shade), _clamp(c[2] * shade), 255)


def rock_strata(size: int, seed: int, base: tuple[int, int, int]) -> list[Pixel]:
    """Seamless layered sedimentary rock: warped horizontal bands, fine grain and dark ridged cracks."""
    warp = _wrap_fbm(size, seed, 5, 3)
    grain = _wrap_fbm(size, seed + 1, 6, 16)
    crack = _wrap_fbm(size, seed + 2, 4, 6)
    dark = (int(base[0] * 0.55), int(base[1] * 0.52), int(base[2] * 0.5))
    light = (min(255, int(base[0] * 1.25)), min(255, int(base[1] * 1.2)), min(255, int(base[2] * 1.12)))
    out: list[Pixel] = []
    bands = 7  # integer, so the pattern tiles vertically
    for y in range(size):
        for x in range(size):
            i = y * size + x
            band = 0.5 + 0.5 * math.sin((y / size * bands + (warp[i] - 0.5) * 1.8) * 2 * math.pi)
            c = _mix(dark, light, band * 0.75 + grain[i] * 0.45 - 0.1)
            ridge = 1.0 - abs(crack[i] * 2 - 1)  # thin where the noise crosses 0.5
            shade = 1.0 - 0.55 * max(0.0, (ridge - 0.9) / 0.1)
            out.append(_px(c, shade * (0.88 + 0.24 * grain[i])))
    return out


def cracked_dirt(size: int, seed: int, base: tuple[int, int, int], tint: tuple[int, int, int]) -> list[Pixel]:
    """Seamless dry earth: mottled soil, dark polygon-like cracks and patchy tinted (grass / ash) areas."""
    soil = _wrap_fbm(size, seed, 6, 4)
    crack = _wrap_fbm(size, seed + 1, 3, 5)
    patch = _wrap_fbm(size, seed + 2, 4, 3)
    pebbles = _wrap_fbm(size, seed + 3, 3, 40)
    dark = (int(base[0] * 0.5), int(base[1] * 0.48), int(base[2] * 0.45))
    out: list[Pixel] = []
    for i in range(size * size):
        c = _mix(dark, base, soil[i] * 1.2 - 0.1)
        c = _mix(c, tint, (patch[i] - 0.5) * 2.2)
        ridge = 1.0 - abs(crack[i] * 2 - 1)
        shade = 1.0 - 0.7 * max(0.0, (ridge - 0.86) / 0.14)
        out.append(_px(c, shade * (0.9 + 0.2 * pebbles[i])))
    return out


def magma_rock(size: int, seed: int, base: tuple[int, int, int]) -> list[Pixel]:
    """Seamless dark volcanic scales with glowing magma veins running through the cracks."""
    rock = _wrap_fbm(size, seed, 6, 6)
    veins = _wrap_fbm(size, seed + 1, 4, 5)
    heat = _wrap_fbm(size, seed + 2, 3, 3)
    ember = (255, 120, 24)
    core = (255, 220, 120)
    out: list[Pixel] = []
    for i in range(size * size):
        c = _mix((int(base[0] * 0.5), int(base[1] * 0.5), int(base[2] * 0.5)), base, rock[i] * 1.4 - 0.2)
        ridge = 1.0 - abs(veins[i] * 2 - 1)
        glow = max(0.0, (ridge - 0.9) / 0.1) * (0.55 + 0.45 * heat[i])
        if glow > 0:
            c = _mix(c, ember, glow * 1.4)
            c = _mix(c, core, max(0.0, glow - 0.65) * 2.2)
        out.append(_px(c))
    return out


def panel_yellow(size: int, seed: int, base: tuple[int, int, int]) -> list[Pixel]:
    """Seamless painted yellow metal panels: soft wear, a crisp seam grid and rivet dots."""
    wear = _wrap_fbm(size, seed, 5, 8)
    fine = _wrap_fbm(size, seed + 1, 3, 64)
    panels = 4
    cell = size // panels
    out: list[Pixel] = []
    for y in range(size):
        for x in range(size):
            i = y * size + x
            c = _mix((int(base[0] * 0.7), int(base[1] * 0.7), int(base[2] * 0.6)), base, wear[i] * 1.5 - 0.15)
            shade = 0.94 + 0.12 * fine[i]
            edge = min(x % cell, y % cell, cell - 1 - x % cell, cell - 1 - y % cell)
            if edge < 2:
                shade *= 0.45  # seam
            elif edge < 4:
                shade *= 1.12  # bevel highlight
            dx, dy = (x % cell) - cell // 2, (y % cell) - cell // 2
            if abs(abs(dx) - cell * 0.38) < 3 and abs(abs(dy) - cell * 0.38) < 3:
                shade *= 0.55  # rivet
            out.append(_px(c, shade))
    return out


SUBSTITUTE_KINDS: dict[str, Callable[..., list[Pixel]]] = {
    "rock_strata": lambda size, seed, base: rock_strata(size, seed, base),
    "cracked_dirt": lambda size, seed, base: cracked_dirt(size, seed, base, (base[0] - 24, base[1] + 30, base[2] - 30)),
    "magma_rock": lambda size, seed, base: magma_rock(size, seed, base),
    "panel_yellow": lambda size, seed, base: panel_yellow(size, seed, base),
}


def render_substitute(kind: str, seed: int, base: tuple[int, int, int], size: int = SUBSTITUTE_SIZE) -> list[Pixel]:
    return SUBSTITUTE_KINDS[kind](size, seed, base)
