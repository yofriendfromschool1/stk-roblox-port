# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline UV2 baker for STK 1.5 ``shader="splatting"`` and ``shader="decal"`` materials.

-- ported from data/shaders/ge_shaders/splatting.frag:L47-L56 (STK 1.5 rev 18627)
"""

from __future__ import annotations

import dataclasses
import hashlib
import math
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path
from typing import Optional, Sequence

from .jpeg_reader import decode_jpeg_rgba
from .kart_emit import SpmSubmeshGeom
from .substitute_textures import write_png

_SRGB_TO_LINEAR_LUT: tuple[float, ...] = tuple(
    (c / 255.0) / 12.92 if (c / 255.0) <= 0.04045 else ((c / 255.0 + 0.055) / 1.055) ** 2.4
    for c in range(256)
)


def _linear_to_srgb_byte(v: float) -> int:
    if v <= 0.0:
        return 0
    if v >= 1.0:
        return 255
    s = v * 12.92 if v <= 0.0031308 else 1.055 * (v ** (1.0 / 2.4)) - 0.055
    return max(0, min(255, int(s * 255.0 + 0.5)))


@dataclasses.dataclass
class ImageBuffer:
    width: int
    height: int
    rgba: bytearray  # len == width * height * 4, row-major top-to-bottom


def _paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    if pb <= pc:
        return b
    return c


def _decode_png_pure(raw: bytes) -> Optional[ImageBuffer]:
    """Decode standard 8-bit RGB/RGBA/Grayscale PNGs in pure Python; return None for other formats."""
    if not raw.startswith(b"\x89PNG\r\n\x1a\n"):
        return None
    pos = 8
    width = height = bit_depth = color_type = 0
    idat = bytearray()
    while pos + 8 <= len(raw):
        length = struct.unpack_from(">I", raw, pos)[0]
        ctype = raw[pos + 4 : pos + 8]
        chunk = raw[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width, height, bit_depth, color_type, comp, filt, interlace = struct.unpack(">IIBBBBB", chunk)
            if bit_depth != 8 or comp != 0 or filt != 0 or interlace != 0 or color_type not in (0, 2, 6):
                return None
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    if width <= 0 or height <= 0 or not idat:
        return None
    bpp = {0: 1, 2: 3, 6: 4}[color_type]
    stride = width * bpp
    decompressed = zlib.decompress(bytes(idat))
    if len(decompressed) < height * (stride + 1):
        return None
    recon = bytearray(height * stride)
    prev_row = bytearray(stride)
    for y in range(height):
        f_off = y * (stride + 1)
        ftype = decompressed[f_off]
        row_in = decompressed[f_off + 1 : f_off + 1 + stride]
        row_out = bytearray(stride)
        for i in range(stride):
            x = row_in[i]
            a = row_out[i - bpp] if i >= bpp else 0
            b = prev_row[i]
            c = prev_row[i - bpp] if i >= bpp else 0
            if ftype == 0:
                val = x
            elif ftype == 1:
                val = (x + a) & 0xFF
            elif ftype == 2:
                val = (x + b) & 0xFF
            elif ftype == 3:
                val = (x + ((a + b) >> 1)) & 0xFF
            elif ftype == 4:
                val = (x + _paeth(a, b, c)) & 0xFF
            else:
                return None
            row_out[i] = val
        recon[y * stride : (y + 1) * stride] = row_out
        prev_row = row_out

    if color_type == 6:
        return ImageBuffer(width, height, recon)
    out = bytearray(width * height * 4)
    if color_type == 2:
        for idx in range(width * height):
            s = idx * 3
            d = idx * 4
            out[d] = recon[s]
            out[d + 1] = recon[s + 1]
            out[d + 2] = recon[s + 2]
            out[d + 3] = 255
    else:
        for idx in range(width * height):
            g = recon[idx]
            d = idx * 4
            out[d] = g
            out[d + 1] = g
            out[d + 2] = g
            out[d + 3] = 255
    return ImageBuffer(width, height, out)


def decode_image_rgba(path: Path) -> ImageBuffer:
    """Load PNG/JPG image into an RGBA ImageBuffer."""
    raw = path.read_bytes()
    if path.suffix.lower() == ".png":
        parsed = _decode_png_pure(raw)
        if parsed is not None:
            return parsed
    if sys.platform != "win32":  # the add-on publisher runs on Linux, with the standard library only
        return ImageBuffer(*decode_jpeg_rgba(raw))
    with tempfile.NamedTemporaryFile(suffix=".rgba", delete=False) as tmp:
        tmp_path = Path(tmp.name)
    try:
        ps = (
            "Add-Type -AssemblyName System.Drawing; "
            f"$bmp = [System.Drawing.Bitmap]::FromFile('{str(path).replace(chr(39), chr(39)*2)}'); "
            "$w = $bmp.Width; $h = $bmp.Height; "
            "$rect = New-Object System.Drawing.Rectangle(0, 0, $w, $h); "
            "$bd = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb); "
            "$len = $w * $h * 4; $bytes = New-Object byte[] $len; "
            "[System.Runtime.InteropServices.Marshal]::Copy($bd.Scan0, $bytes, 0, $len); "
            "$bmp.UnlockBits($bd); $bmp.Dispose(); "
            "$hdr = [BitConverter]::GetBytes([int]$w) + [BitConverter]::GetBytes([int]$h); "
            f"$fs = [System.IO.File]::Create('{str(tmp_path).replace(chr(39), chr(39)*2)}'); "
            "$fs.Write($hdr, 0, 8); $fs.Write($bytes, 0, $bytes.Length); $fs.Close()"
        )
        subprocess.run(["powershell", "-NoProfile", "-Command", ps], check=True)
        blob = tmp_path.read_bytes()
    finally:
        tmp_path.unlink(missing_ok=True)
    w, h = struct.unpack_from("<ii", blob, 0)
    bgra = blob[8 : 8 + w * h * 4]
    rgba = bytearray(w * h * 4)
    # Convert BGRA (System.Drawing Format32bppArgb) -> RGBA
    rgba[0::4] = bgra[2::4]
    rgba[1::4] = bgra[1::4]
    rgba[2::4] = bgra[0::4]
    rgba[3::4] = bgra[3::4]
    return ImageBuffer(w, h, rgba)


def _sample_bilinear_srgb(img: ImageBuffer, u: float, v: float, wrap: bool = True) -> tuple[float, float, float, float]:
    w, h = img.width, img.height
    if wrap:
        u = u % 1.0
        v = v % 1.0
    else:
        u = max(0.0, min(1.0, u))
        v = max(0.0, min(1.0, v))
    fx = u * w - 0.5
    fy = v * h - 0.5
    x0 = math.floor(fx)
    y0 = math.floor(fy)
    tx = fx - x0
    ty = fy - y0
    if wrap:
        x0_i = x0 % w
        x1_i = (x0 + 1) % w
        y0_i = y0 % h
        y1_i = (y0 + 1) % h
    else:
        x0_i = max(0, min(w - 1, x0))
        x1_i = max(0, min(w - 1, x0 + 1))
        y0_i = max(0, min(h - 1, y0))
        y1_i = max(0, min(h - 1, y0 + 1))

    d = img.rgba
    i00 = (y0_i * w + x0_i) * 4
    i10 = (y0_i * w + x1_i) * 4
    i01 = (y1_i * w + x0_i) * 4
    i11 = (y1_i * w + x1_i) * 4
    w00 = (1.0 - tx) * (1.0 - ty)
    w10 = tx * (1.0 - ty)
    w01 = (1.0 - tx) * ty
    w11 = tx * ty
    inv = 1.0 / 255.0
    return (
        (d[i00] * w00 + d[i10] * w10 + d[i01] * w01 + d[i11] * w11) * inv,
        (d[i00 + 1] * w00 + d[i10 + 1] * w10 + d[i01 + 1] * w01 + d[i11 + 1] * w11) * inv,
        (d[i00 + 2] * w00 + d[i10 + 2] * w10 + d[i01 + 2] * w01 + d[i11 + 2] * w11) * inv,
        (d[i00 + 3] * w00 + d[i10 + 3] * w10 + d[i01 + 3] * w01 + d[i11 + 3] * w11) * inv,
    )


def _sample_bilinear_linear(img: ImageBuffer, u: float, v: float, wrap: bool = True) -> tuple[float, float, float, float]:
    r, g, b, a = _sample_bilinear_srgb(img, u, v, wrap=wrap)
    lut = _SRGB_TO_LINEAR_LUT
    return (
        lut[max(0, min(255, int(r * 255.0 + 0.5)))],
        lut[max(0, min(255, int(g * 255.0 + 0.5)))],
        lut[max(0, min(255, int(b * 255.0 + 0.5)))],
        a,
    )


def _dilate_islands(pixels: list[tuple[int, int, int, int]], painted: bytearray, size: int, iterations: int = 4) -> None:
    """Expand painted UV2 island borders outward so mipmapping never bleeds background texels."""
    for _ in range(iterations):
        new_painted = bytearray(painted)
        updates: list[tuple[int, tuple[int, int, int, int]]] = []
        for y in range(size):
            row = y * size
            for x in range(size):
                idx = row + x
                if painted[idx]:
                    continue
                rs = gs = bs = cnt = 0
                for dy in (-1, 0, 1):
                    ny = y + dy
                    if ny < 0 or ny >= size:
                        continue
                    nrow = ny * size
                    for dx in (-1, 0, 1):
                        if dx == 0 and dy == 0:
                            continue
                        nx = x + dx
                        if nx < 0 or nx >= size:
                            continue
                        nidx = nrow + nx
                        if painted[nidx]:
                            pr, pg, pb, _ = pixels[nidx]
                            rs += pr
                            gs += pg
                            bs += pb
                            cnt += 1
                if cnt > 0:
                    updates.append((idx, (rs // cnt, gs // cnt, bs // cnt, 255)))
                    new_painted[idx] = 1
        for idx, col in updates:
            pixels[idx] = col
        painted[:] = new_painted


def _rasterize_uv2(
    sub: SpmSubmeshGeom,
    out_size: int,
    shade_fn: Any,
) -> list[tuple[int, int, int, int]]:
    uv2_list = sub.uv2 if sub.uv2 is not None else sub.uv1
    uv1_list = sub.uv1
    idxs = sub.indices_stk
    pixels: list[tuple[int, int, int, int]] = [(0, 0, 0, 255)] * (out_size * out_size)
    painted = bytearray(out_size * out_size)

    for k in range(0, len(idxs) - 2, 3):
        i0, i1, i2 = idxs[k], idxs[k + 1], idxs[k + 2]
        u2_0, v2_0 = uv2_list[i0]
        u2_1, v2_1 = uv2_list[i1]
        u2_2, v2_2 = uv2_list[i2]
        u1_0, v1_0 = uv1_list[i0]
        u1_1, v1_1 = uv1_list[i1]
        u1_2, v1_2 = uv1_list[i2]

        x0, y0 = u2_0 * out_size, v2_0 * out_size
        x1, y1 = u2_1 * out_size, v2_1 * out_size
        x2, y2 = u2_2 * out_size, v2_2 * out_size

        area = (x1 - x0) * (y2 - y0) - (y1 - y0) * (x2 - x0)
        if abs(area) < 1e-6:
            continue
        inv_area = 1.0 / area

        xmin = max(0, int(math.floor(min(x0, x1, x2))))
        xmax = min(out_size - 1, int(math.ceil(max(x0, x1, x2))))
        ymin = max(0, int(math.floor(min(y0, y1, y2))))
        ymax = min(out_size - 1, int(math.ceil(max(y0, y1, y2))))

        for py in range(ymin, ymax + 1):
            cy = py + 0.5
            row_off = py * out_size
            for px in range(xmin, xmax + 1):
                cx = px + 0.5
                w0 = ((x1 - cx) * (y2 - cy) - (y1 - cy) * (x2 - cx)) * inv_area
                w1 = ((x2 - cx) * (y0 - cy) - (y2 - cy) * (x0 - cx)) * inv_area
                w2 = 1.0 - w0 - w1
                if w0 < -1e-4 or w1 < -1e-4 or w2 < -1e-4:
                    continue
                u1 = w0 * u1_0 + w1 * u1_1 + w2 * u1_2
                v1 = w0 * v1_0 + w1 * v1_1 + w2 * v1_2
                u2 = w0 * u2_0 + w1 * u2_1 + w2 * u2_2
                v2 = w0 * v2_0 + w1 * v2_1 + w2 * v2_2
                idx = row_off + px
                pixels[idx] = shade_fn(u1, v1, u2, v2)
                painted[idx] = 1

    _dilate_islands(pixels, painted, out_size, iterations=4)
    return pixels


def _write_hashed_png(out_dir: Path, stem_prefix: str, size: int, pixels: list[tuple[int, int, int, int]]) -> str:
    out_dir.mkdir(parents=True, exist_ok=True)
    tmp_path = out_dir / f"_{stem_prefix}_tmp.png"
    write_png(tmp_path, size, size, pixels)
    sha10 = hashlib.sha256(tmp_path.read_bytes()).hexdigest()[:10]
    final_name = f"{stem_prefix}_{sha10}.png"
    final_path = out_dir / final_name
    tmp_path.replace(final_path)
    return final_name


def bake_splatting_submesh(
    sub: SpmSubmeshGeom,
    part_name: str,
    mask_path: Path,
    layer_paths: Sequence[Path],
    out_dir: Path,
    out_size: int = 1024,
) -> tuple[SpmSubmeshGeom, str]:
    """Bake ``shader="splatting"`` detail layers into UV2 space per ``splatting.frag:L47-L56``.

    Returns ``(remapped_submesh_using_uv2, baked_png_filename)``.
    """
    if len(layer_paths) != 4:
        raise ValueError(f"Expected 4 splatting detail layers, got {len(layer_paths)}")
    splat_img = decode_image_rgba(mask_path)
    detail_imgs = [decode_image_rgba(p) for p in layer_paths]

    def shade(u1: float, v1: float, u2: float, v2: float) -> tuple[int, int, int, int]:
        sr, sg, sb, _ = _sample_bilinear_srgb(splat_img, u2, v2, wrap=True)
        w0 = sr
        w1 = sg
        w2 = sb
        w3 = max(0.0, 1.0 - w0 - w1 - w2)
        d0 = _sample_bilinear_linear(detail_imgs[0], u1, v1, wrap=True)
        d1 = _sample_bilinear_linear(detail_imgs[1], u1, v1, wrap=True)
        d2 = _sample_bilinear_linear(detail_imgs[2], u1, v1, wrap=True)
        d3 = _sample_bilinear_linear(detail_imgs[3], u1, v1, wrap=True)
        lr = w0 * d0[0] + w1 * d1[0] + w2 * d2[0] + w3 * d3[0]
        lg = w0 * d0[1] + w1 * d1[1] + w2 * d2[1] + w3 * d3[1]
        lb = w0 * d0[2] + w1 * d1[2] + w2 * d2[2] + w3 * d3[2]
        return (_linear_to_srgb_byte(lr), _linear_to_srgb_byte(lg), _linear_to_srgb_byte(lb), 255)

    pixels = _rasterize_uv2(sub, out_size, shade)
    tex_name = _write_hashed_png(out_dir, f"{part_name.lower()}_splat", out_size, pixels)
    uv2_out = list(sub.uv2) if sub.uv2 is not None else list(sub.uv1)
    remapped = dataclasses.replace(sub, uv1=uv2_out, texture_1=tex_name)
    return remapped, tex_name


def bake_decal_submesh(
    sub: SpmSubmeshGeom,
    part_name: str,
    base_path: Path,
    decal_path: Path,
    out_dir: Path,
    out_size: int = 1024,
) -> tuple[SpmSubmeshGeom, str]:
    """Bake ``shader="decal"`` (`uv-two-tex` over `texture_1`) into UV2 space."""
    base_img = decode_image_rgba(base_path)
    decal_img = decode_image_rgba(decal_path)

    def shade(u1: float, v1: float, u2: float, v2: float) -> tuple[int, int, int, int]:
        br, bg, bb, _ = _sample_bilinear_linear(base_img, u1, v1, wrap=True)
        dr, dg, db, da = _sample_bilinear_linear(decal_img, u2, v2, wrap=True)
        inv_a = 1.0 - da
        return (
            _linear_to_srgb_byte(br * inv_a + dr * da),
            _linear_to_srgb_byte(bg * inv_a + dg * da),
            _linear_to_srgb_byte(bb * inv_a + db * da),
            255,
        )

    pixels = _rasterize_uv2(sub, out_size, shade)
    tex_name = _write_hashed_png(out_dir, f"{part_name.lower()}_decal", out_size, pixels)
    uv2_out = list(sub.uv2) if sub.uv2 is not None else list(sub.uv1)
    remapped = dataclasses.replace(sub, uv1=uv2_out, texture_1=tex_name)
    return remapped, tex_name
